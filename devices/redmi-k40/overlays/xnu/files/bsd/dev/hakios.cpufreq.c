/*
 * The clock speed of the processor cores the kernel runs on, on the POCO X5 Pro (redwood).
 * Only with boot-arg cpufreq=1: the addresses are this phone's.
 *
 * The boot loader leaves each group of cores at a modest frequency and expects the operating
 * system to ask for more. On this SoC that is one register write: the hardware ("EPSS") has
 * a table of frequencies per group and switches the clock source and the supply voltage by
 * itself when told which row is wanted. There is no reason for us ever to want less than the
 * top row, for every group that has a core of ours in it (one core, unless boot-arg cpus=N
 * says more).
 *
 * Register layout: Linux drivers/cpufreq/qcom-cpufreq-hw.c ("epss" variant).
 */
#include <kern/clock.h>
#include <kern/locks.h>
#include <kern/thread.h>
#include <kern/sched_prim.h>
#include <os/atomic_private.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <machine/machine_routines.h>
#include <pexpert/pexpert.h>
#include <sys/hakios.input.h>
#include <sys/hakios.board.h>
#include <sys/sysctl.h>
#include <sys/systm.h>
#include <kern/kalloc.h>
#include <vm/vm_kern.h>

extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);
extern vm_offset_t ml_io_map_wcomb(vm_offset_t phys_addr, vm_size_t size);
extern void loader_log_putc(char c);
extern void hakios_tl(const char *format, ...) __printflike(1, 2);
extern bool ml_cpu_idle_time(int cpu_id, uint64_t *idle);
extern size_t hakios_kthreads_text(char *buf, size_t size);    /* osfmk/arm64/loader_return.c */

/*
 * kern.hakios.kthreads: every kernel thread's id, context switches, CPU time (us), priority and name, one per line
 * (11-21, WEEK-1121 P1: which pollers wake the cores, and how often). Read only. usbsh "sysctl kern.hakios.kthreads"
 * prints it; work/tools/kthreads-diff.py turns two reads into wakes/s and CPU per thread.
 */
SYSCTL_DECL(_kern_hakios);

static int
kthreads_sysctl SYSCTL_HANDLER_ARGS
{
#pragma unused(oidp, arg1, arg2)
	const size_t size = 64 * 1024;
	char *buf = kalloc_data(size, Z_WAITOK | Z_ZERO);
	size_t n;
	int error;

	if (buf == NULL) {
		return ENOMEM;
	}
	n = hakios_kthreads_text(buf, size);
	error = SYSCTL_OUT(req, buf, n + 1);
	kfree_data(buf, size);
	return error;
}
SYSCTL_PROC(_kern_hakios, OID_AUTO, kthreads, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED, NULL, 0, kthreads_sysctl,
    "A", "every kernel thread: id, context switches, CPU time in us, priority, name");

/* kern.hakios.cpuidle (11-22, WEEK-1121 P5b): rail power collapse in idle (cpu_suspend=MASK), per core */
extern void psci_idle_start(void);                              /* osfmk/arm64/psci_smp.c */
extern size_t psci_idle_text(char *buf, size_t size);

static int
cpuidle_sysctl SYSCTL_HANDLER_ARGS
{
#pragma unused(oidp, arg1, arg2)
	const size_t size = 4096;
	char *buf = kalloc_data(size, Z_WAITOK | Z_ZERO);
	size_t n;
	int error;

	if (buf == NULL) {
		return ENOMEM;
	}
	n = psci_idle_text(buf, size);
	error = SYSCTL_OUT(req, buf, n + 1);
	kfree_data(buf, size);
	return error;
}
SYSCTL_PROC(_kern_hakios, OID_AUTO, cpuidle, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED, NULL, 0, cpuidle_sysctl,
    "A", "cores powered down in idle: entries, not entered, back from reset, broadcast wake-ups, lateness");

/* kern.hakios.psci (11-22, WEEK-1121 P5): the firmware's PSCI version and idle features, asked when read (psci_probe=1) */
extern size_t hakios_psci_probe_text(char *buf, size_t size);   /* osfmk/arm64/loader_return.c */

static int
psci_sysctl SYSCTL_HANDLER_ARGS
{
#pragma unused(oidp, arg1, arg2)
	const size_t size = 4096;
	char *buf = kalloc_data(size, Z_WAITOK | Z_ZERO);
	size_t n;
	int error;

	if (buf == NULL) {
		return ENOMEM;
	}
	n = hakios_psci_probe_text(buf, size);
	error = SYSCTL_OUT(req, buf, n + 1);
	kfree_data(buf, size);
	return error;
}
SYSCTL_PROC(_kern_hakios, OID_AUTO, psci, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED, NULL, 0, psci_sysctl,
    "A", "the firmware's PSCI version and idle features (boot-arg psci_probe=1)");

/*
 * The loader's log as well: this runs early, and the kernel's own log of a run keeps only its end. With
 * interrupts off -- on the way back to the loader (hakios_ddr_quiesce()) -- the loader's log only: the
 * kernel's console may not be written there, and printf was a panic ("Console I/O from interrupt-disabled
 * context") at the end of every run once the memory vote was taken away on the way back.
 */
static void
tell(const char *format, ...) __printflike(1, 2);

static void
tell(const char *format, ...)
{
	char line[256];
	va_list list;

	va_start(list, format);
	vsnprintf(line, sizeof(line), format, list);
	va_end(list);
	for (const char *c = line; *c != 0; c++) {
		loader_log_putc(*c);
	}
	if (ml_get_interrupts_enabled()) {
		printf("%s", line);
	}
}

#define EPSS_PHYS               hakios_board_addr("epss", 0x18591000UL)    /* three groups ("domains") of 0x1000: small cores, big, biggest */
#define EPSS_DOMAIN_SIZE        0x1000UL
#define EPSS_DOMAINS            3
#define EPSS_FREQ_TABLE         0x100           /* a word per row: [31:30] clock source, [7:0] multiple of 19.2 MHz */
#define EPSS_TABLE_ROWS         40
#define EPSS_PERF_STATE         0x320           /* the row that is wanted (with per-core DCVS: core n of the group at + 4n) */
#define EPSS_DOMAIN_STATE       0x20            /* [7:0] the clock the group runs at now, in 19.2 MHz (limits included) */
#define EPSS_DCVS_CTRL          0xb0            /* bit 0: per-core DCVS -- each core of the group votes in its own word */
#define XO_KHZ                  19200
#define ALTERNATE_KHZ           300000          /* source 0: a fixed 300 MHz */

/* the cores of each group in the hardware (SM8250: 4 small, 3 big, 1 biggest), for the per-core vote words */
static const uint32_t epss_group_cores[3] = { 4, 3, 1 };
static bool epss_per_core[3];

/* How fast a simple loop runs, in thousands of iterations per millisecond. */
static uint32_t
loop_speed(void)
{
	volatile uint64_t sink = 0;
	uint64_t start = mach_absolute_time(), nanos;

	for (uint32_t i = 0; i < 2000000; i++) {
		sink += i;
	}
	absolutetime_to_nanoseconds(mach_absolute_time() - start, &nanos);
	return nanos ? (uint32_t)(2000000ULL * 1000 / nanos) : 0;
}

/* The group of the core with that number in its MPIDR (the device tree's "reg": the number is the second field). */
static uint32_t
domain_of(uint32_t phys_id)
{
	uint32_t core = (phys_id >> 8) & 0xff;

	return core < 4 ? 0 : core < 7 ? 1 : 2;
}

/* each group's registers and the highest row of its table, once raised: for the thermal service's caps */
static vm_offset_t epss_base[EPSS_DOMAINS];
static int epss_top[EPSS_DOMAINS] = { -1, -1, -1 };
static uint32_t epss_khz[EPSS_DOMAINS][EPSS_TABLE_ROWS];

/*
 * The row a group is to run at. With per-core DCVS every core of the group has a word of its own and the group runs at
 * the highest of them, so all are written (Linux, qcom-cpufreq-hw.c, target_index): a word left at what the boot
 * loader voted would hold the group up whatever is asked in the first.
 */
static void
epss_write(uint32_t domain, uint32_t row)
{
	uint32_t words = epss_per_core[domain] ? epss_group_cores[domain] : 1;

	for (uint32_t i = 0; i < words; i++) {
		*(volatile uint32_t *)(epss_base[domain] + EPSS_PERF_STATE + 4 * i) = row;
	}
}

/* (kHz) what the group's clock is now, as the hardware says -- a row asked for and any limit's cut included */
static uint32_t
epss_now_khz(uint32_t domain)
{
	return epss_base[domain] ? XO_KHZ * (*(volatile uint32_t *)(epss_base[domain] + EPSS_DOMAIN_STATE) & 0xff) : 0;
}

static void
raise_domain(uint32_t domain, uint32_t cores)
{
	uint32_t top = 0, top_khz = 0, was;
	vm_offset_t base;

	base = ml_io_map(EPSS_PHYS + domain * EPSS_DOMAIN_SIZE, EPSS_DOMAIN_SIZE);
	epss_per_core[domain] = (*(volatile uint32_t *)(base + EPSS_DCVS_CTRL) & 1) != 0;
	for (uint32_t row = 0; row < EPSS_TABLE_ROWS; row++) {
		uint32_t entry = *(volatile uint32_t *)(base + EPSS_FREQ_TABLE + 4 * row);
		uint32_t khz = (entry >> 30) ? XO_KHZ * (entry & 0xff) : ALTERNATE_KHZ;

		if (row > 0 && khz <= top_khz) {
			break;                  /* the table ends by repeating its last row */
		}
		top = row;
		top_khz = khz;
		epss_khz[domain][row] = khz;
	}
	epss_base[domain] = base;
	epss_top[domain] = (int)top;
	was = *(volatile uint32_t *)(base + EPSS_PERF_STATE);
	epss_write(domain, top);
	delay_for_interval(20, NSEC_PER_MSEC);
	tell("cpufreq: group %u (%u of our cores): row %u -> %u of the frequency table, %u MHz (the hardware says %u MHz; "
	    "per-core votes %s)\n", domain, cores, was, top, top_khz / 1000, epss_now_khz(domain) / 1000,
	    epss_per_core[domain] ? "on: every core's word written" : "off");
	/*
	 * (2026-11-22) The biggest core's table tops at 3187 MHz, but asked for it the hardware runs it at 2841 -- in every
	 * one of 212 runs, cold or warm: a limit outside the table. The governor's averages counted the row asked for
	 * (3013 "MHz avg" at 88 % top) and scaled its next row from it. Boot-arg cpufreq_hwtop=1: the group's top is the
	 * highest row at or under what the hardware gives, so the rows above it are never asked for. Default 0: as before.
	 */
	{
		uint32_t hwtop = 1, hw = epss_now_khz(domain);   /* (2026-11-26, 精简) cpufreq_hwtop=0: the table's top */

		PE_parse_boot_argn("cpufreq_hwtop", &hwtop, sizeof(hwtop));
		if (hwtop != 0 && hw != 0 && hw < top_khz) {
			uint32_t row = top;

			while (row > 0 && epss_khz[domain][row] > hw) {
				row--;
			}
			epss_top[domain] = (int)row;
			epss_write(domain, row);
			delay_for_interval(20, NSEC_PER_MSEC);
			tell("cpufreq: group %u: the hardware gives %u MHz of row %u's %u: its top is row %u, %u MHz (cpufreq_hwtop=1; "
			    "the hardware says %u MHz now)\n", domain, hw / 1000, top, top_khz / 1000, row, epss_khz[domain][row] / 1000,
			    epss_now_khz(domain) / 1000);
		}
	}
}

/*
 * For the thermal service (bsd/dev/hakios.thermal.c): the highest row of a group's table (-1 when the
 * group was not raised -- none of our cores in it, or cpufreq=0), how fast a row is, and a cap: the
 * row the group is to run at, never above its top. One register write, as raising it was; EPSS moves
 * the clock and the voltage by itself.
 */
int
hakios_cpufreq_top(uint32_t domain)
{
	return domain < EPSS_DOMAINS ? epss_top[domain] : -1;
}

uint32_t
hakios_cpufreq_khz(uint32_t domain, int row)
{
	if (domain >= EPSS_DOMAINS || row < 0 || row > epss_top[domain]) {
		return 0;
	}
	return epss_khz[domain][row];
}

/*
 * Three may want a group slower: the thermal service (its cap, hakios_cpufreq_cap()), the display being off
 * (hakios_screen_power()) and the governor (cpugov=1: the load, below). A group runs at the lowest of the
 * rows; the lock keeps one of them from writing a row computed with what another had before it changed.
 */
static int thermal_row[EPSS_DOMAINS] = { 0x7fffffff, 0x7fffffff, 0x7fffffff };
static int screen_row[EPSS_DOMAINS] = { 0x7fffffff, 0x7fffffff, 0x7fffffff };
static int gov_row[EPSS_DOMAINS] = { 0x7fffffff, 0x7fffffff, 0x7fffffff };
static int applied_row[EPSS_DOMAINS] = { -1, -1, -1 };
static LCK_GRP_DECLARE(cpufreq_lock_grp, "hakios.cpufreq");
static LCK_SPIN_DECLARE(cpufreq_lock, &cpufreq_lock_grp);

static int
apply_row_locked(uint32_t domain)
{
	int row = MIN(MIN(thermal_row[domain], screen_row[domain]), gov_row[domain]);

	row = MAX(0, MIN(row, epss_top[domain]));
	if (row != applied_row[domain]) {
		epss_write(domain, (uint32_t)row);
		applied_row[domain] = row;
	}
	return row;
}

void
hakios_cpufreq_cap(uint32_t domain, int row)
{
	if (domain >= EPSS_DOMAINS || epss_top[domain] < 0) {
		return;
	}
	lck_spin_lock(&cpufreq_lock);
	thermal_row[domain] = row;
	apply_row_locked(domain);
	lck_spin_unlock(&cpufreq_lock);
}

/*
 * The governor (boot-arg cpugov=1). cpufreq=1 alone leaves every group at its top row for good: the biggest core idles
 * at 3.2 GHz and its top voltage, the phone warm on a still home screen. Every GOV_MS each group's busiest core of ours
 * (its share of the time not idle, ml_cpu_idle_time, as cpuload= counts it) asks for what it used plus a quarter: the
 * slowest row at or above that (Linux's schedutil, 1.25 x); at GOV_FULL percent or more, the top at once (a burst does
 * not climb a quarter per step). Up at once; down only once GOV_DOWN_MS in a row have all asked for less, and then to
 * the most any of them asked for. A touch or a button lifts the big and the biggest group to their top for
 * GOV_TOUCH_MS: the frames that answer a finger do not wait for a clock to rise. The rows are the governor's third of
 * apply_row_locked(): the thermal cap and the screen's still win when lower.
 */
#define GOV_MS          20
#define GOV_FULL        90
#define GOV_DOWN_MS     80
#define GOV_TOUCH_MS    500
#define GOV_REPORT_S    60

/*
 * (2026-11-26, WEEK-1121 N33) boot-arg gov_idle=N (ms, GOV_IDLE_MIN..GOV_IDLE_MAX). At rest the governor's 50 looks a
 * second find every group at its bottom row with next to nothing to do (~48 wakes a second, census 134756). While
 * every group's row is the bottom one, none is waiting to step down, no touch's window is open and each group's
 * busiest core used under GOV_IDLE_PCT percent, the next look comes after N ms instead of GOV_MS -- or at once when a
 * finger lands: the touch path wakes a napping governor (hakios.input.c), so a touch's boost comes no later than with
 * the 20 ms looks. A load that grows without a touch is seen at the nap's end (as its share of the whole nap; from
 * GOV_IDLE_PCT on the looks are GOV_MS apart again). 0 / absent, the default: every GOV_MS, as before.
 */
#define GOV_IDLE_MIN    40
#define GOV_IDLE_MAX    1000
#define GOV_IDLE_PCT    30
/*
 * (2026-12-06, PLAN W1) boot-arg gov_idle_pct=N (10..90): that threshold instead of GOV_IDLE_PCT. The 12-05 power test
 * never napped: the busiest core of a group was at 30 % or more on almost every look (notes/wake-sources-1206.md;
 * cpugov's gov_why lines say which). 80 = nap whenever no group would step up (1.25 x under 100 % of the bottom row).
 * A load that grows meanwhile is seen at the nap's end, a touch wakes the governor at once. 0 / absent: 30, as before.
 */

extern volatile bool hakios_gov_napping;       /* hakios.input.c: a touch wakes &hakios_input_at while it is set */

extern volatile uint64_t hakios_input_at;      /* hakios.input.c */
extern void thread_set_thread_name(thread_t thread, const char *name);

static uint32_t
row_for_khz(uint32_t domain, uint64_t khz)
{
	for (int r = 0; r < epss_top[domain]; r++) {
		if (epss_khz[domain][r] >= khz) {
			return (uint32_t)r;
		}
	}
	return (uint32_t)epss_top[domain];
}

static void
gov_thread(void *arg __unused, wait_result_t wr __unused)
{
	const ml_topology_info_t *topology = ml_get_topology_info();
	uint64_t idle_before[MAX_CPUS] = { 0 }, then = mach_absolute_time(), touch_window, report_at, report_every;
	uint64_t row_time[EPSS_DOMAINS][EPSS_TABLE_ROWS], khz_time[EPSS_DOMAINS], window_time = 0;
	uint32_t want_max[EPSS_DOMAINS] = { 0 }, lower_for[EPSS_DOMAINS] = { 0 }, ups = 0, downs = 0, touches = 0;
	int row[EPSS_DOMAINS];
	bool touching = false;
	/* (gov_idle) */
	uint32_t gov_idle = 0, looks = 0, naps = 0, nap_touches = 0;
	uint64_t last_input = hakios_input_at, touch_lag_max = 0;
	bool nap_next = false;
	/*
	 * (gov_why, 2026-12-06: why gov_idle never naps -- the 12-05 power test: 2874 looks a minute, not one after a nap.
	 * A diagnostic, on whenever gov_idle is; gov_why=0 off. Each minute: of the looks that could have napped (no touch),
	 * how many each group refused and why -- its row not the bottom, a step down pending, its busiest core at
	 * GOV_IDLE_PCT or more -- the spread of that busiest core's share, and each core's busy share of the minute.)
	 */
	uint32_t idle_pct = GOV_IDLE_PCT, gov_why = 1, refused = 0, why_row[EPSS_DOMAINS] = { 0 }, why_lower[EPSS_DOMAINS] = { 0 };
	uint32_t why_busy[EPSS_DOMAINS] = { 0 }, busy_hist[EPSS_DOMAINS][5];
	uint64_t busy_sum[MAX_CPUS] = { 0 };

	bzero(busy_hist, sizeof(busy_hist));
	bzero(row_time, sizeof(row_time));
	bzero(khz_time, sizeof(khz_time));
	nanoseconds_to_absolutetime((uint64_t)GOV_TOUCH_MS * NSEC_PER_MSEC, &touch_window);
	nanoseconds_to_absolutetime((uint64_t)GOV_REPORT_S * NSEC_PER_SEC, &report_every);
	report_at = mach_absolute_time();
	for (uint32_t d = 0; d < EPSS_DOMAINS; d++) {
		row[d] = epss_top[d];
	}
	for (unsigned int i = 0; i < topology->num_cpus && i < MAX_CPUS; i++) {
		(void)ml_cpu_idle_time((int)i, &idle_before[i]);
	}
	tell("cpugov: the cores' speed follows their load: every %u ms, 1.25 x what the busiest core of a group used (the "
	    "top from %u%%), down after %u ms, the big cores at their top for %u ms after a touch\n", GOV_MS, GOV_FULL,
	    GOV_DOWN_MS, GOV_TOUCH_MS);
	if (PE_parse_boot_argn("gov_idle", &gov_idle, sizeof(gov_idle)) && gov_idle != 0 &&
	    (gov_idle < GOV_IDLE_MIN || gov_idle > GOV_IDLE_MAX)) {
		tell("cpugov: gov_idle=%u is outside %u..%u ms: not taken\n", gov_idle, GOV_IDLE_MIN, GOV_IDLE_MAX);
		gov_idle = 0;
	}
	if (gov_idle != 0) {
		tell("cpugov: gov_idle: at rest (every group at its bottom row, its busiest core under %u%%, no touch for %u ms) "
		    "the next look after %u ms instead of %u, at once when a finger lands\n", GOV_IDLE_PCT, GOV_TOUCH_MS, gov_idle,
		    GOV_MS);
		(void)PE_parse_boot_argn("gov_why", &gov_why, sizeof(gov_why));
		if (PE_parse_boot_argn("gov_idle_pct", &idle_pct, sizeof(idle_pct)) && idle_pct != 0) {
			if (idle_pct < 10 || idle_pct > 90) {
				tell("cpugov: gov_idle_pct=%u is outside 10..90: %u as before\n", idle_pct, GOV_IDLE_PCT);
				idle_pct = GOV_IDLE_PCT;
			} else {
				tell("cpugov: gov_idle_pct=%u: a nap while each group's busiest core is under %u%%\n", idle_pct, idle_pct);
			}
		} else {
			idle_pct = GOV_IDLE_PCT;
		}
	}
	for (;;) {
		uint32_t busy_pct[EPSS_DOMAINS] = { 0 };
		uint64_t now, span, input_at;
		bool touched, woke_by_touch = false;

		if (nap_next) {
			uint64_t deadline;
			wait_result_t waited;

			/* (armed first, then the flag, a fence, the touch time read: the touch path stores its time, a fence, reads
			 * the flag -- one of the two sees the other) */
			clock_interval_to_deadline(gov_idle, NSEC_PER_MSEC, &deadline);
			(void)assert_wait_deadline((event_t)(uintptr_t)&hakios_input_at, THREAD_UNINT, deadline);
			hakios_gov_napping = true;
			__atomic_thread_fence(__ATOMIC_SEQ_CST);
			if (hakios_input_at != last_input) {
				clear_wait(current_thread(), THREAD_AWAKENED);
				waited = THREAD_AWAKENED;
			} else {
				waited = thread_block(THREAD_CONTINUE_NULL);
			}
			hakios_gov_napping = false;
			naps++;
			woke_by_touch = waited == THREAD_AWAKENED;
		} else {
			delay_for_interval(GOV_MS, NSEC_PER_MSEC);
		}
		looks++;
		now = mach_absolute_time();
		span = now - then;
		if (span == 0) {
			continue;
		}
		for (unsigned int i = 0; i < topology->num_cpus && i < MAX_CPUS; i++) {
			uint64_t idle = 0, busy;
			uint32_t d = domain_of(topology->cpus[i].phys_id), pct;

			if (!ml_cpu_idle_time((int)i, &idle)) {
				continue;
			}
			busy = span > idle - idle_before[i] ? span - (idle - idle_before[i]) : 0;
			idle_before[i] = idle;
			busy_sum[i] += busy;
			pct = (uint32_t)(100 * busy / span);
			busy_pct[d] = MAX(busy_pct[d], MIN(pct, 100));
		}
		input_at = hakios_input_at;
		touched = input_at != 0 && now - input_at < touch_window;
		if (woke_by_touch) {
			nap_touches++;
			touch_lag_max = MAX(touch_lag_max, now > input_at ? now - input_at : 0);
		}
		last_input = input_at;
		if (touched && !touching) {
			touches++;
		}
		touching = touched;
		/* (the time each group spent at its row, for the report: counter ticks, and kHz x ticks) */
		for (uint32_t d = 0; d < EPSS_DOMAINS; d++) {
			if (epss_top[d] >= 0 && applied_row[d] >= 0) {
				row_time[d][applied_row[d]] += span;
				khz_time[d] += (uint64_t)epss_khz[d][applied_row[d]] * span;
			}
		}
		window_time += span;
		then = now;
		for (uint32_t d = 0; d < EPSS_DOMAINS; d++) {
			uint32_t want;

			if (epss_top[d] < 0) {
				continue;
			}
			if (busy_pct[d] >= GOV_FULL || (touched && d > 0)) {
				want = (uint32_t)epss_top[d];
			} else {
				/* (of the row the group ran at: a thermal or the screen's cap may have held it under ours) */
				int ran = applied_row[d] >= 0 ? applied_row[d] : row[d];

				want = row_for_khz(d, (uint64_t)epss_khz[d][ran] * busy_pct[d] * 125 / 10000);
			}
			if ((int)want >= row[d]) {
				if ((int)want > row[d]) {
					ups++;
				}
				row[d] = (int)want;
				lower_for[d] = 0;
				want_max[d] = 0;
				continue;
			}
			want_max[d] = lower_for[d] == 0 ? want : MAX(want_max[d], want);
			if (++lower_for[d] * GOV_MS >= GOV_DOWN_MS) {
				row[d] = (int)want_max[d];
				lower_for[d] = 0;
				want_max[d] = 0;
				downs++;
			}
		}
		nap_next = gov_idle != 0 && !touched;
		for (uint32_t d = 0; d < EPSS_DOMAINS && nap_next; d++) {
			if (epss_top[d] >= 0 && (row[d] != 0 || lower_for[d] != 0 || busy_pct[d] >= idle_pct)) {
				nap_next = false;
			}
		}
		if (gov_idle != 0 && gov_why != 0) {
			for (uint32_t d = 0; d < EPSS_DOMAINS; d++) {
				uint32_t p = busy_pct[d];

				if (epss_top[d] < 0) {
					continue;
				}
				busy_hist[d][p < 10 ? 0 : p < 30 ? 1 : p < 60 ? 2 : p < 80 ? 3 : 4]++;
				if (touched || nap_next) {
					continue;
				}
				why_row[d] += row[d] != 0;
				why_lower[d] += lower_for[d] != 0;
				why_busy[d] += p >= idle_pct;
			}
			refused += !touched && !nap_next;
		}
		lck_spin_lock(&cpufreq_lock);
		for (uint32_t d = 0; d < EPSS_DOMAINS; d++) {
			if (epss_top[d] >= 0 && gov_row[d] != row[d]) {
				gov_row[d] = row[d];
				apply_row_locked(d);
			}
		}
		lck_spin_unlock(&cpufreq_lock);
		if (now - report_at >= report_every && window_time != 0) {
			char line[320];
			int at = snprintf(line, sizeof(line), "cpugov: the last %u s:", GOV_REPORT_S);

			for (uint32_t d = 0; d < EPSS_DOMAINS && at < (int)sizeof(line) - 80; d++) {
				if (epss_top[d] < 0) {
					continue;
				}
				at += snprintf(line + at, sizeof(line) - at, " %s %llu MHz avg, %llu%% top, %llu%% bottom, now %u;",
				    d == 0 ? "small" : d == 1 ? "big" : "biggest", khz_time[d] / window_time / 1000,
				    100 * row_time[d][epss_top[d]] / window_time, 100 * row_time[d][0] / window_time,
				    epss_now_khz(d) / 1000);
			}
			tell("%s %u up, %u down, %u touches\n", line, ups, downs, touches);
			if (gov_idle != 0) {
				uint64_t lag_ns;

				absolutetime_to_nanoseconds(touch_lag_max, &lag_ns);
				tell("cpugov: gov_idle: the last %u s: %u looks, %u of them after a nap of %u ms; %u naps ended by a "
				    "touch, the latest %llu us after it\n", GOV_REPORT_S, looks, naps, gov_idle, nap_touches,
				    lag_ns / 1000);
			}
			if (gov_idle != 0 && gov_why != 0) {
				char why[480];
				int w = snprintf(why, sizeof(why), "cpugov: gov_why: the last %u s: %u looks refused a nap:", GOV_REPORT_S,
				    refused);

				for (uint32_t d = 0; d < EPSS_DOMAINS && w < (int)sizeof(why) - 120; d++) {
					if (epss_top[d] < 0) {
						continue;
					}
					w += snprintf(why + w, sizeof(why) - w, " %s: row %u, step down %u, busy>=%u %u (busiest core "
					    "<10/<30/<60/<80/more %%: %u/%u/%u/%u/%u);", d == 0 ? "small" : d == 1 ? "big" : "biggest", why_row[d],
					    why_lower[d], idle_pct, why_busy[d], busy_hist[d][0], busy_hist[d][1], busy_hist[d][2],
					    busy_hist[d][3], busy_hist[d][4]);
				}
				tell("%s\n", why);
				w = snprintf(why, sizeof(why), "cpugov: gov_why: each core's busy share of the last %u s:", GOV_REPORT_S);
				for (unsigned int i = 0; i < topology->num_cpus && i < MAX_CPUS && w < (int)sizeof(why) - 40; i++) {
					uint64_t permille = 1000 * busy_sum[i] / window_time;

					w += snprintf(why + w, sizeof(why) - w, " cpu%u %llu.%llu%%", i, permille / 10, permille % 10);
				}
				tell("%s\n", why);
			}
			refused = 0;
			bzero(why_row, sizeof(why_row));
			bzero(why_lower, sizeof(why_lower));
			bzero(why_busy, sizeof(why_busy));
			bzero(busy_hist, sizeof(busy_hist));
			bzero(busy_sum, sizeof(busy_sum));
			looks = naps = nap_touches = 0;
			touch_lag_max = 0;
			bzero(row_time, sizeof(row_time));
			bzero(khz_time, sizeof(khz_time));
			window_time = 0;
			ups = downs = touches = 0;
			report_at = now;
		}
	}
}

/*
 * Boot-arg membench=1: how fast this processor reads, writes and copies memory, in MB a second
 * (32 MB at a time, far more than any cache): what the memory's clock allows a processor, which
 * nobody here asks to be raised.
 */
static void
memory_bench(void)
{
	const vm_size_t size = 32u << 20;
	vm_offset_t a = 0, b = 0;
	uint64_t began, ns[3] = { 0, 0, 0 };
	volatile uint64_t sum = 0;

	if (kmem_alloc(kernel_map, &a, size, KMA_KOBJECT | KMA_DATA, VM_KERN_MEMORY_DIAG) != KERN_SUCCESS ||
	    kmem_alloc(kernel_map, &b, size, KMA_KOBJECT | KMA_DATA, VM_KERN_MEMORY_DIAG) != KERN_SUCCESS) {
		printf("membench: no memory\n");
		return;
	}
	memset((void *)a, 1, size);
	memset((void *)b, 2, size);
	for (int round = 0; round < 4; round++) {
		uint64_t t;

		began = mach_absolute_time();
		memset((void *)a, round, size);
		absolutetime_to_nanoseconds(mach_absolute_time() - began, &t);
		ns[0] += t;
		began = mach_absolute_time();
		for (const uint64_t *p = (const uint64_t *)b, *end = (const uint64_t *)(b + size); p < end; p += 8) {
			sum += p[0] + p[1] + p[2] + p[3] + p[4] + p[5] + p[6] + p[7];
		}
		absolutetime_to_nanoseconds(mach_absolute_time() - began, &t);
		ns[1] += t;
		began = mach_absolute_time();
		memcpy((void *)b, (const void *)a, size);
		absolutetime_to_nanoseconds(mach_absolute_time() - began, &t);
		ns[2] += t;
	}
	tell("membench: on core %llu: writing %llu MB/s, reading %llu MB/s, copying %llu MB/s\n",
	    (__builtin_arm_rsr64("MPIDR_EL1") >> 8) & 0xff, 4ull * (size >> 20) * 1000000000ull / ns[0],
	    4ull * (size >> 20) * 1000000000ull / ns[1], 4ull * (size >> 20) * 1000000000ull / ns[2]);
	kmem_free(kernel_map, a, size);
	kmem_free(kernel_map, b, size);
}

/*
 * Boot-arg membench=2: the same on every core of ours at once (a thread each, started together, 16 MB
 * at a time), 2 s after this starts, so that all the cores are up: the sum of what they get is what
 * the memory gives at the clock it has been left at.
 */
#define BENCH_THREADS   8
static struct {
	volatile uint32_t ready, go, done;
	uint64_t ns[BENCH_THREADS][3];
	uint32_t core[BENCH_THREADS];
} bench;

static void
bench_thread(void *arg, wait_result_t wr __unused)
{
	const vm_size_t size = 16u << 20;
	uintptr_t index = (uintptr_t)arg;
	vm_offset_t a = 0, b = 0;
	volatile uint64_t sum = 0;

	if (kmem_alloc(kernel_map, &a, size, KMA_KOBJECT | KMA_DATA, VM_KERN_MEMORY_DIAG) != KERN_SUCCESS ||
	    kmem_alloc(kernel_map, &b, size, KMA_KOBJECT | KMA_DATA, VM_KERN_MEMORY_DIAG) != KERN_SUCCESS) {
		os_atomic_inc(&bench.ready, relaxed);
		os_atomic_inc(&bench.done, relaxed);
		return;
	}
	memset((void *)a, 1, size);
	memset((void *)b, 2, size);
	os_atomic_inc(&bench.ready, relaxed);
	while (!os_atomic_load(&bench.go, acquire)) {
	}
	bench.core[index] = (uint32_t)(__builtin_arm_rsr64("MPIDR_EL1") >> 8) & 0xff;
	for (int round = 0; round < 4; round++) {
		uint64_t began, t;

		began = mach_absolute_time();
		memset((void *)a, round, size);
		absolutetime_to_nanoseconds(mach_absolute_time() - began, &t);
		bench.ns[index][0] += t;
		began = mach_absolute_time();
		for (const uint64_t *p = (const uint64_t *)b, *end = (const uint64_t *)(b + size); p < end; p += 8) {
			sum += p[0] + p[1] + p[2] + p[3] + p[4] + p[5] + p[6] + p[7];
		}
		absolutetime_to_nanoseconds(mach_absolute_time() - began, &t);
		bench.ns[index][1] += t;
		began = mach_absolute_time();
		memcpy((void *)b, (const void *)a, size);
		absolutetime_to_nanoseconds(mach_absolute_time() - began, &t);
		bench.ns[index][2] += t;
	}
	os_atomic_inc(&bench.done, release);
	kmem_free(kernel_map, a, size);
	kmem_free(kernel_map, b, size);
}

static void
bench_all(void *arg __unused, wait_result_t wr __unused)
{
	const uint32_t threads = MIN(ml_get_topology_info()->num_cpus, BENCH_THREADS);
	const uint64_t mb = 4 * 16;                     /* per thread and test */
	uint64_t total[3] = { 0, 0, 0 };

	delay_for_interval(2000, NSEC_PER_MSEC);
	for (uintptr_t i = 0; i < threads; i++) {
		thread_t thread;

		if (kernel_thread_start(bench_thread, (void *)i, &thread) == KERN_SUCCESS) {
			thread_set_thread_name(thread, "cpufreq:bench_thread");
			thread_deallocate(thread);
		} else {
			os_atomic_inc(&bench.ready, relaxed);
			os_atomic_inc(&bench.done, relaxed);
		}
	}
	while (os_atomic_load(&bench.ready, relaxed) < threads) {
		delay_for_interval(1, NSEC_PER_MSEC);
	}
	os_atomic_store(&bench.go, 1, release);
	while (os_atomic_load(&bench.done, acquire) < threads) {
		delay_for_interval(1, NSEC_PER_MSEC);
	}
	for (uint32_t i = 0; i < threads; i++) {
		tell("membench: all at once: core %u: writing %llu MB/s, reading %llu MB/s, copying %llu MB/s\n", bench.core[i],
		    bench.ns[i][0] ? mb * 1000000000ull / bench.ns[i][0] : 0, bench.ns[i][1] ? mb * 1000000000ull / bench.ns[i][1] : 0,
		    bench.ns[i][2] ? mb * 1000000000ull / bench.ns[i][2] : 0);
		for (int k = 0; k < 3; k++) {
			total[k] += bench.ns[i][k] ? mb * 1000000000ull / bench.ns[i][k] : 0;
		}
	}
	tell("membench: all %u at once, together: writing %llu MB/s, reading %llu MB/s, copying %llu MB/s\n", threads, total[0],
	    total[1], total[2]);
}

/*
 * Boot-arg cpuload=MS: every MS milliseconds, how busy each of our cores was meanwhile, in
 * percent, to the loader's log (tools/frames.py shows it per gesture):
 *   tl: u at US 7:NN 6:NN ... 1:NN      the core's number (as in its MPIDR), then its share
 * of the time it was not idle (interrupts included).
 */
static uint32_t load_every_ms;

static void
load_thread(void *arg __unused, wait_result_t wr __unused)
{
	const ml_topology_info_t *topology = ml_get_topology_info();
	uint64_t idle_before[MAX_CPUS] = { 0 }, then = mach_absolute_time();

	for (;;) {
		char line[192];
		int at;
		uint64_t now, us;

		delay_for_interval(load_every_ms, NSEC_PER_MSEC);
		now = mach_absolute_time();
		absolutetime_to_nanoseconds(now, &us);
		at = snprintf(line, sizeof(line), "tl: u at %llu", us / 1000);
		for (unsigned int i = 0; i < topology->num_cpus && i < MAX_CPUS; i++) {
			uint64_t idle = 0, busy;

			if (!ml_cpu_idle_time((int)i, &idle)) {
				continue;
			}
			busy = (now - then) > (idle - idle_before[i]) ? (now - then) - (idle - idle_before[i]) : 0;
			idle_before[i] = idle;
			if (at < (int)sizeof(line) - 12) {
				at += snprintf(line + at, sizeof(line) - at, " %u:%llu", (topology->cpus[i].phys_id >> 8) & 0xff,
				    100 * busy / (now - then));
			}
		}
		then = now;
		hakios_tl("%s\n", line);
	}
}

static void
load_start(void)
{
	thread_t thread;

	if (!PE_parse_boot_argn("cpuload", &load_every_ms, sizeof(load_every_ms)) || load_every_ms == 0) {
		return;
	}
	if (kernel_thread_start(load_thread, NULL, &thread) == KERN_SUCCESS) {
		thread_set_thread_name(thread, "cpufreq:load_thread");
		thread_deallocate(thread);
	}
}

/*
 * Boot-arg ddr=1: the memory's bus clock managers ("BCM") in the command database the boot loader
 * left, with what is needed to vote for bandwidth on them -- only read. (membench=2 says the cores
 * together get no more from memory than one alone: 12 GB/s; nobody here votes for more.)
 */
#define CMD_DB_PHYS             hakios_board_addr("cmd_db", 0x80860000UL)
#define CMD_DB_SIZE             0x20000UL
#define CMD_DB_BCM              5               /* the kind of resource in a slave's id: bus clock managers */

struct cmd_db_slave {
	uint16_t id, header_offset, data_offset, count, version, reserved[3];
};
struct cmd_db_header {
	uint32_t version;
	uint8_t magic[4];
	struct cmd_db_slave slave[8];
	uint32_t checksum, reserved;
	uint8_t data[];
};
struct cmd_db_entry {
	char id[8];
	uint32_t priority[2];
	uint32_t address;
	uint16_t length, offset;
};
struct cmd_db_bcm {                             /* a BCM's auxiliary data (Linux: struct bcm_db) */
	uint32_t unit;
	uint16_t width;
	uint8_t vcd, reserved;
};

/* (the same condition as the cores' clocks: the addresses are this phone's) */
static bool
cpufreq_wanted(void)
{
	uint32_t on = 0;

	return PE_parse_boot_argn("cpufreq", &on, sizeof(on)) && on != 0;
}

static void
ddr_look(void)
{
	/* (memory, not registers: mapped so that reads of any size and alignment are allowed) */
	const struct cmd_db_header *db = (const struct cmd_db_header *)ml_io_map_wcomb(CMD_DB_PHYS, CMD_DB_SIZE);

	if (db->magic[0] != 0xdb || db->magic[1] != 0x30 || db->magic[2] != 0x03 || db->magic[3] != 0x0c) {
		tell("ddr: no command database\n");
		return;
	}
	for (unsigned s = 0; s < 8; s++) {
		const struct cmd_db_slave *slave = &db->slave[s];
		const struct cmd_db_entry *entry = (const struct cmd_db_entry *)(db->data + slave->header_offset);

		if (slave->id != CMD_DB_BCM || slave->header_offset >= CMD_DB_SIZE - 0x1000 || slave->count > 512) {
			continue;
		}
		for (unsigned i = 0; i < slave->count; i++) {
			struct cmd_db_bcm aux = { 0 };
			char name[9] = { 0 };

			memcpy(name, entry[i].id, 8);
			/* (11-16, oosexgang 5429d38: the data starts after the header, so the header counts) */
			if (entry[i].length >= sizeof(aux) &&
			    sizeof(*db) + slave->data_offset + entry[i].offset + sizeof(aux) <= CMD_DB_SIZE) {
				memcpy(&aux, db->data + slave->data_offset + entry[i].offset, sizeof(aux));
			}
			tell("ddr: BCM %-8s at %#x: unit %u, width %u, vcd %u (aux %u bytes)\n", name, entry[i].address, aux.unit,
			    aux.width, aux.vcd, entry[i].length);
		}
	}
}

/*
 * ... and what the boot loader's firmware left in the application processor's RPMh command slots
 * ("DRV 2"; Linux: rpmh-rsc.c): 2 active, 3 sleep, 3 wake slot sets and a control one, of 16 commands
 * each (sc7280's qcom,tcs-config): every command with an address, and which of them go to the BCMs
 * above -- the bandwidth it asked for, and that is in force whenever the processors are awake.
 */
#define RSC_PHYS                hakios_board_addr("rsc", 0x18220000UL)
#define RSC_SIZE                0x10000UL
#define RSC_TCS(n, reg)         (0xd00 + 0x2a0 * (n) + (reg))
#define RSC_TCS_COUNT           9
#define RSC_CMDS                16

static void
ddr_slots(void)
{
	vm_offset_t rsc = ml_io_map(RSC_PHYS, RSC_SIZE);

	for (unsigned t = 0; t < RSC_TCS_COUNT; t++) {
		uint32_t enabled = *(volatile uint32_t *)(rsc + RSC_TCS(t, 0x1c));

		for (unsigned c = 0; c < RSC_CMDS; c++) {
			uint32_t msgid = *(volatile uint32_t *)(rsc + RSC_TCS(t, 0x30 + 20 * c));
			uint32_t address = *(volatile uint32_t *)(rsc + RSC_TCS(t, 0x34 + 20 * c));
			uint32_t data = *(volatile uint32_t *)(rsc + RSC_TCS(t, 0x38 + 20 * c));

			if (address == 0 && data == 0) {
				continue;
			}
			tell("ddr: slot set %u (%s) command %u%s: message %#x, address %#x, data %#x%s\n", t,
			    t < 2 ? "active" : t < 5 ? "sleep" : t < 8 ? "wake" : "control", c, enabled & (1u << c) ? " (on)" : "",
			    msgid, address, data, (address >> 16 & 0xf) == CMD_DB_BCM ? " <- a BCM" : "");
		}
	}
}

/*
 * The memory's bandwidth (on by default; boot-arg ddr=0: not): a vote through RPMh -- the most there
 * is -- on the bus clock managers of the memory controller (MC0: the memory's clock) and of the
 * shared hub in front of it with the system cache (SH0), as Linux's interconnect driver casts for
 * a busy GPU (icc-bcm-voter.c: a BCM command is commit, valid, the average and the peak, 14 bits each,
 * in the BCM's units; the BCM takes the highest of its levels the vote reaches), and the memory kept
 * on for this processor (ACV, bit 3, which the boot loader's firmware had set already, the same).
 * All cores together got 12.4 GB/s writing without it (membench=2: what one core gets alone), 14.8
 * with it; frames over 16.7 ms 28% instead of 34-36%. ddr_vote=N: N instead of the most (16383).
 * When the kernel goes back to the loader (hakios_ddr_quiesce(), on every way back, a panic's too)
 * the vote goes down to ddr_rest=N (default 1024). What the firmware had voted cannot be read back,
 * but what the cores get from memory can be measured (membench=2, writing): with any vote from 4
 * to 4096 12.0 to 12.4 GB/s, as before the first vote (12.4); with the most, 15.4; with none at all
 * ("no request", valid clear: what Linux sends for nothing) 0.2 -- the memory at its floor, and the
 * loader's USB transfers at 8 MB/s instead of 30. So the firmware had a vote of its own in our name,
 * of that middle range, and one from the middle of it is left.
 */
#define BCM_COMMIT              (1u << 30)
#define BCM_VALID               (1u << 29)
#define BCM_VOTE(x, y)          (BCM_COMMIT | BCM_VALID | ((uint32_t)(x) & 0x3fff) << 14 | ((uint32_t)(y) & 0x3fff))
#define TCS_REG(reg)            (ddr_rsc + 0xd00 + (reg))       /* command slot set 0, an "active" one */
#define BCM_ACV_APPS            8
#define DDR_REST                1024            /* the vote left for the loader (ddr_rest=N); see hakios_ddr_quiesce() */

static vm_offset_t ddr_rsc;
static uint32_t ddr_mc0, ddr_sh0, ddr_acv;
static bool ddr_voted;
static uint32_t ddr_on_vote;     /* the vote made at boot, for hakios_screen_power() to put back */

static uint32_t
cmd_db_address(const char *name)
{
	const struct cmd_db_header *db = (const struct cmd_db_header *)ml_io_map_wcomb(CMD_DB_PHYS, CMD_DB_SIZE);
	char id[8] = { 0 };

	if (db->magic[0] != 0xdb || db->magic[1] != 0x30 || db->magic[2] != 0x03 || db->magic[3] != 0x0c) {
		return 0;
	}
	strlcpy(id, name, sizeof(id));
	for (unsigned s = 0; s < 8; s++) {
		const struct cmd_db_slave *slave = &db->slave[s];
		const struct cmd_db_entry *entry = (const struct cmd_db_entry *)(db->data + slave->header_offset);

		if (slave->id != CMD_DB_BCM || slave->header_offset >= CMD_DB_SIZE - 0x1000 || slave->count > 512) {
			continue;
		}
		for (unsigned i = 0; i < slave->count; i++) {
			if (memcmp(entry[i].id, id, sizeof(id)) == 0) {
				return entry[i].address;
			}
		}
	}
	return 0;
}

/* Up to three writes through command slot set 0, and the wait until RPMh has done them (as bsd/dev/hakios.goodix.c) */
static bool
ddr_rpmh_write(const uint32_t *address, const uint32_t *data, unsigned count)
{
	uint32_t irq_enable = *(volatile uint32_t *)TCS_REG(0x00);
	bool done = false;

	for (int i = 0; *(volatile uint32_t *)TCS_REG(0x18) == 0; i++) {
		if (i > 2000) {
			tell("ddr: RPMh: the command slots stay busy\n");
			return false;
		}
		delay_for_interval(100, NSEC_PER_USEC);
	}
	*(volatile uint32_t *)TCS_REG(0x14) &= ~(1u << 24);
	*(volatile uint32_t *)TCS_REG(0x14) &= ~(1u << 16);
	*(volatile uint32_t *)TCS_REG(0x08) = 1;
	for (unsigned i = 0; i < count; i++) {
		*(volatile uint32_t *)TCS_REG(0x30 + 20 * i) = 0x10008 | 0x100;        /* a 4-byte write, with a response */
		*(volatile uint32_t *)TCS_REG(0x34 + 20 * i) = address[i];
		*(volatile uint32_t *)TCS_REG(0x38 + 20 * i) = data[i];
	}
	*(volatile uint32_t *)TCS_REG(0x10) = (1u << count) - 1;
	*(volatile uint32_t *)TCS_REG(0x1c) = (1u << count) - 1;
	*(volatile uint32_t *)TCS_REG(0x00) = irq_enable | 1;
	*(volatile uint32_t *)TCS_REG(0x14) = 1u << 16;
	*(volatile uint32_t *)TCS_REG(0x14) = 1u << 16 | 1u << 24;
	for (int i = 0; i < 2000 && !done; i++) {
		done = (*(volatile uint32_t *)TCS_REG(0x04) & 1) != 0;
		if (!done) {
			delay_for_interval(100, NSEC_PER_USEC);
		}
	}
	*(volatile uint32_t *)TCS_REG(0x14) &= ~(1u << 24);
	*(volatile uint32_t *)TCS_REG(0x14) &= ~(1u << 16);
	*(volatile uint32_t *)TCS_REG(0x1c) = 0;
	*(volatile uint32_t *)TCS_REG(0x10) = 0;
	*(volatile uint32_t *)TCS_REG(0x08) = 1;
	*(volatile uint32_t *)TCS_REG(0x00) = irq_enable;
	if (!done) {
		tell("ddr: RPMh: no answer to the vote\n");
	}
	return done;
}

static bool
ddr_vote(uint32_t vote)
{
	uint32_t address[3] = { ddr_mc0, ddr_sh0, ddr_acv };
	uint32_t data[3] = { BCM_VOTE(vote, vote), BCM_VOTE(vote, vote), BCM_VOTE(0, BCM_ACV_APPS) };

	return ddr_rpmh_write(address, data, 3);
}

static void
ddr_raise(void)
{
	uint32_t vote = 0x3fff;

	PE_parse_boot_argn("ddr_vote", &vote, sizeof(vote));
	ddr_mc0 = cmd_db_address("MC0");
	ddr_sh0 = cmd_db_address("SH0");
	ddr_acv = cmd_db_address("ACV");
	if (ddr_mc0 == 0 || ddr_sh0 == 0 || ddr_acv == 0 || vote == 0 || vote > 0x3fff) {
		tell("ddr: no vote (MC0 %#x, SH0 %#x, ACV %#x, vote %u)\n", ddr_mc0, ddr_sh0, ddr_acv, vote);
		return;
	}
	ddr_rsc = ml_io_map(RSC_PHYS, RSC_SIZE);
	ddr_voted = ddr_vote(vote);
	ddr_on_vote = vote;             /* (what hakios_screen_power() puts back when the display comes on) */
	tell("ddr: memory bandwidth vote %u on MC0 (%#x) and SH0 (%#x)%s\n", vote, ddr_mc0, ddr_sh0, ddr_voted ? "" : ": FAILED");
}

/* On the way back to the loader (osfmk/arm64/loader_return.c: loader_return(), whatever the reason; the other processors are stopped) */
void hakios_ddr_quiesce(void);

void
hakios_ddr_quiesce(void)
{
	uint32_t address[2] = { ddr_mc0, ddr_sh0 };
	uint32_t rest = DDR_REST, data[2];
	bool done;

	if (!ddr_voted) {
		return;
	}
	ddr_voted = false;
	PE_parse_boot_argn("ddr_rest", &rest, sizeof(rest));
	rest = MIN(rest, 0x3fff);
	data[0] = data[1] = rest != 0 ? BCM_VOTE(rest, rest) : BCM_COMMIT;     /* 0: no request */
	done = ddr_rpmh_write(address, data, 2);
	tell("ddr: memory bandwidth vote %u for the loader: %s\n", rest, done ? "done" : "FAILED");
}

/*
 * The display's power, as iOS asks for it (iokit/Kernel/MiniIOMobileFramebuffer.cpp, kFBMethodRequestPowerChange).
 * With the screen off nothing wants the cores at their top nor the memory at its widest, and nothing else ever
 * lowers either (cpufreq=1 raises them once and for all, see above; the thermal service steps in only at 95 C):
 * the phone stayed hot in a pocket. So, off: each group at most at the fastest row of its table that is not
 * above screen_off_mhz (default 1000), and the memory's vote down to ddr_off (default DDR_REST, what the loader
 * is left with -- which keeps the panel's scan-out fed, the loader shows a picture with it); on: both as they
 * were. The vote goes through umi_rpmh (umi_rpmh_bcm_vote): at boot ddr_raise() has the command slots to
 * itself, by now the GPU's, the cameras' and the radios' votes share them under umi_rpmh's lock.
 * Boot-arg screen_power=0: none of this.
 */
int umi_rpmh_bcm_vote(const char *res, unsigned vote_x, unsigned vote_y);

/* the display is off (as iOS last asked): for whoever polls for a person -- the touch screen looks less often then */
volatile bool hakios_screen_off;

void
hakios_screen_power(bool on)
{
	static bool was_off;
	uint32_t enabled = 1, mhz = 1000, off_vote = DDR_REST, vote;
	int rows[EPSS_DOMAINS] = { -1, -1, -1 };
	int error = 0;

	hakios_screen_off = !on;
	if (on) {
		wakeup((event_t)&hakios_screen_off);    /* (12-06: touch_dark_stop -- a touch poll asleep for the dark) */
	}
	PE_parse_boot_argn("screen_power", &enabled, sizeof(enabled));
	if (!enabled || on == !was_off) {
		return;
	}
	was_off = !on;
	PE_parse_boot_argn("screen_off_mhz", &mhz, sizeof(mhz));
	PE_parse_boot_argn("ddr_off", &off_vote, sizeof(off_vote));
	lck_spin_lock(&cpufreq_lock);
	for (uint32_t d = 0; d < EPSS_DOMAINS; d++) {
		if (epss_top[d] < 0) {
			continue;
		}
		screen_row[d] = 0x7fffffff;
		if (!on) {
			screen_row[d] = 0;
			for (int r = 0; r <= epss_top[d]; r++) {
				if (epss_khz[d][r] <= mhz * 1000) {
					screen_row[d] = r;
				}
			}
		}
		rows[d] = apply_row_locked(d);
	}
	lck_spin_unlock(&cpufreq_lock);
	vote = on ? ddr_on_vote : MIN(off_vote, 0x3fff);
	if (ddr_voted && vote != 0) {
		error = umi_rpmh_bcm_vote("MC0", vote, vote);
		if (error == 0) {
			error = umi_rpmh_bcm_vote("SH0", vote, vote);
		}
	}
	tell("power: the display %s: cores at rows %d %d %d (%u %u %u MHz), memory vote %u%s\n", on ? "on" : "off",
	    rows[0], rows[1], rows[2], hakios_cpufreq_khz(0, rows[0]) / 1000, hakios_cpufreq_khz(1, rows[1]) / 1000,
	    hakios_cpufreq_khz(2, rows[2]) / 1000, ddr_voted ? vote : 0, error ? ": the vote FAILED" : "");
}

void
hakios_cpufreq_init(void)
{
	const ml_topology_info_t *topology = ml_get_topology_info();
	uint32_t enabled = 0, cores[EPSS_DOMAINS] = { 0 }, before, here;

	load_start();
	psci_idle_start();              /* (boot-arg cpu_suspend=MASK: cores powered down in idle; nothing without it) */
	enabled = 2;
	PE_parse_boot_argn("ddr", &enabled, sizeof(enabled));
	if (enabled == 1) {
		ddr_look();
		ddr_slots();
	} else if (enabled == 2 && cpufreq_wanted()) {
		ddr_raise();
	}
	enabled = 0;
	if (!PE_parse_boot_argn("cpufreq", &enabled, sizeof(enabled)) || !enabled) {
		return;
	}
	for (unsigned int i = 0; i < topology->num_cpus; i++) {
		cores[domain_of(topology->cpus[i].phys_id)]++;
	}
	/* (whichever core this thread happens to be on, and stays on or not: it only goes to the log) */
	here = (uint32_t)(__builtin_arm_rsr64("MPIDR_EL1") >> 8) & 0xff;
	before = loop_speed();
	for (uint32_t domain = 0; domain < EPSS_DOMAINS; domain++) {
		if (cores[domain] != 0) {
			raise_domain(domain, cores[domain]);
		}
	}
	printf("cpufreq: on core %u a loop ran at %u, now at %u\n", here, before, loop_speed());
	if (PE_parse_boot_argn("cpugov", &enabled, sizeof(enabled)) && enabled) {
		thread_t thread;

		if (kernel_thread_start(gov_thread, NULL, &thread) == KERN_SUCCESS) {
			thread_set_thread_name(thread, "cpufreq:gov_thread");
			thread_deallocate(thread);
		}
	}
	enabled = 0;
	if (PE_parse_boot_argn("membench", &enabled, sizeof(enabled)) && enabled == 1) {
		memory_bench();
	} else if (enabled == 2) {
		thread_t thread;

		if (kernel_thread_start(bench_all, NULL, &thread) == KERN_SUCCESS) {
			thread_set_thread_name(thread, "cpufreq:bench_all");
			thread_deallocate(thread);
		}
	}
}

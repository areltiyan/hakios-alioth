/*
 * /dev/hakios-touch: a queue of touch samples (see sys/hakios.input.h).
 */
#include <kern/clock.h>
#include <kern/locks.h>
#include <kern/thread_call.h>
#include <libkern/libkern.h>
#include <miscfs/devfs/devfs.h>
#include <sys/conf.h>
#include <sys/errno.h>
#include <sys/proc.h>
#include <sys/hakios.input.h>
#include <sys/param.h>
#include <sys/systm.h>
#include <sys/sysctl.h>
#include <sys/uio.h>
#include <pexpert/pexpert.h>
#include <vm/memory_types.h>

#define TOUCH_QUEUE     512             /* records; a power of two */

/*
 * Boot-arg touch_lat=1: for measuring how long a touch takes to reach the panel, a line for every
 * sample posted ("tl: p TYPE FINGER X Y at US", the time in microseconds of mach_absolute_time),
 * to be matched with the window server's lines about reading it (userland/src/inject.c), drawing
 * (eagl.c) and the display driver's about the frame (MiniIOMobileFramebuffer.cpp): see
 * tools/latency.py.
 */
static uint32_t touch_lat = 2;          /* 2: not yet looked up */

extern void loader_log_line(const char *line);

/*
 * A "tl:" line, for the kernel's drivers: into the loader's log as it is written -- the kernel's own
 * log keeps only the last of a run, and a live look at the loader's (XL_FOLLOW) then misses nothing.
 */
void hakios_tl(const char *format, ...) __printflike(1, 2);

void
hakios_tl(const char *format, ...)
{
	char line[192];
	va_list list;

	va_start(list, format);
	vsnprintf(line, sizeof(line), format, list);
	va_end(list);
	loader_log_line(line);
}

static bool
latency_lines(void)
{
	if (touch_lat == 2) {
		uint32_t on = 0;

		touch_lat = PE_parse_boot_argn("touch_lat", &on, sizeof(on)) && on != 0;
	}
	return touch_lat != 0;
}

static LCK_GRP_DECLARE(touch_lck_grp, "hakios-touch");
static LCK_MTX_DECLARE(touch_lock, &touch_lck_grp);
static struct hakios_touch touch_queue[TOUCH_QUEUE];
static uint32_t touch_head, touch_tail;        /* read from head, add at tail */

/*
 * The way out when nothing else is at hand: five fingers held on the screen for a second and a
 * half end the run -- control goes back to the loader, as when loader_return_after expires.
 * Only a driver's fingers count, not samples a program writes to the device. Boot-arg touch_exit=0:
 * not at all -- the release's (tools/mkrelease.py), where a hand on Sensor Check's touch pad ended
 * iOS (2026-11-02) and a reboot is the way back anyway.
 */
#define EXIT_FINGERS    5
#define EXIT_HOLD_MS    1500

extern void loader_return(void);

static thread_call_t exit_call;
static uint32_t fingers_down;           /* one bit for each finger a driver says is down */

/*
 * (2026-12-02) The run's end from here (five fingers, kern.hakios.leave) as loader_return_after's and the host's "stop"
 * have it: the DSPs stopped in order from a thread that may wait -- each asked to stop and acknowledging it before
 * TrustZone shuts it down -- not only at loader_return()'s quiesce (interrupts off, a short wait). Until now the five
 * fingers stopped the GPU only: the audio DSP then often went without acknowledging, and the next kernel of the session
 * does not start such a one again (hakios.adsp.c step_header: no sound, run 235328 after 231252's five fingers); and
 * both resets of a session's next kernel 30-40 s in (runs 204150, 220045) came after a five-finger end.
 */
extern void hakios_var_save_on_return(void);
extern void hakios_wifi_stop(void);
extern void hakios_adsp_stop(void);
extern void hakios_slpi_stop(void);
extern void hakios_mpss_stop(void);

static void
orderly_return(void)
{
	hakios_var_save_on_return();
	hakios_adreno_stop();
	hakios_wifi_stop();
	hakios_adsp_stop();
	hakios_slpi_stop();
	hakios_mpss_stop();
	loader_return();
}

static void
exit_hold_elapsed(__unused thread_call_param_t p0, __unused thread_call_param_t p1)
{
	printf("\n--- %d fingers held on the screen for %d ms: back to the loader ---\n", EXIT_FINGERS, EXIT_HOLD_MS);
	orderly_return();
}

/* With touch_lock held. */
static void
count_fingers(uint32_t type, uint32_t finger)
{
	int before = __builtin_popcount(fingers_down), now;
	uint64_t deadline;

	if (finger >= 32 || exit_call == NULL || (type != HAKIOS_TOUCH_DOWN && type != HAKIOS_TOUCH_UP)) {
		return;
	}
	if (type == HAKIOS_TOUCH_DOWN) {
		fingers_down |= 1u << finger;
	} else {
		fingers_down &= ~(1u << finger);
	}
	now = __builtin_popcount(fingers_down);
	if (now >= EXIT_FINGERS && before < EXIT_FINGERS) {
		clock_interval_to_deadline(EXIT_HOLD_MS, NSEC_PER_MSEC, &deadline);
		thread_call_enter_delayed(exit_call, deadline);
	} else if (now < EXIT_FINGERS && before >= EXIT_FINGERS) {
		thread_call_cancel(exit_call);
	}
}

/*
 * Finger moves in step with the panel (boot-arg touch_sync=1, default 0; touch_sync_lead=US, default 2500): a
 * driver's move is held, the newest of each finger kept, and handed on TOUCH_SYNC_LEAD before the panel's next
 * TE (hakios_display_next_te(), the display driver's). The digitizer reports every 8.0 ms and the panel shows a
 * frame every 8.245: what a move changed was committed at a phase that drifted through CoreAnimation's frame
 * clock, and a commit that came just after a frame began waited a whole refresh -- about half the frames of a
 * drag 16 ms apart, with the render server idle and the commit in hand (tools/prof/gap_cause.py). A finger
 * coming down or lifting is handed on at once, after the moves held for it. Measured (2026-10-30, rc.jobs.k40fps):
 * the moves did arrive every 8.25 ms at the chosen phase, with a lead of 2.5 or 6 ms, and the share of frames
 * at the 120 Hz pace did not change (45-49%): SpringBoard's commits come in bursts of their own (its main thread
 * busy at times), not in step with the touches. So it is off by default.
 */
#define TOUCH_FINGERS   10
static uint32_t touch_sync = 2, touch_sync_lead = 2500;        /* (2: not yet looked up) */
static struct { bool held; uint32_t x, y; } touch_held[TOUCH_FINGERS];
static thread_call_t touch_sync_call;
static bool touch_sync_armed;
extern uint64_t hakios_display_next_te(uint64_t now);
static void touch_enqueue(uint32_t type, uint32_t finger, uint32_t x, uint32_t y, bool from_driver);

/* With touch_lock held: the moves held for one finger (or all, finger >= TOUCH_FINGERS) into the queue. */
static bool
touch_release(uint32_t finger)
{
	bool any = false;

	for (uint32_t f = 0; f < TOUCH_FINGERS; f++) {
		if (touch_held[f].held && (finger >= TOUCH_FINGERS || f == finger)) {
			touch_held[f].held = false;
			touch_enqueue(HAKIOS_TOUCH_MOVE, f, touch_held[f].x, touch_held[f].y, true);
			any = true;
		}
	}
	return any;
}

static void
touch_sync_elapsed(__unused thread_call_param_t p0, __unused thread_call_param_t p1)
{
	bool any;

	lck_mtx_lock(&touch_lock);
	touch_sync_armed = false;
	any = touch_release(TOUCH_FINGERS);
	lck_mtx_unlock(&touch_lock);
	if (any) {
		wakeup(&touch_queue);
	}
}

/* With touch_lock held: hold a driver's move until its moment; false if it is to go on now (no TE known, or off). */
static bool
touch_hold(uint32_t finger, uint32_t x, uint32_t y)
{
	uint64_t now = mach_absolute_time(), te, lead, deadline;

	if (touch_sync == 2) {
		touch_sync = 0;
		PE_parse_boot_argn("touch_sync", &touch_sync, sizeof(touch_sync));
		PE_parse_boot_argn("touch_sync_lead", &touch_sync_lead, sizeof(touch_sync_lead));
	}
	if (!touch_sync || finger >= TOUCH_FINGERS || touch_sync_call == NULL || (te = hakios_display_next_te(now)) == 0) {
		return false;
	}
	touch_held[finger].held = true;
	touch_held[finger].x = x;
	touch_held[finger].y = y;
	if (!touch_sync_armed) {
		nanoseconds_to_absolutetime((uint64_t)touch_sync_lead * NSEC_PER_USEC, &lead);
		deadline = te > lead ? te - lead : te;
		if (deadline <= now) {
			/* too late for this TE's moment: the next TE's (one period on) */
			uint64_t next = hakios_display_next_te(te);

			deadline = next > lead ? next - lead : next;
		}
		thread_call_enter_delayed_with_leeway(touch_sync_call, NULL, deadline, 0, THREAD_CALL_DELAY_LEEWAY | THREAD_CALL_DELAY_USER_CRITICAL);
		touch_sync_armed = true;
	}
	return true;
}

/* (mach_absolute_time()) the last touch or button: the CPU governor lifts the big cores for a while after it (hakios.cpufreq.c) */
volatile uint64_t hakios_input_at;
/* (hakios.cpufreq.c, boot-arg gov_idle: set while the governor naps until &hakios_input_at is woken) */
volatile bool hakios_gov_napping;
/* (hakios.adreno.c, boot-arg gpugov_idle: set while the GPU's governor waits on &hakios_gpu_gov_napping) */
volatile bool hakios_gpu_gov_napping;
extern void alioth_refresh_activity(void);     /* (alioth_dsi.c: a frame every TE again, if a still screen had fewer) */

static void
touch_post(uint32_t type, uint32_t finger, uint32_t x, uint32_t y, bool from_driver)
{
	hakios_input_at = mach_absolute_time();
	__atomic_thread_fence(__ATOMIC_SEQ_CST);        /* (the governor sets its flag, a fence, reads the time) */
	if (hakios_gov_napping) {
		wakeup((void *)(uintptr_t)&hakios_input_at);
	}
	if (hakios_gpu_gov_napping) {
		wakeup((void *)(uintptr_t)&hakios_gpu_gov_napping);
	}
	if (type == HAKIOS_TOUCH_DOWN) {
		alioth_refresh_activity();      /* (before the app has drawn anything: the frame after this is at full rate) */
	}
	lck_mtx_lock(&touch_lock);
	/* (a driver's moves and a program's alike: rwtouch's swipes stand for fingers in the frame-rate checks) */
	if (type == HAKIOS_TOUCH_MOVE && touch_hold(finger, x, y)) {
		lck_mtx_unlock(&touch_lock);
		return;
	}
	if (finger < TOUCH_FINGERS) {
		touch_release(finger);          /* (a finger's moves held go before its lifting) */
	}
	touch_enqueue(type, finger, x, y, from_driver);
	lck_mtx_unlock(&touch_lock);
	wakeup(&touch_queue);
}

/* With touch_lock held. */
static void
touch_enqueue(uint32_t type, uint32_t finger, uint32_t x, uint32_t y, bool from_driver)
{
	struct hakios_touch *t;

	if (touch_tail - touch_head == TOUCH_QUEUE) {
		touch_head++;                   /* nobody reads: drop the oldest */
	}
	t = &touch_queue[touch_tail++ % TOUCH_QUEUE];
	t->time = mach_absolute_time();
	if (latency_lines()) {
		uint64_t ns;

		absolutetime_to_nanoseconds(t->time, &ns);
		hakios_tl("tl: p %u %u %u %u at %llu\n", type, finger, x, y, ns / 1000);
	}
	t->type = type;
	t->finger = finger;
	t->x = x > 65535 ? 65535 : x;
	t->y = y > 65535 ? 65535 : y;
	if (from_driver) {
		count_fingers(type, finger);
	}
}

/*
 * (2026-12-05, the owner's battery run: "一摸屏幕它就亮") touch_wake=N: what a touch on the screen does while the panel
 * sleeps. iOS (the iPhone X's Tap to Wake) lights the screen at a touch, and checks for a pocket with the proximity
 * sensor, which the K40's port has not: in a pocket the screen came on again and again (run 113330: a wake about 4 s
 * after most blankings).
 *   0  none goes while the panel sleeps: the side
 *      button wakes it -- as an iPhone with Tap to Wake off, whose touch controller backboardd switches off
 *      ("digitizerEnabled: NO" in its log), a request this kernel does not take yet
 *   1  every touch goes to iOS (before 12-05)
 *   3  (the default since 2026-12-05, the owner's pick, with Tap to Wake off by default: inject_sb.c) iOS
 *      decides, as on an iPhone: every touch goes on to libhakios.dylib in backboardd (inject.c), which follows
 *      backboardd's TouchDetectionMode -- Settings > Accessibility > Touch > Tap to Wake off: nothing while the
 *      display is off; on: a tap (not any touch) wakes it
 *   2  a double tap wakes it: two short taps (each down and up within 300 ms, moved under 3 % of the screen), the
 *      second within 500 ms of the first and under 8 % from it; only that second tap goes to iOS (a down and an up)
 * A finger that was down before the panel slept goes on as it was (iOS saw it come); one that came while it slept
 * stays unseen to its end, even if the panel wakes meanwhile.
 */
extern bool alioth_panel_is_asleep(void);       /* (alioth_dsi.c) */
static uint32_t touch_wake = 3;
static struct { bool swallowed; uint64_t down_at; uint32_t x, y; } wake_finger[TOUCH_FINGERS];
static uint64_t wake_tap_at;                    /* the last short tap's end, while the panel slept (0: none) */
static uint32_t wake_tap_x, wake_tap_y;
static uint32_t wake_swallowed;                 /* touches kept from iOS since the last double tap */
#define WAKE_PASS       0
#define WAKE_SWALLOW    1
#define WAKE_TAP        2                       /* the double tap's second tap: a down and an up to iOS */

static uint32_t
wake_dist(uint32_t a, uint32_t b)
{
	return a > b ? a - b : b - a;
}

static int
touch_wake_gate(uint32_t type, uint32_t finger, uint32_t x, uint32_t y)
{
	uint64_t now, ns;
	bool tap;

	if (touch_wake == 1 || touch_wake == 3 || finger >= TOUCH_FINGERS) {
		return WAKE_PASS;
	}
	if (type == HAKIOS_TOUCH_DOWN) {
		wake_finger[finger].swallowed = alioth_panel_is_asleep();
		if (!wake_finger[finger].swallowed) {
			return WAKE_PASS;
		}
		wake_finger[finger].down_at = mach_absolute_time();
		wake_finger[finger].x = x;
		wake_finger[finger].y = y;
		wake_swallowed++;
		return WAKE_SWALLOW;
	}
	if (!wake_finger[finger].swallowed) {
		return WAKE_PASS;                       /* (down before the panel slept, or while it was on) */
	}
	if (type != HAKIOS_TOUCH_UP) {
		return WAKE_SWALLOW;
	}
	wake_finger[finger].swallowed = false;
	if (touch_wake != 2) {
		return WAKE_SWALLOW;
	}
	now = mach_absolute_time();
	absolutetime_to_nanoseconds(now - wake_finger[finger].down_at, &ns);
	tap = ns <= 300ull * NSEC_PER_MSEC && wake_dist(x, wake_finger[finger].x) < 65535 * 3 / 100 &&
	    wake_dist(y, wake_finger[finger].y) < 65535 * 3 / 100;
	if (!tap) {
		wake_tap_at = 0;
		return WAKE_SWALLOW;
	}
	if (wake_tap_at != 0) {
		absolutetime_to_nanoseconds(now - wake_tap_at, &ns);
		if (ns <= 500ull * NSEC_PER_MSEC && wake_dist(x, wake_tap_x) < 65535 * 8 / 100 &&
		    wake_dist(y, wake_tap_y) < 65535 * 8 / 100) {
			printf("hakios-touch: a double tap while the panel slept: on to iOS, to wake it (touch_wake=2; %u touches "
			    "kept from it since the last one)\n", wake_swallowed);
			wake_tap_at = 0;
			wake_swallowed = 0;
			return WAKE_TAP;
		}
	}
	wake_tap_at = now;
	wake_tap_x = x;
	wake_tap_y = y;
	return WAKE_SWALLOW;
}

void
hakios_touch_post(uint32_t type, uint32_t finger, uint32_t x, uint32_t y)
{
	switch (touch_wake_gate(type, finger, x, y)) {
	case WAKE_SWALLOW:
		return;
	case WAKE_TAP:
		touch_post(HAKIOS_TOUCH_DOWN, finger, x, y, true);
		touch_post(HAKIOS_TOUCH_UP, finger, x, y, true);
		return;
	default:
		touch_post(type, finger, x, y, true);
	}
}

static int
touch_open(__unused dev_t dev, __unused int flags, __unused int devtype, __unused struct proc *p)
{
	return 0;
}

static int
touch_close(__unused dev_t dev, __unused int flags, __unused int devtype, __unused struct proc *p)
{
	return 0;
}

static int
touch_read(__unused dev_t dev, struct uio *uio, __unused int ioflag)
{
	struct hakios_touch t;
	int error = 0, moved = 0;

	lck_mtx_lock(&touch_lock);
	while (touch_head == touch_tail) {
		error = msleep(&touch_queue, &touch_lock, PZERO | PCATCH, "hakios-touch", NULL);
		if (error) {
			lck_mtx_unlock(&touch_lock);
			return error;
		}
	}
	while (touch_head != touch_tail && uio_resid(uio) >= (user_ssize_t)sizeof(t)) {
		t = touch_queue[touch_head++ % TOUCH_QUEUE];
		lck_mtx_unlock(&touch_lock);
		error = uiomove((caddr_t)&t, sizeof(t), uio);
		lck_mtx_lock(&touch_lock);
		if (error) {
			break;
		}
		moved++;
	}
	lck_mtx_unlock(&touch_lock);
	return moved ? 0 : error;
}

static int
touch_write(__unused dev_t dev, struct uio *uio, __unused int ioflag)
{
	struct hakios_touch t;
	int error = 0;

	while (uio_resid(uio) >= (user_ssize_t)sizeof(t)) {
		error = uiomove((caddr_t)&t, sizeof(t), uio);
		if (error) {
			break;
		}
		if (t.type == HAKIOS_OUTPUT) {
			/* (to a driver, not queued: what iOS says the USB keyboards' lock lights are) */
			if (t.finger != HAKIOS_OUTPUT_USB_LEDS) {
				return EINVAL;
			}
			hakios_usbhid_set_leds(t.x);
			continue;
		}
		if (t.type < HAKIOS_TOUCH_DOWN || t.type > HAKIOS_BUTTON_UP) {
			return EINVAL;
		}
		touch_post(t.type, t.finger, t.x, t.y, false);
	}
	return error;
}

static const struct cdevsw touch_cdevsw = {
	.d_open = touch_open, .d_close = touch_close, .d_read = touch_read, .d_write = touch_write,
	.d_ioctl = eno_ioctl, .d_stop = eno_stop, .d_reset = eno_reset, .d_select = eno_select,
	.d_mmap = eno_mmap, .d_strategy = eno_strat, .d_type = 0
};

/*
 * (2026-12-01) For the computer when the loader's USB link is the kernel's -- usb=3 is in the daily line since then, and
 * with it the loader lends the controller for every run, its "oem screenshot" and "stop" with it. Through usbsh over
 * Apple's usbmux instead (tools/usbmux.py, tools/netshot.py; usbsh -l 2323 of the test roots, whose port usbmux.c
 * reaches on 127.0.0.1):
 *
 *   /dev/hakios-screen (root only): what the display shows. VIG0's source as alioth_dsi.c last wrote it (never the
 *     engine's registers: they may be unclocked with the display off), read only where the loader's screenshot reads,
 *     the display's reserved memory or the scan-out slots (fb_slots_pa=). A 32-byte header -- "HKSCREEN", then
 *     little-endian 32-bit version 1, width, height, row stride, 0, 0 -- and stride x height bytes, as the loader's.
 *   sysctl kern.hakios.leave=1 (root only): the run ends, as with five fingers held.
 */
extern int alioth_shown(uint64_t *phys, uint32_t *width, uint32_t *height, uint32_t *stride);
extern vm_offset_t ml_io_map_unmappable(vm_offset_t phys_addr, vm_size_t size, unsigned int flags);
extern void hakios_adreno_stop(void);

#define SCREEN_DISPLAY_LO       0x9C000000ULL           /* the display's reserved memory, as loader.c's oem screenshot */
#define SCREEN_DISPLAY_HI       0x9E300000ULL
#define SCREEN_SLOT_BYTES       0xC80000ULL             /* = kSlotBytes (MiniIOMobileFramebuffer.cpp) */
#define SCREEN_HEADER           32

static vm_offset_t screen_display_va, screen_slots_va;
static uint64_t screen_slots_pa, screen_slots_bytes;
static struct {
	vm_offset_t va;                 /* the frame's first byte, mapped */
	uint32_t width, height, stride;
	bool open;
} shot;
static LCK_MTX_DECLARE(shot_lock, &touch_lck_grp);

/* the frame VIG0 scans, mapped (write-combining, as the GPU's writes are read back): 0 if outside both places */
static vm_offset_t
screen_frame(uint32_t *width, uint32_t *height, uint32_t *stride)
{
	uint64_t pa, bytes;

	if (!alioth_shown(&pa, width, height, stride) || *width == 0 || *height == 0 || *stride < *width * 4) {
		return 0;
	}
	bytes = (uint64_t)*stride * *height;
	if (screen_display_va != 0 && pa >= SCREEN_DISPLAY_LO && pa + bytes <= SCREEN_DISPLAY_HI) {
		return screen_display_va + (vm_offset_t)(pa - SCREEN_DISPLAY_LO);
	}
	if (screen_slots_va != 0 && pa >= screen_slots_pa && pa + bytes <= screen_slots_pa + screen_slots_bytes) {
		return screen_slots_va + (vm_offset_t)(pa - screen_slots_pa);
	}
	return 0;
}

static int
screen_open(__unused dev_t dev, __unused int flags, __unused int type, struct proc *p)
{
	int error = 0;

	if (proc_suser(p) != 0) {
		return EPERM;   /* (root only, besides the node's 0600) */
	}
	lck_mtx_lock(&shot_lock);
	if (shot.open) {
		error = EBUSY;
	} else if ((shot.va = screen_frame(&shot.width, &shot.height, &shot.stride)) == 0) {
		error = ENXIO;          /* (nothing known shown, or outside the places it may be read) */
	} else {
		shot.open = true;
	}
	lck_mtx_unlock(&shot_lock);
	return error;
}

static int
screen_close(__unused dev_t dev, __unused int flags, __unused int mode, __unused struct proc *p)
{
	lck_mtx_lock(&shot_lock);
	shot.open = false;
	lck_mtx_unlock(&shot_lock);
	return 0;
}

static int
screen_read(__unused dev_t dev, struct uio *uio, __unused int ioflag)
{
	uint32_t header[SCREEN_HEADER / 4] = { 0, 0, 1, shot.width, shot.height, shot.stride, 0, 0 };   /* ("HKSCREEN" below) */
	uint64_t total = SCREEN_HEADER + (uint64_t)shot.stride * shot.height;
	int error = 0;

	memcpy(header, "HKSCREEN", 8);
	while (error == 0 && uio_resid(uio) > 0 && (uint64_t)uio_offset(uio) < total) {
		uint64_t at = (uint64_t)uio_offset(uio);
		uint64_t n = MIN((uint64_t)uio_resid(uio), at < SCREEN_HEADER ? SCREEN_HEADER - at : MIN(total - at, 65536));

		if (at < SCREEN_HEADER) {
			error = uiomove((char *)header + at, (int)n, uio);
		} else {
			error = uiomove((char *)(shot.va + (vm_offset_t)(at - SCREEN_HEADER)), (int)n, uio);
		}
	}
	return error;
}

static const struct cdevsw screen_cdevsw = {
	.d_open = screen_open, .d_close = screen_close, .d_read = screen_read, .d_write = eno_rdwrt,
	.d_ioctl = eno_ioctl, .d_stop = eno_stop, .d_reset = eno_reset, .d_select = eno_select,
	.d_mmap = eno_mmap, .d_strategy = eno_strat, .d_type = 0
};

static thread_call_t leave_call;

static void
leave_elapsed(__unused thread_call_param_t p0, __unused thread_call_param_t p1)
{
	printf("\n--- sysctl kern.hakios.leave=1: back to the loader ---\n");
	orderly_return();
}

SYSCTL_DECL(_kern_hakios);

static int
leave_sysctl(__unused struct sysctl_oid *oidp, __unused void *arg1, __unused int arg2, struct sysctl_req *req)
{
	int value = 0, error = sysctl_handle_int(oidp, &value, 0, req);

	if (error != 0 || req->newptr == USER_ADDR_NULL) {
		return error;
	}
	if (value == 1 && leave_call != NULL) {
		(void)thread_call_enter(leave_call);    /* (not from this thread: it is a program's, in a system call) */
	}
	return 0;
}

SYSCTL_PROC(_kern_hakios, OID_AUTO, leave, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED, NULL, 0, leave_sysctl, "I",
    "1: the run ends, back to the loader (as five fingers held)");

/*
 * (2026-12-06) What backboardd last asked of the touch screen, as libhakios sees it: 1 while its TouchDetectionMode is
 * 0xff (no touch wanted at all -- the display off with Tap to Wake off). Only touch_dark_stop=1 acts on it
 * (hakios.goodix.c: no look at the screen until the display is on again).
 */
volatile uint32_t hakios_touch_dark_idle;
SYSCTL_UINT(_kern_hakios, OID_AUTO, touch_dark_idle, CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED,
    (uint32_t *)(uintptr_t)&hakios_touch_dark_idle, 0, "1: iOS wants no touch now (TouchDetectionMode 0xff)");

static void
hakios_screen_init(void)
{
	int major = cdevsw_add(-1, &screen_cdevsw);
	uint64_t slots_pa = 0;
	uint32_t slots = 0;

	screen_display_va = ml_io_map_unmappable((vm_offset_t)SCREEN_DISPLAY_LO, SCREEN_DISPLAY_HI - SCREEN_DISPLAY_LO,
	    VM_WIMG_WCOMB);
	if (PE_parse_boot_argn("fb_slots_pa", &slots_pa, sizeof(slots_pa)) && slots_pa != 0 &&
	    PE_parse_boot_argn("fb_slots_more", &slots, sizeof(slots)) && slots > 0 && slots <= 4) {
		screen_slots_pa = slots_pa;
		screen_slots_bytes = slots * SCREEN_SLOT_BYTES;
		screen_slots_va = ml_io_map_unmappable((vm_offset_t)slots_pa, (vm_size_t)screen_slots_bytes, VM_WIMG_WCOMB);
	}
	leave_call = thread_call_allocate(leave_elapsed, NULL);
	if (major < 0 || devfs_make_node(makedev(major, 0), DEVFS_CHAR, UID_ROOT, GID_WHEEL, 0600, "hakios-screen") == NULL) {
		printf("hakios-screen: cannot create the device\n");
	}
}

extern void umi_touch_init(void);
extern void umi_keys_init(void);
extern void hakios_prof_init(void);

void
hakios_input_init(void)
{
	int major = cdevsw_add(-1, &touch_cdevsw);
	uint32_t touch_exit = 1;

	if (major < 0 || devfs_make_node(makedev(major, 0), DEVFS_CHAR, UID_ROOT, GID_WHEEL, 0666, "hakios-touch") == NULL) {
		printf("hakios-touch: cannot create the device\n");
	}
	PE_parse_boot_argn("touch_exit", &touch_exit, sizeof(touch_exit));
	PE_parse_boot_argn("touch_wake", &touch_wake, sizeof(touch_wake));
	if (touch_wake > 3) {
		touch_wake = 3;
	}
	printf("hakios-touch: touch_wake=%u: %s while the panel sleeps\n", touch_wake,
	    touch_wake == 1 ? "every touch goes to iOS (it lights the screen)" : touch_wake == 3 ?
	    "iOS decides (backboardd's TouchDetectionMode: Settings, Tap to Wake)" : touch_wake == 2 ?
	    "a double tap wakes it, other touches are kept from iOS" : "touches are kept from iOS (the side button wakes it)");
	if (touch_exit) {
		exit_call = thread_call_allocate(exit_hold_elapsed, NULL);
	} else {
		printf("hakios-touch: five fingers held do not end the run (touch_exit=0)\n");
	}
	touch_sync_call = thread_call_allocate_with_priority(touch_sync_elapsed, NULL, THREAD_CALL_PRIORITY_HIGH);
	hakios_screen_init();
	hakios_cpufreq_init();
	hakios_virtio_input_init();
	umi_touch_init();
	umi_keys_init();
	hakios_goodix_init();
	hakios_buttons_init();
	hakios_battery_init();
	hakios_thermal_init();
	hakios_ufs_init();
	hakios_net_init();
	hakios_adreno_init();
	hakios_wifi_init();
	hakios_adsp_init();
	hakios_slpi_init();          /* (slpi=1: the sensor DSP, hakios.slpi.c) */
	{
		extern void alioth_mdm_init(void);
		alioth_mdm_init();   /* (mdm_step=N: the SDX55 modem's first steps, alioth_mdm.c) */
	}
	hakios_mpss_init();
	hakios_usb_init();
	{
		extern void hakios_otg_init(void);
		hakios_otg_init();     /* (otg=N: USB host mode, hakios.otg.c) */
	}
	{
		extern void hakios_nfc_init(void);
		hakios_nfc_init();     /* (nfc=N: the NFC chip, hakios.nfc.c) */
	}
	hakios_prof_init();     /* boot-arg prof=1: osfmk/arm64/hakios_prof.c */
}

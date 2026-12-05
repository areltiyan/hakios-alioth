/*
 * USB host mode for the Redmi K40 (otg=3, hakios.otg.c): the DWC3 as an xHCI, driven by libpayload's USB stack
 * (hakios.lp.*.c, coreboot, BSD-3), in a thread of its own that polls -- the controller's interrupt stays masked, as
 * in device mode (hakios.usb.c). A keyboard or a mouse on it is hakios.usbhid.c's. (2026-12-01)
 *
 * Only with the controller lent by the loader (usb=2 on its command line: it then stops its own link and adds
 * usbfree=1), and then hakios.usb.c leaves it to this file (no serial port of the kernel's this run). The port gives
 * power by itself once otg=2's dual role finds a device (the PMIC's Type-C hardware switches the 5 V).
 *
 * Here: libpayload's environment (hakios.lp.h): kernel memory for its structures and a DMA pool for what the
 * controller reads and writes -- 2 MB, physically contiguous, below 4 GB (libpayload's rings carry 32-bit pointers),
 * mapped write-combining so that neither side needs a cache operation; the USB controller's SMMU stream is left
 * untranslated by the firmware, so the controller gets physical addresses. Then, once the port has been free (the
 * computer's cable out, otg=2's dual role on), the controller into host mode (switch_to_host(): the device side
 * stopped, a core soft reset, the UTMI clock as the PIPE clock, GCTL's port capability to host, the PHYs kept out of
 * suspend, the Qualcomm wrapper's VBUS override off). At the run's end (hakios_usbhost_quiesce(), from
 * loader_return() before hakios_usb_quiesce()): the xHCI halted, a core soft reset, everything as found, and the
 * loader, which lent the controller, starts its own link again from scratch.
 *
 * Boot-args: otg=3 (with usb=2); otg_debug=1 has libpayload say what it does; otg_poll_us=N the polling interval
 * (default 2000); otg_step_ms=N (up to 5000): N ms after each line of the switch and of the stack's first 10 s.
 */
#include <stdarg.h>
#include <kern/clock.h>
#include <kern/kalloc.h>
#include <kern/thread.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <mach/vm_param.h>
#include <machine/machine_routines.h>
#include <pexpert/pexpert.h>
#include <vm/memory_types.h>
#include <vm/vm_kern.h>
#include <sys/systm.h>

#include "hakios.lp.usb.h"

extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);
extern uint64_t kvtophys(vm_offset_t va);
extern vm_offset_t ml_io_map_unmappable(vm_offset_t phys_addr, vm_size_t size, unsigned int flags);
extern kern_return_t thread_terminate(thread_t thread);
extern void loader_log_putc(char c);
extern void thread_set_thread_name(thread_t thread, const char *name);

int usb_exit(void);             /* (libpayload's, in its libpayload.h, not taken over: hakios.lp.usb.c) */
int hakios_usbhost_start(bool automatic_roles);
void hakios_usbhost_quiesce(void);
void hakios_usbhost_counts(uint64_t *reports, uint64_t *keys, uint64_t *moves);

unsigned lp_debugging;
static volatile bool leaving;
static volatile bool stepping;          /* the switch to host mode and its first seconds (otg_step_ms) */
static uint32_t step_ms;
static thread_t host_thread_self;       /* (only that thread waits after a line: never a caller holding a lock) */
static bool host_running;               /* (the start went through: the thread runs) */
static char last_line[200];

const char *hakios_usbhost_refusal(void);

/* the last line said before the start went wrong (hakios.otg.c says it again once the port is free: by then the
 * run's log over Wi-Fi is going, and the message buffer no longer has the kernel's start) */
const char *
hakios_usbhost_refusal(void)
{
	return host_running ? "" : last_line;
}

/* every line into the loader's log as well, and to the console while it may be written (not at the run's end) */
void
lp_say(const char *format, ...)
{
	char line[300];
	va_list list;

	va_start(list, format);
	vsnprintf(line, sizeof(line), format, list);
	va_end(list);
	if (!host_running) {
		strlcpy(last_line, line, sizeof(last_line));    /* (why the start failed, said again later: refusal()) */
	}
	for (const char *c = line; *c != 0; c++) {
		loader_log_putc(*c);
	}
	if (!leaving && ml_get_interrupts_enabled()) {
		printf("%s", line);
		if (stepping && step_ms != 0 && current_thread() == host_thread_self) {
			delay((int)step_ms * 1000);     /* (otg_step_ms: the line out over Wi-Fi before the next step) */
		}
	}
}

/* ---- memory: kernel memory for structures, the pool for what the controller touches ------------------------------ */

void *
lp_malloc(size_t size)
{
	uint64_t *block = kalloc_data(size + 16, Z_WAITOK | Z_ZERO);

	if (block == NULL) {
		return NULL;
	}
	block[0] = size;
	return block + 2;
}

void *
lp_calloc(size_t count, size_t size)
{
	return count != 0 && size > SIZE_MAX / count ? NULL : lp_malloc(count * size);
}

/*
 * The pool: as large as can be had in one piece below 4 GB, 2 MB down to 128 KB (12-01 run 205547: no 2 MB there --
 * the K40's kernel has memory from 3 GB up, and the 2.2 GB root image sits on all of it above 3.125 GB, so only the
 * window's first 128 MB are below 4 GB; libpayload uses some 200 KB: its 64 KB bounce buffer, rings, contexts).
 */
#define POOL_MAX                (2u << 20)
#define POOL_MIN                (128u << 10)
#define POOL_BYTES              pool_bytes
#define GRANULE                 64u
#define GRANULES                (pool_bytes / GRANULE)

static vm_offset_t pool_va;
static uint64_t pool_pa;
static uint32_t pool_bytes;
static uint8_t pool_used[POOL_MAX / GRANULE / 8];
static uint16_t pool_run[POOL_MAX / GRANULE];   /* at a block's first granule: how many it has */
static uint32_t pool_peak;

static bool
in_pool(const volatile void *pointer)
{
	return pool_va != 0 && (vm_offset_t)pointer >= pool_va && (vm_offset_t)pointer < pool_va + POOL_BYTES;
}

static bool
granule_used(uint32_t g)
{
	return pool_used[g / 8] & (1u << (g % 8));
}

static void
granules_mark(uint32_t first, uint32_t count, bool used)
{
	for (uint32_t g = first; g < first + count; g++) {
		if (used) {
			pool_used[g / 8] |= (uint8_t)(1u << (g % 8));
		} else {
			pool_used[g / 8] &= (uint8_t)~(1u << (g % 8));
		}
	}
}

void *
lp_dma_memalign(size_t align, size_t size)
{
	uint32_t count = (uint32_t)((size + GRANULE - 1) / GRANULE), step;

	if (pool_va == 0 || size == 0 || size > POOL_BYTES || count > UINT16_MAX) {
		return NULL;
	}
	align = align < GRANULE ? GRANULE : align;
	if (align & (align - 1)) {
		return NULL;
	}
	/* (aligned as the controller sees it, by the physical address; the pool begins on a page) */
	step = (uint32_t)(align / GRANULE);
	for (uint32_t first = (uint32_t)(((pool_pa + align - 1) & ~(uint64_t)(align - 1)) - pool_pa) / GRANULE;
	    first + count <= GRANULES; first += step) {
		uint32_t g = first;

		while (g < first + count && !granule_used(g)) {
			g++;
		}
		if (g == first + count) {
			granules_mark(first, count, true);
			pool_run[first] = (uint16_t)count;
			if (first + count > pool_peak) {
				pool_peak = first + count;
			}
			memset((void *)(pool_va + (vm_offset_t)first * GRANULE), 0, (size_t)count * GRANULE);
			return (void *)(pool_va + (vm_offset_t)first * GRANULE);
		}
	}
	lp_say("usbhost: the DMA pool has no %lu bytes aligned to %lu left\n", (unsigned long)size, (unsigned long)align);
	return NULL;
}

void
lp_free(void *pointer)
{
	if (pointer == NULL) {
		return;
	}
	if (in_pool(pointer)) {
		uint32_t first = (uint32_t)(((vm_offset_t)pointer - pool_va) / GRANULE);

		if (pool_run[first] != 0) {
			granules_mark(first, pool_run[first], false);
			pool_run[first] = 0;
		}
		return;
	}
	uint64_t *block = (uint64_t *)pointer - 2;

	kfree_data(block, block[0] + 16);
}

int
lp_dma_coherent(const void *pointer)
{
	return in_pool(pointer);
}

uintptr_t
lp_virt_to_phys(const volatile void *pointer)
{
	static unsigned said;

	if (in_pool(pointer)) {
		return (uintptr_t)(pool_pa + ((vm_offset_t)pointer - pool_va));
	}
	if (said++ < 4) {
		lp_say("usbhost: an address outside the DMA pool asked for the controller (%p): 0 given\n", pointer);
	}
	return 0;
}

void *
lp_phys_to_virt(uintptr_t address)
{
	if (pool_va != 0 && address >= pool_pa && address < pool_pa + POOL_BYTES) {
		return (void *)(pool_va + (vm_offset_t)(address - pool_pa));
	}
	return (void *)address;         /* (the controller's registers: already their virtual address) */
}

static bool
pool_init(void)
{
	vm_offset_t cached = 0;
	uint64_t given = 0;

	/*
	 * otg_pool_pa=PA (12-01): 2 MB the loader holds below 4 GB, outside XNU's memory -- for the tests, the second of
	 * its two scan-out slots, with the display given only the first (fb_slots_more=1 fb_slots_pa=<the loader's>):
	 * runs 205547 / 210556 found no 128 KB of the kernel's own below 4 GB. Cleaned out of the caches (the firmware's
	 * memory before), then used through the write-combining map only.
	 */
	if (PE_parse_boot_argn("otg_pool_pa", &given, sizeof(given)) && given != 0) {
		if ((given & 0xffffULL) != 0 || given + POOL_MAX > 0x100000000ULL || given >= 0xc0000000ULL) {
			lp_say("usbhost: otg_pool_pa=%#llx: not 64 KB aligned, or not 2 MB below 3 GB: no pool\n",
			    (unsigned long long)given);
			return false;
		}
		pool_pa = given;
		pool_bytes = POOL_MAX;
		if ((pool_va = ml_io_map_unmappable((vm_offset_t)pool_pa, pool_bytes, VM_WIMG_WCOMB)) == 0) {
			lp_say("usbhost: the DMA pool at %#llx could not be mapped\n", (unsigned long long)pool_pa);
			return false;
		}
		for (vm_offset_t line = pool_va; line < pool_va + pool_bytes; line += 64) {
			__asm__ volatile ("dc civac, %0" : : "r" (line));
		}
		__asm__ volatile ("dsb sy" ::: "memory");
		memset((void *)pool_va, 0, pool_bytes);
		__asm__ volatile ("dsb sy" ::: "memory");
		lp_say("usbhost: DMA pool: %u KB at %#llx (otg_pool_pa: the loader's memory), write-combining\n", pool_bytes >> 10,
		    (unsigned long long)pool_pa);
		return true;
	}
	for (pool_bytes = POOL_MAX; pool_bytes >= POOL_MIN; pool_bytes /= 2) {
		if (kmem_alloc_contig(kernel_map, &cached, pool_bytes, 0, (ppnum_t)(atop(0x100000000ULL) - 1), 0,
		    KMA_KOBJECT | KMA_ZERO | KMA_DATA, VM_KERN_MEMORY_IOKIT) == KERN_SUCCESS) {
			break;
		}
		lp_say("usbhost: no %u KB of memory in one piece below 4 GB\n", pool_bytes >> 10);
	}
	if (pool_bytes < POOL_MIN) {
		pool_bytes = 0;
		return false;
	}
	pool_pa = kvtophys(cached);
	if (pool_pa == 0 || pool_pa + POOL_BYTES > 0x100000000ULL) {
		lp_say("usbhost: the DMA pool is at %#llx, not below 4 GB\n", (unsigned long long)pool_pa);
		return false;
	}
	for (vm_offset_t line = cached; line < cached + POOL_BYTES; line += 64) {
		__asm__ volatile ("dc civac, %0" : : "r" (line));
	}
	__asm__ volatile ("dsb sy" ::: "memory");
	if ((pool_va = ml_io_map_unmappable((vm_offset_t)pool_pa, POOL_BYTES, VM_WIMG_WCOMB)) == 0) {
		lp_say("usbhost: the DMA pool could not be mapped uncached\n");
		return false;
	}
	lp_say("usbhost: DMA pool: %u KB at %#llx, write-combining\n", POOL_BYTES >> 10, (unsigned long long)pool_pa);
	return true;
}

/* ---- what libpayload asks the platform (no quirks known here; no generic driver) ---------------------------------- */

u32
usb_quirk_check(__unused u16 vendor, __unused u16 device)
{
	return USB_QUIRK_NONE;
}

u32
pci_quirk_check(__unused pcidev_t controller)
{
	return USB_QUIRK_NONE;
}

int
usb_interface_check(__unused u16 vendor, __unused u16 device)
{
	return -1;              /* (not a known device: the first interface, as libpayload does) */
}

void
usb_poll_prepare(void)
{
}

void
usb_generic_create(usbdev_t *dev)
{
	lp_say("usbhost: device %d (%04x:%04x) has no driver here\n", dev->address,
	    dev->descriptor ? dev->descriptor->idVendor : 0, dev->descriptor ? dev->descriptor->idProduct : 0);
}

void
usb_generic_remove(__unused usbdev_t *dev)
{
}

/* (12-02) usb_msc_init(): hakios.usbmsc.c, with usbmsc=1 (else the generic driver, as before) */
extern bool hakios_usbmsc_serve(void);
extern void hakios_usbmsc_stop(void);

/* ---- the controller ------------------------------------------------------------------------------------------------- */

#define GCC_BASE                0x00100000ull
#define GCC_USB30_PRIM_GDSCR    0xf004
#define GCC_USB30_PRIM_MASTER   0xf010
#define GCC_USB30_PRIM_SLEEP    0xf018
#define DWC3_BASE               0x0a600000ull
#define DWC3_GCTL               0xc110
#define GCTL_PRTCAP_MASK        (3u << 12)
#define GCTL_PRTCAP_HOST        (1u << 12)
#define GCTL_PRTCAP_DEVICE      (2u << 12)
#define DWC3_GSNPSID            0xc120
#define DWC3_DCTL               0xc704
#define DCTL_RUN_STOP           (1u << 31)
#define DWC3_DSTS               0xc70c
#define DSTS_DEVCTRLHLT         (1u << 22)
#define QSCRATCH_HS_PHY_CTRL    0xf8810         /* [20] UTMI_OTG_VBUS_VALID, [28] SW_SESSVLD_SEL */
#define HS_PHY_VBUS_OVERRIDE    ((1u << 20) | (1u << 28))
#define QSCRATCH_SS_PHY_CTRL    0xf8830         /* [24] LANE0_PWR_PRESENT */
#define SS_PHY_PWR_PRESENT      (1u << 24)
#define QSCRATCH_GENERAL_CFG    0xf8808         /* dwc3-qcom.c:35-38 */
#define PIPE_UTMI_CLK_SEL       (1u << 0)
#define PIPE3_PHYSTATUS_SW      (1u << 3)
#define PIPE_UTMI_CLK_DIS       (1u << 8)
#define DWC3_GSTS               0xc118          /* [1:0] CURMOD: 0 device, 1 host */
#define DWC3_GUSB2PHYCFG0       0xc200
#define GUSB2PHYCFG_SUSPHY      (1u << 6)
#define GUSB2PHYCFG_ENBLSLPM    (1u << 8)
#define DWC3_GUSB3PIPECTL0      0xc2c0
#define GUSB3PIPECTL_SUSPHY     (1u << 17)
#define DWC3_GEVNTSIZ0          0xc408
#define GEVNTSIZ_INTMASK        (1u << 31)
#define DWC3_DEVTEN             0xc708
#define GCTL_CORESOFTRESET      (1u << 11)
#define XHCI_USBCMD_OFFSET      0x00            /* (after CAPLENGTH) */
#define XHCI_USBSTS_OFFSET      0x04

extern bool hakios_otg_dual_role(void);

static vm_offset_t gcc, dwc;
static uint32_t gctl_found, hs_found, ss_found, cfg_found, u2_found, u3_found, devten_found, evsz_found;
static bool host_on, xhci_started;
static hci_t *host;
static uint32_t poll_us = 2000;
static uint64_t polls;

static inline uint32_t
rd(vm_offset_t address)
{
	uint32_t value = *(volatile uint32_t *)address;

	__asm__ volatile ("dmb oshld" ::: "memory");
	return value;
}

static inline void
wr(vm_offset_t address, uint32_t value)
{
	*(volatile uint32_t *)address = value;
	__asm__ volatile ("dsb osh" ::: "memory");
}

static bool
dwc_readable(void)
{
	return gcc != 0 && dwc != 0 && (rd(gcc + GCC_USB30_PRIM_GDSCR) & (1u << 31)) &&
	       !(rd(gcc + GCC_USB30_PRIM_MASTER) & (1u << 31)) && !(rd(gcc + GCC_USB30_PRIM_SLEEP) & (1u << 31));
}

/* a register's bits waited for, up to `us' microseconds, by spinning (also with interrupts off) */
static bool
wait_bits(vm_offset_t reg, uint32_t mask, uint32_t want, uint32_t us)
{
	uint64_t start = mach_absolute_time(), interval;

	nanoseconds_to_absolutetime((uint64_t)us * NSEC_PER_USEC, &interval);
	while ((rd(reg) & mask) != want) {
		if (mach_absolute_time() - start > interval) {
			return false;
		}
	}
	return true;
}

/*
 * GCTL.CORESOFTRESET around a role change: DWC_usb31 before 1.90a needs it (ours is 1.10a), held 100 ms for the
 * internal clocks (Linux core.c __dwc3_set_mode; UniXNU QcomDwc3.cpp setCoreRole). Also with interrupts off: delay()
 * spins then.
 */
static void
core_soft_reset(void)
{
	wr(dwc + DWC3_GCTL, rd(dwc + DWC3_GCTL) | GCTL_CORESOFTRESET);
	delay(100000);
	wr(dwc + DWC3_GCTL, rd(dwc + DWC3_GCTL) & ~GCTL_CORESOFTRESET);
}

/*
 * The UTMI clock as the core's PIPE clock (dwc3-qcom.c dwc3_qcom_select_utmi_clk; UniXNU selectUtmiClock when it has
 * no SuperSpeed PHY): the firmware runs this port at USB 2.0 only and its SuperSpeed PHY is not ours to start, and a
 * host core waiting for a PIPE clock that is not there may never come out of reset. `on' false: GENERAL_CFG as found.
 */
static void
utmi_as_pipe_clock(bool on)
{
	uint32_t v = rd(dwc + QSCRATCH_GENERAL_CFG);

	wr(dwc + QSCRATCH_GENERAL_CFG, v | PIPE_UTMI_CLK_DIS);
	delay(1000);
	wr(dwc + QSCRATCH_GENERAL_CFG, (on ? v | PIPE_UTMI_CLK_SEL | PIPE3_PHYSTATUS_SW : cfg_found) | PIPE_UTMI_CLK_DIS);
	delay(1000);
	wr(dwc + QSCRATCH_GENERAL_CFG, on ? (v | PIPE_UTMI_CLK_SEL | PIPE3_PHYSTATUS_SW) & ~PIPE_UTMI_CLK_DIS : cfg_found);
}

/*
 * Device -> host, as research/otg-plan-1130.md step 3 has it (Linux __dwc3_set_mode + dwc3-qcom, UniXNU's
 * setCoreRole/selectUtmiClock/vbusOverride), each step said (otg_step_ms=N: and N ms given to the log after each line,
 * so that one taken over Wi-Fi has it before the next step runs). 12-01 run 204150 (the first otg=3): with only the
 * last two of these steps, at the kernel's start, the phone was reset 34 s in, before any log.
 */
/*
 * (2026-12-06, PLAN W5; notes/usb-disk-drops-1206.md cause 3: on the 1:1 adapter 44 of 74 attach tries failed at high-
 * speed entry -- what a false HS disconnect looks like. No code of ours touches the HS PHY at 0x088e3000; it keeps what
 * the firmware left. alioth's device tree overrides its tuning 0x6c/0x70/0x74 = e5/fa/2c, and its 3.3 V supply, PM8150
 * L2, is voted by usb_pd=1 only.) Boot-arg usb_hsphy=N: 1 the PHY's tuning registers said at host mode's start (read
 * only); 2 that and L2 voted on (3.072 V, high power mode, as usb_pd=1 does). Writing the tuning is not done (whether it
 * needs the PHY's power-on reset is not known here). 0 / absent, the default: nothing.
 */
#define HS_PHY_BASE     0x088e3000UL
extern int umi_rpmh_pdphy_ldo(void);           /* (umi_rpmh.c: PM8150 L2 on at 3.072 V, high power mode) */
static uint32_t hsphy_mode;

static void
hs_phy_look(void)
{
	static vm_offset_t phy;

	if (hsphy_mode == 0) {
		return;
	}
	if (phy == 0) {
		phy = ml_io_map(HS_PHY_BASE, 0x1000);
	}
	if (phy == 0) {
		lp_say("usbhost: usb_hsphy: the HS PHY could not be mapped\n");
		return;
	}
	lp_say("usbhost: usb_hsphy: HS PHY tune 6c %#x 70 %#x 74 %#x 78 %#x (alioth's device tree: e5 fa 2c)\n", rd(phy + 0x6c),
	    rd(phy + 0x70), rd(phy + 0x74), rd(phy + 0x78));
	if (hsphy_mode >= 2) {
		static bool voted;

		if (!voted) {
			voted = true;
			lp_say("usbhost: usb_hsphy=2: PM8150 L2 (the HS PHY's 3.3 V) voted on: error %d\n", umi_rpmh_pdphy_ldo());
		}
	}
}

static bool
switch_to_host(void)
{
	gctl_found = rd(dwc + DWC3_GCTL);
	hs_found = rd(dwc + QSCRATCH_HS_PHY_CTRL);
	ss_found = rd(dwc + QSCRATCH_SS_PHY_CTRL);
	cfg_found = rd(dwc + QSCRATCH_GENERAL_CFG);
	u2_found = rd(dwc + DWC3_GUSB2PHYCFG0);
	u3_found = rd(dwc + DWC3_GUSB3PIPECTL0);
	devten_found = rd(dwc + DWC3_DEVTEN);
	evsz_found = rd(dwc + DWC3_GEVNTSIZ0);
	lp_say("usbhost: found GCTL %#x, GSTS %#x, DCTL %#x, DSTS %#x, GUSB2PHYCFG %#x, GUSB3PIPECTL %#x, GENERAL_CFG %#x, "
	    "HS_PHY_CTRL %#x, SS_PHY_CTRL %#x, DEVTEN %#x, GEVNTSIZ %#x\n", gctl_found, rd(dwc + DWC3_GSTS), rd(dwc + DWC3_DCTL),
	    rd(dwc + DWC3_DSTS), u2_found, u3_found, cfg_found, hs_found, ss_found, devten_found, evsz_found);
	host_on = true;                 /* (from here on the run's end puts it all back) */
	if (rd(dwc + DWC3_DCTL) & DCTL_RUN_STOP) {
		wr(dwc + DWC3_DCTL, rd(dwc + DWC3_DCTL) & ~DCTL_RUN_STOP);
		if (!wait_bits(dwc + DWC3_DSTS, DSTS_DEVCTRLHLT, DSTS_DEVCTRLHLT, 100000)) {
			lp_say("usbhost: step 1: the device side did not halt: no host mode\n");
			return false;
		}
	}
	wr(dwc + DWC3_DEVTEN, 0);
	wr(dwc + DWC3_GEVNTSIZ0, evsz_found | GEVNTSIZ_INTMASK);
	lp_say("usbhost: step 1: the device side stopped (DCTL %#x, DSTS %#x), its events off\n", rd(dwc + DWC3_DCTL),
	    rd(dwc + DWC3_DSTS));
	core_soft_reset();
	lp_say("usbhost: step 2: core soft reset held 100 ms (GCTL %#x)\n", rd(dwc + DWC3_GCTL));
	utmi_as_pipe_clock(true);
	lp_say("usbhost: step 3: the UTMI clock as the PIPE clock (GENERAL_CFG %#x)\n", rd(dwc + QSCRATCH_GENERAL_CFG));
	wr(dwc + DWC3_GCTL, (rd(dwc + DWC3_GCTL) & ~GCTL_PRTCAP_MASK) | GCTL_PRTCAP_HOST);
	delay(10000);
	lp_say("usbhost: step 4: port capability host (GCTL %#x, GSTS %#x)\n", rd(dwc + DWC3_GCTL), rd(dwc + DWC3_GSTS));
	wr(dwc + DWC3_GUSB2PHYCFG0, rd(dwc + DWC3_GUSB2PHYCFG0) & ~(GUSB2PHYCFG_SUSPHY | GUSB2PHYCFG_ENBLSLPM));
	wr(dwc + DWC3_GUSB3PIPECTL0, rd(dwc + DWC3_GUSB3PIPECTL0) & ~GUSB3PIPECTL_SUSPHY);
	lp_say("usbhost: step 5: PHYs kept out of suspend (GUSB2PHYCFG %#x, GUSB3PIPECTL %#x)\n", rd(dwc + DWC3_GUSB2PHYCFG0),
	    rd(dwc + DWC3_GUSB3PIPECTL0));
	wr(dwc + QSCRATCH_HS_PHY_CTRL, rd(dwc + QSCRATCH_HS_PHY_CTRL) & ~HS_PHY_VBUS_OVERRIDE);
	wr(dwc + QSCRATCH_SS_PHY_CTRL, rd(dwc + QSCRATCH_SS_PHY_CTRL) & ~SS_PHY_PWR_PRESENT);
	lp_say("usbhost: step 6: the wrapper's VBUS override off (HS_PHY_CTRL %#x, SS_PHY_CTRL %#x); xHCI CAPLENGTH %#x, "
	    "HCIVERSION %#x\n", rd(dwc + QSCRATCH_HS_PHY_CTRL), rd(dwc + QSCRATCH_SS_PHY_CTRL), rd(dwc) & 0xff, rd(dwc) >> 16);
	hs_phy_look();
	return true;
}

/* the controller as found (also at the run's end, interrupts off) */
static void
switch_back(void)
{
	core_soft_reset();
	utmi_as_pipe_clock(false);
	wr(dwc + DWC3_GCTL, gctl_found);
	wr(dwc + DWC3_GUSB2PHYCFG0, u2_found);
	wr(dwc + DWC3_GUSB3PIPECTL0, u3_found);
	wr(dwc + DWC3_GEVNTSIZ0, evsz_found);
	wr(dwc + DWC3_DEVTEN, devten_found);
	wr(dwc + QSCRATCH_HS_PHY_CTRL, hs_found);
	wr(dwc + QSCRATCH_SS_PHY_CTRL, ss_found);
	host_on = false;
}

/*
 * usb=2/3 with host mode (2026-12-01, hakios.otg.c's roles): host mode when the port has a device on it, the device
 * side again when it goes -- as often as that happens. otg=3: host mode once, as before, until the run ends.
 */
static bool automatic;
static volatile bool host_wanted;               /* automatic: what hakios.otg.c asks for */
static volatile bool host_active;               /* switched to host, the stack up or on its way */
static unsigned host_entries;

void hakios_usbhost_role(bool on);

/* (hakios.otg.c's thread) host mode wanted or not; off: waits up to 3 s for the host side to be over */
void
hakios_usbhost_role(bool on)
{
	host_wanted = on;
	for (int i = 0; !on && host_active && i < 300; i++) {
		delay(10000);
	}
	if (!on && host_active) {
		lp_say("usbhost: host mode did not end in 3 s\n");
	}
}

static bool
host_asked(void)
{
	return automatic ? host_wanted : hakios_otg_dual_role();
}

/* (automatic) a refused start: wait for the port to change before trying again */
static void
host_refused_wait(void)
{
	while (automatic && !leaving && host_wanted) {
		delay(50000);
	}
}

static void
host_thread(__unused void *parameter, __unused wait_result_t result)
{
	uint64_t said_at = 0, now, minute;
	bool said = false;

	nanoseconds_to_absolutetime(60ull * NSEC_PER_SEC, &minute);
	host_thread_self = current_thread();
	for (;;) {
		/* otg=3: not before the port has been free once (the computer's cable out: otg=2's dual role on), so not
		 * while the loader's computer is on it, and with the run's log over Wi-Fi going by then */
		while (!leaving && !host_asked()) {
			if (!said && !automatic) {
				said = true;
				lp_say("usbhost: waiting for the port to be free (the computer's cable out) before host mode\n");
			}
			delay(automatic ? 20000 : 250000);
		}
		if (leaving) {
			break;
		}
		if (!dwc_readable()) {
			lp_say("usbhost: the controller's power or clocks are off now: no host mode\n");
			if (!automatic) {
				break;
			}
			host_refused_wait();
			continue;
		}
		host_active = true;
		host_entries++;
		stepping = host_entries == 1;
		if (!switch_to_host()) {
			switch_back();
			host_active = false;
			stepping = false;
			if (!automatic) {
				break;
			}
			host_refused_wait();
			continue;
		}
		lp_say("usbhost: libpayload's xhci_init\n");
		host = xhci_init((unsigned long)dwc);
		if (host == NULL) {
			lp_say("usbhost: the xHCI did not start (libpayload's xhci_init): host mode given up\n");
			switch_back();
			host_active = false;
			stepping = false;
			if (!automatic) {
				break;
			}
			host_refused_wait();
			continue;
		}
		xhci_started = true;
		lp_say("usbhost: the xHCI runs (host mode %u); polling every %u us for devices and their reports\n", host_entries,
		    poll_us);
		/* (no waits after the lines from here: 12-01 run 211255, a hub's debounce -- a look every ms for up to 1.5 s, each
		 * "Unstable connection" said -- took 1.5 s a look with them, and the first poll never ended) */
		stepping = false;
		while (!leaving && (!automatic || host_wanted)) {
			usb_poll();
			polls++;
			now = mach_absolute_time();
			if (now - said_at > 5 * minute) {
				uint64_t reports = 0, keys = 0, moves = 0;

				hakios_usbhost_counts(&reports, &keys, &moves);
				said_at = now;
				lp_say("usbhost: %llu polls; %llu reports, %llu keys, %llu pointer reports so far; DMA pool used up to "
				    "%u KB\n", (unsigned long long)polls, (unsigned long long)reports, (unsigned long long)keys,
				    (unsigned long long)moves, (pool_peak * GRANULE) >> 10);
			}
			/* (12-02) a USB disk's request (hakios.usbmsc.c) is served here, in this thread: then no wait */
			if (!hakios_usbmsc_serve()) {
				delay((int)poll_us);
			}
		}
		hakios_usbmsc_stop();   /* (whoever waits on the disk is answered; nothing more is served) */
		if (leaving) {
			break;          /* (hakios_usbhost_quiesce() puts the controller back) */
		}
		/*
		 * The device went (automatic): libpayload's usb_exit() -- every device detached (the HID driver lets go of
		 * keys and buttons and says how many are left: iOS's services go), the xHCI halted, the stack's memory back
		 * in the pool -- then the controller as it was found, for the device side.
		 */
		usb_exit();
		host = NULL;
		xhci_started = false;
		switch_back();
		host_active = false;
		lp_say("usbhost: host mode %u over (%llu polls so far): the controller back for the device side; DMA pool used "
		    "up to %u KB\n", host_entries, (unsigned long long)polls, (pool_peak * GRANULE) >> 10);
	}
	thread_terminate(current_thread());
}

/*
 * The controller into host mode and the stack started, in a thread of its own; 0 if it is running.
 * otg=3 (`automatic_roles` false): once the port has been free, until the run ends. usb=2/3 with host mode (true):
 * whenever hakios.otg.c asks (hakios_usbhost_role()).
 */
int
hakios_usbhost_start(bool automatic_roles)
{
	uint32_t lent = 0, id;
	thread_t thread;

	automatic = automatic_roles;
	PE_parse_boot_argn("otg_debug", &lp_debugging, sizeof(lp_debugging));
	PE_parse_boot_argn("usb_hsphy", &hsphy_mode, sizeof(hsphy_mode));
	PE_parse_boot_argn("otg_poll_us", &poll_us, sizeof(poll_us));
	poll_us = poll_us < 500 ? 500 : poll_us > 20000 ? 20000 : poll_us;
	if (!PE_parse_boot_argn("usbfree", &lent, sizeof(lent)) || lent != 1) {
		lp_say("usbhost: the loader has not lent the USB controller (usb=2 on its command line): no host mode\n");
		return -1;
	}
	gcc = ml_io_map(GCC_BASE, 0x10000 + 0xf000);
	dwc = ml_io_map(DWC3_BASE, 0x100000);
	if (!dwc_readable()) {
		lp_say("usbhost: the controller's power or clocks are off: no host mode\n");
		return -1;
	}
	id = rd(dwc + DWC3_GSNPSID);
	if ((id & 0xffff0000u) != 0x55330000u && (id & 0xffff0000u) != 0x33310000u) {
		lp_say("usbhost: GSNPSID %#x is no DWC3 this knows: no host mode\n", id);
		return -1;
	}
	if (!pool_init()) {
		return -1;
	}
	(void)PE_parse_boot_argn("otg_step_ms", &step_ms, sizeof(step_ms));
	step_ms = step_ms > 5000 ? 5000 : step_ms;
	host_running = true;            /* (before the thread: its lines are not a refusal) */
	if (kernel_thread_start(host_thread, NULL, &thread) != KERN_SUCCESS) {
		host_running = false;
		lp_say("usbhost: no thread\n");
		return -1;
	}
	thread_set_thread_name(thread, "otg:usbhost");
	thread_deallocate(thread);
	return 0;
}

/* At the run's end (interrupts off, the other processors stopped): the xHCI halted, the controller as it was found. */
void
hakios_usbhost_quiesce(void)
{
	uint64_t reports = 0, keys = 0, moves = 0;

	if (!host_on) {
		return;
	}
	leaving = true;
	hakios_usbhost_counts(&reports, &keys, &moves);
	if (dwc_readable()) {
		uint32_t caplength = rd(dwc) & 0xff;

		if (xhci_started && caplength != 0 && caplength != 0xff) {
			wr(dwc + caplength + XHCI_USBCMD_OFFSET, rd(dwc + caplength + XHCI_USBCMD_OFFSET) & ~1u);   /* RS */
			if (!wait_bits(dwc + caplength + XHCI_USBSTS_OFFSET, 1u, 1u, 20000)) {                       /* HCH */
				lp_say("usbhost: the xHCI did not halt in 20 ms\n");
			}
		}
		switch_back();
	}
	lp_say("usbhost: at the run's end: %llu polls, %llu reports (%llu keys, %llu pointer reports); the controller "
	    "back as found (GCTL %#x)\n", (unsigned long long)polls, (unsigned long long)reports, (unsigned long long)keys,
	    (unsigned long long)moves, gctl_found);
}

static void
usb_nop_poll(__unused usbdev_t *dev)
{
}

static void
usb_nop_destroy(__unused usbdev_t *dev)
{
}

/*
 * libpayload's do-nothing driver (its usb_dev.c, not taken over): a device entry's poll and destroy until a driver has
 * it. (12-01: the first version set neither -- usb_poll() calls every entry's poll, usb_detach_device() its destroy:
 * a NULL call for a device between its address and its driver, or one no driver took.)
 */
void
usb_nop_init(usbdev_t *dev)
{
	dev->poll = usb_nop_poll;
	dev->destroy = usb_nop_destroy;
}

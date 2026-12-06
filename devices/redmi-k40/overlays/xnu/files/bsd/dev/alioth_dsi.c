/*
 * Redmi K40 (alioth): DCS commands to the panel through DSI0, and the panel's refresh rate.
 *
 * The panel is "K11A 38 08 0a" (qcom,mdss_dsi_k11a_38_08_0a_dsc_cmd), 1080 x 2400, DSI command
 * mode with DSC, its TE on a dedicated pin. The UEFI (XBL DisplayDxe, Panel_K11A_38_08_0a_amoled_
 * dsc_cmd.xml) brings it up at 60 Hz (DSIRefreshRate 0x3C0000; its init sequence ends in "60 00")
 * and leaves the MDP's INTF_1 auto-refresh on with one frame per TE: the panel is sent the
 * framebuffer at every TE and nothing in the kernel kicks frames.
 *
 * The phone's own device tree has three timings for the panel, 60, 90 and 120 Hz, each with the
 * DCS set Android sends to switch to it (qcom,mdss-dsi-timing-switch-command, LP mode):
 *     120 Hz: 60 10; F0 5A 5A; FC 5A 5A; B0 16; D1 2E; FC A5 A5; F0 A5 A5
 *      90 Hz: 60 10; F0 5A 5A; FC 5A 5A; B0 16; D1 6E; FC A5 A5; F0 A5 A5
 *      60 Hz: 60 00; F0 5A 5A; FC 5A 5A; B0 16; D1 2E; FC A5 A5; F0 A5 A5
 * After the switch the panel's TE comes at the new rate. The INTF tear check counts lines between
 * TEs by its vsync_count (19.2 MHz clocks a line, sde_encoder_phys_cmd_tearcheck_config():
 * vsync_count = 19.2 MHz / (vtotal * fps)); with the 60 Hz count left in place a 120 Hz frame would
 * end half way through its lines, so it is reprogrammed for the new timing as Android does
 * (60 Hz: vtotal 3592; 90 Hz: 2996; 120 Hz: 2416, from the timings' porches).
 *
 * DCS writes go through the DSI0 controller's command DMA in FIFO mode (the test-pattern
 * generator's DMA FIFO: no buffer in RAM, no SMMU), as Linux dsi_ctrl_hw_cmn_kickoff_fifo_command
 * and the OnePlus 10 Pro port (iOSPlus10, patch 0250, NegroniBacklight.cpp) do. A write waits for
 * the MDP's frame transfer to finish (DSI STATUS) so it goes between two frames.
 *
 * Boot-args: panel_hz=60|90|120 (default 120; 0 = leave the panel as the UEFI set it),
 *            panel_dcs=0 (no DCS at all).
 * Registers: Linux drivers/gpu/drm/msm/dsi/dsi.xml.h (DSI 6G/2.x offsets), techpack display
 * dsi_ctrl_reg.h; INTF tear: sde_hw_intf.c. DSI0 at 0xae94000 (live DT qcom,mdss_dsi_ctrl0@ae94000,
 * "qcom,dsi-ctrl-hw-v2.4"), INTF_1 at 0xae6b800 (qcom,sde-intf-off[1], type dsi).
 */
#include <kern/clock.h>
#include <kern/locks.h>
#include <kern/thread_call.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <machine/machine_routines.h>
#include <pexpert/pexpert.h>
#include <sys/hakios.board.h>
#include <sys/sysctl.h>
#include <sys/systm.h>

/*
 * (11-18, the owner: "the auto-brightness is still too bright in this light") How much of Apple's own auto-brightness
 * target the panel shows between its ends, in percent: AppleARMBacklight (iokit/Kernel/MiniIOMobileFramebuffer.cpp)
 * takes CoreBrightness's target t (nits) to min + d * (p + (1 - p) * d / (max - min)), d = t - min -- Apple's bottom
 * (the panel's 2 nits) and top (500) unchanged, the owner said, p of the rise just above the bottom, less dimming as
 * the light goes up. 100 = Apple's curve as it is; the owner's pick is 40 (the daily boot-args). Boot-arg
 * bl_auto_pct=N sets it at boot; sysctl kern.hakios.bl_auto_pct (10..100, writable: usbsh/netsh
 * "sysctl kern.hakios.bl_auto_pct=60") changes it at once. The slider (auto-brightness off) is not touched.
 */
SYSCTL_DECL(_kern_hakios);
uint32_t hakios_bl_auto_pct = 100;
extern void hakios_bl_auto_reapply(void);       /* iokit/Kernel/MiniIOMobileFramebuffer.cpp */

static int
bl_auto_pct_sysctl SYSCTL_HANDLER_ARGS
{
#pragma unused(arg1, arg2)
	int value = (int) hakios_bl_auto_pct;
	int error = sysctl_handle_int(oidp, &value, 0, req);

	if (error != 0 || req->newptr == USER_ADDR_NULL) {
		return error;
	}
	if (value < 10 || value > 100) {
		return EINVAL;
	}
	hakios_bl_auto_pct = (uint32_t) value;
	printf("backlight: auto-brightness at %d%% of Apple's target in dim light\n", value);
	hakios_bl_auto_reapply();               /* (11-18) shown now, not at the next ramp */
	return 0;
}
SYSCTL_PROC(_kern_hakios, OID_AUTO, bl_auto_pct, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED, NULL, 0,
    bl_auto_pct_sysctl, "I", "the auto-brightness's share of Apple's target in dim light, percent (10..100)");
/*
 * (11-18) The last auto-brightness step, in hundredths of a nit: what CoreBrightness asked for and what the panel was
 * given after bl_auto_pct (MiniIOMobileFramebuffer.cpp setProperties) -- read while tuning, since the kernel log
 * keeps only the first 24 backlight lines of a boot. 0 until the first ramp.
 */
uint32_t hakios_bl_auto_target, hakios_bl_auto_given;
SYSCTL_UINT(_kern_hakios, OID_AUTO, bl_auto_target, CTLFLAG_RD | CTLFLAG_LOCKED, &hakios_bl_auto_target, 0,
    "the last auto-brightness target CoreBrightness asked for, 1/100 nit");
SYSCTL_UINT(_kern_hakios, OID_AUTO, bl_auto_given, CTLFLAG_RD | CTLFLAG_LOCKED, &hakios_bl_auto_given, 0,
    "what the panel was given for it after bl_auto_pct, 1/100 nit");
/*
 * (11-19, the owner: "dimming is too slow, and every step shows; brightening is much better") The longest a fade
 * that DIMS the panel may take, ms (MiniIOMobileFramebuffer.cpp setProperties): CoreBrightness dims over 6-39 s and
 * brightens over 2.5-4 s, and near the bottom one DBV step is ~12% of the light (8 -> 9) -- spread over half a
 * minute, a step a second, each one seen. Brightening keeps CoreBrightness's own time. Boot-arg bl_dim_ms=N; sysctl
 * kern.hakios.bl_dim_ms=N (writable: usbsh/netsh) from the next fade; 0 = CoreBrightness's own time (capped at 60 s).
 * (11-20) 3000: the owner tried 4, 2 and 6 s by eye (rounds/bright-dim.ps1) and picked 3.
 */
uint32_t hakios_bl_dim_ms = 3000;
SYSCTL_UINT(_kern_hakios, OID_AUTO, bl_dim_ms, CTLFLAG_RW | CTLFLAG_LOCKED, &hakios_bl_dim_ms, 0,
    "the longest a dimming fade of the backlight may take, ms (0: CoreBrightness's own time)");
/*
 * (11-20, the owner: "the lower the brightness, the less smooth the dimming, the last few levels most") The panel's DBV
 * is linear in light, so at the bottom one step is 10-12% of it (8 -> 9 at 2 nits) and a fade shows each one. The
 * panel can smooth a change of DBV itself: WRCTRLD (DCS 0x53) bit 3, DD, beside BCTRL (bit 5). Its on-command leaves
 * DD off (53 20); Xiaomi's kernel turns it on 120 ms after the first brightness of a wake (the DT's
 * mi,mdss-dsi-dimmingon-command 15 01 .. 53 28, hs mode; mi,mdss-panel-on-dimming-delay 0x78). Ours never did.
 * bl_panel_dim=1 (boot-arg; sysctl kern.hakios.bl_panel_dim=1/0 live): the backlight's next write sends 53 28 first
 * (0: 53 20 again), and so after every wake, 120 ms after it (MiniIOMobileFramebuffer.cpp AppleARMBacklight::apply).
 * Off by default until the owner has seen the low levels with it.
 */
uint32_t hakios_bl_panel_dim;
SYSCTL_UINT(_kern_hakios, OID_AUTO, bl_panel_dim, CTLFLAG_RW | CTLFLAG_LOCKED, &hakios_bl_panel_dim, 0,
    "the panel's own smoothing of brightness changes (DCS 53 28): 1 on, 0 off; from the next backlight write");
/* what WRCTRLD last went to the panel as (0: not since the kernel's start), and when it last woke (the backlight's) */
uint8_t alioth_panel_ctrl;
uint64_t alioth_panel_woke_at;

extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);
extern void hakios_tl(const char *, ...) __printflike(1, 2);
#define printf hakios_tl

#define DSI0_PHYS               0x0ae94000UL
#define DSI0_SIZE               0x400
#define INTF1_PHYS              0x0ae6b800UL

#define DSI_HW_VERSION          0x000
#define DSI_CTRL                0x004   /* bit0 ENABLE, bit2 CMD_MODE_EN */
#define DSI_STATUS              0x008   /* bit1 CMD_MODE_DMA_BUSY, bit2 CMD_MODE_MDP_BUSY */
#define DSI_CMD_DMA_CTRL        0x03c   /* 31 BROADCAST_EN, 30 MASTER, 28 EMBEDDED, 26 LOW_POWER */
#define DSI_DMA_CMD_LENGTH      0x04c
#define DSI_TRIG_CTRL           0x084   /* [3:0] DMA trigger, 4 = software */
#define DSI_CMD_DMA_SW_TRIGGER  0x090
#define DSI_INT_CTRL            0x110   /* even bits status (write 1 clears), odd bits enables */
#define DSI_TPG_CTRL            0x15c
#define DSI_TPG_CMD_DMA_INIT    0x17c   /* the FIFO port */
#define DSI_TPG_DMA_FIFO_RESET  0x1ec

#define STATUS_DMA_BUSY         (1u << 1)
#define STATUS_MDP_BUSY         (1u << 2)
#define INT_DMA_DONE            (1u << 0)
#define INT_ENABLE_BITS         0xaaaaaaaau
#define TPG_FIFO_ON             (3u << 16 | 1u << 2 | 1u << 1)
#define TRIGGER_SW              4u
#define MAX_PAYLOAD             60      /* bytes: the FIFO holds 64 with the header */

/* INTF tear check (sde_hw_intf.c) */
#define TEAR_SYNC_CONFIG_VSYNC  0x288   /* [18:0] vsync_count, 19 counter enable, 20 TE from pin */
#define TEAR_SYNC_CONFIG_HEIGHT 0x28c
#define TEAR_VSYNC_INIT_VAL     0x294
#define TEAR_INT_COUNT_VAL      0x298   /* [15:0] read pointer line, [31:16] TEs counted */
#define TEAR_SYNC_THRESH        0x29c
#define TEAR_START_POS          0x2a0
#define TEAR_LINE_COUNT         0x2b0   /* [15:0] write pointer: lines sent of this frame */
#define TEAR_AUTOREFRESH_CONFIG 0x2b4
#define INTF_FRAME_COUNT        0x0ac   /* frames the interface has sent (dpu_hw_intf.c) */

static volatile uint32_t *dsi;
static vm_offset_t intf;
static lck_grp_t *dsi_grp;
static lck_mtx_t *dsi_lock;
static lck_mtx_t *panel_mtx;            /* the panel's sleep and wake against the switches for a still screen */
static bool dsi_alone;                  /* on the way back to the loader: one processor, its interrupts off -- no lock, no printf */
static bool dsi_dead;
static unsigned dsi_failures, mdp_waits;
static uint32_t panel_rate;              /* what the panel was last switched to, 0 = the UEFI's */
static bool flip_ready;                  /* the framebuffer presents by page flips (no copy into the scanned buffer) */

bool alioth_flip_ready(void) { return flip_ready; }
void alioth_flip_set_ready(bool on) { flip_ready = on; }

static inline uint32_t dsi_rd(uint32_t off) { return dsi[off / 4]; }
static inline void dsi_wr(uint32_t off, uint32_t v) { dsi[off / 4] = v; }
static inline uint32_t intf_rd(uint32_t off) { return *(volatile uint32_t *)(intf + off); }
static inline void
intf_wr(uint32_t off, uint32_t v)
{
	__asm__ volatile("dmb oshst" ::: "memory");
	*(volatile uint32_t *)(intf + off) = v;
	__asm__ volatile("dsb osh" ::: "memory");
}

/* Map DSI0 and check that it is a running command-mode DSI 2.x controller. */
static bool
dsi_init(void)
{
	if (dsi != NULL) return true;
	if (dsi_dead) return false;
	vm_offset_t va = ml_io_map(DSI0_PHYS, DSI0_SIZE);
	intf = ml_io_map(INTF1_PHYS, 0x1000);
	if (va == 0 || intf == 0) {
		printf("alioth dsi: DSI0/INTF1 not mapped\n");
		dsi_dead = true;
		return false;
	}
	volatile uint32_t *d = (volatile uint32_t *)va;
	uint32_t ver = d[DSI_HW_VERSION / 4], ctrl = d[DSI_CTRL / 4];
	printf("alioth dsi: DSI0 version %#x ctrl %#x status %#x dma_ctrl %#x trig %#x tpg %#x\n",
	    ver, ctrl, d[DSI_STATUS / 4], d[DSI_CMD_DMA_CTRL / 4], d[DSI_TRIG_CTRL / 4], d[DSI_TPG_CTRL / 4]);
	if ((ver >> 28) != 2 || (ctrl & 0x5u) != 0x5u) {
		printf("alioth dsi: DSI0 is not a running command-mode DSI 2.x controller: no DCS\n");
		dsi_dead = true;
		return false;
	}
	dsi_grp = lck_grp_alloc_init("alioth_dsi", LCK_GRP_ATTR_NULL);
	dsi_lock = lck_mtx_alloc_init(dsi_grp, LCK_ATTR_NULL);
	panel_mtx = lck_mtx_alloc_init(dsi_grp, LCK_ATTR_NULL);
	dsi = d;
	return true;
}

static void
spin_us(uint32_t us)
{
	delay_for_interval(us, NSEC_PER_USEC);
}

/*
 * One DCS write to the panel on virtual channel 0 (buf[0] = command, then its parameters):
 * short write without (0x05) or with one parameter (0x15), else a long write (0x39); or,
 * with force_type, that data type (the DT's packets say which). lp = low-power transmission.
 * 0 when the controller reported the DMA done. After 3 failures DCS is left alone for good.
 */
int
alioth_dsi_dcs_write(const uint8_t *buf, uint32_t len, bool lp, uint8_t force_type)
{
	uint32_t words[2 + MAX_PAYLOAD / 4];
	uint32_t n = 0, i;
	int rc = 0;

	if (!dsi_init() || len == 0 || len > MAX_PAYLOAD) return -1;
	uint8_t dt = force_type ? force_type : len == 1 ? 0x05 : len == 2 ? 0x15 : 0x39;
	/* Header in embedded mode: [7:0] data0/WC lo, [15:8] data1/WC hi, [21:16] DT, [23:22] VC, 30 long, 31 last */
	if (dt == 0x05 || dt == 0x15) {
		words[n++] = 1u << 31 | (uint32_t)dt << 16 | (len >= 2 ? (uint32_t)buf[1] << 8 : 0u) | buf[0];
	} else {
		words[n++] = 1u << 31 | 1u << 30 | (uint32_t)dt << 16 | len;
		for (i = 0; i < len; i += 4) {
			uint32_t w = 0;
			for (uint32_t b = 0; b < 4 && i + b < len; b++) w |= (uint32_t)buf[i + b] << (8 * b);
			words[n++] = w;
		}
	}
	uint32_t bytes = n * 4;
	if (n & 1u) words[n++] = 0;     /* the FIFO takes an even number of words */

	if (!dsi_alone) lck_mtx_lock(dsi_lock);
	if (dsi_dead) {
		if (!dsi_alone) lck_mtx_unlock(dsi_lock);
		return -1;
	}
	for (i = 0; i < 250 && (dsi_rd(DSI_STATUS) & STATUS_DMA_BUSY); i++) spin_us(20);
	if (dsi_rd(DSI_STATUS) & STATUS_DMA_BUSY) {
		rc = -2;                /* someone else's command never finished: do not touch it */
		goto out;
	}
	/* between frames: the auto-refresh sends one per TE (about 5 ms of a 16.7 or 8.3 ms frame) */
	for (i = 0; i < 1000 && (dsi_rd(DSI_STATUS) & STATUS_MDP_BUSY); i++) spin_us(20);
	if (i == 1000 && mdp_waits++ < 4 && !dsi_alone) printf("alioth dsi: MDP stream busy for 20 ms; sending anyway\n");
	{
		uint32_t tpg = dsi_rd(DSI_TPG_CTRL), dma = dsi_rd(DSI_CMD_DMA_CTRL), trig = dsi_rd(DSI_TRIG_CTRL);
		bool done = false;

		if ((trig & 0xfu) != TRIGGER_SW) dsi_wr(DSI_TRIG_CTRL, (trig & ~0xfu) | TRIGGER_SW);
		dsi_wr(DSI_INT_CTRL, (dsi_rd(DSI_INT_CTRL) & INT_ENABLE_BITS) | INT_DMA_DONE);
		dsi_wr(DSI_TPG_CTRL, TPG_FIFO_ON);
		for (uint32_t w = 0; w < n; w++) dsi_wr(DSI_TPG_CMD_DMA_INIT, words[w]);
		dsi_wr(DSI_CMD_DMA_CTRL, (dma & ~(1u << 31 | 1u << 30 | 1u << 26)) | 1u << 28 | (lp ? 1u << 26 : 0u));
		dsi_wr(DSI_DMA_CMD_LENGTH, bytes);
		__builtin_arm_dsb(0xf);
		dsi_wr(DSI_CMD_DMA_SW_TRIGGER, 1);
		__builtin_arm_dsb(0xf);
		for (i = 0; i < 1250 && !done; i++) {          /* 25 ms */
			done = (dsi_rd(DSI_INT_CTRL) & INT_DMA_DONE) != 0;
			if (!done) spin_us(20);
		}
		dsi_wr(DSI_INT_CTRL, (dsi_rd(DSI_INT_CTRL) & INT_ENABLE_BITS) | INT_DMA_DONE);
		/* dsi_ctrl_hw_cmn_reset_cmd_fifo, then the registers as found */
		dsi_wr(DSI_TPG_CTRL, 0);
		dsi_wr(DSI_TPG_DMA_FIFO_RESET, 1);
		__builtin_arm_dsb(0xf);
		spin_us(1);
		dsi_wr(DSI_TPG_DMA_FIFO_RESET, 0);
		dsi_wr(DSI_TPG_CTRL, tpg);
		dsi_wr(DSI_CMD_DMA_CTRL, dma);
		if ((trig & 0xfu) != TRIGGER_SW) dsi_wr(DSI_TRIG_CTRL, trig);
		__builtin_arm_dsb(0xf);
		if (!done) rc = -3;
	}
out:
	if (rc != 0) {
		dsi_failures++;
		if (!dsi_alone) {
			printf("alioth dsi: DCS %#x (%u bytes) failed %d, status %#x int %#x (failure %u)\n",
			    buf[0], len, rc, dsi_rd(DSI_STATUS), dsi_rd(DSI_INT_CTRL), dsi_failures);
		}
		if (dsi_failures >= 3) {
			dsi_dead = true;
			if (!dsi_alone) printf("alioth dsi: DCS disabled after 3 failures\n");
		}
	} else {
		dsi_failures = 0;
	}
	if (!dsi_alone) lck_mtx_unlock(dsi_lock);
	return rc;
}

/*
 * The panel's timings (the phone's DT, qcom,mdss-dsi-display-timings of the K11A panel) and the tear
 * check's vsync_count for each. The count is the length of one line of the check's model of the panel
 * scan (19.2 MHz clocks), and the display engine's transfer is held to that model (the write may not
 * get ahead of it): 2400 lines must fit in one TE period with room to spare, or the next TE comes while
 * the transfer still runs. Measured on this phone (2026-10-29): the UEFI's 60 Hz uses 133 (2406 lines
 * a frame); at 120 Hz the panel's TE comes every 8.23 ms (121.5 Hz), so Android's 66 (= 19.2 MHz /
 * (2416 * 120)) gives 2394 lines a TE -- less than the 2400 to send. 64 gives 2469, the transfer 8.0 ms.
 */
struct k11a_timing {
	uint32_t hz, vsync_count;
	uint8_t rate_60, d1;            /* "60 xx" and "D1 xx" of its timing-switch set */
};
static const struct k11a_timing k11a_timings[] = {
	{ 60, 133, 0x00, 0x2e },        /* timing@0 */
	{ 90, 87, 0x10, 0x6e },         /* timing@1 */
	{ 120, 64, 0x10, 0x2e },        /* timing@2 */
};

/* what the panel runs at now, by the tear check's count (a run before this one may have switched it) */
static uint32_t
rate_from_count(uint32_t count)
{
	return count >= 110 ? 60 : count >= 76 ? 90 : 120;
}

static int
send_switch(const struct k11a_timing *t)
{
	const uint8_t c60[] = { 0x60, t->rate_60 };
	const uint8_t f0_on[] = { 0xf0, 0x5a, 0x5a }, fc_on[] = { 0xfc, 0x5a, 0x5a };
	const uint8_t b0[] = { 0xb0, 0x16 }, d1[] = { 0xd1, t->d1 };
	const uint8_t fc_off[] = { 0xfc, 0xa5, 0xa5 }, f0_off[] = { 0xf0, 0xa5, 0xa5 };
	const struct { const uint8_t *b; uint32_t n; } set[] = {
		{ c60, 2 }, { f0_on, 3 }, { fc_on, 3 }, { b0, 2 }, { d1, 2 }, { fc_off, 3 }, { f0_off, 3 },
	};
	for (unsigned i = 0; i < sizeof(set) / sizeof(set[0]); i++) {
		/* the DT sends every packet of the set as a long write (data type 0x39) */
		int rc = alioth_dsi_dcs_write(set[i].b, set[i].n, true, 0x39);
		if (rc != 0) return rc;
	}
	return 0;
}

/*
 * Whether every TE carries a frame: TEs counted by the tear check against frames the interface sent,
 * over half a second, and of a few frames where in the TE period the transfer ran (write pointer
 * against TE). With the display clock controller's sources of the MDP and DSI clocks (Linux
 * dispcc-sm8250.c: DISP_CC 0xaf00000, PLL0 0x0, PLL1 0x1000 (Lucid: L 0x4, ALPHA 0x40), RCGs mdp 0x20c8,
 * pclk0 0x2098, byte0 0x2110, vsync 0x20f8; CFG = RCGR + 4: [4:0] half-integer divider, [10:8] source).
 * Boot-arg panel_check=0: not done.
 */
#define DISP_CC_PHYS            0x0af00000UL
static vm_offset_t dispcc;

static uint64_t
lucid_hz(uint32_t pll)
{
	uint32_t l = *(volatile uint32_t *)(dispcc + pll + 0x4) & 0xffff, a = *(volatile uint32_t *)(dispcc + pll + 0x40) & 0xffff;
	return (19200000ULL * l) + (19200000ULL * a >> 16);
}

static void
print_rcg(const char *name, uint32_t rcgr, bool mnd)
{
	volatile uint32_t *r = (volatile uint32_t *)(dispcc + rcgr);
	uint32_t cmd = r[0], cfg = r[1], src = cfg >> 8 & 7, div2 = (cfg & 0x1f) + 1;

	if (mnd) {
		printf("alioth clocks: %s cmd %#x cfg %#x (source %u, divider %u/2) m %#x n %#x d %#x\n", name, cmd, cfg, src, div2,
		    r[2], r[3], r[4]);
	} else {
		printf("alioth clocks: %s cmd %#x cfg %#x (source %u, divider %u/2)\n", name, cmd, cfg, src, div2);
	}
}

static void
alioth_panel_check(uint32_t hz)
{
	uint32_t on = 1, te0, te1, f0, f1;
	uint64_t t0, t1, ns;

	PE_parse_boot_argn("panel_check", &on, sizeof(on));
	if (!on || intf == 0) return;
	if (dispcc == 0) dispcc = ml_io_map(DISP_CC_PHYS, 0x10000);
	if (dispcc != 0) {
		uint64_t p0 = lucid_hz(0x0), p1 = lucid_hz(0x1000);
		uint32_t mdp = *(volatile uint32_t *)(dispcc + 0x20cc), src = mdp >> 8 & 7, div2 = (mdp & 0x1f) + 1;
		uint64_t parent = src == 1 ? p0 : src == 4 ? p1 : src == 0 ? 19200000 : 0;

		printf("alioth clocks: disp_cc PLL0 %llu Hz (mode %#x), PLL1 %llu Hz (mode %#x); MDP %llu Hz\n", p0,
		    *(volatile uint32_t *)(dispcc + 0x0), p1, *(volatile uint32_t *)(dispcc + 0x1000), parent * 2 / div2);
		print_rcg("mdp", 0x20c8, false);
		print_rcg("pclk0", 0x2098, true);
		print_rcg("byte0", 0x2110, false);
		print_rcg("vsync", 0x20f8, false);
	}
	printf("alioth panel %u Hz: tear check thresh %#x start %u init %u height %#x, autorefresh %#x\n", hz,
	    intf_rd(TEAR_SYNC_THRESH), intf_rd(TEAR_START_POS), intf_rd(TEAR_VSYNC_INIT_VAL), intf_rd(TEAR_SYNC_CONFIG_HEIGHT),
	    intf_rd(TEAR_AUTOREFRESH_CONFIG));

	/* a few frames, sampled every few microseconds: TE, and when the write pointer starts and stops */
	{
		uint32_t prev_te = intf_rd(TEAR_INT_COUNT_VAL) >> 16, prev_wr = intf_rd(TEAR_LINE_COUNT) & 0xffff;
		uint64_t start = mach_absolute_time(), te_at = 0, last_move = 0;
		uint32_t shown = 0, max_wr = 0;
		bool writing = false;
		char line[480];
		int n = 0;

		for (;;) {
			uint64_t now = mach_absolute_time(), us;
			uint32_t rd = intf_rd(TEAR_INT_COUNT_VAL), wr = intf_rd(TEAR_LINE_COUNT) & 0xffff;

			absolutetime_to_nanoseconds(now - start, &ns);
			us = ns / 1000;
			if (us > 60000 || n > (int)sizeof(line) - 40) break;
			if ((rd >> 16) != prev_te) {
				prev_te = rd >> 16;
				te_at = us;
				n += snprintf(line + n, sizeof(line) - (size_t)n, " TE@%llu", us);
			}
			if (wr != prev_wr) {
				if (!writing && wr < 64) {
					writing = true;
					n += snprintf(line + n, sizeof(line) - (size_t)n, " w+%llu", us - te_at);
				}
				max_wr = wr > max_wr ? wr : max_wr;
				last_move = us;
				prev_wr = wr;
			} else if (writing && us - last_move > 300) {
				writing = false;
				n += snprintf(line + n, sizeof(line) - (size_t)n, " w-%llu(%u)", last_move - te_at, max_wr);
				max_wr = 0;
				shown++;
			}
			for (uint64_t until = now + 48; mach_absolute_time() < until;) {   /* ~2 us */
			}
		}
		line[n] = 0;
		printf("alioth panel %u Hz: 60 ms of TEs (TE@us) and transfers (w+start/w-end us after TE, lines):%s\n", hz, line);
	}

	te0 = intf_rd(TEAR_INT_COUNT_VAL) >> 16;
	f0 = intf_rd(INTF_FRAME_COUNT);
	t0 = mach_absolute_time();
	delay_for_interval(500, NSEC_PER_MSEC);
	te1 = intf_rd(TEAR_INT_COUNT_VAL) >> 16;
	f1 = intf_rd(INTF_FRAME_COUNT);
	t1 = mach_absolute_time();
	absolutetime_to_nanoseconds(t1 - t0, &ns);
	printf("alioth panel %u Hz: in %llu ms %u TEs, %u frames sent (INTF frame count %#x -> %#x)\n", hz, ns / 1000000,
	    (te1 - te0) & 0xffff, f1 - f0, f0, f1);
}

/*
 * The MDP's clock for 120 Hz. The UEFI runs it at 300 MHz (PLL1 600 MHz / 2), and the engine moves one
 * pixel a clock: a line of 1080 takes 3.6 us, a frame 8.64 ms (measured: the write pointer) -- longer
 * than the panel's 8.23 ms at 120 Hz, so the auto-refresh misses every other TE and only 60 frames a
 * second reach the panel. Android raises it for the 120 Hz timing (Linux sm8250 mdp_opp_table: 345 MHz at
 * SVS_L1, 460 at NOM). Here: PLL1 / 1.5 = 400 MHz (PLL0, which 345 and 460 would need, is not running),
 * after an ACTIVE vote of the display's power domain (MMCX) for NOM; without the vote, no change.
 * Boot-arg mdp_clk=400 (or 300: as the UEFI left it); default 400 at 120 Hz.
 */
#define RCG_CMD_UPDATE          (1u << 0)
extern int umi_rpmh_arc_level(const char *res, unsigned corner);
extern int umi_rpmh_bcm_vote(const char *res, unsigned vote_x, unsigned vote_y);

static void
alioth_mdp_clock(uint32_t hz)
{
	uint32_t mhz = hz == 120 ? 400 : 0, cfg, want, i;

	PE_parse_boot_argn("mdp_clk", &mhz, sizeof(mhz));
	if (mhz != 400 && mhz != 300) return;
	if (dispcc == 0) dispcc = ml_io_map(DISP_CC_PHYS, 0x10000);
	if (dispcc == 0) return;
	volatile uint32_t *rcg = (volatile uint32_t *)(dispcc + 0x20c8);
	cfg = rcg[1];
	if ((cfg >> 8 & 7) != 4 || lucid_hz(0x1000) != 600000000ULL) {
		printf("alioth clocks: MDP not from a 600 MHz PLL1 (cfg %#x): left alone\n", cfg);
		return;
	}
	want = (cfg & ~0x1fu) | (mhz == 400 ? 2u : 3u);         /* half-integer divider: 2 * 1.5 - 1, 2 * 2 - 1 */
	if (mhz > 300) {
		/* (also when an earlier kernel of this loader session left the clock raised: votes are this kernel's to make) */
		int rc = umi_rpmh_arc_level("mmcx.lvl", 256);   /* NOM */
		uint32_t ddr = 1;

		if (rc != 0) {
			printf("alioth clocks: no MMCX vote (%d): MDP left at 300 MHz\n", rc);
			return;
		}
		/*
		 * Boot-arg ddr_vote=0: none. The processors' scaling of a frame took 1-2 ms or, every other frame, 7-9 ms;
		 * nothing of ours asks for memory bandwidth, so the DDR's clock is whatever others ask for.
		 */
		PE_parse_boot_argn("ddr_vote", &ddr, sizeof(ddr));
		if (ddr) {
			(void) umi_rpmh_bcm_vote("MC0", 0x3fff, 0x3fff);
			(void) umi_rpmh_bcm_vote("SH0", 0x3fff, 0x3fff);
		}
	}
	if (want == cfg) return;
	rcg[1] = want;
	__asm__ volatile("dsb sy" ::: "memory");
	rcg[0] = rcg[0] | RCG_CMD_UPDATE;
	for (i = 0; i < 500 && (rcg[0] & RCG_CMD_UPDATE); i++) delay_for_interval(1, NSEC_PER_USEC);
	printf("alioth clocks: MDP %u MHz (cfg %#x -> %#x, update %s)\n", mhz, cfg, rcg[1],
	    (rcg[0] & RCG_CMD_UPDATE) ? "STILL PENDING" : "taken");
}

static void refresh_arm(void);
static int panel_wake_steps(void);

/*
 * Whether frames go out at all, once at the kernel's start (the flips' probe, the first of the display's calls):
 * none in 40 ms means the panel was handed over asleep -- a kernel before this one in the loader's session put it to
 * sleep with the display and did not wake it on the way back (2026-11-02, before alioth_display_quiesce() did).
 * Sleep in stops the panel's TE and the auto-refresh waits on TE: the flips' check failed, 60 Hz, and the screen
 * stayed black the whole run. Then it is woken as the display's power does it (the backlight's start lights it).
 */
static void
panel_awake_at_start(void)
{
	static bool checked;
	uint32_t f0;

	if (checked || intf == 0) return;
	checked = true;
	f0 = intf_rd(INTF_FRAME_COUNT);
	delay_for_interval(40, NSEC_PER_MSEC);
	if (intf_rd(INTF_FRAME_COUNT) == f0) {
		int rc = panel_wake_steps();

		printf("alioth panel: no frame went out in 40 ms: the panel was handed over asleep; woken (%d)\n", rc);
	}
}

/*
 * Switch the panel to `hz` (60, 90, 120) and the tear check with it. 1 when done. Called with the
 * display's bus clocks running (hakios.display.c, before its TE calibration).
 */
int
alioth_panel_set_rate(uint32_t hz)
{
	const struct k11a_timing *t = NULL;

	for (unsigned i = 0; i < sizeof(k11a_timings) / sizeof(k11a_timings[0]); i++) {
		if (k11a_timings[i].hz == hz) t = &k11a_timings[i];
	}
	if (t == NULL || !dsi_init()) return 0;
	uint32_t sync = intf_rd(TEAR_SYNC_CONFIG_VSYNC), count = sync & 0x7ffff;
	uint32_t want = t->vsync_count, now_hz = rate_from_count(count);
	PE_parse_boot_argn("panel_vsync", &want, sizeof(want));        /* (a test: another line length) */
	printf("alioth panel: tear check sync %#x (vsync_count %u, %s), height %#x, init %u, count %#x, autorefresh %#x\n",
	    sync, count, (sync & (1u << 20)) ? "TE pin" : "internal", intf_rd(TEAR_SYNC_CONFIG_HEIGHT),
	    intf_rd(TEAR_VSYNC_INIT_VAL), intf_rd(TEAR_INT_COUNT_VAL), intf_rd(TEAR_AUTOREFRESH_CONFIG));
	if (!(sync & (1u << 19)) || count == 0) {
		printf("alioth panel: the tear check is not counting: refresh left alone\n");
		return 0;
	}
	panel_awake_at_start();
	if (now_hz == hz && count == want) {
		panel_rate = hz;
		printf("alioth panel: already at %u Hz (vsync_count %u)\n", hz, count);
		alioth_mdp_clock(hz);
		alioth_panel_check(hz);
		if (hz == 120) {
			refresh_arm();
		}
		return 1;
	}
	int rc = send_switch(t);
	if (rc != 0) {
		printf("alioth panel: switch to %u Hz failed (%d); panel left at %u Hz\n", hz, rc, now_hz);
		return 0;
	}
	intf_wr(TEAR_SYNC_CONFIG_VSYNC, (sync & ~0x7ffffu) | (want & 0x7ffff));
	panel_rate = hz;
	printf("alioth panel: %u Hz -> %u Hz: vsync_count %u -> %u\n", now_hz, hz, count, want);
	alioth_mdp_clock(hz);
	delay_for_interval(50, NSEC_PER_MSEC);
	alioth_panel_check(hz);
	if (hz == 120) {
		refresh_arm();
	}
	return 1;
}

/*
 * Half the frames while nothing moves (boot-arg refresh_idle=1; refresh_idle_ms=N, default 1500). The display
 * engine sends the panel a whole frame at every TE whether anything changed or not (the UEFI's auto-refresh,
 * TEAR_AUTOREFRESH_CONFIG 0x80000001: 6.5 ms of every 8.2), so a still screen cost as much as an animation. After
 * refresh_idle_ms with no frame swapped (MiniIOMobileFramebuffer.cpp present()) and no touch (hakios.input.c),
 * the auto-refresh sends one frame every second TE (frame count 2): the engine's reads of the scan-out buffer
 * and the link's transfers are halved, while the command-mode panel shows what it holds. The next swap or touch
 * brings every TE back at once. One register, no DCS: the panel's timing, its TE and its gamma stay those of
 * 120 Hz, the tear check and gTEAt stay right; nothing changes for iOS. The first frame after a still screen
 * waits at most one TE more. (The panel's own 60 Hz timing would save its scan as well; a DCS switch has its
 * own risks -- a rate's gamma, three failures turning every DCS off -- and is left for later.)
 */
static bool panel_asleep;               /* the panel was put to sleep with the display (alioth_panel_power) */

/* (for others in the kernel: the battery's screen-off lines, hakios.battery.c) */
bool
alioth_panel_is_asleep(void)
{
	return panel_asleep;
}

static thread_call_t refresh_call;
static volatile uint64_t refresh_activity_at;   /* mach time of the last swap or touch */
static volatile bool refresh_slow;      /* a frame every second TE, for a still screen */
static bool refresh_checked, refresh_off;
static uint64_t refresh_idle_abs, refresh_since;
static uint32_t refresh_frames_since;
static unsigned refresh_switches;

static void
refresh_work(__unused thread_call_param_t p0, __unused thread_call_param_t p1)
{
	uint64_t idle_at, now, ns;
	uint32_t cfg, frames;
	bool slow;

	if (refresh_off || panel_mtx == NULL) {
		return;
	}
	lck_mtx_lock(panel_mtx);
	now = mach_absolute_time();
	idle_at = refresh_activity_at + refresh_idle_abs;
	slow = now >= idle_at;
	if (panel_asleep || refresh_off) {
		lck_mtx_unlock(panel_mtx);
		return;
	}
	if (slow != refresh_slow) {
		cfg = intf_rd(TEAR_AUTOREFRESH_CONFIG);
		if (!(cfg & (1u << 31)) || (cfg & 0xffffu) != (refresh_slow ? 2u : 1u)) {
			refresh_off = true;
			printf("alioth panel: the auto-refresh is %#x, not what it was left at: no half rate for a still screen in this run\n", cfg);
		} else {
			intf_wr(TEAR_AUTOREFRESH_CONFIG, (cfg & ~0xffffu) | (slow ? 2u : 1u));
			refresh_slow = slow;
			/* (the frames the interface sent since the last switch: about 60 or 121 a second) */
			frames = intf_rd(INTF_FRAME_COUNT);
			absolutetime_to_nanoseconds(now - refresh_since, &ns);
			if (refresh_switches++ < 40) {
				printf("alioth panel: %s (switch %u; before it %u frames in %llu ms)\n", slow ?
				    "a still screen: a frame every second TE" : "moving again: a frame every TE", refresh_switches,
				    frames - refresh_frames_since, ns / NSEC_PER_MSEC);
			}
			refresh_since = now;
			refresh_frames_since = frames;
		}
	}
	if (!refresh_slow && !refresh_off) {
		thread_call_enter_delayed(refresh_call, idle_at);      /* (to look again when it may have become still) */
	}
	lck_mtx_unlock(panel_mtx);
}

/* A frame every TE again, now (the display going off, the run's end): no lock, no print. */
static void
refresh_full_rate(void)
{
	if (refresh_slow) {
		uint32_t cfg = intf_rd(TEAR_AUTOREFRESH_CONFIG);

		if ((cfg & (1u << 31)) && (cfg & 0xffffu) == 2u) {
			intf_wr(TEAR_AUTOREFRESH_CONFIG, (cfg & ~0xffffu) | 1u);
		}
		refresh_slow = false;
	}
}

/* (a swap, a touch) A frame every TE again at once if a still screen had every second. Cheap: called for every swap. */
void alioth_refresh_activity(void);

void
alioth_refresh_activity(void)
{
	refresh_activity_at = mach_absolute_time();
	if (refresh_slow && refresh_call != NULL) {
		thread_call_enter(refresh_call);
	}
}

/* The panel is at 120 Hz and awake (its start, a wake): from now on, still for refresh_idle_ms means 60 Hz. */
static void
refresh_arm(void)
{
	uint32_t on = 0, ms = 1500;

	if (!refresh_checked) {
		refresh_checked = true;
		if (!PE_parse_boot_argn("refresh_idle", &on, sizeof(on)) || on == 0) {
			refresh_off = true;
			return;
		}
		PE_parse_boot_argn("refresh_idle_ms", &ms, sizeof(ms));
		nanoseconds_to_absolutetime((uint64_t)(ms > 200u ? ms : 200u) * NSEC_PER_MSEC, &refresh_idle_abs);
		refresh_call = thread_call_allocate_with_options(refresh_work, NULL, THREAD_CALL_PRIORITY_USER, 0);
		refresh_off = refresh_call == NULL;
		printf("alioth panel: a frame every second TE after %u ms with nothing moving%s\n", ms,
		    refresh_off ? ": NO THREAD CALL" : "");
	}
	if (refresh_off) {
		return;
	}
	refresh_activity_at = refresh_since = mach_absolute_time();
	refresh_frames_since = intf_rd(INTF_FRAME_COUNT);
	thread_call_enter_delayed(refresh_call, refresh_activity_at + refresh_idle_abs);
}

/*
 * The panel asleep while the display is off, awake again with it (MiniIOMobileFramebuffer.cpp, iOS's display
 * power): brightness 0 alone left the panel, the DSI link and the display engine at 120 Hz behind a black screen.
 * Off is the K11A's own off set (the phone's DT, qcom,mdss-dsi-off-command): display off, 20 ms, brightness
 * control to its default, sleep in, 120 ms. Sleep in keeps the panel's power and registers (the compression's
 * PPS, the window, the dimming of the on set: 128 bytes the command FIFO could not send anyway), and stops its TE,
 * so the engine's auto-refresh, which waits on it, stops too. On: sleep out, 120 ms, TE on (the on set's first
 * common setting), the refresh rate's switch set again, display on. Only with boot-arg panel_sleep=1 until it is
 * known on the phone that the panel comes back (2026-10-31); a DCS that fails leaves it as it was.
 */
/*
 * (2026-12-06, PLAN W7/C6 step S1; work/notes/display-off-power-1206.md) Boot-arg disp_off_ar=1: once the panel sleeps,
 * INTF_1's auto-refresh is switched off (TEAR_AUTOREFRESH_CONFIG bit 31 -- the same register refresh_idle already writes
 * live), so the engine starts no frame for a sleeping panel even if the tear check's counter runs past its 0xffff height
 * without a TE (disp_census=1 shows whether it did). On the way back -- a wake, and so the way back to the loader, which
 * wakes the panel too -- it is put back after TE on and the rate set, one frame (8.3 ms) before display on. No clock or
 * power is touched. 0 / absent: as before.
 */
static int ar_off = -1;                 /* (-1: the boot-arg not looked at yet) */
static bool ar_switched_off;
static uint32_t ar_saved;

static void
ar_sleep(void)                          /* (panel_mtx held: the panel just went to sleep) */
{
	if (ar_off < 0) {
		uint32_t on = 0;

		ar_off = PE_parse_boot_argn("disp_off_ar", &on, sizeof(on)) && on == 1;
	}
	if (!ar_off || ar_switched_off) {
		return;
	}
	ar_saved = intf_rd(TEAR_AUTOREFRESH_CONFIG);
	if (ar_saved & (1u << 31)) {
		intf_wr(TEAR_AUTOREFRESH_CONFIG, ar_saved & ~(1u << 31));
		ar_switched_off = true;
		printf("alioth panel: disp_off_ar: the auto-refresh off while the panel sleeps (%#x -> %#x)\n", ar_saved,
		    intf_rd(TEAR_AUTOREFRESH_CONFIG));
	}
}

static void
ar_wake(void)                           /* (before display on) */
{
	if (ar_switched_off) {
		intf_wr(TEAR_AUTOREFRESH_CONFIG, ar_saved);
		ar_switched_off = false;
		delay_for_interval(9, NSEC_PER_MSEC);   /* (one frame at 120 Hz before display on) */
	}
}

static int
panel_wake_steps(void)                  /* (panel_mtx held, or alone: the kernel's start, the way back to the loader) */
{
	static const uint8_t sleep_out[] = { 0x11, 0x00 }, te_on[] = { 0x35, 0x00 }, display_on[] = { 0x29, 0x00 };
	int rc = alioth_dsi_dcs_write(sleep_out, 2, true, 0x05);

	delay_for_interval(120, NSEC_PER_MSEC);
	if (rc == 0) {
		rc = alioth_dsi_dcs_write(te_on, 2, true, 0x39);
	}
	for (unsigned i = 0; rc == 0 && panel_rate != 0 && i < sizeof(k11a_timings) / sizeof(k11a_timings[0]); i++) {
		if (k11a_timings[i].hz == panel_rate) {
			rc = send_switch(&k11a_timings[i]);
		}
	}
	ar_wake();                              /* (disp_off_ar=1: the auto-refresh back, whatever went before) */
	if (rc == 0) {
		rc = alioth_dsi_dcs_write(display_on, 2, true, 0x05);
	}
	panel_asleep = false;
	alioth_panel_woke_at = mach_absolute_time();
	return rc;
}

/*
 * (2026-12-06, PLAN W7/C6 step S0; work/notes/display-off-power-1206.md) Boot-arg disp_census=1, read only: 1 s and 30 s
 * after the panel went to sleep, the frames INTF_1 sent since -- the tear check's height is 0xffff, so without the
 * panel's TE the engine may still start an auto-refresh frame every ~218 ms to a sleeping panel. Nothing is turned off
 * while the panel sleeps today, so the register reads are safe; they are skipped once it is awake. 0 / absent: nothing.
 */
static thread_call_t census_call;
static uint32_t census_frames_at_sleep, census_on = 2;  /* (2: not looked at yet) */
static uint64_t census_slept_at;

static void
census_work(__unused thread_call_param_t p0, __unused thread_call_param_t p1)
{
	uint64_t ns;
	uint32_t frames;

	if (panel_mtx == NULL) {
		return;
	}
	lck_mtx_lock(panel_mtx);
	if (panel_asleep) {
		frames = intf_rd(INTF_FRAME_COUNT);
		absolutetime_to_nanoseconds(mach_absolute_time() - census_slept_at, &ns);
		printf("alioth panel: disp_census: %u frames sent to the sleeping panel in %llu ms (INTF frame count %#x -> %#x), "
		    "autorefresh %#x\n", frames - census_frames_at_sleep, ns / NSEC_PER_MSEC, census_frames_at_sleep, frames,
		    intf_rd(TEAR_AUTOREFRESH_CONFIG));
		if (ns < 2 * NSEC_PER_SEC) {
			uint64_t again;

			nanoseconds_to_absolutetime(30 * NSEC_PER_SEC, &again);
			thread_call_enter_delayed(census_call, census_slept_at + again);
		}
	}
	lck_mtx_unlock(panel_mtx);
}

/*
 * (2026-12-06, work/notes/wake-sources-1206.md section 5) Boot-arg wifi_ps_dark=1: the Wi-Fi station's power save on
 * while the panel sleeps, off when it wakes (the Wi-Fi layer's lx_station_ps: mac80211's BSS_CHANGED_PS for ath11k),
 * from a thread call -- it takes the radio's lock and sends the firmware a command, not for the display's own path.
 * Without a joined network nothing changes. 0 / absent: the power save stays off, as before.
 */
extern int lx_station_ps(int on) __attribute__((weak_import));
static thread_call_t wifi_ps_call;
static int wifi_ps_dark = -1;           /* (-1: not looked at yet) */

static void
wifi_ps_work(thread_call_param_t p0, __unused thread_call_param_t p1)
{
	int on = (int)(uintptr_t)p0;

	if (lx_station_ps != NULL && lx_station_ps(on) != 0 && on) {
		printf("alioth panel: wifi_ps_dark: no joined network: the power save left as it is\n");
	}
}

static void
wifi_ps_panel(bool asleep)
{
	if (wifi_ps_dark < 0) {
		uint32_t on = 0;

		wifi_ps_dark = PE_parse_boot_argn("wifi_ps_dark", &on, sizeof(on)) && on == 1;
		if (wifi_ps_dark) {
			wifi_ps_call = thread_call_allocate_with_options(wifi_ps_work, NULL, THREAD_CALL_PRIORITY_USER, 0);
			wifi_ps_dark = wifi_ps_call != NULL && lx_station_ps != NULL;
			printf("alioth panel: wifi_ps_dark=1: the Wi-Fi power save while the panel sleeps%s\n",
			    wifi_ps_dark ? "" : ": NOT AVAILABLE (no Wi-Fi layer or no thread call)");
		}
	}
	if (wifi_ps_dark) {
		thread_call_enter1(wifi_ps_call, (thread_call_param_t)(uintptr_t)(asleep ? 1 : 0));
	}
}

static void
census_arm(void)                        /* (panel_mtx held: the panel just went to sleep) */
{
	uint64_t later;

	if (census_on == 2) {
		uint32_t on = 0;

		census_on = PE_parse_boot_argn("disp_census", &on, sizeof(on)) && on == 1;
		if (census_on) {
			census_call = thread_call_allocate_with_options(census_work, NULL, THREAD_CALL_PRIORITY_USER, 0);
			census_on = census_call != NULL;
		}
	}
	if (!census_on) {
		return;
	}
	census_slept_at = mach_absolute_time();
	census_frames_at_sleep = intf_rd(INTF_FRAME_COUNT);
	nanoseconds_to_absolutetime(NSEC_PER_SEC, &later);
	thread_call_enter_delayed(census_call, census_slept_at + later);
}

int
alioth_panel_power(bool on)
{
	static const uint8_t display_off[] = { 0x28, 0x00 }, control[] = { 0x53, 0x20 }, sleep_in[] = { 0x10, 0x00 };
	uint32_t enabled = 0;
	uint64_t wake_started, wake_ns;
	int rc;

	PE_parse_boot_argn("panel_sleep", &enabled, sizeof(enabled));
	if (!enabled || on == !panel_asleep || !dsi_init()) {
		return 0;
	}
	lck_mtx_lock(panel_mtx);
	if (!on) {
		if (refresh_call != NULL) {
			thread_call_cancel(refresh_call);
		}
		refresh_full_rate();            /* (the panel wakes with a frame every TE) */
		rc = alioth_dsi_dcs_write(display_off, 2, true, 0x05);
		delay_for_interval(20, NSEC_PER_MSEC);
		if (rc == 0) {
			rc = alioth_dsi_dcs_write(control, 2, true, 0x39);
			alioth_panel_ctrl = control[1];
		}
		if (rc == 0) {
			rc = alioth_dsi_dcs_write(sleep_in, 2, true, 0x05);
		}
		delay_for_interval(120, NSEC_PER_MSEC);
		panel_asleep = rc == 0;
		printf("alioth panel: asleep with the display off%s (%d)\n", rc == 0 ? "" : ": NOT ALL OF IT", rc);
		if (panel_asleep) {
			ar_sleep();             /* (disp_off_ar=1; before the census, which then shows its effect) */
			census_arm();
			wifi_ps_panel(true);    /* (wifi_ps_dark=1) */
		}
		lck_mtx_unlock(panel_mtx);
		return rc;
	}
	if (census_call != NULL) {
		thread_call_cancel(census_call);
	}
	wifi_ps_panel(false);                   /* (wifi_ps_dark=1: the power save off again) */
	wake_started = mach_absolute_time();
	rc = panel_wake_steps();
	absolutetime_to_nanoseconds(mach_absolute_time() - wake_started, &wake_ns);
	/* (12-06: the wake's own time too -- R-6's budget for anything turned off while asleep) */
	printf("alioth panel: awake at %u Hz in %llu ms%s (%d)\n", panel_rate, wake_ns / NSEC_PER_MSEC,
	    rc == 0 ? "" : ": SOMETHING FAILED", rc);
	if (rc == 0 && panel_rate == 120) {
		refresh_arm();
	}
	lck_mtx_unlock(panel_mtx);
	return rc;
}

/*
 * Read-only look at the display engine as the UEFI left it (kona DPU 6.0, live DT qcom,sde-*-off relative to
 * MDSS 0xae00000): which source pipe scans the framebuffer, its stride and size, and the control path's
 * flush and layer state -- what a page flip (SRC0_ADDR + CTL_FLUSH) would have to touch. Registers:
 * sde_hw_sspp.c (SRC_SIZE 0x00, SRC_XY 0x08, OUT_SIZE 0x0c, SRC0_ADDR 0x14, YSTRIDE0 0x24, FORMAT 0x30),
 * sde_hw_ctl.c (LAYER0 0x00, FLUSH 0x18, START 0x1c, TOP 0x14), sde_hw_lm.c (OP_MODE 0x00, OUT_SIZE 0x04).
 */
#define MDSS_PHYS               0x0ae00000UL
static const struct { const char *name; uint32_t off; } dpu_sspp[] = {
	{ "VIG0", 0x5000 }, { "VIG1", 0x7000 }, { "VIG2", 0x9000 }, { "VIG3", 0xb000 },
	{ "DMA0", 0x25000 }, { "DMA1", 0x27000 }, { "DMA2", 0x29000 }, { "DMA3", 0x2b000 },
};
static const uint32_t dpu_ctl[] = { 0x2000, 0x2200, 0x2400, 0x2600, 0x2800, 0x2a00 };
static const uint32_t dpu_lm[] = { 0x45000, 0x46000 };

static void
alioth_dpu_probe(void)
{
	vm_offset_t m = ml_io_map(MDSS_PHYS, 0x90000);
	uint32_t on = 1;

	PE_parse_boot_argn("dpu_probe", &on, sizeof(on));
	if (!on || m == 0) return;
#define MD(o) (*(volatile uint32_t *)(m + (o)))
	printf("alioth dpu: MDSS hw %#x, MDP top %#x\n", MD(0x0), MD(0x1000));
	for (unsigned i = 0; i < sizeof(dpu_sspp) / sizeof(dpu_sspp[0]); i++) {
		uint32_t b = dpu_sspp[i].off;
		uint32_t size = MD(b + 0x00), addr = MD(b + 0x14);
		if (size == 0 && addr == 0) continue;
		printf("alioth dpu: %s src %ux%u at %u,%u -> out %ux%u at %u,%u; addr %#x %#x stride %#x %#x format %#x unpack %#x op %#x\n",
		    dpu_sspp[i].name, size & 0xffff, size >> 16, MD(b + 0x08) & 0xffff, MD(b + 0x08) >> 16,
		    MD(b + 0x0c) & 0xffff, MD(b + 0x0c) >> 16, MD(b + 0x10) & 0xffff, MD(b + 0x10) >> 16,
		    addr, MD(b + 0x18), MD(b + 0x24), MD(b + 0x28), MD(b + 0x30), MD(b + 0x34), MD(b + 0x38));
	}
	for (unsigned i = 0; i < sizeof(dpu_ctl) / sizeof(dpu_ctl[0]); i++) {
		uint32_t b = dpu_ctl[i];
		uint32_t layer0 = MD(b + 0x00), top = MD(b + 0x14);
		if (layer0 == 0 && top == 0) continue;
		printf("alioth dpu: CTL%u layer0 %#x layer1 %#x top %#x flush %#x intf_active %#x\n",
		    i, layer0, MD(b + 0x04), top, MD(b + 0x18), MD(b + 0xf4));
	}
	for (unsigned i = 0; i < sizeof(dpu_lm) / sizeof(dpu_lm[0]); i++) {
		uint32_t b = dpu_lm[i];
		printf("alioth dpu: LM%u op %#x out %ux%u border %#x\n", i, MD(b), MD(b + 4) & 0xffff, MD(b + 4) >> 16, MD(b + 8));
	}
#undef MD
}

/* At display start (hakios.display.c): the rate asked for by panel_hz=, 120 by default. */
void
alioth_panel_start(void)
{
	/* 60 until the display flips buffers (alioth_flip.c): at 120 Hz the transfer fills the whole frame and
	 * a copy into the scanned-out buffer has no idle window left (measured, see k11a_timings). */
	uint32_t hz = alioth_flip_ready() ? 120 : 60, dcs = 1;

	if (!hakios_board_is_alioth()) return;
	alioth_dpu_probe();
	PE_parse_boot_argn("panel_dcs", &dcs, sizeof(dcs));
	PE_parse_boot_argn("panel_hz", &hz, sizeof(hz));
	if (!dcs || hz == 0) {
		printf("alioth panel: refresh left as it is (panel_hz=%u panel_dcs=%u)\n", hz, dcs);
		return;
	}
	if (alioth_panel_set_rate(hz)) {
		/* let a few TEs of the new timing pass before anyone measures them */
		delay_for_interval(50, NSEC_PER_MSEC);
	}
}

uint32_t
alioth_panel_rate(void)
{
	return panel_rate ? panel_rate : 60;
}

/*
 * Page flips. The UEFI scans the framebuffer with source pipe VIG0 (SRC0_ADDR 0x9c000000, stride 4320,
 * 1080 x 2400, through CTL0 and LM0 -- read at boot by alioth_dpu_probe()), and the transfer is held to the
 * panel's scan model for the whole frame (see k11a_timings), so nothing written into the scanned buffer
 * can avoid tearing. Instead the frame is drawn into another buffer and the pipe is pointed at it:
 * SRC0_ADDR is double-buffered; CTL_FLUSH's VIG0 bit (sde_hw_ctl.c, DPU 6.x: VIG0 bit 0) makes the new
 * address take effect at the start of the next frame (each TE with the UEFI's auto-refresh) and clears
 * itself when it has. The buffers stay inside the cont_splash_region the bootloader reserved for the
 * display (0x9c000000 + 0x2300000, live DT), which nothing else uses.
 *
 * Whether the display engine really reads a buffer of ours is checked, not assumed: INTF_1's MISR (a
 * signature of what leaves the interface, every frame; sde_hw_intf.c INTF_MISR_CTRL 0x180 / SIGNATURE
 * 0x184) must be the same for an exact copy of the shown frame and differ for a copy with one pixel changed.
 */
#define VIG0_OFF                0x5000
#define SSPP_SRC_SIZE           0x00
#define SSPP_SRC0_ADDR          0x14
#define SSPP_SRC_YSTRIDE0       0x24
#define CTL0_OFF                0x2000
#define CTL_LAYER0              0x00
#define CTL_FLUSH               0x18
#define CTL_FLUSH_VIG0          (1u << 0)
#define INTF_MISR_CTRL          0x180
#define INTF_MISR_SIGNATURE     0x184
#define MISR_ENABLE             (1u << 8)
#define MISR_STATUS             (1u << 9)
#define MISR_STATUS_CLEAR       (1u << 10)
#define MISR_INPUT_SEL_DATA     (1u << 24)
#define MISR_FREE_RUN           (1u << 31)

static vm_offset_t mdss;
static uint32_t flip_latch_us_max, flip_timeouts;
static uint64_t flip_issued;
int alioth_flip_to(uint64_t phys, uint32_t timeout_us);
int alioth_flip_wait(uint32_t timeout_us);

static inline uint32_t md_rd(uint32_t off) { return *(volatile uint32_t *)(mdss + off); }

/*
 * (2026-12-01) What VIG0 was last told to scan, as written here: hakios.screen.c's screenshot reads it, so that it never
 * touches the display engine's registers (they may be unclocked while the display is off). 0 until the first look.
 */
static volatile uint32_t shown_addr, shown_size, shown_stride;

static inline void
md_wr(uint32_t off, uint32_t v)
{
	__asm__ volatile("dsb sy" ::: "memory");       /* the pixels before the address */
	*(volatile uint32_t *)(mdss + off) = v;
	__asm__ volatile("dsb sy" ::: "memory");
	if (off == VIG0_OFF + SSPP_SRC0_ADDR) {
		shown_addr = v;
	} else if (off == VIG0_OFF + SSPP_SRC_SIZE) {
		shown_size = v;
	} else if (off == VIG0_OFF + SSPP_SRC_YSTRIDE0) {
		shown_stride = v & 0xffff;
	}
}

/* VIG0's source as last written (and as found at the start): its physical address, size and row stride; 0 if unknown */
int alioth_shown(uint64_t *phys, uint32_t *width, uint32_t *height, uint32_t *stride);

int
alioth_shown(uint64_t *phys, uint32_t *width, uint32_t *height, uint32_t *stride)
{
	if (shown_addr == 0 || shown_size == 0 || shown_stride == 0) {
		return 0;
	}
	*phys = shown_addr;
	*width = shown_size & 0xffff;
	*height = shown_size >> 16;
	*stride = shown_stride;
	return 1;
}

/*
 * VIG0 as the UEFI sets it: the framebuffer at `fb_phys`, the panel's size, unscaled (the scaler off, the
 * pixel extension asking for the source's size -- the UEFI's own values, read on this phone). Taken at the
 * next frame.
 */
#define VIG0_SCALER_OP          (VIG0_OFF + 0xa00 + 0x04)
static void
scan_restore(uint64_t fb_phys, uint32_t stride, uint32_t width, uint32_t height)
{
	md_wr(VIG0_OFF + SSPP_SRC_SIZE, height << 16 | width);
	md_wr(VIG0_OFF + 0x08, 0);                                      /* SRC_XY */
	md_wr(VIG0_OFF + SSPP_SRC_YSTRIDE0, stride);
	for (unsigned c = 0; c < 3; c++) {
		md_wr(VIG0_OFF + 0x100 + 0x10 * c, 0);                  /* pixel extension LR, TB, requested pixels */
		md_wr(VIG0_OFF + 0x104 + 0x10 * c, 0);
		md_wr(VIG0_OFF + 0x108 + 0x10 * c, height << 16 | width);
	}
	md_wr(VIG0_SCALER_OP, 0);
	md_wr(VIG0_OFF + SSPP_SRC0_ADDR, (uint32_t)fb_phys);
	md_wr(CTL0_OFF + CTL_FLUSH, CTL_FLUSH_VIG0);
}

/* The pipe, the path and the panel as the flip needs them; 1 when they are. */
int
alioth_flip_probe(uint64_t fb_phys, uint32_t stride, uint32_t width, uint32_t height)
{
	if (!hakios_board_is_alioth() || !dsi_init()) return 0;
	if (mdss == 0) mdss = ml_io_map(MDSS_PHYS, 0x90000);
	if (mdss == 0) return 0;
	panel_awake_at_start();
	{
		uint32_t at = md_rd(VIG0_OFF + SSPP_SRC0_ADDR), sz = md_rd(VIG0_OFF + SSPP_SRC_SIZE);

		if (at >= (uint32_t)fb_phys && at < (uint32_t)fb_phys + 0x2300000u &&
		    (at != (uint32_t)fb_phys || sz != (height << 16 | width) || (md_rd(VIG0_SCALER_OP) & 1))) {
			/* a kernel before this one (same loader session) left another buffer or a surface shown: the UEFI's again */
			printf("alioth flip: an earlier run left VIG0 at %#x (%ux%u, stride %u, scaler op %#x): back to the UEFI's setting\n",
			    at, sz & 0xffff, sz >> 16, md_rd(VIG0_OFF + SSPP_SRC_YSTRIDE0) & 0xffff, md_rd(VIG0_SCALER_OP));
			scan_restore(fb_phys, stride, width, height);
			flip_issued = mach_absolute_time();
			(void)alioth_flip_wait(100000);
		}
	}
	uint32_t addr = md_rd(VIG0_OFF + SSPP_SRC0_ADDR), ys = md_rd(VIG0_OFF + SSPP_SRC_YSTRIDE0) & 0xffff;
	uint32_t size = md_rd(VIG0_OFF + SSPP_SRC_SIZE), layer = md_rd(CTL0_OFF + CTL_LAYER0);
	if (shown_addr == 0) {          /* (as found, until a write here: hakios.screen.c) */
		shown_addr = addr;
		shown_size = size;
		shown_stride = ys;
	}
	uint32_t refresh = intf_rd(TEAR_AUTOREFRESH_CONFIG);
	printf("alioth flip: VIG0 addr %#x stride %u size %ux%u, CTL0 layer0 %#x flush %#x, autorefresh %#x\n",
	    addr, ys, size & 0xffff, size >> 16, layer, md_rd(CTL0_OFF + CTL_FLUSH), refresh);
	if (addr != (uint32_t)fb_phys || ys != stride || (size & 0xffff) != width || (size >> 16) != height ||
	    (layer & 7) == 0 || !(refresh & 0x80000000u)) {
		printf("alioth flip: the display engine is not set up as expected: no flips\n");
		return 0;
	}
	return 1;
}

/* Point VIG0 at `phys` and wait until the engine has taken it (the flush bit clears). 1 when it has. */
int
alioth_flip_to(uint64_t phys, uint32_t timeout_us)
{
	uint64_t start = mach_absolute_time(), ns;

	if (mdss == 0) return 0;
	md_wr(VIG0_OFF + SSPP_SRC0_ADDR, (uint32_t)phys);
	md_wr(CTL0_OFF + CTL_FLUSH, CTL_FLUSH_VIG0);
	for (;;) {
		if (!(md_rd(CTL0_OFF + CTL_FLUSH) & CTL_FLUSH_VIG0)) {
			absolutetime_to_nanoseconds(mach_absolute_time() - start, &ns);
			if (ns / 1000 > flip_latch_us_max) flip_latch_us_max = (uint32_t)(ns / 1000);
			return 1;
		}
		absolutetime_to_nanoseconds(mach_absolute_time() - start, &ns);
		if (ns / 1000 >= timeout_us) {
			if (flip_timeouts++ < 8) printf("alioth flip: %#llx not taken after %u us (flush %#x)\n", phys, timeout_us,
				    md_rd(CTL0_OFF + CTL_FLUSH));
			return 0;
		}
		uint64_t left = timeout_us - ns / 1000;
		delay_for_interval(left > 2000 ? 500 : 50, NSEC_PER_USEC);
	}
}

uint32_t alioth_flip_latch_max_us(void) { return flip_latch_us_max; }

/* The engine's write pointer: how many lines of the frame being sent have gone (0 or all when it is idle). */
uint32_t alioth_panel_line(void) { return intf != 0 ? intf_rd(TEAR_LINE_COUNT) & 0xffff : 0; }

/* The same in two halves: point VIG0 at `phys` now, and (before drawing into the old buffer) wait for it. */

void
alioth_flip_issue(uint64_t phys)
{
	if (mdss == 0) return;
	md_wr(VIG0_OFF + SSPP_SRC0_ADDR, (uint32_t)phys);
	md_wr(CTL0_OFF + CTL_FLUSH, CTL_FLUSH_VIG0);
	flip_issued = mach_absolute_time();
}

/* 1 when the flip issued last has been taken, now, without waiting (fb_swap_early=3) */
int
alioth_flip_taken(void)
{
	return mdss != 0 && !(md_rd(CTL0_OFF + CTL_FLUSH) & CTL_FLUSH_VIG0);
}

/* 1 when the flip issued last has been taken (at once if it has already), 0 after timeout_us without */
int
alioth_flip_wait(uint32_t timeout_us)
{
	uint64_t start = mach_absolute_time(), ns;

	if (mdss == 0) return 0;
	for (;;) {
		if (!(md_rd(CTL0_OFF + CTL_FLUSH) & CTL_FLUSH_VIG0)) {
			absolutetime_to_nanoseconds(mach_absolute_time() - flip_issued, &ns);
			if (ns / 1000 > flip_latch_us_max) flip_latch_us_max = (uint32_t)(ns / 1000);
			return 1;
		}
		absolutetime_to_nanoseconds(mach_absolute_time() - start, &ns);
		if (ns / 1000 >= timeout_us) {
			if (flip_timeouts++ < 8) printf("alioth flip: not taken after %u us more (flush %#x)\n", timeout_us,
				    md_rd(CTL0_OFF + CTL_FLUSH));
			return 0;
		}
		/* (100 us: when the flip was taken is when the TE came, which the framebuffer keeps its refreshes to) */
		delay_for_interval(timeout_us - ns / 1000 > 2000 ? 100 : 50, NSEC_PER_USEC);
	}
}

/*
 * Scan-out of a surface as CoreAnimation drew it (1125 x 2436, the iPhone X's size) onto the 1080 x 2400
 * panel: VIG0's source is the surface, and its scaler -- QSEED3 v3.0 at VIG + 0xa00 (Linux dpu catalog,
 * dpu_vig_sblk_qseed3_3_0) -- makes the panel's size of it, bilinear, without coefficient tables, as
 * mainline Linux programs it (dpu_plane.c _dpu_plane_setup_scaler3, dpu_hw_util.c dpu_hw_setup_scaler3):
 * phase steps src/dst in 2^-21, preloads 4 and 2 (QSEED4 defaults, version >= 0x3000), OP_MODE enable |
 * BIL << 16 | not-DX (14) | blend (31); the pixel extension asks for the source's size (dpu_hw_sspp.c
 * setup_pe_config). Everything is double-buffered and taken with the flush, at the next frame.
 */
#define SSPP_SRC_XY             0x08
#define SSPP_OUT_SIZE           0x0c
#define SSPP_SRC_OP_MODE        0x38
#define SSPP_PE_C0_LR           0x100   /* then TB 0x104, REQ_PIXELS 0x108; C1C2 at 0x110, C3 at 0x120 */
#define VIG0_SCALER             (VIG0_OFF + 0xa00)
#define QS_HW_VERSION           0x00
#define QS_OP_MODE              0x04
#define QS_PHASE_STEP_Y_H       0x10
#define QS_PHASE_STEP_Y_V       0x14
#define QS_PHASE_STEP_UV_H      0x18
#define QS_PHASE_STEP_UV_V      0x1c
#define QS_PRELOAD              0x20
#define QS_SRC_SIZE_Y_RGB_A     0x40
#define QS_SRC_SIZE_UV          0x44
#define QS_DST_SIZE             0x48
#define QS_PHASE_INIT_Y_H       0x90    /* Y_V 0x94, UV_H 0x98, UV_V 0x9c */

static bool scan_saved;
static uint32_t uefi_src_size, uefi_stride, uefi_qs_op, uefi_src_op, uefi_pe[9];
static const uint32_t pe_regs[9] = { 0x100, 0x104, 0x108, 0x110, 0x114, 0x118, 0x120, 0x124, 0x128 };

static void
scan_save(void)
{
	if (scan_saved || mdss == 0) return;
	uefi_src_size = md_rd(VIG0_OFF + SSPP_SRC_SIZE);
	uefi_stride = md_rd(VIG0_OFF + SSPP_SRC_YSTRIDE0);
	uefi_qs_op = md_rd(VIG0_SCALER + QS_OP_MODE);
	uefi_src_op = md_rd(VIG0_OFF + SSPP_SRC_OP_MODE);
	for (unsigned i = 0; i < 9; i++) uefi_pe[i] = md_rd(VIG0_OFF + pe_regs[i]);
	scan_saved = true;
	printf("alioth scan: VIG0 as the UEFI left it: src %#x stride %u out %#x op %#x scaler v%#x op %#x, pixel extension %#x %#x %#x\n",
	    uefi_src_size, uefi_stride, md_rd(VIG0_OFF + SSPP_OUT_SIZE), uefi_src_op, md_rd(VIG0_SCALER + QS_HW_VERSION), uefi_qs_op,
	    uefi_pe[0], uefi_pe[1], uefi_pe[2]);
}

/*
 * VIG0 to scan `phys` (w x h, `stride` bytes a row) onto the panel's whole size, scaled if it is not that
 * size; w = 0: back to the UEFI's own setting (the panel's size, no scaling) at `phys`. Taken at the next
 * frame, like a flip (alioth_flip_wait()).
 */
void
alioth_scan_source(uint64_t phys, uint32_t w, uint32_t h, uint32_t stride)
{
	uint32_t out, ow, oh;

	if (mdss == 0) return;
	scan_save();
	out = md_rd(VIG0_OFF + SSPP_OUT_SIZE);
	ow = out & 0xffff;
	oh = out >> 16;
	if (w == 0 || (w == ow && h == oh)) {
		md_wr(VIG0_OFF + SSPP_SRC_SIZE, w == 0 ? uefi_src_size : (h << 16 | w));
		md_wr(VIG0_OFF + SSPP_SRC_YSTRIDE0, w == 0 ? uefi_stride : stride);
		for (unsigned i = 0; i < 9; i++) md_wr(VIG0_OFF + pe_regs[i], uefi_pe[i]);
		md_wr(VIG0_SCALER + QS_OP_MODE, uefi_qs_op);
	} else {
		uint32_t step_x = (uint32_t)(((uint64_t)w << 21) / ow), step_y = (uint32_t)(((uint64_t)h << 21) / oh);

		md_wr(VIG0_OFF + SSPP_SRC_SIZE, h << 16 | w);
		md_wr(VIG0_OFF + SSPP_SRC_XY, 0);
		md_wr(VIG0_OFF + SSPP_SRC_YSTRIDE0, stride);
		for (unsigned c = 0; c < 3; c++) {
			md_wr(VIG0_OFF + SSPP_PE_C0_LR + 0x10 * c, 0);
			md_wr(VIG0_OFF + SSPP_PE_C0_LR + 0x10 * c + 4, 0);
			md_wr(VIG0_OFF + SSPP_PE_C0_LR + 0x10 * c + 8, h << 16 | w);
		}
		md_wr(VIG0_SCALER + QS_PHASE_INIT_Y_H, 0);
		md_wr(VIG0_SCALER + QS_PHASE_INIT_Y_H + 4, 0);
		md_wr(VIG0_SCALER + QS_PHASE_INIT_Y_H + 8, 0);
		md_wr(VIG0_SCALER + QS_PHASE_INIT_Y_H + 12, 0);
		md_wr(VIG0_SCALER + QS_PHASE_STEP_Y_H, step_x & 0xffffff);
		md_wr(VIG0_SCALER + QS_PHASE_STEP_Y_V, step_y & 0xffffff);
		md_wr(VIG0_SCALER + QS_PHASE_STEP_UV_H, step_x & 0xffffff);
		md_wr(VIG0_SCALER + QS_PHASE_STEP_UV_V, step_y & 0xffffff);
		md_wr(VIG0_SCALER + QS_PRELOAD, 4u | 2u << 8 | 4u << 16 | 2u << 24);
		md_wr(VIG0_SCALER + QS_SRC_SIZE_Y_RGB_A, h << 16 | w);
		md_wr(VIG0_SCALER + QS_SRC_SIZE_UV, h << 16 | w);
		md_wr(VIG0_SCALER + QS_DST_SIZE, oh << 16 | ow);
		md_wr(VIG0_SCALER + QS_OP_MODE, 1u << 0 | 3u << 16 | 1u << 14 | 1u << 31);
	}
	md_wr(VIG0_OFF + SSPP_SRC0_ADDR, (uint32_t)phys);
	md_wr(CTL0_OFF + CTL_FLUSH, CTL_FLUSH_VIG0);
	flip_issued = mach_absolute_time();
}

/*
 * On the way back to the loader (osfmk/arm64/loader_return.c): VIG0 as the UEFI had it, on its framebuffer,
 * whatever this kernel last showed -- a buffer of its own or one of CoreAnimation's surfaces, scaled -- so
 * that what the loader draws is seen. No waiting: it is taken at the next frame.
 *
 * If the display was off when the run ended (the side button, then a test run's minutes up; or a panic meanwhile),
 * the panel is woken first and lit -- the display's off left 0 -- or nothing the loader draws is seen and the phone
 * looks dead in its loader (2026-11-02). Lit or awake, the panel is then set to DBV 175, the loader's own level
 * (iOS starts dimmer, at 78: the backlight's ALIOTH_BL_INIT; 78 made the loader's screen too dark to read, the owner
 * said 2026-11-15): the loader's screen is still text that stays put for as long as nobody sends a
 * command, on an OLED, and iOS may have left the panel at any level (the owner, 2026-11-09: burn-in). One processor
 * is left, its interrupts off: no lock is taken and nothing printed (dsi_alone); the waits are loops; what happened
 * goes to the loader's log.
 */
extern void loader_log_putc(char c);

void
alioth_display_quiesce(void)
{
	if (mdss == 0) return;
	if (dsi != NULL && !dsi_dead) {
		static const uint8_t dim[] = { 0x51, 0x00, 0xaf };
		const char *said = NULL;
		int rc = 0;

		dsi_alone = true;
		if (panel_asleep) {
			rc = panel_wake_steps();
			said = rc == 0 ? "alioth panel: awake again for the loader (the display was off at the run's end)\n" :
			    "alioth panel: THE PANEL DID NOT WAKE for the loader (the display was off at the run's end)\n";
		}
		if (rc == 0 && alioth_dsi_dcs_write(dim, 3, true, 0) != 0) {
			said = "alioth panel: the loader's dim level (DBV 175) was not taken\n";
		}
		for (; said != NULL && *said != 0; said++) {
			loader_log_putc(*said);
		}
	}
	if (intf != 0) {
		refresh_full_rate();            /* (the UEFI's auto-refresh as it left it: a frame every TE) */
	}
	if (scan_saved) {
		scan_restore(0x9c000000ULL, uefi_stride, uefi_src_size & 0xffff, uefi_src_size >> 16);
	} else if (md_rd(VIG0_OFF + SSPP_SRC0_ADDR) != 0x9c000000u) {
		md_wr(VIG0_OFF + SSPP_SRC0_ADDR, 0x9c000000u);          /* (flips only: the first buffer, the UEFI's) */
		md_wr(CTL0_OFF + CTL_FLUSH, CTL_FLUSH_VIG0);
	}
}

/* The interface's signature of the frame it sends, after `frames` more frames have gone out. */
static bool misr_on;

uint32_t
alioth_flip_misr(unsigned frames)
{
	if (intf == 0) return 0;
	if (!misr_on) {
		intf_wr(INTF_MISR_CTRL, MISR_STATUS_CLEAR);
		intf_wr(INTF_MISR_CTRL, MISR_ENABLE | MISR_FREE_RUN | MISR_INPUT_SEL_DATA | 1);
		misr_on = true;
		frames++;
	}
	for (unsigned i = 0; i < frames; i++) {
		/* a frame at 60 Hz is 16.5 ms; the signature then belongs to a frame wholly from the buffer now set */
		delay_for_interval(20, NSEC_PER_MSEC);
	}
	return intf_rd(INTF_MISR_SIGNATURE);
}

void
alioth_flip_misr_off(void)
{
	if (intf) intf_wr(INTF_MISR_CTRL, MISR_STATUS_CLEAR);
	misr_on = false;
}

/*
 * Colour correction for the whole picture (iOS's invert / grayscale / Night Shift / colour filters, which a real
 * iPhone's display hardware applies; MiniIOMobileFramebuffer.cpp works out the matrix): DSPP_0's PCC, which layer
 * mixer 0 -- VIG0's -- feeds (kona catalog: LM_0 -> DSPP_0, no mux; the live DT's qcom,sde-dspp-pcc 0x1700 in
 * DSPP_0 at 0x55000). Downstream sde_hw_color_proc_v4.c sde_setup_dspp_pccv4: per output channel o (R, G, B)
 * the constant at +0x04 + 4o, the coefficients of input R / G / B at +0x10 / +0x1c / +0x28 + 4o, the second-order
 * terms RG RB GB RGB RR GG BB at +0x34 .. +0x84 (written 0), PCC_EN bit 0 of +0x00. The coefficients: 18-bit
 * two's complement, 1.0 = 0x8000 (pcc_test=1). The constant: 16-bit two's complement in the same units -- full
 * white is 0x7fff, and 0x8000 is -1.0, a black screen (pcc_test=3, 2026-10-31 19:58: a constant alone on a
 * black frame, 0x7fff gave white's signature, 0x8000 and 0x10000 black's). Double-buffered: taken with
 * CTL_FLUSH's DSPP_0 bit at the next frame. (work/research/color-matrix.md)
 */
#define DSPP0_PCC               0x56700
#define CTL_FLUSH_DSPP0         (1u << 13)
#define PCC_ONE                 0x8000
#define PCC_CONSTANT_ONE        0x7fff

void alioth_pcc_set(const int32_t m[3][3], const int32_t c[3], int on);
void alioth_pcc_test(unsigned mode);

void
alioth_pcc_set(const int32_t m[3][3], const int32_t c[3], int on)
{
	if (mdss == 0) return;
	if (on) {
		for (unsigned o = 0; o < 3; o++) {
			md_wr(DSPP0_PCC + 0x04 + 4 * o, (uint32_t)c[o] & 0xffff);
			for (unsigned i = 0; i < 3; i++) md_wr(DSPP0_PCC + 0x10 + 0xc * i + 4 * o, (uint32_t)m[o][i] & 0x3ffff);
		}
		for (uint32_t r = 0x34; r <= 0x84; r += 4) md_wr(DSPP0_PCC + r, 0);
	}
	md_wr(DSPP0_PCC, on ? 1 : 0);
	/* (VIG0's bit too: a flip's flush written over ours must not leave it out -- the same address taken again is nothing) */
	md_wr(CTL0_OFF + CTL_FLUSH, CTL_FLUSH_DSPP0 | CTL_FLUSH_VIG0);
}

/*
 * boot-arg pcc_test=1 (2: the inverted picture held 10 s, to be seen): is DSPP_0's PCC in VIG0's path, and is
 * 1.0 = 0x8000? INTF_1's signature of the frame as found, with the PCC at identity (must be the same), inverted
 * (must differ), off again (the same). 2026-10-31 19:36: same / different / same -- it is, and it is.
 * (2 holds the framebuffer's start, which backboardd waits on: its displays were not up in time and SpringBoard
 * asserted in -[FBSDisplayMonitor _init...] over and over. For the eyes only, never with a system to use.)
 */
void
alioth_pcc_test(unsigned mode)
{
	static const int32_t id[3][3] = { { PCC_ONE, 0, 0 }, { 0, PCC_ONE, 0 }, { 0, 0, PCC_ONE } };
	static const int32_t inv[3][3] = { { -PCC_ONE, 0, 0 }, { 0, -PCC_ONE, 0 }, { 0, 0, -PCC_ONE } };
	static const int32_t zero[3] = { 0, 0, 0 }, one[3] = { PCC_CONSTANT_ONE, PCC_CONSTANT_ONE, PCC_CONSTANT_ONE };
	uint32_t a, b, c, d;

	if (mdss == 0 || intf == 0) return;
	printf("alioth pcc: DSPP_0's PCC as found: enable %#x, constants %#x %#x %#x, R %#x %#x %#x\n", md_rd(DSPP0_PCC),
	    md_rd(DSPP0_PCC + 4), md_rd(DSPP0_PCC + 8), md_rd(DSPP0_PCC + 0xc), md_rd(DSPP0_PCC + 0x10), md_rd(DSPP0_PCC + 0x14),
	    md_rd(DSPP0_PCC + 0x18));
	a = alioth_flip_misr(2);
	alioth_pcc_set(id, zero, 1);
	b = alioth_flip_misr(3);
	alioth_pcc_set(inv, one, 1);
	c = alioth_flip_misr(3);
	if (mode >= 2) {
		printf("alioth pcc: the picture inverted for 10 s\n");
		delay_for_interval(10, NSEC_PER_SEC);
	}
	alioth_pcc_set(id, zero, 0);
	d = alioth_flip_misr(3);
	alioth_flip_misr_off();
	printf("alioth pcc: test: signature %#x, identity %#x (%s), inverted %#x (%s), off %#x (%s); flush %#x: %s\n", a, b,
	    b == a ? "same" : "DIFFERENT", c, c != a ? "different" : "SAME", d, d == a ? "same" : "DIFFERENT",
	    md_rd(CTL0_OFF + CTL_FLUSH), a != 0 && b == a && c != a && d == a ? "THE PCC IS IN THE PATH, 1.0 = 0x8000" :
	    c == a ? "the PCC changes nothing: not in the path (or not flushed)" : "the PCC is in the path, 1.0 is NOT 0x8000");
}

/* The TE period now, from the tear check's line counter wrapping (ns), 0 if it does not move. */
uint64_t
alioth_panel_frame_ns(void)
{
	uint64_t start = mach_absolute_time(), first = 0, last = 0, ns;
	uint32_t prev = intf_rd(TEAR_INT_COUNT_VAL) & 0xffff;
	unsigned wraps = 0;

	if (intf == 0) return 0;
	while (wraps < 9) {
		delay_for_interval(50, NSEC_PER_USEC);
		uint32_t raw = intf_rd(TEAR_INT_COUNT_VAL) & 0xffff;
		uint64_t now = mach_absolute_time();
		if (raw < prev) {
			if (wraps++ == 0) first = now;
			last = now;
		}
		prev = raw;
		absolutetime_to_nanoseconds(now - start, &ns);
		if (ns > 300000000) return 0;
	}
	absolutetime_to_nanoseconds(last - first, &ns);
	return ns / (wraps - 1);
}

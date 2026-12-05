/*
 * USB host mode (OTG) for the Redmi K40 -- a keyboard and a mouse through a USB-C adapter or hub. (2026-12-01)
 *
 *   otg=1   a look, reading only: the PM8150B's Type-C port (peripheral 0x15), its OTG boost (DCDC, 0x11) and its
 *           USB input (0x13) through the PMIC arbiter -- which channels they are, and whether this system may write
 *           through them -- and the USB controller's xHCI capability registers and Qualcomm wrapper. Said at the
 *           start, then again on every change (polled every 250 ms), and what changed once more at the run's end
 *           (hakios_otg_quiesce()). Nothing is written: safe with the loader's own link (no usb= needed), with a
 *           cable or an adapter plugged in and out during the run. otg_xhci=0 leaves the xHCI registers unread.
 *   otg=2   and the port may give power (12-01): otg=1 found it left by the boot chain as sink only (Type-C MODE_CFG
 *           0x1544 = 0x02), so an adapter was not even seen, and the OTG boost switched by the Type-C hardware itself
 *           (OTG_CFG 0x1153 bit 1). So the port is made dual role, trying to be the sink first (0x1544 bits 4:0 = 0x10),
 *           and the PMIC gives 5 V only where it is the source and sees a device's Rd -- off again by itself when the
 *           device goes. Never written: source only, CMD_OTG (the boost by software). Before it: the boost's current
 *           limit 0x1152 from 2000 mA down to 1000 mA (bits 2:0 = 1); only once the port is detached and the USB input
 *           has no VBUS from outside (a computer's or a charger's cable out); each write read back. An OTG fault or a
 *           VBUS error: sink only again for the rest of the run. At the run's end both registers are put back as found.
 *   otg=3   and the controller as a USB host for a keyboard and a mouse (hakios.usbhost.c, hakios.usbhid.c),
 *           with usb=2 (the loader lends the controller); hakios.usb.c then leaves it alone this run.
 *   otg=4.. act as otg=3.
 *   usb=2 / usb=3 alone (2026-12-01): otg=2's dual role, and the controller a host whenever a device is on the port
 *           and the device side usb= asks for otherwise (role_step()); usb_host=0: never a host.
 *
 * What the look is for (work/research/otg-plan-1130.md, step 1): how the firmware leaves the port's mode (sink only?
 * dual role?), what an adapter shows (attached, this phone the source, Rd seen), whether the DCDC and Type-C channels
 * are this system's (0) to write, whether the firmware on the loader's core turns the 5 V on by itself when a device
 * is plugged in, and the xHCI's parameters (ports, slots, scratchpads, context size, which port is USB 2).
 *
 * Register facts: Linux drivers/usb/typec/tcpm/qcom/qcom_pmic_typec_port.c and drivers/regulator/qcom_usb_vbus-
 * regulator.c, the vendor kernel's smb5-reg.h; the arbiter as hakios.torch.c reads it; the controller's addresses and
 * its readability check as hakios.usb.c has them; the xHCI capability layout from the xHCI 1.2 specification.
 */
#include <stdarg.h>
#include <kern/clock.h>
#include <kern/thread.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <machine/machine_routines.h>
#include <pexpert/pexpert.h>
#include <sys/hakios.input.h>
#include <sys/systm.h>

extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);
extern kern_return_t thread_terminate(thread_t thread);
extern void loader_log_putc(char c);
extern void thread_set_thread_name(thread_t thread, const char *name);

void hakios_otg_init(void);
void hakios_otg_quiesce(void);
extern int hakios_usbhost_start(bool automatic_roles);        /* hakios.usbhost.c: otg=3, or usb=2/3's host mode */
extern void hakios_usbhost_quiesce(void);
extern void hakios_usbhost_role(bool on);
extern void hakios_usb_device_pause(bool pause);              /* hakios.usb.c */

static uint32_t level, xhci_wanted = 1;
/*
 * (2026-12-01, the owner's pick) usb=2 / usb=3 with host mode: no otg= needed. The port is dual role as with otg=2,
 * and the controller goes back and forth by what is on it (role_step()): a device or an adapter (this phone the
 * source, Rd seen) -> USB host (hakios.usbhost.c); anything else (a computer, a charger, nothing) -> the device side
 * that usb= asks for (hakios.usb.c: a serial port, or an iPhone). usb_host=0: the device side only, as before. Only
 * with the controller lent (usbfree=1). The port's every change is not said then (otg_verbose=1 says it).
 */
static bool auto_roles, quiet;
static volatile bool leaving;
static uint64_t polls, changes, failures;
/*
 * (12-06, PLAN W1 / notes/wake-sources-1206.md) VBUS from outside as the last look saw it, for hakios.usb.c's
 * usb_idle_ms: -1 not known (no look yet, or the USB input unread), 0 none (no computer or charger cable), 1 there.
 */
static volatile int vbus_seen = -1;
int hakios_otg_vbus(void);
int
hakios_otg_vbus(void)
{
	return vbus_seen;
}

/* every line into the loader's log as well, and to the console while it may be written (not at the run's end) */
static void say(const char *format, ...) __printflike(1, 2);

static void
say(const char *format, ...)
{
	char line[540];
	va_list list;

	va_start(list, format);
	vsnprintf(line, sizeof(line), format, list);
	va_end(list);
	for (const char *c = line; *c != 0; c++) {
		loader_log_putc(*c);
	}
	if (!leaving && ml_get_interrupts_enabled()) {
		printf("%s", line);
	}
}

/*
 * The changes are kept as well, with the seconds since boot, and said again at the run's end: a long run's log keeps
 * its beginning and its end, and a plug-in minutes into the run falls in between.
 */
#define NOTES                   64
static char notes[NOTES][480];
static unsigned noted;

static void note(const char *format, ...) __printflike(1, 2);

static void
note(const char *format, ...)
{
	char *slot = notes[noted++ % NOTES];
	uint64_t ns;
	va_list list;
	int n;

	absolutetime_to_nanoseconds(mach_absolute_time(), &ns);
	n = snprintf(slot, sizeof(notes[0]), "%llu.%03llu s: ", ns / NSEC_PER_SEC, ns / NSEC_PER_MSEC % 1000);
	va_start(list, format);
	vsnprintf(slot + n, sizeof(notes[0]) - (size_t)n, format, list);
	va_end(list);
	say("otg: %s\n", slot);
}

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

/* ---- the PMIC arbiter (version 5), reading only ---------------------------------------------------------------- */

#define ARB_CORE_PHYS           0x0c440000UL    /* the version, and which peripheral each channel is */
#define ARB_CORE_SIZE           0x1100UL
#define ARB_CNFG_PHYS           0x0c40a000UL    /* which system may write through each channel */
#define ARB_CNFG_SIZE           0x1000UL
#define ARB_OBSERVER_PHYS       0x0e600000UL    /* reads: 0x80 per channel for our system (the first) */
#define ARB_OBSERVER_SIZE       0x10000UL
#define ARB_SYSTEM              0               /* who we are to the arbiter: the device tree's "qcom,ee" */

#define ARB_VERSION             0x000
#define ARB_VERSION_5           0x50000000u
#define ARB_VERSION_7           0x70000000u
#define ARB_FEATURES            0x004
#define ARB_CHANNEL(n)          (0x900 + 4 * (n))       /* [19:8] slave and peripheral */
#define ARB_OWNER(n)            (0x700 + 4 * (n))       /* [2:0] the system that may write through channel n */
#define ARB_MAX_CHANNELS        512

#define CHANNEL_COMMAND         0x00
#define CHANNEL_STATUS          0x08
#define OBSERVER_DATA0          0x18
#define OBSERVER_DATA1          0x1c
#define STATUS_DONE             0x1
#define STATUS_FAILURE          0x2
#define STATUS_DENIED           0x4
#define STATUS_DROPPED          0x8
#define COMMAND_READ            (1u << 27)      /* "extended register read long"; [11:4] register, [2:0] bytes - 1 */
#define COMMAND_WRITE           (0u << 27)      /* "extended register write long"; [11:4] register, [2:0] bytes - 1 */
#define CHANNEL_WDATA0          0x10
#define ARB_CHNLS_PHYS          0x0c600000UL    /* writes: 0x10000 per channel (otg=2 only) */
#define TRANSFER_TIMEOUT_US     2000
#define DROPPED                 "the transfer was dropped"

struct peripheral {
	const char *    name;
	uint16_t        id;             /* slave << 8 | peripheral */
	uint16_t        channel;
	uint8_t         owner;
	bool            found, writable;
	vm_offset_t     write;          /* its write channel, mapped for otg=2 only */
};
static struct peripheral dcdc = { .name = "SMB5 DCDC (the OTG boost)", .id = 0x211 };
static struct peripheral usbin = { .name = "SMB5 USBIN (the USB input)", .id = 0x213 };
static struct peripheral typec = { .name = "SMB5 Type-C port", .id = 0x215 };
static struct peripheral pdphy = { .name = "PD PHY", .id = 0x217 };
static struct peripheral *const peripherals[] = { &dcdc, &usbin, &typec, &pdphy };

static vm_offset_t arb_core, arb_cnfg, arb_observer;

/* (one transfer at a time with the buttons' and the battery's drivers; at the run's end the others are stopped) */
static void
lock(void)
{
	if (!leaving) {
		hakios_spmi_lock();
	}
}

static void
unlock(void)
{
	if (!leaving) {
		hakios_spmi_unlock();
	}
}

static const char *
wait_done(vm_offset_t channel)
{
	uint64_t start = mach_absolute_time(), interval;
	uint32_t status;

	nanoseconds_to_absolutetime(TRANSFER_TIMEOUT_US * (uint64_t)NSEC_PER_USEC, &interval);
	do {
		status = rd(channel + CHANNEL_STATUS);
	} while (!(status & STATUS_DONE) && mach_absolute_time() - start < interval);
	return !(status & STATUS_DONE) ? "no answer from the arbiter" : (status & STATUS_DENIED) ? "the arbiter refuses" :
	       (status & STATUS_FAILURE) ? "the transfer failed" : (status & STATUS_DROPPED) ? DROPPED : NULL;
}

static const char *
spmi_read_once(const struct peripheral *p, uint8_t reg, uint8_t *bytes, uint32_t count)
{
	vm_offset_t channel = arb_observer + 0x10000UL * ARB_SYSTEM + 0x80UL * p->channel;
	const char *problem;
	uint32_t data[2];

	if (!p->found) {
		return "no channel";
	}
	lock();
	wr(channel + CHANNEL_COMMAND, COMMAND_READ | (uint32_t)reg << 4 | (count - 1));
	problem = wait_done(channel);
	data[0] = rd(channel + OBSERVER_DATA0);
	data[1] = count > 4 ? rd(channel + OBSERVER_DATA1) : 0;
	unlock();
	if (problem != NULL) {
		return problem;
	}
	for (uint32_t i = 0; i < count; i++) {
		bytes[i] = (uint8_t)(data[i / 4] >> (8 * (i % 4)));
	}
	return NULL;
}

/* `count' (1 to 8) registers from `reg' on, a dropped transfer asked for again (twice at most); 0xff each if it fails */
static bool
spmi_read(const struct peripheral *p, uint8_t reg, uint8_t *bytes, uint32_t count)
{
	const char *problem = NULL;

	for (int tries = 0; tries < 3; tries++) {
		if ((problem = spmi_read_once(p, reg, bytes, count)) == NULL || strcmp(problem, DROPPED) != 0) {
			break;
		}
	}
	if (problem != NULL) {
		memset(bytes, 0xff, count);
		failures++;
		return false;
	}
	return true;
}

/* ---- otg=2: the only two registers ever written ------------------------------------------------------------------- */

#define TC_MODE_CFG             0x44            /* Type-C: [4] try sink, [3] try source, [2] source only, [1] sink only, [0] off */
#define TC_MODE_MASK            0x1f
#define TC_MODE_DRP_TRY_SINK    0x10
#define OTG_LIMIT_CFG           0x52            /* DCDC: [2:0] the boost's current limit, 500 + 500 n mA */
#define OTG_LIMIT_1000MA        0x01

static bool write_broken;

static void
give_up_writing(const char *why)
{
	if (!write_broken) {
		write_broken = true;
		note("otg=2: %s: nothing more is written this run", why);
	}
}

/*
 * One register written and read back -- Type-C 0x44 or DCDC 0x52, nothing else: false (and no more writing) if not.
 * 
estoring': a register put back as the run found it, which is tried even after a write failed.
 */
static bool
spmi_write(struct peripheral *p, uint8_t reg, uint8_t value, bool restoring)
{
	const char *problem = NULL;
	uint8_t back = 0xff;
	bool allowed = (p == &typec && reg == TC_MODE_CFG && (value & 0x04) == 0) || (p == &dcdc && reg == OTG_LIMIT_CFG);

	if ((write_broken && !restoring) || !allowed || !p->found || !p->writable || p->write == 0) {
		give_up_writing(allowed ? "a write that may not be made (no channel of ours)" : "a register that is not to be written");
		return false;
	}
	/* (the channel is still the peripheral's: its entry in the arbiter's table is looked at again) */
	if (((rd(arb_core + ARB_CHANNEL(p->channel)) >> 8) & 0xfff) != p->id) {
		give_up_writing("the arbiter's channel is no longer the peripheral's");
		return false;
	}
	for (int tries = 0; tries < 3; tries++) {
		lock();
		wr(p->write + CHANNEL_WDATA0, value);
		wr(p->write + CHANNEL_COMMAND, COMMAND_WRITE | (uint32_t)reg << 4);
		problem = wait_done(p->write);
		unlock();
		if (problem == NULL || strcmp(problem, DROPPED) != 0) {
			break;          /* (a dropped write has not been made: asked for again, then read back) */
		}
	}
	if (problem == NULL && !spmi_read(p, reg, &back, 1)) {
		problem = "it could not be read back";
	}
	if (problem != NULL || back != value) {
		say("otg=2: %s %#04x <- %#04x: %s (reads %#04x)\n", p->name, reg, value, problem ? problem : "not as written", back);
		give_up_writing("a write that failed");
		return false;
	}
	return true;
}

/* ---- usb_pd=1 (12-04): the PD PHY's registers for hakios.pd.c, its own short list -------------------------------- */

/*
 * The PD PHY (PM8150B 0x1700) written only here and only these: the interrupt type/polarity/clear registers 0x11-0x14
 * (never INT_EN 0x15: nothing is routed to an interrupt, hakios.pd.c polls the latched bits), MSG_CONFIG..FRAME_FILTER
 * 0x40-0x4c and the transmit buffer 0x60-0x7f. No read back (the buffer and the clear register do not read back as
 * written); a dropped transfer asked for again, as above.
 */
static bool pd_writes;                  /* usb_pd=1 and the PD PHY's channel ours to write */

bool hakios_otg_pdphy_read(uint8_t reg, uint8_t *bytes, uint32_t count);
bool hakios_otg_pdphy_write(uint8_t reg, uint8_t value);
int hakios_otg_typec_sink(void);
extern bool hakios_pd_host(void);
extern void hakios_pd_start(void);
extern void hakios_pd_stop(void);

bool
hakios_otg_pdphy_read(uint8_t reg, uint8_t *bytes, uint32_t count)
{
	return count >= 1 && count <= 8 && spmi_read(&pdphy, reg, bytes, count);
}

bool
hakios_otg_pdphy_write(uint8_t reg, uint8_t value)
{
	const char *problem = NULL;
	bool allowed = (reg >= 0x11 && reg <= 0x14) || (reg >= 0x40 && reg <= 0x4c) || (reg >= 0x60 && reg <= 0x7f);

	if (!pd_writes || !allowed || pdphy.write == 0) {
		say("pd: PD PHY %#04x <- %#04x refused (%s)\n", reg, value, allowed ? "not ours to write" : "not on the list");
		return false;
	}
	if (((rd(arb_core + ARB_CHANNEL(pdphy.channel)) >> 8) & 0xfff) != pdphy.id) {
		say("pd: the arbiter's channel is no longer the PD PHY's: not written\n");
		return false;
	}
	for (int tries = 0; tries < 3; tries++) {
		lock();
		wr(pdphy.write + CHANNEL_WDATA0, value);
		wr(pdphy.write + CHANNEL_COMMAND, COMMAND_WRITE | (uint32_t)reg << 4);
		problem = wait_done(pdphy.write);
		unlock();
		if (problem == NULL || strcmp(problem, DROPPED) != 0) {
			break;
		}
	}
	if (problem != NULL) {
		say("pd: PD PHY %#04x <- %#04x: %s\n", reg, value, problem);
		return false;
	}
	return true;
}

/* 1: attached with this phone the sink (a source's Rp: a charger, a computer, a charging hub); 0: not; -1: unread */
int
hakios_otg_typec_sink(void)
{
	uint8_t misc = 0xff;

	if (!typec.found || !spmi_read(&typec, 0x0b, &misc, 1)) {
		return -1;
	}
	return (misc & 0x41) == 0x01;   /* MISC_STATUS: [0] attached, [6] this phone the source */
}

static void
find_channel(struct peripheral *p, uint32_t channels)
{
	for (uint32_t n = 0; n < channels; n++) {
		uint32_t map = rd(arb_core + ARB_CHANNEL(n)), owner;

		if (map == 0 || ((map >> 8) & 0xfff) != p->id) {
			continue;
		}
		owner = rd(arb_cnfg + ARB_OWNER(n)) & 7;
		say("otg: arbiter channel %u is the %s (%#x): written by system %u%s\n", n, p->name, map, owner,
		    owner == ARB_SYSTEM ? ", which is us" : " (NOT us: not ours to write)");
		if (!p->found || owner == ARB_SYSTEM) {
			p->found = true;
			p->channel = (uint16_t)n;
			p->owner = (uint8_t)owner;
			p->writable = owner == ARB_SYSTEM;
		}
	}
	if (!p->found) {
		say("otg: no channel of the arbiter is the %s (%#x)\n", p->name, p->id);
	}
}

/* ---- the USB controller: its power and clocks (GCC), the DWC3's globals, the wrapper and the xHCI --------------- */

#define GCC_BASE                0x00100000ull
#define GCC_USB30_PRIM_GDSCR    0xf004
#define GCC_USB30_PRIM_MASTER   0xf010
#define GCC_USB30_PRIM_SLEEP    0xf018
#define DWC3_BASE               0x0a600000ull   /* the xHCI at +0 (to 0x7fff), the DWC3's globals at +0xc100 */
#define DWC3_GCTL               0xc110
#define DWC3_GSTS               0xc118
#define DWC3_GSNPSID            0xc120
#define DWC3_GUSB2PHYCFG0       0xc200
#define DWC3_GUSB3PIPECTL0      0xc2c0
#define QSCRATCH_GENERAL_CFG    0xf8808         /* [0] PIPE_UTMI_CLK_SEL, [3] PIPE3_PHYSTATUS_SW, [8] PIPE_UTMI_CLK_DIS */
#define QSCRATCH_HS_PHY_CTRL    0xf8810         /* [20] UTMI_OTG_VBUS_VALID, [28] SW_SESSVLD_SEL: the VBUS override */
#define QSCRATCH_SS_PHY_CTRL    0xf8830         /* [24] LANE0_PWR_PRESENT */
#define XHCI_SIZE               0x8000

static vm_offset_t gcc, dwc;

/* Readable only with its power and the master/sleep clocks on (else an external abort): checked before each look. */
static bool
dwc_readable(void)
{
	return gcc != 0 && dwc != 0 && (rd(gcc + GCC_USB30_PRIM_GDSCR) & (1u << 31)) &&
	       !(rd(gcc + GCC_USB30_PRIM_MASTER) & (1u << 31)) && !(rd(gcc + GCC_USB30_PRIM_SLEEP) & (1u << 31));
}

static const char *
port_role(uint32_t gctl)
{
	switch ((gctl >> 12) & 3) {
	case 1: return "host";
	case 2: return "device";
	case 3: return "OTG";
	default: return "?";
	}
}

static void
look_xhci(void)
{
	uint32_t cap = rd(dwc + 0x00), hcs1 = rd(dwc + 0x04), hcs2 = rd(dwc + 0x08), hcs3 = rd(dwc + 0x0c);
	uint32_t hcc1 = rd(dwc + 0x10), dboff = rd(dwc + 0x14), rtsoff = rd(dwc + 0x18), hcc2 = rd(dwc + 0x1c);
	uint32_t scratchpads = ((hcs2 >> 21) & 0x1f) << 5 | ((hcs2 >> 27) & 0x1f);
	uint32_t at;

	if (cap == 0 || cap == 0xffffffffu) {
		say("otg: xHCI: the capability registers read %#x: not answering in this role\n", cap);
		return;
	}
	say("otg: xHCI: CAPLENGTH %#x, version %x.%02x; HCSPARAMS1 %#x (slots %u, interrupters %u, ports %u); "
	    "HCSPARAMS2 %#x (IST %u, ERST max 2^%u, scratchpads %u%s); HCSPARAMS3 %#x\n", cap & 0xff, cap >> 24, (cap >> 16) & 0xff,
	    hcs1, hcs1 & 0xff, (hcs1 >> 8) & 0x7ff, hcs1 >> 24, hcs2, hcs2 & 0xf, (hcs2 >> 4) & 0xf, scratchpads,
	    hcs2 & (1u << 26) ? ", kept across a save/restore" : "", hcs3);
	say("otg: xHCI: HCCPARAMS1 %#x (64-bit %u, %u-byte contexts, port power control %u, extended capabilities at %#x); "
	    "DBOFF %#x, RTSOFF %#x, HCCPARAMS2 %#x\n", hcc1, hcc1 & 1, hcc1 & (1u << 2) ? 64 : 32, (hcc1 >> 3) & 1,
	    (hcc1 >> 16) << 2, dboff, rtsoff, hcc2);
	at = (hcc1 >> 16) << 2;
	for (int i = 0; i < 16 && at != 0 && at + 12 <= XHCI_SIZE; i++) {
		uint32_t v = rd(dwc + at), next = (v >> 8) & 0xff;

		switch (v & 0xff) {
		case 1:
			say("otg: xHCI: at %#x: legacy support %#x (firmware owns it %u, the OS %u), control %#x\n", at, v,
			    (v >> 16) & 1, (v >> 24) & 1, rd(dwc + at + 4));
			break;
		case 2: {
			uint32_t name = rd(dwc + at + 4), ports = rd(dwc + at + 8);

			say("otg: xHCI: at %#x: supported protocol \"%c%c%c%c\" %x.%02x on ports %u to %u (%#x)\n", at,
			    (char)(name & 0xff), (char)((name >> 8) & 0xff), (char)((name >> 16) & 0xff), (char)(name >> 24), v >> 24,
			    (v >> 16) & 0xff, ports & 0xff, (ports & 0xff) + ((ports >> 8) & 0xff) - 1, ports);
			break;
		}
		default:
			say("otg: xHCI: at %#x: capability %u (%#x)\n", at, v & 0xff, v);
			break;
		}
		if (next == 0) {
			break;
		}
		at += next << 2;
	}
}

/* ---- what is read every time ------------------------------------------------------------------------------------- */

struct state {
	uint8_t         tc[8];          /* Type-C 0x06..0x0d: SNK_STATUS, SNK_DEBUG_ACC, SRC_STATUS, SM (0x09), SM (0x0a),
	                                 * MISC_STATUS, (0x0c), LEGACY_CABLE_STATUS */
	uint8_t         tc_cfg[3];      /* Type-C 0x44..0x46: MODE_CFG, (0x45), VCONN_CONTROL */
	uint8_t         tc_rt;          /* Type-C 0x10: INT_RT_STS */
	uint8_t         otg_rt;         /* DCDC 0x10: INT_RT_STS (otg-fail, oc-disable-sw, oc-hiccup, ... switcher-power-ok) */
	uint8_t         otg_cmd;        /* DCDC 0x40: CMD_OTG, [0] the boost on */
	uint8_t         otg_cfg[5];     /* DCDC 0x52..0x56: OTG_CURRENT_LIMIT_CFG, OTG_CFG, (0x54), (0x55), OTG_FAULT_CONDITION_CFG */
	uint8_t         path;           /* DCDC 0x0b: POWER_PATH_STATUS (said, not compared: it follows the charging) */
	uint8_t         in_rt;          /* USBIN 0x10: INT_RT_STS, [4] VBUS from outside */
	uint8_t         apsd[2];        /* USBIN 0x07..0x08: APSD_STATUS, APSD_RESULT_STATUS */
	bool            dwc_ok;
	uint32_t        gctl, gsts, hs_phy, general_cfg, ss_phy;
	uint8_t         otg_latched;    /* (otg_fast_ms only) DCDC 0x18: INT_LATCHED_STS, read only -- never cleared here */
	uint8_t         in_latched;     /* (otg_fast_ms only) USBIN 0x18: INT_LATCHED_STS */
};

/*
 * (2026-12-06, PLAN W5; notes/usb-disk-drops-1206.md cause 1: the USB SSD's drops may be short VBUS events at the
 * enclosure that a 250 ms look of level bits misses) Boot-arg otg_fast_ms=N (2..100): while host mode is on, a look
 * every N ms instead of 250, the boost's and the USB input's latched interrupt status read too (read only: the clear
 * register is not on the write list, so a latched bit stays and only its first rise shows), and the boost's and the
 * input's changes said even when the port's changes are only counted. 0 / absent, the default: as before.
 */
static uint32_t otg_fast_ms;

static void
read_state(struct state *s)
{
	memset(s, 0xff, sizeof(*s));
	(void)spmi_read(&typec, 0x06, s->tc, 8);
	(void)spmi_read(&typec, 0x44, s->tc_cfg, 3);
	(void)spmi_read(&typec, 0x10, &s->tc_rt, 1);
	(void)spmi_read(&dcdc, 0x10, &s->otg_rt, 1);
	(void)spmi_read(&dcdc, 0x40, &s->otg_cmd, 1);
	(void)spmi_read(&dcdc, 0x52, s->otg_cfg, 5);
	(void)spmi_read(&dcdc, 0x0b, &s->path, 1);
	(void)spmi_read(&usbin, 0x10, &s->in_rt, 1);
	(void)spmi_read(&usbin, 0x07, s->apsd, 2);
	if (otg_fast_ms != 0) {
		(void)spmi_read(&dcdc, 0x18, &s->otg_latched, 1);
		(void)spmi_read(&usbin, 0x18, &s->in_latched, 1);
	}
	s->dwc_ok = dwc_readable();
	if (s->dwc_ok) {
		s->gctl = rd(dwc + DWC3_GCTL);
		s->gsts = rd(dwc + DWC3_GSTS);
		s->hs_phy = rd(dwc + QSCRATCH_HS_PHY_CTRL);
		s->general_cfg = rd(dwc + QSCRATCH_GENERAL_CFG);
		s->ss_phy = rd(dwc + QSCRATCH_SS_PHY_CTRL);
	} else {
		s->gctl = s->gsts = s->hs_phy = s->general_cfg = s->ss_phy = 0;
	}
}

static const char *
mode_name(uint8_t cfg)
{
	return cfg == 0xff ? "unread" : (cfg & 0x01) ? "Type-C off" : (cfg & 0x02) ? "sink only" : (cfg & 0x04) ? "source only" :
	       (cfg & 0x10) ? "dual role, try sink" : (cfg & 0x08) ? "dual role, try source" : "dual role";
}

static const char *
partner(uint8_t src)
{
	return src == 0xff ? "unread" : (src & 0x08) ? "Rd on one CC: a device (an OTG adapter or a hub)" :
	       (src & 0x04) ? "Rd and Ra: a device through a powered cable" : (src & 0x02) ? "Ra only: a cable without a device" :
	       (src & 0x01) ? "Ra on both: an audio adapter" : (src & 0x10) ? "a debug accessory" : "nothing";
}

static const char *
charger_kind(uint8_t result)
{
	return result == 0xff ? "unread" : (result & 0x01) ? "a computer (SDP)" : (result & 0x04) ? "a charging port (CDP)" :
	       (result & 0x08) ? "a charger (DCP)" : (result & 0x20) || (result & 0x40) ? "a Quick Charge charger" :
	       (result & 0x10) ? "floating data lines" : (result & 0x02) ? "a proprietary charger" : "none";
}

static void
say_typec(const char *when, const struct state *s, bool as_note)
{
	char line[460];
	uint8_t misc = s->tc[5], sm = s->tc[4];

	snprintf(line, sizeof(line), "%sType-C: %s (machine %#04x); CC %s%s; this phone the %s; partner: %s; as a sink: Rp %#04x; "
	    "VBUS %s%s%s; mode %#04x (%s), VCONN %#04x, legacy %#04x, interrupts %#04x; raw 06-0d %02x %02x %02x %02x %02x %02x %02x %02x", when,
	    s->tc[3] == 0xff ? "unread" : (s->tc[3] & 0x20) ? "ATTACHED" : "detached", s->tc[3],
	    misc & 0x01 ? "attached" : "open", misc & 0x01 ? (misc & 0x02 ? " (CC2)" : " (CC1)") : "",
	    misc & 0x40 ? "SOURCE" : "sink", partner(s->tc[2]), s->tc[0],
	    sm & 0x20 ? "at 5 V" : sm & 0x40 ? "at 0 V" : "between", misc & 0x20 ? ", detected" : "", misc & 0x10 ? ", ERROR" : "",
	    s->tc_cfg[0], mode_name(s->tc_cfg[0]), s->tc_cfg[2], s->tc[7], s->tc_rt, s->tc[0], s->tc[1], s->tc[2], s->tc[3], s->tc[4],
	    s->tc[5], s->tc[6], s->tc[7]);
	if (as_note) {
		note("%s", line);
	} else {
		say("otg: %s\n", line);
	}
}

static void
say_boost(const char *when, const struct state *s, bool as_note)
{
	char line[300];
	uint8_t limit = s->otg_cfg[0] & 7;

	snprintf(line, sizeof(line), "%sOTG boost: CMD_OTG %#04x (%s); limit %#04x (%u mA); OTG_CFG %#04x (VBUS switched by %s); "
	    "fault cfg %#04x; status %#04x%s%s%s%s; power path %#04x", when, s->otg_cmd,
	    s->otg_cmd == 0xff ? "unread" : (s->otg_cmd & 1) ? "5 V ON" : "off", s->otg_cfg[0], limit <= 5 ? 500u + 500u * limit : 0u,
	    s->otg_cfg[1], s->otg_cfg[1] == 0xff ? "?" : (s->otg_cfg[1] & 0x02) ? "the hardware (Type-C)" : "software (CMD_OTG)",
	    s->otg_cfg[4], s->otg_rt, s->otg_rt != 0xff && (s->otg_rt & 0x01) ? ", OTG FAIL" : "",
	    s->otg_rt != 0xff && (s->otg_rt & 0x02) ? ", over-current (switched off)" : "",
	    s->otg_rt != 0xff && (s->otg_rt & 0x04) ? ", over-current (hiccup)" : "",
	    s->otg_rt != 0xff && (s->otg_rt & 0x80) ? ", switcher power ok" : "", s->path);
	if (as_note) {
		note("%s", line);
	} else {
		say("otg: %s\n", line);
	}
}

static void
say_input(const char *when, const struct state *s, bool as_note)
{
	char line[300];

	snprintf(line, sizeof(line), "%sUSB input: status %#04x (VBUS from outside %s); detection %#04x, result %#04x (%s)", when,
	    s->in_rt, s->in_rt == 0xff ? "?" : (s->in_rt & 0x10) ? "YES" : "no", s->apsd[0], s->apsd[1], charger_kind(s->apsd[1]));
	if (as_note) {
		note("%s", line);
	} else {
		say("otg: %s\n", line);
	}
}

static void
say_controller(const char *when, const struct state *s, bool as_note)
{
	char line[300];

	if (!s->dwc_ok) {
		snprintf(line, sizeof(line), "%scontroller: its power or clocks are off: not read", when);
	} else {
		snprintf(line, sizeof(line), "%scontroller: GCTL %#x (port role %s), GSTS %#x (mode %s); wrapper: GENERAL_CFG %#x, "
		    "HS_PHY_CTRL %#x (VBUS override %s), SS_PHY_CTRL %#x", when, s->gctl, port_role(s->gctl), s->gsts,
		    s->gsts & 1 ? "host" : "device", s->general_cfg, s->hs_phy,
		    (s->hs_phy & ((1u << 20) | (1u << 28))) == ((1u << 20) | (1u << 28)) ? "on" : "off", s->ss_phy);
	}
	if (as_note) {
		note("%s", line);
	} else {
		say("otg: %s\n", line);
	}
}

#define MAX_SAID_CHANGES        400     /* then counted only, with a line every 100 */

static void
compare(const struct state *was, const struct state *now)
{
	bool tc = memcmp(was->tc, now->tc, sizeof(now->tc)) != 0 || memcmp(was->tc_cfg, now->tc_cfg, sizeof(now->tc_cfg)) != 0 ||
	    was->tc_rt != now->tc_rt;
	bool boost = was->otg_rt != now->otg_rt || was->otg_cmd != now->otg_cmd ||
	    memcmp(was->otg_cfg, now->otg_cfg, sizeof(now->otg_cfg)) != 0;
	bool input = was->in_rt != now->in_rt || memcmp(was->apsd, now->apsd, sizeof(now->apsd)) != 0;
	bool controller = was->dwc_ok != now->dwc_ok || was->gctl != now->gctl || was->hs_phy != now->hs_phy ||
	    was->general_cfg != now->general_cfg || was->ss_phy != now->ss_phy || (was->gsts & 1) != (now->gsts & 1);

	if (otg_fast_ms != 0) {
		bool boost_latched = was->otg_latched != now->otg_latched, input_latched = was->in_latched != now->in_latched;

		if (boost || input || boost_latched || input_latched) {
			static unsigned fast_told;

			if (fast_told++ < 400) {
				char why[96];

				snprintf(why, sizeof(why), "otg_fast_ms: latched boost %#04x -> %#04x, input %#04x -> %#04x; ",
				    was->otg_latched, now->otg_latched, was->in_latched, now->in_latched);
				if (boost || boost_latched) {
					say_boost(why, now, true);
				}
				if (input || input_latched) {
					say_input(why, now, true);
				}
			}
			if (!tc && !boost && !input && !controller) {
				return;
			}
		}
	}
	if (!tc && !boost && !input && !controller) {
		return;
	}
	changes++;
	if (quiet) {
		return;         /* (usb=2/3 with host mode: the roles are said, not the port's every change) */
	}
	if (changes > MAX_SAID_CHANGES) {
		if (changes % 100 == 0) {
			say("otg: %llu changes so far (no longer said one by one)\n", (unsigned long long)changes);
		}
		return;
	}
	if (tc) {
		say_typec("", now, true);
	}
	if (boost) {
		say_boost("", now, true);
	}
	if (input) {
		say_input("", now, true);
	}
	if (controller) {
		say_controller("", now, true);
	}
}

/* ---- otg=2: dual role once nothing is plugged in, sink only again on a fault, as found at the end ------------------ */

static uint8_t mode_found = 0xff, limit_found = 0xff;  /* as the run found them (put back at its end) */
static bool mode_written, limit_written, dual_role, dual_role_given_up, said_waiting;
static uint64_t source_since;                           /* (mach time) when this phone became the source with a device */

bool hakios_otg_dual_role(void);
extern const char *hakios_usbhost_refusal(void);
static bool host_refused;                               /* (otg=3: hakios_usbhost_start() said no at the start) */

/* (otg=3, hakios.usbhost.c: host mode only once the port has been free -- the computer's cable out -- and is dual role) */
bool
hakios_otg_dual_role(void)
{
	return dual_role;
}

static void
dual_role_step(const struct state *s)
{
	if (level < 2 || dual_role_given_up || write_broken) {
		return;
	}
	if (dual_role) {
		bool fault = (s->otg_rt != 0xff && (s->otg_rt & 0x07) != 0) || (s->tc[5] != 0xff && (s->tc[5] & 0x10) != 0);
		bool source = s->tc[5] != 0xff && (s->tc[5] & 0x41) == 0x41 && s->tc[2] != 0xff && (s->tc[2] & 0x08) != 0;

		if (source && source_since == 0) {
			source_since = mach_absolute_time();
			note("otg=2: this phone is the source, a device's Rd seen: VBUS %s", (s->tc[4] & 0x20) ? "at 5 V" : "not yet up");
		} else if (!source && source_since != 0) {
			source_since = 0;
			note("otg=2: no longer the source (VBUS %s)", (s->tc[4] & 0x40) ? "at 0 V" : "not yet down");
		}
		if (fault) {
			dual_role_given_up = true;
			note("otg=2: %s: sink only again for the rest of the run", (s->otg_rt & 0x07) ? "an OTG fault" : "a VBUS error");
			(void)spmi_write(&typec, TC_MODE_CFG, mode_found, true);
			dual_role = false;
		}
		return;
	}
	/* not before the port is free: detached, and no VBUS from outside (a computer's or a charger's cable is out) */
	if (s->in_rt == 0xff || (s->in_rt & 0x10) != 0 || s->tc[3] == 0xff || (s->tc[3] & 0x20) != 0 || (s->tc[5] & 0x21) != 0) {
		if (!said_waiting) {
			said_waiting = true;
			note("otg=2: the port is in use (a cable or VBUS from outside): dual role once it is free");
		}
		return;
	}
	if (mode_found == 0xff || limit_found == 0xff || (mode_found & 0x04) != 0) {
		dual_role_given_up = true;
		note("otg=2: the mode (%#04x) or the limit (%#04x) was not read as expected at the start: nothing written", mode_found,
		    limit_found);
		return;
	}
	/*
	 * (12-03) otg_ma=N: the boost's limit, 500..2000 mA in steps of 500 (the firmware's own is 2000). 1000 by default; a
	 * USB SSD (an mSATA in its enclosure) tripped an OTG fault at 1000 while it started, run 000023 -- otg_ma=2000 for it
	 */
	uint32_t want_ma = 1000;
	(void)PE_parse_boot_argn("otg_ma", &want_ma, sizeof(want_ma));
	uint8_t limit_code = want_ma < 1000 ? 0 : want_ma < 1500 ? 1 : want_ma < 2000 ? 2 : 3;
	if (!spmi_write(&dcdc, OTG_LIMIT_CFG, (uint8_t)((limit_found & ~7) | limit_code), false)) {
		dual_role_given_up = true;
		return;
	}
	limit_written = true;
	if (!spmi_write(&typec, TC_MODE_CFG, (uint8_t)((mode_found & ~TC_MODE_MASK) | TC_MODE_DRP_TRY_SINK), false)) {
		dual_role_given_up = true;
		return;
	}
	mode_written = true;
	dual_role = true;
	if ((level >= 3 || auto_roles) && host_refused) {
		note("otg=3: no host mode this run; at the kernel's start: %s", hakios_usbhost_refusal());
	}
	note("otg=2: the port is free: boost limit %#04x -> %#04x (%u mA), Type-C mode %#04x -> %#04x (dual role, try sink)",
	    limit_found, (limit_found & ~7) | limit_code, 500 + 500 * limit_code, mode_found,
	    (mode_found & ~TC_MODE_MASK) | TC_MODE_DRP_TRY_SINK);
}

/* ---- usb=2/3 with host mode: the controller's role by what is on the port ------------------------------------------- */

enum role { ROLE_DEVICE, ROLE_HOST };
static enum role role = ROLE_DEVICE;            /* (the run starts on the loader's computer: a device) */
static unsigned role_looks;                     /* looks in a row that asked for the other role */
static bool host_started;                       /* hakios_usbhost_start() went through */

/*
 * Two looks in a row (half a second) before a change, so that the port's own toggling as a dual-role port with
 * nothing on it is never taken for a device. Host: attached, this phone the source, and a device's Rd on a CC line
 * (Rd alone, or Rd + Ra: a hub's or a powered cable's). Device: anything else -- and always while the port is not
 * dual role (before the computer's cable has first been pulled, or after a fault made it sink only again).
 */
static void
role_step(const struct state *s)
{
	bool device_on_port = dual_role && s->tc[3] != 0xff && (s->tc[3] & 0x20) != 0 && s->tc[5] != 0xff &&
	    (s->tc[5] & 0x41) == 0x41 && s->tc[2] != 0xff && (s->tc[2] & 0x0c) != 0;
	/*
	 * (12-04, usb_pd=1) or: the sink of a charging USB-C hub that has made this phone the data host (DFP) by a PD
	 * DR_Swap (hakios.pd.c) -- charged and the host at once; the hub's devices are then this phone's
	 */
	bool pd_host = pd_writes && hakios_pd_host();
	enum role want = device_on_port || pd_host ? ROLE_HOST : ROLE_DEVICE;

	if (want == role || !host_started) {
		role_looks = 0;
		return;
	}
	if (++role_looks < 2) {
		return;
	}
	role_looks = 0;
	role = want;
	if (want == ROLE_HOST && pd_host && !device_on_port) {
		note("usb: the charging hub made this phone the USB host (PD DR_Swap): host mode while charged");
		hakios_usb_device_pause(true);
		hakios_usbhost_role(true);
	} else if (want == ROLE_HOST) {
		note("usb: a device on the port (%s): host mode", partner(s->tc[2]));
		hakios_usb_device_pause(true);          /* (the device side stopped first: one owner at a time) */
		hakios_usbhost_role(true);
	} else {
		note("usb: the port has no device now: the device side again");
		hakios_usbhost_role(false);             /* (waits for the host side to be over) */
		hakios_usb_device_pause(false);
	}
}

/* ---- the start ----------------------------------------------------------------------------------------------------- */

static bool pmic_ok;

static void
otg_thread(__unused void *parameter, __unused wait_result_t result)
{
	struct state was, now;
	uint32_t version, channels;
	uint8_t id[2];

	say("otg: level %u: %s: the Type-C port, the OTG boost, the USB input and the controller, every 250 ms\n", level,
	    level >= 2 ? "dual role once the port is free (writes Type-C 0x44 and the boost's limit 0x52 only)" : "a look, reading only");
	arb_core = ml_io_map(ARB_CORE_PHYS, ARB_CORE_SIZE);
	arb_cnfg = ml_io_map(ARB_CNFG_PHYS, ARB_CNFG_SIZE);
	arb_observer = ml_io_map(ARB_OBSERVER_PHYS, ARB_OBSERVER_SIZE);
	gcc = ml_io_map(GCC_BASE, 0x10000 + 0xf000);
	dwc = ml_io_map(DWC3_BASE, 0x100000);
	if (arb_core == 0 || arb_cnfg == 0 || arb_observer == 0) {
		say("otg: the PMIC arbiter could not be mapped: nothing done\n");
		goto out;
	}
	version = rd(arb_core + ARB_VERSION);
	channels = rd(arb_core + ARB_FEATURES) & 0x7ff;
	if (version < ARB_VERSION_5 || version >= ARB_VERSION_7) {
		say("otg: PMIC arbiter version %#x, not 5: nothing done\n", version);
		goto out;
	}
	if (channels == 0 || channels > ARB_MAX_CHANNELS) {
		channels = ARB_MAX_CHANNELS;
	}
	for (size_t i = 0; i < sizeof(peripherals) / sizeof(peripherals[0]); i++) {
		find_channel(peripherals[i], channels);
		if (peripherals[i]->found && spmi_read(peripherals[i], 0x04, id, 2)) {
			say("otg: the %s says type %#04x, subtype %#04x\n", peripherals[i]->name, id[0], id[1]);
		}
	}
	pmic_ok = typec.found && dcdc.found && usbin.found;
	if (level >= 2 && pmic_ok) {
		typec.write = typec.writable ? ml_io_map(ARB_CHNLS_PHYS + 0x10000UL * typec.channel, 0x1000) : 0;
		dcdc.write = dcdc.writable ? ml_io_map(ARB_CHNLS_PHYS + 0x10000UL * dcdc.channel, 0x1000) : 0;
		if (typec.write == 0 || dcdc.write == 0) {
			say("otg=2: the Type-C port's or the boost's channel is not ours to write: a look only\n");
			level = 1;
		}
	}
	if (!pmic_ok) {
		say("otg: the Type-C port, the OTG boost or the USB input has no channel: the PMIC is not looked at again\n");
	}
	/* (12-04) usb_pd=1: the PD PHY's channel mapped for writing too, and hakios.pd.c's thread started (off: untouched) */
	uint32_t pd_arg = 0;

	if (level >= 2 && pmic_ok && auto_roles && PE_parse_boot_argn("usb_pd", &pd_arg, sizeof(pd_arg)) && pd_arg != 0) {
		pdphy.write = pdphy.found && pdphy.writable ? ml_io_map(ARB_CHNLS_PHYS + 0x10000UL * pdphy.channel, 0x1000) : 0;
		if (pdphy.write == 0) {
			say("pd: usb_pd=%u but the PD PHY's channel is not ours to write: no PD this run\n", pd_arg);
		} else {
			pd_writes = true;
			hakios_pd_start();
		}
	}
	PE_parse_boot_argn("otg_xhci", &xhci_wanted, sizeof(xhci_wanted));
	if (!dwc_readable()) {
		say("otg: the controller's power or clocks are off: its registers are not read now\n");
	} else {
		say("otg: controller: DWC3 GSNPSID %#x, GUSB2PHYCFG %#x, GUSB3PIPECTL %#x\n", rd(dwc + DWC3_GSNPSID),
		    rd(dwc + DWC3_GUSB2PHYCFG0), rd(dwc + DWC3_GUSB3PIPECTL0));
		if (xhci_wanted) {
			look_xhci();
		} else {
			say("otg: xHCI registers not read (otg_xhci=0)\n");
		}
	}
	read_state(&was);
	say_typec("at the start: ", &was, true);
	say_boost("at the start: ", &was, true);
	say_input("at the start: ", &was, true);
	say_controller("at the start: ", &was, true);
	mode_found = was.tc_cfg[0];
	limit_found = was.otg_cfg[0];
	if (pmic_ok) {
		dual_role_step(&was);
	}
	/* otg=3, or usb=2/3 with host mode: the controller as a host, the stack in a thread of its own (hakios.usbhost.c) */
	if (level >= 3 || auto_roles) {
		if (hakios_usbhost_start(auto_roles) != 0) {
			host_refused = true;
			say("otg: no host mode this run (above): the port as otg=2 has it\n");
		} else {
			host_started = true;
		}
	}
	if (PE_parse_boot_argn("otg_fast_ms", &otg_fast_ms, sizeof(otg_fast_ms)) && otg_fast_ms != 0) {
		if (otg_fast_ms < 2 || otg_fast_ms > 100) {
			say("otg: otg_fast_ms=%u is outside 2..100: not taken\n", otg_fast_ms);
			otg_fast_ms = 0;
		} else {
			say("otg: otg_fast_ms=%u: in host mode a look every %u ms, latched status read, boost/input changes said\n",
			    otg_fast_ms, otg_fast_ms);
		}
	}
	for (;;) {
		delay_for_interval(otg_fast_ms != 0 && role == ROLE_HOST ? otg_fast_ms : 250, NSEC_PER_MSEC);
		read_state(&now);
		polls++;
		vbus_seen = now.in_rt == 0xff ? -1 : (now.in_rt & 0x10) != 0;
		compare(&was, &now);
		if (pmic_ok) {
			dual_role_step(&now);
		}
		if (auto_roles) {
			role_step(&now);
		}
		was = now;
		if (polls % (4 * 300) == 0) {           /* every 5 minutes */
			say("otg: still looking: %llu looks, %llu changes, %llu reads failed\n", (unsigned long long)polls,
			    (unsigned long long)changes, (unsigned long long)failures);
		}
	}
out:
	thread_terminate(current_thread());
}

void
hakios_otg_init(void)
{
	thread_t thread;

	if (!PE_parse_boot_argn("otg", &level, sizeof(level)) || level == 0) {
		uint32_t usb = 0, lent = 0, host = 1, verbose = 0;

		level = 0;
		/* usb=2 / usb=3 with host mode (auto_roles, above), unless usb_host=0 */
		if (!PE_parse_boot_argn("usb", &usb, sizeof(usb)) || (usb != 2 && usb != 3) ||
		    !PE_parse_boot_argn("usbfree", &lent, sizeof(lent)) || lent != 1 ||
		    (PE_parse_boot_argn("usb_host", &host, sizeof(host)) && host == 0)) {
			return;
		}
		level = 2;
		auto_roles = true;
		quiet = !(PE_parse_boot_argn("otg_verbose", &verbose, sizeof(verbose)) && verbose != 0);
		say("otg: usb=%u with host mode: a device on the port makes it a USB host, a computer a %s (usb_host=0: never "
		    "a host)\n", usb, usb == 3 ? "iPhone's port" : "serial port");
	}
	if (level > 3) {
		say("otg: otg=%u is not there yet: as otg=3\n", level);
		level = 3;
	}
	if (kernel_thread_start(otg_thread, NULL, &thread) == KERN_SUCCESS) {
		thread_set_thread_name(thread, "otg:otg_thread");
		thread_deallocate(thread);
	}
}

/* At the run's end (interrupts off, the other processors stopped): what changed, said again, and the port as it is now. */
void
hakios_otg_quiesce(void)
{
	struct state s;

	if (level == 0) {
		return;
	}
	leaving = true;
	hakios_usbhost_quiesce();       /* (the xHCI halted and the controller as found, first) */
	if (pd_writes) {
		hakios_pd_stop();       /* (usb_pd=1: the PD PHY off -- its enable and frame filter 0 -- for the loader) */
	}
	say("otg: what this run saw (%llu looks, %llu changes, %llu reads failed; the last %u kept):\n", (unsigned long long)polls,
	    (unsigned long long)changes, (unsigned long long)failures, noted < NOTES ? noted : NOTES);
	for (unsigned i = noted > NOTES ? noted - NOTES : 0; i < noted; i++) {
		say("otg:   %s\n", notes[i % NOTES]);
	}
	/* (put back first: the loader's link wants the port as it found it) */
	if (mode_written && !spmi_write(&typec, TC_MODE_CFG, mode_found, true)) {
		say("otg=2: the Type-C mode could NOT be put back to %#04x\n", mode_found);
	}
	if (limit_written && !spmi_write(&dcdc, OTG_LIMIT_CFG, limit_found, true)) {
		say("otg=2: the boost's limit could NOT be put back to %#04x\n", limit_found);
	}
	if (mode_written || limit_written) {
		say("otg=2: put back as found: Type-C mode %#04x, boost limit %#04x\n", mode_found, limit_found);
	}
	if (pmic_ok) {
		read_state(&s);
		say_typec("at the run's end: ", &s, false);
		say_boost("at the run's end: ", &s, false);
		say_input("at the run's end: ", &s, false);
		say_controller("at the run's end: ", &s, false);
	}
}

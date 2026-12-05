/*
 * The NFC chip of the Redmi K40 / POCO F3 (alioth): an NXP SN100U (Android's "nq-nci", NCI over I2C). Every
 * address and number below is the phone's own, from Android's device tree (device/live.dts.txt: nq@28 and its
 * pinctrl states) and Xiaomi's kernel (drivers/nfc/nq-nci.c of MiCode/Xiaomi_Kernel_OpenSource, alioth-r-oss):
 *
 *   I2C        address 0x28 on QUP wrapper 0's serial engine 1 (i2c@984000, function qup1 on GPIO 4 data and 5
 *              clock; 1 MHz under Android). Done by hand here, as hakios.haptic.c does its bus: the two pins
 *              taken for each transaction and given back as they were found, at 100 kHz at most -- so neither the
 *              serial engine's I2C firmware nor its clock is needed.
 *   VEN        GPIO 83, the chip's enable: low = off. Out of the bootloader it is HIGH (run 005753, 12-05: an
 *              output, high): the chip is on, idle, through an iOS run unless nfc=N switches it off. It
 *              sends nothing and has no RF field without a host's RF_DISCOVER.
 *   FIRM       GPIO 110, download mode for the chip's firmware when high. NEVER raised here: held low before the
 *              chip is switched on, and the switching-on refused if it does not read low.
 *   IRQ        GPIO 111, high while the chip has a packet for us (polled, not an interrupt)
 *   CLKREQ     GPIO 7, the chip asking for a clock (Android's node has no clock to give: only read and logged)
 *   supply     none switched: the node has no regulator (VBAT and the 1.8 V I/O are always on)
 *
 * The chip (run 005753): NCI 2.0, NXP, chip type 0xa4 (SN100 B), ROM 0x01, firmware 10.36; RF interfaces NFCEE
 * direct, Frame, ISO-DEP, NFC-DEP and NXP's own.
 *
 * nfc=2 is a built-in default (pexpert/arm/pe_bootargs.c, k40_defaults[], since 2026-12-05 -- the owner's word):
 * the reader is up on every boot, the field on only while a program waits for a card. nfc=0 turns it all off:
 *
 *   nfc=1      the handshake, as Xiaomi's driver checks the chip at its start: VEN low 10 ms, then high; the
 *              packets the chip sends of itself read; CORE_RESET (Reset Type 0: keep the configuration) and its
 *              answer and notification (the chip type and its firmware's version); CORE_INIT (NCI 2.0) and its
 *              answer (the RF interfaces it offers); then VEN low again. Every packet logged ("nfc:").
 *   nfc=2      the handshake, then the reader: ISO-DEP mapped to the ISO-DEP interface (RF_DISCOVER_MAP, poll
 *              only), the chip left on and idle, and /dev/hakios-nfc (sys/hakios.nfc.h) for programs: polling for
 *              NFC-A / NFC-B / NFC-F only while one waits for a card, one command at a time to the card, the field
 *              off when it is let go. Control packets are logged; of the card's data only the lengths (a bank
 *              card's number is in it).
 *
 *   nfc_poll_v=1  (with nfc=2; off by default) NFC-V (ISO 15693) polled too, only to show such a card in the
 *              log ("an NFC-V card"): it is not read, and a program waiting for a card is not told.
 *
 * Volatile only, whatever asks: no firmware download (FIRM stays low), no CORE_SET_CONFIG or proprietary writes,
 * no NFCEE or secure element, no card emulation (poll mode only). At the run's end (and on a panic's way out)
 * VEN goes low: the chip off (the bootloader leaves it on; Android's driver switches it itself after the reboot).
 */
#include <kern/clock.h>
#include <kern/locks.h>
#include <kern/thread.h>
#include <kern/sched_prim.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <machine/machine_routines.h>
#include <miscfs/devfs/devfs.h>
#include <pexpert/pexpert.h>
#include <sys/conf.h>
#include <sys/errno.h>
#include <sys/proc.h>
#include <sys/systm.h>
#include <sys/hakios.nfc.h>

extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);
extern kern_return_t thread_terminate(thread_t thread);
extern void loader_log_putc(char c);
extern void thread_set_thread_name(thread_t thread, const char *name);

void hakios_nfc_init(void);
void hakios_nfc_quiesce(void);

static vm_offset_t tlmm;
static uint32_t level;
static uint32_t poll_v;                 /* nfc_poll_v=1: NFC-V polled too, only to be seen in the log */
static bool powered, leaving;
static struct hakios_nfc_info chip_info;        /* what CORE_RESET_NTF said (HAKIOS_NFC_INFO) */

/* every line to the loader's log as well (and to the console when that may be written) */
static int say(const char *format, ...) __printflike(1, 2);

static int
say(const char *format, ...)
{
	char line[300];
	va_list list;
	int length;

	va_start(list, format);
	length = vsnprintf(line, sizeof(line), format, list);
	va_end(list);
	for (const char *c = line; *c != 0; c++) {
		loader_log_putc(*c);
	}
	if (!leaving && ml_get_interrupts_enabled()) {
		printf("%s", line);
	}
	return length;
}

static inline uint32_t
rd(vm_offset_t address)
{
	return *(volatile uint32_t *)address;
}

static inline void
wr(vm_offset_t address, uint32_t value)
{
	*(volatile uint32_t *)address = value;
}

static void
spin_us(uint32_t us)
{
	uint64_t until;

	nanoseconds_to_absolutetime((uint64_t)us * NSEC_PER_USEC, &until);
	until += mach_absolute_time();
	while (mach_absolute_time() < until) {
	}
}

static void
wait_ms(uint32_t ms)
{
	if (leaving) {
		spin_us(ms * 1000);
	} else {
		delay_for_interval(ms, NSEC_PER_MSEC);
	}
}

static uint64_t
now_ms(void)
{
	uint64_t ns;

	absolutetime_to_nanoseconds(mach_absolute_time(), &ns);
	return ns / NSEC_PER_MSEC;
}

/* ---- pins ------------------------------------------------------------------------------------------ */

/* kona's pin controller is three tiles (hakios.goodix.c); all six of these pins are in the north one */
#define TLMM_NORTH_PHYS         0x0f900000UL
#define TLMM_TILE_SIZE          0x90000UL                       /* (pins 0 to 143) */
#define GPIO_CFG(n)             (tlmm + 0x1000UL * (n))         /* [1:0] pull, [5:2] function, [8:6] drive, [9] output */
#define GPIO_IO(n)              (GPIO_CFG(n) + 4)               /* bit 0 in, bit 1 out */
#define CFG_PULL_UP             3
#define CFG_OUTPUT              (1u << 9)

#define PIN_SDA                 4
#define PIN_SCL                 5
#define PIN_CLKREQ              7
#define PIN_VEN                 83
#define PIN_FIRM                110
#define PIN_IRQ                 111

static const struct {
	unsigned pin;
	const char *name;
} pins[] = {
	{ PIN_SDA, "I2C data" }, { PIN_SCL, "I2C clock" }, { PIN_CLKREQ, "CLKREQ" }, { PIN_VEN, "VEN" },
	{ PIN_FIRM, "FIRM" }, { PIN_IRQ, "IRQ" },
};
static uint32_t found_cfg[6];

static bool
level_of(unsigned pin)
{
	return rd(GPIO_IO(pin)) & 1;
}

/* a GPIO output (function 0, 2 mA, no pull) at `high': the level set before the output is enabled (no glitch) */
static void
output(unsigned pin, bool high)
{
	wr(GPIO_IO(pin), high ? 2 : 0);
	wr(GPIO_CFG(pin), (rd(GPIO_CFG(pin)) & ~0x3ffu) | CFG_OUTPUT);
	(void)rd(GPIO_CFG(pin));
}

/* a GPIO input with a pull-up (Android's nfc_int_active / nfc_clk_req_active) */
static void
input_pulled_up(unsigned pin)
{
	wr(GPIO_CFG(pin), (rd(GPIO_CFG(pin)) & ~0x3ffu) | CFG_PULL_UP);
	(void)rd(GPIO_CFG(pin));
}

static void
log_pins(const char *when)
{
	say("nfc: pins %s:", when);
	for (unsigned i = 0; i < sizeof(pins) / sizeof(pins[0]); i++) {
		uint32_t cfg = rd(GPIO_CFG(pins[i].pin)), io = rd(GPIO_IO(pins[i].pin));

		say(" %s(gpio%u) cfg %#x fn %u %s reads %u;", pins[i].name, pins[i].pin, cfg & 0x3ff, (cfg >> 2) & 0xf,
		    cfg & CFG_OUTPUT ? (io & 2 ? "out-high" : "out-low") : "in", io & 1);
	}
	say("\n");
}

/* ---- I2C by hand (as in hakios.haptic.c, its careful timing) ----------------------------------------- */

#define NFC_ADDRESS             0x28

static void
half_bit(void)
{
	spin_us(5);                     /* 100 kHz at most */
}

static void
line(unsigned pin, bool high)
{
	wr(GPIO_IO(pin), 0);
	wr(GPIO_CFG(pin), CFG_PULL_UP | (high ? 0 : CFG_OUTPUT));
	(void)rd(GPIO_CFG(pin));        /* (the write has reached the pin once this read is back) */
}

static void
clock_up(void)
{
	line(PIN_SCL, true);
	for (unsigned stretched = 0; !level_of(PIN_SCL) && stretched < 100; stretched++) {
		half_bit();
	}
}

static void
i2c_start(void)
{
	half_bit();                     /* (the clock low a whole low time: an ACK before is let go of) */
	line(PIN_SDA, true);
	for (unsigned waited = 0; !level_of(PIN_SDA) && waited < 20; waited++) {
		half_bit();
	}
	spin_us(1);
	clock_up();
	half_bit();
	line(PIN_SDA, false);
	half_bit();
	line(PIN_SCL, false);
	half_bit();
}

static void
i2c_stop(void)
{
	line(PIN_SDA, false);
	half_bit();
	clock_up();
	half_bit();
	line(PIN_SDA, true);
	half_bit();
}

static bool
i2c_bit(bool out)
{
	bool in;

	line(PIN_SDA, out);
	half_bit();
	clock_up();
	half_bit();
	in = level_of(PIN_SDA);
	line(PIN_SCL, false);
	spin_us(1);                     /* (the data line held past the clock's fall before it changes) */
	return in;
}

static bool
i2c_write(uint8_t byte)
{
	for (int bit = 7; bit >= 0; bit--) {
		i2c_bit((byte >> bit) & 1);
	}
	return !i2c_bit(true);
}

static uint8_t
i2c_read(bool more)
{
	uint8_t byte = 0;

	for (int bit = 7; bit >= 0; bit--) {
		byte = (uint8_t)(byte << 1 | i2c_bit(true));
	}
	i2c_bit(!more);
	return byte;
}

static uint32_t taken_cfg[2], taken_io[2];

static void
bus_give_back(void)
{
	wr(GPIO_IO(PIN_SDA), taken_io[0] & 2);
	wr(GPIO_IO(PIN_SCL), taken_io[1] & 2);
	wr(GPIO_CFG(PIN_SDA), taken_cfg[0]);
	wr(GPIO_CFG(PIN_SCL), taken_cfg[1]);
}

static bool
bus_take(void)
{
	taken_cfg[0] = rd(GPIO_CFG(PIN_SDA));
	taken_cfg[1] = rd(GPIO_CFG(PIN_SCL));
	taken_io[0] = rd(GPIO_IO(PIN_SDA));
	taken_io[1] = rd(GPIO_IO(PIN_SCL));
	line(PIN_SDA, true);
	line(PIN_SCL, true);
	half_bit();
	if (!level_of(PIN_SDA) || !level_of(PIN_SCL)) {
		bool sda = level_of(PIN_SDA), scl = level_of(PIN_SCL);

		bus_give_back();
		say("nfc: the I2C bus is not at rest (gpio%u reads %u, gpio%u reads %u): not touched\n", PIN_SDA, sda,
		    PIN_SCL, scl);
		return false;
	}
	return true;
}

/* one write transaction: false if the chip did not acknowledge (its address or a byte) */
static bool
i2c_send(const uint8_t *bytes, unsigned count)
{
	bool answered;

	if (!bus_take()) {
		return false;
	}
	i2c_start();
	answered = i2c_write(NFC_ADDRESS << 1);
	for (unsigned i = 0; answered && i < count; i++) {
		answered = i2c_write(bytes[i]);
	}
	i2c_stop();
	bus_give_back();
	return answered;
}

/* one read transaction of `count' bytes */
static bool
i2c_receive(uint8_t *bytes, unsigned count)
{
	bool answered;

	if (!bus_take()) {
		return false;
	}
	i2c_start();
	answered = i2c_write(NFC_ADDRESS << 1 | 1);
	for (unsigned i = 0; answered && i < count; i++) {
		bytes[i] = i2c_read(i + 1 < count);
	}
	i2c_stop();
	bus_give_back();
	return answered;
}

/* ---- NCI ------------------------------------------------------------------------------------------- */

#define NCI_MAX                 (3 + 255)
#define MT_DATA                 0
#define MT_RSP                  2
#define MT_NTF                  3

static void
log_packet(const char *what, const uint8_t *p, unsigned length)
{
	char hex[3 * NCI_MAX + 1];
	unsigned n = 0;

	for (unsigned i = 0; i < length && n + 4 < sizeof(hex); i++) {
		n += (unsigned)snprintf(hex + n, sizeof(hex) - n, "%s%02x", i ? " " : "", p[i]);
	}
	hex[n] = 0;
	say("nfc: %s (%u bytes): %s\n", what, length, hex);
}

/* a packet to the chip; one that does not acknowledge at once (waking from standby) is tried again after 1 ms,
 * three times, as Xiaomi's driver does (nqx_standby_write) */
static bool
nci_write(const uint8_t *packet, unsigned length)
{
	for (unsigned attempt = 1; attempt <= 3; attempt++) {
		if (i2c_send(packet, length)) {
			return true;
		}
		spin_us(1000);
	}
	return false;
}

static bool
nci_send(const char *what, const uint8_t *packet, unsigned length)
{
	if (nci_write(packet, length)) {
		log_packet(what, packet, length);
		return true;
	}
	say("nfc: %s: the chip did not acknowledge (3 attempts)\n", what);
	return false;
}

/*
 * A packet from the chip, once IRQ says there is one (`wait' ms at most): its header (3 bytes) in one read, then
 * the payload its header announces in another -- as NXP's own HAL reads this chip. The length, 0 if IRQ stayed
 * low, -1 if the chip did not answer the read.
 */
static int
nci_receive(uint8_t *packet, unsigned wait)
{
	unsigned waited = 0;

	while (!level_of(PIN_IRQ)) {
		if (waited >= wait) {
			return 0;
		}
		wait_ms(1);
		waited++;
	}
	if (!i2c_receive(packet, 3)) {
		return -1;
	}
	if (packet[2] != 0 && !i2c_receive(packet + 3, packet[2])) {
		return -1;
	}
	return 3 + packet[2];
}

/* whatever the chip has for us, read and logged until IRQ stays low `quiet' ms; how many packets */
static unsigned
nci_drain(const char *why, unsigned quiet)
{
	uint8_t packet[NCI_MAX];
	unsigned count = 0;
	int length = 0;

	while (count < 8 && (length = nci_receive(packet, quiet)) > 0) {
		char what[48];

		snprintf(what, sizeof(what), "packet %s", why);
		log_packet(what, packet, (unsigned)length);
		count++;
	}
	if (length < 0) {
		say("nfc: IRQ high but the chip did not answer the read\n");
	}
	return count;
}

static const char *
rf_interface_name(uint8_t interface)
{
	switch (interface) {
	case 0x00: return "NFCEE direct";
	case 0x01: return "Frame";
	case 0x02: return "ISO-DEP";
	case 0x03: return "NFC-DEP";
	case 0x80: return "NXP MIFARE";
	default: return "other";
	}
}

/* CORE_RESET_NTF (NCI 2.0): trigger, configuration status, NCI version, manufacturer, its information */
static void
decode_reset_ntf(const uint8_t *p, unsigned length)
{
	static const char *triggers[] = { "an unrecoverable error", "power-on", "CORE_RESET_CMD" };
	unsigned l = p[2];

	if (length < 8 || p[0] != 0x60 || p[1] != 0x00) {
		return;
	}
	say("nfc: reset by %s, configuration %s, NCI %u.%u, manufacturer %#x%s\n",
	    p[3] < 3 ? triggers[p[3]] : "(other)", p[4] == 0 ? "kept" : "reset", p[5] >> 4, p[5] & 0xf, p[6],
	    p[6] == 0x04 ? " (NXP)" : "");
	chip_info.nci_version = p[5];
	chip_info.manufacturer = p[6];
	if (l >= 4 + 1 + 4) {   /* (Xiaomi's driver: the last four bytes are the chip type, ROM, firmware major, minor) */
		const uint8_t *e = p + 3 + l;
		uint8_t type = e[-4];

		say("nfc: chip type %#x%s, ROM %#x, firmware %02x.%02x\n", type,
		    type == 0xa3 ? " (SN100 A)" : type == 0xa4 ? " (SN100 B)" : "", e[-3], e[-2], e[-1]);
		chip_info.chip_type = type;
		chip_info.rom_version = e[-3];
		chip_info.firmware_major = e[-2];
		chip_info.firmware_minor = e[-1];
	}
}

/* CORE_INIT_RSP (NCI 2.0): status, features (4), connections, routing (2), control payload, HCI (2), NFC-V (2),
 * the RF interfaces */
static bool
decode_init_rsp(const uint8_t *p, unsigned length)
{
	if (length < 4 || p[0] != 0x40 || p[1] != 0x01) {
		return false;
	}
	if (p[3] != 0x00) {
		say("nfc: CORE_INIT refused, status %#x\n", p[3]);
		return false;
	}
	if (length < 3 + 14) {
		say("nfc: CORE_INIT answered (not NCI 2.0's layout)\n");
		return true;
	}
	unsigned count = p[3 + 13], at = 3 + 14;

	say("nfc: CORE_INIT OK: features %02x%02x%02x%02x, %u logical connections, control payload %u, %u RF interfaces:",
	    p[4], p[5], p[6], p[7], p[8], p[11], count);
	for (unsigned i = 0; i < count && at + 2 <= length; i++) {
		say(" %#x %s%s", p[at], rf_interface_name(p[at]), p[at + 1] ? " (+ extensions)" : "");
		at += 2 + p[at + 1];
	}
	say("\n");
	return true;
}

/* ---- the chip on and off ----------------------------------------------------------------------------- */

static void
chip_off(void)
{
	output(PIN_VEN, false);
	output(PIN_FIRM, false);
	powered = false;
}

/* VEN low 10 ms, then high (Xiaomi's nfcc_hw_check), FIRM held low first; false if FIRM would not read low */
static bool
chip_on(void)
{
	output(PIN_FIRM, false);
	spin_us(10);
	if (level_of(PIN_FIRM)) {
		say("nfc: FIRM (gpio%u) does not read low after being driven low: the chip is NOT switched on\n", PIN_FIRM);
		return false;
	}
	input_pulled_up(PIN_IRQ);
	input_pulled_up(PIN_CLKREQ);
	output(PIN_VEN, false);
	wait_ms(10);
	output(PIN_VEN, true);
	powered = true;
	wait_ms(10);
	return true;
}

/* step 1: on, CORE_RESET, CORE_INIT; true if the chip is initialized (and left on) */
static bool
handshake(void)
{
	static const uint8_t core_reset[] = { 0x20, 0x00, 0x01, 0x00 };         /* Reset Type 0: keep the configuration */
	static const uint8_t core_init[] = { 0x20, 0x01, 0x02, 0x00, 0x00 };    /* NCI 2.0: no features asked for */
	uint8_t packet[NCI_MAX];
	int length;
	bool sent = false;

	for (unsigned attempt = 1; attempt <= 3 && !sent; attempt++) {
		if (!chip_on()) {
			return false;
		}
		say("nfc: VEN up (attempt %u); IRQ reads %u, CLKREQ reads %u\n", attempt, level_of(PIN_IRQ),
		    level_of(PIN_CLKREQ));
		(void)nci_drain("the chip sent of itself", 50);
		sent = nci_send("CORE_RESET_CMD", core_reset, sizeof(core_reset));
		if (!sent) {
			chip_off();
			wait_ms(10);
		}
	}
	if (!sent) {
		say("nfc: no answer on I2C at %#x: the chip is not there, or not powered\n", NFC_ADDRESS);
		return false;
	}
	/* the answer, then the notification (Xiaomi's driver: 60 ms, then 30 ms more; IRQ is waited for here) */
	length = nci_receive(packet, 200);
	if (length <= 0) {
		say("nfc: no CORE_RESET_RSP (%s)\n", length == 0 ? "IRQ stayed low 200 ms" : "the read failed");
		return false;
	}
	log_packet("CORE_RESET_RSP", packet, (unsigned)length);
	length = nci_receive(packet, 200);
	if (length > 0) {
		log_packet("CORE_RESET_NTF", packet, (unsigned)length);
		decode_reset_ntf(packet, (unsigned)length);
	} else {
		say("nfc: no CORE_RESET_NTF (an NCI 1.x chip answers in the RSP alone)\n");
	}
	if (!nci_send("CORE_INIT_CMD", core_init, sizeof(core_init))) {
		return false;
	}
	length = nci_receive(packet, 200);
	if (length <= 0) {
		say("nfc: no CORE_INIT_RSP\n");
		return false;
	}
	log_packet("CORE_INIT_RSP", packet, (unsigned)length);
	bool ok = decode_init_rsp(packet, (unsigned)length);

	(void)nci_drain("after CORE_INIT", 50);
	return ok;
}

/* ---- step 2: the reader (nfc=2, /dev/hakios-nfc) --------------------------------------------------- */

static LCK_GRP_DECLARE(nfc_lock_group, "hakios-nfc");
static LCK_MTX_DECLARE(nfc_lock, &nfc_lock_group);

static struct {
	bool ready;                     /* initialized, the discovery map set */
	bool opened;
	bool discovering;               /* the field on, polling */
	bool active;                    /* a card activated */
	bool select_due;                /* several cards: one to be selected (RF_DISCOVER_SELECT) */
	uint8_t select_id, select_protocol;
	uint8_t interface, protocol;
	unsigned max_payload;           /* of one data packet */
	unsigned credits;               /* 0xff: no flow control */
	uint8_t interface_error;        /* CORE_INTERFACE_ERROR_NTF's status, 0 if none */
	struct hakios_nfc_card card;
	unsigned cards_seen;
	uint32_t techs;                 /* what the WAIT asked for (HAKIOS_NFC_T2T: protocol 0x02 reported as T2T) */
} rd_state;

static uint8_t rx_packet[NCI_MAX];

static void
parse_activation(const uint8_t *p, unsigned length)
{
	const uint8_t *a = p + 3, *end = p + length;
	struct hakios_nfc_card c;
	unsigned l1, l2;

	if (length < 3 + 11) {
		say("nfc: RF_INTF_ACTIVATED_NTF too short (%u bytes)\n", length);
		return;
	}
	memset(&c, 0, sizeof(c));
	c.interface = a[1];
	c.protocol = a[2];
	l1 = a[6];
	const uint8_t *t = a + 7;

	if (t + l1 + 4 > end) {
		say("nfc: RF_INTF_ACTIVATED_NTF cut short\n");
		return;
	}
	switch (a[3]) {
	case 0x00:                      /* NFC-A poll: SENS_RES (2), NFCID1 length, NFCID1, SEL_RES length, SEL_RES */
		/* (12-06) a Type 2 tag (protocol 0x02, the Frame interface) as T2T when asked; otherwise as before */
		c.tech = c.protocol == 0x02 && (rd_state.techs & HAKIOS_NFC_T2T) ? HAKIOS_NFC_T2T : HAKIOS_NFC_ISO_DEP_A;
		if (l1 >= 3) {
			c.sens_res = (uint16_t)(t[0] | t[1] << 8);
			c.id_length = t[2] <= 10 && 3u + t[2] <= l1 ? t[2] : 0;
			memcpy(c.id, t + 3, c.id_length);
			if (3 + c.id_length + 1 < l1 && t[3 + c.id_length] == 1) {
				c.sel_res = t[4 + c.id_length];
			}
		}
		break;
	case 0x01:                      /* NFC-B poll: SENSB_RES length, SENSB_RES (0x50, PUPI (4), ...) */
		c.tech = HAKIOS_NFC_ISO_DEP_B;
		if (l1 >= 6 && t[0] >= 5) {
			c.id_length = 4;
			memcpy(c.id, t + 2, 4);
		}
		break;
	case 0x02:                      /* NFC-F poll: bit rate, SENSF_RES length, SENSF_RES (0x01, IDm, PMm, [RD]) */
		c.tech = HAKIOS_NFC_FELICA;
		if (l1 >= 2) {
			unsigned sl = t[1], off = sl >= 17 && t[2] == 0x01 ? 1 : 0;

			c.bit_rate = t[0];
			if (sl >= off + 16 && 2 + sl <= l1) {
				c.id_length = 8;
				memcpy(c.id, t + 2 + off, 8);
				memcpy(c.pmm, t + 2 + off + 8, 8);
				c.params_length = sl < sizeof(c.params) ? sl : sizeof(c.params);
				memcpy(c.params, t + 2, c.params_length);
			}
		}
		break;
	case 0x06:                      /* NFC-V poll (nfc_poll_v=1): RES_FLAG, DSFID, UID (8) */
		say("nfc: an NFC-V (ISO 15693) card is in the field: protocol %#x, interface %#x (%s), %u bytes of parameters -- not read here (nfc_poll_v=1 only shows it)\n", c.protocol, c.interface, rf_interface_name(c.interface), l1);
		break;
	default:
		say("nfc: activated in RF mode %#x: not one this reader polls for\n", a[3]);
		break;
	}
	/* after the technology's part: the data exchange's mode and bit rates, then the activation parameters */
	const uint8_t *q = t + l1 + 3;

	l2 = *q++;
	if (q + l2 <= end && l2 >= 1 && c.tech != HAKIOS_NFC_FELICA) {
		unsigned n = q[0];                      /* NFC-A: the ATS; NFC-B: the ATTRIB answer (its length first) */

		if (n > l2 - 1) {
			n = l2 - 1;
		}
		c.params_length = n < sizeof(c.params) ? n : sizeof(c.params);
		memcpy(c.params, q + 1, c.params_length);
	}
	rd_state.card = c;
	rd_state.interface = c.interface;
	rd_state.protocol = c.protocol;
	rd_state.max_payload = a[4] != 0 ? a[4] : 255;
	rd_state.credits = a[5];
	rd_state.interface_error = 0;
	rd_state.active = c.tech != 0;
	rd_state.discovering = false;
	rd_state.cards_seen++;
	say("nfc: card %u activated: %s, protocol %#x, interface %#x (%s), %u-byte id, %u bytes of parameters, data "
	    "packets up to %u bytes, %u credit(s)\n", rd_state.cards_seen,
	    c.tech == HAKIOS_NFC_ISO_DEP_A ? "NFC-A" : c.tech == HAKIOS_NFC_ISO_DEP_B ? "NFC-B" :
	    c.tech == HAKIOS_NFC_FELICA ? "NFC-F" : c.tech == HAKIOS_NFC_T2T ? "NFC-A Type 2" : "?", c.protocol, c.interface, rf_interface_name(c.interface),
	    c.id_length, c.params_length, rd_state.max_payload, rd_state.credits);
}

/* a notification: what it changes in rd_state (logged, the activation's identity aside) */
static void
handle_ntf(const uint8_t *p, unsigned length)
{
	uint8_t gid = p[0] & 0x0f, oid = p[1] & 0x3f;

	if (gid == 0x00 && oid == 0x06 && length >= 4) {                /* CORE_CONN_CREDITS_NTF */
		for (unsigned i = 0, at = 4; i < p[3] && at + 1 < length; i++, at += 2) {
			if (p[at] == 0 && rd_state.credits != 0xff) {
				rd_state.credits += p[at + 1];
			}
		}
		return;
	}
	if (gid == 0x01 && oid == 0x05) {                               /* RF_INTF_ACTIVATED_NTF */
		parse_activation(p, length);
		return;
	}
	log_packet("notification", p, length);
	if (gid == 0x01 && oid == 0x06 && length >= 4) {                /* RF_DEACTIVATE_NTF */
		rd_state.active = false;
		rd_state.discovering = p[3] == 0x03;
	} else if (gid == 0x00 && oid == 0x08 && length >= 4) {         /* CORE_INTERFACE_ERROR_NTF */
		rd_state.interface_error = p[3] != 0 ? p[3] : 0xff;
	} else if (gid == 0x01 && oid == 0x03 && length >= 7) {         /* RF_DISCOVER_NTF: several cards in the field */
		unsigned l = p[6];
		uint8_t type = length > 7 + l ? p[7 + l] : 0;

		if ((p[4] == 0x04 || p[4] == 0x03 || (p[4] == 0x02 && (rd_state.techs & HAKIOS_NFC_T2T))) &&
		    rd_state.select_id == 0) {
			rd_state.select_id = p[3];
			rd_state.select_protocol = p[4];
		}
		if (type != 2 && rd_state.select_id != 0) {
			rd_state.select_due = true;
		}
	}
}

/* a command and its answer (the notifications that come meanwhile handled); the answer's status, -1 if none */
static int
nci_command(const char *what, const uint8_t *command, unsigned length, unsigned wait)
{
	uint64_t until = now_ms() + wait;

	if (!nci_send(what, command, length)) {
		return -1;
	}
	while (now_ms() < until) {
		int got = nci_receive(rx_packet, (unsigned)(until - now_ms()) + 1);

		if (got < 0) {
			return -1;
		}
		if (got == 0) {
			continue;
		}
		uint8_t mt = rx_packet[0] >> 5;

		if (mt == MT_RSP && (rx_packet[0] & 0x0f) == (command[0] & 0x0f) &&
		    (rx_packet[1] & 0x3f) == (command[1] & 0x3f)) {
			log_packet("answer", rx_packet, (unsigned)got);
			return got > 3 ? rx_packet[3] : 0;
		}
		if (mt == MT_NTF) {
			handle_ntf(rx_packet, (unsigned)got);
		} else {
			say("nfc: while waiting for an answer: a packet of type %u (%d bytes) dropped\n", mt, got);
		}
	}
	say("nfc: %s: no answer in %u ms\n", what, wait);
	return -1;
}

/* the field off: RF_DEACTIVATE to idle, and whatever comes after it */
static void
rf_off(void)
{
	static const uint8_t deactivate[] = { 0x21, 0x06, 0x01, 0x00 };

	if (!rd_state.discovering && !rd_state.active) {
		return;
	}
	(void)nci_command("RF_DEACTIVATE_CMD (idle)", deactivate, sizeof(deactivate), 500);
	for (unsigned i = 0; i < 4; i++) {
		int got = nci_receive(rx_packet, 100);

		if (got <= 0) {
			break;
		}
		if ((rx_packet[0] >> 5) == MT_NTF) {
			handle_ntf(rx_packet, (unsigned)got);
		}
	}
	rd_state.active = false;
	rd_state.discovering = false;
}

static int
reader_wait(struct hakios_nfc_wait *w)
{
	uint8_t discover[3 + 1 + 2 * 4];
	unsigned n = 4, techs = w->techs != 0 ? w->techs : 7, timeout = w->timeout_ms;
	uint64_t until;

	if (rd_state.active) {
		w->card = rd_state.card;
		return 0;
	}
	if (timeout == 0 || timeout > 60000) {
		timeout = timeout == 0 ? 10000 : 60000;
	}
	rd_state.techs = techs;
	if (!rd_state.discovering) {
		discover[0] = 0x21, discover[1] = 0x03, discover[3] = 0;
		if (techs & (HAKIOS_NFC_ISO_DEP_A | HAKIOS_NFC_T2T)) {
			discover[n++] = 0x00, discover[n++] = 0x01, discover[3]++;     /* NFC-A passive poll, every period */
		}
		if (techs & HAKIOS_NFC_ISO_DEP_B) {
			discover[n++] = 0x01, discover[n++] = 0x01, discover[3]++;
		}
		if (techs & HAKIOS_NFC_FELICA) {
			discover[n++] = 0x02, discover[n++] = 0x01, discover[3]++;
		}
		if (poll_v) {
			discover[n++] = 0x06, discover[n++] = 0x01, discover[3]++;     /* NFC-V passive poll: to be seen only */
		}
		discover[2] = (uint8_t)(n - 3);
		rd_state.select_id = 0;
		rd_state.select_due = false;
		int status = nci_command("RF_DISCOVER_CMD", discover, n, 500);

		if (status != 0) {
			say("nfc: RF_DISCOVER refused (%d)\n", status);
			return EIO;
		}
		rd_state.discovering = true;
	}
	until = now_ms() + timeout;
	while (now_ms() < until) {
		int got = nci_receive(rx_packet, 100);

		if (got < 0) {
			return EIO;
		}
		if (got > 0 && (rx_packet[0] >> 5) == MT_NTF) {
			handle_ntf(rx_packet, (unsigned)got);
		} else if (got > 0) {
			say("nfc: while polling: a packet of type %u (%d bytes) dropped\n", rx_packet[0] >> 5, got);
		}
		if (rd_state.select_due) {
			uint8_t select[] = { 0x21, 0x04, 0x03, rd_state.select_id, rd_state.select_protocol,
				             (uint8_t)(rd_state.select_protocol == 0x04 ? 0x02 : 0x01) };

			rd_state.select_due = false;
			(void)nci_command("RF_DISCOVER_SELECT_CMD", select, sizeof(select), 500);
		}
		if (rd_state.active) {
			w->card = rd_state.card;
			return 0;
		}
	}
	rf_off();
	return ETIMEDOUT;
}

/* credits for one data packet: true once there is one (CORE_CONN_CREDITS_NTF), false on the deadline or a card gone */
static bool
credit_wait(uint64_t until)
{
	while (rd_state.credits == 0 && rd_state.active && now_ms() < until) {
		int got = nci_receive(rx_packet, 10);

		if (got < 0) {
			return false;
		}
		if (got > 0 && (rx_packet[0] >> 5) == MT_NTF) {
			handle_ntf(rx_packet, (unsigned)got);
		} else if (got > 0) {
			say("nfc: while waiting for a credit: a packet of type %u (%d bytes) dropped\n", rx_packet[0] >> 5, got);
		}
	}
	return rd_state.active && rd_state.credits != 0;
}

static int
reader_xfer(struct hakios_nfc_xfer *x)
{
	static uint8_t out[HAKIOS_NFC_MAX + 1], in[HAKIOS_NFC_MAX + 2], packet[NCI_MAX];
	bool t3t = rd_state.protocol == 0x03, frame = rd_state.interface == 0x01;
	unsigned n = 0, got = 0;
	uint64_t until = now_ms() + (x->timeout_ms != 0 && x->timeout_ms <= 10000 ? x->timeout_ms : 2000);

	x->answer_length = 0;
	x->status = 0;
	if (!rd_state.active) {
		return ENXIO;
	}
	if (x->command_length == 0 || x->command_length > HAKIOS_NFC_MAX - 1) {
		return EINVAL;
	}
	if (t3t) {
		out[n++] = (uint8_t)(x->command_length + 1);   /* (FeliCa: the frame's length byte, itself counted) */
	}
	memcpy(out + n, x->command, x->command_length);
	n += x->command_length;
	rd_state.interface_error = 0;
	for (unsigned at = 0; at < n;) {
		unsigned piece = n - at < rd_state.max_payload ? n - at : rd_state.max_payload;

		if (!credit_wait(until)) {
			return rd_state.active ? ETIMEDOUT : ENXIO;
		}
		packet[0] = (uint8_t)(at + piece < n ? 0x10 : 0x00);   /* data, conn 0 (the RF one); 0x10: more follows */
		packet[1] = 0;
		packet[2] = (uint8_t)piece;
		memcpy(packet + 3, out + at, piece);
		if (!nci_write(packet, 3 + piece)) {
			say("nfc: a data packet was not acknowledged\n");
			return EIO;
		}
		if (rd_state.credits != 0xff) {
			rd_state.credits--;
		}
		at += piece;
	}
	for (bool done = false; !done;) {
		if (now_ms() >= until) {
			say("nfc: the card's answer did not come (%u bytes sent)\n", n);
			return ETIMEDOUT;
		}
		int length = nci_receive(rx_packet, 10);

		if (length < 0) {
			return EIO;
		}
		if (length == 0) {
			continue;
		}
		uint8_t mt = rx_packet[0] >> 5;

		if (mt == MT_DATA && (rx_packet[0] & 0x0f) == 0) {
			unsigned l = rx_packet[2];

			if (got + l > sizeof(in)) {
				say("nfc: the card's answer is longer than %u bytes\n", (unsigned)sizeof(in));
				return EIO;
			}
			memcpy(in + got, rx_packet + 3, l);
			got += l;
			done = (rx_packet[0] & 0x10) == 0;
		} else if (mt == MT_NTF) {
			handle_ntf(rx_packet, (unsigned)length);
			if (!rd_state.active) {
				return ENXIO;
			}
			if (rd_state.interface_error != 0) {
				x->status = rd_state.interface_error;
				return EIO;
			}
		} else {
			say("nfc: while waiting for the card: a packet of type %u (%d bytes) dropped\n", mt, length);
		}
	}
	if (frame) {                    /* the Frame interface: the chip's status byte last */
		if (got == 0) {
			return EIO;
		}
		x->status = in[--got];
		if (x->status != 0) {
			return EIO;
		}
	}
	unsigned skip = t3t && got > 0 ? 1 : 0;        /* FeliCa: the length byte first */

	if (got - skip > HAKIOS_NFC_MAX) {
		return EIO;
	}
	memcpy(x->answer, in + skip, got - skip);
	x->answer_length = got - skip;
	say("nfc: %u bytes to the card, %u back\n", x->command_length, x->answer_length);
	return 0;
}

static int
reader_open(__unused dev_t dev, __unused int flags, __unused int devtype, __unused proc_t p)
{
	int error = 0;

	lck_mtx_lock(&nfc_lock);
	if (!rd_state.ready) {
		error = ENODEV;
	} else if (rd_state.opened) {
		error = EBUSY;
	} else {
		rd_state.opened = true;
	}
	lck_mtx_unlock(&nfc_lock);
	return error;
}

static int
reader_close(__unused dev_t dev, __unused int flags, __unused int devtype, __unused proc_t p)
{
	lck_mtx_lock(&nfc_lock);
	rf_off();
	rd_state.opened = false;
	lck_mtx_unlock(&nfc_lock);
	return 0;
}

static int
reader_ioctl(__unused dev_t dev, u_long cmd, caddr_t data, __unused int fflag, __unused proc_t p)
{
	int error;

	lck_mtx_lock(&nfc_lock);
	switch (cmd) {
	case HAKIOS_NFC_WAIT:
		error = reader_wait((struct hakios_nfc_wait *)data);
		break;
	case HAKIOS_NFC_XFER:
		error = reader_xfer((struct hakios_nfc_xfer *)data);
		break;
	case HAKIOS_NFC_RELEASE:
		rf_off();
		error = 0;
		break;
	case HAKIOS_NFC_INFO:
		chip_info.ready = rd_state.ready ? 1 : 0;
		chip_info.cards_activated = rd_state.cards_seen;
		*(struct hakios_nfc_info *)data = chip_info;
		error = 0;
		break;
	default:
		error = ENOTTY;
		break;
	}
	lck_mtx_unlock(&nfc_lock);
	return error;
}

static const struct cdevsw reader_cdevsw = {
	.d_open = reader_open, .d_close = reader_close, .d_read = eno_rdwrt, .d_write = eno_rdwrt,
	.d_ioctl = reader_ioctl, .d_stop = eno_stop, .d_reset = eno_reset, .d_select = eno_select,
	.d_mmap = eno_mmap, .d_strategy = eno_strat, .d_type = 0
};

/* after the handshake: ISO-DEP mapped to the ISO-DEP interface (poll mode; the rest go to Frame), the node made */
static bool
reader_start(void)
{
	static const uint8_t map[] = { 0x21, 0x00, 0x04, 0x01, 0x04, 0x01, 0x02 };
	int status, major;

	status = nci_command("RF_DISCOVER_MAP_CMD", map, sizeof(map), 500);
	if (status != 0) {
		say("nfc: RF_DISCOVER_MAP refused (%d): no reader\n", status);
		return false;
	}
	major = cdevsw_add(-1, &reader_cdevsw);
	if (major < 0 || devfs_make_node(makedev(major, 0), DEVFS_CHAR, UID_ROOT, GID_WHEEL, 0666, "hakios-nfc") == NULL) {
		say("nfc: /dev/hakios-nfc cannot be made\n");
		return false;
	}
	rd_state.ready = true;
	say("nfc: THE READER IS UP: /dev/hakios-nfc (the chip on and idle; the field only while a program waits for a "
	    "card)\n");
	return true;
}

static void
nfc_thread(void *arg __unused, wait_result_t wr_unused __unused)
{
	tlmm = ml_io_map(TLMM_NORTH_PHYS, TLMM_TILE_SIZE);
	if (tlmm == 0) {
		say("nfc: the pin controller cannot be mapped\n");
		goto out;
	}
	for (unsigned i = 0; i < sizeof(pins) / sizeof(pins[0]); i++) {
		found_cfg[i] = rd(GPIO_CFG(pins[i].pin));
	}
	log_pins("as found");
	lck_mtx_lock(&nfc_lock);
	bool ok = handshake();

	if (ok && level >= 2 && reader_start()) {
		lck_mtx_unlock(&nfc_lock);
		goto out;               /* (the chip stays on for the reader; the quiesce list switches it off) */
	}
	lck_mtx_unlock(&nfc_lock);
	if (powered) {
		chip_off();
	}
	for (unsigned i = 0; i < sizeof(pins) / sizeof(pins[0]); i++) {
		if (pins[i].pin == PIN_IRQ || pins[i].pin == PIN_CLKREQ) {
			wr(GPIO_CFG(pins[i].pin), found_cfg[i]);        /* (the inputs as they were found) */
		}
	}
	log_pins("at the end (VEN and FIRM driven low: the chip off)");
out:
	say("nfc: done\n");
	thread_terminate(current_thread());
}

void
hakios_nfc_init(void)
{
	thread_t thread;

	if (!PE_parse_boot_argn("nfc", &level, sizeof(level)) || level == 0) {
		return;
	}
	if (level > 2) {
		level = 2;
	}
	if (PE_parse_boot_argn("nfc_poll_v", &poll_v, sizeof(poll_v)) && poll_v != 0 && level == 2) {
		say("nfc: nfc_poll_v=1: NFC-V (ISO 15693) cards polled too, to be seen in the log only\n");
	} else {
		poll_v = 0;
	}
	if (level == 1) {
		say("nfc: nfc=1: the NFC chip's handshake (CORE_RESET, CORE_INIT; nothing written that lasts), then off\n");
	} else {
		say("nfc: nfc=2: the NFC chip's handshake, then the reader (/dev/hakios-nfc)\n");
	}
	if (kernel_thread_start(nfc_thread, NULL, &thread) == KERN_SUCCESS) {
		thread_set_thread_name(thread, "nfc:nfc_thread");
		thread_deallocate(thread);
	}
}

/* At the run's end and on a panic's way out: the chip off, if it was switched on. */
void
hakios_nfc_quiesce(void)
{
	if (powered && tlmm != 0) {
		leaving = true;
		chip_off();
		say("nfc: at the run's end: the chip switched off (VEN low)\n");
	}
}

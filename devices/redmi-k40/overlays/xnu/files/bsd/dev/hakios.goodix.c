/*
 * The touch screen of the POCO X5 Pro (redwood): either a Goodix GT9916 ("Berlin-D") or a
 * FocalTech FT3680 on the SPI bus of the SoC's serial engine 13, as a source of touches for
 * /dev/hakios-touch (sys/hakios.input.h). Only with boot-arg touchscreen=1: every address
 * below belongs to this phone.
 *
 * There is no clock, pin, regulator or SPI framework in this kernel, so the driver does all of
 * it itself, in the order the vendor's Linux drivers do:
 *   power    the chip's I/O supply is LDO2 of the PM8350C, switched through RPMh (one request
 *            written into the "always on" processor's command slots); the analog supply is
 *            behind a GPIO
 *   clocks   the serial engine's three clocks, by vote in the global clock controller
 *   pins     four GPIOs to the serial engine, plus reset, interrupt and the analog supply switch
 *   SPI      the serial engine ("GENI") in FIFO mode, polled; or, if the engine cannot be used,
 *            the same four pins driven by hand
 *   panel    GPIO96=1 and GPIO68=0 identify the FocalTech variant; everything else is Goodix,
 *            the same discriminator the vendor sm8350-kernel-OKX uses
 *   chip     Goodix: find where it keeps the touch report, then read it when the IRQ line signals;
 *            FocalTech: read the report at register 0x01 with FTS 5.x SPI framing (cmd 0xC1 for
 *            read, 0xC0 for write, two-byte CRC-16/Kermit)
 * No interrupt is used: a thread looks at the interrupt line 125 times a second (boot-arg
 * touch_poll_us=N: every N microseconds instead of 8000). With touch_lat=1 a line for every report
 * read ("tl: c before US seen US read US": the look before, the look that found the line low, the
 * report read), for measuring how long a touch takes to show (tools/latency.py).
 *
 * Register layouts: Linux drivers/spi/spi-geni-qcom.c, drivers/soc/qcom/{qcom-geni-se,rpmh-rsc,
 * cmd-db}.c, drivers/clk/qcom/gcc-sc7280.c, drivers/pinctrl/qcom/pinctrl-sc7280.c,
 * drivers/input/touchscreen/{goodix_berlin_*,focaltech_touch/focaltech_core}.c, and the phone's
 * own device tree.
 */
#include <kern/clock.h>
#include <kern/sched_prim.h>
#include <kern/thread.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <pexpert/pexpert.h>
#include <sys/hakios.input.h>
#include <sys/systm.h>

extern void hakios_tl(const char *format, ...) __printflike(1, 2);

/*
 * Every line goes to the loader's log directly as well, not only to the kernel's message buffer:
 * with a whole iOS userland logging from the moment launchd starts, that buffer's early lines are
 * overwritten before anyone can read them, and the touch screen's own bring-up is exactly what one
 * needs to see (that is how "the driver said nothing" was told from "the driver never ran").
 */
extern void loader_log_putc(char c);

static int say(const char *format, ...) __printflike(1, 2);

static int
say(const char *format, ...)
{
	char line[400];
	va_list list;

	va_start(list, format);
	vsnprintf(line, sizeof(line), format, list);
	va_end(list);
	for (const char *c = line; *c != 0; c++) {
		loader_log_putc(*c);
	}
	return printf("%s", line);
}
#define printf say

extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);
extern vm_offset_t ml_io_map_wcomb(vm_offset_t phys_addr, vm_size_t size);
extern kern_return_t thread_terminate(thread_t thread);
extern volatile bool hakios_screen_off;         /* hakios.cpufreq.c: the display is off */
extern volatile uint32_t hakios_touch_dark_idle; /* hakios.input.c: iOS wants no touch now (touch_dark_stop) */
extern void thread_set_thread_name(thread_t thread, const char *name);
#define TOUCH_DARK_US           50000           /* the line looked at this often with the display off */

static vm_offset_t tlmm, gcc, se, rsc, cmd_db;
static vm_offset_t tlmm_north, tlmm_south;

/* The window a pin's registers are in: kona's pin controller is split into tiles (see above). */
static inline vm_offset_t
gpio_base(unsigned pin)
{
	return (pin <= 11) ? tlmm_north : tlmm_south;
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
sleep_us(uint32_t us){
	delay_for_interval(us, NSEC_PER_USEC);
}

static void
sleep_ms(uint32_t ms)
{
	delay_for_interval(ms, NSEC_PER_MSEC);
}

/* ---- pins (TLMM) ------------------------------------------------------------------------------- */

/*
 * Redmi K40 / POCO F3 (alioth), Snapdragon 870 (kona). The touch chip is on serial engine 4 of QUPV3
 * wrap 0 (spi@990000, wrapper geni_se@9c0000), chip select is its own pin group (gpio11), and there is
 * no analog supply switch: both of the chip's supplies are RPMh regulators. All from the phone's own
 * device tree (docs/alioth-kona-addresses.md).
 */
#define TLMM_PHYS               0x0f000000UL    /* pinctrl@f000000, its west tile */
/* The block is 16 MB in the device tree, but only a pin's own 4 KB page is ever read or written, and
 * the kernel's submap for device memory is 8 MB: asking for the whole 16 MB is what made io_map()'s
 * kmem_alloc() fail and the touch thread panic (seen on the phone, 2026-10-22). */
#define TLMM_SIZE               0x100000UL
/*
 * kona's pin controller is one 16 MB block at 0x0f000000, but the tiles inside it are NOT evenly
 * spaced: the vendor driver (MiCode/Xiaomi_Kernel_OpenSource, alioth-r-oss,
 * drivers/pinctrl/qcom/pinctrl-kona.c) has
 *     #define WEST  0x00100000
 *     #define SOUTH 0x00500000
 *     #define NORTH 0x00900000
 * all relative to 0x0f000000, and a pin's registers are at `tile + 0x1000 * pin`:
 *     north = 0x0f900000   the four bus pins (8, 9, 10, 11)
 *     south = 0x0f500000   the reset (33) and the interrupt (39)
 * The guess that was here before -- 0x0f400000 / 0x0f800000, i.e. base + n * 4 MB -- reads the
 * gaps between the tiles, which are not implemented and read 0, so every pin looked unset and the
 * chip never saw a clock. (Same class of bug on SM8150: Gsjsjzhznsz/ios-raphael,
 * "0093-raphael-touch-tlmm-south".)
 */
#define TLMM_NORTH_PHYS         0x0f900000UL
#define TLMM_SOUTH_PHYS         0x0f500000UL
#define TLMM_TILE_SIZE          0x90000UL      /* pins 0 to 143 */
#define PIN_MISO                8               /* qupv3_se4_spi: gpio8/9/10 */
#define PIN_MOSI                9
#define PIN_CLK                 10
#define PIN_CS                  11              /* ts_cs_active */
#define PIN_INT                 39              /* focaltech,irq-gpio */
#define PIN_RESET               33              /* focaltech,reset-gpio */
#define PIN_AVDD                (-1)            /* none: ldoc10 (3.0 V) and ldoc1 (1.8 V) instead */
#define PIN_FOCALTECH_ID        (-1)            /* no Goodix variant on this phone */
#define PIN_GOODIX_ID           (-1)
#define PIN_FUNCTION_SPI        1               /* "qup4": the mux value is 1 on these pins, as on redwood */

#define GPIO_CFG(n)             (gpio_base(n) + 0x1000UL * (n))         /* [1:0] pull, [5:2] function, [8:6] drive, [9] output */
#define GPIO_IO(n)              (gpio_base(n) + 0x1000UL * (n) + 4)     /* bit 0 in, bit 1 out */
/*
 * A pin's interrupt detection (pinctrl-kona.c: intr_cfg +8, intr_status +0xc; enable bit 0, polarity 1,
 * detection [3:2], raw status 4): with "raw status" on and "enable" off an edge is latched in the status
 * register and goes nowhere else -- no interrupt controller is involved (Linux keeps it so while an
 * interrupt is masked, for the same reason: edges are not lost).
 */
#define GPIO_INTR_CFG(n)        (gpio_base(n) + 0x1000UL * (n) + 8)
#define GPIO_INTR_STATUS(n)     (gpio_base(n) + 0x1000UL * (n) + 0xc)
#define INTR_ENABLE             (1u << 0)
#define INTR_POLARITY_HIGH      (1u << 1)
#define INTR_DETECT_MASK        (3u << 2)
#define INTR_DETECT_FALLING     (2u << 2)       /* (with the polarity bit, as msm_gpio_irq_set_type() does) */
#define INTR_RAW_STATUS         (1u << 4)
#define PULL_NONE               0
#define PULL_UP                 3

static void
gpio_configure(unsigned pin, unsigned function, unsigned pull, unsigned ma, bool output)
{
	wr(GPIO_CFG(pin), pull | function << 2 | (ma / 2 - 1) << 6 | (output ? 1u << 9 : 0));
}

static void
gpio_set(unsigned pin, bool high)
{
	wr(GPIO_IO(pin), high ? 2 : 0);
}

static bool
gpio_get(unsigned pin)
{
	return rd(GPIO_IO(pin)) & 1;
}

/* Falling edges on the pin latched from now on (see GPIO_INTR_CFG); false if the latch does not take. */
static bool
gpio_latch_falling(unsigned pin)
{
	uint32_t cfg = rd(GPIO_INTR_CFG(pin));

	cfg &= ~(INTR_ENABLE | INTR_DETECT_MASK);
	wr(GPIO_INTR_CFG(pin), cfg | INTR_RAW_STATUS | INTR_DETECT_FALLING | INTR_POLARITY_HIGH);
	wr(GPIO_INTR_STATUS(pin), 0);
	return (rd(GPIO_INTR_CFG(pin)) & (INTR_ENABLE | INTR_RAW_STATUS | INTR_DETECT_MASK)) ==
	       (INTR_RAW_STATUS | INTR_DETECT_FALLING);
}

/* Whether a falling edge came since the last look; the latch cleared for the next one. */
static bool
gpio_latched(unsigned pin)
{
	if (!(rd(GPIO_INTR_STATUS(pin)) & 1)) {
		return false;
	}
	wr(GPIO_INTR_STATUS(pin), 0);
	return true;
}

static void
gpio_output(unsigned pin, bool high, unsigned pull, unsigned ma)
{
	gpio_set(pin, high);            /* the level first, so that the pin never drives the wrong one */
	gpio_configure(pin, 0, pull, ma, true);
}

/* ---- the I/O supply (RPMh) ----------------------------------------------------------------------- */

#define CMD_DB_PHYS             0x80860000UL
#define CMD_DB_SIZE             0x20000UL
#define RSC_PHYS                0x18220000UL    /* the application processor's "DRV 2" */
#define RSC_SIZE                0x10000UL
#define TCS(reg)                (rsc + 0xd00 + (reg))           /* command slot set 0, an "active" one */
#define TCS_IRQ_ENABLE          0x00
#define TCS_IRQ_STATUS          0x04
#define TCS_IRQ_CLEAR           0x08
#define TCS_WAIT_FOR_COMPLETION 0x10
#define TCS_CONTROL             0x14
#define TCS_CONTROL_ENABLE      (1u << 16)
#define TCS_CONTROL_TRIGGER     (1u << 24)
#define TCS_STATUS              0x18            /* 0 while busy */
#define TCS_CMD_ENABLE          0x1c
#define TCS_CMD_MSGID(n)        (0x30 + 20 * (n))
#define TCS_CMD_ADDR(n)         (0x34 + 20 * (n))
#define TCS_CMD_DATA(n)         (0x38 + 20 * (n))
#define MSGID_WRITE_4_BYTES     0x10008
#define MSGID_RESPONSE          0x100

#define VRM_VOLTAGE             0               /* a regulator's registers, from its address: millivolts */
#define VRM_ENABLE              4
#define VRM_MODE                8
#define VRM_MODE_LDO_HPM        7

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

/* The RPMh address of a resource by its name in the command database the boot loader left; 0 = none. */
static uint32_t
rpmh_address(const char *name)
{
	const struct cmd_db_header *db = (const struct cmd_db_header *)cmd_db;
	char id[8] = { 0 };

	if (db->magic[0] != 0xdb || db->magic[1] != 0x30 || db->magic[2] != 0x03 || db->magic[3] != 0x0c) {
		printf("goodix: no command database (magic %02x %02x %02x %02x)\n", db->magic[0], db->magic[1], db->magic[2],
		    db->magic[3]);
		return 0;
	}
	strlcpy(id, name, sizeof(id));
	for (unsigned s = 0; s < 8; s++) {
		const struct cmd_db_slave *slave = &db->slave[s];
		const struct cmd_db_entry *entry = (const struct cmd_db_entry *)(db->data + slave->header_offset);

		if (slave->id == 0 || slave->header_offset >= CMD_DB_SIZE - 0x1000 || slave->count > 512) {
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

static bool
rpmh_wait(uint32_t reg, uint32_t mask, uint32_t value, const char *what)
{
	for (int i = 0; i < 2000; i++) {
		if ((rd(TCS(reg)) & mask) == value) {
			return true;
		}
		sleep_us(100);
	}
	printf("goodix: RPMh: timeout waiting for %s (register %#x = %#x)\n", what, reg, rd(TCS(reg)));
	return false;
}

/* Send up to three register writes to RPMh and wait until they are done. */
static bool
rpmh_write(const uint32_t *address, const uint32_t *data, unsigned count)
{
	uint32_t irq_enable = rd(TCS(TCS_IRQ_ENABLE));
	bool done;

	/* the slot set must be idle, and switched off the way the hardware wants it: trigger, then enable */
	for (int i = 0; rd(TCS(TCS_STATUS)) == 0; i++) {
		if (i > 2000) {
			printf("goodix: RPMh: the command slots stay busy\n");
			return false;
		}
		sleep_us(100);
	}
	wr(TCS(TCS_CONTROL), rd(TCS(TCS_CONTROL)) & ~TCS_CONTROL_TRIGGER);
	wr(TCS(TCS_CONTROL), rd(TCS(TCS_CONTROL)) & ~TCS_CONTROL_ENABLE);
	wr(TCS(TCS_IRQ_CLEAR), 1);
	for (unsigned i = 0; i < count; i++) {
		wr(TCS(TCS_CMD_MSGID(i)), MSGID_WRITE_4_BYTES | MSGID_RESPONSE);
		wr(TCS(TCS_CMD_ADDR(i)), address[i]);
		wr(TCS(TCS_CMD_DATA(i)), data[i]);
	}
	wr(TCS(TCS_WAIT_FOR_COMPLETION), (1u << count) - 1);
	wr(TCS(TCS_CMD_ENABLE), (1u << count) - 1);
	wr(TCS(TCS_IRQ_ENABLE), irq_enable | 1);        /* the status bit follows the enable; the interrupt itself stays masked */
	wr(TCS(TCS_CONTROL), TCS_CONTROL_ENABLE);
	wr(TCS(TCS_CONTROL), TCS_CONTROL_ENABLE | TCS_CONTROL_TRIGGER);

	done = rpmh_wait(TCS_IRQ_STATUS, 1, 1, "the request");
	wr(TCS(TCS_CONTROL), rd(TCS(TCS_CONTROL)) & ~TCS_CONTROL_TRIGGER);
	wr(TCS(TCS_CONTROL), rd(TCS(TCS_CONTROL)) & ~TCS_CONTROL_ENABLE);
	wr(TCS(TCS_CMD_ENABLE), 0);
	wr(TCS(TCS_WAIT_FOR_COMPLETION), 0);
	wr(TCS(TCS_IRQ_CLEAR), 1);
	wr(TCS(TCS_IRQ_ENABLE), irq_enable);
	return done;
}

/*
 * The chip's supplies, by their names in the RPMh command database.
 *   redwood  one: ldoc2 (PM8350C) at 1.8 V; the analog side is switched by PIN_AVDD.
 *   alioth   two: ldoc10 (pm8150a_l10) at 3.0 V -- the chip's vdd -- and ldoc1 at 1.8 V for its I/O,
 *            both named by vdd-supply / vcc_i2c-supply in the phone's device tree. No GPIO.
 */
#define TOUCH_SUPPLY           "ldoc10"
#define TOUCH_SUPPLY_MV        3000
#define TOUCH_SUPPLY2          "ldoc1"
#define TOUCH_SUPPLY2_MV       1800

/* One regulator: voltage, enable, mode. False if the name is not a regulator in the database. */
static bool
vrm_on(const char *name, uint32_t millivolts)
{
	uint32_t base = rpmh_address(name);
	uint32_t address[3] = { base + VRM_VOLTAGE, base + VRM_ENABLE, base + VRM_MODE };
	uint32_t data[3] = { millivolts, 1, VRM_MODE_LDO_HPM };

	/* addresses of regulators ("VRM") have 4 in bits 19:16; anything else is not what we are looking for */
	if (base == 0 || (base >> 16 & 0xf) != 4) {
		printf("goodix: RPMh: no regulator \"%s\" (address %#x)\n", name, base);
		return false;
	}
	printf("goodix: RPMh: %s is at %#x; slot status %#x, control %#x, irq enable %#x status %#x\n", name, base,
	    rd(TCS(TCS_STATUS)), rd(TCS(TCS_CONTROL)), rd(TCS(TCS_IRQ_ENABLE)), rd(TCS(TCS_IRQ_STATUS)));
	if (!rpmh_write(address, data, 3)) {
		return false;
	}
	printf("goodix: %s on (%u mV)\n", name, millivolts);
	return true;
}

static bool
io_supply_on(void)
{
	if (!vrm_on(TOUCH_SUPPLY, TOUCH_SUPPLY_MV)) {
		return false;
	}
#ifdef TOUCH_SUPPLY2
	if (!vrm_on(TOUCH_SUPPLY2, TOUCH_SUPPLY2_MV)) {
		return false;
	}
#endif
	return true;
}

/* ---- clocks (GCC) -------------------------------------------------------------------------------- */

#define GCC_PHYS                0x00100000UL
#define GCC_SIZE                0x60000UL
#define GCC_VOTE                (gcc + 0x52008)         /* the application processor's votes */
/*
 * kona: qupv3_wrap0 (the group whose serial engines sit at 0x980000..), engine 4 at 0x990000.
 * Vote bits from Linux drivers/clk/qcom/gcc-sm8250.c; the RCG block is at cmd_rcgr 0x174d0 and its
 * CBCR is the word before it, the same layout as on sc7280.
 */
#define VOTE_QUP1_CORE_2X       (1u << 9)               /* gcc_qupv3_wrap0_core_2x_clk */
#define VOTE_QUP1_CORE          (1u << 8)               /* gcc_qupv3_wrap0_core_clk */
#define VOTE_QUP1_M_AHB         (1u << 6)               /* gcc_qupv3_wrap0_m_ahb_clk */
#define VOTE_QUP1_S_AHB         (1u << 7)               /* gcc_qupv3_wrap0_s_ahb_clk */
#define VOTE_QUP1_SE5           (1u << 14)              /* gcc_qupv3_wrap0_s4_clk */
#define GCC_QUP1_M_AHB_CBCR     (gcc + 0x17004)
#define GCC_QUP1_S_AHB_CBCR     (gcc + 0x17008)
#define GCC_QUP1_SE5_CBCR       (gcc + 0x174cc)
#define GCC_QUP1_SE5_CMD        (gcc + 0x174d0)
#define GCC_QUP1_SE5_CFG        (gcc + 0x174d4)
#define GCC_QUP1_SE5_DFSR       (gcc + 0x174e4)
#define GCC_QUP1_SE5_PERF_CFG(l) (gcc + 0x174ec + 4 * (l))
#define GCC_QUP1_SE5_PERF_M(l)  (gcc + 0x1752c + 4 * (l))
#define GCC_QUP1_SE5_PERF_N(l)  (gcc + 0x1756c + 4 * (l))
/* gcc_parent_map_0: 0 = bi_tcxo, 1 = GPLL0_OUT_MAIN (300 MHz on kona), 6 = GPLL0_OUT_EVEN (150 MHz) */
#define RCG_PARENT_1_HZ         300000000
#define RCG_PARENT_6_HZ         150000000
/*
 * kona's qupv3_wrap0 has no m_ahb and no s_ahb branch -- those belong to sc7280, and the offsets that
 * hold them there hold another clock here, one that is always off. Waiting for that one to come on is
 * what made the driver say "its clocks cannot be turned on" and drive the pins by hand, while the
 * engine's own clock was on all along: what reached the chip was nothing. The wrapper's core clocks
 * and the engine's clock are all kona has, so only the engine's is waited for here.
 */
#define QUP_AHB_CLOCKS          0
#define CLOCK_OFF               (1u << 31)
#define XO_HZ                   19200000

static uint32_t se_source_hz, se_clock_select;

static uint32_t
rcg_rate(uint32_t cfg, uint32_t m, uint32_t not_n_minus_m)
{
	static const uint32_t parent[8] = { XO_HZ, RCG_PARENT_1_HZ, 0, 0, 0, 0, RCG_PARENT_6_HZ, 0 };
	uint64_t hz = parent[cfg >> 8 & 7];
	uint32_t divider = cfg & 0x1f, mode = cfg >> 12 & 3;

	if (divider) {
		hz = hz * 2 / (divider + 1);
	}
	if (mode) {
		uint32_t n = (~not_n_minus_m & 0xffff) + (m & 0xffff);

		if (n) {
			hz = hz * (m & 0xffff) / n;
		}
	}
	return (uint32_t)hz;
}

static bool
clocks_on(void)
{
	wr(GCC_VOTE, rd(GCC_VOTE) | VOTE_QUP1_CORE_2X | VOTE_QUP1_CORE);
	if (QUP_AHB_CLOCKS) {
		wr(GCC_VOTE, rd(GCC_VOTE) | VOTE_QUP1_M_AHB | VOTE_QUP1_S_AHB);
	}
	if (rd(GCC_QUP1_SE5_DFSR) & 1) {
		/* preset rates: the lowest that is at least 4 MHz */
		for (uint32_t level = 0; level < 8; level++) {
			uint32_t hz = rcg_rate(rd(GCC_QUP1_SE5_PERF_CFG(level)), rd(GCC_QUP1_SE5_PERF_M(level)),
			    rd(GCC_QUP1_SE5_PERF_N(level)));

			if (hz >= 4000000 && (se_source_hz == 0 || hz < se_source_hz)) {
				se_source_hz = hz;
				se_clock_select = level;
			}
		}
		if (se_source_hz == 0) {
			printf("goodix: no usable preset clock rate\n");
			return false;
		}
	} else {
		/* the crystal, undivided: nothing else has to be running */
		wr(GCC_QUP1_SE5_CFG, (rd(GCC_QUP1_SE5_CFG) & ~0x371fu) | 1);
		wr(GCC_QUP1_SE5_CMD, rd(GCC_QUP1_SE5_CMD) | 1);
		for (int i = 0; i < 500 && (rd(GCC_QUP1_SE5_CMD) & 1); i++) {
			sleep_us(10);
		}
		if (rd(GCC_QUP1_SE5_CMD) & 1) {
			printf("goodix: the serial engine's clock does not take its configuration (%#x)\n", rd(GCC_QUP1_SE5_CMD));
			return false;
		}
		se_source_hz = XO_HZ;
		se_clock_select = 0;
	}
	wr(GCC_VOTE, rd(GCC_VOTE) | VOTE_QUP1_SE5);
	for (int i = 0; i < 1000; i++) {
		uint32_t off = rd(GCC_QUP1_SE5_CBCR);

		if (QUP_AHB_CLOCKS) {
			off |= rd(GCC_QUP1_M_AHB_CBCR) | rd(GCC_QUP1_S_AHB_CBCR);
		}
		if (!(off & CLOCK_OFF)) {
			return true;
		}
		sleep_us(10);
	}
	printf("goodix: clocks stay off: engine %#x%s\n", rd(GCC_QUP1_SE5_CBCR),
	    QUP_AHB_CLOCKS ? "" : " (this phone has no m_ahb/s_ahb to wait for)");
	return false;
}

/* ---- SPI through the serial engine (GENI) ---------------------------------------------------------- */

#define SE_PHYS                 0x00990000UL    /* spi@990000, serial engine 4 of qupv3_wrap0 */
#define SE_SIZE                 0x4000UL
#define GENI_FORCE_DEFAULT      (se + 0x020)
#define GENI_OUTPUT_CTRL        (se + 0x024)
#define GENI_CGC_CTRL           (se + 0x028)
#define GENI_STATUS             (se + 0x040)    /* bit 0: a command is running */
#define GENI_SER_M_CLK_CFG      (se + 0x048)    /* bit 0 enable, [15:4] divider */
#define GENI_IF_DISABLE_RO      (se + 0x064)    /* bit 0: no FIFO interface */
#define GENI_FW_REVISION_RO     (se + 0x068)    /* [15:8] protocol: 1 = SPI */
#define GENI_CLK_SEL            (se + 0x07c)
#define SPI_CPHA                (se + 0x224)
#define SPI_LOOPBACK            (se + 0x22c)
#define SPI_CPOL                (se + 0x230)
#define SPI_DEMUX_OUTPUT_INV    (se + 0x24c)
#define SPI_DEMUX_SEL           (se + 0x250)
#define GENI_BYTE_GRAN          (se + 0x254)
#define GENI_DMA_MODE_EN        (se + 0x258)
#define SPI_TRANS_CFG           (se + 0x25c)
#define GENI_TX_PACKING_CFG0    (se + 0x260)
#define GENI_TX_PACKING_CFG1    (se + 0x264)
#define SPI_WORD_LEN            (se + 0x268)
#define SPI_TX_TRANS_LEN        (se + 0x26c)
#define SPI_RX_TRANS_LEN        (se + 0x270)
#define SPI_DELAY_COUNTERS      (se + 0x278)
#define GENI_RX_PACKING_CFG0    (se + 0x284)
#define GENI_RX_PACKING_CFG1    (se + 0x288)
#define GENI_M_CMD0             (se + 0x600)    /* [31:27] operation */
#define GENI_M_CMD_CTRL         (se + 0x604)    /* bit 2 cancel, bit 1 abort */
#define GENI_M_IRQ_STATUS       (se + 0x610)
#define GENI_M_IRQ_EN           (se + 0x614)
#define GENI_M_IRQ_CLEAR        (se + 0x618)
#define GENI_S_IRQ_CLEAR        (se + 0x648)
#define GENI_TX_FIFO            (se + 0x700)
#define GENI_RX_FIFO            (se + 0x780)
#define GENI_TX_FIFO_STATUS     (se + 0x800)    /* [27:0] words */
#define GENI_RX_FIFO_STATUS     (se + 0x804)    /* bit 31 last, [30:28] bytes of the last word, [24:0] words */
#define GENI_TX_WATERMARK       (se + 0x80c)
#define GENI_RX_WATERMARK       (se + 0x810)
#define GENI_RX_RFR_WATERMARK   (se + 0x814)
#define SE_DMA_TX_IRQ_CLR       (se + 0xc44)
#define SE_DMA_RX_IRQ_CLR       (se + 0xd44)
#define SE_GSI_EVENT_EN         (se + 0xe18)
#define SE_IRQ_EN               (se + 0xe1c)
#define SE_HW_PARAM_0           (se + 0xe24)    /* [21:16] FIFO depth in words */
#define SE_DMA_GENERAL_CFG      (se + 0xe30)

#define M_CMD_DONE              (1u << 0)
#define M_CMD_CANCEL            (1u << 4)
#define M_CMD_ABORT             (1u << 5)
#define M_ERRORS                ((1u << 1) | (1u << 2) | (1u << 3) | (1u << 24) | (1u << 25) | (1u << 28) | (1u << 29))
#define SPI_FULL_DUPLEX         (3u << 27)

static uint32_t fifo_depth;

/* 0 = ready; otherwise why the engine cannot be used */
static const char *
geni_spi_init(uint32_t hz)
{
	uint32_t divider;

	if ((rd(GENI_FW_REVISION_RO) >> 8 & 0xff) != 1) {
		return "the serial engine has no SPI firmware";
	}
	if (rd(GENI_IF_DISABLE_RO) & 1) {
		return "the serial engine's FIFO interface is disabled";
	}
	fifo_depth = rd(SE_HW_PARAM_0) >> 16 & 0x3f;
	if (fifo_depth < 4) {
		return "the serial engine reports no FIFO";
	}
	wr(SE_GSI_EVENT_EN, 0);
	wr(GENI_M_IRQ_CLEAR, 0xffffffff);
	wr(GENI_S_IRQ_CLEAR, 0xffffffff);
	wr(SE_DMA_TX_IRQ_CLR, 0xffffffff);
	wr(SE_DMA_RX_IRQ_CLR, 0xffffffff);
	wr(GENI_CGC_CTRL, rd(GENI_CGC_CTRL) | 0x7f);
	wr(SE_DMA_GENERAL_CFG, rd(SE_DMA_GENERAL_CFG) | 0xf);
	wr(GENI_OUTPUT_CTRL, 0x7f);
	wr(GENI_FORCE_DEFAULT, 1);
	wr(GENI_DMA_MODE_EN, rd(GENI_DMA_MODE_EN) & ~1u);
	wr(GENI_RX_WATERMARK, fifo_depth - 3);
	wr(GENI_RX_RFR_WATERMARK, fifo_depth - 2);
	wr(GENI_TX_WATERMARK, 0);
	/* the status bits we poll follow these enables; the interrupt itself stays masked at the GIC */
	wr(SE_IRQ_EN, rd(SE_IRQ_EN) | 0xf);
	wr(GENI_M_IRQ_EN, rd(GENI_M_IRQ_EN) | 0x7fc0007f);

	/* mode 0, chip select 0, 8 bits, most significant first, four bytes in a FIFO word */
	wr(SPI_LOOPBACK, 0);
	wr(SPI_DEMUX_SEL, 0);
	wr(SPI_CPHA, 0);
	wr(SPI_CPOL, 0);
	wr(SPI_DEMUX_OUTPUT_INV, 0);
	wr(SPI_TRANS_CFG, rd(SPI_TRANS_CFG) & ~2u);
	wr(SPI_DELAY_COUNTERS, 0);
	wr(GENI_TX_PACKING_CFG0, 0x0007f8fe);
	wr(GENI_TX_PACKING_CFG1, 0x000ffefe);
	wr(GENI_RX_PACKING_CFG0, 0x0007f8fe);
	wr(GENI_RX_PACKING_CFG1, 0x000ffefe);
	wr(GENI_BYTE_GRAN, 0);
	wr(SPI_WORD_LEN, 8 - 4);

	divider = (se_source_hz + hz - 1) / hz;
	wr(GENI_CLK_SEL, se_clock_select & 7);
	wr(GENI_SER_M_CLK_CFG, (divider ? divider : 1) << 4 | 1);
	return NULL;
}

static void
geni_drain(uint8_t *rx, uint32_t length, uint32_t *received)
{
	uint32_t status = rd(GENI_RX_FIFO_STATUS), words = status & 0x01ffffff, bytes = words * 4;

	if (status & 0x80000000u) {
		uint32_t valid = status >> 28 & 7;

		if (valid && valid < 4) {
			bytes -= 4 - valid;
		}
	}
	for (uint32_t i = 0; i < words; i++) {
		uint32_t word = rd(GENI_RX_FIFO);

		for (int j = 0; j < 4 && bytes; j++, bytes--) {
			if (*received < length) {
				if (rx) {
					rx[*received] = (uint8_t)(word >> (8 * j));
				}
				(*received)++;
			}
		}
	}
}

static void
geni_recover(void)
{
	wr(GENI_M_CMD_CTRL, 1u << 2);
	for (int i = 0; i < 2000 && !(rd(GENI_M_IRQ_STATUS) & M_CMD_CANCEL); i++) {
		sleep_us(100);
	}
	if (!(rd(GENI_M_IRQ_STATUS) & M_CMD_CANCEL)) {
		wr(GENI_M_CMD_CTRL, 1u << 1);
		for (int i = 0; i < 2000 && !(rd(GENI_M_IRQ_STATUS) & M_CMD_ABORT); i++) {
			sleep_us(100);
		}
	}
	for (int i = 0; i < 64 && (rd(GENI_RX_FIFO_STATUS) & 0x01ffffff); i++) {
		(void)rd(GENI_RX_FIFO);
	}
	wr(GENI_M_IRQ_CLEAR, 0xffffffff);
}

/* One transfer with the chip selected throughout: `length` bytes out (zeros without tx) and as many in. */
static bool
geni_transfer(const uint8_t *tx, uint8_t *rx, uint32_t length)
{
	static unsigned complaints;
	uint32_t sent = 0, received = 0, status = 0;
	uint64_t deadline;

	for (int i = 0; rd(GENI_STATUS) & 1; i++) {
		if (i > 2000) {
			geni_recover();
			break;
		}
		sleep_us(100);
	}
	wr(GENI_M_IRQ_CLEAR, 0xffffffff);
	wr(SPI_TX_TRANS_LEN, length);
	wr(SPI_RX_TRANS_LEN, length);
	wr(GENI_M_CMD0, SPI_FULL_DUPLEX);
	clock_interval_to_deadline(200, NSEC_PER_MSEC, &deadline);
	while (mach_absolute_time() < deadline) {
		while (sent < length && (rd(GENI_TX_FIFO_STATUS) & 0x0fffffff) + 1 < fifo_depth) {
			uint32_t word = 0;

			for (int j = 0; j < 4 && sent < length; j++, sent++) {
				word |= (uint32_t)(tx ? tx[sent] : 0) << (8 * j);
			}
			wr(GENI_TX_FIFO, word);
		}
		status = rd(GENI_M_IRQ_STATUS);
		geni_drain(rx, length, &received);
		if (status & M_ERRORS) {
			break;
		}
		if (status & M_CMD_DONE) {
			geni_drain(rx, length, &received);
			wr(GENI_M_IRQ_CLEAR, status);
			if (received == length) {
				return true;
			}
			break;
		}
	}
	if (complaints++ < 8) {
		printf("goodix: SPI transfer of %u bytes failed: status %#x, sent %u, received %u\n", length, status, sent,
		    received);
	}
	geni_recover();
	return false;
}

/* ---- SPI by hand, on the same pins ----------------------------------------------------------------- */

static unsigned bitbang_in = PIN_MISO, bitbang_out = PIN_MOSI;

static void
bitbang_init(void)
{
	gpio_output(PIN_CS, true, PULL_NONE, 6);
	gpio_output(PIN_CLK, false, PULL_NONE, 6);
	gpio_output(bitbang_out, false, PULL_NONE, 6);
	gpio_configure(bitbang_in, 0, PULL_NONE, 2, false);
}

static bool
bitbang_transfer(const uint8_t *tx, uint8_t *rx, uint32_t length)
{
	gpio_set(PIN_CS, false);
	for (uint32_t i = 0; i < length; i++) {
		uint8_t out = tx ? tx[i] : 0, in = 0;

		for (int bit = 7; bit >= 0; bit--) {
			gpio_set(bitbang_out, out >> bit & 1);
			gpio_set(PIN_CLK, true);
			in = (uint8_t)(in << 1 | gpio_get(bitbang_in));
			gpio_set(PIN_CLK, false);
		}
		if (rx) {
			rx[i] = in;
		}
	}
	gpio_set(PIN_CS, true);
	return true;
}

static bool (*spi_transfer)(const uint8_t *tx, uint8_t *rx, uint32_t length);

/* ---- the Goodix chip ------------------------------------------------------------------------------- */

#define GOODIX_FW_VERSION       0x10014         /* 28 bytes */
#define GOODIX_IC_INFO          0x10070         /* a 16-bit length, then that many bytes */
#define GOODIX_MAX_READ         1024
#define GOODIX_MAX_TOUCHES      10
#define GOODIX_STATUS_TOUCH     0x80
#define GOODIX_STATUS_REQUEST   0x40
#define GOODIX_REQUEST_RESET    3

static uint8_t spi_tx[8 + GOODIX_MAX_READ], spi_rx[8 + GOODIX_MAX_READ];
static uint32_t touch_address, command_address;
static const char *report_rate = "240";        /* what the status line says (touch_rate=480) */
#define TOUCH_MAX_X             8640    /* focaltech,display-coords = <0 0 0x21c0 0x4b00> (1080 x 2400) */
#define TOUCH_MAX_Y             19200

static uint32_t max_x = TOUCH_MAX_X, max_y = TOUCH_MAX_Y;   /* the device tree's; the chip may say otherwise */

static bool
goodix_read(uint32_t address, uint8_t *data, uint32_t length)
{
	if (length > GOODIX_MAX_READ) {
		return false;
	}
	spi_tx[0] = 0xf1;
	spi_tx[1] = (uint8_t)(address >> 24);
	spi_tx[2] = (uint8_t)(address >> 16);
	spi_tx[3] = (uint8_t)(address >> 8);
	spi_tx[4] = (uint8_t)address;
	spi_tx[5] = spi_tx[6] = spi_tx[7] = 0xff;
	memset(spi_tx + 8, 0, length);
	if (!spi_transfer(spi_tx, spi_rx, 8 + length)) {
		return false;
	}
	memcpy(data, spi_rx + 8, length);
	return true;
}

static bool
goodix_write(uint32_t address, const uint8_t *data, uint32_t length)
{
	if (length > GOODIX_MAX_READ) {
		return false;
	}
	spi_tx[0] = 0xf0;
	spi_tx[1] = (uint8_t)(address >> 24);
	spi_tx[2] = (uint8_t)(address >> 16);
	spi_tx[3] = (uint8_t)(address >> 8);
	spi_tx[4] = (uint8_t)address;
	memcpy(spi_tx + 5, data, length);
	return spi_transfer(spi_tx, NULL, 5 + length);
}

/* The chip's blocks end in the 16-bit sum of their bytes; all zeros or all ones is no answer at all. */
static bool
goodix_checksum_ok(const uint8_t *data, uint32_t length)
{
	uint32_t sum = 0;
	bool blank = true;

	if (length < 2) {
		return false;
	}
	for (uint32_t i = 0; i < length - 2; i++) {
		sum += data[i];
		blank &= data[i] == 0 || data[i] == 0xff;
	}
	return !blank && (uint16_t)sum == (uint16_t)(data[length - 2] | data[length - 1] << 8);
}

static uint16_t
le16(const uint8_t *p)
{
	return (uint16_t)(p[0] | p[1] << 8);
}

static uint32_t
le32(const uint8_t *p)
{
	return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24;
}

static void
touch_reset(void)
{
	gpio_set(PIN_RESET, false);
	sleep_ms(2);
	gpio_set(PIN_RESET, true);
	sleep_ms(100);
}

/* Is the chip there and running its firmware? Finds where it keeps the touch report. */
static bool
goodix_probe(bool verbose)
{
	static uint8_t info[GOODIX_MAX_READ];
	uint8_t version[28];
	uint32_t length, offset;

	if (!goodix_read(GOODIX_FW_VERSION, version, sizeof(version))) {
		return false;
	}
	if (!goodix_checksum_ok(version, sizeof(version))) {
		if (verbose) {
			printf("goodix: no valid firmware version: %02x %02x %02x %02x %02x %02x %02x %02x ... %02x %02x\n",
			    version[0], version[1], version[2], version[3], version[4], version[5], version[6], version[7],
			    version[26], version[27]);
		}
		return false;
	}
	printf("goodix: chip \"%.6s\", firmware \"%.8s\" %02x.%02x.%02x.%02x, sensor %u\n", (const char *)version,
	    (const char *)version + 10, version[18], version[19], version[20], version[21], version[23]);

	if (!goodix_read(GOODIX_IC_INFO, info, 2)) {
		return false;
	}
	length = le16(info);
	if (length < 40 || length >= GOODIX_MAX_READ || !goodix_read(GOODIX_IC_INFO, info, length) ||
	    !goodix_checksum_ok(info, length)) {
		printf("goodix: bad chip description (length %u)\n", length);
		return false;
	}
	/* the length, the version (16 bytes), the features (10), four counts, then five lists of 16-bit numbers */
	offset = 2 + 16 + 10 + 4;
	for (int i = 0; i < 5; i++) {
		if (offset >= length) {
			return false;
		}
		offset += 1 + 2u * info[offset];
	}
	if (offset + 48 + 2 > length) {
		printf("goodix: chip description too short (%u, lists end at %u)\n", length, offset);
		return false;
	}
	touch_address = le32(info + offset + 44);
	command_address = le32(info + offset + 0);      /* (the "misc" part: the command buffer comes first) */
	if (offset + 122 + 20 + 2 <= length) {
		uint16_t x = le16(info + offset + 122 + 16), y = le16(info + offset + 122 + 18);

		if (x && y) {
			max_x = x;
			max_y = y;
		}
	}
	printf("goodix: touch report at %#x, coordinates up to %u x %u\n", touch_address, max_x, max_y);
	return touch_address != 0;
}

/*
 * A command to the chip (Android's brl_send_cmd(): goodix_brl_hw.c of the phone's kernel): sixteen
 * bytes at the command address -- state, acknowledgement, length, command, its data, and the sum of
 * the bytes from the length on -- then the acknowledgement looked for, 0x80 when done.
 */
#define GOODIX_CMD_HIGH_RATE    0xc0            /* data 1: report 480 times a second instead of 240 (Xiaomi's game mode) */
#define GOODIX_ACK_OK           0x80
#define GOODIX_ACK_BUSY         0x02

static bool
goodix_command(uint8_t command, uint8_t data)
{
	uint8_t buffer[16], answer[16];
	uint32_t sum;

	if (command_address == 0) {
		return false;
	}
	memset(buffer, 0, sizeof(buffer));
	buffer[2] = 5;
	buffer[3] = command;
	buffer[4] = data;
	sum = buffer[2] + buffer[3] + buffer[4];
	buffer[5] = (uint8_t)sum;
	buffer[6] = (uint8_t)(sum >> 8);
	for (int attempt = 0; attempt < 6; attempt++) {
		if (!goodix_write(command_address, buffer, sizeof(buffer))) {
			return false;
		}
		for (int look = 0; look < 6; look++) {
			if (!goodix_read(command_address, answer, sizeof(answer))) {
				return false;
			}
			if (answer[1] == GOODIX_ACK_OK) {
				return true;
			}
			sleep_ms(1);
			if (answer[1] != GOODIX_ACK_BUSY && answer[1] != 0) {
				break;
			}
		}
	}
	return false;
}

/* What has been seen so far: said once a minute, so that the end of the log always tells. */
static struct {
	uint32_t polls, reports, touches, bad, last_x, last_y;
	uint32_t latched;       /* reports read for a latched edge alone, the line already high again: missed before */
	uint32_t ups, late_ups; /* fingers lifted; of them, seen only by a read at the 80 ms look */
} seen;
static bool reading_idle;       /* the report being read is the 80 ms look's, with no sign from the chip */

static void
count_up(void)
{
	seen.ups++;
	seen.late_ups += reading_idle;
}

/* Which fingers were down in the last report, and where. */
static struct {
	bool down, seen;
	uint32_t x, y;
} contact[GOODIX_MAX_TOUCHES];
static uint32_t flip;           /* boot-arg touch_flip: 1 = mirror left-right, 2 = mirror top-bottom */

static void
goodix_report(const uint8_t *touches, uint32_t count)
{
	static unsigned shown;

	for (int i = 0; i < GOODIX_MAX_TOUCHES; i++) {
		contact[i].seen = false;
	}
	for (uint32_t i = 0; i < count; i++) {
		const uint8_t *t = touches + 8 * i;
		uint32_t id = t[0] >> 4, kind = t[0] & 0xf;
		uint32_t x = le16(t + 2), y = le16(t + 4);

		if (id >= GOODIX_MAX_TOUCHES || kind == 1 || kind == 3) {       /* 1 and 3: a stylus */
			continue;
		}
		if (shown < 40) {
			shown++;
			printf("goodix: finger %u at %u, %u (of %u x %u)\n", id, x, y, max_x, max_y);
		}
		seen.touches++;
		seen.last_x = x;
		seen.last_y = y;
		x = x >= max_x ? 65535 : x * 65535 / max_x;
		y = y >= max_y ? 65535 : y * 65535 / max_y;
		if (flip & 1) {
			x = 65535 - x;
		}
		if (flip & 2) {
			y = 65535 - y;
		}
		contact[id].seen = true;
		if (!contact[id].down) {
			hakios_touch_post(HAKIOS_TOUCH_DOWN, id, x, y);
		} else if (contact[id].x != x || contact[id].y != y) {
			hakios_touch_post(HAKIOS_TOUCH_MOVE, id, x, y);
		}
		contact[id].down = true;
		contact[id].x = x;
		contact[id].y = y;
	}
	/* a finger that is no longer in the report has lifted */
	for (uint32_t id = 0; id < GOODIX_MAX_TOUCHES; id++) {
		if (contact[id].down && !contact[id].seen) {
			contact[id].down = false;
			hakios_touch_post(HAKIOS_TOUCH_UP, id, contact[id].x, contact[id].y);
		}
	}
}

/* Read the report if there is one, and tell the chip it has been read. */
static void
goodix_poll(void)
{
	static uint8_t report[8 + 8 * GOODIX_MAX_TOUCHES + 2];
	static unsigned bad;
	const uint8_t zero = 0;
	const uint32_t first = 8 + 8 * 2 + 2;           /* the header and two fingers: all there is, most of the time */
	uint32_t count;

	seen.polls++;
	if (!goodix_read(touch_address, report, first) || report[0] == 0) {
		return;
	}
	seen.reports++;
	count = report[2] & 0xf;
	if ((report[0] & GOODIX_STATUS_TOUCH) && count > 2 && count <= GOODIX_MAX_TOUCHES &&
	    !goodix_read(touch_address + 8, report + 8, 8 * count + 2)) {
		return;
	}
	goodix_write(touch_address, &zero, 1);
	if (!goodix_checksum_ok(report, 8)) {
		seen.bad++;
		if (bad++ < 8) {
			printf("goodix: bad report header: %02x %02x %02x %02x %02x %02x %02x %02x\n", report[0], report[1],
			    report[2], report[3], report[4], report[5], report[6], report[7]);
		}
		return;
	}
	if (report[0] & GOODIX_STATUS_REQUEST) {
		if ((report[2] & 0xf) == GOODIX_REQUEST_RESET || report[2] == GOODIX_REQUEST_RESET) {
			printf("goodix: the chip asks to be reset\n");
			touch_reset();
		}
		return;
	}
	if (!(report[0] & GOODIX_STATUS_TOUCH)) {
		return;
	}
	if (count > GOODIX_MAX_TOUCHES || (count && !goodix_checksum_ok(report + 8, count * 8 + 2))) {
		seen.bad++;
		if (bad++ < 8) {
			printf("goodix: bad report (%u touches)\n", count);
		}
		return;
	}
	goodix_report(report + 8, count);
}

/* ---- the FocalTech FT3680 chip --------------------------------------------------------------------- */

/*
 * FTS 5.x SPI framing from sm8350-kernel-OKX drivers/input/touchscreen/focaltech_3680/
 * focaltech_spi.c (verbatim):
 *   TX[0] = register address (writebuf[0] / cmd[0])
 *   TX[1] = FOCALTECH_READ_CTRL (0xA0 = READ_CMD, CRC_EN set) or FOCALTECH_WRITE_CTRL (0x00)
 *   TX[2..3] = data length BE (for read: datalen; for write: writelen - 1)
 *   TX[4..6] = three dummy bytes (SPI_DUMMY_BYTE)
 *   TX[7..7+len-1] = write data (empty on read; chip drives MISO here)
 *   TX[last-1..last] = CRC-16/Kermit of the data bytes, little-endian (only when READ_CMD or
 *                     when a vendor WRITE op needs CRC; vendor WRITE_CMD = 0x00 has no CRC)
 * SPI_HEADER_LENGTH = 4 + SPI_DUMMY_BYTE = 7.
 */
#define FOCALTECH_READ_CTRL         0xa0		/* READ_CMD = 0x80 | DATA_CRC_EN(0x20) */
#define FOCALTECH_WRITE_CTRL        0x00		/* WRITE_CMD, no CRC on TX */
#define FOCALTECH_CHIP_ID_H         0xa3
#define FOCALTECH_CHIP_ID_L         0x9f
#define FOCALTECH_ID_H              0x56
#define FOCALTECH_ID_L              0x62            /* FT3680 (redwood) */
#define FOCALTECH_ID_L_ALSO         0x52            /* this phone: Android's driver logs "Device ID:0x5652" */
#define FOCALTECH_TOUCH_DATA        0x01		/* the touch report lives at this address */
#define FOCALTECH_MAX_TOUCHES       10
#define FOCALTECH_TOUCH_REPORT_LEN  (2 + 6 * FOCALTECH_MAX_TOUCHES)   /* 62: this phone's part */
/*
 * (issue #3, found by jiesenx on the phone with the replacement screen, 12-02) the same ID 0x5652, but ITS report is
 * 63 bytes -- the ten touches, then one more byte -- and the CRC covers all 63: read as 62, every CRC is wrong.
 */
#define FOCALTECH_TOUCH_REPORT_MOST (3 + 6 * FOCALTECH_MAX_TOUCHES)   /* 63 */
/*
 * (issue #4, 12-04: a replacement part that answers every report read with 0x01 bytes, header and CRC too, while its
 * 1- and 2-byte reads are right) Boot-args for a report read only, to find what that part wants: touch_dummy=N
 * dummy bytes after the 4 header bytes (3, the vendor's; 0..11) and touch_read_ctrl=0x80 (the read command without
 * the part's CRC: the data taken as it comes; 0xa0, CRC_EN, the default). Off: as before.
 */
#define FOCALTECH_MAX_DUMMY         11
#define FOCALTECH_MAX_TRANSFER      (4 + FOCALTECH_MAX_DUMMY + FOCALTECH_TOUCH_REPORT_MOST + 2)

static uint8_t focaltech_tx[FOCALTECH_MAX_TRANSFER], focaltech_rx[FOCALTECH_MAX_TRANSFER];

/* CRC-16/Kermit (polynomial 0x8408 reflected, initial 0xffff) -- same as vendor rckit_crc16(). */
static uint16_t
focaltech_crc(const uint8_t *data, uint32_t length)
{
	uint16_t crc = 0xffff;

	for (uint32_t i = 0; i < length; i++) {
		crc ^= data[i];
		for (int bit = 0; bit < 8; bit++) {
			crc = (crc & 1) ? (uint16_t)((crc >> 1) ^ 0x8408) : (uint16_t)(crc >> 1);
		}
	}
	return crc;
}

/*
 * (2026-12-01, issue #3: a K40 with a replacement screen whose FocalTech part has this phone's runtime ID 0x5652, but
 * every touch report read failed) Why the last read failed, for the log: the transfer, the chip's status byte, or the
 * CRC -- and the first bytes that came back.
 */
static struct {
	int kind;               /* 1 the SPI transfer, 2 the status byte (busy / CRC error), 3 the data's CRC */
	uint8_t status;
	uint16_t expected, received;
	uint8_t head[10];
	uint8_t frame[FOCALTECH_MAX_TRANSFER];  /* (issue #4) the whole frame of the last failed read, for the log */
	uint32_t frame_length;
} focaltech_why;

static uint32_t focaltech_report_dummy = 3;            /* boot-arg touch_dummy (a report read only) */
/* (issue #4, 12-05) what started the read under way, for the dump of a frame that is not one byte throughout */
static const char *focaltech_read_trigger = "the start";
static unsigned focaltech_mixed_dumps;                  /* such frames dumped so far (8 at most) */
static void focaltech_dump_frame(const char *what);
static uint32_t focaltech_report_ctrl = FOCALTECH_READ_CTRL;   /* boot-arg touch_read_ctrl (a report read only) */

/*
 * (issue #4) A replacement panel's part sends real touch reports with 00 00 where the CRC belongs. Such a frame is
 * taken only if it is whole as a report: no gesture, a sane count, every touch inside the panel, 0xff after the last.
 * All-0x01 frames (its answer with nothing to report) and all-zero frames fail this.
 * (2026-12-06: the reporter's patch -- @areltiyan, kit-v1.9 + this: 0 good reports in 7068 looks before, 2599 in 3816
 * after -- behind boot-arg touch_crc0=1, off by default: this phone's own part always sends its CRC.)
 */
static int focaltech_crc0 = -1;         /* (-1: the boot-arg not looked at yet) */

/*
 * (12-06) touch_crc0=2: also the two kinds the reporter still saw refused -- a frame one byte late (the report after
 * one more 01, only the CRC's first byte in the frame, and it 00), and a report whose tail after the 0xff run has
 * turned into 01 (the bus's idle answer) -- each only if the report is whole as above otherwise.
 */
static bool focaltech_tail_01;          /* (touch_crc0=2: 0xff... then 01... to the end is a whole tail) */

static bool
focaltech_report_whole(const uint8_t *report, uint32_t length)
{
	uint32_t count, slots;

	if (length < FOCALTECH_TOUCH_REPORT_LEN || report[0] != 0 || report[1] > FOCALTECH_MAX_TOUCHES) {
		return false;
	}
	count = report[1];
	for (slots = 0; slots < FOCALTECH_MAX_TOUCHES; slots++) {
		const uint8_t *touch = report + 2 + 6 * slots;
		uint32_t x, y;

		if ((touch[2] >> 4) >= FOCALTECH_MAX_TOUCHES) {
			break;
		}
		x = ((uint32_t)(touch[0] & 0x0f) << 11) | ((uint32_t)touch[1] << 3) | ((uint32_t)touch[4] >> 5);
		y = ((uint32_t)(touch[2] & 0x0f) << 11) | ((uint32_t)touch[3] << 3) | (((uint32_t)touch[4] & 0x1c) >> 2);
		if ((touch[0] >> 6) == 3 || x >= TOUCH_MAX_X || y >= TOUCH_MAX_Y || (x == 0 && y == 0)) {
			return false;
		}
	}
	if (slots == 0 || slots < count) {
		return false;
	}
	bool idle = false;                      /* (touch_crc0=2: inside the 01 run) */

	for (uint32_t i = 2 + 6 * slots; i < FOCALTECH_TOUCH_REPORT_LEN; i++) {
		if (focaltech_tail_01 && i > 2 + 6 * slots && (report[i] == 0x01 || idle)) {
			if (report[i] != 0x01) {
				return false;
			}
			idle = true;
			continue;
		}
		if (report[i] != 0xff) {
			return false;
		}
	}
	return true;
}

static bool
focaltech_read(uint8_t address, uint8_t *data, uint32_t length)
{
	/* (issue #4) a touch report read may take other dummy bytes or command: boot-args, see FOCALTECH_MAX_DUMMY */
	bool report = address == FOCALTECH_TOUCH_DATA && length > 2;
	uint8_t ctrl = report ? (uint8_t)focaltech_report_ctrl : FOCALTECH_READ_CTRL;
	bool crc = (ctrl & 0x20) != 0;
	const uint32_t data_offset = 4 + (report ? focaltech_report_dummy : 3);
	uint32_t transfer_length = data_offset + length + (crc ? 2 : 0);

	if (length == 0 || transfer_length > sizeof(focaltech_tx)) {
		return false;
	}
	for (int attempt = 0; attempt < 3; attempt++) {
		memset(focaltech_tx, 0, transfer_length);
		memset(focaltech_rx, 0, transfer_length);
		focaltech_tx[0] = address;		/* vendor: TX[0] = cmd[0] = reg address */
		focaltech_tx[1] = ctrl;			/* vendor: TX[1] = ctrl = 0xA0 */
		focaltech_tx[2] = (uint8_t)(length >> 8);
		focaltech_tx[3] = (uint8_t)length;
		if (!spi_transfer(focaltech_tx, focaltech_rx, transfer_length)) {
			focaltech_why.kind = 1;
			sleep_us(150);
			continue;
		}
		memcpy(focaltech_why.head, focaltech_rx, sizeof(focaltech_why.head));
		memcpy(focaltech_why.frame, focaltech_rx, transfer_length);
		focaltech_why.frame_length = transfer_length;
		if (!crc && !(focaltech_rx[3] & 0x80)) {
			/* (touch_read_ctrl without CRC_EN: no CRC to check, the data as it comes) */
			memcpy(data, focaltech_rx + data_offset, length);
			sleep_us(150);
			return true;
		}
		/* vendor: bit 7 of status (rx[3]) is BUSY, bit 5 is CRC error */
		if (crc && !(focaltech_rx[3] & 0xa0)) {
			uint16_t expected = focaltech_crc(focaltech_rx + data_offset, length);
			uint16_t received = (uint16_t)(focaltech_rx[data_offset + length] |
			    focaltech_rx[data_offset + length + 1] << 8);
			if (focaltech_crc0 < 0) {
				uint32_t on = 0;

				focaltech_crc0 = PE_parse_boot_argn("touch_crc0", &on, sizeof(on)) && (on == 1 || on == 2) ? (int)on : 0;
				focaltech_tail_01 = focaltech_crc0 == 2;
				if (focaltech_crc0) {
					printf("focaltech: touch_crc0=%d: a whole touch report with 00 00 for its CRC is taken%s (issue #4)\n",
					    focaltech_crc0, focaltech_crc0 == 2 ? ", one byte late or with a 01 tail too" : "");
				}
			}
			/* (touch_crc0=2: a tail turned into 01 has its CRC bytes 01 01 too) */
			bool no_crc = focaltech_crc0 && report && expected != 0 &&
			    (received == 0 || (focaltech_crc0 == 2 && received == 0x0101)) &&
			    focaltech_report_whole(focaltech_rx + data_offset, length);
			uint32_t taken_at = data_offset;

			/* (touch_crc0=2) one byte late: an extra 01 in front, the CRC's first byte the frame's last, and it 00 */
			if (!no_crc && focaltech_crc0 == 2 && report && expected != received &&
			    focaltech_rx[data_offset] == 0x01 && focaltech_rx[data_offset + 1 + length] == 0x00 &&
			    focaltech_report_whole(focaltech_rx + data_offset + 1, length)) {
				static bool late_said;

				no_crc = true;
				taken_at = data_offset + 1;
				if (!late_said) {
					late_said = true;
					printf("focaltech: a whole touch report one byte late: taken (touch_crc0=2, issue #4)\n");
				}
			}

			if (no_crc) {
				static bool said;

				if (!said) {
					said = true;
					printf("focaltech: a whole touch report with 00 00 for its CRC: taken (issue #4)\n");
				}
			}
			if (expected == received || no_crc) {
				memcpy(data, focaltech_rx + (expected == received ? data_offset : taken_at), length);
				sleep_us(150);		/* minimum CS-high time in the vendor driver */
				return true;
			}
			focaltech_why.kind = 3;
			focaltech_why.expected = expected;
			focaltech_why.received = received;
		} else {
			focaltech_why.kind = 2;
			focaltech_why.status = focaltech_rx[3];
		}
		/*
		 * (issue #4, 12-05, diagnostic, always on) A report read that failed with a frame NOT one byte throughout
		 * -- the part answered something: the whole frame, what started the read and the interrupt line as it is
		 * now (low: a report still waits), the first 8 of a boot. A replacement panel there answers a long read with
		 * its first byte only, and real data came on a few reads alone.
		 */
		if (report && focaltech_mixed_dumps < 8) {
			bool mixed = false;

			for (uint32_t i = 1; i < transfer_length && !mixed; i++) {
				mixed = focaltech_rx[i] != focaltech_rx[0];
			}
			if (mixed) {
				focaltech_mixed_dumps++;
				printf("focaltech: a report read (%u bytes, try %d) answered something but did not check out -- started by "
				    "%s; the interrupt line now %s (%u of 8):\n", length, attempt + 1, focaltech_read_trigger,
				    gpio_get(PIN_INT) ? "high" : "low", focaltech_mixed_dumps);
				focaltech_dump_frame("read");
			}
		}
		sleep_us(150);
	}
	return false;
}

static const char *
focaltech_why_text(char *buf, size_t size)
{
	size_t n = (size_t)snprintf(buf, size, "%s", focaltech_why.kind == 1 ? "the SPI transfer failed" : "");

	if (focaltech_why.kind == 2) {
		n = (size_t)snprintf(buf, size, "the chip's status byte %#04x (%s%s)", focaltech_why.status,
		    focaltech_why.status & 0x80 ? "busy" : "", focaltech_why.status & 0x20 ? " CRC error" : "");
	} else if (focaltech_why.kind == 3) {
		n = (size_t)snprintf(buf, size, "CRC %04x expected, %04x came", focaltech_why.expected, focaltech_why.received);
	}
	if (focaltech_why.kind >= 2) {
		n += (size_t)snprintf(buf + n, n < size ? size - n : 0, "; the first bytes back:");
		for (size_t i = 0; i < sizeof(focaltech_why.head) && n < size; i++) {
			n += (size_t)snprintf(buf + n, size - n, " %02x", focaltech_why.head[i]);
		}
	}
	return buf;
}

/*
 * (issue #4, diagnostic, always on) The whole frame of the last failed read, 24 bytes a line: header (4), dummy
 * bytes, data, CRC -- whether real data shows up further in (then the part wants other dummy bytes: touch_dummy=N)
 * or the part repeats one byte throughout (it did not take the read at all).
 */
static void
focaltech_dump_frame(const char *what)
{
	char line[24 * 3 + 1];

	printf("focaltech: the whole frame of that %s (%u bytes; header 4, dummy %u, then data%s):\n", what,
	    focaltech_why.frame_length, focaltech_report_dummy, (focaltech_report_ctrl & 0x20) ? " and CRC" : "");
	for (uint32_t at = 0; at < focaltech_why.frame_length; at += 24) {
		size_t n = 0;

		for (uint32_t i = at; i < at + 24 && i < focaltech_why.frame_length; i++) {
			n += (size_t)snprintf(line + n, sizeof(line) - n, " %02x", focaltech_why.frame[i]);
		}
		printf("focaltech:   %3u:%s\n", at, line);
	}
}

/*
 * Vendor fts_write: no CRC on TX. For a 1-byte "command" (length == 0) the frame is just the
 * four header bytes { addr, 0x00, 0x00, 0x00 } with no dummy and no data. For length > 0 the
 * three dummy bytes precede the data: { addr, 0x00, lenH, lenL, 0, 0, 0, data... }. The chip
 * drives the "status" byte on rx[3] -- bits 7 and 5 set mean busy or CRC error (vendor retries
 * SPI_RETRY_NUMBER = 3 times on failure before giving up).
 */
static bool
focaltech_write(uint8_t address, const uint8_t *data, uint32_t length)
{
	uint32_t transfer_length;

	if (length == 0) {
		transfer_length = 4;
	} else {
		transfer_length = 7 + length;
	}
	if (transfer_length > sizeof(focaltech_tx)) {
		return false;
	}
	memset(focaltech_tx, 0, transfer_length);
	focaltech_tx[0] = address;
	focaltech_tx[1] = FOCALTECH_WRITE_CTRL;
	focaltech_tx[2] = (uint8_t)(length >> 8);
	focaltech_tx[3] = (uint8_t)length;
	if (data && length > 0) {
		memcpy(focaltech_tx + 7, data, length);
	}
	for (int attempt = 0; attempt < 3; attempt++) {
		if (spi_transfer(focaltech_tx, focaltech_rx, transfer_length) &&
		    !(focaltech_rx[3] & 0xa0)) {
			sleep_us(150);
			return true;
		}
		sleep_us(150);
	}
	return false;
}

/*
 * Vendor fts_fwupg_get_boot_state() reads the chip's "boot ID" via the FT boot-ROM protocol:
 *   TX = { 0x55, 0xAA }                 (FTS_CMD_START1, FTS_CMD_START2 -- enter boot)
 *   wait FTS_CMD_START_DELAY = 12 ms
 *   TX = { 0x90 }, RX = 2 bytes         (FTS_CMD_READ_ID, incell cmd length)
 * If the two RX bytes are the chip's boot ID (0x56 0x62 for FT3680), firmware is present and
 * valid in flash but has not yet been started; the host must issue FTS_CMD_FIRMWARE_START
 * (0x08) to make the boot ROM jump to it.
 */
#define FTS_CMD_START1              0x55
#define FTS_CMD_START2              0xaa
#define FTS_CMD_START_DELAY         12		/* ms, between enter-boot and first command */
#define FTS_CMD_READ_BOOT_ID        0x90

/* Boot-ROM commands for firmware (pramboot) upload, from focaltech_3658u/focaltech_flash.h. */
#define FTS_ROMBOOT_CMD_SET_PRAM_ADDR   0xad
#define FTS_ROMBOOT_CMD_WRITE           0xae
#define FTS_ROMBOOT_CMD_START_APP       0x08
#define FTS_FLASH_PACKET_LENGTH         32		/* bytes per PRAM write */

#include "hakios.focaltech_fw.h"

/*
 * Vendor fts_read_bootid(): send { 0x55, 0xAA } as a 2-byte framed write (treated as a write of
 * one data byte 0xAA to register 0x55), wait 12 ms, then do a framed read of 2 bytes at
 * register 0x90. The chip answers with its ROM ID (0x56 0x62 for FT3680) if it is sitting in
 * the boot ROM waiting for a firmware download.
 */
static bool
focaltech_read_boot_id(uint8_t *high, uint8_t *low)
{
	uint8_t aa = FTS_CMD_START2;
	uint8_t out[2] = { 0 };
	bool ok;

	if (!focaltech_write(FTS_CMD_START1, &aa, 1)) {
		return false;
	}
	sleep_ms(12);			/* FTS_CMD_START_DELAY */
	ok = focaltech_read(FTS_CMD_READ_BOOT_ID, out, 2);
	*high = out[0];
	*low  = out[1];
	return ok;
}

/* A chip that is out of reset and running its own firmware answers with its ID here. */
static bool
focaltech_id_ok(uint8_t high, uint8_t low)
{
	return high == FOCALTECH_ID_H && (low == FOCALTECH_ID_L || low == FOCALTECH_ID_L_ALSO);
}

/* Vendor fts_wait_tp_to_valid: poll chip ID for up to TIMEOUT_READ_REG (1 s) at 200 ms steps. */
static bool
focaltech_wait_valid(uint8_t *high, uint8_t *low)
{
	for (int attempt = 0; attempt < 5; attempt++) {
		if (focaltech_read(FOCALTECH_CHIP_ID_H, high, 1) &&
		    focaltech_read(FOCALTECH_CHIP_ID_L, low, 1) &&
		    focaltech_id_ok(*high, *low)) {
			printf("focaltech: runtime ID %02x%02x valid after %d attempt(s)\n", *high, *low, attempt + 1);
			return true;
		}
		sleep_ms(200);			/* vendor INTERVAL_READ_REG */
	}
	return false;
}

/*
 * Reset the chip and send 0x55/0xAA to put it in boot ROM, as vendor fts_get_ic_information
 * does. Try up to 3 times with escalating settle delays (12, 20, 28 ms). Returns true if the
 * chip is sitting in its boot ROM, with { 0x56, 0x62 } read back from the boot-ID register.
 */
static bool
focaltech_enter_boot_rom(void)
{
	uint8_t boot_high = 0, boot_low = 0;

	for (int cnt = 0; cnt < 3; cnt++) {
		gpio_set(PIN_RESET, false);
		sleep_ms(1);
		gpio_set(PIN_RESET, true);
		sleep_ms(FTS_CMD_START_DELAY + cnt * 8);
		if (focaltech_read_boot_id(&boot_high, &boot_low) && focaltech_id_ok(boot_high, boot_low)) {
			printf("focaltech: in boot ROM after reset %d (ID %02x%02x)\n", cnt, boot_high, boot_low);
			return true;
		}
		printf("focaltech: boot ID attempt %d: %02x %02x (not %02x %02x)\n", cnt, boot_high, boot_low,
		    FOCALTECH_ID_H, FOCALTECH_ID_L);
	}
	return false;
}

/*
 * Download the embedded firmware (pramboot + application) into the chip's PRAM via the boot
 * ROM's SPI_V2 upload protocol. Each 32-byte packet is sent as two framed writes: first set
 * the PRAM destination address (SET_PRAM_ADDR + 3 BE address bytes), then WRITE + data bytes.
 */
static bool
focaltech_write_pram(const uint8_t *buf, uint32_t len)
{
	uint8_t addr_bytes[3];

	for (uint32_t offset = 0; offset < len; offset += FTS_FLASH_PACKET_LENGTH) {
		uint32_t chunk = FTS_FLASH_PACKET_LENGTH;
		if (offset + chunk > len) {
			chunk = len - offset;
		}
		addr_bytes[0] = (uint8_t)(offset >> 16);
		addr_bytes[1] = (uint8_t)(offset >> 8);
		addr_bytes[2] = (uint8_t)offset;
		if (!focaltech_write(FTS_ROMBOOT_CMD_SET_PRAM_ADDR, addr_bytes, 3)) {
			printf("focaltech: PRAM address write failed at offset %u\n", offset);
			return false;
		}
		if (!focaltech_write(FTS_ROMBOOT_CMD_WRITE, buf + offset, chunk)) {
			printf("focaltech: PRAM data write failed at offset %u\n", offset);
			return false;
		}
	}
	return true;
}

static bool
focaltech_start_app(void)
{
	uint8_t cmd = FTS_ROMBOOT_CMD_START_APP;

	return focaltech_write(cmd, NULL, 0);
}

/*
 * Full chip bring-up: look for an already-running firmware; if none, reset to boot ROM and
 * download the embedded firmware into PRAM; then start it and wait for runtime to come up.
 */
static bool
focaltech_probe(bool verbose)
{
	uint8_t high = 0, low = 0;

	/*
	 * This phone's chip keeps its firmware in its own flash and starts it as soon as the reset line
	 * is released; unlike the FT3680 (whose firmware this file carries) it never waits in a boot ROM.
	 * power_on() left the chip in reset, so release it and give the firmware its boot time.
	 */
	gpio_set(PIN_RESET, true);
	sleep_ms(300);
	if (focaltech_wait_valid(&high, &low)) {
		return true;
	}
	printf("focaltech: no runtime firmware after reset (ID %02x %02x)\n", high, low);
	/* Maybe firmware is already running (previous session, warm boot). */
	if (focaltech_wait_valid(&high, &low)) {
		return true;
	}

	if (!focaltech_enter_boot_rom()) {
		if (verbose) {
			printf("focaltech: chip not in boot ROM; last read runtime %02x %02x\n", high, low);
		}
		return false;
	}

	printf("focaltech: downloading %u bytes of firmware to PRAM...\n", FOCALTECH_FW_LENGTH);
	if (!focaltech_write_pram(focaltech_fw, FOCALTECH_FW_LENGTH)) {
		printf("focaltech: PRAM download failed\n");
		return false;
	}
	printf("focaltech: PRAM download complete; starting application\n");
	if (!focaltech_start_app()) {
		printf("focaltech: start-app command failed\n");
		return false;
	}
	sleep_ms(300);			/* firmware needs time to initialize all peripherals */

	if (focaltech_wait_valid(&high, &low)) {
		return true;
	}
	if (verbose) {
		printf("focaltech: firmware did not come up (last runtime read %02x %02x)\n", high, low);
	}
	return false;
}

/* ---- FocalTech touch reports --------------------------------------------------------------------- */

/*
 * Per-chip report layout for FT3680 (vendor focaltech_core.c, FTS_TOUCH_OFF_* offsets):
 *   report[0] = gesture (0 outside gesture mode)
 *   report[1] = (chip_type << 4) | finger_count
 *   report[2 + 6*i + 0] = E_XH:  bits 7..6 = event (0 = down, 1 = up, 2 = contact)
 *                                bits 3..0 = x bits 14..11
 *   report[2 + 6*i + 1] = XL:    x bits 10..3
 *   report[2 + 6*i + 2] = ID_YH: bits 7..4 = finger id, bits 3..0 = y bits 14..11
 *   report[2 + 6*i + 3] = YL:    y bits 10..3
 *   report[2 + 6*i + 4] = PRE:   bits 7..5 = x bits 2..0, bits 4..2 = y bits 2..0
 *                                (also the pressure byte -- the lowest bits of each 15-bit axis
 *                                 are packed in with it)
 *   report[2 + 6*i + 5] = AREA:  touch area / major
 * Coordinates are 15-bit "super-high resolution" sub-pixel values; the touch panel's actual
 * extent is reported through the device tree as x_max/y_max (10800 x 24000 for redwood).
 */
#define FOCALTECH_EVENT_DOWN        0
#define FOCALTECH_EVENT_UP          1
#define FOCALTECH_EVENT_CONTACT     2

static struct {
	bool down, seen;
	uint32_t x, y;
} focaltech_contact[FOCALTECH_MAX_TOUCHES];

static void
focaltech_contact_update(uint32_t id, uint32_t event, uint32_t x, uint32_t y,
    uint32_t max_report_x, uint32_t max_report_y)
{
	static unsigned shown;

	if (id >= FOCALTECH_MAX_TOUCHES || max_report_x == 0 || max_report_y == 0) {
		return;
	}
	if (event == FOCALTECH_EVENT_UP) {
		focaltech_contact[id].seen = true;
		if (focaltech_contact[id].down) {
			focaltech_contact[id].down = false;
			count_up();
			hakios_touch_post(HAKIOS_TOUCH_UP, id, focaltech_contact[id].x, focaltech_contact[id].y);
		}
		return;
	}
	seen.touches++;
	switch (flip) {
	case 1: x = max_report_x - 1 - x; break;
	case 2: y = max_report_y - 1 - y; break;
	case 3: x = max_report_x - 1 - x; y = max_report_y - 1 - y; break;
	}
	x = (uint32_t)(((uint64_t)x * 65535) / (max_report_x - 1));
	y = (uint32_t)(((uint64_t)y * 65535) / (max_report_y - 1));
	seen.last_x = x;
	seen.last_y = y;
	focaltech_contact[id].seen = true;
	if (!focaltech_contact[id].down) {
		focaltech_contact[id].down = true;
		hakios_touch_post(HAKIOS_TOUCH_DOWN, id, x, y);
	} else if (focaltech_contact[id].x != x || focaltech_contact[id].y != y) {
		hakios_touch_post(HAKIOS_TOUCH_MOVE, id, x, y);
	}
	focaltech_contact[id].x = x;
	focaltech_contact[id].y = y;
	if (shown++ < 8) {
		printf("focaltech: finger %u %s at %u, %u\n", id,
		    event == FOCALTECH_EVENT_DOWN ? "down" : "move", x, y);
	}
}

/* Panel size in the FT3680 super-high-resolution reports (device tree x_max/y_max on redwood). */
static uint32_t focaltech_max_x = TOUCH_MAX_X, focaltech_max_y = TOUCH_MAX_Y;

static void
focaltech_report(const uint8_t *report)
{
	uint32_t count = report[1] & 0x0f;

	for (uint32_t i = 0; i < FOCALTECH_MAX_TOUCHES; i++) {
		focaltech_contact[i].seen = false;
	}
	for (uint32_t i = 0; i < FOCALTECH_MAX_TOUCHES; i++) {
		const uint8_t *touch = report + 2 + 6 * i;
		uint32_t id = (touch[2] >> 4) & 0x0f;
		uint32_t event, x, y;

		if (id >= FOCALTECH_MAX_TOUCHES) {
			break;			/* no more valid slots in this report */
		}
		event = (touch[0] >> 6) & 0x3;
		x = ((uint32_t)(touch[0] & 0x0f) << 11) | ((uint32_t)touch[1] << 3) |
		    ((uint32_t)touch[4] >> 5);
		y = ((uint32_t)(touch[2] & 0x0f) << 11) | ((uint32_t)touch[3] << 3) |
		    (((uint32_t)touch[4] & 0x1c) >> 2);
		focaltech_contact_update(id, event, x, y, focaltech_max_x, focaltech_max_y);
	}
	(void)count;
	/* Fingers not in this report are up (vendor driver uses a bitmap; we remember explicitly). */
	for (uint32_t i = 0; i < FOCALTECH_MAX_TOUCHES; i++) {
		if (!focaltech_contact[i].seen && focaltech_contact[i].down) {
			focaltech_contact[i].down = false;
			count_up();
			hakios_touch_post(HAKIOS_TOUCH_UP, i, focaltech_contact[i].x, focaltech_contact[i].y);
		}
	}
}

/*
 * (issue #3) When every touch report read so far has failed: other lengths tried once -- first 63 bytes (ten touches
 * and one byte more: the replacement part of issue #3), then shorter ones (5, 4, 3, 2 and 1 touches' worth: a part may
 * keep fewer than this phone's ten) -- and the part's firmware version (0xa6) and vendor (0xa8) said. The first
 * length that reads is used from then on, the rest of the report as "no touch" (0xff). Boot-arg touch_report_len=N
 * (8..63): N bytes from the start, nothing tried.
 */
static uint32_t focaltech_report_len = FOCALTECH_TOUCH_REPORT_LEN;

/*
 * (issue #3, jiesenx 12-02: dac4075 on the replacement screen) That part answers with frames of zeros -- every CRC
 * wrong, at every length -- for some 49 s after the start, then reads as it should: the one round of lengths at
 * 0.13 s found nothing and was never tried again (touch dead; with touch_report_len=63 it worked once the part was
 * ready). So a round that finds nothing is tried again every 500 ms for as long as no report has ever been read; its
 * lines said for the first round and every 20th (a round of failures every 500 ms would fill the log).
 */
#define FOCALTECH_TRY_AGAIN_US      500000

static bool
focaltech_try_lengths(uint8_t *report, unsigned round)
{
	static const uint32_t lengths[] = { FOCALTECH_TOUCH_REPORT_MOST, 2 + 6 * 5, 2 + 6 * 4, 2 + 6 * 3, 2 + 6 * 2,
		2 + 6 * 1 };
	char why[160];
	uint8_t value = 0;
	bool talk = round == 1 || round % 20 == 0;     /* (not say: printf here is a macro that calls say()) */

	if (talk && focaltech_read(0xa6, &value, 1)) {
		printf("focaltech: firmware version %#04x\n", value);
	}
	if (talk && focaltech_read(0xa8, &value, 1)) {
		printf("focaltech: vendor ID %#04x\n", value);
	}
	for (size_t i = 0; i < sizeof(lengths) / sizeof(lengths[0]); i++) {
		uint32_t len = lengths[i];
		bool ok;

		focaltech_read_trigger = "a length round";
		ok = focaltech_read(FOCALTECH_TOUCH_DATA, report, len);

		if (talk || ok) {
			printf("focaltech: round %u: a touch report of %u bytes (%u touches%s): %s\n", round, len, (len - 2) / 6,
			    len == FOCALTECH_TOUCH_REPORT_MOST ? " and one byte more" : "",
			    ok ? "READ" : focaltech_why_text(why, sizeof(why)));
		}
		if (ok) {
			focaltech_report_len = len;
			printf("focaltech: %u-byte touch reports from here on (the %u-byte ones all failed; found in round %u)\n",
			    len, FOCALTECH_TOUCH_REPORT_LEN, round);
			return true;
		}
	}
	if (talk) {
		printf("focaltech: round %u: no other touch report length reads either; again every %u ms while none has\n",
		    round, FOCALTECH_TRY_AGAIN_US / 1000);
	}
	return false;
}

static uint64_t micros_now(void);

static void
focaltech_poll(void)
{
	static uint8_t report[FOCALTECH_TOUCH_REPORT_MOST];
	static unsigned bad, rounds;
	static bool tried, asked;
	static uint64_t next_round_us;
	char why[160];

	if (!asked) {
		uint32_t len = 0;

		asked = true;
		if (PE_parse_boot_argn("touch_report_len", &len, sizeof(len)) && len >= 8 && len <= sizeof(report)) {
			focaltech_report_len = len;
			tried = true;
			printf("focaltech: %u-byte touch reports (touch_report_len)\n", len);
		}
		/* (issue #4) a report read's dummy bytes and command, for a part that wants other ones */
		uint32_t value = 0;

		if (PE_parse_boot_argn("touch_dummy", &value, sizeof(value)) && value <= FOCALTECH_MAX_DUMMY) {
			focaltech_report_dummy = value;
			printf("focaltech: touch report reads with %u dummy bytes (touch_dummy)\n", value);
		}
		if (PE_parse_boot_argn("touch_read_ctrl", &value, sizeof(value)) && value <= 0xff && (value & 0x80)) {
			focaltech_report_ctrl = value;
			printf("focaltech: touch report reads with command %#04x (touch_read_ctrl)%s\n", value,
			    (value & 0x20) ? "" : ": no CRC, the data as it comes");
		}
	}
	seen.polls++;
	if (!focaltech_read(FOCALTECH_TOUCH_DATA, report, focaltech_report_len)) {
		seen.bad++;
		if (bad++ < 8) {
			printf("focaltech: SPI read failed for touch report (%u bytes): %s\n", focaltech_report_len,
			    focaltech_why_text(why, sizeof(why)));
			if (bad <= 3 && focaltech_why.kind >= 2) {
				focaltech_dump_frame("touch report read");
			}
		}
		if (bad >= 16 && seen.reports == 0 && !tried && micros_now() >= next_round_us) {
			tried = focaltech_try_lengths(report, ++rounds);
			next_round_us = micros_now() + FOCALTECH_TRY_AGAIN_US;
		}
		return;
	}
	if (focaltech_report_len < sizeof(report)) {
		memset(report + focaltech_report_len, 0xff, sizeof(report) - focaltech_report_len);
	}
	seen.reports++;
	focaltech_report(report);
}

/* Which touch chip is on this board. */
enum touch_chip { TOUCH_GOODIX, TOUCH_FOCALTECH };
static enum touch_chip touch_chip;

static enum touch_chip
touch_chip_detect(void)
{
#if PIN_GOODIX_ID >= 0
	gpio_configure(PIN_FOCALTECH_ID, 0, PULL_NONE, 2, false);
	gpio_configure(PIN_GOODIX_ID, 0, PULL_NONE, 2, false);
	if (gpio_get(PIN_GOODIX_ID) && !gpio_get(PIN_FOCALTECH_ID)) {
		return TOUCH_FOCALTECH;
	}
	return TOUCH_GOODIX;
#else
	/* the phone has only the FocalTech part: nothing to tell apart */
	return TOUCH_FOCALTECH;
#endif
}

static bool
chip_probe(bool verbose)
{
	if (touch_chip == TOUCH_FOCALTECH) {
		return focaltech_probe(verbose);
	}
	touch_reset();
	return goodix_probe(verbose);
}

static void
chip_poll(void)
{
	if (touch_chip == TOUCH_FOCALTECH) {
		focaltech_poll();
	} else {
		goodix_poll();
	}
}

/* ---- all of it together ---------------------------------------------------------------------------- */

static void
show_state(const char *when)
{
#if PIN_AVDD >= 0
	printf("goodix: %s: votes %#x, clocks %#x %#x %#x, rate cfg %#x dfs %#x; pins cs/clk/mosi/miso cfg %#x %#x %#x %#x,"
	    " reset %#x/%u, int %#x/%u, avdd %#x/%u, straps %u %u\n", when, rd(GCC_VOTE), rd(GCC_QUP1_M_AHB_CBCR),
	    rd(GCC_QUP1_S_AHB_CBCR), rd(GCC_QUP1_SE5_CBCR), rd(GCC_QUP1_SE5_CFG), rd(GCC_QUP1_SE5_DFSR), rd(GPIO_CFG(PIN_CS)),
	    rd(GPIO_CFG(PIN_CLK)), rd(GPIO_CFG(PIN_MOSI)), rd(GPIO_CFG(PIN_MISO)), rd(GPIO_CFG(PIN_RESET)),
	    rd(GPIO_IO(PIN_RESET)), rd(GPIO_CFG(PIN_INT)), rd(GPIO_IO(PIN_INT)), rd(GPIO_CFG(PIN_AVDD)), rd(GPIO_IO(PIN_AVDD)),
	    gpio_get(PIN_FOCALTECH_ID), gpio_get(PIN_GOODIX_ID));
#else
	printf("goodix: %s: votes %#x, clocks %#x %#x %#x, rate cfg %#x dfs %#x; pins cs/clk/mosi/miso cfg %#x %#x %#x %#x,"
	    " reset %#x/%u, int %#x/%u; no avdd switch, no straps\n", when, rd(GCC_VOTE), rd(GCC_QUP1_M_AHB_CBCR),
	    rd(GCC_QUP1_S_AHB_CBCR), rd(GCC_QUP1_SE5_CBCR), rd(GCC_QUP1_SE5_CFG), rd(GCC_QUP1_SE5_DFSR), rd(GPIO_CFG(PIN_CS)),
	    rd(GPIO_CFG(PIN_CLK)), rd(GPIO_CFG(PIN_MOSI)), rd(GPIO_CFG(PIN_MISO)), rd(GPIO_CFG(PIN_RESET)),
	    rd(GPIO_IO(PIN_RESET)), rd(GPIO_CFG(PIN_INT)), rd(GPIO_IO(PIN_INT)));
#endif
}

/* Power the chip up from nothing, in the vendor driver's order. */
static void
power_on(void)
{
	gpio_output(PIN_RESET, false, PULL_UP, 8);
	gpio_configure(PIN_INT, 0, PULL_UP, 8, false);
	io_supply_on();
	sleep_ms(3);
#if PIN_AVDD >= 0
	gpio_output(PIN_AVDD, true, PULL_NONE, 2);
#endif
	sleep_ms(15);
}

static void
use_engine_pins(void)
{
	gpio_configure(PIN_MISO, PIN_FUNCTION_SPI, PULL_NONE, 6, false);
	gpio_configure(PIN_MOSI, PIN_FUNCTION_SPI, PULL_NONE, 6, false);
	gpio_configure(PIN_CLK, PIN_FUNCTION_SPI, PULL_NONE, 6, false);
	gpio_configure(PIN_CS, PIN_FUNCTION_SPI, PULL_NONE, 6, false);
}

static const char *
chip_name(void)
{
	return touch_chip == TOUCH_FOCALTECH ? "focaltech" : "goodix";
}

static bool
bring_up(void)
{
	const char *problem = "its clocks cannot be turned on";

	show_state("as found");
	touch_chip = touch_chip_detect();
#if PIN_GOODIX_ID >= 0
	printf("goodix: ID gpio%u=%u gpio%u=%u: selected %s\n", (unsigned)PIN_GOODIX_ID, gpio_get(PIN_GOODIX_ID),
	    (unsigned)PIN_FOCALTECH_ID, gpio_get(PIN_FOCALTECH_ID), chip_name());
#else
	printf("goodix: this phone has only one touch part: selected %s\n", chip_name());
#endif
	power_on();

	if (clocks_on()) {
		printf("goodix: serial engine: firmware %#x, interface %#x, parameters %#x, source clock %u Hz (select %u)\n",
		    rd(GENI_FW_REVISION_RO), rd(GENI_IF_DISABLE_RO), rd(SE_HW_PARAM_0), se_source_hz, se_clock_select);
		uint32_t spi_hz = 1000000;

		/* boot-arg touch_spi_hz=N: the bus at N Hz (Android's device tree gives the chip 5 MHz) */
		PE_parse_boot_argn("touch_spi_hz", &spi_hz, sizeof(spi_hz));
		if (spi_hz < 100000 || spi_hz > 10000000) {
			spi_hz = 1000000;
		}
		printf("goodix: the bus at %u Hz\n", spi_hz);
		problem = geni_spi_init(spi_hz);
	}
	if (problem == NULL) {
		use_engine_pins();
		spi_transfer = geni_transfer;
		show_state("powered, on the serial engine");
		if (chip_probe(true)) {
			return true;
		}
		printf("goodix: %s did not answer through the serial engine; trying the pins by hand\n", chip_name());
	} else {
		printf("goodix: %s; driving the pins by hand\n", problem);
	}

	/* by hand; which of the two data pins is the input is not written down anywhere, so try both */
	spi_transfer = bitbang_transfer;
	for (int attempt = 0; attempt < 2; attempt++) {
		bitbang_in = attempt == 0 ? PIN_MISO : PIN_MOSI;
		bitbang_out = attempt == 0 ? PIN_MOSI : PIN_MISO;
		bitbang_init();
		if (chip_probe(true)) {
			printf("goodix: %s answers on pins driven by hand (data in on gpio%u)\n", chip_name(), bitbang_in);
			return true;
		}
	}
	show_state("no answer");
	return false;
}

static uint64_t
micros_now(void)
{
	uint64_t ns;

	absolutetime_to_nanoseconds(mach_absolute_time(), &ns);
	return ns / 1000;
}

static void
goodix_thread(__unused void *parameter, __unused wait_result_t result)
{
	unsigned idle = 0, idle_looks;
	uint32_t poll_us = 8000, latency = 0, reads = 0, stat_seconds = 60;
	uint64_t before = 0, reading = 0;

	uint32_t touch_dark_stop = 0;           /* (12-06, below the loop's end) */

	PE_parse_boot_argn("touch_poll_us", &poll_us, sizeof(poll_us));
	PE_parse_boot_argn("touch_lat", &latency, sizeof(latency));
	if (PE_parse_boot_argn("touch_dark_stop", &touch_dark_stop, sizeof(touch_dark_stop)) && touch_dark_stop == 1) {
		printf("%s: touch_dark_stop=1: no look at the screen while the display is off and iOS wants no touch\n",
		    chip_name());
	} else {
		touch_dark_stop = 0;
	}
	/* touch_stat=N: the summary below every N seconds, 60 by default (short, to see a touch quickly) */
	if (PE_parse_boot_argn("touch_stat", &stat_seconds, sizeof(stat_seconds)) && stat_seconds < 1) {
		stat_seconds = 1;
	}
	if (poll_us < 250 || poll_us > 100000) {
		poll_us = 8000;
	}
	idle_looks = 80000 / poll_us;   /* a report read every 80 ms even with the line high, in case it is missed */

	/* kona's pin controller is three tiles; the pins this driver uses are in two of them */
	tlmm_north = ml_io_map(TLMM_NORTH_PHYS, TLMM_TILE_SIZE);
	tlmm_south = ml_io_map(TLMM_SOUTH_PHYS, TLMM_TILE_SIZE);
	tlmm = tlmm_north;
	printf("goodix: pin controller: north at %#lx, south at %#lx\n", (unsigned long)tlmm_north, (unsigned long)tlmm_south);
	gcc = ml_io_map(GCC_PHYS, GCC_SIZE);
	se = ml_io_map(SE_PHYS, SE_SIZE);
	rsc = ml_io_map(RSC_PHYS, RSC_SIZE);
	cmd_db = ml_io_map_wcomb(CMD_DB_PHYS, CMD_DB_SIZE);      /* memory, not registers: no alignment rules */

	/*
	 * What the pins look like now, before anything is written to them: the boot loader has already
	 * muxed the touch screen's pins for the panel, and a pin that reads 0 here is a pin whose
	 * registers this driver is not looking at the right place (that is what a wrong tile looks like).
	 */
	printf("goodix: pins as they are: miso %#x mosi %#x clk %#x cs %#x reset %#x int %#x\n",
	    rd(GPIO_CFG(PIN_MISO)), rd(GPIO_CFG(PIN_MOSI)), rd(GPIO_CFG(PIN_CLK)), rd(GPIO_CFG(PIN_CS)),
	    rd(GPIO_CFG(PIN_RESET)), rd(GPIO_CFG(PIN_INT)));

	if (!bring_up()) {
		printf("goodix: no %s touch screen\n", chip_name());
		thread_terminate(current_thread());
		return;
	}
	/*
	 * The line is not held low until the report is read: a look found it high again with a finger down
	 * (2026-10-30, tl: c lines), so a report could come and go between two looks -- the last one of a touch,
	 * the finger's lifting, among them. Then the lift was seen only at the 80 ms look, and a tap that came
	 * before it, with the same finger number, was taken for the first finger moving: a tap lost. So the
	 * line's falling edges are latched by the pin controller and a look reads a report for either.
	 * Boot-arg touch_edge=0: the level only, as before.
	 */
	uint32_t edge = 1;
	bool latching;

	PE_parse_boot_argn("touch_edge", &edge, sizeof(edge));
	latching = edge != 0 && gpio_latch_falling(PIN_INT);
	printf("goodix: %s touch screen ready; the interrupt line is looked at every %u us%s\n", chip_name(), poll_us,
	    edge == 0 ? "" : latching ? ", its falling edges latched in between" : "; ITS EDGES CANNOT BE LATCHED (the level only)");
	{
		uint32_t rate = 0;

		/* boot-arg touch_rate=480: the chip reports twice as often (Xiaomi's game mode; 240 otherwise) */
		if (PE_parse_boot_argn("touch_rate", &rate, sizeof(rate)) && rate == 480 && touch_chip == TOUCH_GOODIX) {
			bool done = goodix_command(GOODIX_CMD_HIGH_RATE, 1);

			report_rate = done ? "480 (acknowledged)" : "240 (480 NOT ACKNOWLEDGED)";
			printf("goodix: reports 480 times a second (command %#x at %#x): %s\n", GOODIX_CMD_HIGH_RATE, command_address,
			    done ? "acknowledged" : "NOT ACKNOWLEDGED");
		}
	}
	for (unsigned tick = 1;; tick++) {
		uint64_t looked = micros_now(), read_at;

		/*
		 * The interrupt line is low while a report waits, and its falling edge latched (above) if it went up
		 * again before this look; look anyway every 80 ms in case both are missed.
		 */
		bool edge_seen = latching && gpio_latched(PIN_INT), low = !gpio_get(PIN_INT);

		if (low || edge_seen) {
			idle = 0;
			seen.latched += !low;
			focaltech_read_trigger = low ? "the interrupt line low" : "an edge latched, the line high again";
			chip_poll();
			read_at = micros_now();
			reads++;
			reading += read_at - looked;
			if (latency) {
				hakios_tl("tl: c before %llu seen %llu read %llu%s\n", before, looked, read_at, low ? "" : " latched");
			}
		} else if (++idle >= idle_looks) {
			idle = 0;
			reading_idle = true;
			focaltech_read_trigger = "the 80 ms look, the line high";
			chip_poll();
			reading_idle = false;
			reads++;
			reading += micros_now() - looked;
		}
		before = looked;
		if (tick % (stat_seconds * (1000000 / poll_us)) == 0) {
			printf("%s: so far %u reports in %u looks (%u bad), %u finger positions, the last at %u, %u; "
			    "interrupt line %s; a report takes %llu us to read; the line looked at every %u us, reports %s a second; "
			    "%u reports for an edge alone; %u lifts, %u of them seen only at the 80 ms look\n",
			    chip_name(), seen.reports, seen.polls, seen.bad, seen.touches, seen.last_x, seen.last_y,
			    gpio_get(PIN_INT) ? "high" : "low", reads ? reading / reads : 0, poll_us, report_rate, seen.latched, seen.ups,
			    seen.late_ups);
		}
		/*
		 * With the display off (hakios_screen_off) a look every TOUCH_DARK_US: a finger then is not drawn after, the
		 * line's falling edge stays latched until the next look, and 125 wakeups a second were for nothing.
		 */
		/*
		 * (2026-12-06, notes/wake-sources-1206.md) Boot-arg touch_dark_stop=1: with the display off AND iOS wanting no
		 * touch at all (backboardd's TouchDetectionMode 0xff -- Tap to Wake off; libhakios writes it to
		 * kern.hakios.touch_dark_idle), no look at the screen until the display is on again (hakios_screen_power()
		 * wakes this; a 5 s look all the same). Tap to Wake on (0xfe) or any other mode: every TOUCH_DARK_US as above.
		 */
		if (touch_dark_stop && hakios_screen_off && hakios_touch_dark_idle) {
			(void)assert_wait_timeout((event_t)&hakios_screen_off, THREAD_UNINT, 5000, NSEC_PER_MSEC);
			if (hakios_screen_off && hakios_touch_dark_idle) {
				(void)thread_block(THREAD_CONTINUE_NULL);
			} else {
				clear_wait(current_thread(), THREAD_AWAKENED);
			}
			continue;
		}
		sleep_us(hakios_screen_off ? MAX(poll_us, TOUCH_DARK_US) : poll_us);
	}
}

void
hakios_goodix_init(void)
{
	uint32_t enabled = 0;
	thread_t thread;

	if (!PE_parse_boot_argn("touchscreen", &enabled, sizeof(enabled)) || !enabled) {
		return;
	}
	PE_parse_boot_argn("touch_flip", &flip, sizeof(flip));
	if (kernel_thread_start(goodix_thread, NULL, &thread) == KERN_SUCCESS) {
		thread_set_thread_name(thread, "goodix:goodix_thread");
		thread_deallocate(thread);
	}
}

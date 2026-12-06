/*
 * XNU loader: a UEFI application that plays the role of iBoot for an
 * open-source arm64 XNU kernel on non-Apple hardware.
 *
 *   - finds the "XNUP" payload in RAM (placed there by the boot shim on the
 *     phone, by `-device loader` under QEMU) and the Mach-O kernel inside it
 *   - picks a block of free RAM to be XNU's [physBase, physBase + memSize)
 *   - copies the Mach-O segments there, builds an Apple-format device tree
 *     and a boot_args structure behind the kernel
 *   - exits boot services, turns the MMU off and jumps to the kernel entry
 */
#include "efi.h"
#include "identity.h"         /* who iOS shall think we are: from the iPhone's own device tree (mkidentity.py) */

/* ------------------------------------------------------------------------ */
/* Fixed conventions shared with the boot shim, the packer and the kernel   */

#ifndef PAYLOAD_BASE
#define PAYLOAD_BASE        0xF0000000ULL
#endif
#define PAYLOAD_MAGIC       0x50554E58u /* "XNUP" */

struct payload_header { uint32_t magic; uint32_t size; };
struct payload_entry { char name[16]; uint32_t size; uint32_t reserved; };

#define KERNEL_VIRT_BASE    0xFFFFFFF004000000ULL /* boot_args.virtBase */
#define KERNEL_LINK_OFFSET  0x03000000ULL         /* kernel text sits 48 MB above the base */
#define BASE_ALIGN          0x02000000ULL         /* 32 MB: L2 block size with 16K pages */
/*
 * The most the kernel is given: its largest free block of RAM in the firmware's map, up to this. The alioth comes
 * with 6, 8 or 12 GB, and the firmware's map follows what the phone has (the RAM partitions XBL leaves in SMEM:
 * Silicium's own table stops at 0x9fffffff); on a 12 GB phone the block is 11 GB from 0xc0000000 once the downloads
 * are off 0xf0000000 (stage_away). 11 GB VERIFIED 2026-11-02 04:19 (all apps, 5.9 GB available to iOS). Past 8 GB the
 * kernel needed two things: more bootstrap tables (its hardware pages are 4 KB: start.s maps the window twice, one
 * L2 page per GB each; 20 pages were 8 GB -- overlay osfmk/arm/pmap/pmap.h, 32 now, 14 GB) and a smaller compressor
 * pool for its 48 GB of address space (vm_compression_limit, given with the window below).
 */
#define MAX_MEM_SIZE        0x2C0000000ULL
static uint64_t mem_max = MAX_MEM_SIZE;     /* "oem memmax MB" lowers it for a session (before "oem ramdisk") */
/*
 * A root image too big for the payload area is placed here, at a fixed
 * offset inside the kernel's memory window, once; it then survives any
 * number of kernel runs (nothing writes to it: the root is read-only).
 */
/*
 * (2026-12-03, the owner: "can the loader take 127 MiB?") 192 MB in, was 128: the payload's small root goes between
 * the kernel's end (~72 MB in) and here -- 58 MB of room before, a 51 MB root with the package manager's prefix
 * barely in; ~120 MB now, as much as a 127 MiB download can bring with a kernel. (The room the root leaves is the
 * kernel's static region all the same: kept small, not 256.)
 */
#define RESIDENT_RD_OFFSET  0x0C000000ULL
#define RESIDENT_RD_RESERVE 0x30000000ULL         /* RAM that must remain for the kernel itself */
#define PAGE_SIZE_MAX       0x4000ULL

#define LOG_PARTITION       u"logdump"
#define CHECKPOINT_SELFTEST 999
#define PANIC_LOG_SIZE      0x80000u
#define NVRAM_BANK_SIZE     0x2000u
#define PANIC_LOG_BASE      (payload_at + PAYLOAD_MAX_SIZE - 0x100000ULL)
#define PAYLOAD_MAX_SIZE    payload_max           /* RAM reserved for the payload in the UEFI memory map */
#define PAYLOAD_BIG_SIZE    0x08000000ULL         /* (12-03) asked of the firmware first: downloads of 127 MiB */
#define PAYLOAD_SMALL_SIZE  0x04000000ULL         /* the old 64 MB: where the boot image put it, or no 128 MB free */
static uint64_t payload_max = PAYLOAD_SMALL_SIZE;
/*
 * Where payloads are read from and the host's downloads go: at first where the boot image put the loader's own
 * payload (PAYLOAD_BASE), then -- taking commands over USB -- 64 MB the firmware gives below 0xc0000000
 * (stage_away). On the K40 0xf0000000 lies in the one free block of 11 GB from 0xc0000000, which the kernel could
 * only have from 0xf4000000 on while the payload stayed there.
 */
static uint64_t payload_at = PAYLOAD_BASE;

/* ------------------------------------------------------------------------ */
/* XNU structures (pexpert/pexpert/arm64/boot.h, mach-o/loader.h)           */

struct boot_video {
	uint64_t v_baseAddr, v_display, v_rowBytes, v_width, v_height, v_depth;
};

#define BOOT_LINE_LENGTH 608
/* all of the kernel's arguments, of which boot_args holds BOOT_LINE_LENGTH - 1 (the rest: /chosen "alioth-boot-args") */
#define KERNEL_LINE_LENGTH 1024
static char kernel_line[KERNEL_LINE_LENGTH];

struct boot_args {
	uint16_t revision;
	uint16_t version;
	uint64_t virtBase;
	uint64_t physBase;
	uint64_t memSize;
	uint64_t topOfKernelData;
	struct boot_video video;
	uint32_t machineType;
	uint64_t deviceTreeP;
	uint32_t deviceTreeLength;
	char commandLine[BOOT_LINE_LENGTH];
	uint64_t bootFlags;
	uint64_t memSizeActual;
};

#define MH_MAGIC_64      0xFEEDFACFu
#define LC_SEGMENT_64    0x19
#define LC_UNIXTHREAD    0x5

struct mach_header_64 { uint32_t magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved; };
struct load_command { uint32_t cmd, cmdsize; };
struct segment_command_64 {
	uint32_t cmd, cmdsize; char segname[16];
	uint64_t vmaddr, vmsize, fileoff, filesize;
	uint32_t maxprot, initprot, nsects, flags;
};

/* ------------------------------------------------------------------------ */
/* Globals and small helpers                                                */

static efi_system_table *ST;
static efi_boot_services *BS;
static efi_handle IMAGE;

static char log_buf[32768];
static uint32_t log_len;

void *
memset(void *dst, int c, size_t n)
{
	uint8_t *d = dst;
	while (n--) {
		*d++ = (uint8_t)c;
	}
	return dst;
}

int
memcmp(const void *a, const void *b, size_t n)
{
	const uint8_t *x = a, *y = b;

	for (; n > 0; n--, x++, y++) {
		if (*x != *y) {
			return *x < *y ? -1 : 1;
		}
	}
	return 0;
}

void *
memcpy(void *dst, const void *src, size_t n)
{
	uint8_t *d = dst;
	const uint8_t *s = src;

	/*
	 * Word at a time when possible: USB transfer buffers are uncached, where
	 * a byte loop costs one bus access per byte (6 MB/s instead of 30+).
	 */
	if ((((uintptr_t)d | (uintptr_t)s) & 7) == 0) {
		uint64_t *dw = (uint64_t *)d;
		const uint64_t *sw = (const uint64_t *)s;

		for (; n >= 32; n -= 32, dw += 4, sw += 4) {
			uint64_t a = sw[0], b = sw[1], c = sw[2], e = sw[3];
			dw[0] = a;
			dw[1] = b;
			dw[2] = c;
			dw[3] = e;
		}
		for (; n >= 8; n -= 8) {
			*dw++ = *sw++;
		}
		d = (uint8_t *)dw;
		s = (const uint8_t *)sw;
	}
	while (n--) {
		*d++ = *s++;
	}
	return dst;
}

static size_t
str_len(const char *s)
{
	size_t n = 0;
	while (s[n]) {
		n++;
	}
	return n;
}

static int
str_eq(const char *a, const char *b)
{
	while (*a && *a == *b) {
		a++, b++;
	}
	return *a == *b;
}

/*
 * Set once the loader takes commands over USB: its log travels that way, and
 * the screen is left to the kernel (and to "oem screenshot").
 */
static int screen_quiet;

/*
 * What the loader is doing, on the screen as well as in the log, while no kernel runs (then the screen is the
 * kernel's): commands, uploads, the cable, the run's start and end -- for whoever looks at the phone.
 */
#define SAY(...) do { \
	int quiet_ = screen_quiet; \
	if (running_live == NULL) { \
		screen_quiet = 0; \
	} \
	print(__VA_ARGS__); \
	screen_quiet = quiet_; \
} while (0)

static void
put_char(char c)
{
	char16 w[3] = { 0, 0, 0 };

	if (log_len < sizeof(log_buf) - 1) {
		log_buf[log_len++] = c;
	}
	if (ST->con_out != NULL && !screen_quiet) {
		if (c == '\n') {
			w[0] = '\r', w[1] = '\n';
		} else {
			w[0] = (char16)c;
		}
		ST->con_out->output_string(ST->con_out, w);
	}
}

/* printf subset: %s %x %d (64-bit values), %% */
static void
print(const char *fmt, ...)
{
	__builtin_va_list ap;
	__builtin_va_start(ap, fmt);
	for (; *fmt; fmt++) {
		if (*fmt != '%') {
			put_char(*fmt);
			continue;
		}
		fmt++;
		if (*fmt == 's') {
			const char *s = __builtin_va_arg(ap, const char *);
			while (*s) {
				put_char(*s++);
			}
		} else if (*fmt == 'x' || *fmt == 'd') {
			uint64_t v = __builtin_va_arg(ap, uint64_t);
			unsigned base = (*fmt == 'x') ? 16 : 10;
			char tmp[24];
			int i = 0;
			do {
				tmp[i++] = "0123456789abcdef"[v % base];
				v /= base;
			} while (v);
			while (i) {
				put_char(tmp[--i]);
			}
		} else {
			put_char(*fmt);
		}
	}
	__builtin_va_end(ap);
}

#define READ_SYSREG(name) ({ uint64_t _v; __asm__ volatile ("mrs %0, " #name : "=r" (_v)); _v; })

/*
 * Write back and drop cached copies of a range. Required for memory the
 * kernel will touch with the MMU (and so the data cache) off: its early code
 * builds page tables that way, and a stale cached copy of those pages would
 * be what the table walker sees once caches are turned on again.
 */
static void
flush_dcache(uint64_t start, uint64_t end)
{
	uint64_t line = 4ULL << ((READ_SYSREG(CTR_EL0) >> 16) & 0xF);
	for (uint64_t p = start & ~(line - 1); p < end; p += line) {
		__asm__ volatile ("dc civac, %0" : : "r" (p));
	}
	__asm__ volatile ("dsb sy");
}

static void
clean_dcache(uint64_t start, uint64_t end)
{
	uint64_t line = 4ULL << ((READ_SYSREG(CTR_EL0) >> 16) & 0xF);
	for (uint64_t p = start & ~(line - 1); p < end; p += line) {
		__asm__ volatile ("dc cvac, %0" : : "r" (p));
	}
	__asm__ volatile ("dsb sy");
}

/* ------------------------------------------------------------------------ */
/* Log persistence: raw write to a GPT partition (phone only)               */

static efi_block_io *
find_log_partition(void)
{
	static const efi_guid part_guid = EFI_PARTITION_INFO_GUID;
	static const efi_guid blk_guid = EFI_BLOCK_IO_GUID;
	static const char16 want[] = LOG_PARTITION;
	efi_handle *handles;
	uint64_t count;

	if (EFI_ERROR(BS->locate_handle_buffer(ByProtocol, &part_guid, NULL, &count, &handles))) {
		return NULL;
	}
	for (uint64_t i = 0; i < count; i++) {
		efi_partition_info *info;
		efi_block_io *bio;
		int match = 1;

		if (EFI_ERROR(BS->handle_protocol(handles[i], &part_guid, (void **)&info)) || info->type != 2) {
			continue;
		}
		for (unsigned k = 0; k < sizeof(want) / sizeof(want[0]); k++) {
			if (info->name[k] != want[k]) {
				match = 0;
				break;
			}
		}
		if (match && !EFI_ERROR(BS->handle_protocol(handles[i], &blk_guid, (void **)&bio))) {
			return bio;
		}
	}
	return NULL;
}

/*
 * The "staged" buffer holds the loader log followed by the kernel log of the
 * last run. It is what gets written to the log partition and what the host
 * fetches over USB (fastboot get_staged).
 */
static char out_buf[2 * 1024 * 1024];
/* the storage's reads for the kernel land here (block_poll); also where the log is read back */
#define BLOCK_BUFFER_SIZE  (4u << 20)
static uint8_t block_buffer[BLOCK_BUFFER_SIZE] __attribute__((aligned(0x2000)));
static const char *staged_data = out_buf;   /* what "upload" sends: normally the log in out_buf */
static uint64_t staged_len;
static uint64_t completed_log_len;

static void
compose_logs(const char *klog, uint64_t klog_len)
{
	static const char sep[] = "\n== KERNEL LOG ==\n", end[] = "\n== END OF LOG ==\n";
	uint64_t n = log_len;

	staged_data = out_buf;
	memset(out_buf, 0, sizeof(out_buf));
	memcpy(out_buf, log_buf, log_len);
	if (klog != NULL) {
		if (klog_len > sizeof(out_buf) - n - 8192) {
			klog_len = sizeof(out_buf) - n - 8192;
		}
		memcpy(out_buf + n, sep, sizeof(sep) - 1);
		n += sizeof(sep) - 1;
		memcpy(out_buf + n, klog, klog_len);
		n += klog_len;
		memcpy(out_buf + n, end, sizeof(end) - 1);
		n += sizeof(end) - 1;
	}
	staged_len = n;
	completed_log_len = klog != NULL ? n : 0;
}

static int hc_list_is_uefis(void);
static int hc_log_skips;                /* logs not written this run (said twice at most) */
static void hc_print_state(const char *when);
static void hc_take_back(const char *when);

static void
write_logs(const char *klog, uint64_t klog_len)
{
	/* The UMI bring-up keeps logs in RAM/USB; no raw partition writes. */
#ifdef LOADER_UMI
	efi_block_io *bio = NULL;
#else
	efi_block_io *bio = find_log_partition();
#endif

	compose_logs(klog, klog_len);
	if (bio == NULL) {
		/* No log partition (QEMU): echo the returned kernel log on the console instead. */
		if (klog != NULL) {
			print("\n== KERNEL LOG ==\n");
			for (uint64_t i = 0; i < klog_len; i++) {
				put_char(klog[i]);
			}
			print("\n== END OF LOG ==\n");
		}
		return;
	}
	uint64_t bs = bio->media->block_size;
	uint64_t len = (staged_len + 1 + bs - 1) / bs * bs;
	efi_status ws, rs = 0;
	int same = 0;

	/* only through UEFI's own transfer list (see hc_take_back) */
	if (!hc_list_is_uefis()) {
		if (hc_log_skips++ < 2) {
			hc_print_state("log not written");
			print("log: NOT WRITTEN to logdump: UEFI's transfer list is not the one in the controller\n");
		}
		compose_logs(klog, klog_len);
		return;
	}
	ws = bio->write_blocks(bio, bio->media->media_id, 0, len, out_buf);

	if (!EFI_ERROR(ws)) {
		bio->flush_blocks(bio);
		/*
		 * And read back: that the log is in the partition is what a run of the kernel's own UFS
		 * driver must leave possible (the controller is shared with this one). The line goes into
		 * the copy the host fetches over USB, not into the partition, which already has the rest.
		 */
		if (len <= sizeof(block_buffer)) {
			rs = bio->read_blocks(bio, bio->media->media_id, 0, len, block_buffer);
			same = !EFI_ERROR(rs) && memcmp(block_buffer, out_buf, len) == 0;
		}
	}
	print("log: %d bytes written to logdump (%x), read back %s (%x)\n", len, ws,
	    EFI_ERROR(ws) ? "not tried" : same ? "the same" : "DIFFERENT", rs);
	compose_logs(klog, klog_len);
}

static void
flush_log(void)
{
	write_logs(NULL, 0);
}

/* ------------------------------------------------------------------------ */
/* Apple device tree writer                                                 */
/*                                                                          */
/* node := u32 nProperties, u32 nChildren, props[], children[]              */
/* prop := char name[32], u32 length, value padded to 4 bytes               */

struct dt_writer {
	uint8_t *base, *cur;
	uint32_t *counts[16]; /* [depth] -> {nProperties, nChildren} of the open node */
	int depth;
};

static void
dt_prop(struct dt_writer *w, const char *name, const void *data, uint32_t len)
{
	memset(w->cur, 0, 32);
	memcpy(w->cur, name, str_len(name));
	*(uint32_t *)(w->cur + 32) = len;
	memset(w->cur + 36, 0, (len + 3) & ~3u);
	memcpy(w->cur + 36, data, len);
	w->cur += 36 + ((len + 3) & ~3u);
	w->counts[w->depth - 1][0]++;
}

static void
dt_prop_str(struct dt_writer *w, const char *name, const char *value)
{
	dt_prop(w, name, value, (uint32_t)str_len(value) + 1);
}

static void
dt_prop_u32(struct dt_writer *w, const char *name, uint32_t value)
{
	dt_prop(w, name, &value, sizeof(value));
}

static void
dt_prop_u64(struct dt_writer *w, const char *name, uint64_t value)
{
	dt_prop(w, name, &value, sizeof(value));
}

/* Seconds since 1970 by the firmware's real-time clock, or 0 when it has none or it is not set. */
static uint64_t
firmware_epoch(void)
{
	static const uint16_t before_month[12] = { 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
	struct efi_time t;
	uint64_t days;

	if (ST->rt == NULL || ST->rt->get_time == NULL || EFI_ERROR(ST->rt->get_time(&t, NULL)) ||
	    t.year < 2024 || t.year > 2099 || t.month < 1 || t.month > 12) {
		return 0;
	}
	days = (uint64_t)(t.year - 1970) * 365 + (t.year - 1969) / 4 + before_month[t.month - 1] + (t.day - 1);
	if (t.month > 2 && t.year % 4 == 0) {
		days++;
	}
	uint64_t secs = days * 86400 + (uint64_t)t.hour * 3600 + (uint64_t)t.minute * 60 + t.second;
	if (t.timezone != 0x7FF) {
		secs += (int64_t)t.timezone * 60;       /* local time = UTC - timezone */
	}
	return secs;
}

/* A string in a field of fixed size, the rest zeros. */
static void
dt_prop_padded(struct dt_writer *w, const char *name, const char *value, uint32_t size)
{
	uint8_t field[64];

	memset(field, 0, sizeof(field));
	memcpy(field, value, str_len(value));
	dt_prop(w, name, field, size);
}

/*
 * Properties copied from the iPhone's device tree (identity.h), but one: the iPhone X's display is a
 * wide-gamut one ("artwork-display-gamut" P3), and with it iOS takes the screen for one that shows
 * extended colour (MobileGestalt's HasExtendedColorDisplay): WebKit then draws a page's tiles into
 * surfaces of ten bits a colour ('w30r', 'b3a8'), which neither the kernel's surfaces nor the window
 * server's renderer here do (eight bits, BGRA), and every page comes out black. Here the screen is
 * what the framebuffer is: sRGB.
 */
static int gamut_p3;    /* boot-arg gamut=p3 (a test): the iPhone's own "P3" left in place */

static void
dt_identity(struct dt_writer *w, const struct identity_prop *props, uint32_t count, const unsigned char *data)
{
	for (uint32_t i = 0; i < count; i++) {
		if (str_eq(props[i].name, "artwork-display-gamut") && !gamut_p3) {
			dt_prop(w, props[i].name, "sRGB", 5);
			continue;
		}
		dt_prop(w, props[i].name, data + props[i].offset, props[i].length);
	}
}

/* One property of those copied from the iPhone's device tree, by name. */
static void
dt_identity_one(struct dt_writer *w, const struct identity_prop *props, uint32_t count, const unsigned char *data, const char *name)
{
	for (uint32_t i = 0; i < count; i++) {
		if (str_eq(props[i].name, name)) {
			dt_prop(w, props[i].name, data + props[i].offset, props[i].length);
		}
	}
}

static void
dt_begin(struct dt_writer *w, const char *name)
{
	if (w->depth > 0) {
		w->counts[w->depth - 1][1]++;
	}
	w->counts[w->depth++] = (uint32_t *)w->cur;
	memset(w->cur, 0, 8);
	w->cur += 8;
	dt_prop_str(w, "name", name);
}

static void
dt_end(struct dt_writer *w)
{
	w->depth--;
}

/* ------------------------------------------------------------------------ */
/* Platform description                                                     */

struct platform {
	const char *name;
	uint64_t io_base, io_size;       /* one window covering the SoC peripherals */
	uint64_t gic_dist, gic_redist;   /* GICv3 */
	uint64_t uart;                   /* PL011, 0 if none */
	int psci_hvc;                    /* the firmware's power interface is called with HVC, not SMC */
	int log_other_cpu;               /* keep notes in the log partition while a kernel starts on another core */
	int cores;                       /* at most this many processor cores, numbered from 0 ... */
	int core_shift;                  /* ... in this bit of MPIDR: the phone numbers them in the second affinity field */
	uint32_t timeout_scale;          /* a kernel on several cores gets this much longer to wait for a lock, 0: as it is */
	uint32_t small_cores;            /* a bit for each of the slower cores, by number: "small-core" in the device tree */
	uint64_t fb_base;                /* the framebuffer the firmware reports (GOP): it tells this device apart */
};

static const struct platform platform_qemu_virt = {
	.name = "qemu-virt", .io_base = 0x08000000, .io_size = 0x08000000,
	.gic_dist = 0x08000000, .gic_redist = 0x080A0000, .uart = 0x09000000, .psci_hvc = 1,
	.cores = 8, .core_shift = 0,
	/*
	 * QEMU's emulated cores stop each other all the time (every flush of a page from all the
	 * TLBs is a rendezvous of all its CPU threads), and the kernel's patience with a spin lock
	 * is that of real hardware: an eighth of a second by a 24 MHz clock, a twentieth here.
	 */
	.timeout_scale = 20,
};

static const struct platform platform_redwood = {
	/* io_base must be non-zero: XNU treats a zero SoC base as "no SoC" and skips clock setup. */
	.name = "redwood", .io_base = 0x00400000, .io_size = 0x3FC00000,
	.gic_dist = 0x17A00000, .gic_redist = 0x17A60000, .uart = 0, .log_other_cpu = 1,
	.cores = 8, .core_shift = 8,
	/*
	 * Cores 0-3 are Cortex-A55s (1.8 GHz at most), 4-7 Cortex-A78s (2.4 GHz): a big one is about
	 * 2.5 times as fast. The kernel uses the small ones only when the big ones are all busy
	 * (XNU's machine_routines.c, ml_choose_slow_core_partners()).
	 */
	.small_cores = 0x0f,
	.fb_base = 0xE1000000,
};

/* UMI: GIC and MPIDR from the supplied DTB. GOP supplies the actual scanout. */
static const struct platform platform_umi = {
	.name = "umi", .io_base = 0x00400000, .io_size = 0x3FC00000,
	.gic_dist = 0x17A00000, .gic_redist = 0x17A60000,
	.cores = 8, .core_shift = 8, .small_cores = 0x0f,
	/* Continuous splash from the older UMI port; an explicit UMI build also
	 * accepts a relocated GOP buffer after checking its dimensions. */
	.fb_base = 0x9C000000,
};

/* Redmi K40 / POCO F3 (alioth, SM8250-AC kona): the UEFI's GOP is 1080 x 2400 at 0x9C000000
 * (ABL "Display Reserved" 0x9C000000 + 0x2400000), GIC and cores as on the Mi 10. */
static const struct platform platform_alioth = {
	.name = "alioth", .io_base = 0x00400000, .io_size = 0x3FC00000,
	.gic_dist = 0x17A00000, .gic_redist = 0x17A60000,
	.cores = 8, .core_shift = 8, .small_cores = 0x0f,
	.fb_base = 0x9C000000,
};

/*
 * The devices the loader knows, told apart by the framebuffer base their UEFI reports. A port to another
 * device adds its description here (common/new-device.sh writes a starting point, docs/PORTING.md says
 * where each value comes from); a display that matches none is QEMU's ramfb.
 */
static const struct platform *const platforms[] = {
	&platform_redwood,
};

/* ------------------------------------------------------------------------ */

static void
reboot(void)
{
	hc_take_back("before the reset");
	flush_log();
	ST->rt->reset_system(0 /* EfiResetCold */, 0, 0, NULL);
	for (;;) {
	}
}

/*
 * Return-from-kernel support.
 *
 * Boot services are never exited: UEFI stays resident outside XNU's memory
 * window. loader_save_ctx() records the UEFI execution environment and
 * returns 0. When the kernel is done it jumps to loader_return_stub (mapped
 * 1:1 or with the MMU off) with x0 = PA of its log, x1 = length, x2 = reason
 * (0 = orderly, 1 = early exception, then x3..x7 = ESR, ELR, FAR, LR, SP).
 * The stub switches the MMU off, reinstates the saved environment and makes
 * loader_save_ctx() return a second time, with 1.
 *
 * The EL1 physical timer (CNTP_*) is deliberately left alone: the Qualcomm
 * hypervisor traps it. The CTX_CNTP_* slots are unused.
 */
enum {
	CTX_TTBR0, CTX_TCR, CTX_MAIR, CTX_SCTLR, CTX_VBAR, CTX_CPACR, CTX_SP, CTX_SPSEL, CTX_DAIF,
	CTX_CNTV_CTL, CTX_CNTV_CVAL, CTX_CNTP_CTL, CTX_CNTP_CVAL, CTX_CNTKCTL,
	CTX_X18, CTX_X19, /* ... x30 */
	CTX_LOG_PA = CTX_X19 + 12, CTX_LOG_LEN, CTX_REASON, CTX_ESR, CTX_ELR, CTX_FAR, CTX_LR, CTX_KSP,
	CTX_TPIDR_EL1, CTX_TPIDR_EL0, CTX_TPIDRRO_EL0, CTX_SP_EL0, CTX_CONTEXTIDR, CTX_MDSCR, CTX_FPCR, CTX_FPSR,
	CTX_ICC_PMR, CTX_ICC_IGRPEN1, CTX_ICC_BPR1, CTX_COUNT
};
uint64_t loader_ctx[CTX_COUNT];
int loader_save_ctx(void);
void loader_return_stub(void);

__asm__ (
        ".text\n"
        ".balign 64\n"
        ".globl loader_save_ctx\n"
        "loader_save_ctx:\n"
        "  adrp x10, loader_ctx\n"
        "  add  x10, x10, :lo12:loader_ctx\n"
        "  mrs x9, ttbr0_el1\n   str x9, [x10, #0]\n"
        "  mrs x9, tcr_el1\n     str x9, [x10, #8]\n"
        "  mrs x9, mair_el1\n    str x9, [x10, #16]\n"
        "  mrs x9, sctlr_el1\n   str x9, [x10, #24]\n"
        "  mrs x9, vbar_el1\n    str x9, [x10, #32]\n"
        "  mrs x9, cpacr_el1\n   str x9, [x10, #40]\n"
        "  mov x9, sp\n          str x9, [x10, #48]\n"
        "  mrs x9, spsel\n       str x9, [x10, #56]\n"
        "  mrs x9, daif\n        str x9, [x10, #64]\n"
        "  mrs x9, cntv_ctl_el0\n  str x9, [x10, #72]\n"
        "  mrs x9, cntv_cval_el0\n str x9, [x10, #80]\n"
        "  mrs x9, cntkctl_el1\n   str x9, [x10, #104]\n"
        /* Qualcomm's UEFI has its own thread scheduler and keeps its current-thread
         * pointer in TPIDR_EL1; the kernel overwrites it, so it must come back intact. */
        "  mrs x9, tpidr_el1\n     str x9, [x10, #280]\n"
        "  mrs x9, tpidr_el0\n     str x9, [x10, #288]\n"
        "  mrs x9, tpidrro_el0\n   str x9, [x10, #296]\n"
        "  mrs x9, contextidr_el1\n str x9, [x10, #312]\n"
        "  mrs x9, mdscr_el1\n     str x9, [x10, #320]\n"
        "  mrs x9, s3_3_c4_c4_0\n          str x9, [x10, #328]\n"
        "  mrs x9, s3_3_c4_c4_1\n          str x9, [x10, #336]\n"
        /* GICv3 CPU interface: the kernel reprograms it for its own interrupts */
        "  mrs x9, icc_pmr_el1\n     str x9, [x10, #344]\n"
        "  mrs x9, icc_igrpen1_el1\n str x9, [x10, #352]\n"
        "  mrs x9, icc_bpr1_el1\n    str x9, [x10, #360]\n"
        "  mrs x9, spsel\n"
        "  cbz x9, 1f\n"                  /* SP_EL0 is only accessible while running on SP_EL1 */
        "  mrs x9, sp_el0\n        str x9, [x10, #304]\n"
        "1:\n"
        "  str x18, [x10, #112]\n"
        "  stp x19, x20, [x10, #120]\n"
        "  stp x21, x22, [x10, #136]\n"
        "  stp x23, x24, [x10, #152]\n"
        "  stp x25, x26, [x10, #168]\n"
        "  stp x27, x28, [x10, #184]\n"
        "  stp x29, x30, [x10, #200]\n"
        "  mov x0, #0\n"
        "  ret\n"
        ".balign 64\n"
        ".globl loader_return_stub\n"
        "loader_return_stub:\n"
        "  msr daifset, #0xf\n"
        /* PSTATE bits the kernel may have left set. PAN in particular is fatal:
         * UEFI maps its memory as EL0-accessible, so with PAN every data access
         * (including the exception handler's own stack push) faults. */
        "  .inst 0xd500409f\n"          /* msr PAN, #0 */
        "  .inst 0xd500407f\n"          /* msr UAO, #0 */
        "  mrs x9, sctlr_el1\n"
        "  bic x9, x9, #0x1\n"
        "  bic x9, x9, #0x4\n"
        "  bic x9, x9, #0x1000\n"
        "  msr sctlr_el1, x9\n"
        "  isb\n"
        "  adrp x10, loader_ctx\n"
        "  add  x10, x10, :lo12:loader_ctx\n"
        "  ldr x9, [x10, #0]\n   msr ttbr0_el1, x9\n"
        "  ldr x9, [x10, #8]\n   msr tcr_el1, x9\n"
        "  ldr x9, [x10, #16]\n  msr mair_el1, x9\n"
        "  ldr x9, [x10, #32]\n  msr vbar_el1, x9\n"
        "  ldr x9, [x10, #40]\n  msr cpacr_el1, x9\n"
        "  isb\n"
        "  tlbi vmalle1\n"
        "  dsb sy\n"
        "  ic iallu\n"
        "  isb\n"
        "  ldr x9, [x10, #24]\n  msr sctlr_el1, x9\n"
        "  isb\n"
        "  ldr x9, [x10, #56]\n"
        "  cbz x9, 1f\n"
        "  msr spsel, #1\n"
        "  ldr x9, [x10, #304]\n msr sp_el0, x9\n"
        "  b 2f\n"
        "1:\n"
        "  msr spsel, #0\n"
        "2:\n"
        "  ldr x9, [x10, #48]\n  mov sp, x9\n"
        "  ldr x9, [x10, #280]\n msr tpidr_el1, x9\n"
        "  ldr x9, [x10, #288]\n msr tpidr_el0, x9\n"
        "  ldr x9, [x10, #296]\n msr tpidrro_el0, x9\n"
        "  ldr x9, [x10, #312]\n msr contextidr_el1, x9\n"
        "  ldr x9, [x10, #320]\n msr mdscr_el1, x9\n"
        "  ldr x9, [x10, #344]\n msr icc_pmr_el1, x9\n"
        "  ldr x9, [x10, #360]\n msr icc_bpr1_el1, x9\n"
        "  ldr x9, [x10, #352]\n msr icc_igrpen1_el1, x9\n"
        "  ldr x9, [x10, #328]\n msr s3_3_c4_c4_0, x9\n"
        "  ldr x9, [x10, #336]\n msr s3_3_c4_c4_1, x9\n"
        "  ldr x9, [x10, #104]\n msr cntkctl_el1, x9\n"
        "  ldr x9, [x10, #80]\n  msr cntv_cval_el0, x9\n"
        "  ldr x9, [x10, #72]\n  msr cntv_ctl_el0, x9\n"
        "  ldr x18, [x10, #112]\n"
        "  ldp x19, x20, [x10, #120]\n"
        "  ldp x21, x22, [x10, #136]\n"
        "  ldp x23, x24, [x10, #152]\n"
        "  ldp x25, x26, [x10, #168]\n"
        "  ldp x27, x28, [x10, #184]\n"
        "  ldp x29, x30, [x10, #200]\n"
        "  stp x0, x1, [x10, #216]\n"   /* kernel log PA and length, stored with caches on */
        "  stp x2, x3, [x10, #232]\n"   /* reason, ESR */
        "  stp x4, x5, [x10, #248]\n"   /* ELR, FAR */
        "  stp x6, x7, [x10, #264]\n"   /* LR, SP */
        "  ldr x9, [x10, #64]\n  msr daif, x9\n"
        "  mov x0, #1\n"
        "  ret\n"
        );

__attribute__((noreturn)) static void
jump_to_kernel(uint64_t entry, uint64_t boot_args_pa)
{
	__asm__ volatile (
                "msr daifset, #0xf\n"
                /* Last thing before the MMU goes off: write this stack back to RAM
                 * (dirty cache lines do not survive, and we come back to this frame). */
                "mov x2, sp\n"
                "sub x2, x2, #0x400\n"
                "bic x2, x2, #63\n"
                "add x3, x2, #0x4000\n"
                "1: dc cvac, x2\n"
                "add x2, x2, #64\n"
                "cmp x2, x3\n"
                "b.lo 1b\n"
                "dsb sy\n"
                "mrs x2, sctlr_el1\n"
                "bic x2, x2, #0x1\n"    /* M: MMU off */
                "bic x2, x2, #0x4\n"    /* C: data cache off */
                "bic x2, x2, #0x1000\n" /* I: instruction cache off */
                "msr sctlr_el1, x2\n"
                "isb\n"
                "ic iallu\n"
                "dsb sy\n"
                "isb\n"
                "mov x0, %1\n"
                "br %0\n"
                : : "r" (entry), "r" (boot_args_pa) : "x0", "x2", "x3");
	__builtin_unreachable();
}

/* ------------------------------------------------------------------------ */
/* The kernel on another core.                                               */
/*                                                                          */
/* The firmware runs on core 0, one of the four small ones (Cortex-A55); the */
/* kernel uses a single core, and it had better be a big one (the A78s are   */
/* about 2.5 times as fast). With "bootcpu=N" among the kernel's arguments   */
/* the loader does not jump into the kernel itself: it has the firmware      */
/* (PSCI) start core N at other_cpu_entry, which enters the kernel exactly   */
/* as core 0 would have, and waits. UEFI stays resident and lives on core 0, */
/* so the kernel's way back is different too: other_cpu_return_stub, on core */
/* N, leaves what the kernel returned where core 0 looks for it, wakes core  */
/* 0 and switches its own core off.                                         */

#define PSCI_CPU_OFF       0x84000002u
#define PSCI_CPU_ON        0xC4000003u
#define PSCI_AFFINITY_INFO 0xC4000004u      /* (MPIDR, 0): 0 = that core is on, 1 = off, 2 = being started */
#define PSCI_NOT_SUPPORTED (-1)

/* each alone in a cache line: one core reads them with its caches off */
static struct {
	uint64_t entry, boot_args;
} other_cpu_start __attribute__((aligned(64)));
volatile uint64_t other_cpu_stage __attribute__((aligned(64)));  /* 1: that core has reached other_cpu_entry */
volatile uint64_t other_cpu_done __attribute__((aligned(64)));   /* 1: the kernel is back (other_cpu_return_stub) */
uint64_t psci_by_hvc __attribute__((aligned(64)));
void other_cpu_entry(void);
void other_cpu_return_stub(void);

__asm__ (
        ".text\n"
        ".balign 64\n"
        ".globl other_cpu_entry\n"
        "other_cpu_entry:\n"                    /* x0 = &other_cpu_start; MMU and caches are off */
        "  msr daifset, #0xf\n"
        /* until the kernel has vectors of its own, an exception must not go nowhere */
        "  adrp x9, other_cpu_vectors\n"
        "  add  x9, x9, :lo12:other_cpu_vectors\n"
        "  msr vbar_el1, x9\n"
        /* what the firmware had set up on the core the kernel used to start on, the kernel may take
         * for granted: floating point allowed (CPACR), the fixed bits of SCTLR */
        "  adrp x10, loader_ctx\n"
        "  add  x10, x10, :lo12:loader_ctx\n"
        "  ldr x9, [x10, #40]\n"
        "  msr cpacr_el1, x9\n"
        "  ldr x9, [x10, #24]\n"
        "  bic x9, x9, #0x1\n"
        "  bic x9, x9, #0x4\n"
        "  bic x9, x9, #0x1000\n"
        "  msr sctlr_el1, x9\n"
        "  isb\n"
        "  adrp x9, other_cpu_stage\n"
        "  add  x9, x9, :lo12:other_cpu_stage\n"
        "  mov x10, #1\n"
        "  str x10, [x9]\n"
        "  ldp x9, x10, [x0]\n"
        "  mov x0, x10\n"
        "  br x9\n"
        "other_cpu_fault:\n"                    /* as an early exception in the kernel: reason 1 */
        "  mrs x3, esr_el1\n"
        "  mrs x4, elr_el1\n"
        "  mrs x5, far_el1\n"
        "  mov x6, x30\n"
        "  mov x7, sp\n"
        "  mov x0, #0\n"
        "  mov x1, #0\n"
        "  mov x2, #1\n"
        "  b other_cpu_return_stub\n"
        ".balign 0x800\n"
        "other_cpu_vectors:\n"
        "  b other_cpu_fault\n  .balign 0x80\n  b other_cpu_fault\n  .balign 0x80\n"
        "  b other_cpu_fault\n  .balign 0x80\n  b other_cpu_fault\n  .balign 0x80\n"
        "  b other_cpu_fault\n  .balign 0x80\n  b other_cpu_fault\n  .balign 0x80\n"
        "  b other_cpu_fault\n  .balign 0x80\n  b other_cpu_fault\n  .balign 0x80\n"
        "  b other_cpu_fault\n  .balign 0x80\n  b other_cpu_fault\n  .balign 0x80\n"
        "  b other_cpu_fault\n  .balign 0x80\n  b other_cpu_fault\n  .balign 0x80\n"
        "  b other_cpu_fault\n  .balign 0x80\n  b other_cpu_fault\n  .balign 0x80\n"
        "  b other_cpu_fault\n  .balign 0x80\n  b other_cpu_fault\n  .balign 0x80\n"
        ".balign 64\n"
        ".globl other_cpu_return_stub\n"
        "other_cpu_return_stub:\n"              /* x0..x7 as for loader_return_stub */
        "  msr daifset, #0xf\n"
        "  .inst 0xd500409f\n"                  /* msr PAN, #0 */
        "  .inst 0xd500407f\n"                  /* msr UAO, #0 */
        "  mrs x9, sctlr_el1\n"
        "  bic x9, x9, #0x1\n"
        "  bic x9, x9, #0x4\n"
        "  bic x9, x9, #0x1000\n"
        "  msr sctlr_el1, x9\n"
        "  isb\n"
        "  adrp x10, loader_ctx\n"
        "  add  x10, x10, :lo12:loader_ctx\n"
        "  stp x0, x1, [x10, #216]\n"           /* kernel log PA and length */
        "  stp x2, x3, [x10, #232]\n"           /* reason, ESR */
        "  stp x4, x5, [x10, #248]\n"           /* ELR, FAR */
        "  stp x6, x7, [x10, #264]\n"           /* LR, SP */
        "  adrp x10, other_cpu_done\n"
        "  add  x10, x10, :lo12:other_cpu_done\n"
        "  mov x9, #1\n"
        "  str x9, [x10]\n"
        "  dsb sy\n"
        "  sev\n"
        "  adrp x10, psci_by_hvc\n"
        "  add  x10, x10, :lo12:psci_by_hvc\n"
        "  ldr x9, [x10]\n"
        "  mov x0, #0x0002\n"                   /* PSCI CPU_OFF: does not return */
        "  movk x0, #0x8400, lsl #16\n"
        "  cbnz x9, 2f\n"
        "  smc #0\n"
        "1: wfi\n"
        "  b 1b\n"
        "2: hvc #0\n"
        "  b 1b\n"
        );

static uint64_t smc_call(uint64_t id, uint64_t a1, uint64_t a2, uint64_t *r1, uint64_t *r2);
static uint64_t smc_x3;
static const struct platform *PLAT;
static void clean_dcache(uint64_t start, uint64_t end);
static void flush_dcache(uint64_t start, uint64_t end);

/* What the kernel shows a watching loader (struct loader_live in XNU's loader_return.c). */
struct kernel_live {
	uint64_t magic;                 /* "XNULIVE!" */
	uint64_t heartbeat;             /* goes up every 10 seconds while the kernel is alive */
	uint64_t log, log_len, log_ring_at, log_wrapped;        /* the kernel's virtual addresses: add the slide */
	uint64_t log_head, log_ring;    /* the log: this much from the start of the boot, then a ring this big */
	uint64_t recording;             /* (a virtual address too) { physical address, bytes } of a screen recording */
	uint64_t stop;                  /* ours to write: the host wants the run to end ("oem stop") */
	uint64_t magic2;                /* "XNULIVE2": the kernel is new enough to have what follows */
	uint64_t sound;                 /* (a virtual address too) the same for a recording of the sound */
};

/*
 * Battery state shared with XNU.  Qualcomm's charger firmware remains a UEFI
 * boot-service client on core 0 while XNU runs on another core.  The loader is
 * therefore the one safe place to call it; XNU only reads this cache.
 */
#define LOADER_BATTERY_MAGIC            0x2154544142574452ULL /* "RDWBATT!" */
#define LOADER_BATTERY_VERSION          1
#define LOADER_BATTERY_VALID            (1u << 0)
#define LOADER_BATTERY_PRESENT          (1u << 1)
#define LOADER_BATTERY_CHARGER_PRESENT  (1u << 2)
#define LOADER_BATTERY_VOLTAGE_VALID    (1u << 3)
#define LOADER_BATTERY_CHARGING         (1u << 4)
#define LOADER_BATTERY_SOC_ESTIMATED    (1u << 5)

struct loader_battery {
	uint64_t magic;
	uint32_t version, size;
	volatile uint32_t sequence;
	uint32_t flags;
	int32_t soc_percent;
	int32_t voltage_mv;
	int32_t current_ma;
	int32_t temperature_c;
	uint32_t charger_action;
	uint32_t polls;
	uint32_t failures;
	uint32_t reserved;
};

/*
 * Layout returned by QcomChargerDxeLA's GetChargingAction, word offsets confirmed by dumping the
 * raw buffer on this phone: [2] state of charge, [3] charge current (signed mA), [4] battery
 * voltage (mV), [5] temperature (C). `rest` is oversized on purpose so a firmware that writes
 * more than the fields we name cannot smash the stack.
 */
struct qcom_battery_status {
	uint32_t status0, status1;
	int32_t state_of_charge;
	int32_t charge_current_ma;
	int32_t battery_voltage_mv;
	int32_t battery_temperature_c;
	uint32_t rest[26];
};

static struct loader_battery charger_shared __attribute__((aligned(0x2000))) = {
	.magic = LOADER_BATTERY_MAGIC,
	.version = LOADER_BATTERY_VERSION,
	.size = sizeof(struct loader_battery),
	.soc_percent = -1,
	.voltage_mv = -1,
	.current_ma = 0,
	.temperature_c = -273,
	.charger_action = 0xffffffffu,
};
static efi_charger_ex *CHARGER_EX;
static efi_qcom_charger *QCOM_CHARGER;
static int charger_enabled;

/* The screen recording the last kernel left in memory, if it made one ("oem recording" stages it). */
static const char *recording_data;
static uint64_t recording_len;
/* ... and the recording of the sound ("oem sound"). */
static const char *sound_data;
static uint64_t sound_len;
#define KERNEL_LIVE_MAGIC2      0x324556494c554e58ULL
#define KERNEL_LIVE_MAGIC       0x214556494c554e58ULL
#define OTHER_CPU_NOT_STARTED   1000    /* run_on_other_cpu(): the firmware said yes but the core never arrived */
#define OTHER_CPU_HUNG          1001    /* ... the kernel stopped giving signs of life */
#define START_SECONDS           5
#define SILENCE_SECONDS         50
#define NOTE_SECONDS            24      /* how long the kernel's progress is written down as it happens */

static void wdt_pet(void);
static int wdt_armed;

/*
 * While a kernel runs on another core and this one watches it: where it shows its signs of life,
 * for the commands that the host sends meanwhile (usb_poll_command).
 */
static const struct kernel_live *running_live;
static uint64_t running_slide;
static uint64_t run_started, run_budget;    /* (counter ticks, seconds) of the run under way: see kernel_outlives_loader() */
/*
 * The kernel's heartbeat as last seen, and when it last moved (counter): told to the host with "getvar result" during
 * a run. The 11 GB run of 2026-11-01 20:08 left the USB at 50 s -- the silence that counts as hung -- and reset the
 * phone 40 s later with nothing fetched: the kernel had most likely stopped in its first seconds.
 */
static uint64_t run_beat, run_beat_at;
static void usb_poll_command(void);
#if defined(LOADER_ALIOTH)
static void alioth_usb_note(void);
static void alioth_usb_take_back(void);
/* (the loader's own link, "oem usb-own", defined with the USB link below: run_kernel() may lend it too) */
struct dwc3;
int dwc3_stop(struct dwc3 *dev);
static int usb_own;
static struct dwc3 *usb_dwc;
static int usb_own_powered(void);
static void usb_own_say_regs(const char *when);
#endif
/* (the USB link's state, defined with it below: run_kernel() may lend the controller to the kernel) */
static usb_device_protocol *USB;
static int usb_connected;
static int usb_rx_queued;
static int usb_lent;            /* this run has the controller (usb=2 with the kernel on another core): no USB until it is back */
/*
 * (counter) When the host last got a command through. A cable moved during a run is not heard of by the firmware's
 * USB driver, nor by its charger driver (their cable detection waits on timer interrupts, and this core has none
 * during a run): after it the PC saw the loader come and go every 7 s or so, for good, until the cable was moved
 * again with no kernel running (2026-11-01 18:58-19:16). A host that had been asking and then got nothing through
 * is how it shows (usb_host_gone).
 */
static uint64_t usb_last_command_at;
static int usb_lost_in_run;     /* the PC lost this link during the last run: the screen asks for the cable */

static uint64_t
seconds_since(uint64_t then)
{
	return (READ_SYSREG(CNTVCT_EL0) - then) / READ_SYSREG(CNTFRQ_EL0);
}

/*
 * The screen of a loader nobody talks to, on an OLED (the owner, 2026-11-09: burn-in): its text stays where it is
 * for as long as the loader waits -- between test runs, ten minutes and more. From two minutes without a command, each
 * minute's idle line is drawn alone on a cleared screen, in dark grey, a few rows further down each time; what is said
 * next is in light grey again, below it. (The kernel leaves the panel dim on its way back: alioth_display_quiesce.)
 */
static int screen_dimmed;

static void
screen_idle_begin(void)
{
	static unsigned minute;

	if (ST->con_out == NULL || ST->con_out->clear_screen == NULL || seconds_since(usb_last_command_at) < 120) {
		return;
	}
	(void)ST->con_out->clear_screen(ST->con_out);
	(void)ST->con_out->set_cursor_position(ST->con_out, 0, 2 + (minute++ * 7) % 40);
	(void)ST->con_out->set_attribute(ST->con_out, EFI_DARKGRAY);
	screen_dimmed = 1;
}

static void
screen_idle_end(void)
{
	if (screen_dimmed) {
		(void)ST->con_out->set_attribute(ST->con_out, EFI_LIGHTGRAY);
		screen_dimmed = 0;
	}
}

#if defined(LOADER_ALIOTH)
/*
 * The panel's brightness from the loader itself: the firmware leaves this OLED bright, and the loader's screen is
 * the first thing on it (the owner, 2026-11-09). One DCS write on DSI0 made as bsd/dev/alioth_dsi.c's
 * alioth_dsi_dcs_write makes it -- the packet through the test pattern generator's FIFO, the command DMA triggered by
 * software, its done bit waited for, the registers put back as found -- and only on a running command-mode DSI 2.x
 * controller (the firmware's: the display engine's registers are mapped for the loader, oem screenshot reads them).
 * 0 when the controller said done.
 */
#define LDSI0                   0x0ae94000UL
#define LDSI_HW_VERSION         0x000
#define LDSI_CTRL               0x004   /* bit0 ENABLE, bit2 CMD_MODE_EN */
#define LDSI_STATUS             0x008   /* bit1 CMD_MODE_DMA_BUSY, bit2 CMD_MODE_MDP_BUSY */
#define LDSI_CMD_DMA_CTRL       0x03c   /* 31 BROADCAST_EN, 30 MASTER, 28 EMBEDDED, 26 LOW_POWER */
#define LDSI_DMA_CMD_LENGTH     0x04c
#define LDSI_TRIG_CTRL          0x084   /* [3:0] DMA trigger, 4 = software */
#define LDSI_CMD_DMA_SW_TRIGGER 0x090
#define LDSI_INT_CTRL           0x110   /* even bits status (write 1 clears), odd bits enables */
#define LDSI_TPG_CTRL           0x15c
#define LDSI_TPG_CMD_DMA_INIT   0x17c   /* the FIFO port */
#define LDSI_TPG_DMA_FIFO_RESET 0x1ec

static inline uint32_t ldsi_rd(uint32_t off) { return *(volatile uint32_t *)(uintptr_t)(LDSI0 + off); }
static inline void ldsi_wr(uint32_t off, uint32_t v) { *(volatile uint32_t *)(uintptr_t)(LDSI0 + off) = v; }

static int
panel_dcs_write(const uint8_t *buf, uint32_t len)
{
	uint32_t words[2 + 60 / 4], n = 0, i, ver = ldsi_rd(LDSI_HW_VERSION), ctrl = ldsi_rd(LDSI_CTRL);

	if ((ver >> 28) != 2 || (ctrl & 0x5u) != 0x5u || len == 0 || len > 60) {
		return -1;
	}
	uint8_t dt = len == 1 ? 0x05 : len == 2 ? 0x15 : 0x39;
	if (dt != 0x39) {
		words[n++] = 1u << 31 | (uint32_t)dt << 16 | (len >= 2 ? (uint32_t)buf[1] << 8 : 0u) | buf[0];
	} else {
		words[n++] = 1u << 31 | 1u << 30 | (uint32_t)dt << 16 | len;
		for (i = 0; i < len; i += 4) {
			uint32_t w = 0;

			for (uint32_t b = 0; b < 4 && i + b < len; b++) {
				w |= (uint32_t)buf[i + b] << (8 * b);
			}
			words[n++] = w;
		}
	}
	uint32_t bytes = n * 4;
	if (n & 1u) {
		words[n++] = 0;         /* the FIFO takes an even number of words */
	}
	for (i = 0; i < 250 && (ldsi_rd(LDSI_STATUS) & 2u); i++) {
		BS->stall(20);
	}
	if (ldsi_rd(LDSI_STATUS) & 2u) {
		return -2;              /* someone else's command never finished: not touched */
	}
	for (i = 0; i < 1000 && (ldsi_rd(LDSI_STATUS) & 4u); i++) {
		BS->stall(20);          /* between frames */
	}
	uint32_t tpg = ldsi_rd(LDSI_TPG_CTRL), dma = ldsi_rd(LDSI_CMD_DMA_CTRL), trig = ldsi_rd(LDSI_TRIG_CTRL);
	int done = 0;

	if ((trig & 0xfu) != 4u) {
		ldsi_wr(LDSI_TRIG_CTRL, (trig & ~0xfu) | 4u);
	}
	ldsi_wr(LDSI_INT_CTRL, (ldsi_rd(LDSI_INT_CTRL) & 0xaaaaaaaau) | 1u);
	ldsi_wr(LDSI_TPG_CTRL, 3u << 16 | 1u << 2 | 1u << 1);
	for (uint32_t w = 0; w < n; w++) {
		ldsi_wr(LDSI_TPG_CMD_DMA_INIT, words[w]);
	}
	ldsi_wr(LDSI_CMD_DMA_CTRL, (dma & ~(1u << 31 | 1u << 30 | 1u << 26)) | 1u << 28 | 1u << 26);
	ldsi_wr(LDSI_DMA_CMD_LENGTH, bytes);
	__asm__ volatile("dsb sy" ::: "memory");
	ldsi_wr(LDSI_CMD_DMA_SW_TRIGGER, 1);
	__asm__ volatile("dsb sy" ::: "memory");
	for (i = 0; i < 1250 && !done; i++) {          /* 25 ms */
		done = (ldsi_rd(LDSI_INT_CTRL) & 1u) != 0;
		if (!done) {
			BS->stall(20);
		}
	}
	ldsi_wr(LDSI_INT_CTRL, (ldsi_rd(LDSI_INT_CTRL) & 0xaaaaaaaau) | 1u);
	ldsi_wr(LDSI_TPG_CTRL, 0);
	ldsi_wr(LDSI_TPG_DMA_FIFO_RESET, 1);
	__asm__ volatile("dsb sy" ::: "memory");
	BS->stall(1);
	ldsi_wr(LDSI_TPG_DMA_FIFO_RESET, 0);
	ldsi_wr(LDSI_TPG_CTRL, tpg);
	ldsi_wr(LDSI_CMD_DMA_CTRL, dma);
	if ((trig & 0xfu) != 4u) {
		ldsi_wr(LDSI_TRIG_CTRL, trig);
	}
	__asm__ volatile("dsb sy" ::: "memory");
	return done ? 0 : -3;
}

/*
 * DBV 175 (DCS 0x51, two bytes high first), where the kernel leaves it on its way back too. iOS itself starts dimmer
 * (78, the kernel's ALIOTH_BL_INIT); the loader's screen at 78 was too dark to read, the owner said (2026-11-15).
 */
static void
panel_dim_for_loader(void)
{
	static const uint8_t bctrl[2] = { 0x53, 0x20 }, dim[3] = { 0x51, 0x00, 0xaf };
	int rc = panel_dcs_write(bctrl, 2);

	if (rc == 0) {
		rc = panel_dcs_write(dim, 3);
	}
	print(rc == 0 ? "display: the panel dimmed to DBV 175 for the loader's screen\n" :
	    "display: the panel's brightness left as the firmware set it (DSI0 said -%d)\n", (uint64_t)(-rc));
}
#endif

/* Reverse a stretch of memory in place. */
static void
reverse(char *p, uint64_t n)
{
	for (uint64_t i = 0; i < n / 2; i++) {
		char c = p[i];

		p[i] = p[n - 1 - i];
		p[n - 1 - i] = c;
	}
}

/*
 * Whether what the kernel shows a watching loader can be read yet. Its pointers are the kernel's own virtual addresses
 * only once it has relocated itself (arm_slide_rebase_and_sign_image, the first thing arm_init does); before that
 * they are the image's fixup chains. A kernel with a 10.2 GB window stopped before that (2026-11-02 04:04) and this
 * core, reading its log for the host, took a fault at 0x10f0000590 (a chain's 0x590 plus the slide) -- the loader
 * went down with it. So: every pointer inside the kernel's window, the log's sizes sane.
 */
static uint64_t win_base, win_size;

static int
live_ptr_ok(uint64_t va, uint64_t slide)
{
	uint64_t pa = va + slide;

	return pa >= win_base && pa < win_base + win_size;
}

static int
live_ok(const struct kernel_live *live, uint64_t slide)
{
	return live != NULL && live_ptr_ok(live->log, slide) && live_ptr_ok(live->log_len, slide) &&
	       live_ptr_ok(live->log_ring_at, slide) && live_ptr_ok(live->log_wrapped, slide) &&
	       live->log_head + live->log_ring <= (64u << 20) && live_ptr_ok(live->log + live->log_head + live->log_ring - 1, slide);
}

/*
 * The log of a kernel that did not come back to hand it over: put its two parts in order
 * (the ring's oldest character first) and say where it is and how long.
 */
static void
log_of_hung_kernel(const struct kernel_live *live, uint64_t slide)
{
	char *log = (char *)(live->log + slide);
	uint32_t len, ring_at;

	loader_ctx[CTX_LOG_PA] = loader_ctx[CTX_LOG_LEN] = 0;
	if (!live_ok(live, slide)) {
		print("the kernel's log cannot be read: it had not relocated itself yet (log %x, its length at %x)\n",
		    live->log, live->log_len);
		return;
	}
	len = *(volatile uint32_t *)(live->log_len + slide);
	ring_at = *(volatile uint32_t *)(live->log_ring_at + slide);
	if (*(volatile uint8_t *)(live->log_wrapped + slide) && ring_at < live->log_ring) {
		/* rotate the ring left by ring_at: three reversals */
		reverse(log + live->log_head, ring_at);
		reverse(log + live->log_head + ring_at, live->log_ring - ring_at);
		reverse(log + live->log_head, live->log_ring);
		len = (uint32_t)(live->log_head + live->log_ring);
	}
	if (len <= live->log_head + live->log_ring) {
		loader_ctx[CTX_LOG_PA] = (uint64_t)(uintptr_t)log;
		loader_ctx[CTX_LOG_LEN] = len;
	}
}

/*
 * The log of a kernel that is alive and is merely being asked how it is doing ("oem log" during
 * a run): a copy in the right order after the loader's own log, with nothing moved under the
 * kernel's feet.
 */
static void
compose_live_log(const struct kernel_live *live, uint64_t slide)
{
	static const char sep[] = "\n== KERNEL LOG (the kernel is still running) ==\n";
	static const char early[] = "\n== NO KERNEL LOG: the kernel has not relocated itself yet (it stopped before arm_init?) ==\n";
	const char *log;
	uint32_t len, ring_at;
	int wrapped;
	uint64_t n, room = sizeof(out_buf) - 8192;

	compose_logs(NULL, 0);
	n = staged_len;
	if (!live_ok(live, slide)) {
		memcpy(out_buf + n, early, sizeof(early) - 1);
		staged_len = n + sizeof(early) - 1;
		return;
	}
	log = (const char *)(live->log + slide);
	len = *(volatile uint32_t *)(live->log_len + slide);
	ring_at = *(volatile uint32_t *)(live->log_ring_at + slide);
	wrapped = *(volatile uint8_t *)(live->log_wrapped + slide);
#define PUT(from, size) do { \
	uint64_t take = (size); \
	if (n + take > room) { \
	        take = room - n; \
	} \
	memcpy(out_buf + n, (from), take); \
	n += take; \
} while (0)
	PUT(sep, sizeof(sep) - 1);
	if (!wrapped || ring_at >= live->log_ring) {
		PUT(log, len <= live->log_head + live->log_ring ? len : live->log_head + live->log_ring);
	} else {
		PUT(log, live->log_head);
		PUT(log + live->log_head + ring_at, live->log_ring - ring_at);
		PUT(log + live->log_head, ring_at);
	}
#undef PUT
	staged_len = n;
}

static void print(const char *fmt, ...);
static void flush_log(void);
static void put_char(char c);

/* A voltage-only fallback is deliberately conservative; the real QG SOC wins whenever available. */
static int
soc_from_voltage(uint32_t mv)
{
	if (mv <= 3300) return 0;
	if (mv < 3700) return (int)((mv - 3300) * 10 / 400);
	if (mv < 3900) return 10 + (int)((mv - 3700) * 40 / 200);
	if (mv < 4200) return 50 + (int)((mv - 3900) * 40 / 300);
	if (mv < 4400) return 90 + (int)((mv - 4200) * 10 / 200);
	return 100;
}

/* Read-only status query.  No TakeAction call and no charger-limit writes are made here. */
static void
charger_poll(void)
{
	struct qcom_battery_status status;
	uint32_t action = 0xffffffffu, flags = 0, voltage = 0;
	uint8_t present = 0, plugged = 0;
	efi_status s;
	int have_soc = 0, have_voltage = 0;

	if (!charger_enabled) {
		return;
	}
	memset(&status, 0, sizeof(status));

	charger_shared.sequence++;
	__asm__ volatile ("dmb ish" ::: "memory");
	if (CHARGER_EX != NULL) {
		s = CHARGER_EX->get_battery_presence(&present);
		if (!EFI_ERROR(s) && present) flags |= LOADER_BATTERY_PRESENT;
		s = CHARGER_EX->get_charger_presence(&plugged);
		if (!EFI_ERROR(s) && plugged) flags |= LOADER_BATTERY_CHARGER_PRESENT;
		s = CHARGER_EX->get_battery_voltage(&voltage);
		if (!EFI_ERROR(s) && voltage >= 2500 && voltage <= 5000) {
			have_voltage = 1;
			flags |= LOADER_BATTERY_VOLTAGE_VALID;
			charger_shared.voltage_mv = (int32_t)voltage;
		}
	}
	if (QCOM_CHARGER != NULL) {
		s = QCOM_CHARGER->get_charging_action(&action, &status, 0);
		if (!EFI_ERROR(s)) {
			charger_shared.charger_action = action;
			if (status.battery_voltage_mv >= 2500 && status.battery_voltage_mv <= 5000) {
				charger_shared.voltage_mv = status.battery_voltage_mv;
				have_voltage = 1;
				flags |= LOADER_BATTERY_VOLTAGE_VALID;
			}
			/*
			 * GetChargingAction returns the firmware's state of charge in word [2] of its
			 * output (confirmed by dumping the raw buffer on this device). We use it as-is
			 * EXCEPT when the fuel gauge is clearly not ready yet: right after initialize()
			 * it can report a near-empty SOC while the cell voltage says otherwise, which is
			 * where the old "shows 1% on a half-full battery" came from. A Li-ion cell above
			 * ~3.6 V is never under 5%, so in that case we distrust the gauge and fall back to
			 * the voltage estimate below until it settles.
			 */
			if (status.state_of_charge >= 0 && status.state_of_charge <= 100) {
				int vmv = have_voltage ? charger_shared.voltage_mv : 0;
				if (status.state_of_charge < 5 && vmv > 3600) {
					/* fuel gauge not settled; leave it to the voltage fallback */
				} else {
					charger_shared.soc_percent = status.state_of_charge;
					have_soc = 1;
					flags |= LOADER_BATTERY_VALID;
				}
			}
			charger_shared.current_ma = status.charge_current_ma;
			charger_shared.temperature_c = status.battery_temperature_c;
		}
	}
	if (!have_soc && have_voltage) {
		charger_shared.soc_percent = soc_from_voltage((uint32_t)charger_shared.voltage_mv);
		flags |= LOADER_BATTERY_VALID | LOADER_BATTERY_SOC_ESTIMATED;
	}
	if (plugged && charger_shared.soc_percent < 100) {
		flags |= LOADER_BATTERY_CHARGING;
	}
	charger_shared.flags = flags;
	charger_shared.polls++;
	if (!(flags & LOADER_BATTERY_VALID)) charger_shared.failures++;
	__asm__ volatile ("dmb ish" ::: "memory");
	charger_shared.sequence++;
	clean_dcache((uint64_t)(uintptr_t)&charger_shared,
	    (uint64_t)(uintptr_t)&charger_shared + sizeof(charger_shared));
}

/* ------------------------------------------------------------------------ */
/* UFS survey (ufs=1): what the phone's storage holds, read only            */

/*
 * The phone's storage as Qualcomm's own UFS driver in this UEFI sees it (UFSDxe): every raw
 * logical unit, every GPT partition with its name, place and size, and for the partitions there
 * are reference images of -- firmware-update/ in the ROM's fw.zip -- an FNV-1a hash of exactly
 * as many bytes as the image has, which tools/ufs-survey.py computes from the images on the host.
 * Where the two agree, reading through this driver gives the bytes that are on the flash, and that
 * is the ground a block device for the kernel is to stand on.
 *
 * Only read_blocks is ever called here: nothing is written, flushed or reset. It runs before the
 * kernel is started, with UEFI's boot services whole and interrupts on.
 */
static const struct {
	const char *name;
	uint64_t bytes;
} ufs_references[] = {
	{ "bluetooth", 503808 }, { "abl", 208896 }, { "aop", 208896 }, { "xbl", 3706880 },
	{ "tz", 3710976 }, { "hyp", 3653632 }, { "dsp", 67108864 }, { "modem", 214265856 },
};

static uint8_t ufs_buffer[1024 * 1024] __attribute__((aligned(4096)));

static uint64_t
ufs_fnv(uint64_t h, const uint8_t *p, uint64_t n)
{
	for (uint64_t i = 0; i < n; i++) {
		h = (h ^ p[i]) * 0x100000001b3ULL;
	}
	return h;
}

/* the partition's name in ASCII (GPT names are UTF-16; these are all plain letters) */
static void
ufs_name(const efi_partition_info *info, char *out, unsigned size)
{
	unsigned i = 0;

	for (; i + 1 < size && i < 36 && info->name[i] != 0; i++) {
		out[i] = info->name[i] < 0x80 ? (char)info->name[i] : '?';
	}
	out[i] = 0;
}

/* "bluetooth_a" and "bluetooth_b" are both "bluetooth": the image is the same for either slot */
static int
ufs_reference_of(const char *name)
{
	for (unsigned r = 0; r < sizeof(ufs_references) / sizeof(ufs_references[0]); r++) {
		const char *a = ufs_references[r].name, *b = name;

		while (*a && *a == *b) {
			a++;
			b++;
		}
		if (*a == 0 && (*b == 0 || ((b[0] == '_') && (b[1] == 'a' || b[1] == 'b') && b[2] == 0))) {
			return (int)r;
		}
	}
	return -1;
}

static void
ufs_hash_partition(efi_block_io *bio, const char *name, uint64_t bytes)
{
	uint64_t bs = bio->media->block_size, h = 0xcbf29ce484222325ULL, done = 0, started = READ_SYSREG(CNTVCT_EL0);
	uint64_t chunk = sizeof(ufs_buffer) / bs * bs, lba = 0;

	if (bs == 0 || bs > sizeof(ufs_buffer) || (bio->media->last_block + 1) * bs < bytes) {
		print("ufs: %s: %d bytes asked for, the partition is smaller\n", name, bytes);
		return;
	}
	while (done < bytes) {
		uint64_t want = bytes - done < chunk ? (bytes - done + bs - 1) / bs * bs : chunk;
		efi_status s = bio->read_blocks(bio, bio->media->media_id, lba, want, ufs_buffer);

		if (EFI_ERROR(s)) {
			print("ufs: %s: reading at block %d: error %x\n", name, lba, (uint64_t)s);
			return;
		}
		if (done == 0) {
			print("ufs: %s: begins", name);
			for (int k = 0; k < 16; k++) {
				print(" %x", (uint64_t)ufs_buffer[k]);
			}
			print("\n");
		}
		h = ufs_fnv(h, ufs_buffer, bytes - done < want ? bytes - done : want);
		done += bytes - done < want ? bytes - done : want;
		lba += want / bs;
		if (wdt_armed) {
			wdt_pet();
		}
	}
	print("ufs: %s: fnv %x over %d bytes, %d ms\n", name, h, bytes,
	    (READ_SYSREG(CNTVCT_EL0) - started) * 1000 / READ_SYSREG(CNTFRQ_EL0));
}

/* CRC-32 as GPT uses it (IEEE 802.3, reflected, 0xedb88320) */
static uint32_t
ufs_crc32(const uint8_t *p, uint64_t n)
{
	uint32_t c = 0xffffffffu;

	for (uint64_t i = 0; i < n; i++) {
		c ^= p[i];
		for (int k = 0; k < 8; k++) {
			c = (c >> 1) ^ (0xedb88320u & (0u - (c & 1)));
		}
	}
	return ~c;
}

/*
 * The same CRC-32 (zlib's) with the cores' CRC32 instructions, eight bytes a step, carried on from `c` (start with
 * 0xffffffff, invert at the end): "oem verify" runs it over a 2.4 GB system image, which the bit loop above would
 * take half a minute for.
 */
__attribute__((target("crc"))) static uint32_t
crc32_fast(uint32_t c, const uint8_t *p, uint64_t n)
{
	for (; n != 0 && ((uintptr_t)p & 7) != 0; n--) {
		c = __builtin_arm_crc32b(c, *p++);
	}
	for (; n >= 8; n -= 8, p += 8) {
		c = __builtin_arm_crc32d(c, *(const uint64_t *)p);
	}
	for (; n != 0; n--) {
		c = __builtin_arm_crc32b(c, *p++);
	}
	return c;
}

/*
 * A unit's GPT checks itself: its header carries a CRC-32 of the header and one of the table of
 * partitions. Whatever firmware is on the phone, the bytes read are the bytes on the flash only if
 * both come out right -- the one check here that does not depend on having the same images.
 */
static void
ufs_check_gpt(efi_block_io *bio, uint64_t unit)
{
	uint64_t bs = bio->media->block_size, entries_lba, count, size, bytes, read;
	uint32_t header_size, header_crc, entries_crc, got_header, got_entries;
	uint8_t header[512];

	if (bs < 512 || bs > sizeof(ufs_buffer) ||
	    EFI_ERROR(bio->read_blocks(bio, bio->media->media_id, 1, bs, ufs_buffer))) {
		print("ufs: unit %d: the GPT header could not be read\n", unit);
		return;
	}
	if (ufs_buffer[0] != 'E' || ufs_buffer[1] != 'F' || ufs_buffer[2] != 'I' || ufs_buffer[3] != ' ' ||
	    ufs_buffer[4] != 'P' || ufs_buffer[5] != 'A' || ufs_buffer[6] != 'R' || ufs_buffer[7] != 'T') {
		print("ufs: unit %d: no GPT header in block 1\n", unit);
		return;
	}
	memcpy(header, ufs_buffer, sizeof(header));
	header_size = *(uint32_t *)(header + 12);
	header_crc = *(uint32_t *)(header + 16);
	entries_lba = *(uint64_t *)(header + 72);
	count = *(uint32_t *)(header + 80);
	size = *(uint32_t *)(header + 84);
	entries_crc = *(uint32_t *)(header + 88);
	if (header_size < 92 || header_size > sizeof(header)) {
		print("ufs: unit %d: GPT header size %d\n", unit, (uint64_t)header_size);
		return;
	}
	*(uint32_t *)(header + 16) = 0;
	got_header = ufs_crc32(header, header_size);
	bytes = count * size;
	if (bytes == 0 || bytes > sizeof(ufs_buffer)) {
		print("ufs: unit %d: GPT header crc %s, a table of %d bytes not checked\n", unit,
		    got_header == header_crc ? "right" : "WRONG", bytes);
		return;
	}
	read = (bytes + bs - 1) / bs * bs;
	if (EFI_ERROR(bio->read_blocks(bio, bio->media->media_id, entries_lba, read, ufs_buffer))) {
		print("ufs: unit %d: the GPT table could not be read\n", unit);
		return;
	}
	got_entries = ufs_crc32(ufs_buffer, bytes);
	print("ufs: unit %d: GPT header crc %s (%x), table of %d entries crc %s (%x)\n", unit,
	    got_header == header_crc ? "right" : "WRONG", (uint64_t)got_header, count,
	    got_entries == entries_crc ? "right" : "WRONG", (uint64_t)got_entries);
}

/* one line per 32 bytes: "ufs: PART WHAT +OFFSET: hex" */
static void
ufs_dump_of(const char *part, const char *what, const uint8_t *p, uint64_t n)
{
	for (uint64_t at = 0; at < n; at += 32) {
		char line[72];
		unsigned k = 0;

		for (uint64_t i = at; i < n && i < at + 32; i++) {
			line[k++] = "0123456789abcdef"[p[i] >> 4];
			line[k++] = "0123456789abcdef"[p[i] & 15];
		}
		line[k] = 0;
		print("ufs: %s %s +%x: %s\n", part, what, at, line);
	}
}

static void
ufs_dump(const char *what, const uint8_t *p, uint64_t n)
{
	ufs_dump_of("super", what, p, n);
}

/*
 * The start of userdata: where an f2fs (or ext4) of Android's would have its superblock, at 1024
 * and, for f2fs, its copy at 4096 + 1024. Plain text there says the filesystem itself lies on the
 * flash as it is; anything else says it lies under an encryption of the whole partition
 * (Android's metadata encryption, dm-default-key), and only Android can see into it.
 */
static void
ufs_dump_userdata(efi_block_io *bio)
{
	uint64_t bs = bio->media->block_size, want = 8192;

	if (bs == 0 || want % bs || EFI_ERROR(bio->read_blocks(bio, bio->media->media_id, 0, want, ufs_buffer))) {
		print("ufs: userdata: its start could not be read\n");
		return;
	}
	ufs_dump_of("userdata", "sb", ufs_buffer + 1024, 1024);
	ufs_dump_of("userdata", "sb2", ufs_buffer + 4096 + 1024, 64);
}

/*
 * Android's own system (system, vendor, product, ...) is not in GPT partitions but in logical ones
 * inside "super", which liblp's metadata at its start describes: a geometry at 4096 (and its copy
 * at 8192), then its metadata slots from 12288 on -- each a header and its tables of partitions,
 * extents, groups and block devices. Printed raw for tools/ufs-super.py, which checks their SHA-256 sums and
 * says where in super nothing lies: a place a volume of this port's own could have without
 * anything of Android's being moved.
 */
static void
ufs_dump_super(efi_block_io *bio)
{
	uint64_t bs = bio->media->block_size, want = 256 * 1024;
	const uint8_t *geometry = ufs_buffer + 4096;
	uint32_t max_size, slots;

	if (bs == 0 || want % bs || (bio->media->last_block + 1) * bs < want ||
	    EFI_ERROR(bio->read_blocks(bio, bio->media->media_id, 0, want, ufs_buffer))) {
		print("ufs: super: its start could not be read\n");
		return;
	}
	if (*(const uint32_t *)geometry != 0x616c4467) {
		print("ufs: super: no liblp geometry (magic %x)\n", (uint64_t)*(const uint32_t *)geometry);
		return;
	}
	ufs_dump("geometry", geometry, 52);
	max_size = *(const uint32_t *)(geometry + 40);
	slots = *(const uint32_t *)(geometry + 44);
	/* a slot per A/B slot: the first describes super as slot _a sees it, the second as _b does */
	for (uint32_t slot = 0; slot < slots && slot < 2; slot++) {
		const uint8_t *header = ufs_buffer + 3 * 4096 + (uint64_t)slot * max_size;
		uint32_t header_size, tables_size;
		char what[8] = "header0", tables[8] = "tables0";

		if (3 * 4096 + (uint64_t)(slot + 1) * max_size > want || *(const uint32_t *)header != 0x414c5030) {
			print("ufs: super: slot %d: no metadata header within the first %d KB\n", (uint64_t)slot, want >> 10);
			continue;
		}
		header_size = *(const uint32_t *)(header + 8);
		tables_size = *(const uint32_t *)(header + 44);
		if (header_size < 128 || header_size > 256 || tables_size > max_size - header_size || tables_size > 16384) {
			print("ufs: super: slot %d: header of %d bytes, tables of %d: not dumped\n", (uint64_t)slot,
			    (uint64_t)header_size, (uint64_t)tables_size);
			continue;
		}
		what[6] = tables[6] = (char)('0' + slot);
		ufs_dump(what, header, header_size);
		ufs_dump(tables, header + header_size, tables_size);
	}
}

static void
ufs_survey(void)
{
	static const efi_guid part_guid = EFI_PARTITION_INFO_GUID;
	static const efi_guid blk_guid = EFI_BLOCK_IO_GUID;
	efi_handle *handles;
	uint64_t count, units = 0, partitions = 0;

	/* the raw logical units: the block devices that are not partitions of another */
	if (!EFI_ERROR(BS->locate_handle_buffer(ByProtocol, &blk_guid, NULL, &count, &handles))) {
		for (uint64_t i = 0; i < count; i++) {
			efi_block_io *bio;

			if (EFI_ERROR(BS->handle_protocol(handles[i], &blk_guid, (void **)&bio)) || bio->media->logical) {
				continue;
			}
			print("ufs: unit %d: media %d, %d blocks of %d (%d MB), %s, align %d\n", units++,
			    (uint64_t)bio->media->media_id, bio->media->last_block + 1, (uint64_t)bio->media->block_size,
			    (bio->media->last_block + 1) * bio->media->block_size >> 20,
			    bio->media->read_only ? "read only" : "writable", (uint64_t)bio->media->io_align);
			ufs_check_gpt(bio, units - 1);
		}
	}
	/* the GPT partitions, with the hash of those there are images of */
	if (EFI_ERROR(BS->locate_handle_buffer(ByProtocol, &part_guid, NULL, &count, &handles))) {
		print("ufs: no partition information in this UEFI\n");
		return;
	}
	for (uint64_t i = 0; i < count; i++) {
		efi_partition_info *info;
		efi_block_io *bio;
		char name[40];
		int r;

		if (EFI_ERROR(BS->handle_protocol(handles[i], &part_guid, (void **)&info)) || info->type != 2 ||
		    EFI_ERROR(BS->handle_protocol(handles[i], &blk_guid, (void **)&bio))) {
			continue;
		}
		ufs_name(info, name, sizeof(name));
		partitions++;
		print("ufs: part %s: lba %d..%d, %d KB\n", name, info->start_lba, info->end_lba,
		    (bio->media->last_block + 1) * bio->media->block_size >> 10);
		if ((r = ufs_reference_of(name)) >= 0) {
			ufs_hash_partition(bio, name, ufs_references[r].bytes);
		}
		if (name[0] == 's' && name[1] == 'u' && name[2] == 'p' && name[3] == 'e' && name[4] == 'r' && name[5] == 0) {
			ufs_dump_super(bio);
		}
		if (name[0] == 'u' && name[1] == 's' && name[2] == 'e' && name[3] == 'r' && name[4] == 'd' &&
		    name[5] == 'a' && name[6] == 't' && name[7] == 'a' && name[8] == 0) {
			ufs_dump_userdata(bio);
		}
	}
	print("ufs: %d raw units, %d partitions\n", units, partitions);
}

/* ------------------------------------------------------------------------ */
/* UFS block service (ufs=2): the kernel reads the phone's storage through  */
/* this loader, and this loader through Qualcomm's own UFS driver           */

/*
 * The kernel has no driver for the phone's storage, and does not need one: UEFI never exits here,
 * Qualcomm's UFS driver (UFSDxe) has the controller, its PHY, clocks and power up and stays
 * resident, and this loader already serves the kernel from core 0 while the kernel runs on another
 * (the battery). So the kernel asks for blocks through a page both can see, and core 0 reads them
 * with that driver's ReadBlocks into a buffer both can see. The kernel's side is
 * bsd/dev/hakios.ufs.c; it gets the page's address as ufs_shared_pa= on its command line.
 *
 * Reads, and -- with ufs_write=1 on the command line -- writes into one partition and nowhere
 * else: the port's own darwin, proved by its GPT entry (name, both GUIDs, first and last LBA, its
 * logical unit), and in it only past everything the build writes from the computer, so that no
 * answer to the kernel can reach Android's partitions, the iOS volume or the cryptexes. The
 * refusals are here, in the kernel (bsd/dev/hakios.ufs.c) and in UEFI's own driver, which gives
 * out a partition's BlockIo and bounds it: a request has to pass all three.
 *
 * Each side writes its own cache lines only: the kernel the request, core 0 the answer (and the
 * table, once, before the kernel starts). A line one side cleans out of its cache therefore never
 * carries a stale copy of what the other side wrote into it. Into the data buffer core 0 writes
 * only what it has read back after a write of its own, so after the controller's DMA there is
 * nothing of its own in its cache to write back over the data; the kernel, which fills the buffer
 * for a write, cleans its own lines of it before it asks.
 */
#define BLOCK_MAGIC        0x4b434f4c42574452ULL       /* "RDWBLOCK" */
#define BLOCK_VERSION      3
#define BLOCK_MAX_PARTS    160
#define BLOCK_MAX_UNITS    16
#define BLOCK_PART_UNIT    1u                          /* the entry is a whole logical unit, not a partition */
#define BLOCK_PART_VIRTUAL 2u                          /* darwin as a file of userdata (darwinfile.c): on no unit of its own */
#define BLOCK_OP_READ      0u
#define BLOCK_OP_WRITE     1u
/*
 * (2026-12-02, as the munch port has it) The data volume's writes (HFS Plus on the kernel's /dev/ufs_darwin_data):
 * written and nothing more -- no flush, no read back -- because its journal asks for the flush itself
 * (BLOCK_OP_FLUSH) where the order matters, and a flush and a read back after every 4 KB of metadata would make iOS
 * crawl. Offered with BLOCK_CAN_FAST in write_caps; the same bounds as BLOCK_OP_WRITE. /dev/rufs_darwin's writes
 * (var_store) stay BLOCK_OP_WRITE, flushed and read back.
 */
#define BLOCK_OP_WRITE_FAST 2u
#define BLOCK_OP_FLUSH     3u                          /* the write partition's cache to the flash; one block in bounds */
#define BLOCK_CAN_FAST     1u

/*
 * The one partition a write may reach, and from which of its blocks. darwin is the port's own
 * 20 GiB at the end of logical unit 0 (README, "The port's partition"); what the build puts there
 * from the computer (tools/darwin-write.py) is the iOS volume at its start and the two cryptexes
 * behind it, and nothing of this port reads or writes the rest -- so the data of iOS lives there
 * and a write is refused before that block. The identity is the whole of darwin-write.py's: the
 * same partition, named the same, of the same size, in the same place, on logical unit 0.
 */
#define BLOCK_WRITE_FIRST  2042368ULL                  /* darwin's blocks of 4096: past both cryptexes */
/*
 * Its first and last LBA of unit 0 as the GPT has them, and its unique GUID: this phone's, from its identity
 * file (phones/<serial>.darwin, made when its darwin was cut: common/flash/darwinid.py), which xnuloader/build.sh
 * turns into darwin_identity.h (DARWIN_ID=file); without one, the phone the port was brought up on.
 */
#include "darwin_identity.h"
#define BLOCK_DARWIN_TYPE  { 0x7c3457ef, 0x0000, 0x11aa, { 0xaa, 0x11, 0x00, 0x30, 0x65, 0x43, 0xec, 0xac } }

/*
 * The partitions first, then the logical units they are on (BLOCK_PART_UNIT, named unit0, unit1,
 * ... in the order UEFI lists them). Each partition says which of those it is on and where it
 * begins there, so that a reader of the units themselves -- the kernel's own UFS driver -- finds
 * it; a unit says its logical unit number if its device path does.
 */
struct loader_block_part {
	char name[36];
	uint32_t block_size;
	uint64_t blocks;
	uint64_t start_lba;            /* where it begins on its unit, in the unit's blocks (0 for a unit) */
	uint16_t unit;                 /* the unit it is on, its number among the units; 0xffff: not known */
	uint8_t lun;                   /* a unit's logical unit number as its device path says; 0xff: it does not */
	uint8_t flags;                 /* BLOCK_PART_UNIT */
	uint32_t reserved;
};

struct loader_block {
	/* written by the loader, once, before the kernel starts */
	uint64_t magic;
	uint32_t version, size;
	uint32_t parts, buffer_size;
	uint64_t buffer_pa;
	/*
	 * Which partition takes writes this run, as its index among part[] plus one (0: none), and
	 * from which of its blocks. They are here, in what was padding before ask, so that the page
	 * stays the size and the version it was: one phone is shared between working copies, and a
	 * kernel built before writes existed must go on reading through a loader built after them,
	 * and the other way about -- a kernel that does not know these fields leaves ask.op zero,
	 * which is a read, and a loader that does not know them leaves these zero, which is no write.
	 */
	uint32_t write_part_plus_one;
	uint32_t write_caps;                   /* BLOCK_CAN_FAST; zero from a loader before it, which a kernel reads as none */
	uint64_t write_first;
	/* written by the kernel: what it wants, then request is advanced */
	struct {
		volatile uint32_t request;
		uint32_t part;
		uint64_t lba, count;           /* in the partition's own blocks */
		uint32_t op;                   /* BLOCK_OP_READ, _WRITE, _WRITE_FAST, _FLUSH */
		uint32_t reserved;
	} ask __attribute__((aligned(128)));
	/* written by the loader: answered becomes request when the data is in the buffer */
	struct {
		volatile uint32_t answered;
		uint32_t reserved;
		int64_t status;                /* the EFI status of the read, 0 when it went well */
		uint64_t served, failed, bytes, ticks;
	} answer __attribute__((aligned(128)));
	struct loader_block_part part[BLOCK_MAX_PARTS] __attribute__((aligned(128)));
	/*
	 * Written by the loader before the kernel starts, with ufs_native= on the command line: where
	 * the kernel may put a transfer request list of its own into the UFS host controller for the
	 * run (hc_area, below), and UEFI's, which the loader puts back. hc_pa 0: it may not.
	 */
	struct {
		uint64_t hc_pa;                /* the controller's registers */
		uint64_t area_pa;              /* the list (1 KB, at the start) and command descriptors */
		uint32_t area_size, ucd_offset, ucd_size, slots;
		uint32_t uefi_utrlba, uefi_utrlbau;
	} native __attribute__((aligned(128)));
	/* written by the loader during a run: it takes the controller back (a hung kernel); send nothing more */
	struct {
		volatile uint32_t take_back;
	} loader_native __attribute__((aligned(128)));
	/* written by the kernel: its list is in the controller (for the loader's log) */
	struct {
		volatile uint32_t list_in;
		uint32_t switched_in, switched_out;
		volatile uint32_t cnr_at_switch;       /* UTRLCNR when the kernel's list went in */
	} kernel_native __attribute__((aligned(128)));
};

_Static_assert(__builtin_offsetof(struct loader_block, ask) == 128,
    "the page must stay the size it was: the fields before ask have to fit in what was padding");

/* (8 KB is as far as this target aligns; the kernel maps whole 16 KB pages around both) */
static struct loader_block block_shared __attribute__((aligned(0x2000)));
static void block_io2_probe(efi_handle h, efi_block_io *bio);
static int block_probe_requested;       /* ufs_probe=1: block_io2_probe() at block_start() */
static efi_block_io *block_bios[BLOCK_MAX_PARTS];
static int block_enabled;
/*
 * (2026-12-06, PLAN W1; work/notes/wake-sources-1206.md section 4) "blk_wfe=1" on the line: once this core only watches,
 * the pause between two looks at the kernel's block mailbox is a WFE (the event stream's ~53 us tick) instead of 64
 * looks with a spin between them -- with ufs>=2 this core otherwise never idles for the whole run (no small-cluster
 * power-down, constant cache maintenance). A request then waits up to one tick longer. 0 / absent: as before.
 */
static int blk_wfe;
static int block_write_requested;       /* ufs_write=1 on the command line */
static int block_write_part = -1;       /* the only partition a write may reach; -1: none, writes refused */
/* and from which of its blocks: BLOCK_WRITE_FIRST, or for the DSU's darwin DD_WRITE_FIRST (nothing of the build in it) */
static uint64_t block_write_first = BLOCK_WRITE_FIRST;
static uint64_t block_writes, block_writes_refused, block_write_bytes;

/* the bytes of a device path before its end node */
static uint64_t
device_path_bytes(const efi_device_path *dp)
{
	const uint8_t *p = (const uint8_t *)dp;
	uint64_t n = 0;

	for (int nodes = 0; nodes < 64; nodes++) {
		uint64_t len = p[n + 2] | (uint64_t)p[n + 3] << 8;

		if (p[n] == 0x7f || len < 4) {
			break;
		}
		n += len;
	}
	return n;
}

/*
 * A unit's device path, a node at a time ("ufs: unit N: path TYPE.SUBTYPE[data] ..."), and its
 * logical unit number if a UFS node (messaging, subtype 0x19: target, then LUN) says it.
 */
static uint8_t
device_path_print(uint64_t unit, const efi_device_path *dp)
{
	const uint8_t *p = (const uint8_t *)dp;
	uint64_t n = 0, total = device_path_bytes(dp);
	uint8_t lun = 0xff;

	print("ufs: unit %d: path", unit);
	while (n < total) {
		uint64_t len = p[n + 2] | (uint64_t)p[n + 3] << 8;

		print(" %x.%x[", (uint64_t)p[n], (uint64_t)p[n + 1]);
		for (uint64_t i = 4; i < len && i < 4 + 24; i++) {
			print("%s%x", (uint64_t)p[n + i] < 16 ? "0" : "", (uint64_t)p[n + i]);
		}
		print("%s]", len > 4 + 24 ? "..." : "");
		if (p[n] == 3 && p[n + 1] == 0x19 && len >= 6) {
			lun = p[n + 5];
		}
		n += len;
	}
	print(lun == 0xff ? "\n" : " (LUN %d)\n", (uint64_t)lun);
	return lun;
}

/*
 * The UFS host controller, for the kernel's own driver (ufs_native= on the command line; without it
 * this loader never touches the controller's registers). The kernel may, for the length of a run,
 * stop the controller's transfer request list, point it at a list of its own in hc_area (memory of
 * this loader, so that putting UEFI's back never depends on the kernel's memory), and start it
 * again; UEFI's list is one slot and its command descriptor, with no room for another request.
 * This loader keeps UEFI's list address (UTRLBA/UTRLBAU) from before the first run and checks it,
 * and puts it back if need be, on every way back from a run (hc_take_back) before anything here
 * touches the storage; it reads for the kernel (block_poll) and writes the log (write_logs) only
 * while UEFI's list is the one in the controller.
 */
#define HC_PA              0x1d84000ULL        /* ufshc@1d84000, "ufs_mem", in this phone's Android device tree */
#define HC_CAP             0x00
#define HC_VER             0x08
#define HC_IS              0x20
#define HC_IE              0x24
#define HC_HCS             0x30
#define HC_HCE             0x34
#define HC_UTRLBA          0x50
#define HC_UTRLBAU         0x54
#define HC_UTRLDBR         0x58
#define HC_UTRLCLR         0x5c
#define HC_UTRLRSR         0x60
#define HC_UTRLCNR         0x64
#define HC_UTMRLDBR        0x78
#define HC_SLOTS           32
#define HC_UCD_OFFSET      0x1000
#define HC_UCD_SIZE        0x800
#define HC_AREA_SIZE       (HC_UCD_OFFSET + HC_SLOTS * HC_UCD_SIZE)

static uint8_t hc_area[HC_AREA_SIZE] __attribute__((aligned(0x2000)));
static int hc_requested;                /* ufs_native= on the command line */
static int hc_known;                    /* UEFI's list address is kept here: check it, put it back */
static uint32_t hc_uefi_lo, hc_uefi_hi;
static int hc_refused_reads;

static inline uint32_t
hc_rd(uint32_t off)
{
	return *(volatile uint32_t *)(uintptr_t)(HC_PA + off);
}

static inline void
hc_wr(uint32_t off, uint32_t v)
{
	__asm__ volatile ("dsb sy" ::: "memory");
	*(volatile uint32_t *)(uintptr_t)(HC_PA + off) = v;
	__asm__ volatile ("dsb sy" ::: "memory");
}

static uint64_t
hc_ms_since(uint64_t then)
{
	return (READ_SYSREG(CNTVCT_EL0) - then) * 1000 / READ_SYSREG(CNTFRQ_EL0);
}

/* UEFI's list in, and running: what UEFI's driver needs to read or write */
static int
hc_list_is_uefis(void)
{
	return !hc_known || (hc_rd(HC_UTRLBA) == hc_uefi_lo && hc_rd(HC_UTRLBAU) == hc_uefi_hi &&
	       (hc_rd(HC_UTRLRSR) & 1) != 0);
}

static void
hc_print_state(const char *when)
{
	print("ufs: %s: list %x:%x (UEFI's %x:%x), run %x, doorbell %x, HCS %x, IS %x, IE %x, completion %x, "
	    "task doorbell %x\n", when, (uint64_t)hc_rd(HC_UTRLBAU), (uint64_t)hc_rd(HC_UTRLBA), (uint64_t)hc_uefi_hi,
	    (uint64_t)hc_uefi_lo, (uint64_t)hc_rd(HC_UTRLRSR), (uint64_t)hc_rd(HC_UTRLDBR), (uint64_t)hc_rd(HC_HCS),
	    (uint64_t)hc_rd(HC_IS), (uint64_t)hc_rd(HC_IE), (uint64_t)hc_rd(HC_UTRLCNR), (uint64_t)hc_rd(HC_UTMRLDBR));
}

/*
 * Whatever the kernel left: UEFI's list back in the controller. The kernel is told to send nothing
 * more (it looks before every doorbell, with interrupts off), given 50 ms, then what is in flight
 * is waited for (1 s), cleared if it does not finish (UTRLCLR: every slot of that list is the
 * kernel's), the list stopped, UEFI's address written back, the list started, all read back.
 */
static void
hc_take_back(const char *when)
{
	uint32_t lo, hi, rsr, db;
	uint64_t t;

	if (!hc_known) {
		return;
	}
	lo = hc_rd(HC_UTRLBA);
	hi = hc_rd(HC_UTRLBAU);
	rsr = hc_rd(HC_UTRLRSR);
	db = hc_rd(HC_UTRLDBR);
	if (lo == hc_uefi_lo && hi == hc_uefi_hi && (rsr & 1)) {
		print("ufs: %s: UEFI's transfer list is in the controller (%x), running, doorbell %x\n", when, (uint64_t)lo,
		    (uint64_t)db);
		return;
	}
	print("ufs: %s: the controller has list %x:%x (run %x, doorbell %x), not UEFI's %x:%x: taking it back\n", when,
	    (uint64_t)hi, (uint64_t)lo, (uint64_t)rsr, (uint64_t)db, (uint64_t)hc_uefi_hi, (uint64_t)hc_uefi_lo);
	block_shared.loader_native.take_back = 1;
	clean_dcache((uint64_t)(uintptr_t)&block_shared.loader_native,
	    (uint64_t)(uintptr_t)&block_shared.loader_native + sizeof(block_shared.loader_native));
	for (t = READ_SYSREG(CNTVCT_EL0); hc_ms_since(t) < 50;) {
	}
	for (t = READ_SYSREG(CNTVCT_EL0); (db = hc_rd(HC_UTRLDBR)) != 0 && hc_ms_since(t) < 1000;) {
	}
	if (db != 0) {
		print("ufs: %s: doorbell %x still set after 1 s\n", when, (uint64_t)db);
		if (hc_rd(HC_UTRLBA) != hc_uefi_lo || hc_rd(HC_UTRLBAU) != hc_uefi_hi) {
			print("ufs: %s: clearing the kernel's slots (UTRLCLR)\n", when);
			hc_wr(HC_UTRLCLR, 0);
			for (t = READ_SYSREG(CNTVCT_EL0); (db = hc_rd(HC_UTRLDBR)) != 0 && hc_ms_since(t) < 1000;) {
			}
			print("ufs: %s: doorbell %x after the clear\n", when, (uint64_t)db);
		}
	}
	/* the completion notifications the kernel's requests left (it says what there was when its list went in) */
	flush_dcache((uint64_t)(uintptr_t)&block_shared.kernel_native,
	    (uint64_t)(uintptr_t)&block_shared.kernel_native + sizeof(block_shared.kernel_native));
	if (block_shared.kernel_native.switched_in != 0) {
		uint32_t cnr = hc_rd(HC_UTRLCNR), ours = cnr & ~block_shared.kernel_native.cnr_at_switch;

		if (ours != 0) {
			hc_wr(HC_UTRLCNR, ours);
		}
		print("ufs: %s: completion %x, at the kernel's switch %x: cleared %x, now %x\n", when, (uint64_t)cnr,
		    (uint64_t)block_shared.kernel_native.cnr_at_switch, (uint64_t)ours, (uint64_t)hc_rd(HC_UTRLCNR));
	}
	hc_wr(HC_UTRLRSR, 0);
	for (t = READ_SYSREG(CNTVCT_EL0); (hc_rd(HC_UTRLRSR) & 1) && hc_ms_since(t) < 100;) {
	}
	hc_wr(HC_UTRLBA, hc_uefi_lo);
	hc_wr(HC_UTRLBAU, hc_uefi_hi);
	hc_wr(HC_UTRLRSR, 1);
	for (t = READ_SYSREG(CNTVCT_EL0); hc_ms_since(t) < 50;) {
	}
	hc_print_state(when);
	print("ufs: %s: UEFI's list %s\n", when, hc_list_is_uefis() ? "put back" : "NOT PUT BACK: the storage is not used");
}

/*
 * Before a run (ufs_native=): what the controller looks like, and UEFI's list address kept -- the
 * first time; later it must be the same (or this loader's own area, which is then taken back).
 */
static int
hc_init(void)
{
	uint32_t lo, hi, area = (uint32_t)(uintptr_t)hc_area;

	if (!hc_requested) {
		return 0;
	}
	lo = hc_rd(HC_UTRLBA);
	hi = hc_rd(HC_UTRLBAU);
	print("ufs: controller at %x: CAP %x, VER %x, HCE %x, HCS %x, IS %x, IE %x, list %x:%x, run %x, doorbell %x\n",
	    HC_PA, (uint64_t)hc_rd(HC_CAP), (uint64_t)hc_rd(HC_VER), (uint64_t)hc_rd(HC_HCE), (uint64_t)hc_rd(HC_HCS),
	    (uint64_t)hc_rd(HC_IS), (uint64_t)hc_rd(HC_IE), (uint64_t)hi, (uint64_t)lo, (uint64_t)hc_rd(HC_UTRLRSR),
	    (uint64_t)hc_rd(HC_UTRLDBR));
	if (!hc_known) {
		if (hi == 0 && lo == area) {
			print("ufs: the controller has this loader's own area for its list before any run: left alone\n");
			return 0;
		}
		hc_uefi_lo = lo;
		hc_uefi_hi = hi;
		hc_known = 1;
		print("ufs: UEFI's transfer list is at %x:%x; it is put back after every run\n", (uint64_t)hi, (uint64_t)lo);
	} else if (lo != hc_uefi_lo || hi != hc_uefi_hi) {
		if (hi == 0 && lo == area) {
			hc_take_back("before the run");
		} else {
			print("ufs: UEFI's list moved from %x:%x to %x:%x: that is UEFI's now\n", (uint64_t)hc_uefi_hi,
			    (uint64_t)hc_uefi_lo, (uint64_t)hi, (uint64_t)lo);
			hc_uefi_lo = lo;
			hc_uefi_hi = hi;
		}
	}
	return hc_list_is_uefis();
}

/*
 * The firmware's configuration tables, by GUID (an ACPI or device tree table among them would say
 * where the storage controller is).
 */
#include "darwinfile.c"
#include "dsu_data.c"           /* (2026-12-02) darwin on the DSU's userdata_gsi; partition_named(), dsu_place.c */

static void
block_tables(void)
{
	for (uint64_t i = 0; ST->tables != NULL && i < ST->nr_tables && i < 32; i++) {
		const efi_guid *g = &ST->tables[i].guid;

		print("ufs: firmware table %d: %x-%x-%x-%x%x-%x%x%x%x%x%x at %x\n", i, (uint64_t)g->a, (uint64_t)g->b,
		    (uint64_t)g->c, (uint64_t)g->d[0], (uint64_t)g->d[1], (uint64_t)g->d[2], (uint64_t)g->d[3],
		    (uint64_t)g->d[4], (uint64_t)g->d[5], (uint64_t)g->d[6], (uint64_t)g->d[7],
		    (uint64_t)(uintptr_t)ST->tables[i].table);
	}
}

/*
 * Is this partition the one a write may reach? Everything about it has to be what it was when the
 * port was set up; one field out of place and nothing is written this run. The name UEFI reports
 * is already in bp->name (ufs_name), in ASCII.
 */
static int
block_is_darwin(const efi_partition_info *info, const efi_block_io *bio, const struct loader_block_part *bp)
{
	static const efi_guid type = BLOCK_DARWIN_TYPE, uniq = BLOCK_DARWIN_UNIQ;
	static const char name[] = "darwin";
	const char *why = NULL;

	for (unsigned i = 0; i < sizeof(name); i++) {
		if (bp->name[i] != name[i]) {
			return 0;               /* another partition: nothing to say about it */
		}
	}
	if (memcmp(&info->type_guid, &type, sizeof(type)) != 0) {
		why = "its type GUID is not the one it had";
	} else if (memcmp(&info->unique_guid, &uniq, sizeof(uniq)) != 0) {
		why = "its unique GUID is not the one it had";
	} else if (info->start_lba != BLOCK_DARWIN_FIRST || info->end_lba != BLOCK_DARWIN_LAST) {
		why = "it does not begin and end where it did";
	} else if (bp->unit != 0) {
		/* the first unit UEFI lists: this firmware's device paths say no logical unit number
		 * (device_path_print finds no 3.19 node), so bp->lun is 0xff for every unit */
		why = "it is not on the first logical unit";
	} else if (bp->block_size != 4096 || bp->blocks != BLOCK_DARWIN_LAST - BLOCK_DARWIN_FIRST + 1) {
		why = "its blocks are not what they were";
	} else if (bio->media->read_only) {
		why = "UEFI gives it out read only";
	}
	if (why != NULL) {
		print("ufs: darwin: no write will be served: %s\n", why);
		return 0;
	}
	print("ufs: darwin (LBA %d..%d of unit 0): its blocks from %d on may be written this run\n",
	    info->start_lba, info->end_lba, BLOCK_WRITE_FIRST);
	return 1;
}

static void
block_start(void)
{
	static const efi_guid part_guid = EFI_PARTITION_INFO_GUID;
	static const efi_guid blk_guid = EFI_BLOCK_IO_GUID;
	efi_handle *handles;
	uint64_t count;

	static const efi_guid dp_guid = EFI_DEVICE_PATH_GUID;
	static struct {
		efi_block_io *bio;
		const efi_device_path *path;
		uint64_t path_bytes;
		uint8_t lun;
	} units[BLOCK_MAX_UNITS];
	uint64_t nunits = 0;

	memset(&block_shared, 0, sizeof(block_shared));
	block_tables();
	/* the logical units: the block devices that are not partitions of another */
	if (!EFI_ERROR(BS->locate_handle_buffer(ByProtocol, &blk_guid, NULL, &count, &handles))) {
		for (uint64_t i = 0; i < count && nunits < BLOCK_MAX_UNITS; i++) {
			efi_block_io *bio;
			efi_device_path *dp;

			if (EFI_ERROR(BS->handle_protocol(handles[i], &blk_guid, (void **)&bio)) || bio->media->logical ||
			    bio->media->block_size == 0 || bio->media->block_size > BLOCK_BUFFER_SIZE ||
			    EFI_ERROR(BS->handle_protocol(handles[i], &dp_guid, (void **)&dp))) {
				continue;
			}
			units[nunits].bio = bio;
			units[nunits].path = dp;
			units[nunits].path_bytes = device_path_bytes(dp);
			units[nunits].lun = device_path_print(nunits, dp);
			nunits++;
		}
	}
	if (EFI_ERROR(BS->locate_handle_buffer(ByProtocol, &part_guid, NULL, &count, &handles))) {
		print("ufs: no partition information: the block service is off\n");
		return;
	}
	for (uint64_t i = 0; i < count && block_shared.parts + nunits < BLOCK_MAX_PARTS; i++) {
		struct loader_block_part *bp = &block_shared.part[block_shared.parts];
		efi_partition_info *info;
		efi_block_io *bio;
		efi_device_path *dp;

		if (EFI_ERROR(BS->handle_protocol(handles[i], &part_guid, (void **)&info)) || info->type != 2 ||
		    EFI_ERROR(BS->handle_protocol(handles[i], &blk_guid, (void **)&bio)) ||
		    bio->media->block_size == 0 || bio->media->block_size > BLOCK_BUFFER_SIZE) {
			continue;
		}
		ufs_name(info, bp->name, sizeof(bp->name));
		bp->block_size = bio->media->block_size;
		bp->blocks = bio->media->last_block + 1;
		bp->start_lba = info->start_lba;
		bp->unit = 0xffff;
		bp->lun = 0xff;
		/* its unit: the one whose device path its own begins with */
		if (!EFI_ERROR(BS->handle_protocol(handles[i], &dp_guid, (void **)&dp))) {
			uint64_t bytes = device_path_bytes(dp);

			for (uint64_t u = 0; u < nunits; u++) {
				if (units[u].path_bytes < bytes &&
				    memcmp(units[u].path, dp, units[u].path_bytes) == 0) {
					bp->unit = (uint16_t)u;
					bp->lun = units[u].lun;
				}
			}
		}
		if (block_write_requested && block_is_darwin(info, bio, bp)) {
			block_write_part = (int)block_shared.parts;
		}
		block_bios[block_shared.parts++] = bio;
		if (block_probe_requested && bp->name[0] == 'd' && bp->name[1] == 'a' && bp->name[2] == 'r' &&
		    bp->name[3] == 'w' && bp->name[4] == 'i' && bp->name[5] == 'n' && bp->name[6] == 0) {
			block_io2_probe(handles[i], bio);
		}
	}
	/* darwin as a file of userdata: a partition of its own blocks, on no unit (the kernel reads it through here) */
	if (darwin_file_bio() != NULL && block_shared.parts + nunits < BLOCK_MAX_PARTS) {
		struct loader_block_part *bp = &block_shared.part[block_shared.parts];
		static const char darwin_name[] = "darwin";

		memcpy(bp->name, darwin_name, sizeof(darwin_name));
		bp->block_size = 4096;
		bp->blocks = DARWIN_FILE_BLOCKS;
		bp->start_lba = 0;
		bp->unit = 0xffff;
		bp->lun = 0xff;
		bp->flags = BLOCK_PART_VIRTUAL;
		if (block_write_requested) {
			block_write_part = (int)block_shared.parts;
			print("ufs: darwin (a file of %s): its blocks from %d on may be written this run\n", DARWIN_FILE_HOST,
			    BLOCK_WRITE_FIRST);
		}
		block_bios[block_shared.parts++] = darwin_file_bio();
		/* the kernel's copy of the map: the host is userdata's entry in this table */
		for (uint32_t k = 0; k < block_shared.parts; k++) {
			if (str_eq(block_shared.part[k].name, DARWIN_FILE_HOST) && !(block_shared.part[k].flags & BLOCK_PART_UNIT)) {
				darwin_file_publish(k);
				break;
			}
		}
	}
	/*
	 * (2026-12-02) darwin on the DSU's userdata_gsi (dsu_data.c): the same partition to the kernel, when there is no
	 * darwin of either kind above -- its blocks through the loader only (no map for the kernel's own driver: not with
	 * ufs_native=1).
	 */
	if (darwin_file_bio() == NULL && block_write_part < 0 && block_shared.parts + nunits < BLOCK_MAX_PARTS) {
		int have = 0;

		for (uint32_t k = 0; k < block_shared.parts; k++) {
			have |= str_eq(block_shared.part[k].name, "darwin");
		}
		if (!have && dsu_data_bio(block_write_requested) != NULL) {
			struct loader_block_part *bp = &block_shared.part[block_shared.parts];
			static const char darwin_name[] = "darwin";

			memcpy(bp->name, darwin_name, sizeof(darwin_name));
			bp->block_size = DD_BLOCK;
			bp->blocks = dd_blocks;
			bp->start_lba = 0;
			bp->unit = 0xffff;
			bp->lun = 0xff;
			bp->flags = BLOCK_PART_VIRTUAL;
			if (block_write_requested) {
				block_write_part = (int)block_shared.parts;
				block_write_first = DD_WRITE_FIRST;
				print("ufs: darwin (the DSU's userdata_gsi): its blocks from %d on may be written this run\n",
				    block_write_first);
			}
			block_bios[block_shared.parts++] = &dd_bio;
		}
	}
	for (uint64_t u = 0; u < nunits; u++) {
		struct loader_block_part *bp = &block_shared.part[block_shared.parts];
		char *n = bp->name;

		n[0] = 'u', n[1] = 'n', n[2] = 'i', n[3] = 't';
		n[4] = (char)('0' + u / 10 % 10), n[5] = (char)('0' + u % 10), n[6] = 0;
		if (u < 10) {
			n[4] = n[5], n[5] = 0;
		}
		bp->block_size = units[u].bio->media->block_size;
		bp->blocks = units[u].bio->media->last_block + 1;
		bp->unit = (uint16_t)u;
		bp->lun = units[u].lun;
		bp->flags = BLOCK_PART_UNIT;
		block_bios[block_shared.parts++] = units[u].bio;
	}
	/* the kernel's own transfer list: this loader's area, if the controller is as UEFI keeps it */
	if (hc_known && hc_list_is_uefis() && hc_rd(HC_UTRLDBR) == 0 && (hc_rd(HC_HCE) & 1)) {
		memset(hc_area, 0, sizeof(hc_area));
		flush_dcache((uint64_t)(uintptr_t)hc_area, (uint64_t)(uintptr_t)hc_area + sizeof(hc_area));
		block_shared.native.hc_pa = HC_PA;
		block_shared.native.area_pa = (uint64_t)(uintptr_t)hc_area;
		block_shared.native.area_size = sizeof(hc_area);
		block_shared.native.ucd_offset = HC_UCD_OFFSET;
		block_shared.native.ucd_size = HC_UCD_SIZE;
		block_shared.native.slots = HC_SLOTS;
		block_shared.native.uefi_utrlba = hc_uefi_lo;
		block_shared.native.uefi_utrlbau = hc_uefi_hi;
		print("ufs: the kernel may put its own transfer list in, at %x (this loader's), for the run\n",
		    (uint64_t)(uintptr_t)hc_area);
	} else if (hc_requested) {
		print("ufs: the kernel's own transfer list is not offered: the controller is not as UEFI keeps it\n");
	}
	hc_refused_reads = 0;
	hc_log_skips = 0;
	/* per run, like the two above: this loader stays resident across runs, and a tally carried
	 * over from the run before is read as this one's */
	block_writes = block_writes_refused = block_write_bytes = 0;
	if (block_write_part >= 0) {
		block_shared.write_part_plus_one = (uint32_t)block_write_part + 1;
		block_shared.write_first = block_write_first;
		block_shared.write_caps = BLOCK_CAN_FAST;
	}
	block_shared.magic = BLOCK_MAGIC;
	block_shared.version = BLOCK_VERSION;
	block_shared.size = sizeof(block_shared);
	block_shared.buffer_size = BLOCK_BUFFER_SIZE;
	block_shared.buffer_pa = (uint64_t)(uintptr_t)block_buffer;
	clean_dcache((uint64_t)(uintptr_t)&block_shared, (uint64_t)(uintptr_t)&block_shared + sizeof(block_shared));
	block_enabled = 1;
	print("ufs: block service: %d partitions and %d units, page %x, buffer %x of %d KB\n",
	    (uint64_t)block_shared.parts - nunits, nunits, (uint64_t)(uintptr_t)&block_shared, block_shared.buffer_pa,
	    (uint64_t)(BLOCK_BUFFER_SIZE >> 10));
}

/*
 * Whether the storage could have more than one request in flight (ufs_probe=1): Block I/O 2
 * on the partitions, and whether its reads come back before they are done.  Eight 4 KB
 * reads at places 64 MB apart in "darwin", one after another through Block I/O and then all
 * eight at once through Block I/O 2, each into its own part of the buffer.  Before the kernel
 * runs (the UEFI timer still ticks), and only to say what there is.
 *
 * What it says on this phone: Block I/O 2 is there and the calls come back at once (eight in
 * 160 us, none done), but the eight are done only after 61.5 ms, against 1.0 ms one at a time
 * through Block I/O -- Qualcomm's driver finishes them from the UEFI timer, which besides does
 * not tick on core 0 while the kernel runs.  So one request at a time, synchronously.
 */
static void
block_io2_probe(efi_handle h, efi_block_io *bio)
{
	static const efi_guid blk2_guid = EFI_BLOCK_IO2_GUID;
	efi_status (EFIAPI *create_event)(uint32_t, uint64_t, void *, void *, void **) =
	    (efi_status (EFIAPI *)(uint32_t, uint64_t, void *, void *, void **))BS->create_event;
	efi_status (EFIAPI *check_event)(void *) = (efi_status (EFIAPI *)(void *))BS->check_event;
	static efi_block_io2_token tokens[8];
	efi_block_io2 *bio2 = NULL;
	uint64_t bs = bio->media->block_size, t0, t_sync, t_issue = 0, t_all, freq = READ_SYSREG(CNTFRQ_EL0);
	uint64_t returned_done = 0, pending, polls = 0;
	efi_status s;

	if (EFI_ERROR(BS->handle_protocol(h, &blk2_guid, (void **)&bio2)) || bio2 == NULL) {
		print("ufs: darwin: no Block I/O 2: one request at a time it is\n");
		return;
	}
	t0 = READ_SYSREG(CNTVCT_EL0);
	for (int i = 0; i < 8; i++) {
		s = bio->read_blocks(bio, bio->media->media_id, (uint64_t)i * (64ULL << 20) / bs + 7, bs,
		    block_buffer + i * 65536);
		if (EFI_ERROR(s)) {
			print("ufs: probe: Block I/O read failed %x\n", s);
			return;
		}
	}
	t_sync = READ_SYSREG(CNTVCT_EL0) - t0;
	for (int i = 0; i < 8; i++) {
		tokens[i].transaction_status = 0;
		if (EFI_ERROR(create_event(0, 8 /* TPL_CALLBACK */, NULL, NULL, &tokens[i].event))) {
			print("ufs: probe: no event\n");
			return;
		}
	}
	t0 = READ_SYSREG(CNTVCT_EL0);
	for (int i = 0; i < 8; i++) {
		/* other places than the synchronous reads, so that nothing the storage kept is read again */
		s = bio2->read_blocks_ex(bio2, bio2->media->media_id, (uint64_t)i * (64ULL << 20) / bs + 1031,
		    &tokens[i], bs, block_buffer + 1048576 + i * 65536);
		if (EFI_ERROR(s)) {
			print("ufs: probe: ReadBlocksEx %d failed %x\n", (uint64_t)i, s);
			return;
		}
		if (check_event(tokens[i].event) == 0) {
			returned_done++;        /* already signalled when the call came back */
		}
	}
	t_issue = READ_SYSREG(CNTVCT_EL0) - t0;
	pending = 8 - returned_done;
	while (pending > 0 && polls < 50000000) {
		pending = 0;
		for (int i = 0; i < 8; i++) {
			if (tokens[i].event != NULL && check_event(tokens[i].event) != 0) {
				pending++;
			} else if (tokens[i].event != NULL) {
				BS->close_event(tokens[i].event);
				tokens[i].event = NULL;
			}
		}
		polls++;
	}
	t_all = READ_SYSREG(CNTVCT_EL0) - t0;
	print("ufs: darwin: Block I/O 2 there. 8 random 4 KB reads: one at a time %d us; at once: the calls came back "
	    "after %d us (%d of them done by then), all done after %d us, %d still pending\n",
	    t_sync * 1000000 / freq, t_issue * 1000000 / freq, returned_done, t_all * 1000000 / freq, pending);
}

/* one request, if there is one: called from core 0's watch loop while the kernel runs */
static void
block_poll(void)
{
	uint64_t ask = (uint64_t)(uintptr_t)&block_shared.ask;
	uint32_t request, part, op;
	uint64_t lba, count, bytes, started;
	efi_status s = 0x8000000000000002ULL;     /* EFI_INVALID_PARAMETER: a request out of bounds */

	/* the kernel writes the request into memory past this core's cache: look at memory */
	flush_dcache(ask, ask + sizeof(block_shared.ask));
	request = block_shared.ask.request;
	if (request == block_shared.answer.answered) {
		return;
	}
	part = block_shared.ask.part;
	lba = block_shared.ask.lba;
	count = block_shared.ask.count;
	op = block_shared.ask.op;
	started = READ_SYSREG(CNTVCT_EL0);
	bytes = 0;
	if (part < block_shared.parts && count != 0 && count <= BLOCK_BUFFER_SIZE / block_shared.part[part].block_size &&
	    lba < block_shared.part[part].blocks && count <= block_shared.part[part].blocks - lba) {
		efi_block_io *bio = block_bios[part];

		bytes = count * block_shared.part[part].block_size;
		if (!hc_list_is_uefis()) {
			/* the kernel's own list is in: UEFI's driver must not ring now (the kernel should not ask) */
			if (hc_refused_reads++ < 4) {
				print("ufs: a read asked for while the kernel's own transfer list is in the controller: refused\n");
			}
			s = 0x800000000000000FULL;      /* EFI_ACCESS_DENIED */
			bytes = 0;
		} else if (op == BLOCK_OP_WRITE || op == BLOCK_OP_WRITE_FAST || op == BLOCK_OP_FLUSH) {
			if (block_write_part < 0 || part != (uint32_t)block_write_part || lba < block_write_first) {
				/* not darwin, or not past what the build writes from the computer: never */
				if (block_writes_refused++ < 8) {
					print("ufs: a write of %d blocks from %d of %s: REFUSED\n", count, lba,
					    block_shared.part[part].name);
				}
				s = 0x800000000000000FULL;      /* EFI_ACCESS_DENIED */
				bytes = 0;
			} else if (op == BLOCK_OP_FLUSH) {
				s = bio->flush_blocks != NULL ? bio->flush_blocks(bio) : 0;
				bytes = 0;
			} else if (op == BLOCK_OP_WRITE_FAST) {
				flush_dcache((uint64_t)(uintptr_t)block_buffer,
				    (uint64_t)(uintptr_t)block_buffer + bytes);
				s = bio->write_blocks(bio, bio->media->media_id, lba, bytes, block_buffer);
				if (!EFI_ERROR(s)) {
					block_writes++;
					block_write_bytes += bytes;
				}
			} else {
				/*
				 * The kernel filled the buffer and cleaned its lines of it; drop whatever this
				 * core holds, write, and read back -- the answer says the blocks hold what the
				 * kernel gave, or the write is no good. The read back overwrites the buffer,
				 * which the kernel does not need: it has the data.
				 */
				uint32_t want;

				flush_dcache((uint64_t)(uintptr_t)block_buffer,
				    (uint64_t)(uintptr_t)block_buffer + bytes);
				/*
				 * (2026-12-02) the CRC with the cores' CRC32 instructions (crc32_fast, the same CRC-32 as
				 * ufs_crc32): the bit loop over 4 MB, twice a request, on this core was most of a write's time
				 * -- var_store's 656 MB went into darwin at about 4 MB/s
				 */
				want = ~crc32_fast(0xffffffffu, block_buffer, bytes);
				s = bio->write_blocks(bio, bio->media->media_id, lba, bytes, block_buffer);
				if (!EFI_ERROR(s)) {
					bio->flush_blocks(bio);
					s = bio->read_blocks(bio, bio->media->media_id, lba, bytes, block_buffer);
					flush_dcache((uint64_t)(uintptr_t)block_buffer,
					    (uint64_t)(uintptr_t)block_buffer + bytes);
					if (!EFI_ERROR(s) && ~crc32_fast(0xffffffffu, block_buffer, bytes) != want) {
						print("ufs: %d blocks from %d of darwin read back DIFFERENT\n",
						    count, lba);
						s = 0x800000000000000AULL;      /* EFI_VOLUME_CORRUPTED */
					}
				}
				if (!EFI_ERROR(s)) {
					block_writes++;
					block_write_bytes += bytes;
				}
			}
		} else if (op == BLOCK_OP_READ) {
			s = bio->read_blocks(bio, bio->media->media_id, lba, bytes, block_buffer);
			/* what the controller wrote is in memory; drop whatever this core held of the buffer */
			flush_dcache((uint64_t)(uintptr_t)block_buffer, (uint64_t)(uintptr_t)block_buffer + bytes);
		} else {
			bytes = 0;              /* an operation this loader does not know: nothing is touched */
		}
	}
	block_shared.answer.status = (int64_t)s;
	block_shared.answer.ticks += READ_SYSREG(CNTVCT_EL0) - started;
	if (EFI_ERROR(s)) {
		block_shared.answer.failed++;
	} else {
		block_shared.answer.served++;
		block_shared.answer.bytes += bytes;
	}
	__asm__ volatile ("dmb sy");
	block_shared.answer.answered = request;
	clean_dcache((uint64_t)(uintptr_t)&block_shared.answer,
	    (uint64_t)(uintptr_t)&block_shared.answer + sizeof(block_shared.answer));
}

static void
charger_start(void)
{
	static const efi_guid charger_ex_guid = QCOM_CHARGER_EX_GUID;
	static const efi_guid qcom_charger_guid = QCOM_CHARGER_GUID;
	efi_status ex_status, qcom_status, init_status = 0;

	if (charger_enabled || PLAT != &platform_redwood) {
		return;
	}
	ex_status = BS->locate_protocol(&charger_ex_guid, NULL, (void **)&CHARGER_EX);
	qcom_status = BS->locate_protocol(&qcom_charger_guid, NULL, (void **)&QCOM_CHARGER);
	if (!EFI_ERROR(qcom_status) && QCOM_CHARGER != NULL) {
		/* Re-open the driver's status path after QcomChargerApp handed off to the OS. */
		init_status = QCOM_CHARGER->initialize(1);
	}
	charger_enabled = (!EFI_ERROR(ex_status) && CHARGER_EX != NULL) ||
	    (!EFI_ERROR(qcom_status) && QCOM_CHARGER != NULL);
	print("battery: ChargerEx=%x QcomCharger=%x init=%x shared=%x\n", ex_status, qcom_status, init_status,
	    (uint64_t)(uintptr_t)&charger_shared);
	charger_poll();
	print("battery: flags=%x SOC=%d%% V=%d mV I=%d mA T=%d C action=%d\n", (uint64_t)charger_shared.flags,
	    (uint64_t)(int64_t)charger_shared.soc_percent, (uint64_t)(int64_t)charger_shared.voltage_mv,
	    (uint64_t)(int64_t)charger_shared.current_ma, (uint64_t)(int64_t)charger_shared.temperature_c,
	    (uint64_t)charger_shared.charger_action);
}

/* For the record: how much the kernel on the other core has logged so far, and the end of it. */
static void
note_kernel_progress(const struct kernel_live *live, uint64_t slide, uint64_t seconds)
{
	const char *log;
	uint32_t len, from;

	if (live == NULL || !live_ptr_ok(live->log, slide) || !live_ptr_ok(live->log_len, slide)) {
		print("%d s%s\n", seconds, live == NULL ? "" : ": the kernel has not relocated itself yet");
		return;
	}
	log = (const char *)(live->log + slide);
	/* its first words are written with the caches off: look at memory */
	flush_dcache(live->log_len + slide, live->log_len + slide + 4);
	len = *(volatile uint32_t *)(live->log_len + slide);
	if (len > live->log_head + live->log_ring) {
		len = 0;
	}
	from = len > 240 ? len - 240 : 0;
	flush_dcache((uint64_t)(uintptr_t)log + from, (uint64_t)(uintptr_t)log + len);
	print("%d s: the kernel has logged %d bytes, heartbeat %d; the last of it:\n", seconds, (uint64_t)len, live->heartbeat);
	for (uint32_t i = from; i < len; i++) {
		put_char(log[i] >= 0x20 && log[i] < 0x7f ? log[i] : log[i] == '\n' ? '\n' : '.');
	}
	print("\n");
}

/* A call of the firmware's power interface, the way this platform makes them. */
static int64_t
psci_call(uint64_t function, uint64_t a1, uint64_t a2, uint64_t a3)
{
	int64_t status;

	if (PLAT->psci_hvc) {
		register uint64_t x0 __asm__("x0") = function;
		register uint64_t x1 __asm__("x1") = a1;
		register uint64_t x2 __asm__("x2") = a2;
		register uint64_t x3 __asm__("x3") = a3;

		__asm__ volatile ("hvc #0" : "+r" (x0), "+r" (x1), "+r" (x2), "+r" (x3)
                        : : "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17");
		status = (int64_t)x0;
	} else {
		smc_x3 = a3;
		status = (int64_t)smc_call(function, a1, a2, NULL, NULL);
		smc_x3 = 0;
	}
	return status;
}

/*
 * The shared interrupts (SPIs) of the interrupt controller: which are on before a run, and after a run that did not end
 * by the kernel's own way back (it hung, or never came) off again those it switched on. A kernel that returns does
 * that itself (gic_v3_irq_quiesce); one that hung has left its drivers' interrupts on, none of which UEFI has a
 * handler for.
 */
#define GICD_TYPER              0x0004
#define GICD_CTLR_RWP           (1u << 31)
#define GICD_ISENABLER(n)       (0x0100 + 4 * (n))
#define GICD_ICENABLER(n)       (0x0180 + 4 * (n))
static uint32_t gic_spis_before[32];

static uint32_t
gic_words(void)
{
	uint32_t words = (*(volatile uint32_t *)(uintptr_t)(PLAT->gic_dist + GICD_TYPER) & 0x1f) + 1;

	return words > 32 ? 32 : words;
}

static void
gic_spis_note(void)
{
	for (uint32_t n = 1; n < gic_words(); n++) {
		gic_spis_before[n] = *(volatile uint32_t *)(uintptr_t)(PLAT->gic_dist + GICD_ISENABLER(n));
	}
}

static void
gic_spis_take_back(void)
{
	uint64_t off = 0;

	for (uint32_t n = 1; n < gic_words(); n++) {
		uint32_t extra = *(volatile uint32_t *)(uintptr_t)(PLAT->gic_dist + GICD_ISENABLER(n)) & ~gic_spis_before[n];

		if (extra != 0) {
			*(volatile uint32_t *)(uintptr_t)(PLAT->gic_dist + GICD_ICENABLER(n)) = extra;
			for (uint32_t bits = extra; bits != 0; bits &= bits - 1) {
				off++;
			}
		}
	}
	for (int i = 0; i < 100000 && (*(volatile uint32_t *)(uintptr_t)PLAT->gic_dist & GICD_CTLR_RWP); i++) {
	}
	print("gic: %d shared interrupts the kernel had switched on, off again\n", off);
}

/*
 * Run the kernel on the core with that MPIDR and wait until it is back. Returns 0 when it has
 * been and gone (the caller goes on as after loader_return_stub), a negative number if the
 * firmware refused to start the core, OTHER_CPU_NOT_STARTED, or OTHER_CPU_HUNG: then the kernel
 * is still sitting on that core, but what it logged is there to be read (loader_ctx, as after a
 * return). `live` is where the kernel shows its signs of life, if it has such a place;
 * `budget` is how many seconds it has said it will run.
 */
static int64_t
run_on_other_cpu(uint64_t mpidr, uint64_t entry, uint64_t boot_args_pa, const struct kernel_live *live, uint64_t slide,
    uint64_t budget)
{
	uint64_t daif = 0, group1 = 0, cntkctl = 0, started, last_pet, last_battery, noted = 0;
	int64_t status;
	int arrived = 0, watching_only = 0;

	run_beat = 0;
	gic_spis_note();
	running_live = live;
	running_slide = slide;
	other_cpu_start.entry = entry;
	other_cpu_start.boot_args = boot_args_pa;
	other_cpu_stage = 0;
	other_cpu_done = 0;
	psci_by_hvc = PLAT->psci_hvc;
	/* that core starts with its caches off: all it reads must be in memory, not in this core's cache */
	clean_dcache((uint64_t)(uintptr_t)&other_cpu_start, (uint64_t)(uintptr_t)&other_cpu_start + sizeof(other_cpu_start));
	clean_dcache((uint64_t)(uintptr_t)&other_cpu_stage, (uint64_t)(uintptr_t)&other_cpu_stage + 8);
	clean_dcache((uint64_t)(uintptr_t)&other_cpu_done, (uint64_t)(uintptr_t)&other_cpu_done + 8);
	clean_dcache((uint64_t)(uintptr_t)&psci_by_hvc, (uint64_t)(uintptr_t)&psci_by_hvc + 8);
	clean_dcache((uint64_t)(uintptr_t)&other_cpu_entry, (uint64_t)(uintptr_t)&other_cpu_entry + 0x1000);
	clean_dcache((uint64_t)(uintptr_t)loader_ctx, (uint64_t)(uintptr_t)loader_ctx + sizeof(loader_ctx));

	/* the last argument arrives in that core's x0 */
	status = psci_call(PSCI_CPU_ON, mpidr, (uint64_t)(uintptr_t)&other_cpu_entry, (uint64_t)(uintptr_t)&other_cpu_start);

	started = last_pet = last_battery = run_beat_at = READ_SYSREG(CNTVCT_EL0);
	run_started = started;
	run_budget = budget;
	print("core %x: the firmware answers %d to the request to start it\n", mpidr, (uint64_t)status);
	if (PLAT->log_other_cpu) {
		flush_log();
	}
	while (status == 0) {
		/*
		 * The first seconds are the ones in which a new arrangement goes wrong, and a machine
		 * that resets takes this loader's memory with it: where there is storage for the log,
		 * what the kernel is seen to do goes there as it happens. That needs UEFI's services,
		 * so until NOTE_SECONDS are over this core keeps its interrupts.
		 */
		if (!watching_only && seconds_since(started) >= noted + 2) {
			noted = seconds_since(started);
			if (PLAT->log_other_cpu) {
				if (!arrived) {
					print("%d s: the core has not arrived\n", noted);
				} else {
					note_kernel_progress(live, slide, noted);
				}
				flush_log();
			}
		}
		/*
		 * After that this core only watches: no interrupts (the kernel reprograms the interrupt
		 * controller's shared half; UEFI's handlers had better not run on top of that for long).
		 */
		if (!watching_only && seconds_since(started) >= NOTE_SECONDS) {
			watching_only = 1;
			daif = READ_SYSREG(DAIF);
			__asm__ volatile ("msr daifset, #0xf");
			group1 = READ_SYSREG(S3_0_C12_C12_7);          /* ICC_IGRPEN1_EL1 */
			__asm__ volatile ("msr S3_0_C12_C12_7, %0\nisb" : : "r" ((uint64_t)0));
			/*
			 * The pause between two looks is a WFE from here on, not a loop: the generic timer's event
			 * stream wakes this core every 2^(9+1) ticks of the counter (53 us at 19.2 MHz, about what the
			 * loop took) -- a busy core at its top speed for the whole run was one of the things that kept
			 * the phone warm with its screen off (work/TODO.md, Power). EVNTEN bit 2, EVNTI bits 7:4.
			 */
			cntkctl = READ_SYSREG(CNTKCTL_EL1);
			__asm__ volatile ("msr cntkctl_el1, %0\nisb" : : "r" ((cntkctl & ~(uint64_t)0xf4) | 1u << 2 | 9u << 4));
		}
		/* both are written by a core with its caches off: look at memory, not at our copy */
		flush_dcache((uint64_t)(uintptr_t)&other_cpu_done, (uint64_t)(uintptr_t)&other_cpu_done + 8);
		if (other_cpu_done) {
			/* what the kernel returned, written the same way */
			flush_dcache((uint64_t)(uintptr_t)&loader_ctx[CTX_LOG_PA], (uint64_t)(uintptr_t)&loader_ctx[CTX_KSP + 1]);
			break;
		}
		if (!arrived) {
			flush_dcache((uint64_t)(uintptr_t)&other_cpu_stage, (uint64_t)(uintptr_t)&other_cpu_stage + 8);
			arrived = other_cpu_stage != 0;
			if (!arrived && seconds_since(started) >= START_SECONDS) {
				status = OTHER_CPU_NOT_STARTED;
			}
		}
		/*
		 * The watchdog is this core's to feed for as long as the kernel is expected to run:
		 * the kernel does it too, but whether that counts from another core is not known.
		 * After that a kernel that neither returns nor hangs visibly meets the watchdog.
		 */
		if (wdt_armed && seconds_since(last_pet) >= 5 && seconds_since(started) < budget + 60) {
			wdt_pet();
			last_pet = READ_SYSREG(CNTVCT_EL0);
		}
		/* Qualcomm's UEFI charger stack owns the PMIC/GLINK side; keep XNU's cache live. */
		if (charger_enabled && seconds_since(last_battery) >= 5 && hc_list_is_uefis()) {
			/* (not while the kernel's own transfer list is in: Qualcomm's DXEs are not to touch the storage) */
			charger_poll();
			last_battery = READ_SYSREG(CNTVCT_EL0);
		}
		if (arrived && live != NULL) {
			if (live->heartbeat != run_beat) {
				run_beat = live->heartbeat;
				run_beat_at = READ_SYSREG(CNTVCT_EL0);
			} else if (seconds_since(run_beat_at) >= SILENCE_SECONDS) {
				log_of_hung_kernel(live, slide);
				status = OTHER_CPU_HUNG;
			}
		}
		if (block_enabled) {
			block_poll();
		}
		usb_poll_command();
		if (block_enabled && blk_wfe && watching_only) {
			block_poll();
			__asm__ volatile ("wfe");               /* (blk_wfe=1: until the event stream's next tick) */
		} else if (block_enabled) {
			/*
			 * The pause is spent looking at the kernel's mailbox: with one look a pass, a
			 * request waited 60-75 us on average before this core noticed it, more than a
			 * 4 KB ReadBlocks takes (27 us). Same length of pause as below.
			 */
			for (int k = 0; k < 64; k++) {
				block_poll();
				for (volatile int i = 0; i < 300; i++) {
				}
			}
		} else if (watching_only) {
			__asm__ volatile ("wfe");               /* (until the event stream's next tick, above) */
		} else {
			for (volatile int i = 0; i < 20000; i++) {
			}
		}
	}
	running_live = NULL;

	if (status != 0) {
		gic_spis_take_back();   /* (before this core's interrupts are on again) */
	}
	if (watching_only) {
		__asm__ volatile ("msr cntkctl_el1, %0\nisb" : : "r" (cntkctl));
		__asm__ volatile ("msr S3_0_C12_C12_7, %0\nisb" : : "r" (group1));
		__asm__ volatile ("msr daif, %0" : : "r" (daif));
	}
	return status;
}

/* ------------------------------------------------------------------------ */
/* Hypervisor watchdog (Qualcomm "Haven" virtual watchdog, SMC interface as  */
/* used by Linux drivers/virt/haven/hh_virt_wdt.c). Armed for the whole stay */
/* in the loader and the kernel: any hang ends in a reset without a human.   */

#define VIRT_WDT_CONTROL   0x86000005u
#define VIRT_WDT_STATUS    0x86000006u
#define VIRT_WDT_PET       0x86000007u
#define VIRT_WDT_SET_TIME  0x86000008u
#define WDT_BITE_MS        30000u

static const struct platform *PLAT;
static int wdt_armed;

static uint64_t smc_x3;             /* the fourth argument register, for the one call that has one */

static uint64_t
smc_call(uint64_t id, uint64_t a1, uint64_t a2, uint64_t *r1, uint64_t *r2)
{
	register uint64_t x0 __asm__("x0") = id;
	register uint64_t x1 __asm__("x1") = a1;
	register uint64_t x2 __asm__("x2") = a2;
	register uint64_t x3 __asm__("x3") = smc_x3;

	__asm__ volatile ("smc #0" : "+r" (x0), "+r" (x1), "+r" (x2), "+r" (x3)
                : : "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17");
	if (r1 != NULL) {
		*r1 = x1;
	}
	if (r2 != NULL) {
		*r2 = x2;
	}
	return x0;
}

static void
wdt_pet(void)
{
	if (wdt_armed) {
		smc_call(VIRT_WDT_PET, 0, 0, NULL, NULL);
	}
}

/* Change the time to the bite, and start counting again. The hypervisor takes 16 bits of milliseconds. */
static void
wdt_set_ms(uint64_t ms)
{
	if (ms > 65000) {
		ms = 65000;
	}
	if (wdt_armed) {
		smc_call(VIRT_WDT_SET_TIME, ms, ms, NULL, NULL);
		smc_call(VIRT_WDT_PET, 0, 0, NULL, NULL);
	}
}

static void
wdt_arm(void)
{
	uint64_t ctl = 0, since = 0;

	if (PLAT != &platform_redwood) {
		return; /* SMC is not routed anywhere useful on QEMU virt */
	}
	uint64_t st = smc_call(VIRT_WDT_STATUS, 0, 0, &ctl, &since);
	uint64_t r_time = smc_call(VIRT_WDT_SET_TIME, WDT_BITE_MS, WDT_BITE_MS, NULL, NULL);
	uint64_t r_ctl = smc_call(VIRT_WDT_CONTROL, 3, 0, NULL, NULL);
	uint64_t r_pet = smc_call(VIRT_WDT_PET, 0, 0, NULL, NULL);
	print("watchdog: status ret=%x ctl=%x since_pet=%x; set_time=%x enable=%x pet=%x\n", st, ctl, since, r_time,
	    r_ctl, r_pet);
	wdt_armed = (r_pet == 0);
}

/* ------------------------------------------------------------------------ */
/* UEFI exception hook: put the fault into the log instead of on the screen  */

extern char __ImageBase;

/*
 * A fault on this core while a kernel runs on another: that kernel is all right, and iOS goes on. This core,
 * whose firmware can no longer be trusted, only does what run_on_other_cpu() must: feed the watchdog for the run's
 * budget, and see the kernel come back or go quiet -- then the cold reset (Android boots). Before, the reset came
 * at once and the iOS run went with it (2026-11-01 18:22: a cable pulled and put back during a run, then Android,
 * the boot reason "bootloader" and a PS_HOLD power-off, as this handler's reset gives).
 */
static void
kernel_outlives_loader(void)
{
	const struct kernel_live *live = running_live;
	uint64_t last_pet = READ_SYSREG(CNTVCT_EL0), beat_at = last_pet;
	uint64_t last_beat = live != NULL ? live->heartbeat : 0;

	print("the kernel runs on; this core only watches it now (the watchdog fed, no USB) until it is back or quiet\n");
	for (;;) {
		flush_dcache((uint64_t)(uintptr_t)&other_cpu_done, (uint64_t)(uintptr_t)&other_cpu_done + 8);
		if (other_cpu_done) {
			print("the kernel is back: the cold reset\n");
			break;
		}
		if (live != NULL && live->heartbeat != last_beat) {
			last_beat = live->heartbeat;
			beat_at = READ_SYSREG(CNTVCT_EL0);
		} else if (live != NULL && seconds_since(beat_at) >= SILENCE_SECONDS) {
			print("the kernel has been quiet for %d s (heartbeat %d): the cold reset\n", (uint64_t)SILENCE_SECONDS, last_beat);
			break;
		}
		if (wdt_armed && seconds_since(last_pet) >= 5 && seconds_since(run_started) < run_budget + 60) {
			wdt_pet();
			last_pet = READ_SYSREG(CNTVCT_EL0);
		}
		for (volatile int i = 0; i < 20000; i++) {
		}
	}
	ST->rt->reset_system(0 /* EfiResetCold */, 0, 0, NULL);
}

static void EFIAPI
exception_handler(int64_t type, uint64_t *ctx)
{
	/*
	 * On the screen too, even with a kernel running: this core's log goes with the reset that follows, and the screen
	 * is still the firmware's in a kernel's first seconds (a 10.2 GB window took the loader down then, 2026-11-02 03:58).
	 */
	screen_quiet = 0;
	print("\nUEFI EXCEPTION type=%d elr=%x esr=%x far=%x lr=%x sp=%x spsr=%x\n", (uint64_t)type, ctx[EXC_CTX_ELR],
	    ctx[EXC_CTX_ESR], ctx[EXC_CTX_FAR], ctx[EXC_CTX_LR], ctx[EXC_CTX_SP], ctx[EXC_CTX_SPSR]);
	print("loader image base %x (elr offset %x)\n", (uint64_t)(uintptr_t)&__ImageBase,
	    ctx[EXC_CTX_ELR] - (uint64_t)(uintptr_t)&__ImageBase);
	flush_log();
	if (running_live != NULL) {
		kernel_outlives_loader();
	}
	ST->rt->reset_system(0 /* EfiResetCold */, 0, 0, NULL);
	for (;;) {
	}
}

static void
install_exception_hook(void)
{
	static const efi_guid cpu_guid = EFI_CPU_ARCH_GUID;
	efi_cpu_arch *cpu;

	if (EFI_ERROR(BS->locate_protocol(&cpu_guid, NULL, (void **)&cpu))) {
		return;
	}
	for (int64_t type = 0; type <= 3; type += 3) { /* synchronous, SError */
		cpu->register_interrupt_handler(cpu, type, NULL);
		efi_status s = cpu->register_interrupt_handler(cpu, type, exception_handler);
		if (EFI_ERROR(s)) {
			print("exception hook %d: status %x\n", (uint64_t)type, s);
		}
	}
}

/* ------------------------------------------------------------------------ */
/* Payload                                                                  */

struct payload_info {
	const uint8_t *kernel;
	const uint8_t *ramdisk;
	uint32_t ramdisk_size;
	const uint8_t *resident;        /* "resident": an image to put at the resident address (a bundle of the flash) */
	uint32_t resident_size;
	const char *cmdline;
	uint64_t checkpoint;
	uint64_t forced_base;
	uint64_t resident_rd;           /* size of a root image the host put at the resident address */
	int usb_mode;
};

static uint64_t
parse_number(const char *c, unsigned base)
{
	uint64_t v = 0;
	for (; *c; c++) {
		uint64_t d = (*c >= '0' && *c <= '9') ? (uint64_t)(*c - '0') : (*c >= 'a' && *c <= 'f') ? (uint64_t)(*c - 'a' + 10) : 16;
		if (d >= base) {
			break;
		}
		v = v * base + d;
	}
	return v;
}

/*
 * stage_away (on the K40 as the USB commands begin; "oem stage away"/"back" for tests): the host's downloads go to 64 MB of the firmware's below
 * 0xc0000000 (the highest it has there), with the panic log in its last MB, and PAYLOAD_BASE's place is free for the
 * kernel's window. If the firmware has no such 64 MB, all stays at PAYLOAD_BASE.
 */
static void
stage_away(void)
{
	uint64_t at = 0xc0000000ULL - 1;

	/* (12-03) 128 MB if the firmware has them below c0000000, else the 64 of before */
	if (EFI_ERROR(BS->allocate_pages(AllocateMaxAddress, EfiLoaderData, PAYLOAD_BIG_SIZE >> 12, &at))) {
		at = 0xc0000000ULL - 1;
		if (EFI_ERROR(BS->allocate_pages(AllocateMaxAddress, EfiLoaderData, PAYLOAD_SMALL_SIZE >> 12, &at))) {
			SAY("stage: no %d MB below c0000000: downloads stay at %x\n", PAYLOAD_SMALL_SIZE >> 20, payload_at);
			return;
		}
		payload_max = PAYLOAD_SMALL_SIZE;
	} else {
		payload_max = PAYLOAD_BIG_SIZE;
	}
	payload_at = at;
	SAY("stage: downloads at %x (%d MB); %x is free for the kernel\n", payload_at, PAYLOAD_MAX_SIZE >> 20, PAYLOAD_BASE);
}

#if defined(LOADER_ALIOTH)
/*
 * More scan-out slots for the display (the kernel's fb_slots, MiniIOMobileFramebuffer.cpp aliothMoreSlots). CoreAnimation
 * draws into three or four surfaces of the display's size; the display memory the bootloader keeps (cont_splash, 35 MB)
 * holds the composed frame and two of them, and a surface outside a slot is scaled by the processors at every frame it
 * is shown. The engine reads only below 4 GB (32-bit source addresses), and the kernel's window there is its image and
 * the system image's. The firmware has memory below 0xc0000000: SCAN_SLOTS of SCAN_SLOT_BYTES are taken from it once a
 * session (the highest it has, like stage_away), kept for every run, and the kernel is told where (fb_slots_pa=,
 * fb_slots_more=). Only while 48 MB of the firmware's stay free below 0xc0000000 besides; otherwise one, or none.
 */
#define SCAN_SLOT_BYTES 0xc80000ULL           /* = kSlotBytes in MiniIOMobileFramebuffer.cpp */
#define SCAN_SLOTS      2
#define SCAN_ALIGN      0x10000ULL            /* (the kernel's pages are 16 KB) */
static uint64_t scan_slots_pa;
static unsigned scan_slots_n;

static void
scan_slots_take(void)
{
	static uint8_t map_buf[65536];
	static int tried;
	uint64_t map_size = sizeof(map_buf), map_key, desc_size, spare = 0;
	uint32_t desc_ver;

	if (tried) {
		return;
	}
	tried = 1;
	if (EFI_ERROR(BS->get_memory_map(&map_size, map_buf, &map_key, &desc_size, &desc_ver))) {
		return;
	}
	for (uint64_t off = 0; off < map_size; off += desc_size) {
		efi_memory_descriptor *d = (efi_memory_descriptor *)(map_buf + off);
		uint64_t lo = d->phys_start, hi = d->phys_start + (d->pages << 12);

		if (d->type == EfiConventionalMemory && lo < 0xc0000000ULL) {
			spare += (hi < 0xc0000000ULL ? hi : 0xc0000000ULL) - lo;
		}
	}
	for (unsigned want = SCAN_SLOTS; want > 0; want--) {
		uint64_t bytes = want * SCAN_SLOT_BYTES + SCAN_ALIGN, at = 0xc0000000ULL - 1;

		if (spare < bytes + (48ULL << 20) ||
		    EFI_ERROR(BS->allocate_pages(AllocateMaxAddress, EfiLoaderData, bytes >> 12, &at))) {
			continue;
		}
		scan_slots_pa = (at + SCAN_ALIGN - 1) & ~(SCAN_ALIGN - 1);
		scan_slots_n = want;
		SAY("display: %d more scan-out slot%s at %x (%d MB of the firmware's below c0000000 left)\n", (uint64_t)want,
		    want == 1 ? "" : "s", scan_slots_pa, (spare - bytes) >> 20);
		return;
	}
	SAY("display: no room for more scan-out slots below c0000000 (%d MB free): the kernel keeps two\n", spare >> 20);
}

/*
 * (2026-12-01) The USB host stack's DMA pool (the kernel's hakios.usbhost.c, otg_pool_pa=): 2 MB below 4 GB for what
 * the controller reads and writes. libpayload's rings carry 32-bit addresses, and below 4 GB the kernel's window is its
 * image and the system image's (runs 205547 / 210556: the kernel found no 128 KB there). So, like the scan-out slots:
 * the firmware's memory below 0xc0000000, once a session, kept for every run, and only while 48 MB of it stay free
 * besides (a fresh look at the map: the slots may have just been taken). For a kernel that may be a host: otg=3 and up,
 * or usb=2 / usb=3 without usb_host=0 (tools/k40.py loader_args_len counts it the same way).
 */
#define OTG_POOL_BYTES  0x200000ULL
#define OTG_POOL_ALIGN  0x10000ULL
static uint64_t otg_pool_pa;
static const char *arg_of(const char *cmdline, const char *name);

static int
otg_pool_wanted(const char *cmdline)
{
	const char *otg = arg_of(cmdline, "otg="), *usb = arg_of(cmdline, "usb="), *host = arg_of(cmdline, "usb_host=");

	return (otg != NULL && otg[0] >= '3' && otg[0] <= '9') ||
	    (usb != NULL && (usb[0] == '2' || usb[0] == '3') && (usb[1] == 0 || usb[1] == ' ') &&
	    !(host != NULL && host[0] == '0'));
}

static void
otg_pool_take(void)
{
	static uint8_t map_buf[65536];
	static int tried;
	uint64_t map_size = sizeof(map_buf), map_key, desc_size, spare = 0;
	uint64_t bytes = OTG_POOL_BYTES + OTG_POOL_ALIGN, at = 0xc0000000ULL - 1;
	uint32_t desc_ver;

	if (tried) {
		return;
	}
	tried = 1;
	if (EFI_ERROR(BS->get_memory_map(&map_size, map_buf, &map_key, &desc_size, &desc_ver))) {
		return;
	}
	for (uint64_t off = 0; off < map_size; off += desc_size) {
		efi_memory_descriptor *d = (efi_memory_descriptor *)(map_buf + off);
		uint64_t lo = d->phys_start, hi = d->phys_start + (d->pages << 12);

		if (d->type == EfiConventionalMemory && lo < 0xc0000000ULL) {
			spare += (hi < 0xc0000000ULL ? hi : 0xc0000000ULL) - lo;
		}
	}
	if (spare < bytes + (48ULL << 20) ||
	    EFI_ERROR(BS->allocate_pages(AllocateMaxAddress, EfiLoaderData, bytes >> 12, &at))) {
		SAY("usb host: no 2 MB for its DMA below c0000000 (%d MB free): the kernel looks for its own\n", spare >> 20);
		return;
	}
	otg_pool_pa = (at + OTG_POOL_ALIGN - 1) & ~(OTG_POOL_ALIGN - 1);
	SAY("usb host: 2 MB for its DMA at %x (%d MB of the firmware's below c0000000 left)\n", otg_pool_pa,
	    (spare - bytes) >> 20);
}
#endif

static int
parse_payload(struct payload_info *pi, int verbose)
{
	struct payload_header *ph = (struct payload_header *)(uintptr_t)payload_at;

	memset(pi, 0, sizeof(*pi));
	pi->cmdline = "";
	if (ph->magic != PAYLOAD_MAGIC) {
		print("no payload at %x (magic %x)\n", payload_at, (uint64_t)ph->magic);
		return 0;
	}
	const uint8_t *p = (const uint8_t *)(ph + 1), *pend = p + ph->size;
	while (p + sizeof(struct payload_entry) <= pend) {
		const struct payload_entry *e = (const struct payload_entry *)p;
		const char *text = (const char *)(p + sizeof(*e));
		if (e->name[0] == 0) {
			break;
		}
		if (verbose) {
			print("payload entry '%s' size %x\n", e->name, (uint64_t)e->size);
		}
		if (str_eq(e->name, "resident")) {
			/* what `xl ramdisk` uploads over USB, carried by the payload instead: an installed phone's boot
			 * bundle has no computer to upload it (common/flash/mkbundle.py --resident) */
			pi->resident = p + sizeof(*e);
			pi->resident_size = e->size;
		} else if (str_eq(e->name, "ramdisk")) {
			pi->ramdisk = p + sizeof(*e);             /* becomes /dev/md0, the root device */
			pi->ramdisk_size = e->size;
		} else if (str_eq(e->name, "kernel")) {
			pi->kernel = p + sizeof(*e);
		} else if (str_eq(e->name, "cmdline")) {
			pi->cmdline = text;
		} else if (str_eq(e->name, "physbase")) {
			pi->forced_base = parse_number(text, 16); /* testing aid; must be free RAM */
		} else if (str_eq(e->name, "rdres")) {
			pi->resident_rd = parse_number(text, 16); /* e.g. loaded there by QEMU; see RESIDENT_RD_OFFSET */
		} else if (str_eq(e->name, "checkpoint")) {
			pi->checkpoint = parse_number(text, 10);  /* where the kernel should stop and come back */
		} else if (str_eq(e->name, "usb")) {
			pi->usb_mode = 1;                         /* stay in the loader and take commands over USB */
		}
		p += sizeof(*e) + ((e->size + 15) & ~15u);
	}
	return 1;
}

/* ------------------------------------------------------------------------ */
/* NVRAM image                                                              */
/*                                                                          */
/* iBoot hands the kernel a copy of the NVRAM contents in CHRP format       */
/* (iokit/Kernel/IONVRAMCHRPHandler.cpp). There is no NVRAM here, so build  */
/* an image with a valid header and one empty "common" partition.           */

static void
nvram_chrp_header(uint8_t *h, uint8_t sig, uint32_t bytes, const char *name)
{
	uint16_t blocks = (uint16_t)(bytes / 16), sum;

	memset(h, 0, 16);
	h[0] = sig;
	h[2] = (uint8_t)blocks;
	h[3] = (uint8_t)(blocks >> 8);
	memcpy(h + 4, name, str_len(name));
	/* checksum over signature, length and name, folded to 8 bits */
	sum = h[0];
	for (int i = 2; i < 16; i++) {
		sum += h[i];
	}
	while (sum > 0xff) {
		sum = (sum & 0xff) + (sum >> 8);
	}
	h[1] = (uint8_t)sum;
}

static void
build_nvram_image(uint8_t *image)
{
	uint32_t lo = 1, hi = 0, generation = 1;

	memset(image, 0, NVRAM_BANK_SIZE);
	nvram_chrp_header(image, 0x5a, 0x20, "nvram");                           /* Apple header: 32 bytes */
	nvram_chrp_header(image + 0x20, 0x70, NVRAM_BANK_SIZE - 0x20, "common"); /* the rest: common partition */
	memcpy(image + 20, &generation, 4);
	/* Adler-32 over everything after the checksum field itself */
	for (uint32_t i = 20; i < NVRAM_BANK_SIZE; i++) {
		lo = (lo + image[i]) % 65521;
		hi = (hi + lo) % 65521;
	}
	uint32_t adler = (hi << 16) | lo;
	memcpy(image + 16, &adler, 4);
}

/* ------------------------------------------------------------------------ */
/* Running the kernel                                                       */

static efi_gop *GOP;
/* The display handed to the kernel: the firmware's, or one we set up ourselves (QEMU). base 0 = none. */
static struct {
	uint64_t base;
	uint32_t width, height, stride;
} SCREEN;
static uint64_t win_base, win_size; /* XNU's physical memory window, claimed once */
static uint64_t resident_rd_size;   /* root image kept at win_base + RESIDENT_RD_OFFSET, 0 if none */
static char last_result[64] = "idle";

static void
set_result(const char *what, uint64_t a, uint64_t b)
{
	uint32_t saved = log_len;
	uint32_t start = log_len;
	print("%s %d %x", what, a, b);
	uint32_t n = log_len - start;
	if (n > sizeof(last_result) - 1) {
		n = sizeof(last_result) - 1;
	}
	memcpy(last_result, log_buf + start, n);
	last_result[n] = 0;
	log_len = saved;
}

/* Every range of the firmware's memory map of 1 MB or more, and the total of each type. */
static void
print_memory_map(void)
{
	static uint8_t map_buf[65536];
	uint64_t map_size = sizeof(map_buf), map_key, desc_size, totals[16];
	uint32_t desc_ver;

	if (EFI_ERROR(BS->get_memory_map(&map_size, map_buf, &map_key, &desc_size, &desc_ver))) {
		print("GetMemoryMap failed\n");
		return;
	}
	memset(totals, 0, sizeof(totals));
	print("memory map (type 7 = free, 1/2 = loader, 3/4 = boot services, 5/6 = runtime, 0 = reserved):\n");
	for (uint64_t off = 0; off < map_size; off += desc_size) {
		efi_memory_descriptor *d = (efi_memory_descriptor *)(map_buf + off);

		if (d->type < 16) {
			totals[d->type] += d->pages << 12;
		}
		if (d->pages >= 256) {
			print("  %x - %x  type %d  %d MB\n", d->phys_start, d->phys_start + (d->pages << 12), (uint64_t)d->type,
			    d->pages >> 8);
		}
	}
	for (int t = 0; t < 16; t++) {
		if (totals[t] != 0) {
			print("  total of type %d: %d MB\n", (uint64_t)t, totals[t] >> 20);
		}
	}
}

static int starts_with(const char *s, const char *prefix);

/* UMI boot-argument gate: keep device-specific tests explicit and protect
 * the unchanged prebuilt kernel from Redwood MMIO. */
static int
umi_bootargs_ok(const struct payload_info *pi)
{
	static const char *const allowed[] = {
		"-v", "debug=", "keepsyms=", "serial=", "cpus=", "bootcpu=",
		"loader_return_after=", "epoch=", "sb_delay=", "systrace=", "umi_touch=", "umi_keys=", "umifts_scan=",
		/* Narrowly allow the existing frame-latency diagnostics on UMI. */
		"touch_lat=1", "cpuload=1000", "thermal=2",
		"torch=1", "torch=2", "torch=3", "cam=1", "cam=2", "cam=3", "cam=4", "cam=5", "cam=6", "cam_fake=1",
		"umi_haptic=", "haptic_effect=", "haptic_gain=", "adsp=", "sound=", "adsp_umi=", "adsp_step=", "adsp_return=", "umi_amp_probe=",
		"gpu=", "metal=", "cpufreq=", "fb_scan=", "fb_filter=", "fb_threads=", "fbscale=", "adreno=", "adreno_pause=", "adreno_fine=", "adreno_return=",
		"umi_wifi_step=", "umi_wifi_return=", "wifi_mac=", "wifi=1", "umi_bt_probe=", "umi_bt=",
		"glcopy=1",
		"gltargetcopy=1",
	};
	int adsp_umi = 0, adsp_step = 0, adsp_return = 0, umi_amp_probe = 0, adsp_on = 0, sound = 0;
	int gpu = 0, metal = 0, cpufreq = 0, fb_filter = 0, fb_threads = 0, fbscale = 0, adreno = 0, adreno_fine = 0, adreno_return = 0;
	int umi_wifi_step = 0, umi_wifi_return = 0, wifi_mac = 0, wifi_on = 0;
	if (PLAT != &platform_umi) return 1;
	if (pi->forced_base != 0) {
		print("UMI: forced physical memory windows are disabled\n");
		return 0;
	}
	for (const char *c = pi->cmdline; *c;) {
		while (*c == ' ') c++;
		if (!*c) break;
		const char *end = c;
		while (*end && *end != ' ') end++;
		int ok = 0;
		for (unsigned i = 0; i < sizeof(allowed) / sizeof(allowed[0]); i++) {
			uint64_t len = str_len(allowed[i]);
			if (starts_with(c, allowed[i]) &&
			    (allowed[i][len - 1] == '=' || c + len == end)) ok = 1;
		}
		if (starts_with(c, "adsp=")) {
			if (adsp_on || end - c != 6 || c[5] != '1') ok = 0;
			adsp_on = 1;
		} else if (starts_with(c, "sound=")) {
			if (sound || end - c != 7 || c[6] < '1' || c[6] > '4') ok = 0;
			sound = 1;
		} else if (starts_with(c, "adsp_umi=")) {
			if (adsp_umi || end - c != 10 || c[9] != '1') ok = 0;
			adsp_umi = 1;
		} else if (starts_with(c, "adsp_step=")) {
			uint32_t n = 0;
			if (adsp_step || end - c <= 10) ok = 0;
			for (const char *v = c + 10; v < end && ok; v++) {
				if (*v < '0' || *v > '9' || n > 11) {
					ok = 0;
					break;
				}
				n = n * 10 + (uint32_t)(*v - '0');
			}
			if (n == 0 || n > 11) ok = 0;
			adsp_step = 1;
		} else if (starts_with(c, "adsp_return=")) {
			if (adsp_return || end - c != 13 || c[12] != '1') ok = 0;
			adsp_return = 1;
		} else if (starts_with(c, "umi_bt=")) {
			if (end - c != 8 || c[7] != '1') ok = 0;
		} else if (starts_with(c, "umi_bt_probe=")) {
			if (end - c != 14 || c[13] < '1' || c[13] > '5') ok = 0;
		} else if (starts_with(c, "umi_amp_probe=")) {
			if (umi_amp_probe || end - c != 15 || c[14] < '1' || c[14] > '5') ok = 0;
			umi_amp_probe = 1;
		} else if (starts_with(c, "umi_wifi_step=")) {
			uint32_t n = 0;
			if (umi_wifi_step || end - c <= 14) ok = 0;
			for (const char *v = c + 14; v < end && ok; v++) {
				if (*v < '0' || *v > '9' || n > 10) { ok = 0; break; }
				n = n * 10 + (uint32_t)(*v - '0');
			}
			if (n == 0 || n > 10) ok = 0;
			umi_wifi_step = 1;
		} else if (starts_with(c, "umi_wifi_return=")) {
			if (umi_wifi_return || end - c != 17 || c[16] != '1') ok = 0;
			umi_wifi_return = 1;
		} else if (starts_with(c, "wifi=")) {
			if (wifi_on || end - c != 6 || c[5] != '1') ok = 0;
			wifi_on = 1;
		} else if (starts_with(c, "wifi_mac=")) {
			if (wifi_mac || end - c != 26) ok = 0;
			for (unsigned i = 0; i < 17 && ok; i++) {
				char h = c[9 + i];
				if (i % 3 == 2 ? h != ':' : !((h >= '0' && h <= '9') ||
				    (h >= 'a' && h <= 'f') || (h >= 'A' && h <= 'F'))) ok = 0;
			}
			wifi_mac = 1;
		} else if (starts_with(c, "gpu=")) {
			if (gpu || end - c != 5 || c[4] != '1') ok = 0;
			gpu = 1;
		} else if (starts_with(c, "metal=")) {
			if (metal || end - c != 7 || c[6] != '1') ok = 0;
			metal = 1;
		} else if (starts_with(c, "cpufreq=")) {
			if (cpufreq || end - c != 9 || c[8] != '1') ok = 0;
			cpufreq = 1;
		} else if (starts_with(c, "fb_scan=")) {
			if (end - c != 9 || c[8] != '1') ok = 0;
		} else if (starts_with(c, "fb_filter=")) {
			if (fb_filter || end - c != 11 || (c[10] != '0' && c[10] != '1')) ok = 0;
			fb_filter = 1;
		} else if (starts_with(c, "fb_threads=")) {
			uint32_t n = 0;
			if (fb_threads || end - c <= 11) ok = 0;
			for (const char *v = c + 11; v < end && ok; v++) {
				if (*v < '0' || *v > '9' || n > 8) {
					ok = 0;
					break;
				}
				n = n * 10 + (uint32_t)(*v - '0');
			}
			if (n == 0 || n > 8) ok = 0;
			fb_threads = 1;
		} else if (starts_with(c, "fbscale=")) {
			if (fbscale || end - c != 9 || c[8] != '2') ok = 0;
			fbscale = 1;
		} else if (starts_with(c, "adreno=")) {
			uint32_t n = 0;
			if (adreno || end - c <= 7) ok = 0;
			for (const char *v = c + 7; v < end && ok; v++) {
				if (*v < '0' || *v > '9' || n > 22) {
					ok = 0;
					break;
				}
				n = n * 10 + (uint32_t)(*v - '0');
			}
			if (n == 0 || n > 22) ok = 0;
			adreno = 1;
		} else if (starts_with(c, "adreno_pause=")) {
			uint32_t n = 0;
			if (end - c <= 13) ok = 0;
			for (const char *v = c + 13; v < end && ok; v++) {
				if (*v < '0' || *v > '9' || n > 5000) {
					ok = 0;
					break;
				}
				n = n * 10 + (uint32_t)(*v - '0');
			}
			if (n > 5000) ok = 0;
		} else if (starts_with(c, "adreno_fine=")) {
			if (adreno_fine || end - c != 13 || c[12] != '1') ok = 0;
			adreno_fine = 1;
		} else if (starts_with(c, "adreno_return=")) {
			if (adreno_return || end - c != 15 || c[14] != '1') ok = 0;
			adreno_return = 1;
		}
		if (!ok) {
			print("UMI: unsupported boot argument at: %s\n", c);
			return 0;
		}
		c = end;
	}
	if ((adsp_on && !adsp_umi) || (sound && (!adsp_on || !adsp_umi)) || (adsp_on && adsp_step)) {
		print("UMI: audio tests require adsp=1 adsp_umi=1, without diagnostic steps\n");
		return 0;
	}
	if (adsp_step && (!adsp_umi || !adsp_return)) {
		print("UMI: ADSP diagnostics require adsp_umi=1 and adsp_return=1\n");
		return 0;
	}
	if (adreno && !adreno_return) {
		print("UMI: early GPU diagnostics require adreno_return=1\n");
		return 0;
	}
	if (gpu && adreno) {
		print("UMI: choose gpu=1 for iOS or adreno=N for a diagnostic\n");
		return 0;
	}
	if (metal && !gpu) {
		print("UMI: metal=1 requires gpu=1\n");
		return 0;
	}
	if (umi_wifi_step != umi_wifi_return || (umi_wifi_step && wifi_on)) {
		print("UMI: Wi-Fi diagnostics require umi_wifi_step=1..10 umi_wifi_return=1\n");
		return 0;
	}
	return 1;
}

static int
choose_window(const struct payload_info *pi)
{
	if (!umi_bootargs_ok(pi)) return 0;
	static uint8_t map_buf[65536];
	uint64_t map_size = sizeof(map_buf), map_key, desc_size;
	uint32_t desc_ver;
	uint64_t best_base = 0, best_size = 0;
	uint64_t pay_lo = payload_at, pay_hi = payload_at + PAYLOAD_MAX_SIZE;

	if (win_size != 0) {
		return 1;
	}
	if (EFI_ERROR(BS->get_memory_map(&map_size, map_buf, &map_key, &desc_size, &desc_ver))) {
		print("GetMemoryMap failed\n");
		return 0;
	}
	for (uint64_t off = 0; off < map_size; off += desc_size) {
		efi_memory_descriptor *d = (efi_memory_descriptor *)(map_buf + off);
		if (d->type != EfiConventionalMemory) {
			continue;
		}
		uint64_t lo = d->phys_start, hi = d->phys_start + (d->pages << 12);
		/* the payload sits in RAM that UEFI may consider free: stay clear of it */
		if (lo < pay_hi && hi > pay_lo) {
			if (pay_lo - lo > hi - pay_hi && pay_lo > lo) {
				hi = pay_lo;
			} else {
				lo = pay_hi;
			}
		}
		lo = (lo + BASE_ALIGN - 1) & ~(BASE_ALIGN - 1);
		hi &= ~(BASE_ALIGN - 1);
		if (hi > lo && hi - lo > best_size) {
			best_base = lo;
			best_size = hi - lo;
		}
	}
	print("largest free block %x size %x\n", best_base, best_size);
	if (pi->forced_base != 0) {
		best_base = pi->forced_base;
		best_size = mem_max;
	}
	if (best_size > mem_max) {
		best_size = mem_max;
	}
	/* UEFI stays alive while the kernel runs, so the kernel must own all of its window. */
	uint64_t claim = best_base;
	efi_status s = BS->allocate_pages(AllocateAddress, EfiLoaderData, best_size >> 12, &claim);
	print("phys window %x size %x, claim status %x\n", best_base, best_size, s);
	if (EFI_ERROR(s)) {
		return 0;
	}
	win_base = best_base;
	win_size = best_size;
	return 1;
}

/* The value of the kernel's argument NAME= (just past the '='), or NULL. */
static const char *
arg_of(const char *cmdline, const char *name)
{
	int len = 0;

	while (name[len] != 0) {
		len++;
	}
	for (const char *c = cmdline; *c; c++) {
		if ((c == cmdline || c[-1] == ' ') && starts_with(c, name)) {
			return c + len;
		}
	}
	return NULL;
}

/*
 * Which kind of run this is and what it allows, on the screen before the kernel takes it (the owner, 2026-11-02:
 * five fingers on Sensor Check's pad ended iOS, and nothing had said that a test run's way out was on). A test run
 * is one k40.py started, which always gives loader_return_after=; a release's (start.ps1) gives none.
 */
static void
say_kind_of_run(const char *cmdline)
{
	const char *after = arg_of(cmdline, "loader_return_after="), *usb = arg_of(cmdline, "usb="),
	    *fingers = arg_of(cmdline, "touch_exit=");

	if (after != NULL) {
		SAY("run: a TEST run (k40.py): back to this loader by itself after %d min\n", (int)(parse_number(after, 10) / 60));
	} else {
		SAY("run: the RELEASE (start.ps1): iOS until it is restarted\n");
	}
	SAY("run:   USB: %s\n", usb != NULL && *usb == '3' ? "an iPhone to the computer (tap Trust on the phone)" :
	    "this loader's -- the kernel's log, screenshots, the end of the run");
	SAY("run:   five fingers held 1.5 s: %s\n", fingers != NULL && *fingers == '0' ? "nothing" : "back to this loader");
	SAY("run:   iOS's Restart or Shut Down: back to this loader\n");
	SAY("run:   back to Android: %s\n", after != NULL ? "fastboot reboot once the run is over" :
	    "hold the power button about 10 s");
	/* (the owner, 2026-11-02: which switches this run has, on the screen too -- not only in the log) */
	SAY("run:   kernel arguments: %s\n", cmdline);
}

/*
 * Load and run the kernel from the payload. Returns when the kernel comes
 * back (panic, checkpoint, early exception); the combined log is staged and
 * written to the log partition. Returns 0 if the kernel could not be started.
 */
static int
run_kernel(int have_checkpoint, uint64_t checkpoint)
{
	static uint8_t map_buf[65536];
	uint64_t map_size, map_key, desc_size;
	uint32_t desc_ver;
	struct payload_info pi;

	if (!parse_payload(&pi, 1) || pi.kernel == NULL) {
		print("no kernel in payload\n");
		return 0;
	}
#if defined(LOADER_ALIOTH)
	alioth_usb_note();
#endif
	if (!have_checkpoint) {
		checkpoint = pi.checkpoint;
	}
	const uint8_t *kernel = pi.kernel;
	const struct mach_header_64 *mh = (const struct mach_header_64 *)kernel;
	if (mh->magic != MH_MAGIC_64) {
		print("kernel is not a 64-bit Mach-O\n");
		return 0;
	}

	/* --- kernel extent -------------------------------------------------- */
	uint64_t vm_lo = ~0ULL, vm_hi = 0, entry_va = 0;
	const struct load_command *lc = (const struct load_command *)(mh + 1);
	for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const uint8_t *)lc + lc->cmdsize)) {
		if (lc->cmd == LC_SEGMENT_64) {
			const struct segment_command_64 *sg = (const void *)lc;
			if (sg->vmsize == 0) {
				continue;
			}
			if (sg->vmaddr < vm_lo) {
				vm_lo = sg->vmaddr;
			}
			if (sg->vmaddr + sg->vmsize > vm_hi) {
				vm_hi = sg->vmaddr + sg->vmsize;
			}
		} else if (lc->cmd == LC_UNIXTHREAD) {
			/* cmd, cmdsize, flavor, count, x0..x28, fp, lr, sp, pc */
			entry_va = ((const uint64_t *)((const uint8_t *)lc + 16))[32];
		}
	}
	print("kernel va %x..%x entry %x\n", vm_lo, vm_hi, entry_va);
	if (vm_lo < KERNEL_VIRT_BASE + KERNEL_LINK_OFFSET || entry_va == 0) {
		print("unexpected kernel layout\n");
		return 0;
	}
	if (!choose_window(&pi)) {
		return 0;
	}

	uint64_t phys_base = win_base;
	uint64_t slide = phys_base - KERNEL_VIRT_BASE; /* pa = va + slide */
	uint64_t kern_lo = vm_lo + slide, kern_hi = (vm_hi + slide + PAGE_SIZE_MAX - 1) & ~(PAGE_SIZE_MAX - 1);
	/* The ramdisk must sit inside the kernel's static mapping, i.e. below topOfKernelData. */
	uint64_t rd_pa = kern_hi;
	uint64_t rd_size = (pi.ramdisk_size + PAGE_SIZE_MAX - 1) & ~(PAGE_SIZE_MAX - 1);
	int rd_resident = 0;
	/* A resident image next to a payload ramdisk: two disks (which is which is decided where the device tree is written). */
	uint64_t rd1_pa = 0, rd1_size = 0;

	if (pi.resident_rd != 0) {
		resident_rd_size = pi.resident_rd;
	}
	if (pi.resident != NULL && pi.resident_size != 0) {
		uint64_t res_pa = phys_base + RESIDENT_RD_OFFSET, n = pi.resident_size;

		/* the payload holding it must not lie where it goes (in QEMU both are ordinary RAM) */
		if (res_pa < payload_at + PAYLOAD_MAX_SIZE && payload_at < res_pa + n) {
			print("the resident image's place overlaps the payload: not booted\n");
			return 0;
		}
		memcpy((void *)res_pa, pi.resident, n);
		clean_dcache(res_pa, res_pa + n);
		resident_rd_size = n;
		print("resident image from the payload: %d bytes at pa %x\n", n, res_pa);
	}
	if (resident_rd_size != 0) {
		uint64_t res_pa = phys_base + RESIDENT_RD_OFFSET;
		uint64_t res_size = (resident_rd_size + PAGE_SIZE_MAX - 1) & ~(PAGE_SIZE_MAX - 1);

		if (kern_hi + rd_size > res_pa) {
			print("kernel and ramdisk overlap the resident image\n");
			return 0;
		}
		if (rd_size == 0) {
			rd_pa = res_pa;
			rd_size = res_size;
			rd_resident = 1;
		} else {
			rd1_pa = res_pa;
			rd1_size = res_size;
		}
	}
	/* everything up to topOfKernelData is the kernel's static region: it must cover both images */
	uint64_t dt_pa = rd1_size != 0 ? rd1_pa + rd1_size : rd_pa + rd_size;
	uint64_t dt_max = 0x10000;
	uint64_t ba_pa = dt_pa + dt_max;
	uint64_t top = ba_pa + PAGE_SIZE_MAX;

	if (win_size < top - phys_base + 0x4000000ULL) {
		print("not enough contiguous RAM\n");
		return 0;
	}

	/* --- load segments -------------------------------------------------- */
	lc = (const struct load_command *)(mh + 1);
	for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const uint8_t *)lc + lc->cmdsize)) {
		const struct segment_command_64 *sg = (const void *)lc;
		if (lc->cmd != LC_SEGMENT_64 || sg->vmsize == 0) {
			continue;
		}
		memset((void *)(sg->vmaddr + slide), 0, sg->vmsize);
		memcpy((void *)(sg->vmaddr + slide), kernel + sg->fileoff, sg->filesize);
	}
	print("kernel loaded at pa %x..%x\n", kern_lo, kern_hi);
	if (rd_resident) {
		print("resident ramdisk at pa %x size %x\n", rd_pa, rd_size);
	} else if (rd_size != 0) {
		memset((void *)rd_pa, 0, rd_size);
		memcpy((void *)rd_pa, pi.ramdisk, pi.ramdisk_size);
		print("ramdisk at pa %x size %x\n", rd_pa, rd_size);
	}
	if (rd1_size != 0) {
		print("resident image at pa %x size %x: it is the root (md0), the payload ramdisk is md1\n", rd1_pa, rd1_size);
	}

	say_kind_of_run(pi.cmdline);
	/* "bootcpu=N" among the kernel's arguments: run it on core N (see run_on_other_cpu) */
	uint64_t this_mpidr = READ_SYSREG(MPIDR_EL1) & 0xFFFFFF, kernel_mpidr = this_mpidr;
	/* "cpus=N" or "cpumask=M" there too: the kernel may have more cores than the one it starts on */
	int more_cores = 0, battery_requested = 0, ufs_requested = 0;
	/* "torch=N" (not 0) there too: the phone's flashlight is the kernel's (bsd/dev/hakios.torch.c) */
	int torch_requested = 0;
	/* "cam=5" there too: the phone's wide camera is iOS's (bsd/dev/hakios.camera.c) */
	int camera_requested = 0;
	/* "dt_baseband=1" there too: the tree says the phone has a modem (the SDX55, bsd/dev/alioth_mdm.c) -- see below */
	int baseband_requested = 0;
	int baseband_cc = 0;
	/* "dt_buttons=0" there too: no /buttons and /arm-io/multi-touch in the tree (see below; before 12-05) */
	int buttons_off = 0;
	/* (the loader stays for run after run: what the last run's arguments said must not hold for this one) */
	gamut_p3 = 0;
	/* a run that does not ask for writes does not get them, whatever an earlier run of this
	 * loader asked for (the loader stays resident across runs) */
	block_write_requested = 0;
	block_write_part = -1;
	block_write_first = BLOCK_WRITE_FIRST;
	blk_wfe = 0;
	dsu_newfs = 0;
	for (const char *c = pi.cmdline; *c; c++) {
		blk_wfe |= starts_with(c, "blk_wfe=1") && (c == pi.cmdline || c[-1] == ' ') && (c[9] == 0 || c[9] == ' ');
		/* (12-06, dsu_data.c) "dsu_newfs=1": a data area claimed this run is announced to the kernel (var_hfs_new=2) */
		dsu_newfs |= starts_with(c, "dsu_newfs=1") && (c == pi.cmdline || c[-1] == ' ') && (c[11] == 0 || c[11] == ' ');
		if (starts_with(c, "bootcpu=") && (c == pi.cmdline || c[-1] == ' ') && c[8] >= '0' && c[8] <= '7') {
			kernel_mpidr = (uint64_t)(c[8] - '0') << PLAT->core_shift;
		}
		more_cores |= (starts_with(c, "cpus=") || starts_with(c, "cpumask=")) && (c == pi.cmdline || c[-1] == ' ');
		battery_requested |= starts_with(c, "battery=1") && (c == pi.cmdline || c[-1] == ' ') &&
		    (c[9] == 0 || c[9] == ' ');
		torch_requested |= starts_with(c, "torch=") && (c == pi.cmdline || c[-1] == ' ') && c[6] >= '1' && c[6] <= '9';
		camera_requested |= starts_with(c, "cam=5") && (c == pi.cmdline || c[-1] == ' ') && (c[5] == 0 || c[5] == ' ');
		baseband_requested |= starts_with(c, "dt_baseband=1") && (c == pi.cmdline || c[-1] == ' ') &&
		    (c[13] == 0 || c[13] == ' ');
		buttons_off |= starts_with(c, "dt_buttons=0") && (c == pi.cmdline || c[-1] == ' ') &&
		    (c[12] == 0 || c[12] == ' ');
		{
			int cc = (starts_with(c, "mdm_cc=1") && (c == pi.cmdline || c[-1] == ' ') && (c[8] == 0 || c[8] == ' ')) ||
			         (starts_with(c, "pcie2_mhi=2") && (c == pi.cmdline || c[-1] == ' ') && (c[11] == 0 || c[11] == ' '));
			baseband_cc |= cc;
			baseband_requested |= cc;
		}
		gamut_p3 |= starts_with(c, "gamut=p3") && (c == pi.cmdline || c[-1] == ' ');
		if (starts_with(c, "ufs=") && (c == pi.cmdline || c[-1] == ' ') && c[4] >= '1' && c[4] <= '2' &&
		    (c[5] == 0 || c[5] == ' ')) {
			ufs_requested = c[4] - '0';
		}
		block_probe_requested |= starts_with(c, "ufs_probe=1") && (c == pi.cmdline || c[-1] == ' ');
		block_write_requested |= starts_with(c, "ufs_write=1") && (c == pi.cmdline || c[-1] == ' ') &&
		    (c[11] == 0 || c[11] == ' ');
		hc_requested |= starts_with(c, "ufs_native=") && (c == pi.cmdline || c[-1] == ' ') && c[11] >= '1' &&
		    c[11] <= '9';
	}
	if (battery_requested) {
		charger_start();
	}
	if (ufs_requested >= 2) {
		hc_init();              /* (ufs_native=: UEFI's transfer list kept, before anything reads) */
	}
	if (ufs_requested >= 1) {
		ufs_survey();
	}
	if (ufs_requested >= 2) {
		block_start();
	}
	if (checkpoint == CHECKPOINT_SELFTEST) {
		kernel_mpidr = this_mpidr;
	}

	/* where the kernel will show its signs of life, and how long it has said it will run */
	const struct kernel_live *kernel_live = NULL;
	uint64_t kernel_budget = 0;
	for (uint64_t *q = (uint64_t *)kern_lo; q < (uint64_t *)kern_hi; q++) {
		if (*q == KERNEL_LIVE_MAGIC) {
			kernel_live = (const struct kernel_live *)q;
			break;
		}
	}
	for (const char *c = pi.cmdline; *c; c++) {
		if (starts_with(c, "loader_return_after=")) {
			for (c += 20; *c >= '0' && *c <= '9'; c++) {
				kernel_budget = kernel_budget * 10 + (uint64_t)(*c - '0');
			}
			break;
		}
	}

	/* Give the kernel the address of our return stub and the checkpoint to stop at. */
	for (uint64_t *q = (uint64_t *)kern_lo; q < (uint64_t *)kern_hi; q++) {
		if (*q == 0x545352444C554E58ULL /* "XNULDRST" */) {
			q[1] = kernel_mpidr != this_mpidr ? (uint64_t)(uintptr_t)&other_cpu_return_stub :
			    (uint64_t)(uintptr_t)&loader_return_stub;
			q[2] = checkpoint;
			q[3] = slide;
			print("return slot patched at %x, checkpoint %d\n", (uint64_t)(uintptr_t)q, checkpoint);
			break;
		}
	}

	/* --- boot_args ------------------------------------------------------ */
	struct boot_args *ba = (struct boot_args *)ba_pa;
	memset(ba, 0, sizeof(*ba));
	ba->revision = 2;
	ba->version = 2;
	ba->virtBase = KERNEL_VIRT_BASE;
	ba->physBase = phys_base;
	ba->memSize = win_size;
	ba->memSizeActual = win_size;
	ba->topOfKernelData = top;
	/* any display the firmware has set up: the phone's panel, or QEMU's ramfb */
	if (SCREEN.base != 0) {
		/*
		 * v_display is how iBoot says "graphics mode": the kernel then keeps
		 * its text off the screen. A verbose boot (-v) wants the text.
		 */
		int verbose = 0;
		for (const char *c = pi.cmdline; *c; c++) {
			verbose |= starts_with(c, "-v") && (c[2] == ' ' || c[2] == 0) && (c == pi.cmdline || c[-1] == ' ');
		}
		ba->video.v_baseAddr = SCREEN.base;
		ba->video.v_display = verbose ? 0 : 1;
		ba->video.v_rowBytes = SCREEN.stride;
		ba->video.v_width = SCREEN.width;
		ba->video.v_height = SCREEN.height;
		ba->video.v_depth = 32;
	}
	/*
	 * No "-v" by default: on the phone the verbose console is a text
	 * framebuffer that scrolls 10 MB per line and slows boot to a crawl.
	 * The log comes back through the loader instead. Add -v via the
	 * payload's cmdline entry to watch the boot on screen.
	 */
	/*
	 * serial=3 sends the console to the UART. Where there is none it would
	 * only silence the screen; and a "serial=" in the payload's own
	 * arguments must win, which means ours must not come first.
	 */
	int own_serial = 0;
	for (const char *c = pi.cmdline; *c; c++) {
		own_serial |= starts_with(c, "serial=");
	}
	const char *base_cmdline = (PLAT->uart != 0 && !own_serial) ? "debug=0x8 serial=3 " : "debug=0x8 ";
	uint32_t n = 0;
	for (const char *c = base_cmdline; *c && n < KERNEL_LINE_LENGTH - 1; c++) {
		kernel_line[n++] = *c;
	}
	/* one processor unless the payload asks for more (of two "cpus=" the kernel takes the first) */
	if (!more_cores) {
		for (const char *c = "cpus=1 "; *c && n < KERNEL_LINE_LENGTH - 1; c++) {
			kernel_line[n++] = *c;
		}
	}
#if defined(LOADER_ALIOTH)
	/*
	 * "usb=2" with the kernel on another core: the USB controller is lent to the kernel (hakios.usb.c: a
	 * serial port for iOS) for the run. This link stops now, the kernel is told so ("usbfree=1"), and the
	 * link is started again when the kernel is back (alioth_usb_take_back()). Meanwhile the host sees
	 * the kernel's port instead of this one.
	 */
	usb_lent = 0;
	for (const char *c = pi.cmdline; *c; c++) {
		if (starts_with(c, "usb=") && (c == pi.cmdline || c[-1] == ' ') && c[4] >= '2' && c[4] <= '9' && kernel_mpidr != this_mpidr &&
		    USB != NULL && !usb_lent) {
			print("usb: lent to the kernel for this run (usb=%c): this link stops until the kernel is back\n", (uint64_t)c[4]);
			if (usb_own) {
				if (usb_own_powered()) {
					(void)dwc3_stop(usb_dwc);   /* (the loader's own link: the kernel's core takes it from scratch) */
				}
				usb_own_say_regs("lent to the kernel");
			} else {
				(void)USB->stop();
			}
			usb_connected = 0;
			usb_rx_queued = 0;
			usb_lent = 1;
			for (const char *a = "usbfree=1 "; *a && n < KERNEL_LINE_LENGTH - 1; a++) {
				kernel_line[n++] = *a;
			}
		}
	}
#endif
	/* the root is the first RAM disk unless the payload says otherwise */
	int own_root = 0;
	for (const char *c = pi.cmdline; *c; c++) {
		own_root |= starts_with(c, "rd=") && (c == pi.cmdline || c[-1] == ' ');
	}
	if (rd_size != 0 && !own_root) {
		for (const char *c = "rd=md0 "; *c && n < KERNEL_LINE_LENGTH - 1; c++) {
			kernel_line[n++] = *c;
		}
	}
	if (wdt_armed) {
		for (const char *c = "hv_wdt_pet=1 "; *c && n < KERNEL_LINE_LENGTH - 1; c++) {
			kernel_line[n++] = *c;
		}
	}
	/*
	 * Past 8 GB the kernel's virtual address space (48 GB, without ARM_LARGE_MEMORY) no longer holds it all: the
	 * physical aperture grows with the window, the compressor takes as much address space again (iOS: the pool is
	 * max_mem), the zone map is a fixed 24 GB, and the system image's 2.4 GB are mapped statically. With 11 GB the
	 * kernel stopped right after "Maximum number of VM swap files" (2026-11-02 04:17). A 4 GB pool (vm_compression_limit,
	 * in 16 KB pages) leaves the rest at least what 8 GB left it, and holds far more than jetsam lets apps reach.
	 */
	int own_compression = 0;
	for (const char *c = pi.cmdline; *c; c++) {
		own_compression |= starts_with(c, "vm_compression_limit=");
	}
	if (win_size > 0x200000000ULL && !own_compression) {
		for (const char *c = "vm_compression_limit=262144 "; *c && n < KERNEL_LINE_LENGTH - 1; c++) {
			kernel_line[n++] = *c;
		}
	}
#if defined(LOADER_ALIOTH)
	/* the display's scan-out slots in the firmware's memory (scan_slots_take), unless the payload names its own */
	int own_slots = 0;
	for (const char *c = pi.cmdline; *c; c++) {
		own_slots |= starts_with(c, "fb_slots_pa=");
	}
	scan_slots_take();
	if (scan_slots_n != 0 && !own_slots) {
		static const char hex[] = "0123456789abcdef";

		for (const char *c = "fb_slots_more="; *c && n < KERNEL_LINE_LENGTH - 1; c++) {
			kernel_line[n++] = *c;
		}
		if (n < KERNEL_LINE_LENGTH - 1) kernel_line[n++] = (char)('0' + scan_slots_n);
		for (const char *c = " fb_slots_pa=0x"; *c && n < KERNEL_LINE_LENGTH - 1; c++) {
			kernel_line[n++] = *c;
		}
		for (int shift = 60; shift >= 0 && n < KERNEL_LINE_LENGTH - 1; shift -= 4) {
			kernel_line[n++] = hex[(scan_slots_pa >> shift) & 0xf];
		}
		if (n < KERNEL_LINE_LENGTH - 1) kernel_line[n++] = ' ';
	}
	/* the USB host stack's DMA pool (otg_pool_take) for a kernel that may be a USB host, unless it names its own */
	if (otg_pool_wanted(pi.cmdline) && arg_of(pi.cmdline, "otg_pool_pa=") == NULL) {
		otg_pool_take();
		if (otg_pool_pa != 0) {
			static const char hex[] = "0123456789abcdef";

			for (const char *c = "otg_pool_pa=0x"; *c && n < KERNEL_LINE_LENGTH - 1; c++) {
				kernel_line[n++] = *c;
			}
			for (int shift = 60; shift >= 0 && n < KERNEL_LINE_LENGTH - 1; shift -= 4) {
				kernel_line[n++] = hex[(otg_pool_pa >> shift) & 0xf];
			}
			if (n < KERNEL_LINE_LENGTH - 1) kernel_line[n++] = ' ';
		}
	}
#endif
	if (block_enabled) {
		static const char prefix[] = "ufs_shared_pa=0x";
		static const char hex[] = "0123456789abcdef";
		uint64_t address = (uint64_t)(uintptr_t)&block_shared;

		for (const char *c = prefix; *c && n < KERNEL_LINE_LENGTH - 1; c++) {
			kernel_line[n++] = *c;
		}
		for (int shift = 60; shift >= 0 && n < KERNEL_LINE_LENGTH - 1; shift -= 4) {
			kernel_line[n++] = hex[(address >> shift) & 0xf];
		}
		if (n < KERNEL_LINE_LENGTH - 1) kernel_line[n++] = ' ';
	}
	if (block_enabled && df_state > 0 && df_map.magic != 0) {
		/* darwin as a file: where its map is, for the kernel's own UFS driver (darwinfile.c) */
		static const char prefix[] = "darwin_map_pa=0x";
		static const char hex[] = "0123456789abcdef";
		uint64_t address = (uint64_t)(uintptr_t)&df_map;

		for (const char *c = prefix; *c && n < KERNEL_LINE_LENGTH - 1; c++) {
			kernel_line[n++] = *c;
		}
		for (int shift = 60; shift >= 0 && n < KERNEL_LINE_LENGTH - 1; shift -= 4) {
			kernel_line[n++] = hex[(address >> shift) & 0xf];
		}
		if (n < KERNEL_LINE_LENGTH - 1) kernel_line[n++] = ' ';
	}
	if (battery_requested) {
		static const char prefix[] = "battery_shared_pa=0x";
		static const char hex[] = "0123456789abcdef";
		uint64_t address = (uint64_t)(uintptr_t)&charger_shared;

		for (const char *c = prefix; *c && n < KERNEL_LINE_LENGTH - 1; c++) {
			kernel_line[n++] = *c;
		}
		for (int shift = 60; shift >= 0 && n < KERNEL_LINE_LENGTH - 1; shift -= 4) {
			kernel_line[n++] = hex[(address >> shift) & 0xf];
		}
		if (n < KERNEL_LINE_LENGTH - 1) kernel_line[n++] = ' ';
	}
	/* (12-06, dsu_data.c; dsu_newfs=1) the data area was new and claimed this run: init makes its HFS+ volume (once) */
	if (dd_claimed_now && dsu_newfs) {
		for (const char *c = "var_hfs_new=2 "; *c && n < KERNEL_LINE_LENGTH - 1; c++) {
			kernel_line[n++] = *c;
		}
		dd_claimed_now = 0;
	}
	const char *cut = pi.cmdline;
	for (; *cut && n < KERNEL_LINE_LENGTH - 1; cut++) {
		kernel_line[n++] = *cut;
	}
	if (*cut) {
		/* (the payload's own come last: what does not fit is lost, and said) */
		SAY("run: THE KERNEL'S ARGUMENTS ARE LONGER THAN %d CHARACTERS: cut before \"%s\"\n", (uint64_t)(KERNEL_LINE_LENGTH - 1), cut);
	}
	kernel_line[n] = 0;
	/*
	 * boot_args holds BOOT_LINE_LENGTH - 1 characters: a longer line is cut there where an argument ends (a kernel that
	 * only reads boot_args loses the last ones whole, not wifi_mac= less its last digit as on 2026-11-09), and all of it
	 * goes to the device tree too, /chosen "alioth-boot-args", which the device's kernel parses instead
	 * (pexpert/arm/pe_bootargs.c in overlays/xnu)
	 */
	uint32_t kept = n;
	if (kept > BOOT_LINE_LENGTH - 1) {
		kept = BOOT_LINE_LENGTH - 1;
		while (kept > 0 && kernel_line[kept] != ' ') {
			kept--;
		}
	}
	memcpy(ba->commandLine, kernel_line, kept);
	ba->commandLine[kept] = 0;

	/* --- device tree ---------------------------------------------------- */
	const struct platform *plat = PLAT;
	struct dt_writer w = { .base = (uint8_t *)dt_pa, .cur = (uint8_t *)dt_pa, .depth = 0 };
	uint64_t cntfrq = READ_SYSREG(CNTFRQ_EL0);
	uint64_t ranges[3] = { 0, plat->io_base, plat->io_size };
	uint64_t reg2[2];
	uint8_t seed[64];

	for (unsigned i = 0; i < sizeof(seed); i++) {
		seed[i] = (uint8_t)(READ_SYSREG(CNTVCT_EL0) >> (i & 7)) ^ (uint8_t)(i * 37);
	}

	dt_begin(&w, "device-tree");
	/*
	 * The identity is the iPhone's (model, compatible, target-type ...): iOS user space looks
	 * its device up by these, and its files -- the dyld shared cache to begin with -- are
	 * those of that phone. XNU itself does not care; the hardware is described further down.
	 */
	dt_identity(&w, identity_root, sizeof(identity_root) / sizeof(identity_root[0]), identity_root_data);
	dt_prop_str(&w, "platform-name", "t8015");
	/* what iBoot takes from the factory configuration of a real phone; fixed size fields */
	const char *serial = PLAT == &platform_alioth ? "ALI0REDMIK40" : PLAT == &platform_umi ? "UMI0XIAOMI10" : "RDW00POCOX5P";
	const char *mlb_serial = PLAT == &platform_alioth ? "ALI0REDMIK40MLB00" :
	    PLAT == &platform_umi ? "UMI0XIAOMI10MLB00" : "RDW00POCOX5PMLB00";
	dt_prop_padded(&w, "serial-number", serial, 32);
	dt_prop_padded(&w, "mlb-serial-number", mlb_serial, 32);
	dt_prop_padded(&w, "model-number", "MQAC2", 32);
	dt_prop_padded(&w, "region-info", "LL/A", 32);
	dt_prop_padded(&w, "regulatory-model-number", "A1865", 32);
	dt_prop_u32(&w, "#address-cells", 2);
	dt_prop_u32(&w, "#size-cells", 2);

	dt_begin(&w, "chosen");
	dt_prop(&w, "random-seed", seed, sizeof(seed));
	/* a line longer than boot_args holds: all of it (see kernel_line above) */
	if (n > BOOT_LINE_LENGTH - 1) {
		dt_prop_str(&w, "alioth-boot-args", kernel_line);
	}
	dt_prop_u64(&w, "dram-base", phys_base);
	dt_prop_u64(&w, "dram-size", win_size);
	dt_prop_u32(&w, "debug-enabled", 1);
	/* what MobileGestalt answers "main screen scale" from: 3 device pixels per point */
	dt_prop_str(&w, "hakios-board", plat->name);
	dt_prop_u32(&w, "display-scale", 3);
	dt_prop_u32(&w, "display-rotation", 0);
	/* how the kernel is to ask the firmware for more cores (PSCI) */
	dt_prop_str(&w, "psci-method", plat->psci_hvc ? "hvc" : "smc");
	/* the time now, by the firmware's clock (the kernel has no real-time clock driver) */
	uint64_t epoch = firmware_epoch();
	if (epoch != 0) {
		dt_prop_u64(&w, "boot-epoch", epoch);
	}
	/*
	 * More of what iBoot reports about the phone. MobileGestalt builds the device identifier
	 * (UDID) from the serial number, the chip ID and the two addresses; when one is missing it
	 * asks its helper for the factory data, is refused and waits forever (and lsd with it).
	 */
	uint8_t wifi_address[6] = { 0x02, 0x52, 0x44, 0x57, 0x00, 0x01 };
	static const uint8_t bluetooth_address[6] = { 0x02, 0x52, 0x44, 0x57, 0x00, 0x02 };
	/*
	 * With "wifi_mac=AA:BB:CC:DD:EE:FF" the radio's own address (the one the kernel gives the radio, the one an
	 * access point sees): what Settings > Wi-Fi > the network shows as "Wi-Fi Address" (MobileGestalt reads
	 * this property), instead of the made-up one.
	 */
	for (const char *c = pi.cmdline; *c; c++) {
		if (starts_with(c, "wifi_mac=") && (c == pi.cmdline || c[-1] == ' ')) {
			uint8_t parsed[6];
			const char *p = c + 9;
			int good = 1;

			for (int i = 0; i < 6 && good; i++) {
				int v = 0;

				for (int k = 0; k < 2; k++, p++) {
					int d = *p >= '0' && *p <= '9' ? *p - '0' : *p >= 'a' && *p <= 'f' ? *p - 'a' + 10 :
					    *p >= 'A' && *p <= 'F' ? *p - 'A' + 10 : -1;

					good &= d >= 0;
					v = v * 16 + (d >= 0 ? d : 0);
				}
				parsed[i] = (uint8_t)v;
				if (i < 5) {
					good &= *p == ':';
					p++;
				}
			}
			if (good) {
				memcpy(wifi_address, parsed, sizeof(wifi_address));
			}
		}
	}
	static const uint8_t manifest_hash[48] = { 0x72, 0x65, 0x64, 0x77, 0x6f, 0x6f, 0x64 };
	static const uint8_t no_behavior[16];
	dt_prop_u64(&w, "unique-chip-id", 0x000052445730001ULL);
	dt_prop_u32(&w, "chip-id", 0x8015);
	dt_prop_u32(&w, "board-id", 0x06);
	dt_prop(&w, "mac-address-wifi0", wifi_address, sizeof(wifi_address));
	dt_prop(&w, "mac-address-bluetooth0", bluetooth_address, sizeof(bluetooth_address));
	dt_prop(&w, "boot-manifest-hash", manifest_hash, sizeof(manifest_hash));
	dt_prop(&w, "software-behavior", no_behavior, sizeof(no_behavior));
	dt_prop_str(&w, "firmware-version", "iBoot-8422.100.650");
	dt_prop_u32(&w, "certificate-production-status", 1);
	dt_prop_u32(&w, "certificate-security-mode", 1);
	dt_prop_u32(&w, "effective-production-status-ap", 1);
	dt_prop_u32(&w, "effective-security-mode-ap", 1);
	dt_prop_u32(&w, "secure-boot", 1);
	dt_prop_u32(&w, "production-cert", 1);
	dt_prop_u32(&w, "development-cert", 0);
	dt_prop_u32(&w, "embedded-panic-log-size", PANIC_LOG_SIZE);
	/* An empty but well-formed NVRAM image: IOKit refuses to start without it. */
	static uint8_t nvram_image[NVRAM_BANK_SIZE];
	build_nvram_image(nvram_image);
	dt_prop_u32(&w, "nvram-bank-size", NVRAM_BANK_SIZE);
	dt_prop_u32(&w, "nvram-bank-count", 1);
	dt_prop_u32(&w, "nvram-current-bank", 0);
	dt_prop(&w, "nvram-proxy-data", nvram_image, sizeof(nvram_image));
	dt_begin(&w, "memory-map");
	/*
	 * "RAMDisk" becomes /dev/md0, the root (the kernel and launchd treat
	 * only md0 as a RAM disk boot); "RAMDisk1" becomes /dev/md1. With both
	 * images present the big resident one is the root and the payload's
	 * small one is the second disk.
	 */
	if (rd_size != 0 || rd1_size != 0) {
		uint64_t first[2] = { rd1_size != 0 ? rd1_pa : rd_pa, rd1_size != 0 ? rd1_size : rd_size };
		dt_prop(&w, "RAMDisk", first, sizeof(first));
	}
	if (rd_size != 0 && rd1_size != 0) {
		uint64_t second[2] = { rd_pa, rd_size };
		dt_prop(&w, "RAMDisk1", second, sizeof(second));
	}
	dt_end(&w);
	if (more_cores && plat->timeout_scale != 0) {
		/* multiplies every "machine timeout" of the kernel (machine_timeout_init_with_suffix()) */
		dt_begin(&w, "machine-timeouts");
		dt_prop_u32(&w, "global-scale", plat->timeout_scale);
		dt_end(&w);
	}
	dt_end(&w);

	/*
	 * What iBoot's device tree tells the kernel to do unless told otherwise. The compressor: an
	 * embedded kernel left to itself keeps it for the freezer alone, and with nothing being
	 * compressed the memory is gone twice as fast (2 = VM_PAGER_COMPRESSOR_NO_SWAP, as on a phone).
	 */
	dt_begin(&w, "defaults");
	dt_prop_u32(&w, "kern.vm_compressor", 2);
	dt_end(&w);

	/*
	 * (2026-12-05) The buttons, as MobileGestalt reads them: home-button-type 2 -- no Home button, as on the iPhone X.
	 * Without the node HomeButtonType was 0, and Accessibility (a Home Button pane, no Side Button one), Siri's
	 * settings and others took this phone for one with a Home button (work/notes/capabilities-1205.md). Not
	 * opposed-power-vol-buttons: the K40's side button and volume keys are on one edge (IsPwrOpposedVol stays NO);
	 * no ringer switch. No compatible: nothing matches it. dt_buttons=0: left out.
	 */
	if (!buttons_off) {
		dt_begin(&w, "buttons");
		dt_prop_u32(&w, "home-button-type", 2);
		dt_end(&w);
	}

	/* the product: screen class, artwork scale, name ... as on the real phone */
	dt_begin(&w, "product");
	dt_identity(&w, identity_product, sizeof(identity_product) / sizeof(identity_product[0]), identity_product_data);
	if (baseband_cc) {
		dt_prop_str(&w, "baseband-chipset", "mav17");
	}
	/*
	 * and its haptics: "closed-loop" (MobileGestalt's DeviceSupportsClosedLoopHaptics) makes iOS play
	 * its vibrations and feedbacks as waveforms on the "Actuator" audio device (the audio plug-in
	 * hands them to the kernel's motor driver); without it iOS looks for an IOKit vibration motor
	 * that the iPhone X does not have, and nothing vibrates.
	 */
	dt_begin(&w, "haptics");
	dt_identity(&w, identity_haptics, sizeof(identity_haptics) / sizeof(identity_haptics[0]), identity_haptics_data);
	dt_end(&w);
	/*
	 * and of its camera what is here: with torch=N the flash (MobileGestalt's camera-flash; without
	 * it Control Center has no flashlight); with cam=5 the node itself, for a camera there is (with it
	 * MobileGestalt's video-camera). The rest of the iPhone's camera is not here, nor said to be.
	 */
	if (torch_requested || camera_requested) {
		dt_begin(&w, "camera");
		if (torch_requested) {
			dt_identity_one(&w, identity_camera, sizeof(identity_camera) / sizeof(identity_camera[0]), identity_camera_data, "flash");
		}
		dt_end(&w);
	}
	dt_end(&w);

	/* IOKit publishes its NVRAM object on this node; without it IOKit asserts. */
	dt_begin(&w, "options");
	dt_end(&w);

	/* Panic log region: RAM outside XNU's window (tail of the payload reservation). */
	uint64_t pram_reg[2] = { PANIC_LOG_BASE, PANIC_LOG_SIZE };
	memset((void *)PANIC_LOG_BASE, 0, PANIC_LOG_SIZE);
	dt_begin(&w, "pram");
	dt_prop(&w, "reg", pram_reg, sizeof(pram_reg));
	dt_end(&w);

	/*
	 * The processors. The first is the one the kernel starts on. With "cpus=N" in its
	 * arguments the kernel takes that one and the next N-1 of this list and starts them
	 * itself (PSCI CPU_ON); "cpumask=M" picks by position, bit 0 being the first. So the
	 * order matters: after the boot core come those whose numbers are nearest to its own
	 * (on the phone, where the kernel boots on the biggest core, 7: the other big ones
	 * 6, 5, 4, then the small ones 3, 2, 1). Only cores that are off are listed: the one
	 * this loader stays on while it watches is not the kernel's, nor any the firmware runs.
	 */
	uint64_t cpu_mpidr[8] = { kernel_mpidr };
	int cpu_count = 1, boot_core = (int)(kernel_mpidr >> plat->core_shift);

	if (more_cores) {
		for (int distance = 1; distance < plat->cores; distance++) {
			for (int side = 0; side < 2; side++) {
				int core = side == 0 ? boot_core + distance : boot_core - distance;
				uint64_t mpidr = (uint64_t)core << plat->core_shift;
				int64_t state;

				if (core < 0 || core >= plat->cores || mpidr == this_mpidr) {
					continue;
				}
				state = psci_call(PSCI_AFFINITY_INFO, mpidr, 0, 0);
				if (state == 1 || state == PSCI_NOT_SUPPORTED) {
					cpu_mpidr[cpu_count++] = mpidr;
				} else if (state >= 0) {
					print("core %x is not off (the firmware says %d): not the kernel's to take\n", mpidr, (uint64_t)state);
				}
			}
		}
		print("cores for the kernel, in the order it takes them:");
		for (int i = 0; i < cpu_count; i++) {
			print(" %x", cpu_mpidr[i]);
		}
		print("\n");
	}

	dt_begin(&w, "cpus");
	for (int i = 0; i < cpu_count; i++) {
		char name[5] = { 'c', 'p', 'u', (char)('0' + i), 0 };

		dt_begin(&w, name);
		dt_prop_str(&w, "device_type", "cpu");
		dt_prop_str(&w, "state", i == 0 ? "running" : "waiting");
		dt_prop_u32(&w, "reg", (uint32_t)cpu_mpidr[i]);
		dt_prop_u32(&w, "cpu-id", (uint32_t)i);
		dt_prop_u64(&w, "timebase-frequency", cntfrq);
		dt_prop_u64(&w, "fixed-frequency", cntfrq);
		dt_prop_u64(&w, "clock-frequency", 1800000000ULL);
		dt_prop_u64(&w, "bus-frequency", 100000000ULL);
		dt_prop_u64(&w, "memory-frequency", 100000000ULL);
		dt_prop_u64(&w, "peripheral-frequency", 24000000ULL);
		if (plat->small_cores & (1u << ((cpu_mpidr[i] >> plat->core_shift) & 31))) {
			dt_prop_u32(&w, "small-core", 1);
		}
		dt_end(&w);
	}
	dt_end(&w);

	dt_begin(&w, "arm-io");
	dt_prop_str(&w, "device_type", plat->name);
	dt_prop(&w, "ranges", ranges, sizeof(ranges));
	dt_prop_u32(&w, "#address-cells", 2);
	dt_prop_u32(&w, "#size-cells", 2);
	/*
	 * With cam=5, where MobileGestalt looks for the cameras (IODeviceTree:/arm-io/isp, its still-camera and
	 * rear-facing-camera, by which SpringBoard shows Camera.app): the iPhone's ISP node, of its
	 * properties only the camera at the back. Neither a compatible nor a device_type: no driver matches it.
	 */
	if (camera_requested) {
		dt_begin(&w, "isp");
		dt_prop_u32(&w, "camera-rear", 1);
		dt_end(&w);
	}
	/*
	 * (2026-12-05) The touch screen, where MobileGestalt's DeviceSupportsTapToWake looks (a node named multi-touch
	 * anywhere under arm-io; ttw-supported there = yes): SpringBoard's Tap to Wake controller and Settings' row go by
	 * it. The port follows the switch itself (libhakios.dylib: backboardd's TouchDetectionMode). Not force-supported:
	 * that is 3D Touch. No compatible: nothing matches it. dt_buttons=0: left out too.
	 */
	if (!buttons_off) {
		dt_begin(&w, "multi-touch");
		dt_prop(&w, "ttw-supported", "", 0);
		dt_end(&w);
	}
	/*
	 * With dt_baseband=1 (2026-11-14, plan B4): the phone has a modem -- the SDX55 behind PCIe 2, which the kernel boots
	 * (alioth_mdm.c) -- and iOS finds that out from the tree: MobileGestalt's HasBaseband / cellular-data, by which
	 * Settings shows its Cellular pane, are false without a "baseband" node (the OnePlus 8 Pro port, the same modem,
	 * found this; which name and place iOS matches is not known, so as there: here under arm-io and at the root).
	 * Off by default: no CommCenter runs here (mkjobs DENY), so iOS would be told of a modem nothing speaks for.
	 */
	if (baseband_requested) {
		static const uint32_t baseband_config[10] = { 250, 500, 18500, 1000, 100, 100, 131, 37, 20, 100 };
		dt_begin(&w, "baseband");
		dt_prop_str(&w, "device_type", "baseband");
		dt_prop_str(&w, "compatible", baseband_cc ? "baseband,n41" : "baseband,sdx55");
		if (baseband_cc) {
			dt_prop_u32(&w, "class", 3);
			dt_prop(&w, "config", baseband_config, sizeof(baseband_config));
		}
		dt_end(&w);
	}
	dt_begin(&w, "gic");
	dt_prop_str(&w, "device_type", "interrupt-controller");
	dt_prop_str(&w, "compatible", "arm,gic-v3");
	uint64_t gic_reg[4] = { plat->gic_dist - plat->io_base, 0x10000, plat->gic_redist - plat->io_base, 0x100000 };
	dt_prop(&w, "reg", gic_reg, sizeof(gic_reg));
	dt_end(&w);
	if (plat->uart != 0) {
		dt_begin(&w, "uart0");
		dt_prop_str(&w, "device_type", "uart");
		dt_prop_str(&w, "compatible", "arm,pl011");
		reg2[0] = plat->uart - plat->io_base;
		reg2[1] = 0x1000;
		dt_prop(&w, "reg", reg2, sizeof(reg2));
		dt_prop_u32(&w, "boot-console", 1);
		dt_end(&w);
	}
	dt_end(&w);

	if (baseband_requested) {
		static const uint32_t baseband_config[10] = { 250, 500, 18500, 1000, 100, 100, 131, 37, 20, 100 };
		dt_begin(&w, "baseband");               /* (and at the root: see arm-io's) */
		dt_prop_str(&w, "device_type", "baseband");
		dt_prop_str(&w, "compatible", baseband_cc ? "baseband,n41" : "baseband,sdx55");
		if (baseband_cc) {
			dt_prop_u32(&w, "class", 3);
			dt_prop(&w, "config", baseband_config, sizeof(baseband_config));
		}
		dt_end(&w);
	}
	dt_end(&w);

	uint32_t dt_len = (uint32_t)(w.cur - w.base);
	ba->deviceTreeP = dt_pa - slide;
	ba->deviceTreeLength = dt_len;
	print("device tree %x len %x, boot_args %x, top %x\n", dt_pa, (uint64_t)dt_len, ba_pa, top);
	print("cmdline: %s\n", kernel_line);
	if (n > BOOT_LINE_LENGTH - 1) {
		print("cmdline: %d characters: boot_args holds the first %d, /chosen alioth-boot-args all of them\n", (uint64_t)n,
		    (uint64_t)kept);
	}
	if (kernel_mpidr != this_mpidr) {
		print("the kernel will run on core %x (this is core %x)\n", kernel_mpidr, this_mpidr);
	}
	print("jumping to %x\n", entry_va + slide);
	flush_log();
	/* From here on the kernel feeds the watchdog (boot-arg hv_wdt_pet, see loader_return.c in XNU). */
	wdt_set_ms(60000);

	/* --- hand off (UEFI is left resident, see loader_save_ctx) ------------ */
	if (loader_save_ctx() == 0) {
		/*
		 * On real hardware (under the Qualcomm hypervisor) dirty data-cache
		 * lines do not survive the MMU-off round trip. UEFI stays resident,
		 * so everything it owns must be written back to RAM first: clean
		 * every allocated region in the memory map, then this stack again.
		 */
		map_size = sizeof(map_buf);
		if (!EFI_ERROR(BS->get_memory_map(&map_size, map_buf, &map_key, &desc_size, &desc_ver))) {
			for (uint64_t off = 0; off < map_size; off += desc_size) {
				efi_memory_descriptor *d = (efi_memory_descriptor *)(map_buf + off);
				/* loader/boot-services/runtime code and data, ACPI tables; XNU's own window is handled below */
				if (d->phys_start >= win_base && d->phys_start < win_base + win_size) {
					continue;
				}
				if ((d->type >= 1 && d->type <= 6) || d->type == 9 || d->type == 10) {
					clean_dcache(d->phys_start, d->phys_start + (d->pages << 12));
				}
			}
		}
		uint64_t sp_now = (uint64_t)(uintptr_t)__builtin_frame_address(0);
		clean_dcache(sp_now - 0x2000, sp_now + 0x2000);
		flush_dcache(phys_base, top);
		if (checkpoint == CHECKPOINT_SELFTEST) {
			/* Do not enter the kernel at all: exercise only the return path. */
			jump_to_kernel((uint64_t)(uintptr_t)&loader_return_stub, 0);
		}
		if (kernel_mpidr != this_mpidr) {
			int64_t status = run_on_other_cpu(kernel_mpidr, entry_va + slide, ba_pa, kernel_live, slide, kernel_budget);

			wdt_set_ms(WDT_BITE_MS);
			if (status == OTHER_CPU_HUNG) {
				/* on the screen too: the step after which a loader that goes no further stopped is then known */
				SAY("run: THE KERNEL STOPPED: no sign of life for %d s; heartbeat %d, last moved %d s into the run\n",
				    (uint64_t)SILENCE_SECONDS, run_beat, (run_beat_at - run_started) / READ_SYSREG(CNTFRQ_EL0));
				SAY("run: taking back the storage and the USB controllers\n");
			}
			if (status != 0) {
				/* a kernel that hung may have left its own transfer list in the controller */
				hc_take_back(status == OTHER_CPU_HUNG ? "the kernel hung" : "the kernel did not start");
#if defined(LOADER_ALIOTH)
				alioth_usb_take_back();         /* (and the USB controller, if it was lent: the host needs this link back) */
#endif
			}
			if (status == OTHER_CPU_HUNG) {
				/* the kernel still has that core; what it logged can be had all the same */
				print("THE KERNEL HUNG on core %x: no sign of life for %d seconds; its log follows\n", kernel_mpidr,
				    (uint64_t)SILENCE_SECONDS);
				SAY("run: the controllers are back; the kernel's log can be fetched (oem log)\n");
				set_result("hung", loader_ctx[CTX_LOG_LEN], 0);
				write_logs((const char *)loader_ctx[CTX_LOG_PA], loader_ctx[CTX_LOG_LEN]);
				return 1;
			} else if (status != 0) {
				/* the kernel was told it would be on that core (return path, device tree): no second try */
				if (status == OTHER_CPU_NOT_STARTED) {
					print("core %x was started but never arrived\n", kernel_mpidr);
				} else {
					print("core %x did not start: PSCI error %d\n", kernel_mpidr, (uint64_t)-status);
				}
				set_result("no-such-core", (uint64_t)(status < 0 ? -status : status), 0);
				write_logs(NULL, 0);
				return 1;
			}
		} else {
			jump_to_kernel(entry_va + slide, ba_pa);
		}
	}

	/* --- the kernel came back ------------------------------------------- */
	wdt_set_ms(WDT_BITE_MS);
	hc_take_back("the kernel came back");   /* before anything here touches the storage */
#if defined(LOADER_ALIOTH)
	alioth_usb_take_back();                 /* the link restarted if the kernel drove the USB controller (usb=2) */
#endif
	if (hc_known) {
		flush_dcache((uint64_t)(uintptr_t)&block_shared.kernel_native,
		    (uint64_t)(uintptr_t)&block_shared.kernel_native + sizeof(block_shared.kernel_native));
		print("ufs: the kernel put its own list in %d times and took it out %d times\n",
		    (uint64_t)block_shared.kernel_native.switched_in, (uint64_t)block_shared.kernel_native.switched_out);
	}
	if (block_write_requested) {
		print("ufs: %d writes into darwin, %d bytes, read back the same; %d refused\n", block_writes,
		    block_write_bytes, block_writes_refused);
	}
	/* ... and its other cores should all be off again: the next kernel cannot start one that is not */
	for (int i = 1; i < cpu_count; i++) {
		int64_t state = psci_call(PSCI_AFFINITY_INFO, cpu_mpidr[i], 0, 0);

		if (state != 1 && state != PSCI_NOT_SUPPORTED) {
			print("THE KERNEL LEFT CORE %x RUNNING (the firmware says %d): restart before running another\n", cpu_mpidr[i],
			    (uint64_t)state);
		}
	}
	recording_data = NULL;
	recording_len = 0;
	/* (and only from a kernel that had relocated itself: one back from an early checkpoint has its fixup chains there) */
	if (kernel_live != NULL && live_ptr_ok(kernel_live->recording, slide) && checkpoint != CHECKPOINT_SELFTEST) {
		const uint64_t *recording = (const uint64_t *)(kernel_live->recording + slide);

		if (recording[0] != 0 && recording[1] > 24 && recording[1] <= (1ULL << 30)) {
			recording_data = (const char *)recording[0];
			recording_len = recording[1];
			print("the kernel left a screen recording: %d bytes at %x\n", recording_len, recording[0]);
		}
	}
	sound_data = NULL;
	sound_len = 0;
	if (kernel_live != NULL && kernel_live->magic2 == KERNEL_LIVE_MAGIC2 && live_ptr_ok(kernel_live->sound, slide) &&
	    checkpoint != CHECKPOINT_SELFTEST) {
		const uint64_t *sound = (const uint64_t *)(kernel_live->sound + slide);

		if (sound[0] != 0 && sound[1] > 24 && sound[1] <= (1ULL << 30)) {
			sound_data = (const char *)sound[0];
			sound_len = sound[1];
			print("the kernel left a sound recording: %d bytes at %x\n", sound_len, sound[0]);
		}
	}
	const char *klog = (const char *)loader_ctx[CTX_LOG_PA];
	uint64_t klog_len = loader_ctx[CTX_LOG_LEN];
	uint64_t reason = loader_ctx[CTX_REASON];
	if (checkpoint == CHECKPOINT_SELFTEST) {
		print("return-path self test passed\n");
		set_result("selftest-ok", 0, 0);
		klog = NULL;
		klog_len = 0;
	} else {
		print("kernel returned: log at %x, %d bytes\n", (uint64_t)(uintptr_t)klog, klog_len);
		if (reason == 2) {
			print("STOPPED AT CHECKPOINT %d\n", loader_ctx[CTX_ESR]);
			set_result("checkpoint", loader_ctx[CTX_ESR], 0);
		} else if (reason == 1) {
			print("EARLY KERNEL EXCEPTION: esr=%x elr=%x far=%x lr=%x sp=%x\n", loader_ctx[CTX_ESR], loader_ctx[CTX_ELR],
			    loader_ctx[CTX_FAR], loader_ctx[CTX_LR], loader_ctx[CTX_KSP]);
			print("  (pa-va slide %x: subtract it from physical addresses to symbolicate)\n", slide);
			set_result("early-exception", 0, loader_ctx[CTX_ELR]);
			klog_len = klog_len > (1u << 20) ? 0 : klog_len;
		} else {
			set_result("returned", klog_len, 0);
		}
	}
	write_logs(klog, klog_len);
	return 1;
}

/* ------------------------------------------------------------------------ */
/* USB command channel: a small fastboot-protocol server.                    */
/*                                                                          */
/* Host side (stock `fastboot` tool):                                        */
/*   fastboot stage payload.bin    download a new "XNUP" payload            */
/*   fastboot oem run [N]          run its kernel (optionally stop at N)    */
/*   fastboot getvar result        blocks until the kernel is back          */
/*   fastboot get_staged log.txt   fetch loader + kernel log                */
/*   fastboot oem hang             stop petting the watchdog (test)         */
/*   fastboot oem verify           CRC-32 of the last download (INFO line)  */
/*   fastboot reboot               cold reset                               */
/*   fastboot oem help             every command, a line each (fb_help)     */
/*   fastboot getvar all           every variable (fb_getvar_all)           */

#define USB_EP_OUT   0x01
#define USB_EP_IN    0x81
#define USB_CHUNK    (1024 * 1024)

static usb_device_protocol *USB;
static int download_to_ramdisk;     /* set by "oem ramdisk" for the one download that follows */
static uint64_t last_download_at, last_download_len;     /* the last download that came whole ("oem verify") */
static uint8_t *usb_rx_buf, *usb_tx_buf;
static int usb_connected;

static const uint8_t usb_dev_desc[18] = { 18, 1, 0x10, 0x02, 0, 0, 0, 64, 0xd1, 0x18, 0x0d, 0xd0, 0x00, 0x01, 1, 2, 3, 1 };
static const uint8_t usb_ss_dev_desc[18] = { 18, 1, 0x00, 0x03, 0, 0, 0, 9, 0xd1, 0x18, 0x0d, 0xd0, 0x00, 0x01, 1, 2, 3, 1 };
static const uint8_t usb_cfg_desc[32] = {
	9, 2, 32, 0, 1, 1, 0, 0x80, 0x50,
	9, 4, 0, 0, 2, 0xff, 0x42, 0x03, 4,   /* fastboot interface */
	7, 5, USB_EP_IN, 2, 0x00, 0x02, 0,
	7, 5, USB_EP_OUT, 2, 0x00, 0x02, 0,
};
static const uint8_t usb_ss_cfg_desc[44] = {
	9, 2, 44, 0, 1, 1, 0, 0x80, 0x10,
	9, 4, 0, 0, 2, 0xff, 0x42, 0x03, 4,
	7, 5, USB_EP_IN, 2, 0x00, 0x04, 0,   6, 0x30, 4, 0, 0, 0,
	7, 5, USB_EP_OUT, 2, 0x00, 0x04, 0,  6, 0x30, 4, 0, 0, 0,
};
static const uint8_t usb_qualifier[10] = { 10, 6, 0x00, 0x02, 0xff, 0xff, 0xff, 64, 1, 0 };
static const uint8_t usb_bos[42] = {
	5, 0x0f, 42, 0, 3,
	7, 0x10, 0x02, 0x06, 0, 0, 0,
	10, 0x10, 0x03, 0x00, 0x0e, 0x00, 0x01, 0x07, 0x65, 0x00,
	20, 0x10, 0x0a, 0x00, 0x01, 0, 0, 0, 0x00, 0x11, 0, 0, 0x30, 0x40, 0x0a, 0x00, 0xb0, 0x40, 0x0a, 0x00,
};
static const uint8_t usb_str0[4] = { 4, 3, 0x09, 0x04 };
static const uint8_t usb_str_mfr[8] = { 8, 3, 'X', 0, 'N', 0, 'U', 0 };
static const uint8_t usb_str_prod[20] = { 20, 3, 'x', 0, 'n', 0, 'u', 0, 'l', 0, 'o', 0, 'a', 0, 'd', 0, 'e', 0, 'r', 0 };
#ifdef LOADER_ALIOTH
/* usb_str_serial, made by build-loader.sh: the phone's own serial when it is given, so that one `fastboot -s` reaches
 * both the phone's bootloader and this one; "xnuloader" otherwise */
#include "loader_serial.h"
#else
static const uint8_t usb_str_serial[20] = { 20, 3, 'x', 0, 'n', 0, 'u', 0, 'l', 0, 'o', 0, 'a', 0, 'd', 0, 'e', 0, 'r', 0 };
#endif
static const uint8_t usb_str_iface[18] = { 18, 3, 'f', 0, 'a', 0, 's', 0, 't', 0, 'b', 0, 'o', 0, 'o', 0, 't', 0 };

static void EFIAPI
usb_dummy_notify(void *event, void *ctx)
{
}

static int
usb_start(void)
{
	static const efi_guid usb_guid = QCOM_USB_DEVICE_GUID;
	static const efi_guid init_guid = QCOM_USB_INIT_EVENT_GUID;
	static const void *cfg = usb_cfg_desc, *ss_cfg = usb_ss_cfg_desc;
	static const void *strings[5] = { usb_str0, usb_str_mfr, usb_str_prod, usb_str_serial, usb_str_iface };
	static usb_device_descriptor_set set;
	void *event;

	/* Ask the platform to bring the controller up in peripheral mode (as the stock fastboot does). */
	if (!EFI_ERROR(BS->create_event_ex(0x200 /* EVT_NOTIFY_SIGNAL */, 8 /* TPL_CALLBACK */, usb_dummy_notify, NULL,
	    &init_guid, &event))) {
		BS->signal_event(event);
		BS->close_event(event);
	}
	if (EFI_ERROR(BS->locate_protocol(&usb_guid, NULL, (void **)&USB))) {
		print("usb: device protocol not found\n");
		return 0;
	}
	set.device_descriptor = usb_dev_desc;
	set.descriptors = &cfg;
	set.ss_device_descriptor = usb_ss_dev_desc;
	set.ss_descriptors = &ss_cfg;
	set.device_qualifier = usb_qualifier;
	set.bos = usb_bos;
	set.string_count = 5;
	set.strings = strings;
	efi_status s = USB->start_ex(&set);
	if (EFI_ERROR(s)) {
		print("usb: start failed %x\n", s);
		return 0;
	}
	/* (once: a restart after the kernel drove the controller keeps the buffers it has) */
	if ((usb_rx_buf == NULL && EFI_ERROR(USB->allocate_transfer_buffer(USB_CHUNK, (void **)&usb_rx_buf))) ||
	    (usb_tx_buf == NULL && EFI_ERROR(USB->allocate_transfer_buffer(USB_CHUNK, (void **)&usb_tx_buf)))) {
		print("usb: no transfer buffers\n");
		return 0;
	}
	print("usb: started\n");
	return 1;
}

#if defined(LOADER_ALIOTH)
/*
 * The loader's own link ("oem usb-own"): the DWC3 driven here with the kernel's shared core (overlays/.../bsd/dev/
 * hakios.dwc3.c, its fastboot mode), not by the firmware's driver -- the way the kernel takes the controller for iOS
 * (hakios.usb.c, usb=2/3: the firmware's stop, then the core's init, the wrapper's VBUS override, start). Why: the
 * firmware's link hears of a cable only from its timer, which this core has none of during a run -- a cable moved
 * then left the loader unreachable until the run was over and the cable moved again (work/TODO.md, 2026-11-01) --
 * and it moves 25 MB/s through a 1 MB buffer, where the controller can put a download straight where it goes.
 * Off until asked for: the firmware's link stays what a session starts with. First run 2026-11-03 23:00: up in
 * 0.5 s, commands and uploads through it, then lost for good to a cable pulled and put back with the loader idle
 * (usb_own_watch() since).
 */
#include "hakios.dwc3.h"

#define ALIOTH_DWC3_BASE        0x0a600000ULL
#define ALIOTH_HS_PHY_CTRL      0x0a6f8810ULL   /* the Qualcomm wrapper's QSCRATCH HS_PHY_CTRL: the VBUS override */
#define USB_OWN_VBUS            ((1u << 20) | (1u << 28))       /* UTMI_OTG_VBUS_VALID, SW_SESSVLD_SEL */
#define ALIOTH_GCC_USB30_GDSCR  0x0010f004ULL   /* GCC: the controller's power domain (bit 31 on, bit 0 collapse) */
#define ALIOTH_GCC_USB30_MASTER 0x0010f010ULL   /* GCC branch clocks (bit 31 off, bit 0 enable): master, sleep, */
#define ALIOTH_GCC_USB30_SLEEP  0x0010f018ULL   /* mock UTMI -- with the power, what the registers need */
#define ALIOTH_GCC_USB30_UTMI   0x0010f01cULL
#define USB_OWN_CHUNK           (8u << 20)      /* one transfer of a download, straight into its place */

static int usb_own;
static struct dwc3 *usb_dwc;
static uint64_t usb_own_context[DWC3_CONTEXT_BYTES / 8];
static uint8_t *usb_own_dma;                    /* the core's 32 KB: events, TRBs, the control endpoint's buffers */
static char usb_own_serial[64];

static uint32_t
usb_own_read32(void *cookie, uint32_t offset)
{
	return *(volatile uint32_t *)(uintptr_t)(ALIOTH_DWC3_BASE + offset);
}

static void
usb_own_write32(void *cookie, uint32_t offset, uint32_t value)
{
	*(volatile uint32_t *)(uintptr_t)(ALIOTH_DWC3_BASE + offset) = value;
	__asm__ volatile ("dsb sy" ::: "memory");
}

static void
usb_own_delay(void *cookie, uint32_t usec)
{
	uint64_t until = READ_SYSREG(CNTVCT_EL0) + READ_SYSREG(CNTFRQ_EL0) * usec / 1000000 + 1;

	while (READ_SYSREG(CNTVCT_EL0) < until) {
	}
}

static void
usb_own_sync(void *cookie, void *cpu, size_t bytes, enum dwc3_sync_direction direction)
{
	if (direction == DWC3_TO_DEVICE) {
		clean_dcache((uint64_t)(uintptr_t)cpu, (uint64_t)(uintptr_t)cpu + bytes);
	} else {
		flush_dcache((uint64_t)(uintptr_t)cpu, (uint64_t)(uintptr_t)cpu + bytes);
	}
}

static void
usb_own_barrier(void *cookie)
{
	__asm__ volatile ("dsb sy" ::: "memory");
}

static void
usb_own_trace(void *cookie, enum dwc3_trace event, uint32_t a, uint32_t b)
{
	static int said;

	if (said >= 40 || (event != DWC3_TRACE_STUCK && event != DWC3_TRACE_TIMEOUT && event != DWC3_TRACE_COMMAND &&
	    event != DWC3_TRACE_BAD_EVENT && event != DWC3_TRACE_CONFIGURED)) {
		return;
	}
	said++;
	/* (on the screen too: what dwc3_init() timed out on is what a link that will not come up shows first) */
	SAY("usb (own): %s %x %x\n", event == DWC3_TRACE_STUCK ? "stuck, started again:" : event == DWC3_TRACE_TIMEOUT ?
	    "TIMEOUT on register" : event == DWC3_TRACE_COMMAND ? "ENDPOINT COMMAND FAILED:" : event == DWC3_TRACE_BAD_EVENT ?
	    "an event not understood:" : "configured:", (uint64_t)a, (uint64_t)b);
}

/* The device side from scratch: the core's init (a soft reset of the controller's device side), VBUS, start. */
static int
usb_own_bring_up(void)
{
	static const struct dwc3_platform io = {
		.cookie = NULL, .read32 = usb_own_read32, .write32 = usb_own_write32, .delay_us = usb_own_delay,
		.dma_sync = usb_own_sync, .barrier = usb_own_barrier, .trace = usb_own_trace,
	};
	struct dwc3_identity identity = {
		.vid = 0x18d1, .pid = 0xd00d, .manufacturer = "XNU", .product = "xnuloader", .serial = usb_own_serial,
		.mux = DWC3_FASTBOOT, .bcd_device = 0x0101,   /* (not the firmware link's 0x0100: Windows keeps descriptors) */
	};
	volatile uint32_t *hs = (volatile uint32_t *)(uintptr_t)ALIOTH_HS_PHY_CTRL;
	int r;

	if (usb_own_dma == NULL) {
		uint64_t at = 0;

		if (EFI_ERROR(BS->allocate_pages(0 /* AllocateAnyPages */, 4 /* EfiBootServicesData */, DWC3_DMA_BYTES / 4096,
		    &at))) {
			print("usb (own): no memory for the controller's\n");
			return -1;
		}
		usb_own_dma = (uint8_t *)(uintptr_t)at;
	}
	if (usb_own_serial[0] == 0) {
		/* (the serial the firmware's link shows, from its string descriptor) */
		unsigned n = (usb_str_serial[0] - 2) / 2;

		for (unsigned i = 0; i < n && i < sizeof(usb_own_serial) - 1; i++) {
			usb_own_serial[i] = (char)usb_str_serial[2 + 2 * i];
		}
	}
	r = dwc3_init(usb_own_context, sizeof(usb_own_context), &io, &identity, usb_own_dma,
	    (uint64_t)(uintptr_t)usb_own_dma, DWC3_DMA_BYTES);
	if (r != 0) {
		print("usb (own): the controller would not be set up: -%d\n", (uint64_t)-r);
		return r;
	}
	usb_dwc = (struct dwc3 *)(void *)usb_own_context;
	*hs |= USB_OWN_VBUS;
	__asm__ volatile ("dsb sy" ::: "memory");
	r = dwc3_start(usb_dwc);
	usb_connected = 0;
	usb_rx_queued = 0;
	return r;
}

/* The controller's power and the clocks its registers need: without them a read of one is an external abort. */
static int
usb_own_powered(void)
{
	return (*(volatile uint32_t *)(uintptr_t)ALIOTH_GCC_USB30_GDSCR & (1u << 31)) &&
	    !(*(volatile uint32_t *)(uintptr_t)ALIOTH_GCC_USB30_MASTER & (1u << 31)) &&
	    !(*(volatile uint32_t *)(uintptr_t)ALIOTH_GCC_USB30_SLEEP & (1u << 31));
}

/* The controller's state in one line, in the log and on the screen: what a link that would not come back left. */
static void
usb_own_say_regs(const char *when)
{
	uint64_t g = *(volatile uint32_t *)(uintptr_t)ALIOTH_GCC_USB30_GDSCR;
	uint64_t m = *(volatile uint32_t *)(uintptr_t)ALIOTH_GCC_USB30_MASTER;
	uint64_t s = *(volatile uint32_t *)(uintptr_t)ALIOTH_GCC_USB30_SLEEP;

	if (!usb_own_powered()) {
		SAY("usb (own), %s: GDSC %x, master clock %x, sleep clock %x -- no power or clocks: its registers not read\n", when,
		    g, m, s);
		return;
	}
	SAY("usb (own), %s: GCTL %x DCTL %x DSTS %x GUSB2PHYCFG %x GEVNTADRLO %x GEVNTCOUNT %x HS_PHY_CTRL %x GDSC %x\n", when,
	    (uint64_t)usb_own_read32(NULL, 0xc110), (uint64_t)usb_own_read32(NULL, 0xc704), (uint64_t)usb_own_read32(NULL, 0xc70c),
	    (uint64_t)usb_own_read32(NULL, 0xc200), (uint64_t)usb_own_read32(NULL, 0xc400), (uint64_t)usb_own_read32(NULL, 0xc40c),
	    (uint64_t)*(volatile uint32_t *)(uintptr_t)ALIOTH_HS_PHY_CTRL, g);
}

/* A wait of `ms`, the watchdog fed meanwhile. */
static void
usb_own_wait_ms(uint64_t ms)
{
	for (uint64_t done = 0; done < ms; done += 100) {
		BS->stall(100000);
		if (done % 1000 == 0) {
			wdt_pet();
		}
	}
}

/*
 * What the firmware may do to the controller behind the loader's back, looked at every 10 ms (usb_own_poll, with
 * interrupts held off). Its timers run while the loader waits for a command, and its stopped USB driver may still
 * hear of the cable: pulled and put back with the loader idle, the computer never saw the device again and nothing
 * more was said here (2026-11-03 23:05, the first try) -- the wrapper's VBUS override cleared (the firmware's stop
 * clears it, hakios.usb.c: then no pull-up, and the computer sees nothing), or the controller's power or clocks
 * turned off (a register read then an external abort: the loader dead). So: the power and clocks looked at before
 * any of its registers; off, that is said, the controller left alone, and after 2 s the power and the clocks turned
 * on again from here; on again, the device side from scratch (a power collapse forgets it all); the override set
 * again if cleared; the bus's state (DSTS link state) said as it changes, the cable's comings and goings with it.
 * 1 = the controller may be touched.
 */
static int
usb_own_watch(void)
{
	static uint64_t looked, off_since, disconnected_since, restarted_at;
	static uint32_t state = 0xff, restarts;
	static int powered = 1, tried, told, cleared;
	volatile uint32_t *gdscr = (volatile uint32_t *)(uintptr_t)ALIOTH_GCC_USB30_GDSCR;
	volatile uint32_t *hs = (volatile uint32_t *)(uintptr_t)ALIOTH_HS_PHY_CTRL;
	uint64_t now = READ_SYSREG(CNTVCT_EL0), freq = READ_SYSREG(CNTFRQ_EL0);
	uint32_t v;

	if (now - looked < freq / 100) {
		return powered;
	}
	looked = now;
	if (!usb_own_powered()) {
		if (powered) {
			powered = 0;
			tried = 0;
			off_since = now;
			usb_connected = 0;
			usb_rx_queued = 0;
			SAY("usb (own): THE CONTROLLER'S POWER OR CLOCKS WENT OFF (GDSC %x, master %x, sleep %x): left alone\n",
			    (uint64_t)*gdscr, (uint64_t)*(volatile uint32_t *)(uintptr_t)ALIOTH_GCC_USB30_MASTER,
			    (uint64_t)*(volatile uint32_t *)(uintptr_t)ALIOTH_GCC_USB30_SLEEP);
		}
		if (!tried && now - off_since >= 2 * freq) {
			static const uint64_t clocks[] = { ALIOTH_GCC_USB30_MASTER, ALIOTH_GCC_USB30_SLEEP, ALIOTH_GCC_USB30_UTMI };

			tried = 1;
			*gdscr &= ~1u;
			for (int i = 0; i < 100 && !(*gdscr & (1u << 31)); i++) {
				usb_own_delay(NULL, 10);
			}
			for (unsigned i = 0; i < sizeof(clocks) / sizeof(clocks[0]); i++) {
				*(volatile uint32_t *)(uintptr_t)clocks[i] |= 1u;
			}
			__asm__ volatile ("dsb sy" ::: "memory");
			usb_own_delay(NULL, 100);
			SAY("usb (own): its power and clocks turned on from here: GDSC %x, master %x, sleep %x\n", (uint64_t)*gdscr,
			    (uint64_t)*(volatile uint32_t *)(uintptr_t)ALIOTH_GCC_USB30_MASTER,
			    (uint64_t)*(volatile uint32_t *)(uintptr_t)ALIOTH_GCC_USB30_SLEEP);
		}
		if (!usb_own_powered()) {
			return 0;
		}
	}
	if (!powered) {
		int r = usb_own_bring_up();

		powered = 1;
		state = 0xff;
		SAY("usb (own): the controller has its power and clocks again: the device side from scratch, %s\n",
		    r == 0 ? "started" : "WOULD NOT START");
	}
	v = *hs;
	if ((v & USB_OWN_VBUS) != USB_OWN_VBUS) {
		*hs = v | USB_OWN_VBUS;
		__asm__ volatile ("dsb sy" ::: "memory");
		cleared = 1;
		if (told++ < 40) {
			SAY("usb (own): THE VBUS OVERRIDE HAD BEEN CLEARED (HS_PHY_CTRL %x): set again\n", (uint64_t)v);
		}
	}
	v = (usb_own_read32(NULL, 0xc70c /* DSTS */) >> 18) & 0xf;
	if (v != state) {
		if (state != 0xff && told++ < 40) {
			SAY("usb (own): the bus: %s (link state %d)\n", v == 0 ? "on" : v == 2 ? "asleep (L1)" : v == 3 ?
			    "suspended, no traffic (the cable out, or the computer asleep)" : v == 4 ? "disconnected" : v == 5 ?
			    "early suspend" : v == 14 ? "reset by the computer" : v == 15 ? "resuming" : "?", (uint64_t)v);
		}
		if (v == 4) {
			disconnected_since = now;
		}
		state = v;
	}
	/*
	 * What the firmware does with the cable pulled (2026-11-04 00:40, the second try): its timer clears the
	 * override's VBUS valid (HS_PHY_CTRL 0x10000000: SW_SESSVLD_SEL kept, UTMI_OTG_VBUS_VALID gone), the controller
	 * ends the session (a disconnect, link state 4) -- and with the override set again 10 ms later it stays
	 * disconnected, its pull-up off: the cable put back, the computer saw nothing. The device side from scratch
	 * then, as the kernel's usb_bounce does it (the computer sees the port leave and come back): at once after a
	 * cleared override, and after 3 s of "disconnected" whatever the reason; again every 5 s while it stays so.
	 */
	if ((cleared || (state == 4 && now - disconnected_since >= 3 * freq)) && now - restarted_at >= (cleared ? 1 : 5) * freq) {
		int r;

		cleared = 0;
		restarted_at = now;
		restarts++;
		(void)dwc3_stop(usb_dwc);
		r = usb_own_bring_up();
		if (restarts <= 3 || restarts % 20 == 0) {
			SAY("usb (own): the device side from scratch (%d so far): %s; DCTL %x, DSTS %x, HS_PHY_CTRL %x\n",
			    (uint64_t)restarts, r == 0 ? "started" : "WOULD NOT START", (uint64_t)usb_own_read32(NULL, 0xc704),
			    (uint64_t)usb_own_read32(NULL, 0xc70c), (uint64_t)*hs);
		}
		state = 0xff;
		disconnected_since = now;
	}
	return 1;
}

/* Events taken; the link's state followed; a link stuck, or a controller that failed, started again. */
static void
usb_own_poll(void)
{
	uint64_t daif = READ_SYSREG(DAIF);
	int r, ready;

	/* (the firmware's timers held off: what usb_own_watch() found must hold while the registers are read) */
	__asm__ volatile ("msr daifset, #2" ::: "memory");
	if (!usb_own_watch()) {
		__asm__ volatile ("msr daif, %0" : : "r" (daif) : "memory");
		return;
	}
	r = dwc3_poll(usb_dwc, 64);
	if (r == -9) {
		print("usb (own): bus resets with no request between them: the device side from scratch\n");
		(void)dwc3_stop(usb_dwc);
		(void)usb_own_bring_up();
	} else if (r < 0) {
		print("usb (own): the controller failed (-%d): recovered\n", (uint64_t)-r);
		(void)dwc3_recover(usb_dwc);
	}
	ready = dwc3_ready(usb_dwc);
	if (ready != usb_connected) {
		usb_connected = ready;
		usb_rx_queued = 0;
		usb_lost_in_run = 0;
		SAY("usb: %s (the loader's own link)\n", ready ? "connected" : "disconnected");
	}
	__asm__ volatile ("msr daif, %0" : : "r" (daif) : "memory");
}

/*
 * One bulk transfer, waited for as usb_wait() waits: in (to the host) from `buf`, or out into it -- out, `len` made a
 * whole number of packets, which the caller's buffer has room for. A receive usb_poll_command() left queued (into
 * usb_rx_buf) is only waited for. The bytes moved, or -1.
 */
static int64_t
usb_own_transfer(int in, uint8_t *buf, uint64_t len)
{
	static uint64_t last_pet;
	uint64_t freq = READ_SYSREG(CNTFRQ_EL0), began = READ_SYSREG(CNTVCT_EL0);
	uint32_t moved = 0, packet = dwc3_packet_size(usb_dwc) ? dwc3_packet_size(usb_dwc) : 512;
	int r;

	if (in || !usb_rx_queued) {
		if (in) {
			clean_dcache((uint64_t)(uintptr_t)buf, (uint64_t)(uintptr_t)buf + len);
		} else {
			len = (len + packet - 1) / packet * packet;
			flush_dcache((uint64_t)(uintptr_t)buf, (uint64_t)(uintptr_t)buf + len);
		}
		if (!usb_connected || !usb_own_powered() || dwc3_bulk(usb_dwc, in, (uint64_t)(uintptr_t)buf, (uint32_t)len) != 0) {
			usb_own_poll();
			return -1;
		}
	}
	if (!in) {
		usb_rx_queued = 0;
	}
	for (;;) {
		usb_own_poll();
		if (!usb_connected) {
			return -1;      /* (a reset, or the controller's power gone: usb_own_watch) */
		}
		r = dwc3_bulk_done(usb_dwc, in, &moved);
		if (r == 1) {
			if (!in) {
				flush_dcache((uint64_t)(uintptr_t)buf, (uint64_t)(uintptr_t)buf + moved);
			}
			return moved;
		}
		if (r < 0) {
			return -1;
		}
		/* (a host gone away must not keep this core from the kernel it watches: see usb_wait) */
		if (running_live != NULL && READ_SYSREG(CNTVCT_EL0) - began > 3 * freq) {
			if (usb_own_powered()) {
				(void)dwc3_bulk_cancel(usb_dwc, in);
			}
			return -1;
		}
		if (READ_SYSREG(CNTVCT_EL0) - last_pet > freq) {
			last_pet = READ_SYSREG(CNTVCT_EL0);
			wdt_pet();
		}
	}
}

/* A download straight into its place, a transfer of up to 8 MB at a time: the bytes received. */
static uint64_t
usb_own_download(uint8_t *dest, uint64_t total)
{
	uint64_t got = 0, shown = 0;
	uint32_t packet = dwc3_packet_size(usb_dwc) ? dwc3_packet_size(usb_dwc) : 512;

	while (got < total) {
		uint64_t left = total - got, want = left > USB_OWN_CHUNK ? USB_OWN_CHUNK : left;
		int64_t r;

		if (want >= packet) {
			want -= want % packet;
			r = usb_own_transfer(0, dest + got, want);
		} else {
			/* (the last bytes, less than a packet: a packet's room is needed, the receive buffer has it) */
			r = usb_own_transfer(0, usb_rx_buf, packet);
			if (r > (int64_t)left) {
				r = (int64_t)left;
			}
			if (r > 0) {
				memcpy(dest + got, usb_rx_buf, (size_t)r);
			}
		}
		if (r <= 0) {
			break;
		}
		got += (uint64_t)r;
		if (got - shown >= (256ULL << 20)) {
			shown = got;
			SAY("  %d of %d MB\n", got >> 20, total >> 20);
		}
	}
	return got;
}

/* "oem usb-own": the firmware's link stopped (as for a kernel that takes the controller), the loader's own started. */
static int
usb_own_take(void)
{
	if (usb_own) {
		return 1;
	}
	if (USB != NULL) {
		(void)USB->stop();
	}
	if (usb_own_bring_up() != 0) {
		return 0;
	}
	usb_own = 1;
	SAY("usb: the loader's own link is up (the DWC3 driven here); the computer sees the device go and come back\n");
	return 1;
}
#endif

static int
usb_own_active(void)
{
#if defined(LOADER_ALIOTH)
	return usb_own;
#else
	return 0;
#endif
}

/*
 * Pump controller events until a transfer on `endpoint` finishes.
 * Returns the byte count, or -1 if the transfer was cancelled or the cable
 * state changed. Keeps the watchdog fed while idle.
 */
/*
 * The cable out or in: as Qualcomm's own fastboot does it with the same driver (ABL, FastbootLib/FastbootMain.c,
 * HandleUsbEvents): out, nothing; in, the receive for the next command queued afresh (by usb_rx, or at the top of
 * usb_poll_command). The firmware's driver ends the transfers of a host that went away (UsbDeviceTransferStatus-
 * Cancelled) and brings the link back by itself. Nothing more is asked of it: two aborts of the endpoints' transfers
 * as a cable went out and came back during a run, and the loader took a fault and reset the phone (2026-11-01
 * 18:22); the whole link stopped and started again when the cable came back, and it did not come back at all
 * (18:38, no kernel running).
 * Without a kernel running the screen is the loader's: these lines are shown there too, for a look at the phone.
 */
/*
 * What else the driver says, into the log (30 lines at most): its OEM events, and transfers that ended other than
 * well. After a cable put back during a run the PC saw the loader come and go every 7 s or so for good, with no
 * state change on this side at all (2026-11-01 18:58-19:15) -- this is to see what the driver saw meanwhile.
 */
static void
usb_note_event(uint32_t msg, const usb_device_event_data *data)
{
	static int noted;

	if (noted >= 30) {
		return;
	}
	if (msg == UsbDeviceEventOemEvent || msg > UsbDeviceEventOemEvent) {
		noted++;
		print("usb: event %d from the driver\n", (uint64_t)msg);
	} else if (msg == UsbDeviceEventTransferNotification && data->transfer.status != UsbDeviceTransferStatusCompleteOK) {
		noted++;
		print("usb: endpoint %x: a transfer ended with status %d after %d bytes\n",
		    (uint64_t)data->transfer.endpoint_index, (uint64_t)data->transfer.status, (uint64_t)data->transfer.bytes_completed);
	}
}

static void
usb_state_change(uint32_t state, const char *where)
{
	usb_connected = (state == UsbDeviceStateConnected);
	usb_rx_queued = 0;
	usb_lost_in_run = 0;        /* (the cable moved: what brings such a link back) */
	SAY("usb: %s (%s)\n", usb_connected ? "connected" : "disconnected", where);
}

/*
 * The host gone quiet during a run: it had been asking (a k40.py run asks for the result every 2 s) and has got
 * nothing through for 30 s. With the cable moved during a run that is what can be seen, and all: the USB driver
 * does not hear of the cable then, nor does the charger's firmware (both wait on timer interrupts, which this core
 * has none of during a run), and the link stayed dead until the cable moved again with no kernel running
 * (2026-11-01 18:58, 19:28).
 */
static int
usb_host_gone(void)
{
	return usb_last_command_at > run_started && seconds_since(usb_last_command_at) >= 30;
}

/*
 * Nothing is done about it during the run, nor after: the firmware's own stop and start (in a run, after one, and
 * once with no kernel running) left a link the PC never saw again -- with the wrapper's VBUS override set by hand
 * too, and the cable then moved: no event from the driver ever again ("idle: no cable", 2026-11-01 19:56). Its stop
 * powers down what only its cable detection brings up. What brings the link back is the cable moved once with no
 * kernel running (19:16), which the screen asks for after such a run (usb_lost_in_run). The lasting fix is a link
 * of the loader's own on the controller, as the kernel's hakios.dwc3.c has for iOS (work/TODO.md).
 */

static int64_t
usb_wait(uint8_t endpoint)
{
	/* static: a long transfer is many short waits, and the watchdog must be fed across them */
	static uint64_t last_pet;
	uint64_t freq = READ_SYSREG(CNTFRQ_EL0), began = READ_SYSREG(CNTVCT_EL0), said = began;

#if defined(LOADER_ALIOTH)
	if (usb_own) {
		/* (the loader's own link: only the wait for a cable comes here, transfers are usb_own_transfer()'s) */
		int was = usb_connected;

		while (usb_connected == was) {
			usb_own_poll();
			if (READ_SYSREG(CNTVCT_EL0) - last_pet > freq) {
				last_pet = READ_SYSREG(CNTVCT_EL0);
				wdt_pet();
			}
			if (running_live == NULL && READ_SYSREG(CNTVCT_EL0) - said >= 60 * freq) {
				said = READ_SYSREG(CNTVCT_EL0);
				screen_idle_begin();
				SAY("idle: %s (the loader's own link); %s; last run: %s\n", usb_connected ? "waiting for a command" :
				    "no cable", resident_rd_size != 0 ? "a system image is in" : "no system image yet", last_result);
				screen_idle_end();
			}
			if (running_live != NULL && READ_SYSREG(CNTVCT_EL0) - began > 3 * freq) {
				break;
			}
		}
		return -1;
	}
#endif
	for (;;) {
		uint32_t msg = UsbDeviceEventNoEvent;
		uint64_t size = 0;
		usb_device_event_data data;

		/* a minute and more of waiting for a command or a cable, no kernel running: say so once a minute */
		if (running_live == NULL && (endpoint == USB_EP_OUT || endpoint == 0xff) && READ_SYSREG(CNTVCT_EL0) - said >= 60 * freq) {
			said = READ_SYSREG(CNTVCT_EL0);
			screen_idle_begin();
			SAY("idle: %s; %s; last run: %s\n", usb_connected ? "waiting for a command" : "no cable",
			    resident_rd_size != 0 ? "a system image is in" : "no system image yet", last_result);
			if (usb_lost_in_run) {
				SAY("      the PC lost this link during that run: unplug the cable and plug it in again\n");
			}
			screen_idle_end();
		}

		USB->handle_event(&msg, &size, &data);
		usb_note_event(msg, &data);
		if (msg == UsbDeviceEventDeviceStateChange) {
			usb_state_change(data.device_state, endpoint == 0xff ? "waiting for a cable" : "waiting on an endpoint");
			return -1;
		}
		/*
		 * With a kernel running, a host that went away must not keep this core from watching it. The transfer
		 * is left to the firmware's driver (see usb_state_change: no aborts).
		 */
		if (running_live != NULL && READ_SYSREG(CNTVCT_EL0) - began > 3 * freq) {
			print("usb: endpoint %x: nothing for 3 s while a kernel runs, given up\n", (uint64_t)endpoint);
			return -1;
		}
		if (msg == UsbDeviceEventTransferNotification && data.transfer.endpoint_index == endpoint) {
			return data.transfer.status == UsbDeviceTransferStatusCompleteOK ? (int64_t)data.transfer.bytes_completed : -1;
		}
		if (READ_SYSREG(CNTVCT_EL0) - last_pet > freq) {
			last_pet = READ_SYSREG(CNTVCT_EL0);
			wdt_pet();
		}
	}
}

static int usb_rx_queued;       /* usb_poll_command() has left the receive for the next command with the controller */

/*
 * A transfer the driver would not take (the cable going out, say): its events are let through for a while, so that
 * the state change behind it is seen. Else the command loop, still taking itself for connected, asked again and
 * again without ever calling handle_event -- and the driver, never asked, could not bring the link back.
 */
static void
usb_pump(uint64_t ms)
{
	uint64_t until = READ_SYSREG(CNTVCT_EL0) + READ_SYSREG(CNTFRQ_EL0) * ms / 1000;

#if defined(LOADER_ALIOTH)
	while (usb_own && READ_SYSREG(CNTVCT_EL0) < until) {
		usb_own_poll();
	}
	if (usb_own) {
		return;
	}
#endif
	while (READ_SYSREG(CNTVCT_EL0) < until) {
		uint32_t msg = UsbDeviceEventNoEvent;
		uint64_t size = 0;
		usb_device_event_data data;

		USB->handle_event(&msg, &size, &data);
		usb_note_event(msg, &data);
		if (msg == UsbDeviceEventDeviceStateChange) {
			usb_state_change(data.device_state, "after a transfer refused");
			return;
		}
	}
}

static int64_t
usb_rx(uint8_t *buf, uint64_t len)
{
#if defined(LOADER_ALIOTH)
	if (usb_own) {
		return usb_own_transfer(0, buf, len);
	}
#endif
	if (usb_rx_queued) {
		usb_rx_queued = 0;      /* (every command is received the same way, into the same buffer) */
	} else if (EFI_ERROR(USB->send(USB_EP_OUT, len, buf))) {
		usb_pump(200);
		return -1;
	}
	return usb_wait(USB_EP_OUT);
}

static int64_t
usb_tx(const uint8_t *data, uint64_t len)
{
#if defined(LOADER_ALIOTH)
	if (usb_own) {
		return usb_own_transfer(1, (uint8_t *)(uintptr_t)data, len);    /* (straight from where it is) */
	}
#endif
	if (data != usb_tx_buf) {
		memcpy(usb_tx_buf, data, len);
	}
	if (EFI_ERROR(USB->send(USB_EP_IN, len, usb_tx_buf))) {
		usb_pump(200);
		return -1;
	}
	return usb_wait(USB_EP_IN);
}

static void
fb_reply(const char *code, const char *text)
{
	uint32_t n = 0;
	for (; *code; code++) {
		usb_tx_buf[n++] = (uint8_t)*code;
	}
	for (; *text && n < 63; text++) {
		usb_tx_buf[n++] = (uint8_t)*text;
	}
	if (running_live == NULL) {
		/* the answer on the screen too, under its "> command" (the owner's wish, 2026-11-01) */
		usb_tx_buf[n] = 0;
		SAY("< %s\n", (const char *)usb_tx_buf);
	}
	usb_tx(usb_tx_buf, n);
}

static void
fb_reply_data(uint64_t len)
{
	char msg[13] = "DATA00000000";
	for (int i = 0; i < 8; i++) {
		msg[4 + i] = "0123456789abcdef"[(len >> (28 - 4 * i)) & 0xf];
	}
	if (running_live == NULL) {
		SAY("< %s\n", msg);
	}
	usb_tx((const uint8_t *)msg, 12);
}

static int
starts_with(const char *s, const char *prefix)
{
	while (*prefix) {
		if (*s++ != *prefix++) {
			return 0;
		}
	}
	return 1;
}

/*
 * A reply's text made a piece at a time, in its own buffer: not through print(), which also puts it on the screen
 * and gives "" once the log is full (getvar screen's lesson, 2026-11-09). fb_reply sends at most 63 bytes of it.
 */
struct fb_text {
	char s[64];
	uint32_t n;
};

static void
ft_str(struct fb_text *t, const char *s)
{
	while (*s && t->n < sizeof(t->s) - 1) {
		t->s[t->n++] = *s++;
	}
	t->s[t->n] = 0;
}

static void
ft_dec(struct fb_text *t, uint64_t v)
{
	char d[24];
	int j = 0;

	do {
		d[j++] = (char)('0' + v % 10);
		v /= 10;
	} while (v != 0);
	while (j != 0 && t->n < sizeof(t->s) - 1) {
		t->s[t->n++] = d[--j];
	}
	t->s[t->n] = 0;
}

static void
ft_hex(struct fb_text *t, uint64_t v)
{
	int shift = 60;

	ft_str(t, "0x");
	while (shift > 0 && ((v >> shift) & 15) == 0) {
		shift -= 4;
	}
	for (; shift >= 0 && t->n < sizeof(t->s) - 1; shift -= 4) {
		t->s[t->n++] = "0123456789abcdef"[(v >> shift) & 15];
	}
	t->s[t->n] = 0;
}

/* one "name:value" line of getvar all, as Android's bootloaders send them (the tool prints "(bootloader) ...") */
static void
fb_var(const char *name, const struct fb_text *value)
{
	struct fb_text line = { { 0 }, 0 };

	ft_str(&line, name);
	ft_str(&line, ":");
	ft_str(&line, value->s);
	fb_reply("INFO", line.s);
}

static void
fb_var_str(const char *name, const char *value)
{
	struct fb_text t = { { 0 }, 0 };

	ft_str(&t, value);
	fb_var(name, &t);
}

/*
 * "fastboot getvar all": every variable this loader has, then OKAY. The same values as the single getvars, and the
 * state a person playing with the loader wants to see: what is staged, the memory window, the link, the kernel's
 * heartbeat while one runs. (The phone's serial number is not among them: `fastboot devices` says it.)
 */
static void
fb_getvar_all(int busy)
{
	struct fb_text t;

	fb_var_str("product", "xnuloader");
	fb_var_str("version", "0.5");
	fb_var_str("device", PLAT != NULL && PLAT->name != NULL ? PLAT->name : "?");
	fb_var_str("max-download-size", download_to_ramdisk ? "0xffffffff" :
	    payload_max == PAYLOAD_BIG_SIZE ? "0x07f00000" : "0x03f00000");
	fb_var_str("result", last_result);
	t = (struct fb_text){ { 0 }, 0 };
	if (busy) {
		ft_str(&t, "running, beat ");
		ft_dec(&t, run_beat);
		ft_str(&t, " ");
		ft_dec(&t, seconds_since(run_beat_at));
		ft_str(&t, " s ago, ");
		ft_dec(&t, seconds_since(run_started));
		ft_str(&t, " s in");
	} else {
		ft_str(&t, "not running");
	}
	fb_var("kernel", &t);
	t = (struct fb_text){ { 0 }, 0 };
	if (win_size != 0) {
		ft_hex(&t, win_base);
		ft_str(&t, ", ");
		ft_dec(&t, win_size >> 20);
		ft_str(&t, " MB");
	} else {
		ft_str(&t, "not chosen yet (oem ramdisk chooses it)");
	}
	fb_var("memory-window", &t);
	t = (struct fb_text){ { 0 }, 0 };
	ft_dec(&t, mem_max >> 20);
	ft_str(&t, " MB");
	fb_var("memory-max", &t);
	t = (struct fb_text){ { 0 }, 0 };
	if (resident_rd_size != 0) {
		ft_dec(&t, (resident_rd_size + (1 << 19)) >> 20);
		ft_str(&t, " MB staged");
	} else {
		ft_str(&t, "none (oem ramdisk, then stage it)");
	}
	fb_var("system-image", &t);
	t = (struct fb_text){ { 0 }, 0 };
	ft_dec(&t, last_download_len);
	ft_str(&t, " bytes at ");
	ft_hex(&t, last_download_at);
	fb_var("last-download", &t);
	t = (struct fb_text){ { 0 }, 0 };
	ft_hex(&t, payload_at);
	fb_var("downloads-at", &t);
	t = (struct fb_text){ { 0 }, 0 };
	ft_dec(&t, staged_len);
	ft_str(&t, " bytes (get_staged FILE fetches them)");
	fb_var("staged", &t);
#if defined(LOADER_ALIOTH)
	fb_var_str("usb", usb_lent ? "lent to the kernel" : usb_own ? "the loader's own" : "the firmware's");
#else
	fb_var_str("usb", usb_lent ? "lent to the kernel" : "the firmware's");
#endif
	t = (struct fb_text){ { 0 }, 0 };
	if (SCREEN.base != 0) {
		ft_dec(&t, SCREEN.width);
		ft_str(&t, " ");
		ft_dec(&t, SCREEN.height);
		ft_str(&t, " ");
		ft_dec(&t, SCREEN.stride);
		ft_str(&t, " at ");
		ft_hex(&t, SCREEN.base);
	} else {
		ft_str(&t, "none");
	}
	fb_var("screen", &t);
	fb_reply("OKAY", "");
}

/*
 * "fastboot oem help": what can be said to this loader, a line each (the tool prints them as "(bootloader) ...").
 * Each line is at most 59 characters: fb_reply sends 63 bytes, "INFO" is four of them.
 */
static void
fb_help(void)
{
	static const char *const lines[] = {
		"xnuloader 0.5 -- what fastboot can ask it:",
		"getvar all          every variable, name:value",
		"getvar result       the last run: idle, running, returned",
		"getvar screen       the display: width height stride",
		"stage FILE          a payload: the kernel and its line",
		"oem ramdisk         the next stage is the system image",
		"oem ramdisk none    forget the staged system image",
		"oem run [N]         run the kernel (N: stop at check N)",
		"oem selftest        run the kernel to its self-test",
		"oem stop            end the kernel that runs",
		"oem log             stage the logs (then get_staged F)",
		"oem screenshot      stage the screen (then get_staged F)",
		"oem recording       stage the kernel's screen recording",
		"oem sound           stage the kernel's sound recording",
		"get_staged FILE     fetch what was staged last",
		"oem verify          CRC-32 of the last download",
		"oem clearscreen     the screen black",
		"oem memmap          the firmware's memory map -> oem log",
#if defined(LOADER_ALIOTH)
		"oem usb-own         the loader's own USB link (faster)",
#endif
		"oem dsu [load N]    Android's DSU image: where (read only); N bytes of it as the system image",
		"oem memmax MB       cap the kernel's memory (tests)",
		"oem stage away|back where downloads go (tests)",
		"oem hang            stop the watchdog: it resets (test)",
		"reboot              cold reset: Android starts",
		"while a kernel runs: getvar, oem log/screenshot/stop",
	};

	for (unsigned i = 0; i < sizeof(lines) / sizeof(lines[0]); i++) {
		fb_reply("INFO", lines[i]);
	}
	fb_reply("OKAY", "");
}

#include "dsu.c"                /* (2026-12-01) "oem dsu": the system image from Android's DSU, read only */
/* (slot.c -- a flags-only slot switch -- is NOT included: on this phone it is no slot switch; see efi_main) */

/*
 * One command from the host. While a kernel runs on another core (running_live) only what does
 * not disturb it: questions, the screen, the log so far, and "oem stop".
 */
static void
fb_command(char *cmd)
{
	int busy = running_live != NULL;

	if (!busy) {
		SAY("> %s\n", cmd);
	}
	{
		if (busy && (starts_with(cmd, "oem ramdisk") || starts_with(cmd, "download:") || starts_with(cmd, "oem run") ||
		    starts_with(cmd, "oem dsu") ||
		    starts_with(cmd, "oem memmax") || starts_with(cmd, "oem stage") ||
		    starts_with(cmd, "oem selftest") || starts_with(cmd, "oem hang") || starts_with(cmd, "oem recording") ||
		    starts_with(cmd, "oem sound") || starts_with(cmd, "oem clearscreen") || starts_with(cmd, "oem memmap"))) {
			fb_reply("FAIL", "a kernel is running (oem stop ends it)");
		} else if (starts_with(cmd, "oem stop")) {
			/* the kernel looks at this once a second and comes back as it does when its time is up */
			if (busy) {
				((struct kernel_live *)(uintptr_t)running_live)->stop = 1;
			}
			fb_reply("OKAY", "");
#if defined(LOADER_ALIOTH)
		} else if (starts_with(cmd, "oem usb-own")) {
			/*
			 * The loader's own link from here on (usb_own_take()): the answer goes first, by the firmware's link;
			 * then the device goes and comes back to the computer, as the loader's own. If it cannot be had, a cold
			 * reset: the firmware's link is stopped by then, and Android boots.
			 */
			if (busy) {
				fb_reply("FAIL", "a kernel is running");
			} else if (usb_own) {
				fb_reply("OKAY", "the loader's own link already");
			} else {
				fb_reply("OKAY", "the loader's own link: the device goes and comes back");
				BS->stall(100000);
				if (!usb_own_take()) {
					print("usb: THE LOADER'S OWN LINK DID NOT COME UP: cold reset (Android boots)\n");
					BS->stall(200000);
					ST->rt->reset_system(0 /* EfiResetCold */, 0, 0, NULL);
				}
			}
#endif
		} else if (starts_with(cmd, "oem help")) {
			fb_help();
		} else if (starts_with(cmd, "getvar:")) {
			const char *var = cmd + 7;
			if (str_eq(var, "all")) {
				fb_getvar_all(busy);
			} else if (str_eq(var, "product")) {
				fb_reply("OKAY", "xnuloader");
			} else if (str_eq(var, "version")) {
				fb_reply("OKAY", "0.5");
			} else if (str_eq(var, "max-download-size")) {
				fb_reply("OKAY", download_to_ramdisk ? "0xffffffff" :
				    payload_max == PAYLOAD_BIG_SIZE ? "0x07f00000" : "0x03f00000");
			} else if (str_eq(var, "result") && busy) {
				/* and the kernel's signs of life: its heartbeat (every 10 s), when it last moved, how long the run has been */
				uint32_t mark = log_len;
				print("running, beat %d %d s ago, %d s in", run_beat, seconds_since(run_beat_at), seconds_since(run_started));
				log_buf[log_len] = 0;
				fb_reply("OKAY", log_buf + mark);
				log_len = mark;
			} else if (str_eq(var, "result")) {
				fb_reply("OKAY", last_result);
			} else if (str_eq(var, "screen") && SCREEN.base != 0) {
				/* width height bytes-per-row -- made here: through print() into the log it was "" once the
				 * log was full (a run and some idle minutes, 2026-11-09), and it went onto the screen too */
				const uint64_t v[3] = { SCREEN.width, SCREEN.height, SCREEN.stride };
				char reply[64];
				uint32_t n = 0;

				for (int k = 0; k < 3; k++) {
					char digits[24];
					int j = 0;
					uint64_t x = v[k];

					do {
						digits[j++] = (char)('0' + x % 10);
						x /= 10;
					} while (x != 0);
					if (k != 0) {
						reply[n++] = ' ';
					}
					while (j != 0) {
						reply[n++] = digits[--j];
					}
				}
				reply[n] = 0;
				fb_reply("OKAY", reply);
			} else {
				fb_reply("OKAY", "");
			}
		} else if (starts_with(cmd, "oem memmax")) {
			/* "oem memmax MB": the most the kernel's window may be, for this session (tests; before "oem ramdisk") */
			const char *a = cmd + 10;

			while (*a == ' ') {
				a++;
			}
			if (win_size != 0 || parse_number(a, 10) < 4096) {
				fb_reply("FAIL", win_size != 0 ? "the window is chosen already" : "4096 MB at least");
				return;
			}
			mem_max = parse_number(a, 10) << 20;
			SAY("memory: the kernel's window %d MB at most\n", mem_max >> 20);
			fb_reply("OKAY", "");
		} else if (starts_with(cmd, "oem stage away")) {
			/* downloads into 64 MB of the firmware's below 0xc0000000 (tests; before "oem ramdisk") */
			if (win_size != 0) {
				fb_reply("FAIL", "the window is chosen already");
				return;
			}
			stage_away();
			fb_reply("OKAY", "");
		} else if (starts_with(cmd, "oem stage back")) {
			/* downloads at PAYLOAD_BASE again, as before stage_away (tests; before "oem ramdisk") */
			if (win_size != 0) {
				fb_reply("FAIL", "the window is chosen already");
				return;
			}
			payload_at = PAYLOAD_BASE;
			payload_max = PAYLOAD_SMALL_SIZE;
			SAY("stage: downloads at %x again\n", payload_at);
			fb_reply("OKAY", "");
		} else if (starts_with(cmd, "oem dsu")) {
			dsu_command(cmd);                 /* (dsu.c: "oem dsu", "oem dsu load N") */
		} else if (starts_with(cmd, "oem ramdisk")) {
			/* "oem ramdisk": the next download is a root image for the resident area; "oem ramdisk none" drops it */
			struct payload_info pi;

			if (starts_with(cmd, "oem ramdisk none")) {
				resident_rd_size = 0;
				fb_reply("OKAY", "");
				return;
			}
			parse_payload(&pi, 0);
			log_len = 0;
			if (!choose_window(&pi) || win_size <= RESIDENT_RD_OFFSET + RESIDENT_RD_RESERVE) {
				SAY("memory: no window for the kernel\n");
				fb_reply("FAIL", "no memory window");
				return;
			}
			SAY("memory: %d MB for the kernel from %x; the system image goes at %x\n", win_size >> 20, win_base,
			    win_base + RESIDENT_RD_OFFSET);
			download_to_ramdisk = 1;
			fb_reply("OKAY", "");
		} else if (starts_with(cmd, "download:")) {
			uint64_t total = parse_number(cmd + 9, 16), got = 0;
			uint64_t limit = PAYLOAD_MAX_SIZE - 0x100000;
			uint8_t *dest = (uint8_t *)(uintptr_t)payload_at;
			int to_ramdisk = download_to_ramdisk;

			download_to_ramdisk = 0;
			if (to_ramdisk) {
				limit = win_size - RESIDENT_RD_OFFSET - RESIDENT_RD_RESERVE;
				dest = (uint8_t *)(win_base + RESIDENT_RD_OFFSET);
				resident_rd_size = 0;
			}
			if (total == 0 || total > limit) {
				fb_reply("FAIL", "bad size");
				return;
			}
			fb_reply_data(total);
			uint64_t began = READ_SYSREG(CNTVCT_EL0), shown = 0;
#if defined(LOADER_ALIOTH)
			if (usb_own) {
				got = usb_own_download(dest, total);    /* (straight into its place, 8 MB a transfer) */
			}
#endif
			while (got < total && !usb_own_active()) {
				uint64_t want = total - got > USB_CHUNK ? USB_CHUNK : total - got;
				int64_t r = usb_rx(usb_rx_buf, want);
				if (r <= 0) {
					break;
				}
				memcpy(dest + got, usb_rx_buf, (size_t)r);
				got += (uint64_t)r;
				if (got - shown >= (256ULL << 20)) {
					shown = got;
					SAY("  %d of %d MB\n", got >> 20, total >> 20);
				}
			}
			if (got == total) {
				if (to_ramdisk) {
					resident_rd_size = total;
				}
				last_download_at = (uint64_t)(uintptr_t)dest;
				last_download_len = total;
				SAY("  %s: %d MB in %d s\n", to_ramdisk ? "the system image is in" : "received", (total + (1 << 19)) >> 20,
				    seconds_since(began));
				fb_reply("OKAY", "");
			} else {
				SAY("  the upload stopped at %d of %d MB\n", got >> 20, total >> 20);
				fb_reply("FAIL", "short download");
			}
		} else if (starts_with(cmd, "upload")) {
			uint64_t sent = 0;
			fb_reply_data(staged_len);
			while (sent < staged_len) {
				uint64_t chunk = staged_len - sent > USB_CHUNK ? USB_CHUNK : staged_len - sent;
				if (usb_tx((const uint8_t *)staged_data + sent, chunk) < 0) {
					break;
				}
				sent += chunk;
			}
			/* (not after a chunk that did not go: the host still waits for data, and an OKAY would be taken for it) */
			if (sent == staged_len) {
				fb_reply("OKAY", "");
			}
		} else if (starts_with(cmd, "oem peek ")) {
			/*
			 * (2026-12-06, work/notes/untethered-1206.md: does the kernel's IMEM restart cookie -- `reboot oem-NN` writes
			 * 0x6f656dNN at 0x146bf65c -- survive XBL and ABL?) "oem peek ADDR" (hex): the 32-bit word there and the 7
			 * after it, read only, and only inside the system IMEM (0x14680000-0x146c0000): anywhere else nothing is read
			 * (a read of an address the secure world keeps would hang the phone).
			 */
			uint64_t addr = parse_number(cmd + 9, 16) & ~3ULL;

			if (addr < 0x14680000ULL || addr + 32 > 0x146c0000ULL) {
				fb_reply("FAIL", "only inside the system IMEM (14680000..146c0000)");
			} else {
				const volatile uint32_t *w = (const volatile uint32_t *)(uintptr_t)addr;

				for (int half = 0; half < 2; half++) {          /* (two lines: fb_text holds 64 characters) */
					struct fb_text t = { { 0 }, 0 };

					ft_hex(&t, addr + 16 * (uint64_t)half);
					ft_str(&t, ":");
					for (int i = 0; i < 4; i++) {
						ft_str(&t, " ");
						ft_hex(&t, w[4 * half + i]);
					}
					fb_reply("INFO", t.s);
				}
				fb_reply("OKAY", "");
			}
		} else if (starts_with(cmd, "oem verify")) {
			/*
			 * The CRC-32 (zlib's) of the last download, in an INFO line for the host to compare with its file's: the
			 * loader's own link puts a download straight into its place by DMA, above 4 GB too, and nothing else would
			 * see a byte of it wrong. The instructions are checked against the bit loop on the first 4 KB first.
			 */
			const uint8_t *p = (const uint8_t *)(uintptr_t)last_download_at;
			uint64_t began = READ_SYSREG(CNTVCT_EL0), probe = last_download_len < 4096 ? last_download_len : 4096;
			uint32_t mark = log_len, c = 0xffffffffu;

			if (busy || last_download_len == 0) {
				fb_reply("FAIL", busy ? "a kernel is running" : "no download yet");
				return;
			}
			if (~crc32_fast(0xffffffffu, p, probe) != ufs_crc32(p, probe)) {
				fb_reply("FAIL", "the CRC32 instructions disagree with the bit loop");
				return;
			}
			for (uint64_t done = 0; done < last_download_len;) {
				uint64_t n = last_download_len - done > (64ULL << 20) ? (64ULL << 20) : last_download_len - done;

				c = crc32_fast(c, p + done, n);
				done += n;
				wdt_pet();
			}
			print("crc32 %x, %d bytes at %x, %d ms", (uint64_t)(uint32_t)~c, last_download_len, last_download_at,
			    (READ_SYSREG(CNTVCT_EL0) - began) * 1000 / READ_SYSREG(CNTFRQ_EL0));
			log_buf[log_len] = 0;
			fb_reply("INFO", log_buf + mark);
			log_len = mark;
			fb_reply("OKAY", "");
		} else if (starts_with(cmd, "oem screenshot")) {
			/* stage the raw framebuffer; "getvar screen" gives its geometry */
			if (SCREEN.base == 0) {
				fb_reply("FAIL", "no display");
				return;
			}
			staged_data = (const char *)(uintptr_t)SCREEN.base;
			staged_len = (uint64_t)SCREEN.stride * SCREEN.height;
#ifdef LOADER_ALIOTH
			{
				/*
				 * The kernel flips VIG0 (0xae05014) between buffers in the display's reserved memory. iOS's
				 * surfaces there are 1125 x 2436 with rows of up to 1152 pixels: 11.2 MB, more than the panel's
				 * 1080 x 2400, so the panel-sized copy lost their last 186 rows (2026-10-31). All of it, then,
				 * where it fits; tools/k40.py keeps the rows beyond the panel's, tools/fixshot.py cuts them again.
				 */
				uint64_t scanned = *(volatile uint32_t *)(uintptr_t)0x0ae05014ULL, surface = 4608ULL * 2436;
				/* (VIG0's source as the engine reads it: SRC_SIZE h << 16 | w, SRC_YSTRIDE0 -- the surfaces' rows differ:
				 * the home screen's 4608 bytes, a game's other, 2026-11-06; said in the reply for tools/k40.py) */
				uint32_t src_size = *(volatile uint32_t *)(uintptr_t)0x0ae05000ULL;
				uint32_t src_w = src_size & 0xffff, src_h = src_size >> 16;
				uint32_t src_stride = *(volatile uint32_t *)(uintptr_t)0x0ae05024ULL & 0xffff;
				char where[48];
				if (src_w >= 64 && src_w <= 2048 && src_h >= 64 && src_h <= 3072 && src_stride >= src_w * 4 &&
				    (uint64_t)src_stride * src_h <= SCAN_SLOT_BYTES) {
					surface = (uint64_t)src_stride * src_h;
				}
				if (scanned >= 0x9C000000ULL && scanned + staged_len <= 0x9E300000ULL) {
					staged_data = (const char *)(uintptr_t)scanned;
					if (scanned != SCREEN.base && surface > staged_len && scanned + surface <= 0x9E300000ULL)
						staged_len = surface;
				} else if (scan_slots_n != 0 && scanned >= scan_slots_pa &&
				    scanned + surface <= scan_slots_pa + scan_slots_n * SCAN_SLOT_BYTES) {
					/* one of the slots taken from the firmware for the kernel (scan_slots_take): this loader's memory,
					 * written by the GPU and the kernel's write-combined mapping (no stale lines of ours read back) */
					staged_data = (const char *)(uintptr_t)scanned;
					staged_len = surface;
					flush_dcache(scanned, scanned + surface);
				}
				/*
				 * The address VIG0 scans, in the reply: once (2026-11-01, a game on the screen) the copy was the
				 * panel buffer's, the scanned one outside the display's memory -- which is not read from here
				 * (who knows what is there), only said, to find out where the kernel put it.
				 */
				static const char hex[] = "0123456789abcdef";
				where[0] = '0';
				where[1] = 'x';
				for (int i = 0; i < 8; i++)
					where[2 + i] = hex[(scanned >> (28 - 4 * i)) & 15];
				/* then " W H STRIDE" of the source (decimal) */
				{
					uint32_t vals[3] = { src_w, src_h, src_stride };
					int at = 10;

					for (int v = 0; v < 3; v++) {
						char digits[8];
						int nd = 0;
						uint32_t x = vals[v];

						where[at++] = ' ';
						do {
							digits[nd++] = (char)('0' + x % 10);
							x /= 10;
						} while (x != 0 && nd < 7);
						while (nd > 0) {
							where[at++] = digits[--nd];
						}
					}
					where[at] = 0;
				}
				fb_reply("OKAY", where);
			}
#else
			fb_reply("OKAY", "");
#endif
		} else if (starts_with(cmd, "oem recording")) {
			/* stage what the kernel's display driver recorded (boot-arg rec_secs) */
			if (recording_data == NULL) {
				fb_reply("FAIL", "no recording");
				return;
			}
			staged_data = recording_data;
			staged_len = recording_len;
			fb_reply("OKAY", "");
		} else if (starts_with(cmd, "oem sound")) {
			/* stage what the kernel recorded of the sound (boot-arg rec_sound) */
			if (sound_data == NULL) {
				fb_reply("FAIL", "no sound recording");
				return;
			}
			staged_data = sound_data;
			staged_len = sound_len;
			fb_reply("OKAY", "");
		} else if (starts_with(cmd, "oem clearscreen")) {
			if (SCREEN.base != 0) {
				memset((void *)(uintptr_t)SCREEN.base, 0, (size_t)SCREEN.stride * SCREEN.height);
			}
			fb_reply("OKAY", "");
		} else if (starts_with(cmd, "oem run") || starts_with(cmd, "oem selftest")) {
			int selftest = starts_with(cmd, "oem selftest");
			const char *arg = cmd + 7;
			while (*arg == ' ') {
				arg++;
			}
			int have_cp = selftest || (*arg >= '0' && *arg <= '9');
			uint64_t cp = selftest ? CHECKPOINT_SELFTEST : parse_number(arg, 10);

			set_result("running", cp, 0);
			completed_log_len = 0;
			fb_reply("OKAY", "");
			log_len = 0;
			SAY("run: the kernel starts; the screen is its own until it is back\n");
			print("== XNULOADER run (usb) ==\n");
			if (!run_kernel(have_cp, cp)) {
				set_result("not-started", 0, 0);
				compose_logs(NULL, 0);
			}
			SAY("run: over -- %s\n", last_result);
			usb_lost_in_run = usb_host_gone();
			if (usb_lost_in_run) {
				SAY("usb: the PC lost this link during the run (the cable moved?): unplug it and plug it in again\n");
			}
		} else if (starts_with(cmd, "oem hang")) {
			fb_reply("OKAY", "watchdog test: not petting any more");
			for (;;) {
			}
		} else if (starts_with(cmd, "oem memmap")) {
			/* the firmware's memory map into the log (then "oem log" and fetch it) */
			completed_log_len = 0;
			print_memory_map();
			fb_reply("OKAY", "");
		} else if (starts_with(cmd, "oem log")) {
			if (busy) {
				compose_live_log(running_live, running_slide);
			} else if (completed_log_len) {
				/* Keep the full completed kernel log: the console echo can
				 * exceed log_buf, and a final live poll must not replace it. */
				staged_data = out_buf;
				staged_len = completed_log_len;
			} else {
				compose_logs(NULL, 0);
			}
			fb_reply("OKAY", "");
		} else if (starts_with(cmd, "reboot") || starts_with(cmd, "oem reboot")) {
			fb_reply("OKAY", "");
			BS->stall(200000);
			ST->rt->reset_system(0 /* EfiResetCold */, 0, 0, NULL);
		} else {
			fb_reply("FAIL", "unknown command");
		}
	}
}

/*
 * A kernel is running on another core and this one watches it: see whether the host has said
 * something meanwhile, without waiting for it to. This is how a run can be asked to end, and
 * the screen and the log be had while it lasts.
 */
static void
usb_poll_command(void)
{
	uint32_t msg = UsbDeviceEventNoEvent;
	uint64_t size = 0, n;
	usb_device_event_data data;
	char cmd[128];

	if (USB == NULL || usb_lent) {
		return;         /* this run was not started over USB, or the kernel has the controller */
	}
#if defined(LOADER_ALIOTH)
	if (usb_own) {
		uint32_t moved = 0;
		int r;

		usb_own_poll();
		if (!usb_rx_queued && usb_connected && usb_own_powered()) {
			flush_dcache((uint64_t)(uintptr_t)usb_rx_buf, (uint64_t)(uintptr_t)usb_rx_buf + 512);
			usb_rx_queued = dwc3_bulk(usb_dwc, 0, (uint64_t)(uintptr_t)usb_rx_buf, 512) == 0;
		}
		if (!usb_rx_queued || (r = dwc3_bulk_done(usb_dwc, 0, &moved)) == 0) {
			return;
		}
		usb_rx_queued = 0;
		if (r < 0 || moved == 0) {
			return;
		}
		flush_dcache((uint64_t)(uintptr_t)usb_rx_buf, (uint64_t)(uintptr_t)usb_rx_buf + moved);
		usb_last_command_at = READ_SYSREG(CNTVCT_EL0);
		n = moved < sizeof(cmd) - 1 ? moved : sizeof(cmd) - 1;
		memcpy(cmd, usb_rx_buf, (size_t)n);
		cmd[n] = 0;
		fb_command(cmd);
		return;
	}
#endif
	if (!usb_rx_queued && usb_connected && !EFI_ERROR(USB->send(USB_EP_OUT, 511, usb_rx_buf))) {
		usb_rx_queued = 1;
	}
	USB->handle_event(&msg, &size, &data);
	usb_note_event(msg, &data);
	if (msg == UsbDeviceEventDeviceStateChange) {
		usb_state_change(data.device_state, "while the kernel runs");
		return;
	}
	if (msg != UsbDeviceEventTransferNotification || data.transfer.endpoint_index != USB_EP_OUT) {
		return;
	}
	usb_rx_queued = 0;
	if (data.transfer.status != UsbDeviceTransferStatusCompleteOK || data.transfer.bytes_completed == 0) {
		return;
	}
	usb_last_command_at = READ_SYSREG(CNTVCT_EL0);
	n = data.transfer.bytes_completed < sizeof(cmd) - 1 ? data.transfer.bytes_completed : sizeof(cmd) - 1;
	memcpy(cmd, usb_rx_buf, (size_t)n);
	cmd[n] = 0;
	fb_command(cmd);
}

#if defined(LOADER_ALIOTH)
/*
 * A kernel with all the cores may drive the USB controller itself (hakios.usb.c, usb=2: a serial port for
 * iOS). The firmware's USB driver has then lost the controller, and this link comes back only by being
 * started again. The kernel leaves its own event buffer in the controller (DWC3 GEVNTADRLO(0)), which is
 * how that is seen here. If the restart fails: a cold reset -- Android boots and the phone is reachable
 * again (adb), nothing is lost.
 */
#define ALIOTH_DWC3_GEVNTADRLO0 0x0a60c400ULL
static uint32_t usb_event_buffer_before;

static void
alioth_usb_note(void)
{
	usb_event_buffer_before = *(volatile uint32_t *)(uintptr_t)ALIOTH_DWC3_GEVNTADRLO0;
}

static void
alioth_usb_take_back(void)
{
	uint32_t now;

	if (USB == NULL) {
		return;
	}
	now = *(volatile uint32_t *)(uintptr_t)ALIOTH_DWC3_GEVNTADRLO0;
	if (now == usb_event_buffer_before && !usb_lent) {
		return;
	}
	print("usb: the kernel %s (event buffer %x, the firmware's was %x): restarting the link\n",
	    now != usb_event_buffer_before ? "drove the controller" : "had the controller lent but left it as it was", (uint64_t)now,
	    (uint64_t)usb_event_buffer_before);
	if (usb_own) {
		/*
		 * The loader's own link: from scratch again, as the kernel's core left the controller. The first usb=3 run lent
		 * from it ended in the cold reset here with nothing left to read (2026-11-04 00:58: Android up 169 s after the
		 * epoch of a 150 s run, no log) -- so the controller's state first, three tries, and a failure kept on the
		 * screen for a minute before the reset, for a photo. Without power or clocks, the watch brings them back.
		 */
		usb_lent = 0;
		usb_own_say_regs("back from the kernel");
		if (!usb_own_powered()) {
			SAY("usb (own): no power or clocks after the run: the watch turns them on and starts the device side\n");
			return;
		}
		for (int attempt = 1; attempt <= 3; attempt++) {
			int r = usb_own_bring_up();

			if (r == 0) {
				if (attempt > 1) {
					SAY("usb (own): the link came back at try %d\n", (uint64_t)attempt);
				}
				alioth_usb_note();
				return;
			}
			SAY("usb (own): THE LINK DID NOT COME BACK, try %d of 3 (-%d)\n", (uint64_t)attempt, (uint64_t)-r);
			usb_own_say_regs("after that try");
			(void)dwc3_stop(usb_dwc);
			usb_own_wait_ms(1000);
		}
		for (int left = 60; left > 0; left -= 10) {
			SAY("usb: THE LOADER'S OWN LINK DID NOT COME BACK AFTER THE RUN -- a cold reset (Android) in %d s; "
			    "please photograph the lines above\n", (uint64_t)left);
			usb_own_wait_ms(10000);
		}
		ST->rt->reset_system(0 /* EfiResetCold */, 0, 0, NULL);
	}
	if (!usb_lent) {
		(void)USB->stop();
	}
	usb_lent = 0;
	usb_connected = 0;
	usb_rx_queued = 0;
	if (!usb_start()) {
		print("usb: THE LINK DID NOT COME BACK: cold reset (Android boots)\n");
		BS->stall(200000);
		ST->rt->reset_system(0 /* EfiResetCold */, 0, 0, NULL);
	}
	alioth_usb_note();
}
#endif

static void
usb_command_loop(void)
{
	screen_quiet = 1;
	for (;;) {
		char cmd[128];
		int64_t n;

		if (!usb_connected) {
			usb_wait(0xff); /* returns on the next cable state change */
			continue;
		}
		n = usb_rx(usb_rx_buf, 511);
		if (n <= 0) {
			continue;
		}
		usb_last_command_at = READ_SYSREG(CNTVCT_EL0);
		if (n > (int64_t)sizeof(cmd) - 1) {
			n = sizeof(cmd) - 1;
		}
		memcpy(cmd, usb_rx_buf, (size_t)n);
		cmd[n] = 0;
		fb_command(cmd);
	}
}

/* ------------------------------------------------------------------------ */

/*
 * QEMU's "ramfb" display shows whatever guest memory it is told to, in any size; the firmware
 * only offers a few small landscape modes of it. So we point it at memory of our own with the
 * shape of the iPhone's screen, through the fw_cfg file "etc/ramfb" (the firmware's own mode
 * is simply replaced). In QEMU the display is then exactly what iOS expects; on the real phone
 * the kernel's display driver scales that picture to the panel.
 */
#define PHONE_WIDTH     1125            /* the screen of the iPhone X, whose identity we carry */
#define PHONE_HEIGHT    2436
#define FW_CFG_BASE     0x09020000ULL   /* QEMU virt: data at +0, selector at +8, DMA address at +16 */
#define FW_CFG_FILE_DIR 0x19
#define FW_CFG_DMA_SELECT 0x08
#define FW_CFG_DMA_WRITE  0x10

static uint32_t
be32(uint32_t v)
{
	return __builtin_bswap32(v);
}

static void
fw_cfg_read(void *buf, uint32_t len)
{
	for (uint32_t i = 0; i < len; i++) {
		((uint8_t *)buf)[i] = *(volatile uint8_t *)FW_CFG_BASE;
	}
}

static void
ramfb_phone_screen(void)
{
	static struct {
		uint64_t addr;
		uint32_t fourcc, flags, width, height, stride;
	} __attribute__((packed)) cfg;
	static struct {
		uint32_t control, length;
		uint64_t address;
	} dma;
	struct {
		uint32_t size;
		uint16_t select, reserved;
		char name[56];
	} file;
	uint32_t count, select = 0;
	uint64_t fb = 0, bytes = (uint64_t)PHONE_WIDTH * 4 * PHONE_HEIGHT;

	*(volatile uint16_t *)(FW_CFG_BASE + 8) = __builtin_bswap16(FW_CFG_FILE_DIR);
	fw_cfg_read(&count, sizeof(count));
	count = be32(count);
	for (uint32_t i = 0; i < count && i < 256 && select == 0; i++) {
		fw_cfg_read(&file, sizeof(file));
		if (str_eq(file.name, "etc/ramfb")) {
			select = __builtin_bswap16(file.select);
		}
	}
	if (select == 0 || EFI_ERROR(BS->allocate_pages(AllocateAnyPages, EfiLoaderData, (bytes + 0xFFF) >> 12, &fb))) {
		return;
	}
	memset((void *)(uintptr_t)fb, 0, (size_t)bytes);
	cfg.addr = __builtin_bswap64(fb);
	cfg.fourcc = be32(0x34325258);          /* 'XR24': blue, green, red, unused */
	cfg.flags = 0;
	cfg.width = be32(PHONE_WIDTH);
	cfg.height = be32(PHONE_HEIGHT);
	cfg.stride = be32(PHONE_WIDTH * 4);
	dma.control = be32(select << 16 | FW_CFG_DMA_SELECT | FW_CFG_DMA_WRITE);
	dma.length = be32(sizeof(cfg));
	dma.address = __builtin_bswap64((uint64_t)(uintptr_t)&cfg);
	*(volatile uint64_t *)(FW_CFG_BASE + 16) = __builtin_bswap64((uint64_t)(uintptr_t)&dma);
	if (dma.control != 0) {
		print("ramfb: control %x after the request\n", (uint64_t)be32(dma.control));
		return;
	}
	SCREEN.base = fb;
	SCREEN.width = PHONE_WIDTH;
	SCREEN.height = PHONE_HEIGHT;
	SCREEN.stride = PHONE_WIDTH * 4;
}

#include "flashboot.c"

efi_status EFIAPI
efi_main(efi_handle image, efi_system_table *st)
{
	static const efi_guid gop_guid = EFI_GOP_GUID;
	struct payload_info pi;

	ST = st;
	BS = st->bs;
	IMAGE = image;

	BS->set_watchdog_timer(0, 0, 0, NULL);
	/* (light grey, not white: an OLED, and text that stays -- screen_idle_begin) */
	if (ST->con_out != NULL && ST->con_out->set_attribute != NULL) {
		(void)ST->con_out->set_attribute(ST->con_out, EFI_LIGHTGRAY);
	}
	print("== XNULOADER v3 ==\n");
	print("CurrentEL=%x MIDR=%x MMFR0=%x CNTFRQ=%d image=%x\n", READ_SYSREG(CurrentEL) >> 2, READ_SYSREG(MIDR_EL1),
	    READ_SYSREG(ID_AA64MMFR0_EL1), READ_SYSREG(CNTFRQ_EL0), (uint64_t)(uintptr_t)&__ImageBase);

	PLAT = &platform_qemu_virt;
	if (EFI_ERROR(BS->locate_protocol(&gop_guid, NULL, (void **)&GOP)) || GOP->mode == NULL ||
	    GOP->mode->info == NULL || GOP->mode->fb_base == 0) {
		GOP = NULL;                     /* no display (QEMU without -device ramfb) */
	} else {
		SCREEN.base = GOP->mode->fb_base;
		SCREEN.width = GOP->mode->info->width;
		SCREEN.height = GOP->mode->info->height;
		SCREEN.stride = GOP->mode->info->pixels_per_scanline * 4;
		for (unsigned i = 0; i < sizeof(platforms) / sizeof(platforms[0]); i++)
			if (platforms[i]->fb_base == SCREEN.base)
				PLAT = platforms[i];
		#ifndef LOADER_UMI
		if (PLAT == &platform_qemu_virt)
			ramfb_phone_screen();
#endif
		print("display %d x %d at %x\n", (uint64_t)SCREEN.width, (uint64_t)SCREEN.height, SCREEN.base);
	}
#if defined(LOADER_ALIOTH)
	/* Do not turn an unknown phone framebuffer into QEMU's MMIO platform. */
	if (GOP == NULL || SCREEN.width != 1080 || SCREEN.height != 2400 || SCREEN.base != platform_alioth.fb_base) {
		print("alioth: expected GOP 1080 x 2400 at 9c000000; refusing kernel handoff\n");
		return 0x8000000000000003ULL; /* EFI_UNSUPPORTED */
	}
	PLAT = &platform_alioth;
#elif defined(LOADER_UMI)
	/* Do not turn an unknown phone framebuffer into QEMU's MMIO platform. */
	if (GOP == NULL || SCREEN.width != 1080 || SCREEN.height != 2340) {
		print("UMI: expected GOP 1080 x 2340; refusing kernel handoff\n");
		return 0x8000000000000003ULL; /* EFI_UNSUPPORTED */
	}
	PLAT = &platform_umi;
#endif
	print("platform %s\n", PLAT->name);

	install_exception_hook();
	wdt_arm();
#if defined(LOADER_ALIOTH)
	panel_dim_for_loader();
#endif

	int have_payload = parse_payload(&pi, 0);
	if (have_payload && pi.usb_mode && usb_start()) {
#if defined(LOADER_ALIOTH)
		/* the host's downloads off 0xf0000000, which splits the 11 GB block the kernel's window can now be */
		stage_away();
#endif
		flush_log();
		usb_command_loop();
	}

	/*
	 * One-shot mode: run the kernel that came with the image, then reset. A payload with the loader alone
	 * (an installed device's boot partition: common/flash/install.sh) has no kernel: that is the menu's.
	 */
	if (have_payload && pi.kernel != NULL) {
#if defined(LOADER_ALIOTH)
		/*
		 * (2026-12-02) One-shot: the system image from Android's DSU (dsu.c) -- the kernel, its root disk and its
		 * arguments came in this payload. VERIFIED from "fastboot boot" (12-02 03:43). NOT slot.c's slot_back(): flag
		 * bits alone are not a slot switch on this phone -- its ABL keeps the slot in every _a/_b pair's type GUIDs and
		 * the UFS boot LUN as well (SetActiveSlot -> SwitchPtnSlots); a flags-only switch to b (iOS Boot 0.2) was
		 * refused, and ABL's own set_active back then swapped the GUIDs the wrong way round -- nothing booted until the
		 * unit's original GPT was written back (fastboot flash partition:4). slot.c stays out of the build.
		 */
		if (pi.resident == NULL && pi.resident_rd == 0) {
			(void)dsu_for_one_shot();
		}
		/*
		 * The screen is the kernel's from here, and the log stays in the log: as usb_command_loop() has it. (12-02 03:5x:
		 * without this, every line the kernel said was drawn by the firmware's slow text console as the run ended --
		 * the owner saw minutes of log scroll by before the reset.)
		 */
		screen_quiet = 1;
#endif
		run_kernel(0, 0);
#if defined(LOADER_ALIOTH)
		SAY("run: over: the phone restarts (slot a: Android)\n");
#endif
		reboot();
	}
	/* No kernel: an installed device booting on its own -- the menu, the bundle from darwin, Android */
	fb_standalone();
	reboot();
	return 0;
}

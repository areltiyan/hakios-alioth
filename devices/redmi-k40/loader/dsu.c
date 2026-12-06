/* ------------------------------------------------------------------------ */
/* The system image as an Android DSU image ("oem dsu")                     */
/*
 * Included by loader.c, after fb_reply(). (2026-12-01) From upstream HakiOS `common`'s loader
 * (arch/arm64/boot/src/dsu_extents.c, dsu_place.c, dsu.c), for the Redmi K40, reading only.
 *
 * Android's Dynamic System Updates keep an installed image in userdata as a pinned file, written
 * beneath the metadata encryption: libfiemap maps it with dm-linear onto the raw partition and
 * writes it through that, so on the storage it is plaintext -- which is what a file of userdata
 * (darwinfile.c) is not on this phone, whose userdata is encrypted block by block (dm-default-key).
 * Where the image lies, libfiemap writes down in /metadata/gsi/dsu/<slot>/lp_metadata: a liblp
 * geometry block (4 KB) followed by a metadata header and tables whose one partition, "system_gsi",
 * lists the extents in 512-byte sectors of userdata. /metadata is not encrypted; this loader has no
 * ext4 reader and does not need one: the file is small, and its blocks are found by their magic in
 * the raw partition.
 *
 *   "oem dsu"          say what was found (read only)
 *   "oem dsu load N"   read the first N bytes (hex) of system_gsi into the resident area: the image the
 *                      kernel mounts as /dev/md0, as "oem ramdisk" and a download of N bytes over USB
 *                      would have put it there -- without the 90 s of USB, and without a partition of
 *                      this port's own (nothing of Android's moves; gsi_tool wipe takes the image away)
 *   "oem dsu write"    (2026-12-06) the resident image written over system_gsi, through its own extents, read back
 * Nothing else here writes to the storage (upstream's "oem dsu patch" is not taken over).
 */

/* (partition_named() and dsu_place.c: in dsu_data.c, included before block_start(), which needs them too) */

static void dsu_command_said(char *cmd);

/* (2026-12-02) on the screen as well, as SAY() has it: what was found is for whoever looks at the phone (12-02 01:4x: an
 * "oem dsu" on the old loader answered "no DSU image" and nothing said why) */
static void
dsu_command(char *cmd)
{
	int quiet = screen_quiet;

	if (running_live == NULL) {
		screen_quiet = 0;
	}
	dsu_command_said(cmd);
	screen_quiet = quiet;
}

/*
 * The DSU image found and checked: 0 and why, or 1 with its userdata block device and the APFS container's own size
 * (nx_block_size x nx_block_count -- the image as built, without the zeros it was padded with).
 * (2026-12-02) Is it written in plaintext, as libfiemap is said to write it beneath dm-default-key? The image's first
 * block is an APFS container superblock ("NXSB" at 32) if so; on this phone's encrypted userdata a file read raw is
 * noise (darwinfile.c's trouble). Never loaded otherwise. VERIFIED 12-02: plaintext.
 */
static const char *
dsu_ready(efi_block_io **data, uint64_t *container)
{
	uint64_t bs, n;
	int apfs;

	if (!dsu_find(data)) {
		return "no DSU image (see oem log)";
	}
	bs = (*data)->media->block_size, n = bs < 4096 ? 4096 : bs;
	if (bs < 512 || n > sizeof(ufs_buffer) || dsu_read(*data, 0, n, ufs_buffer) != 0) {
		return "system_gsi's first block cannot be read";
	}
	apfs = memcmp(ufs_buffer + 32, "NXSB", 4) == 0;
	print("dsu: system_gsi's first block %s\n", apfs ? "is an APFS container (NXSB): in plaintext on the storage" :
	    "is NOT an APFS container: encrypted on the storage, or not this port's image");
	if (!apfs) {
		return "system_gsi is not a plaintext APFS image (see oem log)";
	}
	*container = (uint64_t)*(const uint32_t *)(ufs_buffer + 36) * *(const uint64_t *)(ufs_buffer + 40);
	print("dsu: the APFS container is %d bytes\n", *container);
	return NULL;
}

/* `want` bytes of system_gsi into the resident area (the window's, as "oem ramdisk" would have it): NULL, or why not */
static const char *
dsu_load(efi_block_io *data, uint64_t want)
{
	struct payload_info pi;
	uint64_t got = 0, t0;
	uint8_t *dest;

	parse_payload(&pi, 0);
	if (want == 0 || want > dsu_bytes || !choose_window(&pi) || win_size <= RESIDENT_RD_OFFSET + RESIDENT_RD_RESERVE ||
	    want > win_size - RESIDENT_RD_OFFSET - RESIDENT_RD_RESERVE) {
		return "bad size or no memory window";
	}
	dest = (uint8_t *)(win_base + RESIDENT_RD_OFFSET);
	resident_rd_size = 0;
	t0 = READ_SYSREG(CNTVCT_EL0);
	for (unsigned x = 0; x < dsu_extents && got < want; x++) {
		uint64_t bs = data->media->block_size, start = dsu_extent[x].sector * 512, left = dsu_extent[x].count * 512;

		if (bs == 0 || start % bs || left % bs) {
			return "extent not block aligned";
		}
		while (left > 0 && got < want) {
			uint64_t n = left < (8u << 20) ? left : (8u << 20);

			if (want - got < n) {
				n = (want - got + bs - 1) / bs * bs;
			}
			if (EFI_ERROR(data->read_blocks(data, data->media->media_id, start / bs, n, dest + got))) {
				print("dsu: read failed at sector %x\n", start / 512);
				return "read failed";
			}
			start += n;
			left -= n;
			got += n;
			wdt_pet();
		}
	}
	clean_dcache((uint64_t)(uintptr_t)dest, (uint64_t)(uintptr_t)dest + want);
	resident_rd_size = want;
	/* (12-06, work/notes/kit-hfs-1206.md 4.1) "oem verify" CRCs this as it does a download's: the kit compares it with
	   its own system.apfs before it trusts the DSU image */
	last_download_at = (uint64_t)(uintptr_t)dest;
	last_download_len = want;
	SAY("dsu: %d bytes of system_gsi read into the resident area (%x) in %d ms\n", want, win_base + RESIDENT_RD_OFFSET,
	    (READ_SYSREG(CNTVCT_EL0) - t0) / (READ_SYSREG(CNTFRQ_EL0) / 1000));
	return NULL;
}

/*
 * (2026-12-06, work/notes/kit-hfs-1206.md 4.4) "oem dsu write": the system image in the resident area -- what "oem
 * ramdisk" and a download of a new system.apfs put there -- written over system_gsi, so that a new kit's image goes in
 * without gsi_tool (a reinstall would take userdata_gsi, iOS's data, with it). Only through system_gsi's own extents
 * (nothing outside them is ever written), whole blocks, the last one padded with zeros; then flushed and read back
 * and compared. Refused unless system_gsi already is this port's image (dsu_ready(): its first block an APFS
 * container), the resident image is an APFS container too, and it fits system_gsi. Nothing else in this file writes.
 */
static const char *
dsu_write_resident(efi_block_io *data)
{
	uint8_t *src = (uint8_t *)(win_base + RESIDENT_RD_OFFSET);
	uint64_t len = resident_rd_size, bs = data->media->block_size, rounded, image_at = 0, offset = 0, t0;
	unsigned x;

	if (len == 0 || win_base == 0) {
		return "no system image in the resident area (oem ramdisk, then download it)";
	}
	if (memcmp(src + 32, "NXSB", 4) != 0) {
		return "the resident image is not an APFS container: nothing written";
	}
	if (bs < 512 || bs > sizeof(ufs_buffer) || data->media->read_only) {
		return "userdata cannot be written here";
	}
	rounded = (len + bs - 1) / bs * bs;
	if (rounded > dsu_bytes) {
		return "the image is larger than system_gsi: nothing written";
	}
	t0 = READ_SYSREG(CNTVCT_EL0);
	SAY("dsu: writing %d bytes of the resident image over system_gsi (%d extent(s))\n", len, (uint64_t)dsu_extents);
	for (int pass = 0; pass < 2; pass++) {          /* 0: write, 1: read back and compare */
		image_at = 0, offset = 0;
		for (x = 0; x < dsu_extents && offset < rounded; x++) {
			uint64_t extent_len = dsu_extent[x].count * 512;

			while (offset < rounded && offset < image_at + extent_len) {
				uint64_t at = dsu_extent[x].sector * 512 + (offset - image_at), piece = image_at + extent_len - offset;
				uint8_t *buf;

				if (piece > rounded - offset) {
					piece = rounded - offset;
				}
				if (piece > sizeof(ufs_buffer)) {
					piece = sizeof(ufs_buffer);
				}
				if (at % bs || piece % bs) {
					return "an extent is not block aligned: stopped";
				}
				if (pass == 0) {
					/* (the last block: its bytes past the image are zeros, not what the resident area holds there) */
					if (offset + piece > len) {
						memset(ufs_buffer, 0, piece);
						memcpy(ufs_buffer, src + offset, len - offset);
						buf = ufs_buffer;
					} else {
						buf = src + offset;
					}
					if (EFI_ERROR(data->write_blocks(data, data->media->media_id, at / bs, piece, buf))) {
						print("dsu: write failed at sector %x\n", at / 512);
						return "WRITE FAILED part way: system_gsi is not whole now (write it again)";
					}
				} else {
					if (EFI_ERROR(data->read_blocks(data, data->media->media_id, at / bs, piece, ufs_buffer)) ||
					    memcmp(ufs_buffer, src + offset, offset + piece > len ? len - offset : piece) != 0) {
						print("dsu: read back differs at sector %x\n", at / 512);
						return "READ BACK DIFFERS: system_gsi is not what was sent (write it again)";
					}
				}
				offset += piece;
				wdt_pet();
			}
			image_at += extent_len;
		}
		if (offset < rounded) {
			return "system_gsi's extents end before the image does";
		}
		if (pass == 0 && data->flush_blocks) {
			data->flush_blocks(data);
		}
	}
	SAY("dsu: system_gsi written and read back whole (%d bytes) in %d ms\n", len,
	    (READ_SYSREG(CNTVCT_EL0) - t0) / (READ_SYSREG(CNTFRQ_EL0) / 1000));
	return NULL;
}

static void
dsu_command_said(char *cmd)
{
	efi_block_io *data;
	uint64_t container;
	const char *why;

	log_len = 0;
	if ((why = dsu_ready(&data, &container)) != NULL) {
		fb_reply("FAIL", why);
		return;
	}
	if (str_eq(cmd, "oem dsu write")) {
		why = dsu_write_resident(data);
		fb_reply(why == NULL ? "OKAY" : "FAIL", why == NULL ? "" : why);
		return;
	}
	if (!starts_with(cmd, "oem dsu load ")) {
		fb_reply("OKAY", "");
		return;
	}
	why = dsu_load(data, parse_number(cmd + 13, 16));
	fb_reply(why == NULL ? "OKAY" : "FAIL", why == NULL ? "" : why);
}

/*
 * (2026-12-02) One-shot mode -- a payload with a kernel and no "usb" (iOS Boot's image in boot_b): the system image
 * from the DSU, its container's own length, before the kernel starts. 1 if it is in.
 */
static int
dsu_for_one_shot(void)
{
	efi_block_io *data;
	uint64_t container;
	const char *why;
	int quiet = screen_quiet;

	screen_quiet = 0;
	if ((why = dsu_ready(&data, &container)) == NULL) {
		why = dsu_load(data, container);
	}
	if (why != NULL) {
		SAY("dsu: the system image could not be loaded: %s\n", why);
	}
	screen_quiet = quiet;
	return why == NULL;
}

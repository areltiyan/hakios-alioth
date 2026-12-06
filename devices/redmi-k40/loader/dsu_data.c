/* ------------------------------------------------------------------------ */
/* darwin on Android's DSU: userdata_gsi as the port's data partition       */
/*
 * Included by loader.c after darwinfile.c, before block_start(). (2026-12-02) The system image is installed as an
 * Android DSU image (dsu.c), and gsi_tool made a writable userdata_gsi beside it (48 GiB on the development phone):
 * a pinned file of userdata that libfiemap writes beneath the metadata encryption, so on the storage it is plaintext
 * -- what the loader writes is what it reads back -- and its extents are in the same lp_metadata as system_gsi's.
 * Out of them this makes darwin: a block device of 4 KB blocks, an efi_block_io like darwinfile.c's, that the block
 * service gives the kernel as the partition "darwin" (BLOCK_PART_VIRTUAL). Everything after that is as it was made
 * for darwin: the kernel's /dev/rufs_darwin takes writes with ufs_write=1 only, from DD_WRITE_FIRST on (below), under
 * the var_busy claim, and userland/src/var_store.c keeps /private/var there (8 GiB in, two slots of 2 GiB) -- or
 * /dev/ufs_darwin_data holds it as HFS Plus (var_hfs=).
 *
 * What keeps a write from landing in Android's data -- as darwinfile.c has it, the map from the DSU's metadata:
 *   - the extents are taken only from an lp_metadata whose copies agree (dsu_find), each inside userdata
 *     (dsu_parse_named), on 4 KB boundaries, together at least what var_store needs;
 *   - every request is cut along them; a block outside the area is refused, never wrapped or clamped;
 *   - the area is used only when its block 0 carries this map's marker ("HKDSUDAT", the area's blocks, its number
 *     of extents and their sum). A new area -- gsid zeroes its first 4 KB -- is claimed with ufs_write=1 by writing
 *     the marker there (read back before it counts); a block 0 that is neither zero nor this marker means the map no
 *     longer is the one that block was written under, and then there is no darwin: no read, no write.
 * gsi_tool wipe takes the area away with its lp_metadata: no DSU, no darwin, and var_store finds nothing.
 */

/* the block device of the GPT partition named `name` (ASCII), or NULL -- as find_log_partition() looks */
static efi_block_io *
partition_named(const char *name)
{
	static const efi_guid part_guid = EFI_PARTITION_INFO_GUID;
	static const efi_guid blk_guid = EFI_BLOCK_IO_GUID;
	efi_handle *handles;
	uint64_t count;

	if (EFI_ERROR(BS->locate_handle_buffer(ByProtocol, &part_guid, NULL, &count, &handles))) {
		return NULL;
	}
	for (uint64_t i = 0; i < count; i++) {
		efi_partition_info *info;
		efi_block_io *bio;
		unsigned k = 0;

		if (EFI_ERROR(BS->handle_protocol(handles[i], &part_guid, (void **)&info)) || info->type != 2) {
			continue;
		}
		while (name[k] != 0 && info->name[k] == (char16)(uint8_t)name[k]) {
			k++;
		}
		if (name[k] == 0 && info->name[k] == 0 &&
		    !EFI_ERROR(BS->handle_protocol(handles[i], &blk_guid, (void **)&bio))) {
			return bio;
		}
	}
	return NULL;
}

#include "dsu_place.c"

#define DD_BLOCK        4096ULL
#define DD_MIN_BLOCKS   ((12ULL << 30) / DD_BLOCK)      /* var_store: 8 GiB in, two slots of 2 GiB */
#define DD_MARK         "HKDSUDAT"
/*
 * (2026-12-02) Where writes may begin: no iOS volume and no cryptexes are in this darwin (the system image is
 * system_gsi), so not at BLOCK_WRITE_FIRST but past the first megabyte, whose block 0 is the marker -- the kernel's
 * data volume (/dev/ufs_darwin_data, HFS Plus with var_hfs=) is then nearly all of userdata_gsi. var_store's slots,
 * 8 GiB in, are inside it: the kernel lets only one of the two write in a run.
 */
#define DD_WRITE_FIRST  256ULL

static efi_block_io *dd_host;                   /* userdata, the area's host */
static efi_block_io dd_bio;
static efi_block_media dd_media;
static uint64_t dd_blocks;                      /* the area's, of 4 KB */
static uint64_t dd_start[DSU_MAX_EXTENTS];      /* the area's first block in each extent */
static int dd_state;                            /* 0 not tried, 1 there, -1 not there */

static uint64_t
dd_sum(void)
{
	uint64_t h = 0xcbf29ce484222325ULL;

	for (unsigned i = 0; i < dsu_data_extents; i++) {
		h = (h ^ dsu_data_extent[i].sector) * 0x100000001b3ULL;
		h = (h ^ dsu_data_extent[i].count) * 0x100000001b3ULL;
	}
	return h;
}

/* the area's blocks lba.. (size bytes) through its extents, one piece of an extent at a time */
static efi_status
dd_io(int write, uint64_t lba, uint64_t size, void *buf)
{
	uint64_t hbs = dd_host->media->block_size, n = size / DD_BLOCK;
	uint8_t *p = buf;
	unsigned e = dsu_data_extents - 1;

	if (size % DD_BLOCK != 0 || lba >= dd_blocks || n > dd_blocks - lba) {
		return 0x8000000000000002ULL;           /* EFI_INVALID_PARAMETER: not inside the area */
	}
	while (n > 0) {
		uint64_t off, take, at;
		efi_status s;

		while (e > 0 && dd_start[e] > lba) {
			e--;
		}
		while (e < dsu_data_extents - 1 && dd_start[e + 1] <= lba) {
			e++;
		}
		off = lba - dd_start[e];
		take = dsu_data_extent[e].count * 512 / DD_BLOCK - off;
		if (take > n) {
			take = n;
		}
		at = (dsu_data_extent[e].sector * 512 + off * DD_BLOCK) / hbs;
		s = write ? dd_host->write_blocks(dd_host, dd_host->media->media_id, at, take * DD_BLOCK, p) :
		    dd_host->read_blocks(dd_host, dd_host->media->media_id, at, take * DD_BLOCK, p);
		if (EFI_ERROR(s)) {
			return s;
		}
		lba += take;
		n -= take;
		p += take * DD_BLOCK;
	}
	return 0;
}

static efi_status EFIAPI
dd_read(efi_block_io *self, uint32_t media_id, uint64_t lba, uint64_t size, void *buf)
{
	(void)self, (void)media_id;
	return dd_io(0, lba, size, buf);
}

static efi_status EFIAPI
dd_write(efi_block_io *self, uint32_t media_id, uint64_t lba, uint64_t size, void *buf)
{
	(void)self, (void)media_id;
	return dd_io(1, lba, size, buf);
}

static efi_status EFIAPI
dd_flush(efi_block_io *self)
{
	(void)self;
	return dd_host->flush_blocks ? dd_host->flush_blocks(dd_host) : 0;
}

static int
dd_marker_is_ours(const uint8_t *b)
{
	return memcmp(b, DD_MARK, 8) == 0 && *(const uint64_t *)(b + 8) == dd_blocks &&
	    *(const uint64_t *)(b + 16) == dsu_data_extents && *(const uint64_t *)(b + 24) == dd_sum();
}

/*
 * darwin's block device on userdata_gsi, or NULL. `may_claim`: ufs_write=1 this run -- a new area (block 0 zero) is
 * claimed by writing the marker. Said on the screen and in the log either way.
 */
/*
 * (2026-12-06, work/notes/kit-hfs-1206.md 4.2 / 4.3) dd_claimed_now: this run claimed a new, zeroed area (the marker just
 * written) -- with the loader key dsu_newfs=1 the kernel's line then gets var_hfs_new=2 (run_kernel), and init makes the
 * HFS+ volume there whatever block 1024 holds; a kept area (its marker there) never gets it. And before the data area is
 * used at all: system_gsi's first block must be an APFS container -- a map left from before a data wipe (lp_metadata on
 * /metadata outliving /data) points at blocks Android may own now, and this is the cheapest sign of that.
 */
static int dd_claimed_now;
static int dsu_newfs;                   /* "dsu_newfs=1" on the line (parsed with the other keys, run_kernel) */

static efi_block_io *
dsu_data_bio(int may_claim)
{
	static uint8_t b0[DD_BLOCK] __attribute__((aligned(4096)));
	efi_block_io *host;
	uint64_t hbs, total = 0;
	int zero = 1;

	if (dd_state != 0) {
		return dd_state > 0 ? &dd_bio : NULL;
	}
	dd_state = -1;
	if (!dsu_find(&host) || dsu_data_extents == 0) {
		print("darwin: no DSU with a userdata_gsi: no data partition\n");
		return NULL;
	}
	/* (12-06, 4.2) the system image first: an APFS container ("NXSB" at 32 of its first block), or the map is stale */
	if (dsu_extents == 0 || host->media->block_size < 512 || host->media->block_size > DD_BLOCK ||
	    dsu_read(host, 0, DD_BLOCK, b0) != 0 || memcmp(b0 + 32, "NXSB", 4) != 0) {
		print("darwin: system_gsi's first block is not an APFS container: the DSU map may be stale (a data wipe?): the "
		    "data area is not used\n");
		return NULL;
	}
	hbs = host->media->block_size;
	if (hbs == 0 || hbs > DD_BLOCK || DD_BLOCK % hbs != 0 || host->media->read_only) {
		print("darwin: userdata's blocks are %d bytes%s: not used\n", hbs, host->media->read_only ? ", read only" : "");
		return NULL;
	}
	for (unsigned i = 0; i < dsu_data_extents; i++) {
		if ((dsu_data_extent[i].sector * 512) % DD_BLOCK != 0 || (dsu_data_extent[i].count * 512) % DD_BLOCK != 0 ||
		    dsu_data_extent[i].count == 0) {
			print("darwin: userdata_gsi's extent %d is not on 4 KB boundaries: not used\n", (uint64_t)i);
			return NULL;
		}
		dd_start[i] = total;
		total += dsu_data_extent[i].count * 512 / DD_BLOCK;
	}
	if (total < DD_MIN_BLOCKS) {
		print("darwin: userdata_gsi is %d MB, var_store needs %d: not used\n", total * DD_BLOCK >> 20,
		    DD_MIN_BLOCKS * DD_BLOCK >> 20);
		return NULL;
	}
	dd_host = host;
	dd_blocks = total;
	dd_media.media_id = 0;
	dd_media.present = 1;
	dd_media.logical = 1;
	dd_media.block_size = DD_BLOCK;
	dd_media.last_block = dd_blocks - 1;
	dd_bio.revision = 0x00010000;
	dd_bio.media = &dd_media;
	dd_bio.read_blocks = dd_read;
	dd_bio.write_blocks = dd_write;
	dd_bio.flush_blocks = dd_flush;
	/* the marker: this map's, or a new area to claim -- or not ours */
	if (EFI_ERROR(dd_io(0, 0, DD_BLOCK, b0))) {
		print("darwin: userdata_gsi's block 0 cannot be read: not used\n");
		return NULL;
	}
	for (uint64_t i = 0; i < DD_BLOCK && zero; i++) {
		zero = b0[i] == 0;
	}
	if (!dd_marker_is_ours(b0)) {
		if (!zero) {
			print("darwin: userdata_gsi's block 0 is neither empty nor this map's marker: not used, nothing written\n");
			return NULL;
		}
		if (!may_claim) {
			print("darwin: userdata_gsi is new (block 0 empty) and nothing may write this run: not used\n");
			return NULL;
		}
		memcpy(b0, DD_MARK, 8);
		*(uint64_t *)(b0 + 8) = dd_blocks;
		*(uint64_t *)(b0 + 16) = dsu_data_extents;
		*(uint64_t *)(b0 + 24) = dd_sum();
		memset(b0 + 32, 0, sizeof(b0) - 32);
		if (EFI_ERROR(dd_io(1, 0, DD_BLOCK, b0)) || EFI_ERROR(dd_flush(&dd_bio)) ||
		    (memset(b0, 0, sizeof(b0)), EFI_ERROR(dd_io(0, 0, DD_BLOCK, b0))) || !dd_marker_is_ours(b0)) {
			print("darwin: the marker could not be written and read back: not used\n");
			return NULL;
		}
		SAY("darwin: userdata_gsi claimed as the data partition (its marker written)%s\n",
		    dsu_newfs ? ": the kernel is told it is new (var_hfs_new=2)" : "");
		dd_claimed_now = 1;
	}
	dd_state = 1;
	SAY("darwin: on the DSU's userdata_gsi, %d MB in %d extent(s)%s\n", dd_blocks * DD_BLOCK >> 20,
	    (uint64_t)dsu_data_extents, may_claim ? ", writable from block 256 on" : ", read only this run");
	return &dd_bio;
}

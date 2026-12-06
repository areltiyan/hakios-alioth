/*
 * logsave: the whole console -- everything the loader's log gets: the kernel's lines, the jobs' stderr -- kept in a
 * file of this boot's on the data volume (2026-12-03; the owner: "find a place to keep the logs, they are cut off every
 * day"). The log handed back to the loader keeps a run's first 256 KB and its last 1 MB only (the kernel's
 * osfmk/arm64/loader_return.c), so the middle of a long run -- a daemon's start, the test one came for -- was lost.
 * This reads the console through the kernel's kern.hakios.conslog (bsd/dev/hakios.usb.c) from its first character on
 * and appends it to
 *
 *     /private/var/log/hakios/console-YYYYMMDD-HHMMSS.log      (the time this started, near the boot's)
 *
 * at most LOG_CAP bytes each; past DIR_CAP in all the oldest files go. On the PC: tools/phonelogs.py fetches what it
 * does not have yet (over Wi-Fi or the cable, while iOS runs; files of earlier boots at any later boot).
 *
 * Only where /private/var is the kept data volume (HFS+): a /private/var in memory would only fill memory -- unless
 * logsave=2. logsave=0: off. A kernel without kern.hakios.conslog: nothing to do, it ends.
 *
 * logsave_rotate=N (2026-12-05, the owner: "空闲时 rotate + 压缩"; off by default -- without it, one file as above):
 * this boot's console goes into segments of N MB, console-YYYYMMDD-HHMMSS-pNNN.log, a new one as soon as the live one
 * is full (only a close and an open). A segment that is closed -- and an earlier boot's whole file -- is packed into
 * NAME.gz by a thread of background priority (CPU and disk throttled by the system) when the phone is idle: the
 * screen blanked (SpringBoard's com.apple.springboard.hasBlankedScreen), or a load below 1 with the console quiet
 * for half a minute; at once, idle or not, when this boot's files come near LOG_CAP. Safe for a sudden end (the
 * battery out): NAME.gz.part, fsync, renamed to NAME.gz, only then NAME goes; a .part left by an end is removed at
 * the next start, its NAME is still there. LOG_CAP and DIR_CAP count the files as they are on the disk (packed):
 * text packs about tenfold, so one boot keeps about ten times more.
 */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <notify.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
#include <zlib.h>

#define LOG_DIR         "/private/var/log/hakios"
#define LOG_CAP         (256ull << 20)          /* one boot's file at most */
#define DIR_CAP         (1024ull << 20)         /* all of them together */
#define CHUNK           (256 * 1024)            /* what the kernel gives in one call at most (CONSLOG_MAX) */
#define MAX_FILES       512

struct conslog_head {                           /* (hakios.usb.c: struct hakios_conslog_head) */
	uint64_t first, total;
};

/* logsave_rotate (0: one file per boot, as before 12-05) */
static uint64_t seg_cap;                        /* a segment's size, bytes */
static char boot_stamp[32];                     /* YYYYMMDD-HHMMSS of this boot's files */
static unsigned segment;                        /* the live segment's number */
static char live_name[128];                     /* the file being written (its name in LOG_DIR) */
static uint64_t seg_written;                    /* bytes in the live segment */
static uint64_t boot_closed;                    /* this boot's closed segments, as they are on the disk */
static uint64_t console_in;                     /* bytes the reader took from the kernel (for "quiet") */
static pthread_mutex_t seg_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t seg_closed = PTHREAD_COND_INITIALIZER;

static void
say(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

static void
say(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	printf("logsave: ");
	vprintf(fmt, ap);
	va_end(ap);
	fflush(stdout);
}

/* the value of boot-arg NAME= (-1: not given) */
static long
boot_value(const char *name)
{
	char args[2048] = "";
	size_t len = sizeof(args) - 1, n = strlen(name);

	if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) != 0) {
		return -1;
	}
	for (const char *p = args; (p = strstr(p, name)) != NULL; p += n) {
		if ((p == args || p[-1] == ' ') && p[n] == '=') {
			return strtol(p + n + 1, NULL, 0);
		}
	}
	return -1;
}

static int
by_name(const void *a, const void *b)
{
	return strcmp(*(char *const *)a, *(char *const *)b);
}

/* the oldest files out until the others and a new one's worst case fit in DIR_CAP (names sort by time) */
static void
make_room(void)
{
	char *names[MAX_FILES];
	unsigned long long sizes[MAX_FILES], total = 0;
	int count = 0;
	DIR *d = opendir(LOG_DIR);
	struct dirent *e;

	if (d == NULL) {
		return;
	}
	while ((e = readdir(d)) != NULL && count < MAX_FILES) {
		char path[1024];
		struct stat st;

		if (strncmp(e->d_name, "console-", 8) != 0) {
			continue;
		}
		snprintf(path, sizeof(path), "%s/%s", LOG_DIR, e->d_name);
		if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) {
			continue;
		}
		names[count] = strdup(e->d_name);
		sizes[count] = (unsigned long long)st.st_size;
		total += sizes[count];
		count++;
	}
	closedir(d);
	/* (sizes go with names: sort pairs by name) */
	for (int i = 1; i < count; i++) {
		for (int j = i; j > 0 && by_name(&names[j - 1], &names[j]) > 0; j--) {
			char *t = names[j]; names[j] = names[j - 1]; names[j - 1] = t;
			unsigned long long s = sizes[j]; sizes[j] = sizes[j - 1]; sizes[j - 1] = s;
		}
	}
	for (int i = 0; i < count && total + LOG_CAP > DIR_CAP; i++) {
		char path[1024];

		snprintf(path, sizeof(path), "%s/%s", LOG_DIR, names[i]);
		if (unlink(path) == 0) {
			say("%s removed (%llu MB): the files of earlier boots past %llu MB in all\n", names[i], sizes[i] >> 20,
			    DIR_CAP >> 20);
			total -= sizes[i];
		}
	}
	for (int i = 0; i < count; i++) {
		free(names[i]);
	}
}

/* ---- logsave_rotate: segments, and packing them when idle ------------------------------------------------------ */

/* whether SpringBoard has blanked the screen (its notify state: 1 blanked); not known yet (early in the boot): no */
static bool
screen_blank(void)
{
	static int token = -1;
	uint64_t state = 0;

	if (token < 0 && notify_register_check("com.apple.springboard.hasBlankedScreen", &token) != NOTIFY_STATUS_OK) {
		token = -1;
		return false;
	}
	return notify_get_state(token, &state) == NOTIFY_STATUS_OK && state != 0;
}

/* idle: the screen blanked, or a load below 1 with under 2 KB/s of console since the last look */
static bool
system_idle(double seconds, uint64_t console_bytes)
{
	double load[1];

	if (screen_blank()) {
		return true;
	}
	return getloadavg(load, 1) == 1 && load[0] < 1.0 && seconds > 0 && console_bytes / seconds < 2048;
}

/* files whose packing failed in this boot: not tried again (a full disk would have it retried every 30 s, and the
   files after it never reached) */
#define FAILED_MAX      16
static char failed[FAILED_MAX][128];
static unsigned failed_count;

static bool
pack_failed_before(const char *name)
{
	for (unsigned i = 0; i < failed_count; i++) {
		if (strcmp(failed[i], name) == 0) {
			return true;
		}
	}
	return false;
}

/* the oldest console-*.log that is not the live one (an earlier boot's file or a closed segment), into NAME */
static bool
oldest_unpacked(char *name, size_t size)
{
	DIR *d = opendir(LOG_DIR);
	struct dirent *e;
	char live[sizeof(live_name)];
	bool found = false;

	if (d == NULL) {
		return false;
	}
	pthread_mutex_lock(&seg_lock);
	strlcpy(live, live_name, sizeof(live));
	pthread_mutex_unlock(&seg_lock);
	while ((e = readdir(d)) != NULL) {
		size_t n = strlen(e->d_name);

		if (strncmp(e->d_name, "console-", 8) != 0 || n < 4 || strcmp(e->d_name + n - 4, ".log") != 0 ||
		    strcmp(e->d_name, live) == 0 || pack_failed_before(e->d_name)) {
			continue;
		}
		if (!found || strcmp(e->d_name, name) < 0) {
			strlcpy(name, e->d_name, size);
			found = true;
		}
	}
	closedir(d);
	return found;
}

/* NAME -> NAME.gz, safe for a sudden end: NAME.gz.part, fsync, rename, then NAME removed. 0, or -1 (NAME kept) */
static int
pack_file(const char *name)
{
	char src[1024], part[1100], dst[1100], *buf;
	struct stat st, gst;
	int in, out;
	gzFile gz;
	ssize_t n = 0;
	bool ok = true;

	snprintf(src, sizeof(src), "%s/%s", LOG_DIR, name);
	snprintf(part, sizeof(part), "%s.gz.part", src);
	snprintf(dst, sizeof(dst), "%s.gz", src);
	if (stat(dst, &gst) == 0) {
		unlink(src);                                     /* (packed before an end that came before the unlink) */
		return 0;
	}
	if (stat(src, &st) != 0 || (in = open(src, O_RDONLY)) < 0) {
		return -1;
	}
	out = open(part, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	buf = malloc(256 * 1024);
	gz = out >= 0 ? gzdopen(dup(out), "wb6") : NULL;
	if (gz == NULL || buf == NULL) {
		say("%s: cannot pack it (%s)\n", name, strerror(errno));
		ok = false;
	}
	while (ok && (n = read(in, buf, 256 * 1024)) > 0) {
		if (gzwrite(gz, buf, (unsigned)n) != (int)n) {
			ok = false;
		}
	}
	if (gz != NULL && gzclose(gz) != Z_OK) {
		ok = false;
	}
	ok = ok && n == 0 && fsync(out) == 0;
	close(in);
	if (out >= 0) {
		close(out);
	}
	free(buf);
	if (!ok || rename(part, dst) != 0 || stat(dst, &gst) != 0) {
		say("%s: packing failed (%s): kept as it is\n", name, strerror(errno));
		unlink(part);
		return -1;
	}
	unlink(src);
	say("%s packed: %llu KB -> %llu KB\n", name, (unsigned long long)st.st_size >> 10,
	    (unsigned long long)gst.st_size >> 10);
	if (strncmp(name + 8, boot_stamp, strlen(boot_stamp)) == 0) {
		pthread_mutex_lock(&seg_lock);
		boot_closed = boot_closed - (uint64_t)st.st_size + (uint64_t)gst.st_size;
		pthread_mutex_unlock(&seg_lock);
	}
	return 0;
}

/* the packer: a look every 30 s (and at each closed segment); a file at a time while idle, at once near LOG_CAP */
static void *
pack_loop(void *arg)
{
	uint64_t seen = 0;
	time_t looked = time(NULL);

	(void)arg;
	setpriority(PRIO_DARWIN_THREAD, 0, PRIO_DARWIN_BG);     /* CPU and disk throttled: never in a user's way */
	for (;;) {
		struct timespec until;
		char name[256];
		uint64_t in, on_disk;
		bool urgent;
		time_t now;

		pthread_mutex_lock(&seg_lock);
		clock_gettime(CLOCK_REALTIME, &until);
		until.tv_sec += 30;
		pthread_cond_timedwait(&seg_closed, &seg_lock, &until);
		in = __atomic_load_n(&console_in, __ATOMIC_RELAXED);
		on_disk = boot_closed + seg_written;
		pthread_mutex_unlock(&seg_lock);
		now = time(NULL);
		urgent = on_disk > LOG_CAP / 4 * 3;
		/* idle (or urgent): what is waiting, up to 8 files in one go (an earlier boot's files at the start) */
		if (urgent || system_idle((double)(now - looked), in - seen)) {
			for (int k = 0; k < 8 && oldest_unpacked(name, sizeof(name)); k++) {
				if (pack_file(name) != 0 && failed_count < FAILED_MAX) {
					strlcpy(failed[failed_count++], name, sizeof(failed[0]));
				}
			}
		}
		seen = in, looked = now;
	}
	return NULL;
}

/* .part files an end left behind (their NAME is still there) */
static void
remove_parts(void)
{
	DIR *d = opendir(LOG_DIR);
	struct dirent *e;

	if (d == NULL) {
		return;
	}
	while ((e = readdir(d)) != NULL) {
		size_t n = strlen(e->d_name);
		char path[1024];

		if (strncmp(e->d_name, "console-", 8) == 0 && n > 5 && strcmp(e->d_name + n - 5, ".part") == 0) {
			snprintf(path, sizeof(path), "%s/%s", LOG_DIR, e->d_name);
			unlink(path);
			say("%s removed: a packing that an end cut short\n", e->d_name);
		}
	}
	closedir(d);
}

/* the next segment's file, opened; its fd, or -1 */
static int
seg_open(void)
{
	char name[sizeof(live_name)], path[1024];
	int fd;

	snprintf(name, sizeof(name), "console-%s-p%03u.log", boot_stamp, segment + 1);
	snprintf(path, sizeof(path), "%s/%s", LOG_DIR, name);
	fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_EXCL, 0644);
	if (fd >= 0) {
		pthread_mutex_lock(&seg_lock);
		segment++;
		strlcpy(live_name, name, sizeof(live_name));
		seg_written = 0;
		pthread_mutex_unlock(&seg_lock);
	}
	return fd;
}

/*
 * Between the reader (main: the kernel's console into memory) and the writer (into the file, with the fsyncs): a ring
 * of RING bytes, its totals in and out. A disk that stalls for seconds costs nothing until RING is full; past that the
 * newest characters are dropped and said so in the file.
 */
#define RING            (16u << 20)
static char *ring;
static uint64_t ring_in, ring_out, ring_dropped;
static pthread_mutex_t ring_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t ring_more = PTHREAD_COND_INITIALIZER;
static int out_fd;
static pthread_t writer;

static void
ring_put(const char *p, size_t n)
{
	pthread_mutex_lock(&ring_lock);
	if (ring_in - ring_out + n > RING) {
		ring_dropped += n;
	} else {
		for (size_t done = 0; done < n;) {
			size_t at = (size_t)(ring_in % RING), piece = n - done < RING - at ? n - done : RING - at;

			memcpy(ring + at, p + done, piece);
			done += piece;
			ring_in += piece;
		}
	}
	pthread_cond_signal(&ring_more);
	pthread_mutex_unlock(&ring_lock);
}

static void *
write_out(void *arg)
{
	const char *path = arg;
	uint64_t written = 0, synced_at = 0;    /* (synced_at: `written' at the last fsync) */
	time_t synced = time(NULL);

	for (;;) {
		uint64_t dropped;
		size_t at, n;
		struct timespec until;

		pthread_mutex_lock(&ring_lock);
		clock_gettime(CLOCK_REALTIME, &until);
		until.tv_sec += 2;
		while (ring_in == ring_out && ring_dropped == 0) {
			if (pthread_cond_timedwait(&ring_more, &ring_lock, &until) != 0) {
				break;
			}
		}
		dropped = ring_dropped;
		ring_dropped = 0;
		at = (size_t)(ring_out % RING);
		n = (size_t)(ring_in - ring_out);
		if (n > RING - at) {
			n = RING - at;                           /* (up to the ring's end; the rest next time) */
		}
		pthread_mutex_unlock(&ring_lock);
		if (dropped != 0) {
			char note[128];
			int k = snprintf(note, sizeof(note), "\n[logsave: %llu characters dropped: the disk was slower]\n",
			    (unsigned long long)dropped);

			write(out_fd, note, (size_t)k);
		}
		if (n != 0) {
			if (write(out_fd, ring + at, n) != (ssize_t)n) {
				say("%s: %s: stopping\n", path, strerror(errno));
				exit(1);
			}
			written += n;
			pthread_mutex_lock(&ring_lock);
			ring_out += n;
			pthread_mutex_unlock(&ring_lock);
			if (seg_cap != 0) {
				pthread_mutex_lock(&seg_lock);
				seg_written += n;
				pthread_mutex_unlock(&seg_lock);
			}
		}
		/* logsave_rotate: a full segment closed (the packer told), the next one opened */
		if (seg_cap != 0 && seg_written >= seg_cap) {
			uint64_t closed = seg_written;
			int fd;

			fsync(out_fd);
			pthread_mutex_lock(&seg_lock);
			boot_closed += closed;
			pthread_mutex_unlock(&seg_lock);
			fd = seg_open();
			if (fd >= 0) {
				close(out_fd);
				out_fd = fd;
				synced = time(NULL);
				pthread_mutex_lock(&seg_lock);
				pthread_cond_signal(&seg_closed);
				pthread_mutex_unlock(&seg_lock);
			} else {
				say("the next segment: %s: the rest in this one\n", strerror(errno));
				pthread_mutex_lock(&seg_lock);
				boot_closed -= closed;
				pthread_mutex_unlock(&seg_lock);
				seg_cap = UINT64_MAX;            /* (no more tries; LOG_CAP still counts) */
			}
		}
		if (seg_cap != 0) {
			uint64_t on_disk;

			pthread_mutex_lock(&seg_lock);
			on_disk = boot_closed + seg_written;
			pthread_mutex_unlock(&seg_lock);
			written = on_disk;                       /* (LOG_CAP counts this boot's files as they are on the disk) */
		}
		if (written >= LOG_CAP) {
			static const char full[] = "\n[logsave: this boot's file is full (LOG_CAP): the rest is not kept]\n";

			write(out_fd, full, sizeof(full) - 1);
			fsync(out_fd);
			say("%s is full (%llu MB): stopped keeping\n", path, LOG_CAP >> 20);
			for (;;) {
				pause();                         /* (ending would only have launchd start it again) */
			}
		}
		/* (12-06, notes/wake-sources-1206.md: only when something came since -- an fsync every 2 s with nothing new was
		   a disk flush every 2 s on a sleeping phone) */
		if (time(NULL) - synced >= 2 && (written != synced_at || dropped != 0)) {
			fsync(out_fd);                           /* what a sudden end of the run would lose: ~2 s */
			synced = time(NULL);
			synced_at = written;
		}
	}
	return NULL;
}

int
main(void)
{
	long arg = boot_value("logsave");
	long rotate = boot_value("logsave_rotate");
	struct statfs fs;
	struct conslog_head *head;
	char path[1024], stamp[32], *buf;
	uint64_t pos = 0;
	size_t len;
	time_t now = time(NULL);
	struct tm tm;
	int fd;

	if (arg == 0) {
		say("logsave=0: off\n");
		return 0;
	}
	len = 0;
	if (sysctlbyname("kern.hakios.conslog", NULL, &len, NULL, 0) != 0 && errno == ENOENT) {
		say("this kernel has no kern.hakios.conslog: nothing to keep\n");
		return 0;
	}
	if (statfs("/private/var", &fs) != 0 || (strcmp(fs.f_fstypename, "hfs") != 0 && arg != 2)) {
		say("/private/var is not the kept data volume (%s): the console is not kept (logsave=2: anyway)\n",
		    fs.f_fstypename);
		return 0;
	}
	mkdir("/private/var/log", 0755);
	mkdir(LOG_DIR, 0755);
	make_room();
	localtime_r(&now, &tm);
	strftime(stamp, sizeof(stamp), "%Y%m%d-%H%M%S", &tm);
	if (rotate > 0) {
		seg_cap = (uint64_t)(rotate < (long)(LOG_CAP >> 20) ? rotate : (long)(LOG_CAP >> 20)) << 20;
		strlcpy(boot_stamp, stamp, sizeof(boot_stamp));
		remove_parts();
		fd = seg_open();
		snprintf(path, sizeof(path), "%s/%s", LOG_DIR, live_name);
	} else {
		snprintf(path, sizeof(path), "%s/console-%s.log", LOG_DIR, stamp);
		fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_EXCL, 0644);
	}
	if (fd < 0) {
		say("%s: %s\n", path, strerror(errno));
		return 1;
	}
	out_fd = fd;
	ring = malloc(RING);
	buf = malloc(sizeof(*head) + CHUNK);
	if (ring == NULL || buf == NULL) {
		return 1;
	}
	head = (struct conslog_head *)buf;
	say("the console into %s (at most %llu MB; %llu MB for all boots' together)\n", path, LOG_CAP >> 20,
	    DIR_CAP >> 20);
	if (pthread_create(&writer, NULL, write_out, path) != 0) {
		say("no writer thread: %s\n", strerror(errno));
		return 1;
	}
	if (seg_cap != 0) {
		pthread_t packer;

		if (pthread_create(&packer, NULL, pack_loop, NULL) == 0) {
			say("logsave_rotate=%ld: segments of %llu MB; closed ones (and earlier boots' files) packed to .gz when "
			    "idle\n", rotate, (unsigned long long)seg_cap >> 20);
		} else {
			say("no packer thread: %s (the segments stay as they are)\n", strerror(errno));
		}
	}
	/*
	 * The reader: only from the kernel into memory, never waiting for the disk (run 115804 lost 172 KB in a burst of
	 * the boot while one thread wrote and fsync'ed: the kernel's tee ran over meanwhile).
	 * (12-06, notes/wake-sources-1206.md) Boot-arg logsave_dark_ms=N (200..2000): while SpringBoard has blanked the
	 * screen, a look every N ms instead of 100 (a burst longer than the kernel's console keeps is noted as lost, as
	 * ever). 0 / absent: every 100 ms, as before.
	 */
	long dark_ms = boot_value("logsave_dark_ms");

	if (dark_ms != 0 && (dark_ms < 200 || dark_ms > 2000)) {
		say("logsave_dark_ms=%ld is outside 200..2000: not taken\n", dark_ms);
		dark_ms = 0;
	} else if (dark_ms > 0) {
		say("logsave_dark_ms=%ld: with the screen blanked a look every %ld ms\n", dark_ms, dark_ms);
	}
	for (;;) {
		uint64_t n;

		len = sizeof(*head) + CHUNK;
		if (sysctlbyname("kern.hakios.conslog", buf, &len, &pos, sizeof(pos)) != 0 || len < sizeof(*head)) {
			sleep(1);
			continue;
		}
		n = len - sizeof(*head);
		if (head->first > pos) {
			char note[128];
			int k = snprintf(note, sizeof(note), "\n[logsave: %llu characters lost here: written faster than read]\n",
			    (unsigned long long)(head->first - pos));

			ring_put(note, (size_t)k);
		}
		if (n != 0) {
			ring_put(buf + sizeof(*head), (size_t)n);
			__atomic_fetch_add(&console_in, n, __ATOMIC_RELAXED);
		}
		pos = head->first + n;
		if (pos < head->total) {
			continue;                                /* more there already */
		}
		usleep(dark_ms > 0 && screen_blank() ? (useconds_t)dark_ms * 1000 : 100000);
	}
}

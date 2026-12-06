/*
 * corenfc_server.m -- a stand-in for iOS's nfcd, for applications' Core NFC reader sessions (NFCTagReaderSession), on
 * the K40's own NFC reader (/dev/hakios-nfc: bsd/dev/hakios.nfc.c, bsd/sys/hakios.nfc.h). The job com.hakios.corenfc
 * keeps only the stock Mach service's name, com.apple.nfcd.service.corenfc, which CoreNFC looks up; the stock nfcd
 * is not started here (mkjobs.py: it wants Apple's own NFC driver, firmware updates and the secure element).
 *
 * On by default since 2026-12-05 (the owner's word, after a bank card and a FeliCa card read through Core NFC);
 * boot-arg corenfc=0 turns it off: it exits at once, and Core NFC says reading is not available. The job is started
 * on demand (an app's first Core NFC look-up). What it serves (2026-12-05, from 20F66's CoreNFC and nfcd:
 * work/notes/corenfc-standin.md):
 *
 *   NFCHardwareManagerInterface  areFeaturesSupported: (tags yes; ISO 15693 and VAS no), queueReaderSession: (a
 *                                session object back, then didStartSession:)
 *   NFReaderSessionInterface     startPollingForTags: (HAKIOS_NFC_WAIT in 1 s rounds until a card or an end; then
 *                                didDetectTags: with one NFTagInternal -- ISO-DEP A/B as ISO 7816 with the first of
 *                                the application's select-identifiers that the card selects, FeliCa with its IDm,
 *                                PMm and first system code), connect:, transceive: (HAKIOS_NFC_XFER; a FeliCa
 *                                frame's length byte off on the way out and back on the way in), checkPresence,
 *                                disconnect / stop / restart polling, endSession: (the field off, the device closed)
 *   anything else                an error reply (NDEF sessions, ISO 15693, VAS, writing: not yet)
 *
 * (2026-12-06, PLAN W4; work/notes/corenfc-ndef-1206.md) Boot-arg corenfc_ndef=1, off by default until a tag has been
 * read on the phone: NFCNDEFReaderSession served -- startPollingForNDEFMessages: polls ISO-DEP A/B, FeliCa and Type 2
 * tags, reads a tag's NDEF message (Type 2: CC + TLVs; Type 4: the NDEF application's CC and NDEF files; Type 3:
 * system 12FC's attribute block and data blocks -- src/ndef.c) and hands it over as nfcd does
 * (didDetectNDEFMessages:fromTags:connectedTagIndex:updateUICallback: with libnfshared's NFNdefMessageInternal and a
 * UID-only NFTagInternal carrying the NDEF fields; tags without a message are not told); ndefRead / checkNdefSupport
 * answer from the tag (read only: status 3); tag sessions get Type 2 tags too (NFCMiFareTag, Ultralight).
 *
 * The reply blocks are called with the types CoreNFC's interface gives them; each block's own signature
 * (_Block_signature) is checked against what this file passes, and a mismatch is logged and not called.
 * Read only: what an application sends is passed to the card as it is -- the same as on an iPhone, where an app's
 * APDUs reach the card; nothing here writes to the chip's configuration. Logs: the console and
 * /private/var/tmp/corenfc.log (lengths only, never a card's data).
 */
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <dlfcn.h>
#include <errno.h>
#include <execinfo.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/sysctl.h>
#include <sys/ucontext.h>
#include <unistd.h>

#include "hakios.nfc.h"
#include "ndef.h"

extern const char *_Block_signature(void *block);
extern int proc_pidpath(int pid, void *buffer, uint32_t size);

/* what this file calls on the client's callbacks (CoreNFC's NFReaderSessionCallbacks / NFSessionCallbackInterface) */
@protocol CNClientCallbacks
- (void)didStartSession:(NSError *)error;
- (void)didDetectTags:(NSArray *)tags connectedTagIndex:(unsigned long long)index;
- (void)didUIControllerInvalidate:(NSError *)error;
- (void)didDetectNDEFMessages:(NSArray *)messages fromTags:(NSArray *)tags connectedTagIndex:(unsigned long long)index
    updateUICallback:(void (^)(long long))callback;
@end

/* CoreNFC's interface classes answer +interface with their NSXPCInterface */
@interface NSObject (CNInterface)
+ (NSXPCInterface *)interface;
@end

static FILE *logfile;

static void say(const char *format, ...) __printflike(1, 2);

static void
say(const char *format, ...)
{
	char line[600];
	va_list list;

	va_start(list, format);
	vsnprintf(line, sizeof(line), format, list);
	va_end(list);
	fprintf(stderr, "corenfc: %s\n", line);
	if (logfile != NULL) {
		fprintf(logfile, "%s\n", line);
		fflush(logfile);
	}
}

/* ---- a crash's own record (no ReportCrash here: run 060316's second fault left only "Corpse allowed" in the kernel
   log). Into the log file: the signal, the fault address, pc / lr as image + offset, and the stack. ---------------- */

static void
crash_frame(int fd, const char *what, uintptr_t a)
{
	Dl_info d;
	char line[400];

	if (a != 0 && dladdr((void *)a, &d) != 0 && d.dli_fname != NULL) {
		const char *image = strrchr(d.dli_fname, '/');

		snprintf(line, sizeof(line), "  %s %#lx = %s+%#lx (%s)\n", what, (unsigned long)a, image ? image + 1 : d.dli_fname,
		    (unsigned long)(a - (uintptr_t)d.dli_fbase), d.dli_sname ? d.dli_sname : "?");
	} else {
		snprintf(line, sizeof(line), "  %s %#lx\n", what, (unsigned long)a);
	}
	write(fd, line, strlen(line));
}

static void
crash_signal(int sig, siginfo_t *info, void *context)
{
	ucontext_t *uc = context;
	int fd = logfile != NULL ? fileno(logfile) : 2;
	char line[200];
	void *frames[24];
	int n;

	snprintf(line, sizeof(line), "CRASH: signal %d (%s), fault address %p, thread %s\n", sig, strsignal(sig),
	    info ? info->si_addr : NULL, pthread_main_np() ? "main" : "not main");
	write(fd, line, strlen(line));
	if (uc != NULL && uc->uc_mcontext != NULL) {
#ifdef __darwin_arm_thread_state64_get_pc
		crash_frame(fd, "pc", (uintptr_t)__darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss));
		crash_frame(fd, "lr", (uintptr_t)__darwin_arm_thread_state64_get_lr(uc->uc_mcontext->__ss));
#else
		crash_frame(fd, "pc", (uintptr_t)uc->uc_mcontext->__ss.__pc);
		crash_frame(fd, "lr", (uintptr_t)uc->uc_mcontext->__ss.__lr);
#endif
	}
	n = backtrace(frames, 24);
	for (int i = 0; i < n; i++) {
		crash_frame(fd, "frame", (uintptr_t)frames[i]);
	}
	signal(sig, SIG_DFL);
	raise(sig);
}

static void
crash_exception(NSException *e)
{
	say("CRASH: an Objective-C exception, %s: %s", e.name.UTF8String, e.reason.UTF8String);
	for (NSString *s in [e.callStackSymbols subarrayWithRange:NSMakeRange(0, MIN(e.callStackSymbols.count, 16u))]) {
		say("  %s", s.UTF8String);
	}
}

static void
crash_record_on(void)
{
	static const int sigs[] = { SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGTRAP, SIGFPE };
	struct sigaction sa;

	memset(&sa, 0, sizeof(sa));
	sa.sa_sigaction = crash_signal;
	sa.sa_flags = SA_SIGINFO | SA_RESETHAND;
	for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
		sigaction(sigs[i], &sa, NULL);
	}
	NSSetUncaughtExceptionHandler(crash_exception);
}

/* on unless the line has corenfc=0 (the owner, 2026-12-05, after a bank card and a FeliCa card read through Core NFC:
   "CoreNFC 可以默认打开了"). kern.bootargs is the line as given, without the kernel's k40_defaults: a userland
   program keeps its own default, as inject / eagl / alioth_metal do. */
static BOOL
boot_word(const char *word)
{
	char args[2048];
	size_t n = sizeof(args) - 1;

	if (sysctlbyname("kern.bootargs", args, &n, NULL, 0) != 0) {
		return NO;
	}
	args[n] = 0;
	for (char *t = strtok(args, " "); t != NULL; t = strtok(NULL, " ")) {
		if (strcmp(t, word) == 0) {
			return YES;
		}
	}
	return NO;
}

static BOOL
boot_arg_on(void)
{
	return !boot_word("corenfc=0");
}

static BOOL ndef_on;                    /* corenfc_ndef=1 (see the top) */

/* whether a reply block takes what this file passes: "v" then the block, then the arguments' types in order */
static BOOL
block_takes(id block, const char *what, const char *const *types, int count)
{
	const char *sig;
	NSMethodSignature *m;

	/* (run 054825, 12-05: endSession:'s argument had no block signature, was called all the same, and the process jumped
	   into data -- "Data/Stack execution not permitted". Only a block with a signature is ever called.) */
	if (block == nil || ![block isKindOfClass:NSClassFromString(@"NSBlock")]) {
		say("%s: the reply is not a block (%s): NOT called", what, block ? object_getClassName(block) : "nil");
		return NO;
	}
	sig = _Block_signature((__bridge void *)block);
	if (sig == NULL) {
		say("%s: the reply block has no signature: NOT called", what);
		return NO;
	}
	/* (each reply's signature once in the log: what CoreNFC's interface made of it) */
	@synchronized (NSNull.null) {
		static NSMutableSet *seen;

		if (seen == nil) {
			seen = [NSMutableSet set];
		}
		if (![seen containsObject:@(what)]) {
			[seen addObject:@(what)];
			say("%s: the reply block is %s (%s)", what, sig, object_getClassName(block));
		}
	}
	@try {
		m = [NSMethodSignature signatureWithObjCTypes:sig];
	} @catch (NSException *e) {
		say("%s: the reply block's signature %s does not parse (%s): NOT called", what, sig, e.reason.UTF8String);
		return NO;
	}
	if ((int)m.numberOfArguments != count + 1) {
		say("%s: the reply block is %s -- %d arguments, %d expected: NOT called", what, sig,
		    (int)m.numberOfArguments - 1, count);
		return NO;
	}
	for (int i = 0; i < count; i++) {
		const char *t = [m getArgumentTypeAtIndex:(NSUInteger)i + 1];

		if (t[0] != types[i][0]) {
			say("%s: the reply block is %s -- argument %d is %s, %s expected: NOT called", what, sig, i, t, types[i]);
			return NO;
		}
	}
	return YES;
}

/* a reply kept past the method's return (dispatch_async): copied first. NSXPC hands endSession: an __NSStackBlock__
   (run 061819's log), and ARC only retains an `id` it captures -- a stack block called later runs a dead frame (runs
   054825 and 060316: the process died, the first time with "Data/Stack execution not permitted"). */
static id
reply_kept(id block)
{
	return [block isKindOfClass:NSClassFromString(@"NSBlock")] ? [block copy] : block;
}

static NSError *
nfc_error(NSInteger code, NSString *text)
{
	return [NSError errorWithDomain:@"NFCError" code:code userInfo:@{ NSLocalizedDescriptionKey: text }];
}

static void
reply_error(id block, const char *what, NSError *error)
{
	static const char *const types[] = { "@" };

	if (block != nil && block_takes(block, what, types, 1)) {
		((void (^)(NSError *))block)(error);
	}
}

/* ---- the device ---------------------------------------------------------------------------------------------- */

static dispatch_queue_t nfc_queue;      /* every ioctl, in order */
static int nfc_fd = -1;

static BOOL
device_open(void)
{
	if (nfc_fd < 0) {
		nfc_fd = open("/dev/hakios-nfc", O_RDWR);
		if (nfc_fd < 0) {
			say("/dev/hakios-nfc: %s", strerror(errno));
			return NO;
		}
	}
	return YES;
}

static void
device_close(void)
{
	if (nfc_fd >= 0) {
		ioctl(nfc_fd, HAKIOS_NFC_RELEASE);
		close(nfc_fd);
		nfc_fd = -1;
	}
}

/* one exchange; the answer, or nil */
static NSData *
exchange(const void *bytes, size_t length, uint32_t *status)
{
	static struct hakios_nfc_xfer x;

	if (nfc_fd < 0 || length == 0 || length > sizeof(x.command)) {
		return nil;
	}
	memset(&x, 0, sizeof(x));
	x.timeout_ms = 3000;
	x.command_length = (uint32_t)length;
	memcpy(x.command, bytes, length);
	if (ioctl(nfc_fd, HAKIOS_NFC_XFER, &x) != 0) {
		say("an exchange of %zu bytes: %s (status %#x)", length, strerror(errno), x.status);
		if (status != NULL) {
			*status = x.status;
		}
		return nil;
	}
	return [NSData dataWithBytes:x.answer length:x.answer_length];
}

/* ---- NDEF on a tag (corenfc_ndef=1; src/ndef.c; work/notes/corenfc-ndef-1206.md section 2). On nfc_queue. Each reader
   gives the message's bytes (nil if none), Core NFC's status (1 not NDEF, 3 NDEF -- read only here: writes are not
   served) and the capacity; *empty: NDEF formatted, no message. Lengths only in the log. ------------------------------- */

#define NDEF_MAX        8192            /* the most of a message read (NTAG216: 868 bytes; Type 4 files can be larger) */

static NSData *
ndef_read_t2t(long long *status, unsigned long long *capacity, BOOL *empty)
{
	static const uint8_t read_cc[2] = { 0x30, 0x03 };
	NSData *a = exchange(read_cc, sizeof(read_cc), NULL);
	size_t bytes = 0, off = 0, msg_len = 0, need = 0;
	bool readable = false, writable = false;

	if (a.length < 16 || ndef_t2t_cc(a.bytes, &bytes, &readable, &writable) != NDEF_OK || !readable || bytes < 4) {
		return nil;
	}
	if (bytes > NDEF_MAX) {
		bytes = NDEF_MAX;
	}
	*status = 3;
	*capacity = bytes > 256 ? bytes - 4 : bytes - 2;
	/* (READ 03 gave pages 3-6: the data area's first 12 bytes; then 16 bytes a READ from page 7 on) */
	NSMutableData *area = [NSMutableData dataWithBytes:(const uint8_t *)a.bytes + 4 length:12];

	static uint8_t message[NDEF_MAX];

	(void)off;
	for (unsigned page = 7, reads = 0; reads < NDEF_MAX / 16; reads++) {
		/* (12-06: ndef_t2t_message -- the areas Lock / Memory Control TLVs reserve inside the data area left out) */
		int r = ndef_t2t_message(area.bytes, MIN(area.length, bytes), message, sizeof(message), &msg_len, &need);

		if (r == NDEF_OK) {
			if (msg_len == 0) {
				*empty = YES;
				return nil;
			}
			return [NSData dataWithBytes:message length:msg_len];
		}
		if (r == NDEF_NONE) {
			*empty = YES;           /* formatted (a CC), no NDEF TLV before the terminator */
			return nil;
		}
		if (r != NDEF_SHORT || need > bytes || page > 255) {
			*status = 1;
			return nil;
		}
		uint8_t read[2] = { 0x30, (uint8_t)page };
		NSData *more = exchange(read, sizeof(read), NULL);

		if (more.length < 16) {
			*status = 1;
			return nil;
		}
		[area appendBytes:more.bytes length:16];
		page += 4;
	}
	*status = 1;
	return nil;
}

/* one APDU; its data in *data, SW1 SW2 returned (0 if no answer) */
static uint16_t
apdu(const uint8_t *command, size_t length, NSData **data)
{
	NSData *a = exchange(command, length, NULL);

	if (data != NULL) {
		*data = nil;
	}
	if (a.length < 2) {
		return 0;
	}
	const uint8_t *b = a.bytes;

	if (data != NULL) {
		*data = [a subdataWithRange:NSMakeRange(0, a.length - 2)];
	}
	return (uint16_t)(b[a.length - 2] << 8 | b[a.length - 1]);
}

static NSData *
ndef_read_t4t(long long *status, unsigned long long *capacity, BOOL *empty)
{
	static const uint8_t select_v2[] = { 0x00, 0xa4, 0x04, 0x00, 0x07, 0xd2, 0x76, 0x00, 0x00, 0x85, 0x01, 0x01, 0x00 };
	static const uint8_t select_v1[] = { 0x00, 0xa4, 0x04, 0x00, 0x07, 0xd2, 0x76, 0x00, 0x00, 0x85, 0x01, 0x00 };
	uint8_t p2;
	NSData *d = nil;
	struct ndef_t4t_cc cc;
	uint32_t msg_len = 0;

	if (apdu(select_v2, sizeof(select_v2), NULL) == 0x9000) {
		p2 = 0x0c;
	} else if (apdu(select_v1, sizeof(select_v1), NULL) == 0x9000) {
		p2 = 0x00;                      /* (mapping 1.0) */
	} else {
		return nil;                     /* not an NDEF card (a bank card answers 6A 82) */
	}
	uint8_t select_cc[] = { 0x00, 0xa4, 0x00, p2, 0x02, 0xe1, 0x03 };
	static const uint8_t read_cc[] = { 0x00, 0xb0, 0x00, 0x00, 0x0f };

	if (apdu(select_cc, sizeof(select_cc), NULL) != 0x9000 || apdu(read_cc, sizeof(read_cc), &d) != 0x9000 || d.length < 15) {
		return nil;
	}
	/* (mapping 3.0: CCLEN 17, the extended NDEF file control TLV) */
	if (((const uint8_t *)d.bytes)[1] > 15) {
		uint8_t read_all[] = { 0x00, 0xb0, 0x00, 0x00, ((const uint8_t *)d.bytes)[1] };

		if (apdu(read_all, sizeof(read_all), &d) != 0x9000) {
			return nil;
		}
	}
	if (ndef_t4t_cc(d.bytes, d.length, &cc) != NDEF_OK || !cc.readable) {
		return nil;
	}
	uint8_t select_file[] = { 0x00, 0xa4, 0x00, p2, 0x02, (uint8_t)(cc.file_id >> 8), (uint8_t)cc.file_id };
	uint8_t read_len[] = { 0x00, 0xb0, 0x00, 0x00, (uint8_t)(cc.extended ? 4 : 2) };

	if (apdu(select_file, sizeof(select_file), NULL) != 0x9000 || apdu(read_len, sizeof(read_len), &d) != 0x9000) {
		return nil;
	}
	*status = 3;
	*capacity = cc.max_size - (cc.extended ? 4 : 2);
	int r = ndef_t4t_nlen(d.bytes, d.length, cc.extended, cc.max_size, &msg_len);

	if (r == NDEF_EMPTY) {
		*empty = YES;
		return nil;
	}
	if (r != NDEF_OK || msg_len > NDEF_MAX) {
		*status = r == NDEF_OK ? 3 : 1;
		return nil;
	}
	NSMutableData *msg = [NSMutableData dataWithCapacity:msg_len];
	unsigned chunk = MIN(cc.mle, 0xf0u), offset = cc.extended ? 4 : 2;

	while (msg.length < msg_len) {
		unsigned want = MIN(chunk, msg_len - (unsigned)msg.length);
		uint8_t read[] = { 0x00, 0xb0, (uint8_t)(offset >> 8), (uint8_t)offset, (uint8_t)want };

		if (offset > 0x7fff || apdu(read, sizeof(read), &d) != 0x9000 || d.length == 0) {
			*status = 1;            /* (offsets past 0x7FFF need READ BINARY B1: not done) */
			return nil;
		}
		[msg appendData:[d subdataWithRange:NSMakeRange(0, MIN(d.length, (NSUInteger)want))]];
		offset += (unsigned)MIN(d.length, (NSUInteger)want);
	}
	return msg;
}

static NSData *
ndef_read_t3t(const struct hakios_nfc_card *c, long long *status, unsigned long long *capacity, BOOL *empty)
{
	uint8_t request[9] = { 0x0c }, idm[8];
	struct ndef_t3t_attr attr;
	NSData *a;

	/* NDEF lives in system 12FC: system 0 on a FeliCa Lite-S (the activated IDm is its); further down a card's list, its
	   own IDm is asked with a Polling for system code 12FC sent as a command (12-06; whether the chip passes a Polling
	   as data is not known yet -- if not, such a card is simply not read) */
	memcpy(request + 1, c->id, 8);
	memcpy(idm, c->id, 8);
	a = exchange(request, sizeof(request), NULL);           /* Request System Code: 0D IDm n codes... */
	if (a.length < 12 || ((const uint8_t *)a.bytes)[0] != 0x0d) {
		return nil;
	}
	{
		const uint8_t *s = a.bytes;
		unsigned n = s[9], found = 0;

		for (unsigned i = 0; i < n && 10 + 2 * i + 1 < a.length; i++) {
			if (s[10 + 2 * i] == 0x12 && s[11 + 2 * i] == 0xfc) {
				found = i + 1;
				break;
			}
		}
		if (found == 0) {
			return nil;                             /* no NDEF system */
		}
		if (found > 1) {
			static const uint8_t polling[] = { 0x00, 0x12, 0xfc, 0x00, 0x00 };   /* Polling: SC 12FC, RC 0, TSN 0 */
			NSData *p = exchange(polling, sizeof(polling), NULL);

			if (p.length < 17 || ((const uint8_t *)p.bytes)[0] != 0x01) {
				say("NDEF: the card has system 12FC as its system %u, and a Polling for it was not answered: not read",
				    found);
				return nil;
			}
			memcpy(idm, (const uint8_t *)p.bytes + 1, 8);
		}
	}
	uint8_t read0[16] = { 0x06 };

	memcpy(read0 + 1, idm, 8);
	memcpy(read0 + 9, (const uint8_t[]){ 0x01, 0x0b, 0x00, 0x01, 0x80, 0x00 }, 6);   /* service 000B, block 0 */
	a = exchange(read0, 15, NULL);
	if (a.length < 12 + 16 || ((const uint8_t *)a.bytes)[0] != 0x07 || ((const uint8_t *)a.bytes)[9] != 0 ||
	    ndef_t3t_attr((const uint8_t *)a.bytes + 12, &attr) != NDEF_OK || attr.writing) {
		return nil;
	}
	*status = 3;
	*capacity = (unsigned long long)attr.nmaxb * 16;
	if (attr.ln == 0) {
		*empty = YES;
		return nil;
	}
	if (attr.ln > NDEF_MAX) {
		*status = 1;
		return nil;
	}
	NSMutableData *msg = [NSMutableData dataWithCapacity:attr.ln];
	unsigned blocks = (attr.ln + 15) / 16, per = MIN(attr.nbr, 4u);

	for (unsigned b = 1; b <= blocks; b += per) {
		unsigned k = MIN(per, blocks - b + 1), n = 0;
		uint8_t cmd[13 + 3 * 4] = { 0x06 };

		memcpy(cmd + 1, idm, 8);
		cmd[9] = 0x01, cmd[10] = 0x0b, cmd[11] = 0x00, cmd[12] = (uint8_t)k;
		n = 13;
		for (unsigned i = 0; i < k; i++) {
			unsigned blk = b + i;

			if (blk <= 0xff) {
				cmd[n++] = 0x80, cmd[n++] = (uint8_t)blk;
			} else {
				cmd[n++] = 0x00, cmd[n++] = (uint8_t)blk, cmd[n++] = (uint8_t)(blk >> 8);
			}
		}
		a = exchange(cmd, n, NULL);
		if (a.length < 12 + 16 * k || ((const uint8_t *)a.bytes)[0] != 0x07 || ((const uint8_t *)a.bytes)[9] != 0) {
			*status = 1;
			return nil;
		}
		[msg appendBytes:(const uint8_t *)a.bytes + 12 length:16 * k];
	}
	return [msg subdataWithRange:NSMakeRange(0, attr.ln)];
}

/* the activated card's NDEF message (nil if none), by its technology; the bytes are checked with ndef_parse */
static NSData *
ndef_read(const struct hakios_nfc_card *c, long long *status, unsigned long long *capacity, BOOL *empty)
{
	NSData *m = nil;

	*status = 1, *capacity = 0, *empty = NO;
	if (c->tech == HAKIOS_NFC_T2T) {
		m = ndef_read_t2t(status, capacity, empty);
	} else if (c->tech == HAKIOS_NFC_ISO_DEP_A || c->tech == HAKIOS_NFC_ISO_DEP_B) {
		m = ndef_read_t4t(status, capacity, empty);
	} else if (c->tech == HAKIOS_NFC_FELICA) {
		m = ndef_read_t3t(c, status, capacity, empty);
	}
	if (m != nil) {
		static struct ndef_record records[64];
		int n = ndef_parse(m.bytes, m.length, records, 64);

		if (n <= 0) {
			say("NDEF: a %lu-byte message that does not parse (%d): not used", (unsigned long)m.length, n);
			*status = 1;
			return nil;
		}
		say("NDEF: a message of %lu bytes, %d record(s)", (unsigned long)m.length, n);
	} else {
		say("NDEF: %s (status %lld, capacity %llu)", *empty ? "formatted, no message" : *status == 3 ? "unreadable" :
		    "not an NDEF tag", *status, *capacity);
	}
	return m;
}

/* libnfshared's NFNdefMessageInternal from a message's bytes (Apple's own record splitter, as nfcd) */
static id
ndef_message(NSData *bytes)
{
	Class M = NSClassFromString(@"NFNdefMessageInternal");
	id message = nil;

	if (M == nil || bytes.length == 0) {
		return nil;
	}
	@try {
		message = ((id (*)(id, SEL, const void *, unsigned long))objc_msgSend)([M alloc],
		    sel_registerName("initWithBytes:length:"), bytes.bytes, (unsigned long)bytes.length);
		NSArray *records = [message valueForKey:@"records"];

		say("NDEF: NFNdefMessageInternal with %lu record(s)", (unsigned long)records.count);
		if (records.count == 0) {
			message = nil;
		}
	} @catch (NSException *e) {
		say("NFNdefMessageInternal: %s", e.reason.UTF8String);
		message = nil;
	}
	return message;
}

/* whether the activated card still answers (the wait for its removal between two reads) */
static BOOL
card_present(const struct hakios_nfc_card *c)
{
	if (c->tech == HAKIOS_NFC_T2T) {
		static const uint8_t read0[2] = { 0x30, 0x00 };

		return exchange(read0, sizeof(read0), NULL) != nil;
	}
	if (c->tech == HAKIOS_NFC_FELICA) {
		uint8_t request[9] = { 0x04 };                  /* Request Response */

		memcpy(request + 1, c->id, 8);
		return exchange(request, sizeof(request), NULL) != nil;
	}
	static const uint8_t select_v2[] = { 0x00, 0xa4, 0x04, 0x00, 0x07, 0xd2, 0x76, 0x00, 0x00, 0x85, 0x01, 0x01, 0x00 };

	return exchange(select_v2, sizeof(select_v2), NULL) != nil;    /* (any answer, 6A 82 too: still there) */
}

/* ---- a reader session ---------------------------------------------------------------------------------------- */

@interface CNSession : NSObject
@property (strong, nonatomic) id<CNClientCallbacks> callbacks;   /* the client's NFReaderSessionCallbacks (a proxy) */
@property (strong, nonatomic) NSArray<NSData *> *aids;  /* its ISO 7816 select-identifiers, in its order */
@property (strong, nonatomic) id tag;                   /* the activated card, as an NFTagInternal */
@property (nonatomic) uint32_t tech;
@property (atomic) BOOL polling, ended;
/* (corenfc_ndef=1) an NDEF reader session: its sessionConfig (0x40 stop after the first read, 0x10 the app wants tags) */
@property (nonatomic) BOOL ndefSession;
@property (nonatomic) unsigned long long ndefConfig;
@property (nonatomic) struct hakios_nfc_card card;      /* the activated card, as the driver gave it */
@end

static NSData *
hex_data(NSString *hex)
{
	NSMutableData *d = [NSMutableData data];

	for (NSUInteger i = 0; i + 1 < hex.length; i += 2) {
		unsigned v;

		if (sscanf([hex substringWithRange:NSMakeRange(i, 2)].UTF8String, "%2x", &v) != 1) {
			return nil;
		}
		uint8_t b = (uint8_t)v;
		[d appendBytes:&b length:1];
	}
	return d;
}

/* the ATS's historical bytes: after T0 and the interface bytes T0 says are there (the driver gives the ATS from T0) */
static NSData *
historical_bytes(const struct hakios_nfc_card *c)
{
	if (c->params_length < 1) {
		return [NSData data];
	}
	uint8_t t0 = c->params[0];
	unsigned at = 1 + ((t0 & 0x10) != 0) + ((t0 & 0x20) != 0) + ((t0 & 0x40) != 0);

	return at < c->params_length ? [NSData dataWithBytes:c->params + at length:c->params_length - at] : [NSData data];
}

@implementation CNSession

/* the card the kernel activated as Apple's tag object (libnfshared's NFTagInternal: its ivars set by KVC) */
- (id)makeTag:(const struct hakios_nfc_card *)c
{
	Class T = NSClassFromString(@"NFTagInternal");
	id tag = [[T alloc] init];
	NSData *uid = [NSData dataWithBytes:c->id length:c->id_length <= 10 ? c->id_length : 10];

	@try {
		if (c->tech == HAKIOS_NFC_T2T) {
			/* (corenfc_ndef=1) a Type 2 tag: libnfshared's type 14 = CoreNFC's NFCMiFareTag, family Ultralight */
			uint8_t atqa[2] = { (uint8_t)c->sens_res, (uint8_t)(c->sens_res >> 8) }, sak = c->sel_res;

			[tag setValue:@14 forKey:@"type"];
			[tag setValue:@1 forKey:@"technology"];
			[tag setValue:uid forKey:@"identifier"];
			[tag setValue:uid forKey:@"uid"];
			[tag setValue:[NSData dataWithBytes:atqa length:2] forKey:@"atqa"];
			[tag setValue:[NSData dataWithBytes:&sak length:1] forKey:@"sak"];
			say("a Type 2 tag (NFC-A, %u-byte id)", c->id_length);
		} else if (c->tech == HAKIOS_NFC_FELICA) {
			uint8_t frame[9] = { 0x0c };
			NSData *codes;
			NSData *system = nil;

			memcpy(frame + 1, c->id, 8);
			codes = exchange(frame, sizeof(frame), NULL);   /* Request System Code: 0D IDm n codes... */
			if (codes.length >= 12 && ((const uint8_t *)codes.bytes)[0] == 0x0d) {
				system = [codes subdataWithRange:NSMakeRange(10, 2)];
			}
			[tag setValue:@7 forKey:@"type"];
			[tag setValue:@4 forKey:@"technology"];
			[tag setValue:uid forKey:@"identifier"];
			[tag setValue:uid forKey:@"idm"];
			[tag setValue:[NSData dataWithBytes:c->pmm length:8] forKey:@"pmm"];
			if (system != nil) {
				[tag setValue:system forKey:@"appData"];
				[tag setValue:@[ system ] forKey:@"allSystemCodes"];
			}
			say("a FeliCa card: system code %s", system ? "read" : "not read");
		} else {
			BOOL b = c->tech == HAKIOS_NFC_ISO_DEP_B;
			NSData *selected = nil;

			[tag setValue:@(b ? 6 : 3) forKey:@"type"];
			[tag setValue:@(b ? 2 : 1) forKey:@"technology"];
			[tag setValue:uid forKey:@"identifier"];
			[tag setValue:uid forKey:@"uid"];
			if (!b) {
				/* (the driver keeps SENS_RES with its first byte low: atqa in the order it came over the air) */
				uint8_t atqa[2] = { (uint8_t)c->sens_res, (uint8_t)(c->sens_res >> 8) }, sak = c->sel_res;

				[tag setValue:[NSData dataWithBytes:atqa length:2] forKey:@"atqa"];
				[tag setValue:[NSData dataWithBytes:&sak length:1] forKey:@"sak"];
				[tag setValue:historical_bytes(c) forKey:@"historicalBytes"];
			}
			/* as nfcd: the card is an ISO 7816 tag with the first of the app's identifiers that it selects */
			for (NSData *aid in self.aids) {
				uint8_t apdu[5 + 16 + 1] = { 0x00, 0xa4, 0x04, 0x00, (uint8_t)aid.length };
				NSData *answer;

				if (aid.length == 0 || aid.length > 16) {
					continue;
				}
				memcpy(apdu + 5, aid.bytes, aid.length);
				apdu[5 + aid.length] = 0x00;
				answer = exchange(apdu, 6 + aid.length, NULL);
				if (answer.length >= 2) {
					const uint8_t *a = answer.bytes;

					if (a[answer.length - 2] == 0x90 && a[answer.length - 1] == 0x00) {
						selected = aid;
						break;
					}
				}
			}
			if (selected != nil) {
				[tag setValue:selected forKey:@"appData"];
			}
			say("an ISO-DEP card (NFC-%c): %lu of the app's %lu identifiers tried, %s", b ? 'B' : 'A',
			    (unsigned long)(selected ? [self.aids indexOfObject:selected] + 1 : self.aids.count),
			    (unsigned long)self.aids.count, selected ? "one selected" : "none selected");
		}
	} @catch (NSException *e) {
		say("NFTagInternal: %s", e.reason.UTF8String);
	}
	return tag;
}

- (void)pollWithTechs:(uint32_t)techs
{
	dispatch_async(nfc_queue, ^{
		if (!device_open()) {
			return;
		}
		while (self.polling && !self.ended) {
			struct hakios_nfc_wait w;

			memset(&w, 0, sizeof(w));
			w.timeout_ms = 1000;
			w.techs = techs;
			if (ioctl(nfc_fd, HAKIOS_NFC_WAIT, &w) != 0) {
				if (errno != ETIMEDOUT) {
					say("waiting for a card: %s", strerror(errno));
					usleep(500 * 1000);
				}
				continue;
			}
			self.polling = NO;
			self.tech = w.card.tech;
			self.card = w.card;
			self.tag = [self makeTag:&w.card];
			if (self.ended) {
				say("a card, but the session has ended: not told");
				break;
			}
			say("a card: telling the client (didDetectTags:)");
			[self.callbacks didDetectTags:@[ self.tag ] connectedTagIndex:0];
		}
	});
}

/* NFReaderSessionInterface */

- (void)startPollingForTags:(unsigned long long)method sessionConfig:(unsigned long long)config
    completion:(void (^)(NSError *))completion
{
	uint32_t techs = 0;

	if (method & 0x8) {
		techs |= HAKIOS_NFC_ISO_DEP_A | HAKIOS_NFC_ISO_DEP_B;     /* ISO 14443 */
	}
	if (method & 0x10) {
		techs |= HAKIOS_NFC_FELICA;                             /* ISO 18092 */
	}
	if ((method & 0x8) && ndef_on) {
		techs |= HAKIOS_NFC_T2T;                                /* (corenfc_ndef=1) MIFARE Ultralight / NTAG too */
	}
	say("startPollingForTags: method %#llx config %#llx -> techs %#x", method, config, techs);
	if (techs == 0) {
		reply_error(completion, "startPollingForTags", nfc_error(1, @"only ISO 14443 and FeliCa cards are read here"));
		return;
	}
	self.polling = YES;
	reply_error(completion, "startPollingForTags", nil);
	[self pollWithTechs:techs];
}

/* (corenfc_ndef=1) the tag object of an NDEF session: UID-only (nfcd's initWithNFTagForUIDOnly:) or, when the app wants
   tags (sessionConfig 0x10), the whole one -- with the NDEF fields Core NFC's NFCNDEFTag reads without asking */
- (id)ndefTag:(const struct hakios_nfc_card *)c full:(BOOL)full status:(long long)status capacity:(unsigned long long)capacity
    length:(NSUInteger)length
{
	id tag = full ? [self makeTag:c] : [[NSClassFromString(@"NFTagInternal") alloc] init];

	@try {
		if (!full) {
			NSData *uid = [NSData dataWithBytes:c->id length:c->id_length <= 10 ? c->id_length : 10];

			[tag setValue:uid forKey:@"uid"];
			[tag setValue:uid forKey:@"identifier"];
		}
		/* (NFTagInternal's ndefAvailability: 3 read only, 2 read and write, anything else not supported) */
		[tag setValue:@(status == 3 ? 3 : 0) forKey:@"ndefAvailability"];
		[tag setValue:@(length) forKey:@"ndefMessageSize"];
		[tag setValue:@(capacity) forKey:@"ndefContainerSize"];
	} @catch (NSException *e) {
		say("NFTagInternal (NDEF fields): %s", e.reason.UTF8String);
	}
	return tag;
}

- (void)tellNDEF:(NSArray *)messages tags:(NSArray *)tags
{
	say("telling the client: %lu message(s), %lu tag(s) (didDetectNDEFMessages:)", (unsigned long)messages.count,
	    (unsigned long)tags.count);
	@try {
		/* (a real block: CoreNFC calls it unconditionally -- nil would crash the app) */
		[self.callbacks didDetectNDEFMessages:messages fromTags:tags connectedTagIndex:0 updateUICallback:^(long long ui) {
			say("updateUICallback(%lld)", ui);
		}];
	} @catch (NSException *e) {
		say("didDetectNDEFMessages: %s", e.reason.UTF8String);
	}
}

- (void)pollNDEF
{
	dispatch_async(nfc_queue, ^{
		if (!device_open()) {
			return;
		}
		while (self.polling && !self.ended) {
			struct hakios_nfc_wait w;
			long long status = 1;
			unsigned long long capacity = 0;
			BOOL empty = NO;

			memset(&w, 0, sizeof(w));
			w.timeout_ms = 1000;
			w.techs = HAKIOS_NFC_ISO_DEP_A | HAKIOS_NFC_ISO_DEP_B | HAKIOS_NFC_FELICA | HAKIOS_NFC_T2T;
			if (ioctl(nfc_fd, HAKIOS_NFC_WAIT, &w) != 0) {
				if (errno != ETIMEDOUT) {
					say("NDEF: waiting for a tag: %s", strerror(errno));
					usleep(500 * 1000);
				}
				continue;
			}
			struct hakios_nfc_card c = w.card;

			self.tech = c.tech;
			self.card = c;
			NSData *bytes = ndef_read(&c, &status, &capacity, &empty);

			if (self.ended) {
				break;
			}
			if (self.ndefConfig & 0x10) {
				/* the app's readerSession:didDetectTags: -- every tag, with its NDEF fields; the app drives from here */
				self.tag = [self ndefTag:&c full:YES status:status capacity:capacity length:bytes.length];
				self.polling = NO;
				[self tellNDEF:@[] tags:@[ self.tag ]];
				break;
			}
			id message = bytes != nil ? ndef_message(bytes) : nil;

			if (message != nil) {
				self.tag = [self ndefTag:&c full:NO status:status capacity:capacity length:bytes.length];
				[self tellNDEF:@[ message ] tags:@[ self.tag ]];
				if (self.ndefConfig & 0x40) {
					self.polling = NO;      /* (CoreNFC invalidates the session itself: 204, then endSession:) */
					break;
				}
			} else {
				say("NDEF: a tag without a message: not told (as nfcd)");
			}
			/* one read a tag: wait until it has left, then poll again */
			while (self.polling && !self.ended && card_present(&c)) {
				usleep(300 * 1000);
			}
			ioctl(nfc_fd, HAKIOS_NFC_RELEASE);
			self.tag = nil;
		}
	});
}

- (void)startPollingForNDEFMessagesWithSessionConfig:(unsigned long long)config completion:(id)completion
{
	if (!ndef_on) {
		say("startPollingForNDEFMessages: not served (corenfc_ndef=1 serves it)");
		reply_error(completion, "startPollingForNDEF", nfc_error(1, @"NDEF reader sessions are not served yet"));
		return;
	}
	say("startPollingForNDEFMessages: sessionConfig %#llx", config);
	self.ndefSession = YES;
	self.ndefConfig = config;
	self.polling = YES;
	reply_error(completion, "startPollingForNDEF", nil);    /* (at once: the app's thread waits for it) */
	[self pollNDEF];
}

- (void)stopPollingWithCompletion:(id)completion
{
	completion = reply_kept(completion);
	self.polling = NO;
	dispatch_async(nfc_queue, ^{
		if (nfc_fd >= 0) {
			ioctl(nfc_fd, HAKIOS_NFC_RELEASE);
		}
		reply_error(completion, "stopPolling", nil);
	});
}

- (void)restartPollingWithCompletion:(id)completion
{
	completion = reply_kept(completion);
	self.polling = YES;
	dispatch_async(nfc_queue, ^{
		if (nfc_fd >= 0) {
			ioctl(nfc_fd, HAKIOS_NFC_RELEASE);
		}
		reply_error(completion, "restartPolling", nil);
	});
	if (self.ndefSession && ndef_on) {
		self.tag = nil;
		[self pollNDEF];
		return;
	}
	uint32_t again = self.tech == HAKIOS_NFC_FELICA ? HAKIOS_NFC_FELICA : HAKIOS_NFC_ISO_DEP_A | HAKIOS_NFC_ISO_DEP_B;

	if (ndef_on && self.tech != HAKIOS_NFC_FELICA) {
		again |= HAKIOS_NFC_T2T;
	}
	[self pollWithTechs:self.tech ? again : 7];
}

- (void)connect:(id)tag completion:(id)completion
{
	say("connect: the card is connected already");
	reply_error(completion, "connect", self.tag != nil ? nil : nfc_error(2, @"no card"));
}

- (void)disconnectWithCardRemoval:(BOOL)removal completion:(id)completion
{
	completion = reply_kept(completion);
	dispatch_async(nfc_queue, ^{
		if (nfc_fd >= 0) {
			ioctl(nfc_fd, HAKIOS_NFC_RELEASE);
		}
		self.tag = nil;
		reply_error(completion, "disconnect", nil);
	});
}

- (void)transceive:(NSData *)data completion:(id)completion
{
	static const char *const types[] = { "@", "@", "@" };

	completion = reply_kept(completion);
	dispatch_async(nfc_queue, ^{
		BOOL felica = self.tech == HAKIOS_NFC_FELICA;
		NSData *command = data, *answer;
		NSError *error = nil;
		uint32_t status = 0;

		/* (CoreNFC puts the FeliCa frame's length byte first; the driver adds its own) */
		if (felica && data.length > 1) {
			command = [data subdataWithRange:NSMakeRange(1, data.length - 1)];
		}
		answer = exchange(command.bytes, command.length, &status);
		if (answer == nil) {
			error = nfc_error(100, @"the card did not answer");
		} else if (felica) {
			NSMutableData *framed = [NSMutableData dataWithCapacity:answer.length + 1];
			uint8_t n = (uint8_t)(answer.length + 1);

			[framed appendBytes:&n length:1];
			[framed appendData:answer];
			answer = framed;
		}
		say("transceive: %lu bytes out, %lu back%s", (unsigned long)data.length, (unsigned long)answer.length,
		    error ? " (an error)" : "");
		if (block_takes(completion, "transceive", types, 3)) {
			((void (^)(id, NSData *, NSError *))completion)(self.tag, answer, error);
		}
	});
}

- (void)checkPresenceWithCompletion:(id)completion
{
	static const char *const types[] = { "@", "B" };

	if (block_takes(completion, "checkPresence", types, 2)) {
		((void (^)(NSError *, BOOL))completion)(nil, self.tag != nil);
	}
}

- (void)updateSharingUIScanText:(NSString *)text completion:(id)completion
{
	reply_error(completion, "updateSharingUIScanText", nil);
}

- (void)updateSharingUIStateOnInvalidation:(long long)state completion:(id)completion
{
	reply_error(completion, "updateSharingUIStateOnInvalidation", nil);
}

- (void)ndefReadWithCompletion:(id)completion
{
	static const char *const types[] = { "@", "@" };

	if (!ndef_on) {
		if (block_takes(completion, "ndefRead", types, 2)) {
			((void (^)(NSError *, id))completion)(nfc_error(1, @"NDEF is not served yet"), nil);
		}
		return;
	}
	completion = reply_kept(completion);
	dispatch_async(nfc_queue, ^{
		NSError *error = nil;
		id message = nil;

		if (self.tag == nil) {
			error = nfc_error(104, @"no tag connected");
		} else {
			struct hakios_nfc_card c = self.card;
			long long status = 1;
			unsigned long long capacity = 0;
			BOOL empty = NO;
			NSData *bytes = ndef_read(&c, &status, &capacity, &empty);

			if (bytes != nil) {
				message = ndef_message(bytes);
			}
			/* (nil, nil) for a formatted tag without a message: Core NFC makes it 403, zero-length message */
			if (message == nil && !(status == 3 && empty)) {
				error = nfc_error(102, @"no NDEF message could be read from the tag");
			}
		}
		say("ndefRead: %s", message ? "a message" : error ? "an error" : "empty");
		if (block_takes(completion, "ndefRead", types, 2)) {
			((void (^)(NSError *, id))completion)(error, message);
		}
	});
}

- (void)ndefWrite:(id)message completion:(id)completion
{
	reply_error(completion, "ndefWrite", nfc_error(1, @"writing is not served (read only)"));
}

- (void)checkNdefSupportWithCompletion:(id)completion
{
	static const char *const types[] = { "q", "Q", "@" };

	if (!ndef_on) {
		if (block_takes(completion, "checkNdefSupport", types, 3)) {
			((void (^)(long long, unsigned long long, NSError *))completion)(1, 0, nil);       /* (1: not supported) */
		}
		return;
	}
	completion = reply_kept(completion);
	dispatch_async(nfc_queue, ^{
		long long status = 1;
		unsigned long long capacity = 0;
		NSError *error = nil;

		if (self.tag == nil) {
			error = nfc_error(104, @"no tag connected");
		} else {
			struct hakios_nfc_card c = self.card;
			BOOL empty = NO;

			(void)ndef_read(&c, &status, &capacity, &empty);
		}
		say("checkNdefSupport: status %lld, capacity %llu%s", status, capacity, error ? " (no tag)" : "");
		if (block_takes(completion, "checkNdefSupport", types, 3)) {
			((void (^)(long long, unsigned long long, NSError *))completion)(status, capacity, error);
		}
	});
}

- (void)writeProtectNDEFTagWithCompletion:(id)completion
{
	reply_error(completion, "writeProtect", nfc_error(1, @"writing is not served (read only)"));
}

- (void)setECPPayload:(id)payload completion:(id)completion
{
	reply_error(completion, "setECPPayload", nfc_error(1, @"not served"));
}

- (void)performVAS:(id)request completion:(id)completion
{
	say("performVAS: not served");
}

/* NFSessionInterface */

- (void)endSession:(id)completion
{
	static const char *const none[] = { NULL };

	say("endSession");
	self.polling = NO;
	self.ended = YES;
	/* (the reply at once: it is an __NSStackBlock__ -- called later from nfc_queue, as runs 054825 and 060316 did, it
	   ran a dead stack frame and the process died; see reply_kept) */
	if (completion != nil && block_takes(completion, "endSession", none, 0)) {
		@try {
			((void (^)(void))completion)();
		} @catch (NSException *e) {
			say("endSession: the reply raised %s", e.reason.UTF8String);
		}
		say("endSession: replied");
	}
	/* (as nfcd when its sheet goes away: CoreNFC's -[NFCReaderSession didUIControllerInvalidate:] is what calls the
	   app's readerSession:didInvalidateWithError: -- invalidateSession itself passes activateCallback:NO. In a session
	   that is already ending it takes the code it stored (200, user canceled, for invalidateSession); otherwise our
	   error's code 48 maps to 200. Run 104252: without this the app never heard its session end.) */
	[self.callbacks didUIControllerInvalidate:[NSError errorWithDomain:@"com.apple.nfcd" code:48 userInfo:nil]];
	say("endSession: the client told its session is over (didUIControllerInvalidate:)");
	dispatch_async(nfc_queue, ^{
		device_close();
		self.tag = nil;
	});
}

- (void)prioritizeSessionWithCompletion:(id)completion
{
	static const char *const none[] = { NULL };

	/* (its reply takes no argument -- reply_error() passed one and block_takes() refused it: never answered until 12-06) */
	if (completion != nil && block_takes(completion, "prioritizeSession", none, 0)) {
		((void (^)(void))completion)();
	}
}

- (void)createHandoffTokenWithCompletion:(id)completion
{
	say("createHandoffToken: not served");
}

- (void)activateWithToken:(id)token completion:(id)completion
{
	reply_error(completion, "activateWithToken", nil);
}

@end

/* ---- the hardware manager ------------------------------------------------------------------------------------ */

@interface CNManager : NSObject
@end

/* the client's ISO 7816 identifiers, from its Info.plist (an app's bundle, or a tool's embedded __info_plist) */
static NSArray<NSData *> *
client_aids(pid_t pid)
{
	char path[1024];
	NSDictionary *info = nil;
	NSMutableArray *aids = [NSMutableArray array];

	if (proc_pidpath(pid, path, sizeof(path)) <= 0) {
		return aids;
	}
	NSString *exe = [NSString stringWithUTF8String:path];
	NSRange app = [exe rangeOfString:@".app/"];

	if (app.location != NSNotFound) {
		info = [NSBundle bundleWithPath:[exe substringToIndex:app.location + 4]].infoDictionary;
	} else {
		info = CFBridgingRelease(CFBundleCopyInfoDictionaryForURL((__bridge CFURLRef)[NSURL fileURLWithPath:exe]));
	}
	for (NSString *hex in info[@"com.apple.developer.nfc.readersession.iso7816.select-identifiers"]) {
		NSData *d = [hex isKindOfClass:NSString.class] ? hex_data(hex) : nil;

		if (d.length > 0) {
			[aids addObject:d];
		}
	}
	say("client %d (%s): %lu ISO 7816 identifiers", pid, exe.lastPathComponent.UTF8String, (unsigned long)aids.count);
	return aids;
}

@implementation CNManager

- (void)areFeaturesSupported:(unsigned long long)features completion:(id)completion
{
	static const char *const types[] = { "B", "@" };
	BOOL yes = (features & (0x8 | 0x20)) == 0;      /* (not ISO 15693 sessions, not VAS) */

	say("areFeaturesSupported: %#llx -> %s", features, yes ? "yes" : "no");
	if (block_takes(completion, "areFeaturesSupported", types, 2)) {
		((void (^)(BOOL, NSError *))completion)(yes, nil);
	}
}

- (void)queueReaderSession:(id)callbacks sessionConfig:(id)config completion:(id)completion
{
	static const char *const types[] = { "@", "B", "@" };
	NSXPCConnection *connection = [NSXPCConnection currentConnection];
	CNSession *session = [CNSession new];

	session.callbacks = (id<CNClientCallbacks>)callbacks;
	session.aids = client_aids(connection.processIdentifier);
	say("queueReaderSession: %s", [[config description] UTF8String]);
	if (!block_takes(completion, "queueReaderSession", types, 3)) {
		return;
	}
	((void (^)(id, BOOL, NSError *))completion)(session, YES, nil);
	[session.callbacks didStartSession:nil];
	__weak CNSession *weak = session;
	connection.invalidationHandler = ^{
		CNSession *s = weak;

		say("the client's connection is gone");
		s.polling = NO;
		s.ended = YES;
		dispatch_async(nfc_queue, ^{
			device_close();
		});
	};
	objc_setAssociatedObject(connection, "session", session, OBJC_ASSOCIATION_RETAIN);
}

@end

/* ---- the listener -------------------------------------------------------------------------------------------- */

@interface CNListener : NSObject <NSXPCListenerDelegate>
@property (strong, nonatomic) NSXPCInterface *exported, *remote;
@property (strong, nonatomic) CNManager *manager;
@end

@implementation CNListener

- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection
{
	say("a client: pid %d", connection.processIdentifier);
	connection.exportedInterface = self.exported;
	connection.exportedObject = self.manager;
	connection.remoteObjectInterface = self.remote;
	[connection resume];
	return YES;
}

@end

int
main(void)
{
	@autoreleasepool {
		logfile = fopen("/private/var/tmp/corenfc.log", "a");
		if (!boot_arg_on()) {
			say("corenfc=0 is on the boot line: not serving (Core NFC: reading not available)");
			return 0;
		}
		crash_record_on();
		ndef_on = boot_word("corenfc_ndef=1");
		say("NDEF reader sessions: %s", ndef_on ? "served (corenfc_ndef=1)" : "not served (corenfc_ndef=1 serves them)");
		if (dlopen("/System/Library/Frameworks/CoreNFC.framework/CoreNFC", RTLD_NOW) == NULL ||
		    dlopen("/usr/lib/libnfshared.dylib", RTLD_NOW) == NULL) {
			say("CoreNFC / libnfshared: %s", dlerror());
			return 1;
		}
		Class managerInterface = NSClassFromString(@"NFCHardwareManagerInterface");
		Class callbacksInterface = NSClassFromString(@"NFCHardwareManagerCallbacks");

		if (managerInterface == nil || callbacksInterface == nil || NSClassFromString(@"NFTagInternal") == nil) {
			say("CoreNFC's interface classes are not there");
			return 1;
		}
		nfc_queue = dispatch_queue_create("corenfc.device", DISPATCH_QUEUE_SERIAL);
		CNListener *delegate = [CNListener new];

		delegate.exported = [managerInterface interface];
		delegate.remote = [callbacksInterface interface];
		delegate.manager = [CNManager new];
		/* (the SDK marks initWithMachServiceName: unavailable on iOS; it is there, and iOS's own daemons use it) */
		NSXPCListener *listener = ((NSXPCListener * (*)(id, SEL, NSString *))objc_msgSend)([NSXPCListener alloc],
		    sel_registerName("initWithMachServiceName:"), @"com.apple.nfcd.service.corenfc");

		listener.delegate = delegate;
		[listener resume];
		say("serving com.apple.nfcd.service.corenfc over /dev/hakios-nfc");
		[[NSRunLoop currentRunLoop] run];
	}
	return 0;
}

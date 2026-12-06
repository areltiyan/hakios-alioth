/*
 * ca_metal_probe.m -- (2026-12-06, R-9 S1) CoreAnimation's own Metal renderer, offscreen, on this port's Metal device,
 * from a root shell. backboardd is not touched: this is the compositor's code (+[CARenderer rendererWithMTLTexture:options:]
 * -> -_initWithMTLTexture:options: -> [texture device] -> CA::OGL::new_metal_context -> CA::OGL::Renderer, R-9 section 0.5)
 * run in an ordinary process, into a 512x512 BGRA8 IOSurface, then read back and checked.
 *
 *   ca_metal_probe [FRAMES] [--png] [--queue] [--plain] [--no-filters] [--no-text] [--no-caps] [--precompiled]
 *                  [--dump-air] [--timeout=S]
 *
 *   FRAMES         frames rendered (default 120): frame 1 is timed apart (pipelines made on first use), 2..FRAMES timed
 *   --png          the first frame written to /private/var/tmp/ca_metal_probe.png (ImageIO), for the PC to fetch
 *   --queue        CA given this program's own MTLCommandQueue (kCARendererMetalCommandQueue): CA then makes no queue
 *                  of its own and -endFrame only commits. Default: no queue, CA makes one -- backboardd's road
 *                  (newCommandQueue, setGPUPriority:, setSubmissionQueue:, -commitAndWaitUntilSubmitted per frame)
 *   --plain        the destination a plain texture instead of one over an IOSurface
 *   --no-filters   no CAFilter layers (the gaussian blur and the colour inversion)
 *   --no-text      no CATextLayer
 *   --no-caps      the device's capability answers not printed (CA's new_metal_context asks them anyway)
 *   --precompiled  CA_DISABLE_PRECOMPILED_PIPELINES left unset (CA then parses default.pipelinelib)
 *   --dump-air     HAKIOS_AIR_DUMP=/private/var/tmp/ca_metal_probe-air/: CA's specialised stage modules, for the PC (G8)
 *   --timeout=S    a step that has not returned in S s (default 60; the first frame's render 2xS) ends the program (exit 3)
 *
 * The device: Metal's own discovery first (MTLAddDevice asserts the array it makes), then libhakios.metal.dylib's
 * AliothMetalDevice -initWithAcceleratorPort: on IOAcceleratorES and MTLAddDevice -- as inject_ui.c metal_for_allowed()
 * and alioth_metal.m's ca_metal=1 do it. The environment CA reads first (R-9 section 1), each only if not set already:
 * X_LOG_FILE=stdout (CA's own x_log lines -- "Failed to create MTLCommandQueue", "Metal failed to load pipeline library"
 * -- on this output instead of os_log), CA_DISABLE_PRECOMPILED_PIPELINES=1, CA_DISABLE_TILE_SHADERS=1.
 *
 * The layer tree: a white root; a 4x3 grid of 112-pt cells -- solid, gradient, rounded corners + border, an image made
 * in code (nearest filter), opacity, a rotation, a shape layer, a mask, a gaussian blur, a hard shadow, group opacity, a
 * colour inversion -- and a CATextLayer strip. Before CA draws, the texture is cleared to magenta by a render pass of
 * this program, so a pixel CA never wrote is seen. Pixels are compared at known places (both row orders: the one with
 * more passes is taken and named), per region PASS / FAIL; the IOSurface's CPU view is compared with the GPU's; the
 * last frame with the first. The driver's own lines (aliothmetal[ca_metal_probe PID]: ..., refused pipelines among
 * them) come on this output too.
 *
 * Exit: 0 every region PASS, 1 a region FAILED, 2 a step failed, 3 a step timed out. A signal is said with the step.
 */
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <IOSurface/IOSurfaceRef.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* IOKit's matching calls, declared here (linked with -framework IOKit) */
extern CFMutableDictionaryRef IOServiceMatching(const char *name);
extern mach_port_t IOServiceGetMatchingService(mach_port_t mainPort, CFDictionaryRef matching);
extern kern_return_t IOObjectRelease(mach_port_t object);

/* what is sent by name to objects this program has no header for */
@interface NSObject (CAMetalProbe)
- (instancetype)initWithAcceleratorPort:(mach_port_t)port;      /* AliothMetalDevice (libhakios.metal.dylib) */
- (void *)mesaDevice;                                           /* its compiler library's device, NULL without one */
+ (id)filterWithType:(NSString *)type;                          /* CAFilter (QuartzCore, private) */
- (BOOL)hasMissingContent;                                      /* CARenderer (private) */
@end

#define METAL_DRIVER "/redwood/lib/libhakios.metal.dylib"
#define PNG_PATH "/private/var/tmp/ca_metal_probe.png"
#define AIR_DIR "/private/var/tmp/ca_metal_probe-air"

enum { W = 512, H = 512, BPR = W * 4 };

static const char *volatile g_step = "start";
static volatile long g_frame;           /* the frame being drawn, 0 outside the frames */
static unsigned g_timeout = 60;
static mach_timebase_info_data_t g_tb;
static CGColorSpaceRef g_srgb;

/* ---- steps, signals, time ---- */

static void
say_raw(const char *s)
{
	(void)write(STDOUT_FILENO, s, strlen(s));
}

static void
say_long(long v)
{
	char b[24];
	int i = (int)sizeof(b) - 1;
	unsigned long u = v < 0 ? (unsigned long)-v : (unsigned long)v;

	b[i] = '\0';
	do {
		b[--i] = (char)('0' + u % 10);
		u /= 10;
	} while (u != 0 && i > 1);
	if (v < 0) {
		b[--i] = '-';
	}
	say_raw(b + i);
}

static void
say_where(void)
{
	if (g_frame != 0) {
		say_raw("frame ");
		say_long(g_frame);
		say_raw(", ");
	}
	say_raw("step \"");
	say_raw(g_step);
	say_raw("\"");
}

static void
on_fatal(int sig)
{
	const char *name = sig == SIGSEGV ? "SIGSEGV" : sig == SIGBUS ? "SIGBUS" : sig == SIGILL ? "SIGILL" :
	    sig == SIGTRAP ? "SIGTRAP (a trap: brk -- an ir3 error traps, 11-18)" : sig == SIGABRT ? "SIGABRT (an assert or abort)" :
	    sig == SIGFPE ? "SIGFPE" : "a signal";

	say_raw("ca_metal_probe: DIED of ");
	say_raw(name);
	say_raw(" in ");
	say_where();
	say_raw("\n");
	signal(sig, SIG_DFL);
	raise(sig);
}

static void
on_alarm(int sig)
{
	(void)sig;
	say_raw("ca_metal_probe: TIMEOUT: ");
	say_where();
	say_raw(" did not return in time (a hang: a wait in the driver or on the GPU) -- ended, exit 3\n");
	_exit(3);
}

static void
step(const char *name, unsigned seconds)
{
	g_step = name;
	alarm(seconds != 0 ? seconds : g_timeout);
}

static double
now_ms(void)
{
	return (double)mach_absolute_time() * g_tb.numer / g_tb.denom / 1e6;
}

static double
thread_cpu_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts);
	return (double)ts.tv_sec * 1e3 + (double)ts.tv_nsec / 1e6;
}

static double
process_cpu_ms(void)
{
	struct rusage ru;

	getrusage(RUSAGE_SELF, &ru);
	return (double)(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) * 1e3 +
	    (double)(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e3;
}

static int
by_value(const void *a, const void *b)
{
	double x = *(const double *)a, y = *(const double *)b;

	return x < y ? -1 : x > y;
}

/* ---- the device ---- */

static const char *
own_method(const char *class_name, const char *selector)
{
	Class cls = objc_getClass(class_name);
	unsigned n = 0;
	Method *methods;
	BOOL found = NO;

	if (cls == Nil) {
		return "(no such class)";
	}
	methods = class_copyMethodList(cls, &n);
	for (unsigned i = 0; i < n; i++) {
		found = found || method_getName(methods[i]) == sel_registerName(selector);
	}
	free(methods);
	return found ? "the driver's own" : "NOT the driver's (Apple's base runs)";
}

static id<MTLDevice>
get_device(void)
{
	id<MTLDevice> found, again;
	id device;
	void (*add)(id);
	Class cls;
	mach_port_t service;
	double t0 = now_ms();

	step("MTLCreateSystemDefaultDevice (Metal's own discovery)", 0);
	found = MTLCreateSystemDefaultDevice();
	if (found != nil) {
		printf("probe: device: Metal found one by itself (%s, %s) -- used as it is, nothing registered\n",
		    found.name.UTF8String, object_getClassName(found));
		return found;
	}
	step("dlopen " METAL_DRIVER, 0);
	if (dlopen(METAL_DRIVER, RTLD_NOW) == NULL) {
		printf("probe: FAILED: %s will not load: %s\n", METAL_DRIVER, dlerror());
		return nil;
	}
	if ((cls = objc_getClass("AliothMetalDevice")) == Nil) {
		printf("probe: FAILED: %s has no AliothMetalDevice\n", METAL_DRIVER);
		return nil;
	}
	if ((add = (void (*)(id))dlsym(RTLD_DEFAULT, "MTLAddDevice")) == NULL) {
		printf("probe: FAILED: Metal has no MTLAddDevice\n");
		return nil;
	}
	step("IOServiceGetMatchingService(IOAcceleratorES)", 0);
	if ((service = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("IOAcceleratorES"))) == MACH_PORT_NULL) {
		printf("probe: FAILED: no IOAcceleratorES service to hand the device\n");
		return nil;
	}
	step("-[AliothMetalDevice initWithAcceleratorPort:]", 0);
	device = [[cls alloc] initWithAcceleratorPort:service];
	IOObjectRelease(service);
	if (device == nil) {
		printf("probe: FAILED: the device would not start (-initWithAcceleratorPort: gave nil)\n");
		return nil;
	}
	if ([device respondsToSelector:@selector(mesaDevice)] && [device mesaDevice] == NULL) {
		printf("probe: FAILED: the device has no compiler library (libhakios.air, a started GPU): CA would get no "
		       "pipeline and ends its process on one it does not get\n");
		return nil;
	}
	step("MTLAddDevice", 0);
	add(device);
	step("MTLCreateSystemDefaultDevice (after MTLAddDevice)", 0);
	again = MTLCreateSystemDefaultDevice();
	printf("probe: device: %s (%s) started and registered in %.1f ms; MTLCreateSystemDefaultDevice now answers %s\n",
	    ((id<MTLDevice>)device).name.UTF8String, object_getClassName(device), now_ms() - t0,
	    again == nil ? "nil" : again == (id<MTLDevice>)device ? "this device" : "ANOTHER object");
	return (id<MTLDevice>)device;
}

/* what CA's new_metal_context reads (R-9 section 1/3), as this device answers it */
static void
print_caps(id<MTLDevice> dev)
{
	static const long families[] = { 1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 3001, 3002, 3003, 5001 };
	static const char *const flags[] = {
		"supportsTileShaders", "supportsMemorylessRenderTargets", "supportsRasterOrderGroups",
		"areRasterOrderGroupsSupported", "supportsSIMDGroup", "supportsNativeHardwareFP16",
		"supportsYCBCRFormats12", "supportsYCBCRPackedFormats12", "supportsExtendedXR10Formats",
	};
	static const char *const counts[] = {
		"maxFragmentTextures", "maxFragmentSamplers", "maxColorAttachments", "maxTextureWidth2D",
		"maxTextureHeight2D", "minConstantBufferAlignmentBytes", "iosurfaceReadOnlyTextureAlignmentBytes",
		"deviceLinearReadOnlyTextureAlignmentBytes",
	};
	char line[1024];
	size_t n = 0;

	step("capability answers", 0);
	n += (size_t)snprintf(line + n, sizeof(line) - n, "probe: caps: supportsFamily:");
	for (size_t i = 0; i < sizeof(families) / sizeof(families[0]); i++) {
		n += (size_t)snprintf(line + n, sizeof(line) - n, " %ld=%s", families[i],
		    [dev supportsFamily:(MTLGPUFamily)families[i]] ? "YES" : "no");
	}
	printf("%s\n", line);
	n = 0;
	n += (size_t)snprintf(line + n, sizeof(line) - n, "probe: caps:");
	for (size_t i = 0; i < sizeof(flags) / sizeof(flags[0]) && n < sizeof(line); i++) {
		SEL sel = sel_registerName(flags[i]);

		if ([(id)dev respondsToSelector:sel]) {
			n += (size_t)snprintf(line + n, sizeof(line) - n, " %s=%s", flags[i],
			    ((BOOL (*)(id, SEL))objc_msgSend)(dev, sel) ? "YES" : "no");
		}
	}
	printf("%s\n", line);
	n = 0;
	n += (size_t)snprintf(line + n, sizeof(line) - n, "probe: caps:");
	for (size_t i = 0; i < sizeof(counts) / sizeof(counts[0]) && n < sizeof(line); i++) {
		SEL sel = sel_registerName(counts[i]);

		if ([(id)dev respondsToSelector:sel]) {
			n += (size_t)snprintf(line + n, sizeof(line) - n, " %s=%lu", counts[i],
			    (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(dev, sel));
		}
	}
	if ([(id)dev respondsToSelector:@selector(vendorName)] && n < sizeof(line)) {
		NSString *vendor = ((NSString * (*)(id, SEL))objc_msgSend)(dev, @selector(vendorName));

		snprintf(line + n, sizeof(line) - n, " vendorName=\"%s\"", vendor.UTF8String ?: "(nil)");
	}
	printf("%s\n", line);
}

/* ---- the layer tree ---- */

static CGColorRef
rgb(int r, int g, int b)
{
	CGFloat c[4] = { r / 255.0, g / 255.0, b / 255.0, 1.0 };

	return (CGColorRef)CFAutorelease(CGColorCreate(g_srgb, c));
}

static CGRect
cell(int i, int j)
{
	return CGRectMake(14 + 124 * i, 14 + 124 * j, 112, 112);
}

/* 64x64, its quadrants red / green (top) and blue / black (bottom), row 0 the top */
static CGImageRef
quad_image(void)
{
	enum { N = 64 };
	uint8_t *p = malloc(N * N * 4);
	CFDataRef data;
	CGDataProviderRef provider;
	CGImageRef image;

	for (int y = 0; y < N; y++) {
		for (int x = 0; x < N; x++) {
			uint8_t *q = p + (y * N + x) * 4;
			int top = y < N / 2, left = x < N / 2;

			q[0] = top && left ? 255 : 0;
			q[1] = top && !left ? 255 : 0;
			q[2] = !top && left ? 255 : 0;
			q[3] = 255;
		}
	}
	data = CFDataCreate(NULL, p, N * N * 4);
	free(p);
	provider = CGDataProviderCreateWithCFData(data);
	image = CGImageCreate(N, N, 8, 32, N * 4, g_srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast, provider, NULL,
	    false, kCGRenderingIntentDefault);
	CGDataProviderRelease(provider);
	CFRelease(data);
	return image;
}

static id
make_filter(const char *symbol, NSString *fallback)
{
	Class cls = NSClassFromString(@"CAFilter");
	__unsafe_unretained NSString *const *name = (__unsafe_unretained NSString *const *)dlsym(RTLD_DEFAULT, symbol);

	if (cls == Nil || ![cls respondsToSelector:@selector(filterWithType:)]) {
		return nil;
	}
	return [cls filterWithType:name != NULL && *name != nil ? *name : fallback];
}

static CALayer *
plain(CGRect frame, CGColorRef colour)
{
	CALayer *l = [CALayer layer];

	l.frame = frame;
	l.backgroundColor = colour;
	return l;
}

static CALayer *
build_tree(BOOL filters, BOOL text)
{
	CALayer *root = plain(CGRectMake(0, 0, W, H), rgb(255, 255, 255));
	CGColorRef white = rgb(255, 255, 255), black = rgb(0, 0, 0), red = rgb(255, 0, 0);

	root.opaque = YES;
	/* row 0: solid, gradient, rounded corners + border, image */
	[root addSublayer:plain(cell(0, 0), red)];

	CAGradientLayer *gradient = [CAGradientLayer layer];
	gradient.frame = cell(1, 0);
	gradient.colors = @[ (__bridge id)red, (__bridge id)rgb(0, 0, 255) ];
	gradient.startPoint = CGPointMake(0.5, 0);
	gradient.endPoint = CGPointMake(0.5, 1);
	[root addSublayer:gradient];

	CALayer *rounded = plain(cell(2, 0), rgb(0, 200, 0));
	rounded.cornerRadius = 28;
	rounded.borderWidth = 8;
	rounded.borderColor = rgb(255, 255, 0);
	rounded.masksToBounds = YES;
	[root addSublayer:rounded];

	CGImageRef image = quad_image();
	CALayer *picture = [CALayer layer];
	picture.frame = cell(3, 0);
	picture.contents = (__bridge id)image;
	picture.contentsGravity = kCAGravityResize;
	picture.magnificationFilter = kCAFilterNearest;
	CGImageRelease(image);
	[root addSublayer:picture];

	/* row 1: opacity, rotation, shape, mask */
	CALayer *half = plain(cell(0, 1), rgb(0, 0, 255));
	half.opacity = 0.5f;
	[root addSublayer:half];

	CALayer *turned = [CALayer layer];
	turned.bounds = CGRectMake(0, 0, 80, 80);
	turned.position = CGPointMake(CGRectGetMidX(cell(1, 1)), CGRectGetMidY(cell(1, 1)));
	turned.backgroundColor = rgb(255, 128, 0);
	turned.transform = CATransform3DMakeRotation(M_PI_4, 0, 0, 1);
	[root addSublayer:turned];

	CAShapeLayer *shape = [CAShapeLayer layer];
	CGPathRef circle = CGPathCreateWithEllipseInRect(CGRectMake(16, 16, 80, 80), NULL);
	shape.frame = cell(2, 1);
	shape.path = circle;
	shape.fillColor = rgb(0, 255, 255);
	shape.strokeColor = NULL;
	CGPathRelease(circle);
	[root addSublayer:shape];

	CALayer *masked = plain(cell(3, 1), rgb(0, 128, 128));
	masked.mask = plain(CGRectMake(0, 0, 56, 112), black);
	[root addSublayer:masked];

	/* row 2: gaussian blur, hard shadow, group opacity, colour inversion */
	if (filters) {
		id blur = make_filter("kCAFilterGaussianBlur", @"gaussianBlur");
		CALayer *blurred = plain(cell(0, 2), white);

		[blurred addSublayer:plain(CGRectMake(28, 28, 56, 56), black)];
		[blur setValue:@8 forKey:@"inputRadius"];
		blurred.filters = blur != nil ? @[ blur ] : nil;
		[root addSublayer:blurred];
		printf("probe: tree: gaussianBlur filter %s\n", blur != nil ? "made (inputRadius 8)" : "NOT MADE (no CAFilter)");
	}

	CALayer *shadowed = plain(CGRectMake(cell(1, 2).origin.x + 24, cell(1, 2).origin.y + 24, 64, 64), rgb(0, 160, 0));
	shadowed.shadowColor = black;
	shadowed.shadowOpacity = 1;
	shadowed.shadowRadius = 0;
	shadowed.shadowOffset = CGSizeMake(10, 0);
	[root addSublayer:shadowed];

	CALayer *group = [CALayer layer];
	group.frame = cell(2, 2);
	group.allowsGroupOpacity = YES;
	group.opacity = 0.5f;
	[group addSublayer:plain(CGRectMake(8, 8, 64, 64), red)];
	[group addSublayer:plain(CGRectMake(40, 40, 64, 64), red)];
	[root addSublayer:group];

	if (filters) {
		id invert = make_filter("kCAFilterColorInvert", @"colorInvert");
		CALayer *inverted = plain(cell(3, 2), rgb(255, 255, 0));

		inverted.filters = invert != nil ? @[ invert ] : nil;
		[root addSublayer:inverted];
		printf("probe: tree: colorInvert filter %s\n", invert != nil ? "made" : "NOT MADE (no CAFilter)");
	}

	/* the text strip */
	if (text) {
		CATextLayer *words = [CATextLayer layer];

		words.frame = CGRectMake(14, 392, 484, 100);
		words.backgroundColor = white;
		words.foregroundColor = black;
		words.string = @"CARenderer Metal 0123";
		words.fontSize = 44;
		words.contentsScale = 1;
		words.alignmentMode = kCAAlignmentLeft;
		[root addSublayer:words];
	}
	return root;
}

/* ---- the checks ---- */

typedef struct {
	const char *region, *what;
	int x, y;               /* in the layer tree: from the root's top-left, y down */
	int luma;               /* 1: lo[0]..hi[0] is a range of luma; 0: lo..hi per channel r, g, b */
	int lo[3], hi[3];
} Check;

static Check checks[64];
static int nchecks;
static const char *regions[24];
static int nregions;

static void
add_region(const char *region)
{
	for (int i = 0; i < nregions; i++) {
		if (strcmp(regions[i], region) == 0) {
			return;
		}
	}
	regions[nregions++] = region;
}

static int clamp8(int v) { return v < 0 ? 0 : v > 255 ? 255 : v; }

static void
want_range(const char *region, int x, int y, int rlo, int rhi, int glo, int ghi, int blo, int bhi, const char *what)
{
	checks[nchecks++] = (Check){ region, what, x, y, 0, { rlo, glo, blo }, { rhi, ghi, bhi } };
	add_region(region);
}

static void
want(const char *region, int x, int y, int r, int g, int b, int tol, const char *what)
{
	want_range(region, x, y, clamp8(r - tol), clamp8(r + tol), clamp8(g - tol), clamp8(g + tol), clamp8(b - tol),
	    clamp8(b + tol), what);
}

static void
want_luma(const char *region, int x, int y, int lo, int hi, const char *what)
{
	checks[nchecks++] = (Check){ region, what, x, y, 1, { lo, 0, 0 }, { hi, 0, 0 } };
	add_region(region);
}

static void
make_checks(BOOL filters, BOOL text)
{
	want("background", 6, 6, 255, 255, 255, 8, "root, top-left margin");
	want("background", 132, 132, 255, 255, 255, 8, "root, between cells");
	want("background", 505, 256, 255, 255, 255, 8, "root, right margin");
	want("background", 256, 380, 255, 255, 255, 8, "root, above the text strip");
	want("solid", 70, 70, 255, 0, 0, 16, "centre");
	want("solid", 18, 18, 255, 0, 0, 16, "near its corner");
	want("gradient", 194, 20, 242, 0, 13, 40, "top (red end)");
	want_range("gradient", 194, 70, 88, 212, 0, 40, 88, 212, "middle (mixed)");
	want("gradient", 194, 120, 13, 0, 242, 40, "bottom (blue end)");
	want("rounded+border", 318, 70, 0, 200, 0, 16, "centre");
	want("rounded+border", 265, 70, 255, 255, 0, 24, "left border");
	want("rounded+border", 318, 17, 255, 255, 0, 24, "top border");
	want("rounded+border", 264, 16, 255, 255, 255, 16, "corner cut away");
	want("image", 414, 42, 255, 0, 0, 16, "top-left quadrant");
	want("image", 470, 42, 0, 255, 0, 16, "top-right quadrant");
	want("image", 414, 98, 0, 0, 255, 16, "bottom-left quadrant");
	want("image", 470, 98, 0, 0, 0, 16, "bottom-right quadrant");
	want("opacity", 70, 194, 128, 128, 255, 14, "blue at 0.5 over white");
	want("transform", 194, 194, 255, 128, 0, 20, "centre");
	want("transform", 194, 150, 255, 128, 0, 24, "rotated corner reaches up");
	want("transform", 160, 160, 255, 255, 255, 16, "unrotated corner is empty");
	want("shape", 318, 194, 0, 255, 255, 16, "circle centre");
	want("shape", 318, 160, 0, 255, 255, 16, "inside the circle");
	want("shape", 268, 144, 255, 255, 255, 16, "outside the circle");
	want("mask", 414, 194, 0, 128, 128, 16, "inside the mask");
	want("mask", 470, 194, 255, 255, 255, 16, "masked out");
	if (filters) {
		want_luma("blur", 70, 318, 0, 60, "centre of the black square");
		want_luma("blur", 44, 318, 12, 200, "2.5 px inside the edge: lighter than black");
		want_luma("blur", 39, 318, 55, 243, "2.5 px outside the edge: darker than white");
		want("colorInvert", 442, 318, 0, 0, 255, 20, "yellow inverted to blue");
	}
	want("shadow", 194, 318, 0, 160, 0, 16, "the layer");
	want("shadow", 231, 318, 0, 0, 0, 30, "its shadow, 10 px right");
	want("shadow", 157, 318, 255, 255, 255, 16, "nothing on the left");
	want("group opacity", 282, 282, 255, 128, 128, 16, "one square");
	want("group opacity", 318, 318, 255, 128, 128, 16, "the overlap: the same, not darker");
	if (text) {
		add_region("text");
	}
}

static void
pixel(const uint8_t *bgra, int x, int y, BOOL flipped, int out[4])
{
	const uint8_t *p = bgra + (size_t)(flipped ? H - 1 - y : y) * BPR + (size_t)x * 4;

	out[0] = p[2];
	out[1] = p[1];
	out[2] = p[0];
	out[3] = p[3];
}

static int
luma_of(const int c[4])
{
	return (c[0] * 299 + c[1] * 587 + c[2] * 114) / 1000;
}

static BOOL
check_passes(const Check *c, const int got[4])
{
	if (c->luma) {
		int l = luma_of(got);

		return l >= c->lo[0] && l <= c->hi[0];
	}
	for (int k = 0; k < 3; k++) {
		if (got[k] < c->lo[k] || got[k] > c->hi[k]) {
			return NO;
		}
	}
	return YES;
}

/* dark pixels in the text strip (rows 392..491, columns 14..497) */
static long
text_dark(const uint8_t *bgra, BOOL flipped)
{
	long dark = 0;
	int c[4];

	for (int y = 392; y < 492; y++) {
		for (int x = 14; x < 498; x++) {
			pixel(bgra, x, y, flipped, c);
			dark += luma_of(c) < 100;
		}
	}
	return dark;
}

/* the checks against one frame: the number passed; with `say`, every check and every region printed */
static int
evaluate(const uint8_t *bgra, BOOL flipped, BOOL say, int *regions_passed)
{
	int passed = 0, got[4];
	BOOL region_ok[24];

	for (int i = 0; i < nregions; i++) {
		region_ok[i] = YES;
	}
	for (int i = 0; i < nchecks; i++) {
		const Check *c = &checks[i];
		BOOL ok;
		int r;

		pixel(bgra, c->x, c->y, flipped, got);
		ok = check_passes(c, got);
		passed += ok;
		for (r = 0; r < nregions && strcmp(regions[r], c->region) != 0; r++) {
		}
		region_ok[r] = region_ok[r] && ok;
		if (!say) {
			continue;
		}
		if (c->luma) {
			printf("probe:   %-15s (%3d,%3d) luma %3d..%-3d          got %02x%02x%02x a=%02x luma %3d  %s  %s\n",
			    c->region, c->x, c->y, c->lo[0], c->hi[0], got[0], got[1], got[2], got[3], luma_of(got),
			    ok ? "PASS" : "FAIL", c->what);
		} else {
			printf("probe:   %-15s (%3d,%3d) want %02x%02x%02x..%02x%02x%02x got %02x%02x%02x a=%02x            %s  %s\n",
			    c->region, c->x, c->y, c->lo[0], c->lo[1], c->lo[2], c->hi[0], c->hi[1], c->hi[2], got[0], got[1],
			    got[2], got[3], ok ? "PASS" : "FAIL", c->what);
		}
	}
	for (int r = 0; r < nregions; r++) {
		if (strcmp(regions[r], "text") == 0) {
			long dark = text_dark(bgra, flipped);

			region_ok[r] = dark >= 300 && dark <= 484 * 100 / 2;
			passed += region_ok[r];
			if (say) {
				printf("probe:   %-15s dark pixels in the strip: %ld (want 300..%d)  %s  glyphs drawn\n", "text", dark,
				    484 * 100 / 2, region_ok[r] ? "PASS" : "FAIL");
			}
		}
	}
	*regions_passed = 0;
	for (int r = 0; r < nregions; r++) {
		*regions_passed += region_ok[r];
		if (say) {
			printf("probe: region %-15s %s\n", regions[r], region_ok[r] ? "PASS" : "FAIL");
		}
	}
	return passed;
}

/* ---- GPU work of this program's own ---- */

static BOOL
finished(id<MTLCommandBuffer> cb, const char *what)
{
	if (cb.status != MTLCommandBufferStatusCompleted) {
		printf("probe: FAILED: %s: command buffer status %ld%s%s\n", what, (long)cb.status, cb.error ? ", " : "",
		    cb.error ? cb.error.description.UTF8String : "");
		return NO;
	}
	return YES;
}

static BOOL
clear_to(id<MTLCommandQueue> queue, id<MTLTexture> texture, double r, double g, double b)
{
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLCommandBuffer> cb = [queue commandBuffer];
	id<MTLRenderCommandEncoder> encoder;

	pass.colorAttachments[0].texture = texture;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(r, g, b, 1);
	encoder = [cb renderCommandEncoderWithDescriptor:pass];
	if (encoder == nil) {
		printf("probe: FAILED: no render encoder for the magenta clear\n");
		return NO;
	}
	[encoder endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	return finished(cb, "the magenta clear");
}

/* the texture into `buffer` by a blit on `queue` (after everything committed before it there -- one FIFO on this GPU) */
static BOOL
read_back(id<MTLCommandQueue> queue, id<MTLTexture> texture, id<MTLBuffer> buffer)
{
	id<MTLCommandBuffer> cb = [queue commandBuffer];
	id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];

	if (blit == nil) {
		printf("probe: FAILED: no blit encoder for the read-back\n");
		return NO;
	}
	[blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
	    sourceSize:MTLSizeMake(W, H, 1) toBuffer:buffer destinationOffset:0 destinationBytesPerRow:BPR
	    destinationBytesPerImage:BPR * H];
	[blit endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	if (finished(cb, "the read-back blit")) {
		return YES;
	}
	printf("probe: read-back: the blit failed; -getBytes:bytesPerRow:fromRegion:mipmapLevel: instead\n");
	[texture getBytes:buffer.contents bytesPerRow:BPR fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
	return YES;
}

static long
count_unwritten(const uint8_t *bgra)
{
	long n = 0;

	for (size_t i = 0; i < (size_t)W * H * 4; i += 4) {
		n += bgra[i + 2] >= 240 && bgra[i + 1] <= 15 && bgra[i] >= 240;
	}
	return n;
}

static long
count_different(const uint8_t *a, size_t a_bpr, const uint8_t *b, int tolerance)
{
	long n = 0;

	for (int y = 0; y < H; y++) {
		const uint8_t *p = a + (size_t)y * a_bpr, *q = b + (size_t)y * BPR;

		for (int x = 0; x < W * 4; x += 4) {
			for (int k = 0; k < 4; k++) {
				if (abs((int)p[x + k] - (int)q[x + k]) > tolerance) {
					n++;
					break;
				}
			}
		}
	}
	return n;
}

static BOOL
write_png(const uint8_t *bgra, const char *path)
{
	CFDataRef data = CFDataCreate(NULL, bgra, (CFIndex)BPR * H);
	CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
	CGImageRef image = CGImageCreate(W, H, 8, 32, BPR, g_srgb,
	    (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, provider, NULL, false,
	    kCGRenderingIntentDefault);
	CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
	CGImageDestinationRef out = image != NULL && url != NULL ?
	    CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL) : NULL;
	BOOL ok = NO;

	if (out != NULL) {
		CGImageDestinationAddImage(out, image, NULL);
		ok = CGImageDestinationFinalize(out);
		CFRelease(out);
	}
	if (url != NULL) {
		CFRelease(url);
	}
	CGImageRelease(image);
	CGDataProviderRelease(provider);
	CFRelease(data);
	return ok;
}

/* ---- the program ---- */

static void
usage(void)
{
	printf("usage: ca_metal_probe [FRAMES] [--png] [--queue] [--plain] [--no-filters] [--no-text] [--no-caps]\n"
	       "                      [--precompiled] [--dump-air] [--timeout=S]\n");
}

static void
draw_frame(CARenderer *renderer, long n, double *render_ms, double *end_ms)
{
	double t;

	g_frame = n;
	step("-beginFrameAtTime:timeStamp:", 0);
	[renderer beginFrameAtTime:CACurrentMediaTime() timeStamp:NULL];
	step("-addUpdateRect:", 0);
	[renderer addUpdateRect:renderer.bounds];
	if (n == 1) {
		CGRect u = [renderer updateBounds];

		printf("probe: frame 1: updateBounds {%.0f, %.0f, %.0f, %.0f}\n", u.origin.x, u.origin.y, u.size.width,
		    u.size.height);
	}
	t = now_ms();
	step("-render (CA::OGL::render; pipelines made on first use)", n == 1 ? 2 * g_timeout : 0);
	[renderer render];
	if (render_ms != NULL) {
		*render_ms = now_ms() - t;
	}
	t = now_ms();
	step("-endFrame (the context's flush: -commitAndWaitUntilSubmitted unless --queue)", 0);
	[renderer endFrame];
	if (end_ms != NULL) {
		*end_ms = now_ms() - t;
	}
	g_frame = 0;
}

int
main(int argc, char **argv)
{
	BOOL png = NO, own_queue = NO, plain_texture = NO, filters = YES, text = YES, caps = YES, precompiled = NO;
	BOOL dump_air = NO;
	long frames = 120;
	int status = 0;

	setvbuf(stdout, NULL, _IOLBF, 0);
	mach_timebase_info(&g_tb);
	for (int i = 1; i < argc; i++) {
		const char *a = argv[i];

		if (strcmp(a, "--png") == 0) {
			png = YES;
		} else if (strcmp(a, "--queue") == 0) {
			own_queue = YES;
		} else if (strcmp(a, "--plain") == 0) {
			plain_texture = YES;
		} else if (strcmp(a, "--no-filters") == 0) {
			filters = NO;
		} else if (strcmp(a, "--no-text") == 0) {
			text = NO;
		} else if (strcmp(a, "--no-caps") == 0) {
			caps = NO;
		} else if (strcmp(a, "--precompiled") == 0) {
			precompiled = YES;
		} else if (strcmp(a, "--dump-air") == 0) {
			dump_air = YES;
		} else if (strncmp(a, "--timeout=", 10) == 0 && atoi(a + 10) > 0) {
			g_timeout = (unsigned)atoi(a + 10);
		} else if (a[0] >= '0' && a[0] <= '9') {
			frames = strtol(a, NULL, 10);
			frames = frames < 1 ? 1 : frames > 100000 ? 100000 : frames;
		} else {
			usage();
			return strcmp(a, "-h") == 0 || strcmp(a, "--help") == 0 ? 0 : 2;
		}
	}
	{
		static const int fatal[] = { SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE };
		struct sigaction sa;

		memset(&sa, 0, sizeof(sa));
		sa.sa_handler = on_fatal;
		sa.sa_flags = SA_RESETHAND;
		for (size_t i = 0; i < sizeof(fatal) / sizeof(fatal[0]); i++) {
			sigaction(fatal[i], &sa, NULL);
		}
		signal(SIGALRM, on_alarm);
	}
	/* CA's switches, read from the environment before its first use (init_debug, x_log_init: both once, lazily) */
	setenv("X_LOG_FILE", "stdout", 0);
	if (!precompiled) {
		setenv("CA_DISABLE_PRECOMPILED_PIPELINES", "1", 0);
	}
	setenv("CA_DISABLE_TILE_SHADERS", "1", 0);
	if (dump_air) {
		mkdir(AIR_DIR, 0755);
		setenv("HAKIOS_AIR_DUMP", AIR_DIR "/", 1);
	}
	printf("probe: ca_metal_probe: %ld frames, %dx%d BGRA8 %s, queue %s, filters %s, text %s\n", frames, W, H,
	    plain_texture ? "plain texture" : "over an IOSurface", own_queue ? "this program's (kCARendererMetalCommandQueue)" :
	    "CA's own", filters ? "yes" : "no", text ? "yes" : "no");
	printf("probe: env: X_LOG_FILE=%s CA_DISABLE_PRECOMPILED_PIPELINES=%s CA_DISABLE_TILE_SHADERS=%s "
	       "CA_ENABLE_MPS_BLURS=%s HAKIOS_AIR_DUMP=%s\n", getenv("X_LOG_FILE") ?: "", getenv("CA_DISABLE_PRECOMPILED_PIPELINES") ?: "(unset)",
	    getenv("CA_DISABLE_TILE_SHADERS") ?: "(unset)", getenv("CA_ENABLE_MPS_BLURS") ?: "(unset)",
	    getenv("HAKIOS_AIR_DUMP") ?: "(unset)");

	@autoreleasepool {
		id<MTLDevice> device;
		id<MTLCommandQueue> queue;
		id<MTLTexture> texture;
		id<MTLBuffer> first, last;
		IOSurfaceRef surface = NULL;
		CARenderer *renderer = nil;
		double t0, render_ms = 0, end_ms = 0, first_ms = 0, setup_ms = 0;
		int passed_direct, passed_flipped, regions_passed = 0;
		BOOL flipped;
		long unwritten, unstable = 0, surface_diff = -1;

		g_srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
		if ((device = get_device()) == nil) {
			return 2;
		}
		printf("probe: driver: -[AliothMetalCommandBuffer commitAndWaitUntilSubmitted] %s; "
		       "-[AliothMetalCommandQueue setSubmissionQueue:] %s\n",
		    own_method("AliothMetalCommandBuffer", "commitAndWaitUntilSubmitted"),
		    own_method("AliothMetalCommandQueue", "setSubmissionQueue:"));
		if (caps) {
			print_caps(device);
		}

		/* the destination, this program's queue, the read-back buffers */
		step("the destination texture", 0);
		MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
		    width:W height:H mipmapped:NO];
		desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
		desc.storageMode = MTLStorageModeShared;
		if (plain_texture) {
			texture = [device newTextureWithDescriptor:desc];
		} else {
			NSDictionary *props = @{
				(__bridge NSString *)kIOSurfaceWidth: @(W),
				(__bridge NSString *)kIOSurfaceHeight: @(H),
				(__bridge NSString *)kIOSurfaceBytesPerElement: @4,
				(__bridge NSString *)kIOSurfaceBytesPerRow: @(BPR),
				(__bridge NSString *)kIOSurfaceAllocSize: @(BPR * H),
				(__bridge NSString *)kIOSurfacePixelFormat: @(0x42475241u),        /* 'BGRA' */
			};

			if ((surface = IOSurfaceCreate((__bridge CFDictionaryRef)props)) == NULL) {
				printf("probe: FAILED: IOSurfaceCreate (%dx%d 'BGRA') gave NULL\n", W, H);
				return 2;
			}
			texture = [device newTextureWithDescriptor:desc iosurface:surface plane:0];
		}
		queue = [device newCommandQueue];
		first = [device newBufferWithLength:BPR * H options:MTLResourceStorageModeShared];
		last = [device newBufferWithLength:BPR * H options:MTLResourceStorageModeShared];
		if (texture == nil || queue == nil || first == nil || last == nil) {
			printf("probe: FAILED: texture %p, queue %p, buffers %p %p\n", (__bridge void *)texture,
			    (__bridge void *)queue, (__bridge void *)first, (__bridge void *)last);
			return 2;
		}
		printf("probe: destination: %s (%s), IOSurface %s\n", object_getClassName(texture),
		    texture.pixelFormat == MTLPixelFormatBGRA8Unorm ? "BGRA8Unorm" : "OTHER FORMAT",
		    surface != NULL ? [NSString stringWithFormat:@"id %u, %zu bytes a row", IOSurfaceGetID(surface),
		    IOSurfaceGetBytesPerRow(surface)].UTF8String : "none");
		step("the magenta clear (this program's render pass)", 0);
		if (!clear_to(queue, texture, 1, 0, 1)) {
			return 2;
		}

		@try {
			NSMutableDictionary *options = [NSMutableDictionary dictionary];

			options[kCARendererColorSpace] = (__bridge id)g_srgb;
			if (own_queue) {
				options[kCARendererMetalCommandQueue] = queue;
			}
			t0 = now_ms();
			step("+[CARenderer rendererWithMTLTexture:options:] (CA::OGL::new_metal_context: QuartzCore's "
			     "default.metallib, its queues, the capability reads)", 0);
			renderer = [CARenderer rendererWithMTLTexture:texture options:options];
			setup_ms = now_ms() - t0;
			if (renderer == nil) {
				printf("probe: FAILED: +[CARenderer rendererWithMTLTexture:options:] gave nil after %.1f ms (CA's "
				       "\"Metal failed to ...\" line, if any, is above)\n", setup_ms);
				return 2;
			}
			printf("probe: +[CARenderer rendererWithMTLTexture:options:]: a renderer in %.1f ms\n", setup_ms);

			step("the layer tree (a CATransaction into the renderer's local CAContext)", 0);
			[CATransaction begin];
			[CATransaction setDisableActions:YES];
			renderer.layer = build_tree(filters, text);
			renderer.bounds = CGRectMake(0, 0, W, H);
			[CATransaction commit];
			[CATransaction flush];
			make_checks(filters, text);

			t0 = now_ms();
			draw_frame(renderer, 1, &render_ms, &end_ms);
			first_ms = now_ms() - t0;
			printf("probe: frame 1 (cold): %.1f ms -- render %.1f ms, endFrame %.1f ms%s\n", first_ms, render_ms,
			    end_ms, [renderer respondsToSelector:@selector(hasMissingContent)] && [renderer hasMissingContent] ?
			    "; CA says it has MISSING CONTENT" : "");
		} @catch (NSException *e) {
			printf("probe: FAILED: exception in step \"%s\": %s: %s\n", g_step, e.name.UTF8String,
			    e.reason.UTF8String ?: "");
			return 2;
		}

		t0 = now_ms();
		step("the read-back of frame 1 (this program's blit, -waitUntilCompleted)", 0);
		if (!read_back(queue, texture, first)) {
			return 2;
		}
		printf("probe: frame 1 read back in %.1f ms (the GPU's drain included)\n", now_ms() - t0);
		if (surface != NULL) {
			step("the IOSurface's CPU view", 0);
			if (IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL) == KERN_SUCCESS) {
				surface_diff = count_different(IOSurfaceGetBaseAddress(surface), IOSurfaceGetBytesPerRow(surface),
				    first.contents, 2);
				IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
			}
			printf("probe: IOSurface memory (what a display would scan out) vs the GPU's read-back: %s\n",
			    surface_diff < 0 ? "NOT READ (IOSurfaceLock failed)" : surface_diff == 0 ? "the same" :
			    [NSString stringWithFormat:@"%ld pixels DIFFER", surface_diff].UTF8String);
		}
		if (png) {
			step("the PNG", 0);
			printf("probe: png: %s %s\n", PNG_PATH, write_png(first.contents, PNG_PATH) ? "written" : "NOT WRITTEN");
		}

		/* frames 2..N, timed */
		if (frames > 1) {
			double *wall = calloc((size_t)frames, sizeof(double));
			double cpu_thread = thread_cpu_ms(), cpu_process = process_cpu_ms(), loop_start = now_ms();
			long n = frames - 1;

			@try {
				for (long i = 2; i <= frames; i++) {
					@autoreleasepool {
						double t = now_ms();

						draw_frame(renderer, i, NULL, NULL);
						wall[i - 2] = now_ms() - t;
					}
				}
			} @catch (NSException *e) {
				printf("probe: FAILED: exception in frame %ld, step \"%s\": %s: %s\n", (long)g_frame, g_step,
				    e.name.UTF8String, e.reason.UTF8String ?: "");
				return 2;
			}
			cpu_thread = thread_cpu_ms() - cpu_thread;
			cpu_process = process_cpu_ms() - cpu_process;
			loop_start = now_ms() - loop_start;
			t0 = now_ms();
			step("the read-back of the last frame", 0);
			if (!read_back(queue, texture, last)) {
				return 2;
			}
			double drain = now_ms() - t0;
			qsort(wall, (size_t)n, sizeof(double), by_value);
			printf("probe: frames 2..%ld: ms a frame (wall, begin..endFrame): median %.2f p90 %.2f min %.2f max %.2f "
			       "mean %.2f (%.0f frames/s back to back)%s\n", frames, wall[n / 2], wall[(n * 9) / 10], wall[0],
			    wall[n - 1], loop_start / (double)n, (double)n * 1000.0 / loop_start,
			    own_queue ? "; --queue: endFrame only commits, the GPU's time is not in it" : "");
			printf("probe: frames 2..%ld: CPU ms a frame: this thread %.2f, the whole process %.2f (CA's queues "
			       "and the driver's threads included); last frame's drain + read-back %.1f ms\n", frames,
			    cpu_thread / (double)n, cpu_process / (double)n, drain);
			unstable = count_different(last.contents, BPR, first.contents, 2);
			printf("probe: last frame vs frame 1: %s\n", unstable == 0 ? "the same" :
			    [NSString stringWithFormat:@"%ld pixels DIFFER", unstable].UTF8String);
			free(wall);
		}
		alarm(0);
		g_step = "the checks";

		/* the checks: the row order with more passes is the one CA drew in */
		passed_direct = evaluate(first.contents, NO, NO, &regions_passed);
		passed_flipped = evaluate(first.contents, YES, NO, &regions_passed);
		flipped = passed_flipped > passed_direct;
		unwritten = count_unwritten(first.contents);
		printf("probe: rows %s (%d vs %d checks pass the other way); pixels CA never wrote (still magenta): %ld\n",
		    flipped ? "bottom-up: CA's y up, the texture's row 0 is the tree's bottom" :
		    "top-down: the texture's row 0 is the tree's top", flipped ? passed_flipped : passed_direct,
		    flipped ? passed_direct : passed_flipped, unwritten);
		evaluate(first.contents, flipped, YES, &regions_passed);

		BOOL ok = regions_passed == nregions && unwritten == 0 && unstable == 0 && surface_diff <= 0;
		printf("ca_metal_probe: %s -- regions %d/%d, unwritten %ld, last frame %s, IOSurface %s, renderer %.0f ms, "
		       "frame 1 %.0f ms\n", ok ? "PASS" : "FAIL", regions_passed, nregions, unwritten,
		    unstable == 0 ? "= frame 1" : "DIFFERS", surface == NULL ? "not used" : surface_diff == 0 ? "= GPU" :
		    "DIFFERS", setup_ms, first_ms);
		status = ok ? 0 : 1;
		if (surface != NULL) {
			CFRelease(surface);
		}
	}
	return status;
}

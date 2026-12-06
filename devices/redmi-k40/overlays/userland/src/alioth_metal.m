/*
 * The device object of a Metal driver for this port, as a real library.
 *
 * (The K40's, plan M1: hackios-xnu-userland a79ff07's userland/src/redwoodmetal.m -- MIT, Copyright (c) 2026 Darwin
 * on redwood contributors, the licence in tools/mesa/metal/LICENSE.hackios-xnu-userland -- under this port's names:
 * the GPU service HakiosGPU, the compiler library libhakios.air, the classes AliothMetal*. Measurements quoted below
 * are a79ff07's, made on its Adreno 635; this one is an Adreno 650.)
 *
 * What Metal demands of a plugin's device class was measured rather than guessed
 * (docs/metal.md section 10): `MTLAddDevice` (0x181a1875c) wants an object that comes back
 * non-nil from -initWithAcceleratorPort:, conforms to MTLDevice and MTLDeviceSPI -- both
 * asserted, both fatal -- and answers -featureProfile, -maxBufferLength and
 * -supportsVertexAmplificationCount:. Four methods. Everything else in the registration
 * path, including the 64-field limits table and the 42 feature queries, _MTLDevice fills
 * in itself once -featureProfile answers.
 *
 * Three decisions in how this is written, each for a measured reason:
 *
 *   - The class is declared in SOURCE, not built with objc_allocateClassPair as the probes
 *     did. That needs the private class symbol at link time, and it is bindable: IOGPU
 *     itself imports `_OBJC_CLASS_$__MTLDevice` together with its metaclass. Only the name
 *     is declared here -- nothing about Apple's 36 ivars or their offsets, which belong to
 *     Metal 306.6.4 and are nowhere written down. Our own ivars are placed by the runtime
 *     after Apple's, which is what the non-fragile ABI is for.
 *   - `<MTLDeviceSPI>` is declared at RUNTIME, with class_addProtocol. The protocol is
 *     private and requires 337 instance methods; writing that declaration out would mean
 *     copying 337 signatures we do not implement, and the only thing the two assertions in
 *     MTLAddDevice read is conformsToProtocol:. One call says the same thing truthfully.
 *     MTLDeviceSPI adopts MTLDevice, so one declaration satisfies both.
 *   - -initWithAcceleratorPort: opens this port's OWN gpu service, `HakiosGPU`, the way
 *     Mesa's shim does (tools/mesa/hakios-drm/hakios.drm.c: IOServiceOpen with type 0,
 *     then msm-shaped requests through IOConnectCallStructMethod). That is the road the
 *     resource layer will take, and it already carries Mesa's own dispatches today. The
 *     IOGPU road was measured shut: IOServiceOpen on our IOAcceleratorES service with
 *     Apple's type 1 answers kIOReturnUnsupported.
 *
 * The first resource is here too. A Metal buffer on this port is a GEM allocation of the
 * kernel's own gpu driver, made and mapped exactly the way Mesa's shim makes and maps one
 * (tools/mesa/hakios-drm/hakios.drm.c): kMsmGemNew (0x42) for the memory, MSM_INFO_GET_IOVA
 * through kMsmGemInfo (0x43) for the address the GPU sees, IOConnectMapMemory64 for the
 * address the processor sees, kDrmGemClose (0x09) to give it back. The kernel makes that
 * memory write-combined, with no cache of this processor between the program and what the
 * GPU reads, which is also why -didModifyRange: has nothing to do.
 *
 * Metal.framework has no `_MTLBuffer` to inherit -- only `_MTLResource`, a thin base over
 * `_MTLObjectWithLabel` -- so the buffer class is ours, as it is in Apple's own drivers
 * (`IOGPUMetalBuffer`, `AGXA11FamilyBuffer`).
 *
 * The compute path is here too, and it is where subsystem (1) finally carries something.
 * Metal hands a driver one function's LLVM module through -[_MTLFunction bitcodeData], and
 * those bytes were checked against our own AIR reader over all eleven functions of
 * AV1SW.metallib -- same lengths, same checksums (docs/metal.md 10.12). The front end that
 * reads them lives in Mesa, so the compiling and the dispatching are asked of
 * /redwood/lib/libhakios.air.dylib through the contract in tools/mesa/air/air_metal.h.
 *
 * That library is loaded with dlopen rather than linked, for a measured reason: the device
 * object must exist even when there is no GPU. The port starts the Adreno only with the
 * boot argument gpu=1, and a device that refuses to be created at all would take Metal's
 * whole discovery down with it; a device that answers its name and its limits and refuses
 * to make a pipeline is the truthful object in that case.
 *
 * Ordering is Metal's, not Gallium's: an encoder RECORDS its dispatches and the command
 * buffer runs them when it is committed. Dispatching as they are encoded would be less
 * code and would quietly reorder work an application committed in a particular order.
 *
 * Depth and stencil are here, and what that amounts to is four things: a texture of a depth
 * pixel format, an MTLDepthStencilState over the private _MTLDepthStencilState (whose SPI
 * has four methods Apple leaves answering NO, overridden here with the truth about the
 * descriptor), the render pass descriptor's depth and stencil attachments, and the
 * depth-range half of -setViewport:, which is the only thing in Metal that moves this
 * driver's quad in z at all.
 *
 * ARGUMENT BUFFERS are here, and what they are here is a RECORDER: Metal's encoder writes
 * 8-byte handles into a buffer and those are an Apple GPU's descriptors, so this driver
 * records (resource, Metal id) against (destination buffer, destination offset) instead
 * and the draw binds every member the pipeline's shaders declare. The buffer's contents
 * are never read, and an argument buffer the application did not fill through an encoder
 * is refused BY NAME (docs/air.md 8.2, and the MTLArgumentEncoder implementation at the
 * end of this file).
 *
 * BUFFER OFFSETS are honoured, which they were not: Metal's own `offset:` is recorded at
 * the encoder and judged at the draw, where the pipeline says whether an index is a
 * stream, a set or a buffer argument. A `constant` one is served at any offset -- the
 * compiler library uploads the block when the GPU cannot fetch from that offset -- and a
 * `device` one the GPU cannot fetch from is refused by name, because the shader may write
 * it and a copy would lose the writes.
 *
 * What is NOT here, and is not pretended: heaps, events, fences and texture views -- the
 * rest of docs/metal.md 10.8. (The K40, 2026-11-09: blit encoders, the viewport rectangle,
 * [[threadgroup(0)]] memory and multisample resolve came off this list.)
 *
 * Every line this file writes carries the PROCESS it was written by
 * (`aliothmetal[progname pid]:`, see rw_print): a driver is a library, four or five
 * Metal clients are alive in one boot of this port, and a refusal nobody can attribute
 * is half a refusal.
 */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>          /* for MTLSize and the public enumerations, nothing private */
#import <objc/message.h>
#include <pthread.h>                /* (the K40's) alioth_gpu, the one lock of the compiler library */
#import <objc/runtime.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <fcntl.h>

#include "alioth_drawable.h"
#include "pvrtc.h"                  /* (the K40's) PVRTC decoded for an Adreno, as the GL library does */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

/* The contract with Mesa's side, copied here rather than included: this file is built by
 * userland/build.sh, which knows nothing of Mesa's tree, and the declarations are few.
 * tools/mesa/air/air_metal.h is the original and explains each call. */
struct rwa_device;
struct rwa_buffer;
struct rwa_texture;
struct rwa_sampler;
struct rwa_query;
struct rwa_compute;
/* (11-21) rwa_texture_write in three (air_metal.h): the map, the copy (no lock needed), the unmap */
struct rwa_texture_upload {
	void *transfer;
	void *map;
	size_t map_stride, map_layer_stride;
	size_t row;
	unsigned format;
	unsigned width, height, depth;
};
struct rwa_compute_info {
	unsigned max_threads_per_group, thread_execution_width, static_shared_bytes;
	unsigned buffers, textures, samplers;
	/* which of those buffer indices are ARGUMENT BUFFERS, one bit each: Metal has one
	 * buffer table and an index in it is either a set or an argument. Appended, so
	 * every field above keeps the offset this file already reads -- and this file and
	 * the library still have to be rebuilt together. */
	unsigned argbuf_mask;
};
struct rwa_texture_shape {
	unsigned pixel_format, type, width, height, depth;
	unsigned array_length, mip_levels, sample_count, usage;
};
struct rwa_sampler_state {
	unsigned address[3];
	unsigned min_filter, mag_filter, mip_filter, compare_function, max_anisotropy;
	unsigned normalized_coordinates;
	float lod_min, lod_max;
};
struct rwa_bindings {
	struct rwa_buffer *const *buffers;
	unsigned buffer_count;
	struct rwa_texture *const *textures;
	unsigned texture_count;
	struct rwa_sampler *const *samplers;
	unsigned sampler_count;
};
/* ARGUMENT BUFFERS. There is no argument buffer to write on this driver: the frontend
 * resolves every member of a set to a binding while translating, and Metal's 8-byte
 * handles are an Apple GPU's descriptors, which a Gallium driver cannot read. So
 * MTLArgumentEncoder RECORDS (resource, Metal id) against (destination buffer,
 * destination offset) and the draw binds what it finds -- air_metal.h carries the whole
 * of why, including why an argument buffer nobody encoded has to be refused by name. */
#define RWA_MAX_ARGBUF_MEMBERS 64
enum rwa_argbuf_kind {
	RWA_ARGBUF_BUFFER = 0,
	RWA_ARGBUF_TEXTURE = 1,
	RWA_ARGBUF_SAMPLER = 2,
};
struct rwa_argbuf_member {
	unsigned id;             /* Metal's [[id(n)]], which the application names */
	unsigned kind;           /* enum rwa_argbuf_kind */
	unsigned index;          /* the flat index the frontend allocated */
	unsigned write;
	char name[48];
};
struct rwa_argbuf_layout {
	unsigned metal_index;    /* the [[buffer(n)]] the set is bound at */
	unsigned encoded_length; /* 8 bytes per member the set declares: Apple's own number */
	unsigned alignment;
	unsigned member_count;
	struct rwa_argbuf_member members[RWA_MAX_ARGBUF_MEMBERS];
};
/* Metal's buffer table for one stage: what is bound at each index AND AT WHAT OFFSET,
 * which `rwa_bindings.buffers` has no room for. One array for both of the things an
 * offset means, because Metal has one -setFragmentBuffer:offset:atIndex: behind both: for
 * an argument buffer it is WHICH ENCODING in that buffer to read, and for a buffer
 * argument it is which block of it the shader's pointer starts at. The library serves a
 * `constant` one at any offset (uploading when the GPU cannot fetch from it) and refuses
 * a `device` one the GPU cannot fetch from, by name -- air_metal.h says why. */
struct rwa_buffer_bind {
	struct rwa_buffer *buffer;   /* what the application bound at this Metal index */
	size_t offset;               /* Metal's own `offset:` */
};
struct rwa_render;
struct rwa_depth_stencil;
/* MTLVertexDescriptor's two arrays, indexed by Metal's own indices: attributes[n] by the
 * shader's [[attribute(n)]] and layouts[k] by the buffer index an attribute names. A
 * format of MTLVertexFormatInvalid (0) is "not configured", which is what a fresh
 * MTLVertexDescriptor holds everywhere, so a zeroed shape carries no layout at all. */
#define RWA_MAX_VERTEX_ATTRIBUTES 31
#define RWA_MAX_VERTEX_BUFFERS    31
struct rwa_vertex_attribute {
	unsigned format, offset, buffer_index;
};
struct rwa_vertex_layout {
	unsigned stride, step_function, step_rate;
};
/* MTLRenderPipelineColorAttachmentDescriptor's blend half, per colour attachment, as
 * Metal's own numbers: the library maps MTLBlendFactor, MTLBlendOperation and
 * MTLColorWriteMask by table and refuses what it cannot serve by name. `write_mask` is
 * MTLColorWriteMask, whose bits run the OTHER WAY from Gallium's colormask (Metal's Red is
 * 1 << 3) -- which is the library's business and not this driver's: this passes the number
 * Metal gave it and reverses nothing. */
struct rwa_color_blend {
	unsigned blending_enabled;
	unsigned rgb_blend_operation, alpha_blend_operation;
	unsigned source_rgb_blend_factor, destination_rgb_blend_factor;
	unsigned source_alpha_blend_factor, destination_alpha_blend_factor;
	unsigned write_mask;
};
struct rwa_render_shape {
	unsigned color_format[8];
	unsigned color_count;
	unsigned depth_format;
	unsigned stencil_format;
	unsigned sample_count;
	struct rwa_vertex_attribute vertex_attribute[RWA_MAX_VERTEX_ATTRIBUTES];
	struct rwa_vertex_layout vertex_layout[RWA_MAX_VERTEX_BUFFERS];
	/* APPENDED, 260 bytes at the END: every field above keeps the offset this driver
	 * already writes. A field inserted in the MIDDLE of a struct shared with the library
	 * has cost this port twice -- a primitive type that arrived as 1871292816, and
	 * struct air_resource growing by eight bytes so that every resource after the first
	 * was read eight bytes early. `color_blend_count` of 0 means this shape carries NO
	 * blend state, which is blending off and all four channels written; a zeroed entry
	 * cannot stand in for that, because MTLColorWriteMaskNone is 0 and Metal's default
	 * writeMask is All. */
	struct rwa_color_blend color_blend[8];
	unsigned color_blend_count;
};
struct rwa_render_info {
	unsigned vertex_buffers, fragment_buffers, fragment_textures, fragment_samplers;
	unsigned generated_vertex_stage;
	unsigned fragment_writes_depth;
	/* what the vertex descriptor became: how many elements were built, the Metal
	 * attribute index of each (in driver_location order, which is the shader's and not
	 * Metal's), how many stream slots a draw must cover and which of them are fetched
	 * from. The mask is what splits Metal's one buffer table at the draw. */
	unsigned vertex_attribute_count;
	unsigned vertex_attribute_index[16];
	unsigned vertex_streams;
	unsigned vertex_stream_mask;
	/* and which buffer indices of each stage are argument buffers. Metal's one table per
	 * stage now holds three things -- a vertex stream, a buffer argument and a set --
	 * and only the shader and the vertex descriptor together say which an index is. */
	unsigned vertex_argbuf_mask;
	unsigned fragment_argbuf_mask;
	/* and what the blend state became: one bit per attachment that ends up blending, and
	 * four bits per attachment of colour write mask in GALLIUM's order (R 0x1 .. A 0x8),
	 * which is MTLColorWriteMask's reversed. Printed rather than trusted: for any mask
	 * but All, None, green|blue and red|alpha these four bits MUST differ from the
	 * writeMask this driver passed, so a log line where they agree is a log line saying
	 * the bits were never reversed. Filled in BY the library, so this struct must not be
	 * shorter than the library's. */
	unsigned blend_enabled_mask;
	unsigned color_write_masks;
};
struct rwa_vertex_stream {
	struct rwa_buffer *buffer;
	size_t offset;
};
struct rwa_stencil_face {
	unsigned compare_function;
	unsigned stencil_fail_operation;
	unsigned depth_fail_operation;
	unsigned depth_stencil_pass_operation;
	unsigned read_mask, write_mask;
};
struct rwa_depth_stencil_state {
	unsigned depth_compare_function;
	unsigned depth_write_enabled;
	struct rwa_stencil_face front, back;
};
struct rwa_draw {
	struct rwa_texture *const *color;
	unsigned color_count;
	const float *clear_color;
	struct rwa_texture *depth;
	const float *clear_depth;
	const unsigned *clear_stencil;
	const struct rwa_depth_stencil *depth_stencil;
	unsigned stencil_reference[2];
	const float *depth_range;
	struct rwa_bindings vertex;
	struct rwa_bindings fragment;
	unsigned primitive;
	unsigned vertex_start, vertex_count;
	/* the indexed forms: -drawIndexedPrimitives: and its instanced ones. Appended, as
	 * air_metal.h says, so that every field above keeps the offset this driver already
	 * reads -- but the library and this file still have to be rebuilt together, and
	 * `vertex_count` is the INDEX count for an indexed draw (there is deliberately no
	 * second count field for the two to disagree in). */
	struct rwa_buffer *index_buffer;
	unsigned index_type;
	size_t index_buffer_offset;
	int base_vertex;
	unsigned instance_count;
	unsigned base_instance;
	/* the vertex streams: -setVertexBuffer:offset:atIndex:, indexed by that index, and
	 * a second array beside `vertex.buffers` because a stream carries an OFFSET and is
	 * checked against the layout rather than against the shader's [[buffer(n)]]. Both
	 * come off the one table Metal has, and the pipeline's vertex_stream_mask says
	 * which index belongs to which side. */
	const struct rwa_vertex_stream *vertex_streams;
	unsigned vertex_stream_count;
	/* Metal's buffer table for each stage: the offsets `vertex.buffers` and
	 * `fragment.buffers` have nowhere to put -- an argument buffer's encoding offset
	 * and a buffer argument's own offset alike. APPENDED rather than put inside
	 * rwa_bindings, which is embedded by value above: a field added there would move
	 * `primitive` and every index field after it, which is how a primitive type once
	 * arrived as 1871292816. */
	const struct rwa_buffer_bind *vertex_buffer_table;
	unsigned vertex_buffer_table_count;
	const struct rwa_buffer_bind *fragment_buffer_table;
	unsigned fragment_buffer_table_count;
	/* (the K40's) MTLViewport's rectangle, { originX, originY, width, height }; NULL is the whole attachment.
	 * Appended, as the tables were. */
	const float *viewport;
	/* (the K40's) the rasterizer state: MTLCullMode, CounterClockwise as 1, MTLScissorRect or NULL, Lines as 1 */
	unsigned cull_mode;
	unsigned front_ccw;
	const unsigned *scissor;
	unsigned fill_lines;
	/* (the K40's) 1: not waited for, the framebuffer kept -- a command buffer's draws batched into one pass */
	unsigned keep_bound;
	/* (the K40's) the blend colour (NULL: zero) and the depth bias { bias, slope, clamp } (NULL: none) */
	const float *blend_color;
	const float *depth_bias;
	/* (the K40's) an indirect draw's arguments for the GPU to read (only when rwa_draw_features() says so) */
	struct rwa_buffer *indirect_buffer;
	size_t indirect_offset;
	/* (the K40's, 11-16) each colour attachment's own clear: 4 floats per attachment and bit i = attachment i
	 * cleared (RWA_DRAW_CLEAR_EACH; NULL: clear_color for all); MTLDepthClipModeClamp as 1 (RWA_DRAW_DEPTH_CLAMP) */
	const float *clear_colors;
	unsigned clear_color_mask;
	unsigned depth_clamp;
	/* (the K40's, 11-16) colour attachments that are the one-sample resolve texture, rendered at tile_samples and
	 * resolved in the GPU's tiles (RWA_DRAW_TILE_RESOLVE) */
	unsigned tile_resolve_mask;
	unsigned tile_samples;
};
/* (the K40's) Metal's pipeline reflection, air_metal.h's rwa_argument (rwa_render_arguments) */
struct rwa_struct_member {
	const char *name;
	const char *type_name;
	unsigned offset, size;
	unsigned is_struct;
};
struct rwa_argument {
	unsigned kind;                    /* MTLArgumentType's own numbers */
	unsigned index;
	unsigned active;
	unsigned access;                  /* MTLArgumentAccess */
	unsigned size, align;
	unsigned array_length;
	unsigned texture_type;
	unsigned type_known;
	unsigned element, element_bits;   /* 1 float, 2 int, 3 uint (enum rwa_element) */
	unsigned is_depth;
	const char *name;
	const char *type_name;
	unsigned member_count;
	const struct rwa_struct_member *members;
};

/*
 * The library's MTLVertexFormat table, checked against Apple's own header HERE, where the
 * SDK is in hand: tools/mesa/air/air_metal.c carries those numbers as literals (it has no
 * Metal headers to read them from), this file is compiled against
 * iPhoneOS16.5.sdk/System/Library/Frameworks/Metal.framework/Headers/MTLVertexDescriptor.h,
 * and a disagreement between the two would be a vertex fetched in the wrong format rather
 * than anything that fails. So it is a build failure of this driver instead.
 *
 * Nothing in this file switches on these names; they are asserted and otherwise the
 * numbers pass through as the application gave them, exactly as MTLPixelFormat does.
 */
_Static_assert((int)MTLVertexFormatInvalid == 0 && (int)MTLVertexFormatUChar2 == 1 &&
		   (int)MTLVertexFormatChar2 == 4 &&
		   (int)MTLVertexFormatUChar2Normalized == 7 &&
		   (int)MTLVertexFormatChar2Normalized == 10,
	       "MTLVertexFormat's 8-bit forms are not where air_metal.c's table has them");
_Static_assert((int)MTLVertexFormatUShort2 == 13 && (int)MTLVertexFormatShort2 == 16 &&
		   (int)MTLVertexFormatUShort2Normalized == 19 &&
		   (int)MTLVertexFormatShort2Normalized == 22 &&
		   (int)MTLVertexFormatHalf2 == 25,
	       "MTLVertexFormat's 16-bit forms are not where air_metal.c's table has them");
_Static_assert((int)MTLVertexFormatFloat == 28 && (int)MTLVertexFormatFloat4 == 31 &&
		   (int)MTLVertexFormatInt == 32 && (int)MTLVertexFormatUInt == 36 &&
		   (int)MTLVertexFormatInt1010102Normalized == 40 &&
		   (int)MTLVertexFormatUInt1010102Normalized == 41 &&
		   (int)MTLVertexFormatUChar4Normalized_BGRA == 42,
	       "MTLVertexFormat's 32-bit forms are not where air_metal.c's table has them");
_Static_assert((int)MTLVertexFormatUChar == 45 && (int)MTLVertexFormatChar == 46 &&
		   (int)MTLVertexFormatUCharNormalized == 47 &&
		   (int)MTLVertexFormatCharNormalized == 48 &&
		   (int)MTLVertexFormatUShort == 49 && (int)MTLVertexFormatShort == 50 &&
		   (int)MTLVertexFormatUShortNormalized == 51 &&
		   (int)MTLVertexFormatShortNormalized == 52 &&
		   (int)MTLVertexFormatHalf == 53,
	       "MTLVertexFormat's one-component forms are not where air_metal.c's table "
	       "has them");
_Static_assert((int)MTLVertexStepFunctionConstant == 0 &&
		   (int)MTLVertexStepFunctionPerVertex == 1 &&
		   (int)MTLVertexStepFunctionPerInstance == 2 &&
		   (int)MTLVertexStepFunctionPerPatch == 3 &&
		   (int)MTLVertexStepFunctionPerPatchControlPoint == 4,
	       "MTLVertexStepFunction is not what air_metal.c's refusals name");

/*
 * THE BLEND ENUMERATIONS, asserted for the same reason and with more riding on it: the
 * compiler library maps all three BY TABLE, and if Apple's numbering were not what those
 * tables assume the result would be a composite with the wrong arithmetic in it rather
 * than anything that fails. MTLBlendFactor and pipe_blendfactor agree on only two of
 * nineteen values, so there is no cast to fall back on and no accident that would be
 * harmless.
 *
 * This is one of the two independent sources for the numbering, and it is the one that
 * can be made into a BUILD FAILURE: the SDK header compiled against here is
 * iPhoneOS16.5.sdk's own MTLRenderPipeline.h, the release this driver runs on.
 *
 * MTLColorWriteMask is the one to look at twice. Its bits run from Alpha at 1 << 0 up to
 * Red at 1 << 3, which is the OPPOSITE ORDER from Gallium's colormask, where red is 0x1.
 * Four of the sixteen masks are palindromes and survive the confusion -- None, All,
 * green|blue and red|alpha -- so a driver that got this backwards would still pass any
 * test built out of "write everything" and "write nothing".
 */
_Static_assert((int)MTLBlendFactorZero == 0 && (int)MTLBlendFactorOne == 1 &&
		   (int)MTLBlendFactorSourceColor == 2 &&
		   (int)MTLBlendFactorOneMinusSourceColor == 3 &&
		   (int)MTLBlendFactorSourceAlpha == 4 &&
		   (int)MTLBlendFactorOneMinusSourceAlpha == 5 &&
		   (int)MTLBlendFactorDestinationColor == 6 &&
		   (int)MTLBlendFactorOneMinusDestinationColor == 7 &&
		   (int)MTLBlendFactorDestinationAlpha == 8 &&
		   (int)MTLBlendFactorOneMinusDestinationAlpha == 9 &&
		   (int)MTLBlendFactorSourceAlphaSaturated == 10,
	       "MTLBlendFactor's served values are not where air_metal.c's table has them");
_Static_assert((int)MTLBlendFactorBlendColor == 11 &&
		   (int)MTLBlendFactorOneMinusBlendColor == 12 &&
		   (int)MTLBlendFactorBlendAlpha == 13 &&
		   (int)MTLBlendFactorOneMinusBlendAlpha == 14 &&
		   (int)MTLBlendFactorSource1Color == 15 &&
		   (int)MTLBlendFactorOneMinusSource1Color == 16 &&
		   (int)MTLBlendFactorSource1Alpha == 17 &&
		   (int)MTLBlendFactorOneMinusSource1Alpha == 18,
	       "MTLBlendFactor's refused values are not where air_metal.c's refusals name "
	       "them, so a refusal would name the wrong factor");
_Static_assert((int)MTLBlendOperationAdd == 0 && (int)MTLBlendOperationSubtract == 1 &&
		   (int)MTLBlendOperationReverseSubtract == 2 &&
		   (int)MTLBlendOperationMin == 3 && (int)MTLBlendOperationMax == 4,
	       "MTLBlendOperation is not the identity air_metal.c's table states it is");
_Static_assert((int)MTLColorWriteMaskNone == 0 && (int)MTLColorWriteMaskAlpha == 1 &&
		   (int)MTLColorWriteMaskBlue == 2 && (int)MTLColorWriteMaskGreen == 4 &&
		   (int)MTLColorWriteMaskRed == 8 && (int)MTLColorWriteMaskAll == 0xf,
	       "MTLColorWriteMask's bits are not the reverse of Gallium's colormask, which "
	       "is what air_metal.c's table is");

/*
 * AND THE SHAPE OF THE TWO STRUCTS THIS FILE TYPES OUT BY HAND, which is the bug this
 * port has paid for twice: a primitive type that arrived as 1871292816, and struct
 * air_resource growing by eight bytes so that every resource after the first was read
 * eight bytes early.
 *
 * The numbers below are the same numbers asserted in tools/mesa/air/air_metal.c against
 * the library's own definitions. Neither file can see the other's structs, so this is
 * not a comparison -- it is two independent statements of one agreement, and an edit to
 * one side alone fails to build on that side. The offsets are asserted as well as the
 * sizes, because the whole discipline here is that a new field goes on the END: a field
 * inserted in the middle keeps the size and moves everything after it, which is exactly
 * the failure that is invisible.
 */
_Static_assert(sizeof(struct rwa_color_blend) == 32 &&
		   sizeof(struct rwa_render_shape) == 1052 &&
		   offsetof(struct rwa_render_shape, vertex_attribute) == 48 &&
		   offsetof(struct rwa_render_shape, vertex_layout) == 420 &&
		   offsetof(struct rwa_render_shape, color_blend) == 792 &&
		   offsetof(struct rwa_render_shape, color_blend_count) == 1048,
	       "struct rwa_render_shape here is not the shape air_metal.c asserts: a field "
	       "was added in the middle, or only one of the two copies was rebuilt");
_Static_assert(sizeof(struct rwa_render_info) == 116 &&
		   offsetof(struct rwa_render_info, vertex_argbuf_mask) == 100 &&
		   offsetof(struct rwa_render_info, blend_enabled_mask) == 108,
	       "struct rwa_render_info here is not the shape air_metal.c asserts, and this "
	       "one the LIBRARY writes into: too short is a buffer overrun");

/*
 * WHOSE SENTENCE THIS IS. Every line this driver writes goes through here, and the reason
 * is an attribution that could not be made: a boot's log held
 *
 *     aliothmetal: fragment buffer 2 at offset 1164: ...
 *     aliothmetal: no drawable: pixel format 500 is not one ...
 *
 * one after the other, and four or five Metal clients were alive in that boot (backboardd,
 * SpringBoard, chronod and this port's own application). The drawable refusal was pinned on
 * backboardd only by reading QuartzCore's own os_log line beside it, which is a guess, and
 * the offset refusals could not be attributed at all. A driver is a library: its lines are
 * written by somebody else's process, and the process is the first thing a reader needs.
 *
 * So the prefix is `aliothmetal[progname pid]:`, built once per process -- getprogname()
 * is the name launchd or the shell gave it, which is what the log's other lines carry too.
 *
 * It flushes, for the reason RW_ONCE below flushes: stdio to a console is block-buffered,
 * the processes that reach these sites are the ones that then abort, and a line written and
 * not flushed dies with the process. One flush per sentence costs nothing next to the draw
 * that provoked it.
 */
static void rw_print(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
/* and the one method this driver installs into Metal's own function class, whose reason
 * is a measurement and is written where it is done (the end of this file) */
static void ensure_function_encoder(void);

/*
 * (The K40: in an application -- the device registered by the application itself, plan M1 step 1 -- stdout goes
 * nowhere; the sentence goes to the console as well, where the kernel's log keeps it, in one write.)
 */
static void
rw_print(const char *fmt, ...)
{
	static char who[96];
	static int console = -2;
	char line[1024];
	int n;
	va_list ap;

	if (who[0] == '\0') {
		snprintf(who, sizeof(who), "aliothmetal[%s %d]", getprogname(), getpid());
	}
	if (console == -2) {
		console = open("/dev/console", O_WRONLY | O_NOCTTY);
	}
	n = snprintf(line, sizeof(line), "%s: ", who);
	va_start(ap, fmt);
	vsnprintf(line + n, sizeof(line) - (size_t)n, fmt, ap);
	va_end(ap);
	fputs(line, stdout);
	fflush(stdout);
	if (console >= 0) {
		(void)write(console, line, strlen(line));
	}
}

static struct {
	void *handle;
	struct rwa_device *(*device_open)(char *, size_t);
	void (*device_close)(struct rwa_device *);
	const char *(*device_name)(struct rwa_device *);
	struct rwa_buffer *(*buffer_create)(struct rwa_device *, size_t, char *, size_t);
	void *(*buffer_map)(struct rwa_buffer *);
	size_t (*buffer_size)(struct rwa_buffer *);
	void (*buffer_destroy)(struct rwa_buffer *);
	struct rwa_compute *(*compute_create)(struct rwa_device *, const void *, size_t,
					      const char *, struct rwa_compute_info *, char *,
					      size_t);
	void (*compute_destroy)(struct rwa_compute *);
	struct rwa_texture *(*texture_create)(struct rwa_device *,
					      const struct rwa_texture_shape *, char *, size_t);
	/* (the K40's, 11-17) a memoryless multisample depth/stencil texture: one sample of memory, its samples in the
	 * tiles (air_metal.h); screen calls only, as texture_create */
	struct rwa_texture *(*texture_create_tile_only)(struct rwa_device *, const struct rwa_texture_shape *, char *,
							size_t);
	int (*texture_write)(struct rwa_texture *, unsigned, unsigned, const unsigned[3],
			     const unsigned[3], const void *, size_t, char *, size_t);
	/* (11-21) the same in three, for the copy outside the lock (boot-arg metal_upload=1); NULL in an older library */
	int (*texture_write_begin)(struct rwa_texture *, unsigned, unsigned, const unsigned[3], const unsigned[3], size_t,
				   struct rwa_texture_upload *, char *, size_t);
	void (*texture_write_copy)(const struct rwa_texture_upload *, const void *);
	void (*texture_write_end)(struct rwa_texture *, struct rwa_texture_upload *);
	int (*texture_read)(struct rwa_texture *, unsigned, unsigned, const unsigned[3],
			    const unsigned[3], void *, size_t, char *, size_t);
	int (*depth_read)(struct rwa_texture *, unsigned, unsigned, const unsigned[3],
			  const unsigned[3], float *, uint8_t *, char *, size_t);
	void (*texture_destroy)(struct rwa_texture *);
	struct rwa_sampler *(*sampler_create)(struct rwa_device *,
					      const struct rwa_sampler_state *, char *, size_t);
	void (*sampler_destroy)(struct rwa_sampler *);
	int (*dispatch)(struct rwa_compute *, const struct rwa_bindings *,
			const unsigned[3], const unsigned[3], char *, size_t);
	int (*dispatch_buffers)(struct rwa_compute *, const struct rwa_bindings *,
				const struct rwa_buffer_bind *, unsigned, const unsigned[3],
				const unsigned[3], char *, size_t);
	/* (the K40's, 11-17) a piece of a grid that does not divide into its threadgroups (air_metal.h) */
	int (*dispatch_base)(struct rwa_compute *, const struct rwa_bindings *, const struct rwa_buffer_bind *,
			     unsigned, const unsigned[3], const unsigned[3], const unsigned[3], char *, size_t);
	int (*compute_grid_split_ok)(const struct rwa_compute *);
	/* (11-17) and with the whole grid, for a kernel that reads its shape (air_metal.h rwa_dispatch_grid) */
	int (*dispatch_grid)(struct rwa_compute *, const struct rwa_bindings *, const struct rwa_buffer_bind *,
			     unsigned, const unsigned[3], const unsigned[3], const unsigned[3], const unsigned[3],
			     const unsigned[3], char *, size_t);
	int (*module_argbufs)(struct rwa_device *, const void *, size_t, const char *,
			      struct rwa_argbuf_layout *, unsigned, unsigned *, char *,
			      size_t);
	int (*argbuf_encode_buffer)(struct rwa_buffer *, size_t, unsigned,
				    struct rwa_buffer *, size_t, char *, size_t);
	int (*argbuf_encode_texture)(struct rwa_buffer *, size_t, unsigned,
				     struct rwa_texture *, char *, size_t);
	int (*argbuf_encode_sampler)(struct rwa_buffer *, size_t, unsigned,
				     struct rwa_sampler *, char *, size_t);
	unsigned (*argbuf_encoded_members)(const struct rwa_buffer *, size_t);
	struct rwa_render *(*render_create)(struct rwa_device *, const void *, size_t,
					    const char *, const void *, size_t, const char *,
					    const struct rwa_render_shape *,
					    struct rwa_render_info *, char *, size_t);
	void (*render_destroy)(struct rwa_render *);
	int (*render_draw)(struct rwa_render *, const struct rwa_draw *, char *, size_t);
	/* (the K40's: a pass that clears and draws nothing, -[AliothMetalRenderEncoder endEncoding]) */
	int (*render_clear)(struct rwa_device *, struct rwa_texture *const *, unsigned, const float *,
			    struct rwa_texture *, const float *, const unsigned *, char *, size_t);
	struct rwa_depth_stencil *(*depth_stencil_create)(struct rwa_device *,
							  const struct rwa_depth_stencil_state *,
							  char *, size_t);
	void (*depth_stencil_destroy)(struct rwa_depth_stencil *);
	int (*finish)(struct rwa_device *, char *, size_t);
	/* (the K40's) a kernel's [[threadgroup(0)]] size for its next dispatch; looked up, not required */
	int (*compute_threadgroup_bytes)(struct rwa_compute *, unsigned, char *, size_t);
	/* (11-18) ... and any [[threadgroup(n)]]'s, n < 8; looked up, not required */
	int (*compute_threadgroup_bytes_at)(struct rwa_compute *, unsigned, unsigned, char *, size_t);
	/* (the K40's) a multisample attachment resolved by the GPU; looked up, not required */
	int (*texture_resolve)(struct rwa_device *, struct rwa_texture *, struct rwa_texture *, char *, size_t);
	/* (the K40's) pipeline reflection, by stage; looked up, not required */
	int (*render_arguments)(struct rwa_render *, unsigned, struct rwa_argument *, unsigned, unsigned *, char *,
	    size_t);
	int (*compute_arguments)(struct rwa_compute *, struct rwa_argument *, unsigned, unsigned *, char *, size_t);
	/* (the K40's) a texture view over the same memory; looked up, not required */
	struct rwa_texture *(*texture_view)(struct rwa_texture *, const struct rwa_texture_shape *, char *, size_t);
	/* (the K40's) the same over a range of levels and slices (air_metal.h rwa_texture_subview) */
	struct rwa_texture *(*texture_subview)(struct rwa_texture *, const struct rwa_texture_shape *, unsigned,
	    unsigned, unsigned, unsigned, char *, size_t);
	/* (the K40's) -generateMipmapsForTexture: by the GPU (air_metal.h rwa_texture_mipmaps) */
	int (*texture_mipmaps)(struct rwa_texture *, char *, size_t);
	/* (the K40's) what rwa_render_draw takes beyond its first shape: bit 0, GPU-read indirect arguments */
	unsigned (*draw_features)(void);
	/* (the K40's) a blit encoder's buffer copy and fill, by the GPU (air_metal.h rwa_buffer_copy) */
	int (*buffer_copy)(struct rwa_buffer *, size_t, struct rwa_buffer *, size_t, size_t, char *, size_t);
	int (*buffer_fill)(struct rwa_buffer *, size_t, size_t, unsigned char, char *, size_t);
	int (*texture_copy)(struct rwa_texture *, unsigned, unsigned, const unsigned[3], struct rwa_texture *, unsigned,
	    unsigned, const unsigned[3], const unsigned[3], char *, size_t);
	int (*buffer_wait)(struct rwa_buffer *, unsigned, char *, size_t);
	/* (the K40's) rwa_finish in two halves: the wait off the encoding thread (AliothMetalCommandBuffer
	 * -aliothDeliverHandlers); looked up, not required */
	void *(*flush)(struct rwa_device *, unsigned);
	int (*fence_wait)(struct rwa_device *, void *, char *, size_t);
	/* (the K40's) what sampling a texture reads, channel by channel (air_metal.h rwa_texture_swizzle) */
	int (*texture_swizzle)(struct rwa_texture *, const unsigned char *, char *, size_t);
	/* (the K40's, 11-16) an attachment's contents let go: a pass's DontCare store (air_metal.h rwa_texture_discard) */
	int (*texture_discard)(struct rwa_device *, struct rwa_texture *, char *, size_t);
	/* (the K40's, 11-16) occlusion queries for Metal's visibility results (air_metal.h rwa_query_*) */
	struct rwa_query *(*query_begin)(struct rwa_device *, unsigned, char *, size_t);
	int (*query_end)(struct rwa_query *, char *, size_t);
	int (*query_result)(struct rwa_query *, unsigned, uint64_t *, char *, size_t);
	void (*query_destroy)(struct rwa_query *);
} mesa;

/* (the K40's) rwa_draw_features() bits, as air_metal.h has them */
#define RWA_DRAW_INDIRECT       1u
#define RWA_DRAW_CLEAR_EACH     2u      /* (11-16) rwa_draw.clear_colors / clear_color_mask */
#define RWA_DRAW_DEPTH_CLAMP    4u      /* (11-16) rwa_draw.depth_clamp */
#define RWA_DRAW_TILE_RESOLVE   8u      /* (11-16) rwa_draw.tile_resolve_mask / tile_samples */

/*
 * (the K40's) ONE LOCK FOR THE COMPILER LIBRARY. Its device is one Gallium pipe_context, which is not thread-safe,
 * and since a command buffer's completed handlers wait for the GPU on a queue of their own (-aliothDeliverHandlers),
 * a handler -- or the last release of a resource it held -- can call in while another thread commits. So every call
 * that touches the context goes through a wrapper that holds this lock for the call (recursive: a handler run
 * inline may call back in). Not wrapped: what reads only (buffer_map and _size, the arguments of reflection), the
 * translation of module_argbufs, and fence_wait, whose whole point is to wait without it.
 */
static pthread_mutex_t alioth_gpu = PTHREAD_RECURSIVE_MUTEX_INITIALIZER;

/* (the K40's, 11-16) Mesa's shader disk cache for this process: in its own Library/Caches (an application's
 * container; a daemon's home), 64 MB at most, unless the process or boot-arg mesa_cache=0 says otherwise */
static void
alioth_shader_cache_env(void)
{
	char args[1024] = "", dir[1024];
	size_t len = sizeof(args) - 1;
	const char *home = getenv("HOME");

	if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0 && strstr(args, "mesa_cache=0") != NULL) {
		setenv("MESA_SHADER_CACHE_DISABLE", "true", 1);
		return;
	}
	if (getenv("MESA_SHADER_CACHE_DIR") == NULL && home != NULL && home[0] != 0) {
		snprintf(dir, sizeof(dir), "%s/Library/Caches/hakios-mesa", home);
		setenv("MESA_SHADER_CACHE_DIR", dir, 0);
	}
	setenv("MESA_SHADER_CACHE_MAX_SIZE", "64M", 0);
}

/* (the K40's, 11-16) the lock as the library's rwa_device_set_lock takes it: one level of the hold let go and taken */
static void alioth_lock_held(const char *what);
static void alioth_lock_letting_go(void);
static __thread const char *alioth_lock_name;   /* (the call this thread holds the lock for: alioth_lock_held) */
static void alioth_gpu_take(void *unused) { (void)unused; pthread_mutex_lock(&alioth_gpu); alioth_lock_held(alioth_lock_name); }
static void alioth_gpu_give(void *unused) { (void)unused; alioth_lock_letting_go(); pthread_mutex_unlock(&alioth_gpu); }

/*
 * (the K40's) metal_stats=1 (a boot-arg): where command buffers' time goes, one line every 2 s while they are
 * committed -- made to -commit (encode: the application's own work and its encoders'), -commit's recorded work (run)
 * and the library's draw calls inside it, the flush, the GPU (flush to its fence), waits for the GPU inside -commit
 * (finish: blits, signals, indirect draws) and in -waitUntilCompleted, the library's lock when another thread held
 * it, and CAMetalLayer's -nextDrawable. Off, it costs one test where it would measure.
 */
#include <mach/mach_time.h>
#include <os/lock.h>

enum { ST_ENCODE, ST_RUN, ST_DRAW, ST_FLUSH, ST_GPU, ST_FINISH, ST_WAIT, ST_LOCK, ST_DRAWABLE, ST_SIGNAL, ST_BLIT,
	ST_BLIT_GPU, ST_PIPELINE, ST_N };
static bool alioth_stats_on;
/* (the K40's, 11-16) and the longest of each in the window: a pipeline made, or a first draw compiling its shader
 * variant, mid-animation is one long stall, not a higher average */
static uint64_t alioth_stats_t[ST_N], alioth_stats_n[ST_N], alioth_stats_max[ST_N], alioth_stats_buffers,
	alioth_stats_since;
static uint64_t alioth_blit_kinds[8];   /* the processor's blits by AliothMetalBlit kind (fill, b2b, b2t, t2b, t2t, mips) */
/* (the K40's, 11-17) the window's longest hold of the library's lock, and by which call (alioth_lock_letting_go) */
static uint64_t alioth_lock_hold_max;
static const char *alioth_lock_hold_what;
/* (the K40's, 11-17) the device whose render pipelines' times the window says (rwa_device_pipeline_times) */
static struct rwa_device *alioth_stats_device;
static void (*alioth_pipeline_times)(struct rwa_device *, uint64_t[4]);
static void (*alioth_pipeline_modules)(struct rwa_device *, uint64_t[3]);
static void (*alioth_translation_times)(uint64_t[4]);
static void (*alioth_translation_disk)(uint64_t[3]);    /* (11-18) rwa_translation_disk */
/* (the K40's, 11-16) render passes in the window: all, multisample, resolved in the tiles, resolved by a blit */
static uint64_t alioth_pass_counts[4];
/* (the K40's, 11-16) memoryless textures made without memory, and of them given memory at a first real use (counted
 * whatever metal_stats says; said in its window line) */
static uint64_t alioth_memoryless_counts[2];
/* (the K40's, 11-17) works in the window: taken from the pool, made fresh because it was empty (+[AliothMetalWork
 * allocWithZone:]) -- the run thread keeps more buffers in flight, so more works alive at once */
static uint64_t alioth_work_counts[2];

/* (the K40's, 11-16) boot-arg metal_lazy_memoryless=0: memoryless textures get their memory when made, as before */
static BOOL
alioth_lazy_memoryless(void)
{
	static dispatch_once_t once;
	static BOOL lazy = YES;

	dispatch_once(&once, ^{
		char args[1024] = "";
		size_t len = sizeof(args) - 1;

		lazy = !(sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0 &&
		    strstr(args, "metal_lazy_memoryless=0") != NULL);
	});
	return lazy;
}

static BOOL
alioth_swizzle_is_identity(MTLTextureSwizzleChannels s)
{
	return s.red == MTLTextureSwizzleRed && s.green == MTLTextureSwizzleGreen && s.blue == MTLTextureSwizzleBlue &&
	    s.alpha == MTLTextureSwizzleAlpha;
}
static mach_timebase_info_data_t alioth_timebase;
static id (*alioth_next_drawable_imp)(id, SEL);

static void
alioth_stat(unsigned which, uint64_t since)
{
	if (alioth_stats_on) {
		uint64_t took = mach_absolute_time() - since;
		uint64_t was = __atomic_load_n(&alioth_stats_max[which], __ATOMIC_RELAXED);

		__atomic_fetch_add(&alioth_stats_t[which], took, __ATOMIC_RELAXED);
		__atomic_fetch_add(&alioth_stats_n[which], 1, __ATOMIC_RELAXED);
		while (took > was && !__atomic_compare_exchange_n(&alioth_stats_max[which], &was, took, false,
		    __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
		}
	}
}

static double
alioth_ms(uint64_t ticks)
{
	return (double)ticks * alioth_timebase.numer / alioth_timebase.denom / 1e6;
}

/* (the K40's) a mach time as the seconds Metal's GPUStartTime and kin are in (CACurrentMediaTime's); 0 for never */
static CFTimeInterval
alioth_host_seconds(uint64_t t)
{
	static mach_timebase_info_data_t tb;

	if (tb.denom == 0) {
		mach_timebase_info(&tb);
	}
	return t == 0 ? 0.0 : (double)t * tb.numer / tb.denom / 1e9;
}

/* each total over its count, in ms (0 for none) */
static double
alioth_stat_avg(const uint64_t *t, const uint64_t *n, unsigned which)
{
	return n[which] != 0 ? alioth_ms(t[which]) / (double)n[which] : 0.0;
}

/* at each -commit: the window's line once 2 s have passed (whichever thread sees it first prints it) */
static void
alioth_stats_commit(void)
{
	uint64_t now = mach_absolute_time(), since = __atomic_load_n(&alioth_stats_since, __ATOMIC_RELAXED);
	uint64_t t[ST_N], n[ST_N], longest[ST_N], buffers;

	if (!alioth_stats_on) {
		return;
	}
	__atomic_fetch_add(&alioth_stats_buffers, 1, __ATOMIC_RELAXED);
	if (since == 0) {
		(void)__atomic_compare_exchange_n(&alioth_stats_since, &since, now, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
		return;
	}
	if (alioth_ms(now - since) < 2000.0 ||
	    !__atomic_compare_exchange_n(&alioth_stats_since, &since, now, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
		return;
	}
	buffers = __atomic_exchange_n(&alioth_stats_buffers, 0, __ATOMIC_RELAXED);
	for (unsigned i = 0; i < ST_N; i++) {
		t[i] = __atomic_exchange_n(&alioth_stats_t[i], 0, __ATOMIC_RELAXED);
		n[i] = __atomic_exchange_n(&alioth_stats_n[i], 0, __ATOMIC_RELAXED);
		longest[i] = __atomic_exchange_n(&alioth_stats_max[i], 0, __ATOMIC_RELAXED);
	}
	if (n[ST_PIPELINE] != 0) {
		/* (11-17: the library's lock is no longer held while it translates and compiles, rwa_device_set_lock) */
		rw_print("stats: %llu pipelines made, %.2f ms each, %.1f ms in all, the longest %.2f ms; the longest draw "
		         "%.2f ms, the longest wait for the lock %.2f ms\n",
		         (unsigned long long)n[ST_PIPELINE], alioth_stat_avg(t, n, ST_PIPELINE), alioth_ms(t[ST_PIPELINE]),
		         alioth_ms(longest[ST_PIPELINE]), alioth_ms(longest[ST_DRAW]), alioth_ms(longest[ST_LOCK]));
	}
	/* (11-17) where making render pipelines went: AIR -> NIR, the two stages, the rest (a NIR cache, if worth it) */
	if (alioth_pipeline_times != NULL && alioth_stats_device != NULL) {
		uint64_t pt[4];

		alioth_pipeline_times(alioth_stats_device, pt);
		if (pt[0] != 0) {
			uint64_t mods[3] = { 0 };

			if (alioth_pipeline_modules != NULL) {
				alioth_pipeline_modules(alioth_stats_device, mods);
			}
			rw_print("stats: %llu render pipelines, a pipeline: %.2f ms translating its AIR, %.2f ms making its two "
			         "stages, %.2f ms the rest; so far %llu pipelines of %llu distinct vertex and %llu distinct "
			         "fragment modules\n", (unsigned long long)pt[0], pt[1] / 1e6 / pt[0], pt[2] / 1e6 / pt[0],
			         pt[3] / 1e6 / pt[0], (unsigned long long)mods[0], (unsigned long long)mods[1],
			         (unsigned long long)mods[2]);
		}
		/* (11-17) and the frontend's own split of each translation: reading, the body, the rest */
		uint64_t tt[4] = { 0 };

		if (alioth_translation_times != NULL) {
			alioth_translation_times(tt);
		}
		if (tt[0] != 0) {
			rw_print("stats: %llu translations, one: %.3f ms reading the module, %.3f ms translating its body, %.3f ms "
			         "structurizing and the rest\n", (unsigned long long)tt[0], tt[1] / 1e6 / tt[0], tt[2] / 1e6 / tt[0],
			         tt[3] / 1e6 / tt[0]);
		}
		/* (11-18) and the translation cache on disk: found there (and how long taking one out took) or not */
		uint64_t td[3] = { 0 };

		if (alioth_translation_disk != NULL) {
			alioth_translation_disk(td);
		}
		if (td[0] + td[1] != 0) {
			rw_print("stats: translations on disk: %llu found, %.3f ms taking one out; %llu not found (translated and "
			         "put there)\n", (unsigned long long)td[0], td[0] ? td[2] / 1e6 / td[0] : 0.0,
			         (unsigned long long)td[1]);
		}
	}
	/* (11-17) who held the lock longest in the window, when that was 2 ms or more */
	const char *hold_what = alioth_lock_hold_what;
	uint64_t hold = __atomic_exchange_n(&alioth_lock_hold_max, 0, __ATOMIC_RELAXED);

	if (alioth_ms(hold) >= 2.0) {
		rw_print("stats: the library's lock held longest %.2f ms, for %s\n", alioth_ms(hold),
		         hold_what != NULL ? hold_what : "?");
	}
	uint64_t kinds[8];

	for (unsigned i = 0; i < 8; i++) {
		kinds[i] = __atomic_exchange_n(&alioth_blit_kinds[i], 0, __ATOMIC_RELAXED);
	}
	uint64_t passes[4];

	for (unsigned i = 0; i < 4; i++) {
		passes[i] = __atomic_exchange_n(&alioth_pass_counts[i], 0, __ATOMIC_RELAXED);
	}
	if (passes[0] != 0) {
		rw_print("stats: %llu render passes, %llu of them multisample: %llu resolved in the tiles, %llu by a blit; "
		         "memoryless textures so far %llu, %llu of them given memory at a first use\n",
		         (unsigned long long)passes[0], (unsigned long long)passes[1], (unsigned long long)passes[2],
		         (unsigned long long)passes[3], (unsigned long long)alioth_memoryless_counts[0],
		         (unsigned long long)alioth_memoryless_counts[1]);
	}
	uint64_t reused = __atomic_exchange_n(&alioth_work_counts[0], 0, __ATOMIC_RELAXED);
	uint64_t fresh = __atomic_exchange_n(&alioth_work_counts[1], 0, __ATOMIC_RELAXED);

	if (reused + fresh != 0) {
		rw_print("stats: works: %llu from the pool, %llu made fresh (it was empty)\n", (unsigned long long)reused,
		    (unsigned long long)fresh);
	}
	if (n[ST_BLIT] != 0) {
		rw_print("stats: the processor's blits: %llu fill, %llu buffer to buffer, %llu buffer to texture, %llu texture "
		         "to buffer, %llu texture to texture, %llu mipmaps\n", (unsigned long long)kinds[0],
		         (unsigned long long)kinds[1], (unsigned long long)kinds[2], (unsigned long long)kinds[3],
		         (unsigned long long)kinds[4], (unsigned long long)kinds[5]);
	}
	rw_print("stats: %.1f s, %llu buffers (%.0f/s); a buffer: encode %.2f ms, run %.2f ms (%.1f draws, %.2f ms of "
	         "them in the library), flush %.2f ms, GPU %.2f ms after it (%llu fenced); finish %llu x %.2f ms (%llu "
	         "blits by the processor, %llu by the GPU without a wait, %llu signals set after the fence), "
	         "waitUntilCompleted %llu x %.2f ms, lock held elsewhere %llu x %.2f ms, nextDrawable %llu x %.2f ms\n",
	         alioth_ms(now - since) / 1000.0, (unsigned long long)buffers,
	         (double)buffers * 1000.0 / alioth_ms(now - since), alioth_stat_avg(t, n, ST_ENCODE),
	         alioth_stat_avg(t, n, ST_RUN), buffers != 0 ? (double)n[ST_DRAW] / (double)buffers : 0.0,
	         buffers != 0 ? alioth_ms(t[ST_DRAW]) / (double)buffers : 0.0, alioth_stat_avg(t, n, ST_FLUSH),
	         alioth_stat_avg(t, n, ST_GPU), (unsigned long long)n[ST_GPU], (unsigned long long)n[ST_FINISH],
	         alioth_stat_avg(t, n, ST_FINISH), (unsigned long long)n[ST_BLIT], (unsigned long long)n[ST_BLIT_GPU],
	         (unsigned long long)n[ST_SIGNAL],
	         (unsigned long long)n[ST_WAIT], alioth_stat_avg(t, n, ST_WAIT),
	         (unsigned long long)n[ST_LOCK], alioth_stat_avg(t, n, ST_LOCK), (unsigned long long)n[ST_DRAWABLE],
	         alioth_stat_avg(t, n, ST_DRAWABLE));
}

/*
 * (the K40's, 11-16) metal_stats=1: a render pass counted for the window's line, and the first 24 different SHAPES of
 * pass a process makes said once each -- each attachment's pixel format (MTLPixelFormat's number), sample count, load
 * and store action (Metal's numbers), resolve and whether it is done in the tiles; the depth/stencil; a visibility
 * buffer. What an engine's passes ask of the GPU's tile memory, read off the log.
 */
static void
alioth_pass_census(MTLRenderPassDescriptor *descriptor, unsigned tileMask)
{
	static uint32_t seen[24];
	static unsigned seen_count;
	static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
	char line[600];
	size_t used = 0;
	BOOL multisample = NO, blit = NO;

	if (!alioth_stats_on) {
		return;
	}
	for (unsigned i = 0; i < 8; i++) {
		MTLRenderPassColorAttachmentDescriptor *a = [[descriptor colorAttachments] objectAtIndexedSubscript:i];
		id t = [a texture];

		if (t == nil || used >= sizeof(line) - 120) {
			continue;
		}
		multisample |= [t sampleCount] > 1;
		blit |= [a resolveTexture] != nil && !(tileMask & (1u << i)) && [t sampleCount] > 1;
		used += (size_t)snprintf(line + used, sizeof(line) - used, "colour %u: %lu x%lu load %lu store %lu%s%s; ", i,
		    (unsigned long)[t pixelFormat], (unsigned long)[t sampleCount], (unsigned long)[a loadAction],
		    (unsigned long)[a storeAction], [a resolveTexture] != nil ? " -> resolve" : "",
		    [a resolveTexture] == nil ? "" : tileMask & (1u << i) ? " in the tiles" : " by a blit");
	}
	id z = [[descriptor depthAttachment] texture], s = [[descriptor stencilAttachment] texture];

	if ((z != nil || s != nil) && used < sizeof(line) - 120) {
		id zs = z != nil ? z : s;

		multisample |= [zs sampleCount] > 1;
		used += (size_t)snprintf(line + used, sizeof(line) - used, "depth/stencil: %lu x%lu, depth load %lu store %lu, "
		    "stencil load %lu store %lu; ", (unsigned long)[zs pixelFormat], (unsigned long)[zs sampleCount],
		    (unsigned long)(z != nil ? [[descriptor depthAttachment] loadAction] : 0),
		    (unsigned long)(z != nil ? [[descriptor depthAttachment] storeAction] : 0),
		    (unsigned long)(s != nil ? [[descriptor stencilAttachment] loadAction] : 0),
		    (unsigned long)(s != nil ? [[descriptor stencilAttachment] storeAction] : 0));
	}
	if ([descriptor visibilityResultBuffer] != nil && used < sizeof(line) - 40) {
		used += (size_t)snprintf(line + used, sizeof(line) - used, "visibility buffer; ");
	}
	__atomic_fetch_add(&alioth_pass_counts[0], 1, __ATOMIC_RELAXED);
	if (multisample) {
		__atomic_fetch_add(&alioth_pass_counts[1], 1, __ATOMIC_RELAXED);
	}
	if (tileMask != 0) {
		__atomic_fetch_add(&alioth_pass_counts[2], 1, __ATOMIC_RELAXED);
	}
	if (blit) {
		__atomic_fetch_add(&alioth_pass_counts[3], 1, __ATOMIC_RELAXED);
	}
	/* (FNV-1a of the line: the same shape said once) */
	uint32_t h = 2166136261u;
	BOOL fresh = YES;

	for (size_t i = 0; i < used; i++) {
		h = (h ^ (uint8_t)line[i]) * 16777619u;
	}
	os_unfair_lock_lock(&lock);
	for (unsigned i = 0; i < seen_count && fresh; i++) {
		fresh = seen[i] != h;
	}
	if (fresh && seen_count < 24) {
		seen[seen_count++] = h;
	} else {
		fresh = NO;
	}
	os_unfair_lock_unlock(&lock);
	if (fresh) {
		rw_print("pass shape: %s(MTLPixelFormat / sample count / MTLLoadAction / MTLStoreAction numbers)\n", line);
	}
}

static id
alioth_next_drawable(id layer, SEL selector)
{
	uint64_t t0 = mach_absolute_time();
	id drawable = alioth_next_drawable_imp(layer, selector);

	alioth_stat(ST_DRAWABLE, t0);
	return drawable;
}

/* once, when the device is made: the boot-arg read, and -nextDrawable timed when it is on */
static void
alioth_stats_setup(void)
{
	static dispatch_once_t once;

	dispatch_once(&once, ^{
		char args[1024] = "";
		size_t len = sizeof(args) - 1;
		Class layer;
		Method m;

		if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) != 0 || strstr(args, "metal_stats=1") == NULL) {
			return;
		}
		mach_timebase_info(&alioth_timebase);
		layer = objc_getClass("CAMetalLayer");
		m = layer != Nil ? class_getInstanceMethod(layer, sel_registerName("nextDrawable")) : NULL;
		if (m != NULL) {
			alioth_next_drawable_imp = (id (*)(id, SEL))method_setImplementation(m, (IMP)alioth_next_drawable);
		}
		alioth_stats_on = true;
		rw_print("metal_stats=1: where command buffers' time goes, a line every 2 s (-nextDrawable %s)\n",
		         m != NULL ? "timed too" : "not found, not timed");
	});
}

/*
 * (the K40's) MTLSharedEventListener on this port. +alloc hands out an MTLSharedEventListenerInternal, whose
 * -initWithDispatchQueue: and -init make an IOKit notification port, give it the queue, and then register the pair with
 * a call that fails here -- and answer nil (20F66: 0x181b19ec0, the branch at +140; -init at +136). An engine that waits
 * on a shared event through a listener then has nil, and this driver's events took a nil listener as an exception
 * (System Check's metal.event). Those events never use that port -- they put the block on the listener's queue
 * themselves (-[AliothMetalEvent notifyListener:atValue:block:]) -- so in a process this driver is loaded in, the two
 * initialisers are replaced by ones that do the same less the registration: the port made and given the queue, both
 * kept in the ivars Apple's own -dealloc lets go of.
 */
static Method
alioth_own_method(Class cls, SEL selector)
{
	unsigned count = 0;
	Method *methods = class_copyMethodList(cls, &count), found = NULL;

	for (unsigned i = 0; i < count && found == NULL; i++) {
		if (method_getName(methods[i]) == selector) {
			found = methods[i];
		}
	}
	free(methods);
	return found;
}

static id
alioth_listener_init_queue(id self, SEL selector, dispatch_queue_t queue)
{
	Class internal = objc_getClass("MTLSharedEventListenerInternal");
	Ivar queue_ivar = class_getInstanceVariable(internal, "_dispatchQueue");
	Ivar port_ivar = class_getInstanceVariable(internal, "_notificationPort");
	struct objc_super above = { self, class_getSuperclass(internal) };
	IONotificationPortRef port;

	(void)selector;
	self = ((id (*)(struct objc_super *, SEL))objc_msgSendSuper)(&above, sel_registerName("init"));
	if (self == nil) {
		return nil;
	}
	if (queue == NULL || (port = IONotificationPortCreate(MACH_PORT_NULL)) == NULL) {
		[self release];
		return nil;
	}
	*(IONotificationPortRef *)((char *)self + ivar_getOffset(port_ivar)) = port;
	*(dispatch_queue_t *)((char *)self + ivar_getOffset(queue_ivar)) = (dispatch_queue_t)[(id)queue retain];
	IONotificationPortSetDispatchQueue(port, queue);
	return self;
}

static id
alioth_listener_init(id self, SEL selector)
{
	dispatch_queue_t queue = dispatch_queue_create("MTLSharedEventListener", NULL);
	id made = alioth_listener_init_queue(self, selector, queue);

	[(id)queue release];
	return made;
}

static void
alioth_listener_fix(void)
{
	static dispatch_once_t once;

	dispatch_once(&once, ^{
		Class internal = objc_getClass("MTLSharedEventListenerInternal");
		Method with_queue = internal != Nil ? alioth_own_method(internal, sel_registerName("initWithDispatchQueue:")) :
		    NULL;
		Method plain = internal != Nil ? alioth_own_method(internal, sel_registerName("init")) : NULL;

		if (with_queue == NULL || plain == NULL || class_getInstanceVariable(internal, "_dispatchQueue") == NULL ||
		    class_getInstanceVariable(internal, "_notificationPort") == NULL) {
			rw_print("MTLSharedEventListenerInternal is not as 20F66 has it: its initialisers are left as they "
			         "are, and answer nil here\n");
			return;
		}
		method_setImplementation(with_queue, (IMP)alioth_listener_init_queue);
		method_setImplementation(plain, (IMP)alioth_listener_init);
	});
}

/* the library's lock; a wait for it, when another thread holds it, is counted (metal_stats=1) */
static void
alioth_gpu_lock(void)
{
	if (pthread_mutex_trylock(&alioth_gpu) != 0) {
		uint64_t t0 = mach_absolute_time();

		pthread_mutex_lock(&alioth_gpu);
		alioth_stat(ST_LOCK, t0);
	}
}

/*
 * (the K40's, 11-17) metal_stats=1: the window's longest hold of the lock and the call that held it. Round b44: with a
 * pipeline's stages made unlocked (5acb84a) a commit still waited 46-60 ms for the lock while Flutter made its
 * pipelines -- something else holds it that long. The depth is this thread's (the lock is recursive, and the library
 * lets go of one level while it translates: alioth_gpu_give / _take); the rest is written only by the holder.
 */
static __thread unsigned alioth_lock_depth;
static uint64_t alioth_lock_since;

static void
alioth_lock_held(const char *what)
{
	if (alioth_lock_depth++ == 0) {
		alioth_lock_name = what;
		alioth_lock_since = alioth_stats_on ? mach_absolute_time() : 0;
	}
}

static void
alioth_lock_letting_go(void)
{
	if (alioth_lock_depth != 0 && --alioth_lock_depth == 0 && alioth_lock_since != 0) {
		uint64_t held = mach_absolute_time() - alioth_lock_since;

		if (held > __atomic_load_n(&alioth_lock_hold_max, __ATOMIC_RELAXED)) {
			alioth_lock_hold_what = alioth_lock_name;
			__atomic_store_n(&alioth_lock_hold_max, held, __ATOMIC_RELAXED);
		}
		alioth_lock_since = 0;
	}
}

#define GPU_LOCKED(ret, name, params, args) \
	static ret (*unlocked_##name) params; \
	static ret locked_##name params \
	{ \
		alioth_gpu_lock(); \
		alioth_lock_held(#name); \
		ret gpu_locked_result = unlocked_##name args; \
		alioth_lock_letting_go(); \
		pthread_mutex_unlock(&alioth_gpu); \
		return gpu_locked_result; \
	}
#define GPU_LOCKED_VOID(name, params, args) \
	static void (*unlocked_##name) params; \
	static void locked_##name params \
	{ \
		alioth_gpu_lock(); \
		alioth_lock_held(#name); \
		unlocked_##name args; \
		alioth_lock_letting_go(); \
		pthread_mutex_unlock(&alioth_gpu); \
	}
#define GPU_LOCK_WRAP(name) \
	do { \
		if (mesa.name != NULL) { \
			unlocked_##name = mesa.name; \
			mesa.name = locked_##name; \
		} \
	} while (0)

GPU_LOCKED(struct rwa_device *, device_open, (char *w, size_t ws), (w, ws))
GPU_LOCKED_VOID(device_close, (struct rwa_device *d), (d))
GPU_LOCKED(struct rwa_buffer *, buffer_create, (struct rwa_device *d, size_t n, char *w, size_t ws), (d, n, w, ws))
GPU_LOCKED_VOID(buffer_destroy, (struct rwa_buffer *b), (b))
GPU_LOCKED(struct rwa_compute *, compute_create, (struct rwa_device *d, const void *bc, size_t n, const char *e,
    struct rwa_compute_info *i, char *w, size_t ws), (d, bc, n, e, i, w, ws))
GPU_LOCKED_VOID(compute_destroy, (struct rwa_compute *c), (c))
/*
 * (11-21, WEEK-1121 E3) texture_write -- -replaceRegion: -- held the lock 6-17 ms at Flutter's launches (metal_stats
 * "held longest", rounds b108/b112): the bytes copied into the texture with every other thread's GPU work waiting.
 * Boot-arg metal_upload=1: the library's three steps instead (texture_write_begin maps, under the lock; the copy with
 * the lock let go; texture_write_end unmaps, under the lock -- Mesa's texture_subdata is these three with the same
 * flags). Only at the lock's outermost level (a nested call keeps the old way: the lock is recursive and would not be
 * let go anyway), and only with a library that has the three. Without the boot-arg: the old way, all under the lock.
 */
static bool metal_upload_split;         /* boot-arg metal_upload=1, read where the library is loaded */
static int (*unlocked_texture_write)(struct rwa_texture *t, unsigned l, unsigned s, const unsigned o[3],
    const unsigned z[3], const void *b, size_t st, char *w, size_t ws);

static int
locked_texture_write(struct rwa_texture *t, unsigned l, unsigned s, const unsigned o[3], const unsigned z[3],
    const void *b, size_t st, char *w, size_t ws)
{
	int result;

	if (metal_upload_split && alioth_lock_depth == 0 && b != NULL && mesa.texture_write_begin != NULL &&
	    mesa.texture_write_copy != NULL && mesa.texture_write_end != NULL) {
		struct rwa_texture_upload upload;

		alioth_gpu_lock();
		alioth_lock_held("texture_write_begin");
		result = mesa.texture_write_begin(t, l, s, o, z, st, &upload, w, ws);
		alioth_lock_letting_go();
		pthread_mutex_unlock(&alioth_gpu);
		if (result != 0) {
			return result;
		}
		mesa.texture_write_copy(&upload, b);
		alioth_gpu_lock();
		alioth_lock_held("texture_write_end");
		mesa.texture_write_end(t, &upload);
		alioth_lock_letting_go();
		pthread_mutex_unlock(&alioth_gpu);
		return 0;
	}
	alioth_gpu_lock();
	alioth_lock_held("texture_write");
	result = unlocked_texture_write(t, l, s, o, z, b, st, w, ws);
	alioth_lock_letting_go();
	pthread_mutex_unlock(&alioth_gpu);
	return result;
}
GPU_LOCKED(int, texture_read, (struct rwa_texture *t, unsigned l, unsigned s, const unsigned o[3],
    const unsigned z[3], void *b, size_t st, char *w, size_t ws), (t, l, s, o, z, b, st, w, ws))
GPU_LOCKED(int, depth_read, (struct rwa_texture *t, unsigned l, unsigned s, const unsigned o[3], const unsigned z[3],
    float *dp, uint8_t *sp, char *w, size_t ws), (t, l, s, o, z, dp, sp, w, ws))
GPU_LOCKED_VOID(texture_destroy, (struct rwa_texture *t), (t))
GPU_LOCKED(struct rwa_sampler *, sampler_create, (struct rwa_device *d, const struct rwa_sampler_state *s, char *w,
    size_t ws), (d, s, w, ws))
GPU_LOCKED_VOID(sampler_destroy, (struct rwa_sampler *s), (s))
GPU_LOCKED(int, dispatch, (struct rwa_compute *c, const struct rwa_bindings *b, const unsigned g[3],
    const unsigned z[3], char *w, size_t ws), (c, b, g, z, w, ws))
GPU_LOCKED(int, dispatch_buffers, (struct rwa_compute *c, const struct rwa_bindings *b,
    const struct rwa_buffer_bind *t, unsigned n, const unsigned g[3], const unsigned z[3], char *w, size_t ws),
    (c, b, t, n, g, z, w, ws))
GPU_LOCKED(int, dispatch_base, (struct rwa_compute *c, const struct rwa_bindings *b, const struct rwa_buffer_bind *t,
    unsigned n, const unsigned g[3], const unsigned z[3], const unsigned o[3], char *w, size_t ws),
    (c, b, t, n, g, z, o, w, ws))
GPU_LOCKED(int, dispatch_grid, (struct rwa_compute *c, const struct rwa_bindings *b, const struct rwa_buffer_bind *t,
    unsigned n, const unsigned g[3], const unsigned z[3], const unsigned o[3], const unsigned gt[3],
    const unsigned fs[3], char *w, size_t ws), (c, b, t, n, g, z, o, gt, fs, w, ws))
GPU_LOCKED(int, argbuf_encode_buffer, (struct rwa_buffer *d, size_t o, unsigned i, struct rwa_buffer *b, size_t bo,
    char *w, size_t ws), (d, o, i, b, bo, w, ws))
GPU_LOCKED(int, argbuf_encode_texture, (struct rwa_buffer *d, size_t o, unsigned i, struct rwa_texture *t, char *w,
    size_t ws), (d, o, i, t, w, ws))
GPU_LOCKED(int, argbuf_encode_sampler, (struct rwa_buffer *d, size_t o, unsigned i, struct rwa_sampler *s, char *w,
    size_t ws), (d, o, i, s, w, ws))
GPU_LOCKED(struct rwa_render *, render_create, (struct rwa_device *d, const void *fb, size_t fn, const char *fe,
    const void *vb, size_t vn, const char *ve, const struct rwa_render_shape *s, struct rwa_render_info *i, char *w,
    size_t ws), (d, fb, fn, fe, vb, vn, ve, s, i, w, ws))
GPU_LOCKED_VOID(render_destroy, (struct rwa_render *r), (r))
GPU_LOCKED(int, render_draw, (struct rwa_render *r, const struct rwa_draw *dr, char *w, size_t ws), (r, dr, w, ws))
GPU_LOCKED(int, render_clear, (struct rwa_device *d, struct rwa_texture *const *c, unsigned n, const float *cc,
    struct rwa_texture *z, const float *cz, const unsigned *cs, char *w, size_t ws), (d, c, n, cc, z, cz, cs, w, ws))
GPU_LOCKED(struct rwa_depth_stencil *, depth_stencil_create, (struct rwa_device *d,
    const struct rwa_depth_stencil_state *s, char *w, size_t ws), (d, s, w, ws))
GPU_LOCKED_VOID(depth_stencil_destroy, (struct rwa_depth_stencil *s), (s))
GPU_LOCKED(int, finish, (struct rwa_device *d, char *w, size_t ws), (d, w, ws))
GPU_LOCKED(int, compute_threadgroup_bytes, (struct rwa_compute *c, unsigned n, char *w, size_t ws), (c, n, w, ws))
GPU_LOCKED(int, compute_threadgroup_bytes_at, (struct rwa_compute *c, unsigned i, unsigned n, char *w, size_t ws),
    (c, i, n, w, ws))
GPU_LOCKED(int, texture_resolve, (struct rwa_device *d, struct rwa_texture *s, struct rwa_texture *t, char *w,
    size_t ws), (d, s, t, w, ws))
GPU_LOCKED(struct rwa_texture *, texture_view, (struct rwa_texture *t, const struct rwa_texture_shape *s, char *w,
    size_t ws), (t, s, w, ws))
GPU_LOCKED(struct rwa_texture *, texture_subview, (struct rwa_texture *t, const struct rwa_texture_shape *s,
    unsigned bl, unsigned nl, unsigned bs, unsigned ns, char *w, size_t ws), (t, s, bl, nl, bs, ns, w, ws))
GPU_LOCKED(int, texture_mipmaps, (struct rwa_texture *t, char *w, size_t ws), (t, w, ws))
GPU_LOCKED(void *, flush, (struct rwa_device *d, unsigned f), (d, f))
GPU_LOCKED(int, buffer_copy, (struct rwa_buffer *d, size_t do_, struct rwa_buffer *s, size_t so, size_t n, char *w,
    size_t ws), (d, do_, s, so, n, w, ws))
GPU_LOCKED(int, buffer_fill, (struct rwa_buffer *b, size_t o, size_t n, unsigned char v, char *w, size_t ws),
    (b, o, n, v, w, ws))
GPU_LOCKED(int, texture_copy, (struct rwa_texture *d, unsigned dl, unsigned ds, const unsigned dor[3],
    struct rwa_texture *s, unsigned sl, unsigned ss, const unsigned sor[3], const unsigned z[3], char *w, size_t ws),
    (d, dl, ds, dor, s, sl, ss, sor, z, w, ws))
GPU_LOCKED(int, buffer_wait, (struct rwa_buffer *b, unsigned fw, char *w, size_t ws), (b, fw, w, ws))
GPU_LOCKED(int, texture_swizzle, (struct rwa_texture *t, const unsigned char *s, char *w, size_t ws), (t, s, w, ws))
GPU_LOCKED(int, texture_discard, (struct rwa_device *d, struct rwa_texture *t, char *w, size_t ws), (d, t, w, ws))
GPU_LOCKED(struct rwa_query *, query_begin, (struct rwa_device *d, unsigned b, char *w, size_t ws), (d, b, w, ws))
GPU_LOCKED(int, query_end, (struct rwa_query *q, char *w, size_t ws), (q, w, ws))
GPU_LOCKED(int, query_result, (struct rwa_query *q, unsigned wait, uint64_t *r, char *w, size_t ws), (q, wait, r, w, ws))
GPU_LOCKED_VOID(query_destroy, (struct rwa_query *q), (q))

/*
 * (the K40's) rwa_finish in its two halves: flushed with a fence under the library's lock, the fence waited for
 * outside it (rwa_fence_wait takes no lock), so that no other thread's calls stand behind the GPU's work. Whole,
 * the finish held the lock for all of the wait: metal_stats=1 had it "held elsewhere" 26 times in 2 s, 5.7 ms each,
 * while VectorKit drew (logs/094301).
 */
static int
alioth_flush_wait(struct rwa_device *device, char *why, size_t size)
{
	if (mesa.flush != NULL && mesa.fence_wait != NULL) {
		return mesa.fence_wait(device, mesa.flush(device, 1), why, size);
	}
	return mesa.finish(device, why, size);
}

/* a wait for the GPU inside -commit (a blit, an indirect draw), counted with metal_stats=1 */
static int
alioth_finish(struct rwa_device *device, char *why, size_t size)
{
	uint64_t t0 = mach_absolute_time();
	int rc = alioth_flush_wait(device, why, size);

	alioth_stat(ST_FINISH, t0);
	return rc;
}

static NSUInteger alioth_texel_bytes(NSUInteger format);     /* (with the blit encoder, below) */

/* (the K40's, 11-16) one of freedreno's trace lines (metal_fd_trace=1, tools/mesa/metal/fd6-msrtt-trace.patch) */
static void
alioth_fd_trace_line(const char *line)
{
	rw_print("fd: %s\n", line);
}

/* Loaded once, and its absence is an answer rather than a crash: without the GPU there is
 * no library worth loading, and the device object still has to exist. */
static bool
mesa_available(void)
{
	static bool tried;

	if (tried) {
		return mesa.handle != NULL;
	}
	tried = true;
	BOOL fd_trace = NO;     /* (11-16) boot-arg metal_fd_trace=1: freedreno's trace lines here (rwa_set_trace) */
	/*
	 * (the K40's, 11-16) boot-arg metal_fd_debug=FLAGS (a test road): freedreno's own FD_MESA_DEBUG for this
	 * library, comma-separated as freedreno takes them (nobin, nogmem, ...), set before its screen reads it once.
	 * Flutter's drawable came out all zero after the GPU when its 300-draw pass was resolved in the tiles (round b16,
	 * metal_drawable_peek) while a one-draw pass of the same shape was right; nobin says whether hardware binning --
	 * tiles its pass found empty are skipped -- is what loses it.
	 */
	{
		char args[1024] = "";
		size_t len = sizeof(args) - 1;
		const char *at;

		if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0) {
			fd_trace = strstr(args, "metal_fd_trace=1") != NULL;
		}
		/* (11-17) metal_msaa_clear=0: a multisample pass's clear by u_blitter's draw again, not as the tiles' own
		 * clear (tools/mesa/metal/fd6-msrtt-clear.patch, HAKIOS_FD_MSAA_CLEAR) */
		if (strstr(args, "metal_msaa_clear=0") != NULL && getenv("HAKIOS_FD_MSAA_CLEAR") == NULL) {
			setenv("HAKIOS_FD_MSAA_CLEAR", "0", 0);
			rw_print("metal_msaa_clear=0: a multisample pass is cleared by a draw (u_blitter), as before 11-17\n");
		}
		/* (11-17) metal_gpu_trace=1: freedreno's GPU timestamps around every render pass, its binning, and which road
		 * (GMEM: its bins / system memory) -- Mesa's u_trace "print", only those few tracepoints (none per bin) -- into
		 * gputrace-PROGRAM-PID.txt in this process's temporary directory: where a frame's GPU time goes, pass by pass.
		 * A test road: every timestamp is a wait of the GPU's own. */
		if (strstr(args, "metal_gpu_trace=1") != NULL && getenv("MESA_GPU_TRACES") == NULL) {
			char dir[900] = "", file[1024];
			size_t n = confstr(_CS_DARWIN_USER_TEMP_DIR, dir, sizeof(dir));

			if (n == 0 || n > sizeof(dir)) {
				strlcpy(dir, "/tmp/", sizeof(dir));
			}
			snprintf(file, sizeof(file), "%sgputrace-%s-%d.txt", dir, getprogname(), (int)getpid());
			setenv("MESA_GPU_TRACES", "print", 0);
			setenv("MESA_GPU_TRACEFILE", file, 0);
			setenv("FD_GPU_TRACEPOINT", "-all,render_pass,binning_ib,render_gmem,render_sysmem,flush_batch", 0);
			rw_print("metal_gpu_trace=1: the GPU's time of every render pass into %s\n", file);
		}
		/* (11-18) metal_dump_air=1: every stage module a pipeline is made from written once into this process's
		 * temporary directory as air-ENTRY-HASH.bc (air_metal.c dump_air, HAKIOS_AIR_DUMP) -- the shaders an app
		 * compiles at run time, for the PC's air2nir / ir3_compiler. A test road. */
		if (strstr(args, "metal_dump_air=1") != NULL && getenv("HAKIOS_AIR_DUMP") == NULL) {
			char dir[900] = "";
			size_t n = confstr(_CS_DARWIN_USER_TEMP_DIR, dir, sizeof(dir));

			if (n == 0 || n > sizeof(dir)) {
				strlcpy(dir, "/tmp/", sizeof(dir));
			}
			setenv("HAKIOS_AIR_DUMP", dir, 0);
			rw_print("metal_dump_air=1: every pipeline's stage modules into %sair-*.bc\n", dir);
		}
		/* (11-27) metal_ptr_slots=1: a pointer kept in a local -- Photos' grid renderer, VFX, QuartzCore's
		 * fixed_frag_lph_* -- translated instead of refused (air_to_nir.c store_pointer_slot, HAKIOS_AIR_PTR_SLOTS);
		 * (12-02) on unless =0: the daily line's, now the default */
		if (strstr(args, "metal_ptr_slots=0") == NULL && getenv("HAKIOS_AIR_PTR_SLOTS") == NULL) {
			setenv("HAKIOS_AIR_PTR_SLOTS", "1", 0);
			rw_print("metal_ptr_slots=1: pointers kept in locals translated\n");
		}
		/* (11-27) metal_out_once=1: a shader that stores an output on two paths (a return inside a branch) gets
		 * its outputs as temporaries copied out once at the end (air_finalize.c outputs_stored_twice,
		 * HAKIOS_AIR_OUT_ONCE) -- ir3 otherwise keeps the last store it compiles; (12-02) on unless =0, as above */
		if (strstr(args, "metal_out_once=0") == NULL && getenv("HAKIOS_AIR_OUT_ONCE") == NULL) {
			setenv("HAKIOS_AIR_OUT_ONCE", "1", 0);
			rw_print("metal_out_once=1: outputs stored on two paths copied out once\n");
		}
		/* (11-18) metal_air_disk=0: no translation cache on disk (air_metal.c translate_disk, HAKIOS_AIR_DISK) --
		 * every launch translates its pipelines' AIR again, as before */
		if (strstr(args, "metal_air_disk=0") != NULL && getenv("HAKIOS_AIR_DISK") == NULL) {
			setenv("HAKIOS_AIR_DISK", "0", 0);
			rw_print("metal_air_disk=0: no translation cache on disk\n");
		}
		/* (11-17) metal_air_cache=0: every render pipeline stage translated again, not once a process
		 * (air_metal.c translate_cached, HAKIOS_AIR_CACHE) */
		if (strstr(args, "metal_air_cache=0") != NULL && getenv("HAKIOS_AIR_CACHE") == NULL) {
			setenv("HAKIOS_AIR_CACHE", "0", 0);
			rw_print("metal_air_cache=0: every render pipeline's stages translated from their AIR again\n");
		}
		/* (11-17) metal_gmem_search=0: freedreno's own choice of bins, not the fewest that fit
		 * (tools/mesa/metal/fd-gmem-bins.patch, HAKIOS_FD_GMEM_SEARCH) */
		if (strstr(args, "metal_gmem_search=0") != NULL && getenv("HAKIOS_FD_GMEM_SEARCH") == NULL) {
			setenv("HAKIOS_FD_GMEM_SEARCH", "0", 0);
			rw_print("metal_gmem_search=0: freedreno's own choice of bins, as before 11-17\n");
		}
		/* (11-17) metal_ir3_threads=N: N shader compile threads (ir3q; freedreno's own is half the processors
		 * online, 3) -- tools/mesa/metal/ir3-compile-threads.patch, HAKIOS_IR3_THREADS; a launch's first frames
		 * wait for that queue. THE DEFAULT is one fewer than the processors online (6 of 7): rounds b70/b71, every
		 * Flutter launch cold (mesa_cache=0), 3 -> 6 threads: its 10th frame 136 / 267 / 235 -> 107 / 169 / 210 ms
		 * after its first, the slowest frame 96 / 73 / 70 -> 77 / 61 / 48 ms, 120/s after either way.
		 * metal_ir3_threads=3 is freedreno's own again. */
		if (getenv("HAKIOS_IR3_THREADS") == NULL) {
			long online = sysconf(_SC_NPROCESSORS_ONLN);
			int threads = online > 1 ? (int)online - 1 : 1;

			if ((at = strstr(args, "metal_ir3_threads=")) != NULL) {
				int asked = atoi(at + strlen("metal_ir3_threads="));

				if (asked > 0 && asked <= 16) {
					threads = asked;
					rw_print("metal_ir3_threads=%d: %d shader compile threads\n", asked, asked);
				}
			}
			if (threads > 16) {
				threads = 16;
			}
			char value[8];

			snprintf(value, sizeof(value), "%d", threads);
			setenv("HAKIOS_IR3_THREADS", value, 0);
		}
		/* (11-16) metal_fd_vsc=DRAW,PRIM: freedreno's visibility streams' starting sizes a pipe (fd6_context.cc,
		 * HAKIOS_FD_VSC; tools/mesa/metal/fd6-msrtt-trace.patch) -- a test road */
		if ((at = strstr(args, "metal_fd_vsc=")) != NULL) {
			char sizes[48];
			size_t n = 0;

			at += strlen("metal_fd_vsc=");
			while (n + 1 < sizeof(sizes) && at[n] != '\0' && at[n] != ' ') {
				sizes[n] = at[n];
				n++;
			}
			sizes[n] = '\0';
			if (n != 0 && getenv("HAKIOS_FD_VSC") == NULL) {
				setenv("HAKIOS_FD_VSC", sizes, 0);
				rw_print("metal_fd_vsc=%s: freedreno's visibility streams start at these sizes a pipe (a test road)\n",
				    sizes);
			}
		}
		/* (11-21) metal_upload=1: -replaceRegion:'s copy outside the library's lock (locked_texture_write) */
		if ((at = strstr(args, "metal_upload=1")) != NULL && (at == args || at[-1] == ' ')) {
			metal_upload_split = true;
			rw_print("metal_upload=1: texture writes copy their bytes outside the library's lock\n");
		}
		if ((at = strstr(args, "metal_fd_debug=")) != NULL) {
			char flags[64];
			size_t n = 0;

			at += strlen("metal_fd_debug=");
			while (n + 1 < sizeof(flags) && at[n] != '\0' && at[n] != ' ') {
				flags[n] = at[n];
				n++;
			}
			flags[n] = '\0';
			if (n != 0 && getenv("FD_MESA_DEBUG") == NULL) {
				setenv("FD_MESA_DEBUG", flags, 0);
				/* (11-17) and what freedreno then says (mesa_log: "perf" is "recompiling at draw time", a stall's
				 * reason, ...) to the console as rw_print's sentences: an application's stderr goes nowhere */
				setenv("MESA_LOG_FILE", "/dev/console", 0);
				rw_print("metal_fd_debug=%s: freedreno's FD_MESA_DEBUG for this process (a test road), its log to "
				         "the console\n", flags);
			}
		}
	}
	mesa.handle = dlopen("/redwood/lib/libhakios.air.dylib", RTLD_NOW);
	if (mesa.handle == NULL) {
		rw_print("no compiler library: %s\n", dlerror());
		return false;
	}
	*(void **)&mesa.device_open = dlsym(mesa.handle, "rwa_device_open");
	*(void **)&mesa.device_close = dlsym(mesa.handle, "rwa_device_close");
	*(void **)&mesa.device_name = dlsym(mesa.handle, "rwa_device_name");
	*(void **)&mesa.buffer_create = dlsym(mesa.handle, "rwa_buffer_create");
	*(void **)&mesa.buffer_map = dlsym(mesa.handle, "rwa_buffer_map");
	*(void **)&mesa.buffer_size = dlsym(mesa.handle, "rwa_buffer_size");
	*(void **)&mesa.buffer_destroy = dlsym(mesa.handle, "rwa_buffer_destroy");
	*(void **)&mesa.compute_create = dlsym(mesa.handle, "rwa_compute_create");
	*(void **)&mesa.compute_destroy = dlsym(mesa.handle, "rwa_compute_destroy");
	*(void **)&mesa.texture_create = dlsym(mesa.handle, "rwa_texture_create");
	*(void **)&mesa.texture_create_tile_only = dlsym(mesa.handle, "rwa_texture_create_tile_only");
	*(void **)&alioth_pipeline_times = dlsym(mesa.handle, "rwa_device_pipeline_times");
	*(void **)&alioth_pipeline_modules = dlsym(mesa.handle, "rwa_device_pipeline_modules");
	*(void **)&alioth_translation_times = dlsym(mesa.handle, "rwa_translation_times");
	*(void **)&alioth_translation_disk = dlsym(mesa.handle, "rwa_translation_disk");
	*(void **)&mesa.texture_write = dlsym(mesa.handle, "rwa_texture_write");
	*(void **)&mesa.texture_write_begin = dlsym(mesa.handle, "rwa_texture_write_begin");
	*(void **)&mesa.texture_write_copy = dlsym(mesa.handle, "rwa_texture_write_copy");
	*(void **)&mesa.texture_write_end = dlsym(mesa.handle, "rwa_texture_write_end");
	*(void **)&mesa.texture_read = dlsym(mesa.handle, "rwa_texture_read");
	*(void **)&mesa.depth_read = dlsym(mesa.handle, "rwa_depth_read");
	*(void **)&mesa.texture_destroy = dlsym(mesa.handle, "rwa_texture_destroy");
	*(void **)&mesa.sampler_create = dlsym(mesa.handle, "rwa_sampler_create");
	*(void **)&mesa.sampler_destroy = dlsym(mesa.handle, "rwa_sampler_destroy");
	*(void **)&mesa.dispatch = dlsym(mesa.handle, "rwa_dispatch");
	/* The argument-buffer calls, looked up but NOT required, for the reason drawing is
	 * not required: a library without them is a real state of this work, and the
	 * encoder says so when an application asks for one rather than the driver refusing
	 * to load. What must not happen is answering an encoder and then binding nothing,
	 * so -newArgumentEncoder... checks for these before it makes one. */
	*(void **)&mesa.dispatch_buffers = dlsym(mesa.handle, "rwa_dispatch_buffers");
	*(void **)&mesa.dispatch_base = dlsym(mesa.handle, "rwa_dispatch_base");
	*(void **)&mesa.compute_grid_split_ok = dlsym(mesa.handle, "rwa_compute_grid_split_ok");
	*(void **)&mesa.dispatch_grid = dlsym(mesa.handle, "rwa_dispatch_grid");
	*(void **)&mesa.module_argbufs = dlsym(mesa.handle, "rwa_module_argbufs");
	*(void **)&mesa.argbuf_encode_buffer = dlsym(mesa.handle, "rwa_argbuf_encode_buffer");
	*(void **)&mesa.argbuf_encode_texture = dlsym(mesa.handle, "rwa_argbuf_encode_texture");
	*(void **)&mesa.argbuf_encode_sampler = dlsym(mesa.handle, "rwa_argbuf_encode_sampler");
	*(void **)&mesa.argbuf_encoded_members = dlsym(mesa.handle,
						       "rwa_argbuf_encoded_members");
	/* Drawing is looked up but not required: a compiler library that can compute and not
	 * yet draw is a real state of this work, and the driver says so when asked to draw
	 * rather than refusing to exist. */
	*(void **)&mesa.render_create = dlsym(mesa.handle, "rwa_render_create");
	*(void **)&mesa.render_destroy = dlsym(mesa.handle, "rwa_render_destroy");
	*(void **)&mesa.render_draw = dlsym(mesa.handle, "rwa_render_draw");
	*(void **)&mesa.render_clear = dlsym(mesa.handle, "rwa_render_clear");
	/* Depth likewise: a library that can draw and not test depth is a real state of
	 * this work, and -newDepthStencilStateWithDescriptor: says so when it is asked
	 * rather than the driver refusing to load. */
	*(void **)&mesa.depth_stencil_create = dlsym(mesa.handle, "rwa_depth_stencil_create");
	*(void **)&mesa.depth_stencil_destroy = dlsym(mesa.handle, "rwa_depth_stencil_destroy");
	*(void **)&mesa.finish = dlsym(mesa.handle, "rwa_finish");
	*(void **)&mesa.compute_threadgroup_bytes = dlsym(mesa.handle, "rwa_compute_set_threadgroup_bytes");
	*(void **)&mesa.compute_threadgroup_bytes_at = dlsym(mesa.handle, "rwa_compute_set_threadgroup_bytes_at");
	*(void **)&mesa.texture_resolve = dlsym(mesa.handle, "rwa_texture_resolve");
	*(void **)&mesa.render_arguments = dlsym(mesa.handle, "rwa_render_arguments");
	*(void **)&mesa.compute_arguments = dlsym(mesa.handle, "rwa_compute_arguments");
	*(void **)&mesa.texture_view = dlsym(mesa.handle, "rwa_texture_view");
	*(void **)&mesa.texture_subview = dlsym(mesa.handle, "rwa_texture_subview");
	*(void **)&mesa.texture_mipmaps = dlsym(mesa.handle, "rwa_texture_mipmaps");
	*(void **)&mesa.draw_features = dlsym(mesa.handle, "rwa_draw_features");
	if (fd_trace) {
		void (*set_trace)(void (*)(const char *)) = (void (*)(void (*)(const char *)))dlsym(mesa.handle, "rwa_set_trace");

		if (set_trace != NULL) {
			set_trace(alioth_fd_trace_line);
			rw_print("metal_fd_trace=1: freedreno's lines for batches resolved in the tiles follow (a test)\n");
		}
	}
	*(void **)&mesa.buffer_copy = dlsym(mesa.handle, "rwa_buffer_copy");
	*(void **)&mesa.buffer_fill = dlsym(mesa.handle, "rwa_buffer_fill");
	*(void **)&mesa.texture_copy = dlsym(mesa.handle, "rwa_texture_copy");
	*(void **)&mesa.buffer_wait = dlsym(mesa.handle, "rwa_buffer_wait");
	*(void **)&mesa.flush = dlsym(mesa.handle, "rwa_flush");
	*(void **)&mesa.fence_wait = dlsym(mesa.handle, "rwa_fence_wait");
	*(void **)&mesa.texture_swizzle = dlsym(mesa.handle, "rwa_texture_swizzle");
	*(void **)&mesa.texture_discard = dlsym(mesa.handle, "rwa_texture_discard");
	*(void **)&mesa.query_begin = dlsym(mesa.handle, "rwa_query_begin");
	*(void **)&mesa.query_end = dlsym(mesa.handle, "rwa_query_end");
	*(void **)&mesa.query_result = dlsym(mesa.handle, "rwa_query_result");
	*(void **)&mesa.query_destroy = dlsym(mesa.handle, "rwa_query_destroy");
	if (mesa.device_open == NULL || mesa.compute_create == NULL || mesa.dispatch == NULL ||
	    mesa.texture_create == NULL || mesa.sampler_create == NULL) {
		/* rwa_dispatch's arguments changed when textures were added to the contract, so
		 * an older library would be called with the wrong shape of argument and do
		 * something arbitrary. Refusing it outright is the only safe reading of a
		 * missing rwa_texture_create. */
		rw_print("the compiler library is missing calls the contract names, "
		         "so it is older than this driver and will not be used\n");
		dlclose(mesa.handle);
		mesa.handle = NULL;
		return false;
	}
	/* (the K40's) every call that touches the context, under the one lock (alioth_gpu says why) */
	GPU_LOCK_WRAP(device_open);
	GPU_LOCK_WRAP(device_close);
	GPU_LOCK_WRAP(buffer_create);
	GPU_LOCK_WRAP(buffer_destroy);
	GPU_LOCK_WRAP(compute_create);
	GPU_LOCK_WRAP(compute_destroy);
	/*
	 * (the K40's, 11-17) NOT texture_create, as texture_from_surface never was: rwa_texture_create asks only the
	 * SCREEN (is_format_supported, resource_create), which Gallium makes thread-safe -- no context state. It was the
	 * lock's longest hold: 60-76 ms making Impeller's full-screen 4x depth/stencil (55 MB from the kernel, zeroed and
	 * made write-combined), and the run thread's commits waited 40-60 ms behind it at every Flutter launch (round b46,
	 * "the library's lock held longest 59.89 ms, for texture_create"). A texture's views, surfaces and uploads are the
	 * context's and stay under the lock.
	 */
	GPU_LOCK_WRAP(texture_write);
	GPU_LOCK_WRAP(texture_read);
	GPU_LOCK_WRAP(depth_read);
	GPU_LOCK_WRAP(texture_destroy);
	GPU_LOCK_WRAP(sampler_create);
	GPU_LOCK_WRAP(sampler_destroy);
	GPU_LOCK_WRAP(dispatch);
	GPU_LOCK_WRAP(dispatch_buffers);
	GPU_LOCK_WRAP(dispatch_base);   /* (compute_grid_split_ok only reads the pipeline: not wrapped) */
	GPU_LOCK_WRAP(dispatch_grid);
	GPU_LOCK_WRAP(argbuf_encode_buffer);
	GPU_LOCK_WRAP(argbuf_encode_texture);
	GPU_LOCK_WRAP(argbuf_encode_sampler);
	GPU_LOCK_WRAP(render_create);
	GPU_LOCK_WRAP(render_destroy);
	GPU_LOCK_WRAP(render_draw);
	GPU_LOCK_WRAP(render_clear);
	GPU_LOCK_WRAP(depth_stencil_create);
	GPU_LOCK_WRAP(depth_stencil_destroy);
	GPU_LOCK_WRAP(finish);
	GPU_LOCK_WRAP(compute_threadgroup_bytes);
	GPU_LOCK_WRAP(compute_threadgroup_bytes_at);
	GPU_LOCK_WRAP(texture_resolve);
	GPU_LOCK_WRAP(texture_view);
	GPU_LOCK_WRAP(texture_subview);
	GPU_LOCK_WRAP(texture_mipmaps);
	GPU_LOCK_WRAP(buffer_copy);
	GPU_LOCK_WRAP(buffer_fill);
	GPU_LOCK_WRAP(texture_copy);
	GPU_LOCK_WRAP(buffer_wait);
	GPU_LOCK_WRAP(flush);
	GPU_LOCK_WRAP(texture_swizzle);
	GPU_LOCK_WRAP(texture_discard);
	GPU_LOCK_WRAP(query_begin);
	GPU_LOCK_WRAP(query_end);
	GPU_LOCK_WRAP(query_result);
	GPU_LOCK_WRAP(query_destroy);
	return true;
}

/*
 * Say a thing once, per place that says it.
 *
 * Every method of this driver that declines to do something is called by a daemon that will
 * call it again on the next frame, so a line per call buries the log that matters and a
 * silent return tells us nothing at all. One line the first time a site is reached is what
 * names the feature the system actually wanted -- which is the whole value of answering
 * "no" instead of being absent: an absent selector aborts the daemon and says nothing, an
 * answer that refuses keeps it running AND leaves its name in the log.
 *
 * And it is flushed, because the measurement says it has to be: searching every log in
 * `logs/` for four different RW_ONCE strings -- the GPU priority, the one ring, the texture
 * view, the resource ID -- finds them **zero** times, while plain printf lines from these
 * same files are in every boot. The processes that reach these sites are the ones that then
 * abort (backboardd aborted 43 times in logs/214841-run.log), and stdio to a console is
 * block-buffered, so a line written and not flushed dies with the process. That is a
 * suspicion with evidence rather than a proof -- the sites may also simply never have been
 * reached -- and the flush is what makes the next boot able to tell the two apart: a line
 * that is now still missing was never reached. One flush per site per process costs nothing;
 * a diagnostic that has never once been seen costs the whole point of writing it.
 */
#define RW_ONCE(...)							\
	do {								\
		static BOOL rw_said_;					\
									\
		if (!rw_said_) {					\
			rw_said_ = YES;					\
			rw_print(__VA_ARGS__);				\
		}							\
	} while (0)

/*
 * A sentence that is true every time it is reached and says nothing new after the first: print
 * it, then only on powers of two, carrying the count. The window server asks this driver for a
 * two-plane YCbCr drawable 862 times in a boot, and 862 identical lines pushed the rest of that
 * boot out of the loader's log, which keeps the first 256 KB and the last megabyte. A refusal
 * that drowns the evidence of what it refused is a worse instrument than a quiet one.
 */
#define RW_AGAIN(...)							\
	do {								\
		static unsigned long rw_times_;				\
									\
		if ((++rw_times_ & (rw_times_ - 1)) == 0) {		\
			rw_print(__VA_ARGS__);				\
			if (rw_times_ > 1) {				\
				rw_print("  ... and that is the %lu'th "\
					 "time\n", rw_times_);		\
			}						\
		}							\
	} while (0)

/*
 * A BLEND LINE, deduplicated the way a repeated refusal is -- but on the CONTENT and not on
 * the call site, which is the difference between this and RW_AGAIN above.
 *
 * These lines are the measurement this driver exists to make, and they repeat enormously:
 * the window server built 127 pipelines in logs/080121-run.log and printed 240 attachment
 * lines, and there were THIRTEEN DISTINCT ONES among them. One boot of Resident Evil 4
 * would be a different order of magnitude -- 7 879 modules in its library -- and the
 * loader keeps the first 256 KB of a log and the last megabyte and drops the middle, which
 * is how 862 identical drawable refusals once pushed out the lines saying whether the game
 * had launched at all.
 *
 * So a line is printed the first time its exact content is seen and then on powers of two
 * of that content's own count, carrying the count. RW_AGAIN cannot do this: its counter is
 * per call site, so it would have suppressed twelve of those thirteen as if they were
 * repetitions of the first.
 *
 * Returns whether it printed, so the caller can attach the pipeline's LABEL to a line that
 * is new -- the label is what names the blend mode, and one per distinct configuration is
 * the whole of what it has to say.
 *
 * 32 entries is more than twice the thirteen a whole boot of the compositor produced, and
 * past it every further distinct line shares one counter rather than being dropped: a table
 * that silently stopped reporting would be the same instrument failure as the flood.
 */
static bool
rw_blend_line(unsigned attachment, unsigned format, const struct rwa_color_blend *b)
{
	static struct {
		unsigned attachment, format;
		struct rwa_color_blend b;
		unsigned long times;
	} seen[32];
	static unsigned nseen;
	static unsigned long beyond;
	unsigned long *times = NULL;

	for (unsigned i = 0; i < nseen; i++) {
		if (seen[i].attachment == attachment && seen[i].format == format &&
		    memcmp(&seen[i].b, b, sizeof(*b)) == 0) {
			times = &seen[i].times;
			break;
		}
	}
	if (times == NULL && nseen < sizeof(seen) / sizeof(seen[0])) {
		seen[nseen].attachment = attachment;
		seen[nseen].format = format;
		seen[nseen].b = *b;
		times = &seen[nseen].times;
		nseen++;
	}
	if (times == NULL) {
		times = &beyond;
	}
	if ((++*times & (*times - 1)) != 0) {
		return false;
	}
	rw_print("blend: attachment %u format %u blend %u rgb %u/%u op %u alpha %u/%u op %u "
	         "writeMask 0x%x\n", attachment, format, b->blending_enabled,
	         b->source_rgb_blend_factor, b->destination_rgb_blend_factor,
	         b->rgb_blend_operation, b->source_alpha_blend_factor,
	         b->destination_alpha_blend_factor, b->alpha_blend_operation, b->write_mask);
	if (*times > 1) {
		rw_print("  ... and that is the %lu'th pipeline asking for exactly that%s\n",
		         *times, times == &beyond ? ", counting every configuration past the "
		                                    "thirty-two this keeps apart" : "");
	}
	return true;
}

/* The same, for what the LIBRARY made of it: four distinct lines in that whole boot. */
static void
rw_blend_result(unsigned enabled_mask, unsigned write_masks)
{
	static struct { unsigned enabled, masks; unsigned long times; } seen[16];
	static unsigned nseen;
	static unsigned long beyond;
	unsigned long *times = NULL;

	for (unsigned i = 0; i < nseen; i++) {
		if (seen[i].enabled == enabled_mask && seen[i].masks == write_masks) {
			times = &seen[i].times;
			break;
		}
	}
	if (times == NULL && nseen < sizeof(seen) / sizeof(seen[0])) {
		seen[nseen].enabled = enabled_mask;
		seen[nseen].masks = write_masks;
		times = &seen[nseen].times;
		nseen++;
	}
	if (times == NULL) {
		times = &beyond;
	}
	if ((++*times & (*times - 1)) != 0) {
		return;
	}
	rw_print("blend: the library blends attachments 0x%x and writes 0x%08x (four Gallium "
	         "bits per attachment, R 0x1 .. A 0x8)\n", enabled_mask, write_masks);
	if (*times > 1) {
		rw_print("  ... and that is the %lu'th pipeline it made that of\n", *times);
	}
}

/* The private base class. Only what is used of it is declared, and nothing of its layout.
 * -init is its own (its method list has it); -initWithAcceleratorPort: is abstract there,
 * which is precisely the invitation this file accepts. */
@interface _MTLDevice : NSObject
- (instancetype)init;
@end

/* The private bases this driver stands on. Only what is used of each is declared, and
 * nothing of any layout. The designated initialisers are the ones Apple's own driver sends
 * to super (read out of IOGPUMetalCommandQueue 0x1ec16da90, IOGPUMetalCommandEncoder
 * 0x1ec171d14 and AGXA11FamilyComputePipeline 0x2092477e0), which is a better authority
 * than a guess at what an init of this kind ought to be called. */
@interface _MTLObjectWithLabel : NSObject
- (instancetype)init;
@end

@interface _MTLResource : _MTLObjectWithLabel
@end

@interface _MTLCommandQueue : _MTLObjectWithLabel
- (instancetype)initWithDevice:(id)device descriptor:(id)descriptor;
@end

@interface _MTLCommandBuffer : _MTLObjectWithLabel
- (instancetype)initWithQueue:(id)queue
	   retainedReferences:(BOOL)retained
	 synchronousDebugMode:(BOOL)synchronous;
@end

@interface _MTLCommandEncoder : _MTLObjectWithLabel
- (instancetype)initWithCommandBuffer:(id)commandBuffer;
/* Declared because it is CALLED: that initialiser retains the command buffer and this is the
 * only thing that gives it back (see -[AliothMetalRenderEncoder endEncoding]). */
- (void)endEncoding;
@end

@interface _MTLComputePipelineState : NSObject
- (instancetype)initWithDevice:(id)device pipelineStateDescriptor:(id)descriptor;
@end

@interface _MTLRenderPipelineState : NSObject
- (instancetype)initWithDevice:(id)device pipelineStateDescriptor:(id)descriptor;
@end

/*
 * The depth/stencil state's base class, and it is one of the good ones: everything but four
 * methods is Apple's and works for us. Read out of the cache the way the rest of this driver
 * was (tools/metal/absmeth.py over `_MTLDepthStencilState`, 10 selectors):
 *
 *   - -initWithDevice:depthStencilDescriptor: (0x181a29b38) is REAL and is the designated
 *     initialiser. It validates the descriptor field by field -- depthCompareFunction and
 *     each face's stencilCompareFunction, stencilFailureOperation, depthFailureOperation and
 *     depthStencilPassOperation are each compared against 8 and reported through
 *     MTLReportFailure when out of range -- then sends `init` to super
 *     (objc_msgSendSuper2), retains the device into _device and copies the descriptor's
 *     label into _label. It also asserts isKindOfClass: on both arguments (_MTLDevice for
 *     the device, MTLDepthStencilDescriptorInternal for the descriptor) and REPORTS rather
 *     than refuses: the failure paths branch back into the chain and the object is built
 *     either way.
 *   - -device and -label are ivar reads, so they work once that initialiser has run;
 *     -description, -formattedDescription: and -dealloc are Apple's.
 *   - -readsDepth, -writesDepth, -readsStencil, -writesStencil (0x181b1b5e0 and its three
 *     neighbours) are two-instruction NIL-STUBS: they answer NO. Those four are the whole of
 *     <MTLDepthStencilStateSPI> beyond the public protocol, and for a state that does write
 *     depth, NO is a false statement about this object -- so they are the four this driver
 *     overrides, out of the descriptor it was given.
 */
@interface _MTLDepthStencilState : NSObject
- (instancetype)initWithDevice:(id)device depthStencilDescriptor:(id)descriptor;
@end

/* The sampler has a real base class that owes its protocol nothing, and the initialiser
 * AGXA11FamilySampler sends to super (0x20930f0f0 -> 0x181a2d414). */
@interface _MTLSamplerState : NSObject
- (instancetype)initWithDevice:(id)device samplerDescriptor:(id)descriptor;
@end

/*
 * The one struct Metal reads out of a device by raw pointer, and the one answer on this
 * device that cannot be a refusal. Nothing here is guessed: the name and all three field
 * types are Apple's own, out of the type encoding MTLDeviceSPI records for the method
 * (`tools/metal/protometh.py`, joined to `absmeth.py` by implementation address):
 *
 *     -targetDeviceInfo    r^{MTLTargetDeviceArch=QI*}16@0:8
 *
 * so this declaration makes our method's recorded encoding the same string as Apple's,
 * rather than a `^v` that happens to pass in the same register. Which field means what was
 * read separately, off the readers -- see -targetDeviceInfo.
 */
struct MTLTargetDeviceArch {
	uint64_t target;      /* +0x00: nothing on this path reads it; Apple's own branch writes 0 */
	uint32_t version;     /* +0x08: the second half of MTLCompilerCache::Version{1, version} */
	char *name;           /* +0x10: formatted into "<pipelinelib>/pipelines.%s", never nil */
};

/* The offsets are the point of the struct, so they are checked rather than trusted: 0x10 is
 * the offset in the instruction that crashed without this answer. */
_Static_assert(sizeof(struct MTLTargetDeviceArch) == 24 &&
	       __builtin_offsetof(struct MTLTargetDeviceArch, version) == 0x8 &&
	       __builtin_offsetof(struct MTLTargetDeviceArch, name) == 0x10,
	       "Metal reads the name at +0x10 (0x181a3ca3c) and the version at +0x8");

@interface AliothMetalDevice : _MTLDevice {
	io_service_t _acceleratorService;   /* the IOAcceleratorES service Metal handed us */
	io_connect_t _gpu;                  /* this port's own gpu client, or IO_OBJECT_NULL */
	struct rwa_device *_mesa;           /* Mesa's screen and context, or NULL */
	BOOL _assertions;                   /* Metal's own assertion switch, stored for it */
	struct MTLTargetDeviceArch _target;     /* answered by pointer; see -targetDeviceInfo */
	char _targetName[96];               /* the bytes _target.name points at, inside the object */
	NSMutableDictionary *_tileProxies;  /* (the K40's, 11-16) -aliothTileProxyLike:'s, by "format WxH" */
}
/* Not part of any Metal protocol: how this driver's own objects reach the compiler. */
- (struct rwa_device *)mesaDevice;
/* (the K40's, 11-16) a one-sample texture of the driver's own like `texture` (format, size) for a multisample pass to
 * resolve into in the tiles before a blit copies it into `texture` (an IOSurface's: alioth_tile_resolve_fits); one
 * per format and size, kept for the device's life, never evicted (a pass may hold it); nil past 8 of them */
- (id)aliothTileProxyLike:(id)texture;
/* and the argument encoder of one function's `[[buffer(n)]]` set, which the method this
 * driver installs into Metal's own _MTLFunction forwards to (the end of this file says
 * why it has to): the layout is read out of the function's own bitcode, which is the one
 * thing Metal has here and its reflection has not. */
- (id)aliothArgumentEncoderForFunction:(id)function bufferIndex:(NSUInteger)index;
@end

/* Declaring the protocol is the gate both assertions in MTLAddDevice read. Done at +load
 * for the bundle case (Metal loads us, so Metal is already there) and again before the
 * first use, because a library can also be brought in by hand, before Metal. */
static void
ensure_spi(Class cls)
{
	Protocol *spi = objc_getProtocol("MTLDeviceSPI");

	if (spi == NULL) {
		rw_print("MTLDeviceSPI is not in this process yet; "
		         "MTLAddDevice would abort\n");
		return;
	}
	if (!class_conformsToProtocol(cls, spi) && !class_addProtocol(cls, spi)) {
		rw_print("class_addProtocol(MTLDeviceSPI) refused\n");
	}
	/* and the one method of Metal's OWN function class this driver has to answer: it is
	 * installed here for the same reason the protocol is declared here, and the whole of
	 * why it is installed at all is at the end of this file. */
	ensure_function_encoder();
}

/* One request of this port's own gpu client, shaped like the msm ioctl it stands for
 * (iokit/Kernel/HakiosGPU.cpp: kMsmGetParam = 0x40, struct msm_param). The parameters
 * worth asking for are 0x03 CHIP_ID (with the speed bin in the high half), 0x02 GMEM_SIZE
 * and 0x04 MAX_FREQ. Mesa reaches the same client the same way. */
static bool
gpu_param(io_connect_t gpu, uint32_t which, uint64_t *value)
{
	struct {
		uint32_t pipe, param;
		uint64_t value;
		uint32_t len, pad;
	} request = { .pipe = 0, .param = which, .value = 0, .len = 0, .pad = 0 };
	size_t size = sizeof(request);

	if (gpu == IO_OBJECT_NULL) {
		return false;
	}
	if (IOConnectCallStructMethod(gpu, 0x40, &request, sizeof(request), &request,
				      &size) != KERN_SUCCESS) {
		return false;
	}
	*value = request.value;
	return true;
}

/* The kernel's gpu interface, by the numbers its own header gives
 * (iokit/Kernel/HakiosGPU.cpp). */
enum {
	kDrmGemClose  = 0x09,
	kMsmGetParam  = 0x40,
	kMsmGemNew    = 0x42,
	kMsmGemInfo   = 0x43,
};
#define MSM_INFO_GET_IOVA  1

struct gem_new   { uint64_t size; uint32_t flags, handle; };
struct gem_info  { uint32_t handle, info; uint64_t value; uint32_t len, pad; };
struct gem_close { uint32_t handle, pad; };

#define RW_MAX_BUFFERS 32

@class AliothMetalCommandQueue;
@class AliothMetalWork;

@interface AliothMetalComputePipeline : _MTLComputePipelineState {
	AliothMetalDevice *_owner;
	struct rwa_compute *_compute;
	struct rwa_compute_info _info;
}
@end

/* One recorded dispatch. Metal's rule is that nothing runs until the command buffer is
 * committed, so an encoder records and the command buffer runs; dispatching at encode time
 * would be less code and would quietly reorder work. */
@interface AliothMetalComputePipeline (AliothMetalInternal)
- (instancetype)initWithAliothDevice:(AliothMetalDevice *)device
			     compute:(struct rwa_compute *)compute
				info:(const struct rwa_compute_info *)info
			  descriptor:(id)descriptor;
- (struct rwa_compute *)compute;
/* (the K40's) Metal's pipeline reflection of it, autoreleased; nil when the library has none */
- (id)aliothReflection;
@end

@class AliothMetalCommandBuffer;

@interface AliothMetalCommandQueue : _MTLCommandQueue
- (instancetype)initWithAliothDevice:(AliothMetalDevice *)device descriptor:(id)descriptor;
- (dispatch_queue_t)aliothWaitQueue;    /* (the K40's) where its buffers wait for the GPU, in order */
/* (the K40's) on the wait queue only: when its last buffer was seen finished, for the next one's GPUStartTime */
@property (nonatomic) uint64_t aliothLastGPUEnd;
/* (the K40's) its buffers run in enqueue order: a place taken at -enqueue, the run at -commit once it is first */
- (void)aliothEnqueue:(AliothMetalCommandBuffer *)buffer;
- (void)aliothCommitInOrder:(AliothMetalCommandBuffer *)buffer;
@end

@interface AliothMetalCommandBuffer : _MTLCommandBuffer
- (instancetype)initWithAliothQueue:(AliothMetalCommandQueue *)queue;
- (void)recordWork:(AliothMetalWork *)work;
- (void)recordBlit:(id)blit;
- (id)device;
- (BOOL)aliothCommitted;
- (void)aliothRun;
/* (the K40's, 11-16) -setBytes: and its kin: the bytes copied into this buffer's upload area, which is kept until the
 * command buffer goes; the buffer and the offset they landed at (256-byte aligned), or nil */
- (id)aliothUpload:(const void *)bytes length:(NSUInteger)length offset:(NSUInteger *)offset;
/* (the K40's, 11-16) the number of the next render pass made on it, for its visibility results */
- (unsigned)aliothNextPass;
@end

@interface AliothMetalComputeEncoder : _MTLCommandEncoder
- (instancetype)initWithAliothCommandBuffer:(AliothMetalCommandBuffer *)commandBuffer;
@end

/*
 * (the K40's) The blit encoder. It answered nil, and SpriteKit, SceneKit and most engines upload their textures with
 * one (a staging buffer copied into the texture) and make their mipmaps with one. Each copy, fill and mipmap chain is
 * recorded in the command buffer's order and done by the processor at -commit, after the GPU has finished whatever
 * came before it in that buffer (mesa.finish): every buffer of ours is memory the processor maps, and every texture is
 * read and written through the compiler library's texture_read / texture_write, which know its layout. Slower than the
 * GPU's own copy engine, and right; the GPU path can come later behind the same records.
 */
enum {
	ALIOTH_BLIT_FILL, ALIOTH_BLIT_BUFFER_TO_BUFFER, ALIOTH_BLIT_BUFFER_TO_TEXTURE, ALIOTH_BLIT_TEXTURE_TO_BUFFER,
	ALIOTH_BLIT_TEXTURE_TO_TEXTURE, ALIOTH_BLIT_MIPMAPS,
	ALIOTH_BLIT_RESOLVE,    /* a render pass's MultisampleResolve, recorded at its end; the GPU does this one */
};

@interface AliothMetalBlit : NSObject {
@public
	int kind;
	id source, destination;         /* retained */
	NSUInteger sourceOffset, destinationOffset, length;
	uint8_t value;
	NSUInteger sourceBytesPerRow, sourceBytesPerImage, destinationBytesPerRow, destinationBytesPerImage;
	NSUInteger sourceSlice, sourceLevel, destinationSlice, destinationLevel;
	MTLOrigin sourceOrigin, destinationOrigin;
	MTLSize size;
}
@end

@interface AliothMetalBlitEncoder : _MTLCommandEncoder
- (instancetype)initWithAliothCommandBuffer:(AliothMetalCommandBuffer *)commandBuffer;
@end

/*
 * (the K40's) Fences and events. The GPU has one ring and a command buffer's work runs in order at -commit, so a fence
 * orders nothing that is not in order already -- but the OBJECT has to exist: -newFence answered nil, and an engine
 * that makes its fences up front asserts on that. An event (MTLEvent, and MTLSharedEvent: the same object here) has a
 * value: -encodeSignalEvent:value: is recorded in the command buffer's order, and at -commit, once the GPU has finished
 * what came before it, the value is set and the listeners waiting for it are told. A wait is recorded too and checked
 * there; it cannot hold the work back for a value the processor sets later (the work runs on the committing thread),
 * and says so once.
 */
@interface AliothMetalFence : NSObject {
@public
	id device;                      /* not retained: the device outlives what it makes */
	NSString *label;
}
@end

@interface AliothMetalEvent : NSObject {
@public
	id device;
	NSString *label;
	uint64_t value;                 /* under @synchronized (self) */
	NSMutableArray *waiting;        /* @[ listener, value, block ] each */
}
- (void)aliothSignal:(uint64_t)value;
@end

@interface AliothMetalSignal : NSObject {
@public
	AliothMetalEvent *event;        /* retained */
	uint64_t value;
	BOOL wait;                      /* -encodeWaitForEvent:value:, not a signal */
}
@end

/*
 * (the K40's, 11-16) VISIBILITY RESULTS. -setVisibilityResultMode:offset: did nothing, and the visibilityResultBuffer
 * was never written: an engine culling with occlusion queries read whatever was there (zero: "hidden"). Now each mode
 * change is a step in the command buffer's order; at -commit a step ends the occlusion query of the step before it in
 * the pass and begins its own (rwa_query_*: Gallium's occlusion counter, or its predicate for Boolean), and once the
 * GPU has finished the buffer (-aliothQueriesBack) each pass's samples at each offset are summed and written there
 * as one 64-bit value (Boolean: 1 or 0) -- a later pass's value for an offset over an earlier one's, an offset never
 * enabled left alone. Draws another thread makes meanwhile count too (one context); a parallel pass's sub-encoders
 * count as passes of their own.
 */
@interface AliothMetalQuery : NSObject {
@public
	NSUInteger mode, offset;        /* MTLVisibilityResultMode: 0 off, 1 Boolean, 2 Counting */
	id buffer;                      /* retained: the pass's visibilityResultBuffer */
	unsigned pass;                  /* which render pass of the command buffer (-aliothNextPass) */
	struct rwa_query *query;        /* begun at -commit for this step, until the next step of the pass */
}
@end

/*
 * (the K40's) MTLHeap. Metal's heap is one allocation its resources are cut out of; this one gives each resource an
 * allocation of its own through the device, which is the same thing to everything but the bookkeeping -- and an engine
 * that sizes its heaps (-heapBufferSizeAndAlignWithLength:options:) and allocates from them gets an object instead of
 * nil. The size is accounted, not enforced: a heap here never refuses for being full, and -usedSize only grows.
 */
@interface AliothMetalHeap : NSObject {
@public
	id device;                      /* not retained: the device outlives what it makes */
	NSString *label;
	NSUInteger size, used, storageMode, cpuCacheMode, hazardTrackingMode, type;
}
@end

/* (the K40's) MTLParallelRenderCommandEncoder (its comment is at its implementation) */
@interface AliothMetalParallelRenderEncoder : NSObject {
	AliothMetalCommandBuffer *_commandBuffer;   /* not retained: it owns the encoder */
	MTLRenderPassDescriptor *_descriptor;
	NSMutableArray *_recorders;
	NSString *_label;
	BOOL _ended;
}
- (instancetype)initWithAliothCommandBuffer:(AliothMetalCommandBuffer *)commandBuffer
				  descriptor:(MTLRenderPassDescriptor *)descriptor;
@end

@interface AliothMetalRenderEncoder : _MTLCommandEncoder
- (instancetype)initWithAliothCommandBuffer:(AliothMetalCommandBuffer *)commandBuffer
				  descriptor:(id)descriptor;
/* (the K40's) where this encoder's work goes: its command buffer, or a parallel encoder's recorder for one of its
 * sub-encoders (anything answering -recordWork: and -recordBlit:; not retained: it outlives the encoder) */
- (void)aliothSetRecorder:(id)recorder;
/* Every form of every draw method records through this one, indexed or not: the thirteen
 * lines that copy the encoder's state into the work item are the same either way, and two
 * copies of them are how one form ends up carrying state the other does not. */
- (void)recordDraw:(NSUInteger)primitive
       vertexStart:(NSUInteger)start
	     count:(NSUInteger)count
       indexBuffer:(id)indexBuffer
	 indexType:(NSUInteger)indexType
       indexOffset:(NSUInteger)indexOffset
	baseVertex:(NSInteger)baseVertex
     instanceCount:(NSUInteger)instances
      baseInstance:(NSUInteger)baseInstance;
@end

@interface AliothMetalRenderPipeline : _MTLRenderPipelineState {
	AliothMetalDevice *_owner;
	struct rwa_render *_render;
	struct rwa_render_info _info;
}
- (struct rwa_render *)render;
/* (the K40's) Metal's pipeline reflection of it, autoreleased; nil when the library has none */
- (id)aliothReflection;
/* Not part of any Metal protocol: whether this pipeline's fragment shader stores to
 * [[depth]], which only whoever read the shader knows. A pass without a depth attachment
 * drops those writes -- Metal's own behaviour -- and a draw that says so is the difference
 * between a measurement and a colour attachment holding its clear value. */
- (BOOL)writesDepth;
/* Which buffer indices this pipeline's vertex stage FETCHES ATTRIBUTES from, one bit
 * each, and how many slots that covers. Metal has ONE table behind
 * -setVertexBuffer:offset:atIndex: and both the vertex descriptor's layouts and the
 * stage's [[buffer(n)]] arguments read out of it, so the encoder cannot know which an
 * index is until it knows the pipeline -- and this is what the draw splits the table
 * with. Zero for a stage that fetches nothing, which is every pipeline this driver drew
 * before the layout existed. */
- (unsigned)vertexStreamMask;
- (unsigned)vertexStreamCount;
/* And the element array the compiler library built out of the descriptor and the module's
 * own interface: how many, and which Metal [[attribute(n)]] each one is. The order is the
 * shader's driver_location order and not Metal's attribute order (docs/metal.md 10.44), so
 * these two are the only way a caller can read that mapping back instead of trusting it --
 * which is what metal_drv_test --draw-attrib prints beside its pixels. Not part of any
 * Metal protocol; Metal's own pipeline reflection would report the same thing. */
- (unsigned)vertexElementCount;
- (unsigned)vertexElementAttribute:(unsigned)index;
@end

/*
 * (11-19) What a command buffer's works refer to, kept by the command buffer ONCE each instead of by every work:
 * Flutter's 48 draws a buffer name the same pipeline, buffers and textures over and over, and each work retained ~10
 * of them at -recordWork: and released them again when it went (objc_release 3.9% and -[AliothMetalWork dealloc]
 * 2.5% of the Metal run thread in round b114, the retains on the encoding thread besides). A small cache of the
 * objects kept last catches the repeats; a miss keeps an object twice, which is only a second retain. Released when
 * the command buffer goes, with its works -- what they refer to lives until then, as Metal's retained references
 * promise. Works recorded by a parallel encoder's sub-encoders (AliothMetalRecorder) still retain their own.
 */
struct alioth_keep {
	id *items;
	unsigned count, room;
	id cache[64];
};

static void
alioth_keep(struct alioth_keep *k, id object)
{
	if (object == nil) {
		return;
	}
	unsigned h = (unsigned)(((uintptr_t)object >> 4) ^ ((uintptr_t)object >> 11)) & 63;

	if (k->cache[h] == object) {
		return;
	}
	k->cache[h] = object;
	if (k->count == k->room) {
		unsigned room = k->room != 0 ? k->room * 2 : 64;
		id *items = realloc(k->items, room * sizeof(id));

		if (items == NULL) {
			[object retain];        /* (no room to note it: kept for good rather than let go of too early) */
			return;
		}
		k->items = items;
		k->room = room;
	}
	k->items[k->count++] = [object retain];
}

static void
alioth_keep_release(struct alioth_keep *k)
{
	for (unsigned i = 0; i < k->count; i++) {
		[k->items[i] release];
	}
	free(k->items);
	bzero(k, sizeof(*k));
}

@interface AliothMetalWork : NSObject {
@public
	AliothMetalComputePipeline *pipeline;
	AliothMetalRenderPipeline *render;      /* set instead for a draw */
	BOOL clearOnly;                         /* (the K40's) neither: a pass that clears and draws nothing */
	id color[8];
	unsigned colorCount;
	float clearColor[4];
	BOOL clears;
	/* (the K40's, 11-16) each colour attachment's clear colour and which clear (bit i); MTLDepthClipModeClamp */
	float clearColors[8][4];
	unsigned clearMask;
	BOOL depthClamp;
	/* (the K40's, 11-16) ALIOTH_DISCARD: attachments whose contents the pass's store actions let go (-endEncoding) */
	BOOL discard;
	/* (the K40's, 11-16) colour attachments resolved in the tiles (rwa_draw.tile_resolve_mask), at tileSamples */
	unsigned tileMask, tileSamples;
	/* the depth/stencil attachment of the pass, its two load actions and the state
	 * bound when the draw was encoded. Separate flags per aspect because Metal keeps
	 * two attachment descriptors over one texture and a pass that clears the depth and
	 * keeps the stencil is ordinary. */
	id depth;
	id depthStencilState;
	float clearDepth;
	unsigned clearStencil;
	BOOL clearsDepth, clearsStencil;
	unsigned stencilReference[2];
	float depthRange[2];
	BOOL hasDepthRange;
	float viewport[4];                      /* (the K40's) MTLViewport's rectangle, when hasViewport */
	BOOL hasViewport;
	unsigned threadgroupBytes[8];           /* (the K40's) a dispatch's -setThreadgroupMemoryLength: by index (11-18: 8) */
	unsigned cullMode, frontCCW, fillLines; /* (the K40's) the encoder's rasterizer state (rwa_draw says how) */
	unsigned scissor[4];                    /* ... and its MTLScissorRect, when hasScissor */
	BOOL hasScissor;
	float blendColor[4];                    /* (the K40's) -setBlendColorRed:..., zero by default */
	float depthBias[3];                     /* (the K40's) -setDepthBias:slopeScale:clamp:, zeros: none */
	id indirectBuffer;                      /* (the K40's) an indirect draw's arguments, read at -commit */
	NSUInteger indirectOffset;
	unsigned primitive, vertexStart, vertexCount;
	/* the index buffer of an indexed draw and the three numbers that come with it in
	 * the same Metal call; indexBuffer nil is -drawPrimitives:, and then vertexCount
	 * counts vertices rather than indices */
	id indexBuffer;
	unsigned indexType;
	size_t indexBufferOffset;
	int baseVertex;
	unsigned instanceCount, baseInstance;
	id vertexBuffers[RW_MAX_BUFFERS];
	size_t vertexBufferOffsets[RW_MAX_BUFFERS];
	unsigned vertexBufferCount;
	id buffers[RW_MAX_BUFFERS];
	/* Metal's own `offset:` for each of them, which until argument buffers existed was
	 * refused at the encoder as unimplemented. It is RECORDED here and judged at the
	 * draw instead, because which indices may carry one is the pipeline's answer: a
	 * member of an argument buffer has its own offset and a buffer argument still has
	 * none. */
	size_t bufferOffsets[RW_MAX_BUFFERS];
	id textures[RW_MAX_BUFFERS];
	id samplers[RW_MAX_BUFFERS];
	unsigned count, textureCount, samplerCount;
	unsigned groups[3], size[3];
	/* (the K40's, 11-17) a piece of a grid that does not divide into its threadgroups: its first thread
	 * (-dispatchThreads:threadsPerThreadgroup:, rwa_dispatch_base); zero for every other dispatch */
	unsigned gridBase[3];
	/* (the K40's, 11-17) and that grid's threads and threadgroup size, for every piece of it (the base-0 one too):
	 * a kernel that reads the grid's shape gets it from them (rwa_dispatch_grid); zero for every other dispatch */
	unsigned gridThreads[3], gridSize[3];
	/* (the K40's) set by -aliothRetainReferences (the command buffer's -recordWork:); keptIndirect is the indirect
	 * buffer as retained, which outlives indirectBuffer's being cleared once it is read */
	BOOL retainsReferences;
	BOOL keptByBuffer;                      /* (11-19) its references kept by its command buffer (alioth_keep) instead */
	id keptIndirect;
	/* (the K40's) a draw's vertex stage's textures and samplers (rwa_draw.vertex): until 11-09 never bound */
	id vertexTextures[RW_MAX_BUFFERS];
	id vertexSamplers[RW_MAX_BUFFERS];
	unsigned vertexTextureCount, vertexSamplerCount;
}
/* (the K40's) everything this work refers to kept alive until the work is let go of, as Metal keeps what a command
 * buffer references (retainedReferences) */
- (void)aliothRetainReferences;
/* (11-19) ... or kept by the command buffer it is recorded in, once per object (struct alioth_keep) */
- (void)aliothKeepReferencesIn:(struct alioth_keep *)keep;
@end

@interface AliothMetalTexture : _MTLResource {
	AliothMetalDevice *_owner;
	struct rwa_texture *_texture;
	struct rwa_texture_shape _shape;
	BOOL _lazy;                /* (the K40's, 11-16) memoryless: _texture made at the first -mesaTexture */
	BOOL _noTileOnly;          /* (the K40's, 11-17) a pass resolves its depth: its samples are kept in memory */
	BOOL _imported;            /* (the K40's, 11-16) over an IOSurface the kernel gave the GPU (a drawable's) */
	int _responsibleProcess;   /* as on the buffer: accounting, not behaviour */
	id _parent;                /* (the K40's) a view's texture, retained: -parentTexture */
	NSUInteger _parentLevel, _parentSlice;   /* (the K40's) where a view starts in its parent */
	NSMutableDictionary *_attachmentViews;   /* (the K40's) views of one level and slice passes drew into */
	BOOL _swizzled;                          /* (the K40's) sampling reads _swizzle's channels (rwa_texture_swizzle) */
	MTLTextureSwizzleChannels _swizzle;
	void *_shadowSurface;                    /* (the K40's) the IOSurface this texture stands in for, retained */
	NSUInteger _shadowPlane;
	void *_peekSurface;                      /* (the K40's, 11-16) metal_drawable_peek=1: the IOSurface, retained */
}
@property (readonly) struct rwa_texture *mesaTexture;
/* (the K40's, 11-16) made with no compiler-library texture yet: memoryless, given memory at the first -mesaTexture */
- (void)aliothSetLazy;
/* (the K40's, 11-17) a pass resolves this memoryless depth/stencil texture: not one that lives only in the tiles */
- (void)aliothNoTileOnly;
/* (the K40's, 11-16) over an IOSurface (a drawable's), or a view of one: never resolved into in the tiles */
- (void)aliothSetImported;
- (BOOL)aliothImported;
/* (the K40's, 11-16) the same with the surface, kept for metal_drawable_peek=1 (-[AliothMetalCommandBuffer aliothPeekBack]) */
- (void)aliothSetImportedSurface:(void *)surface;
- (void *)aliothPeekSurface;
/* (the K40's) what a pass draws into for this texture at an attachment's level and slice */
- (id)aliothAttachmentLevel:(NSUInteger)level slice:(NSUInteger)slice;
/* (the K40's) what sampling it reads, channel by channel: MTLTextureDescriptor.swizzle, a view's */
- (BOOL)aliothSetSwizzle:(MTLTextureSwizzleChannels)swizzle;
/* (the K40's) a SHADOW: this texture stands in for an IOSurface built around memory of the process's own, which the
 * GPU cannot take (the kernel will not describe it) -- filled from the surface now, written back into it after each
 * command buffer that draws or computes into it is done (-[AliothMetalCommandBuffer aliothShadowsBack]) */
- (BOOL)aliothShadowSurface:(void *)surface plane:(NSUInteger)plane;
- (AliothMetalTexture *)aliothShadowRoot;      /* the shadow this texture is, or is a view of; nil for none */
- (void)aliothShadowWriteBack;
/* Not part of MTLTexture: the depth or stencil aspect of this texture, one float and one
 * byte per texel. Metal's own -getBytes: has no aspect to name and the compiler library
 * refuses a depth texture through it by name, so a caller that wants to know what a depth
 * buffer holds asks for an aspect here instead. Either pointer may be NULL. */
- (BOOL)aliothReadDepth:(float *)depth
		 stencil:(uint8_t *)stencil
	      fromRegion:(MTLRegion)region;
@end

@interface AliothMetalSampler : _MTLSamplerState {
	struct rwa_sampler *_sampler;
	MTLSamplerDescriptor *_descriptor;      /* (the K40's) a copy: what a per-binding lod range is applied to */
	NSMutableDictionary *_clamped;          /* ... and the samplers made for those ranges, by "min max" */
}
@property (readonly) struct rwa_sampler *mesaSampler;
/* (the K40's) this sampler with its lod range replaced by a binding's -- itself when the range is its own */
- (id)aliothWithLodMin:(float)lodMin max:(float)lodMax;
@end

@interface AliothMetalDepthStencilState : _MTLDepthStencilState {
	struct rwa_depth_stencil *_state;
	BOOL _readsDepth, _writesDepth, _readsStencil, _writesStencil;
}
@property (readonly) struct rwa_depth_stencil *mesaDepthStencil;
- (instancetype)initWithAliothDevice:(AliothMetalDevice *)device
				state:(struct rwa_depth_stencil *)state
			   descriptor:(MTLDepthStencilDescriptor *)descriptor;
@end

/*
 * MTLArgumentEncoder. Not a writer: the records live in the compiler library with the
 * destination buffer, because the frontend has already resolved every member of every set
 * to a binding and Metal's 8-byte handles are an Apple GPU's descriptors (air_metal.h).
 * The implementation below carries the whole of why.
 */
@interface AliothMetalArgumentEncoder : NSObject
- (instancetype)initWithAliothDevice:(AliothMetalDevice *)device
			       layout:(const struct rwa_argbuf_layout *)layout
			   fromModule:(BOOL)fromModule;
/* Not part of MTLArgumentEncoder: the mapping between Metal's [[id(n)]] and the index the
 * GPU is programmed with, so a test can read it back instead of trusting it. */
- (NSUInteger)aliothMemberCount;
- (NSUInteger)aliothMetalIndex;
- (BOOL)aliothMember:(NSUInteger)i id:(NSUInteger *)mid kind:(NSUInteger *)kind
		index:(NSUInteger *)index;
@end

@interface AliothMetalBuffer : _MTLResource {
	AliothMetalDevice *_owner;
	io_connect_t _gpu;        /* not owned: the device holds it */
	uint32_t _handle;         /* set on the kernel path only */
	uint64_t _iova;
	void *_contents;
	NSUInteger _length;
	struct rwa_buffer *_mesa; /* set instead when the memory came from Mesa */
	int _responsibleProcess;  /* what <MTLResourceSPI> calls the owner, for accounting */
}
@property (readonly) struct rwa_buffer *mesaBuffer;
- (instancetype)initWithDevice:(AliothMetalDevice *)device
			   gpu:(io_connect_t)gpu
			length:(NSUInteger)length;
@end

@implementation AliothMetalDevice

+ (void)load
{
	ensure_spi(self);
}

- (instancetype)initWithAcceleratorPort:(io_service_t)port
{
	ensure_spi([self class]);

	self = [super init];
	if (self == nil) {
		return nil;
	}
	_acceleratorService = port;
	if (port != IO_OBJECT_NULL) {
		IOObjectRetain(port);
	}

	/* The gpu this driver would actually drive. Not fatal if it is absent: the port
	 * starts the Adreno only with the boot argument gpu=1, and a device object that
	 * cannot allocate is still the thing under test until the resource layer exists. */
	io_service_t gpu = IOServiceGetMatchingService(0, IOServiceMatching("HakiosGPU"));

	_gpu = IO_OBJECT_NULL;
	if (gpu == IO_OBJECT_NULL) {
		rw_print("no HakiosGPU service (the gpu was not started)\n");
	} else {
		kern_return_t kr = IOServiceOpen(gpu, mach_task_self(), 0, &_gpu);

		rw_print("HakiosGPU client %s (%#x)\n",
		         kr == KERN_SUCCESS ? "opened" : "refused", kr);
		IOObjectRelease(gpu);
	}

	/* And the compiler, if it is there. Its absence is not fatal: the device still has to
	 * exist and answer, it just cannot make a pipeline (and says so when asked). */
	if (mesa_available()) {
		char why[256] = { 0 };

		/* (the K40's, 11-16) where ir3's shader disk cache lives (tools/mesa/ir3-disk-cache-darwin.patch): the
		 * application's own Library/Caches, at most 64 MB -- the data volume is in memory. Boot-arg mesa_cache=0: none.
		 * Read when the screen is made, so set before device_open. */
		alioth_shader_cache_env();
		_mesa = mesa.device_open(why, sizeof(why));
		alioth_stats_device = _mesa;   /* (11-17: its pipeline times in the metal_stats window) */
		rw_print("the compiler library %s\n",
		         _mesa != NULL ? mesa.device_name(_mesa) : why);
		/* (the K40's) dispatches not waited for one by one: the command buffer's flush and fence say when its
		 * work is done (-aliothDeliverHandlers, -waitUntilCompleted), as they do for its draws */
		void (*deferred)(struct rwa_device *, unsigned) =
		    (void (*)(struct rwa_device *, unsigned))dlsym(mesa.handle, "rwa_device_set_deferred");

		if (_mesa != NULL && deferred != NULL) {
			deferred(_mesa, 1);
		}
		/* (the K40's, 11-16) the library's lock given to the library, which lets go of it while it translates a
		 * module (rwa_device_set_lock): a pipeline made on one thread no longer stops every other thread's commits
		 * for the whole AIR -> NIR translation */
		void (*set_lock)(struct rwa_device *, void (*)(void *), void (*)(void *), void *) =
		    (void (*)(struct rwa_device *, void (*)(void *), void (*)(void *), void *))dlsym(mesa.handle,
		    "rwa_device_set_lock");

		if (_mesa != NULL && set_lock != NULL) {
			set_lock(_mesa, alioth_gpu_take, alioth_gpu_give, NULL);
		}
		/* (the K40's, 11-13) indexed draws' indices no longer walked on the processor (the library's
		 * index_range: a write-combined read of every index, the larger part of a draw's cost);
		 * boot-arg metal_index_walk=1 walks them all again, for comparisons */
		void (*index_walk)(struct rwa_device *, unsigned) =
		    (void (*)(struct rwa_device *, unsigned))dlsym(mesa.handle, "rwa_device_set_index_walk");

		if (_mesa != NULL && index_walk != NULL) {
			char args[1024] = "";
			size_t len = sizeof(args) - 1;
			unsigned walk = sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0 &&
			                strstr(args, "metal_index_walk=1") != NULL;

			index_walk(_mesa, walk);
			if (walk) {
				rw_print("indexed draws: every index walked on the processor (metal_index_walk=1)\n");
			}
		}
	}
	alioth_stats_setup();
	alioth_listener_fix();
	/* (the K40's, 11-15) MPS's image kernels applications make, done by this port: src/alioth_mps.m */
	extern void alioth_mps_install(void);
	alioth_mps_install();

	/* The struct Metal reads out of this device by raw pointer, filled here rather than on
	 * demand: the pointer is handed out without a lock, from whichever thread a renderer
	 * happens to be on, and here is the one moment when nobody can have asked yet. The
	 * name is Apple's own rule for a device that declines -- its -name with the spaces
	 * taken out (0x181a3ca0c) -- but the bytes are COPIED, which Apple's branch does not
	 * need to do: it keeps the autoreleased -UTF8String in a struct on its own stack and is
	 * done with it nine instructions later, while this one is answered to callers for as
	 * long as the device lives. See -targetDeviceInfo. */
	NSString *plain = [[self name] stringByReplacingOccurrencesOfString:@" "
								 withString:@""];
	const char *bytes = [plain UTF8String];

	snprintf(_targetName, sizeof(_targetName), "%s", bytes != NULL ? bytes : "");
	_target.target = 0;
	_target.version = 0;
	_target.name = _targetName;
	rw_print("targetDeviceInfo answers {0, 0, \"%s\"} -- _MTLDevice's own entry "
	         "answers NULL and Metal reads it without looking, so the precompiled pipelines "
	         "this device will be asked for are pipelines.%s\n", _target.name, _target.name);
	return self;
}

- (struct rwa_device *)mesaDevice
{
	return _mesa;
}

- (void)dealloc
{
	if (_mesa != NULL) {
		mesa.device_close(_mesa);
	}
	if (_gpu != IO_OBJECT_NULL) {
		IOServiceClose(_gpu);
	}
	if (_acceleratorService != IO_OBJECT_NULL) {
		IOObjectRelease(_acceleratorService);
	}
	[super dealloc];
}

/* The profile is what -[_MTLDevice initLimits] switches on, and it was swept on the device:
 * 0, 1 and 4 to 9 fill the limits table, while 2, 3 and 10 to 12 abort inside Apple on
 * `_limits.maxColorAttachments > 0`. 0 is taken because it is the lowest that works and
 * because its table (31 buffers, 16 samplers, 512 threads per threadgroup, 16 KB of
 * threadgroup memory, 8192 textures) is a plausible floor for this Adreno.
 *
 * "Which profile the hardware deserves is a separate question, to be answered when something
 * is drawn" -- and something has now been drawn, so here is the answer so far. This number is
 * the ONLY input Apple has for what this device supports: -[_MTLDevice initGPUFamilySupport]
 * switches on it and pushes a list of MTLGPUFamily into the vector that -supportsFamily:
 * searches. Profile 0 pushes Apple1 and Common1 and nothing else.
 *
 * That is why SpringBoard cannot start. Siri's orb prewarms an MPSImageGaussianBlur, and
 * MPSDevice::GetMPSDevice is a descending ladder of -supportsFamily: from Apple8 (1008) down
 * to Apple2 (1002) which returns NULL when none answers. It never asks about Apple1 -- the
 * constant 0x3e9 is nowhere in that function -- so the one family we claim is the one family
 * it does not want, and the process aborts in MPSKernel with "Failed to get MPSDevice"
 * (docs/metal.md 10.47). Profile 1 is the lowest that pushes Apple2.
 *
 * So the profile is a boot-arg (metal_profile=N), not because it should stay configurable but
 * because the cost of each step up has to be measured rather than argued: every family claimed
 * is a promise, and some of those promises this driver cannot keep. Answering LESS is not the
 * safe direction either -- an empty family vector makes
 * +[MTLFXSpatialScalerDescriptor supportsDevice:] take this for a discrete GPU and say yes
 * unconditionally -- so there is no answer here that is safe by default, only one that is
 * measured. Apple's own A11 driver answers 5.
 *
 * (the K40, 11-09) The whole ladder, read out of iOS 16.5's -initGPUFamilySupport (a jump table on the
 * profile, each rung adding to the one below): 0 Apple1 Common1; 1 + Apple2 (ASTC); 2 and 3 abort; 4 + Apple3
 * Common2 (Common2 promises tessellation, which this driver has not); 5 + Apple4 (tile shaders, imageblocks,
 * raster order groups: not here either); 6 + Apple5 Common3; 7 + Apple6 Metal3; 8 + Apple7; 9 + Apple8.
 */
/*
 * (the K40's) MPS asks the device's families through this -- MPSDevice::GetMPSDevice, Apple8 down to Apple2 -- and is
 * told none. MPSImage's and MPSNeuralNetwork's kernels are not in the system as AIR (iOS 16.5's IPSW has a metallib for
 * MPSFunctions, MPSMatrix and MPSRayIntersector only; an AGX device's driver supplies the rest), so with Apple2
 * claimed a Gaussian blur made on this device aborted in MPSDevice::GetLibrary (System Check metal.mps, 2026-11-10).
 * Told no family, MPSSupportsMTLDevice answers NO: Core Image and careful applications take their own roads, as at
 * profile 0. Every other caller is answered from the feature profile (Apple2: ASTC for engines).
 */
- (BOOL)supportsFamily:(MTLGPUFamily)family
{
	Dl_info info;

	if (dladdr(__builtin_return_address(0), &info) != 0 && info.dli_fname != NULL &&
	    strstr(info.dli_fname, "/MPSCore.framework/") != NULL) {
		return NO;
	}
	return [super supportsFamily:family];
}

- (NSUInteger)featureProfile
{
	static NSUInteger profile = (NSUInteger)-1;

	if (profile == (NSUInteger)-1) {
		char args[1024] = "";
		size_t size = sizeof(args) - 1;
		const char *at;

		/* (the K40's) 1 since 11-09: Apple2 (ASTC, which the driver samples natively; MPS answers) measured with no
		 * test lost -- Metal tab 57, GPU tab 83/83 -- once Core Image's Metal road worked (unbound samplers, shadow
		 * textures). metal_profile=0 claims Apple1 alone again */
		profile = 1;
		if (sysctlbyname("kern.bootargs", args, &size, NULL, 0) == 0 &&
		    (at = strstr(args, "metal_profile=")) != NULL && (at == args || at[-1] == ' ')) {
			profile = (NSUInteger)strtoul(at + strlen("metal_profile="), NULL, 10);
		}
		rw_print("feature profile %lu, which is what Metal reads this device's "
		         "whole capability surface out of (metal_profile= to change it; 0 claims Apple1 "
		         "alone, 1 adds Apple2, which is the lowest rung MPS asks about)\n",
		         (unsigned long)profile);
	}
	return profile;
}

/* A placeholder, and named as one: nothing has yet measured what the kernel's gemNew will
 * give in one allocation. It only has to be non-zero for initLimits to accept it. */
- (uint64_t)maxBufferLength
{
	return 256ULL << 20;
}

/*
 * The render pipeline, by the same rule as the compute one: both of _MTLDevice's entry points
 * go through its nil -compiler, so a driver that leaves them alone gets nil and no reason.
 *
 * One asymmetry is deliberate and is the measured road rather than a shortcut. When the
 * descriptor names no vertex function, the compiler library supplies a pass-through vertex
 * stage over the whole attachment -- which is exactly how air_run has drawn every fragment
 * shader of the corpus, 255 of them compared pixel by pixel (docs/air.md). A descriptor that
 * does name one passes both modules and nothing is generated.
 */
- (id)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
				     error:(NSError **)error
{
	static SEL bitcode;

	if (bitcode == NULL) {
		bitcode = sel_getUid("bitcodeData");
	}
	if (descriptor == nil) {
		return [self fail:error with:@"no render pipeline descriptor"];
	}
	if (_mesa == NULL) {
		return [self fail:error with:@"there is no GPU compiler here: either the Adreno "
					     @"was not started (gpu=1) or libhakios.air.dylib is "
					     @"missing or older than this driver"];
	}
	if (mesa.render_create == NULL) {
		/* The order of these two matters: the first version asked about render_create
		 * first and would have told a caller that a library which never loaded "can
		 * compute but not yet draw", which is a sentence about a library that is not
		 * there. */
		return [self fail:error with:@"this compiler library can compute but not yet "
					     @"draw"];
	}

	id vertex = [descriptor vertexFunction];
	id fragment = [descriptor fragmentFunction];

	/* (the K40's) no fragment function is Metal's depth-only pipeline -- a shadow map, a depth prepass -- and the
	 * compiler library makes an empty fragment stage for it (rwa_render_create with no fragment module, which it
	 * refuses with a colour attachment); this driver refused every such pipeline until 11-09 */
	if ((fragment != nil && ![fragment respondsToSelector:bitcode]) ||
	    (vertex != nil && ![vertex respondsToSelector:bitcode])) {
		return [self fail:error with:@"a function in this descriptor does not answer "
					     @"bitcodeData, so its AIR cannot be read"];
	}
	NSData *fragment_air = fragment != nil ? ((NSData *(*)(id, SEL))objc_msgSend)(fragment, bitcode) : nil;
	NSData *vertex_air = vertex != nil ?
	    ((NSData *(*)(id, SEL))objc_msgSend)(vertex, bitcode) : nil;

	if (fragment != nil && (fragment_air == nil || [fragment_air length] == 0)) {
		return [self fail:error with:@"the fragment function has no bitcode"];
	}

	struct rwa_render_shape shape = { .sample_count = (unsigned)[descriptor sampleCount] };

	/*
	 * THE COLOUR ATTACHMENTS, each one's format AND ITS BLEND STATE.
	 *
	 * The blend half is what the home screen was missing: with no blend state in the
	 * contract the library made every pipeline opaque, and CoreAnimation composites with
	 * PREMULTIPLIED ALPHA -- so a label layer whose background is transparent black was
	 * drawn as opaque black, which is the black box behind every icon name in the
	 * photographs.
	 *
	 * All eight are read, as the formats are, and for the same reason: Apple's array
	 * answers -objectAtIndexedSubscript: for every index in range and an attachment an
	 * application never touched holds Apple's own defaults -- blendingEnabled NO,
	 * writeMask All, the factors One and Zero, both operations Add (MTLRenderPipeline.h).
	 * Nothing is interpreted here. Every number goes across as Metal's own and the
	 * library maps the three enumerations by table, because a cast between them is wrong:
	 * MTLBlendFactor and pipe_blendfactor agree on two of nineteen values and
	 * MTLColorWriteMask's bits run in the opposite order to Gallium's colormask.
	 *
	 * `color_blend_count` is set to eight -- all eight entries filled in -- and NOT to
	 * the attachment count: a zero there means "this shape carries no blend state at
	 * all", which is the old opaque behaviour, and that is a thing this driver must never
	 * say by accident.
	 */
	for (unsigned i = 0; i < 8; i++) {
		MTLRenderPipelineColorAttachmentDescriptor *attachment =
		    [[descriptor colorAttachments] objectAtIndexedSubscript:i];
		unsigned format = attachment != nil ? (unsigned)[attachment pixelFormat] : 0;

		shape.color_format[i] = format;
		if (format != 0) {
			shape.color_count = i + 1;
		}
		if (attachment == nil) {
			/* an array that answered nil has no defaults to pass on, so this
			 * entry says what Metal's own untouched descriptor says: no
			 * blending, every channel written */
			shape.color_blend[i].write_mask = 0xf;   /* MTLColorWriteMaskAll */
			continue;
		}
		shape.color_blend[i].blending_enabled =
		    [attachment isBlendingEnabled] ? 1 : 0;
		shape.color_blend[i].rgb_blend_operation =
		    (unsigned)[attachment rgbBlendOperation];
		shape.color_blend[i].alpha_blend_operation =
		    (unsigned)[attachment alphaBlendOperation];
		shape.color_blend[i].source_rgb_blend_factor =
		    (unsigned)[attachment sourceRGBBlendFactor];
		shape.color_blend[i].destination_rgb_blend_factor =
		    (unsigned)[attachment destinationRGBBlendFactor];
		shape.color_blend[i].source_alpha_blend_factor =
		    (unsigned)[attachment sourceAlphaBlendFactor];
		shape.color_blend[i].destination_alpha_blend_factor =
		    (unsigned)[attachment destinationAlphaBlendFactor];
		shape.color_blend[i].write_mask = (unsigned)[attachment writeMask];
	}
	shape.color_blend_count = 8;
	/*
	 * And the measurement this was built to make: what the window server actually asks
	 * for, one line per attachment it has, printed BEFORE the library can refuse any of
	 * it. These are Metal's own numbers, so `blend 1 rgb 1/5 op 0 alpha 1/5 op 0` is
	 * premultiplied source-over (One, OneMinusSourceAlpha, Add) and `blend 1 rgb 4/5` is
	 * straight alpha instead -- the one distinction a boot log has to be able to make.
	 *
	 * THE LABEL IS HERE BECAUSE IT IS THE ANSWER. CoreAnimation builds a pipeline's
	 * label out of the specification it compiled: `encode_segment` emits a `B<mnemonic>`
	 * segment IF AND ONLY IF the fixed-function blend mode is not its "none" value
	 * (0x36), so `com.apple.coreanimation.draw.PBGRABsovXm_...` is a pipeline whose
	 * blending this descriptor carries and `com.apple.coreanimation.draw.PBGRAXm_...` is
	 * one that blends INSIDE ITS FRAGMENT SHADER and leaves this descriptor at Apple's
	 * defaults. One grep over a boot log then says which of the two the home screen is
	 * made of, which no amount of reading the enumerations can.
	 */
	bool blend_is_new = false;

	for (unsigned i = 0; i < shape.color_count; i++) {
		blend_is_new |= rw_blend_line(i, shape.color_format[i],
		                              &shape.color_blend[i]);
	}
	/* and the label, on a pipeline whose blend configuration has not been seen before:
	 * one per distinct configuration is the whole of what the label has to say, and the
	 * compositor has over a hundred of them per boot */
	if (blend_is_new) {
		NSString *label = [descriptor label];

		rw_print("blend: ... and the first such pipeline's label is %s\n",
		         label != nil ? [label UTF8String] : "(none)");
	}
	/* Both aspect formats, as Metal's descriptor has them, and the library requires
	 * them to name one texture: an application with a combined format sets the same
	 * MTLPixelFormat on both, because there is one attachment behind the two
	 * properties. Passing them through separately rather than folding them here is
	 * what lets the library refuse a descriptor that names two different formats by
	 * name instead of this driver picking one of them. */
	shape.depth_format = (unsigned)[descriptor depthAttachmentPixelFormat];
	shape.stencil_format = (unsigned)[descriptor stencilAttachmentPixelFormat];

	/*
	 * THE VERTEX DESCRIPTOR, which is what the window server asked this driver for and
	 * did not get: one pipeline specification was refused 80 times with "reads vertex
	 * attributes ([[stage_in]]), and this contract carries no vertex attribute layout"
	 * (docs/metal.md 10.44, 10.45), because the layout lives here and nowhere in the AIR.
	 *
	 * Both of Metal's arrays are read whole, index by index, and passed through as
	 * Metal's own numbers -- the library decides what it can honour and refuses the
	 * rest BY NAME, which is the half this driver must not do for it: a format a6xx
	 * cannot fetch and an offset past twelve bits are both things freedreno would take
	 * silently (air_metal.h has the register fields).
	 *
	 * There is no count to read on either side. Apple's arrays answer
	 * -objectAtIndexedSubscript: for every index in range and a descriptor an
	 * application never touched holds MTLVertexFormatInvalid in every attribute, which
	 * is what the library reads as "not configured" -- so the loop is the whole array
	 * and the formats decide. The range is Apple's 31 of each, from the feature tables,
	 * and asking past it would raise.
	 */
	MTLVertexDescriptor *vd = [descriptor vertexDescriptor];

	if (vd != nil) {
		unsigned configured = 0, highest = 0;

		for (unsigned i = 0; i < RWA_MAX_VERTEX_ATTRIBUTES; i++) {
			MTLVertexAttributeDescriptor *a =
			    [[vd attributes] objectAtIndexedSubscript:i];
			unsigned format = a != nil ? (unsigned)[a format] : 0;

			if (format == 0) {
				continue;
			}
			shape.vertex_attribute[i].format = format;
			shape.vertex_attribute[i].offset = (unsigned)[a offset];
			shape.vertex_attribute[i].buffer_index = (unsigned)[a bufferIndex];
			configured++;
			if ((unsigned)[a bufferIndex] > highest) {
				highest = (unsigned)[a bufferIndex];
			}
		}
		for (unsigned k = 0; k < RWA_MAX_VERTEX_BUFFERS; k++) {
			MTLVertexBufferLayoutDescriptor *l =
			    [[vd layouts] objectAtIndexedSubscript:k];

			if (l == nil) {
				continue;
			}
			shape.vertex_layout[k].stride = (unsigned)[l stride];
			shape.vertex_layout[k].step_function = (unsigned)[l stepFunction];
			shape.vertex_layout[k].step_rate = (unsigned)[l stepRate];
		}
		if (configured > 0) {
			rw_print("this pipeline's vertex descriptor configures %u "
			         "attribute%s, the highest from buffer index %u\n", configured,
			         configured == 1 ? "" : "s", highest);
		}
	}

	char why[512] = { 0 };
	struct rwa_render_info info = { 0 };
	uint64_t made = mach_absolute_time();
	struct rwa_render *render = mesa.render_create(_mesa,
	    vertex_air != nil ? [vertex_air bytes] : NULL,
	    vertex_air != nil ? [vertex_air length] : 0,
	    vertex != nil ? [[vertex name] UTF8String] : NULL,
	    fragment_air != nil ? [fragment_air bytes] : NULL, fragment_air != nil ? [fragment_air length] : 0,
	    fragment != nil ? [[fragment name] UTF8String] : NULL, &shape, &info, why, sizeof(why));

	alioth_stat(ST_PIPELINE, made);         /* (the K40's, 11-16: metal_stats=1 says what making pipelines costs) */

	if (render == NULL) {
		/* PRINTED as well as returned, and RW_AGAIN because the same specification
		 * is asked for over and over: -fail: puts the sentence in an NSError and
		 * nothing more, and whether anyone ever sees it is then the caller's
		 * business -- CoreAnimation discards this error and retries. A refusal that
		 * reaches no log is a refusal nobody can grep for, which makes the whole
		 * "refused by name" discipline unobservable from a boot: one pipeline
		 * specification was declined 80 times over 42 lives of backboardd before the
		 * vertex layout existed, and that number had to be counted by hand. */
		RW_AGAIN("this render pipeline is refused: %s\n", why);
		return [self fail:error with:[NSString stringWithUTF8String:why]];
	}
	/* and what the library made of it, in GALLIUM's bits: for any mask but All, None,
	 * green|blue and red|alpha these nibbles must DIFFER from the writeMask printed
	 * above, because the two enumerations number their channels in opposite directions.
	 * A log where 0xe went in and 0xe came back is a log saying nothing reversed them. */
	if (shape.color_count > 0) {
		rw_blend_result(info.blend_enabled_mask, info.color_write_masks);
	}
	return [[AliothMetalRenderPipeline alloc] initWithAliothDevice:self
								 render:render
								   info:&info
							     descriptor:descriptor];
}

/* (the K40's) with Metal's reflection of what was built, which SpriteKit and SceneKit bind by:
 * AliothMetalArgument says how */
- (id)newRenderPipelineStateWithDescriptor:(id)descriptor
				   options:(NSUInteger)options
				reflection:(id *)reflection
				     error:(NSError **)error
{
	(void)options;
	id state = [self newRenderPipelineStateWithDescriptor:descriptor error:error];

	if (reflection != NULL) {
		*reflection = state != nil ? [state aliothReflection] : nil;
	}
	return state;
}

/*
 * The asynchronous forms, and they are not a convenience: without them Metal's own versions
 * send the pipeline request to the nil compiler, return, and NEVER CALL THE HANDLER -- so an
 * application that builds a pipeline asynchronously waits for ever instead of being told no.
 * Reversing the four entry points is what turned that up (0x181aabc48 and 0x181aabccc both
 * end in a stack block handed to the compiler), and a hang is the one failure mode that
 * cannot be read out of a log.
 *
 * Building synchronously and calling the handler at once is allowed: Metal does not promise
 * the handler runs later, only that it runs.
 */
- (void)newRenderPipelineStateWithDescriptor:(id)descriptor
			   completionHandler:(void (^)(id, NSError *))handler
{
	NSError *error = nil;
	id state = [self newRenderPipelineStateWithDescriptor:descriptor error:&error];

	if (handler != NULL) {
		handler(state, error);
	}
	[state release];
}

- (void)newRenderPipelineStateWithDescriptor:(id)descriptor
				     options:(NSUInteger)options
			   completionHandler:(void (^)(id, id, NSError *))handler
{
	NSError *error = nil;
	id reflection = nil;
	id state = [self newRenderPipelineStateWithDescriptor:descriptor
						     options:options
						  reflection:&reflection
						       error:&error];

	if (handler != NULL) {
		handler(state, reflection, error);
	}
	[state release];
}

/*
 * (the K40's) A library from source, asynchronously: Flutter's engine (Impeller) makes an application's own fragment
 * programs this way. Metal's own form of it was never tried on this device; its synchronous form is, every round
 * (System Check's source-built kernels), so this one is made of that one and answers at once, like the pipelines above.
 */
- (void)newLibraryWithSource:(NSString *)source
		     options:(id)options
	   completionHandler:(void (^)(id, NSError *))handler
{
	NSError *error = nil;
	id library = [self newLibraryWithSource:source options:options error:&error];

	if (handler != NULL) {
		handler(library, error);
	}
	[library release];
}

/*
 * The mesh forms are the opposite hazard: they are NOT routed through the compiler, they ask
 * the mesh descriptor for a plain render pipeline descriptor and re-enter one of the four
 * forms above on self (0x181aabf60 and its three neighbours). Inherited, they would hand a
 * mesh pipeline to a vertex-and-fragment builder and produce something built wrong instead of
 * a refusal. Mesh shaders are an A14-and-later feature and nothing here implements them.
 */
- (id)newRenderPipelineStateWithMeshDescriptor:(id)descriptor
				       options:(NSUInteger)options
				    reflection:(id *)reflection
					 error:(NSError **)error
{
	(void)descriptor; (void)options;
	if (reflection != NULL) {
		*reflection = nil;
	}
	return [self fail:error with:@"mesh pipelines are not implemented, and the inherited "
				     @"path would have built this one as a vertex pipeline"];
}

- (void)newRenderPipelineStateWithMeshDescriptor:(id)descriptor
					 options:(NSUInteger)options
			       completionHandler:(void (^)(id, id, NSError *))handler
{
	NSError *error = nil;

	(void)[self newRenderPipelineStateWithMeshDescriptor:descriptor options:options
						 reflection:NULL error:&error];
	if (handler != NULL) {
		handler(nil, nil, error);
	}
}

/* A texture is Metal's descriptor handed through to the compiler library in Metal's own
 * terms; a pixel format it cannot translate is refused by name, because a format that is
 * almost right computes a wrong picture instead of failing. */
/*
 * THE SELECTORS THE PROTOCOLS DO NOT LIST, and this is the second time one of them has killed a
 * process. owes.py counts what the protocols require and found nothing missing; these are
 * declared on Apple's counterpart CLASSES -- AGXA11FamilyDevice and IOGPUMetalDevice -- which our
 * device does not descend from, so nothing in the chain answers them and no protocol says so.
 * tools/metal/owesclass.py counts that other list: 343 such selectors, 72 of which something in
 * this image actually sends, and NONE of the 72 behind a -respondsToSelector:. QuartzCore does not
 * ask, it sends. So every one of them is terminate(), not a composite that merely looks wrong --
 * which is what setProtectionOptions: did to the window server and what the first of these just
 * did to mediaserverd.
 *
 * A texture LAYOUT answers bytes-per-row, image stride, size and alignment for a descriptor
 * without allocating anything, so CoreAnimation can size an IOSurface before it has a texture.
 * nil is the honest answer rather than a measured one: CA::Render::new_mtl_texture_layout hands
 * our result straight back to its own caller, and that caller is in no other image of this cache,
 * so whether a nil is tolerated is unknown. If the log says it is not, the next step is a small
 * object over the arithmetic -newTextureWithDescriptor: below already does.
 */
- (id)newTextureLayoutWithDescriptor:(MTLTextureDescriptor *)descriptor
			isHeapOrBufferBacked:(BOOL)backed
{
	(void)descriptor;
	(void)backed;
	RW_ONCE("aliothmetal: a texture layout was asked for and this driver has none to give; "
		"CoreAnimation sizes a surface with it before any texture exists, and nil is the "
		"answer until a boot says nil is not tolerated\n");
	return nil;
}

/*
 * A resource group names resources whose cache lines the GPU may drop at the end of a pass -- an
 * AGX cache-management optimisation this port has no control over. nil here is not a guess: the
 * caller tests it (cbz x0 in CA::OGL::MetalContext::mark_cache_drop_hints) and composites without
 * it, and a nil also leaves the counter at zero, which makes -encodeCacheHintTag:... and
 * -encodeCacheHintFinalize:... unreachable. One nil answers three selectors, which is the right
 * shape: refuse where the decision is made rather than at each leaf.
 */
- (id)newResourceGroupFromResources:(const id *)resources count:(NSUInteger)count
{
	(void)resources;
	(void)count;
	return nil;
}

/*
 * Overriding this keeps _MTLDevice's own body from running on our device, and that body is what
 * sends -copyIOSurfaceSharedTextureProperties: and -sparseSurfaceDefaultValue, neither of which
 * we answer. So one override closes three. It agrees with -newSharedTextureHandle below, which
 * answers nil for the same reason: nothing here is shared between processes.
 */
- (id)newSharedTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
{
	(void)descriptor;
	return nil;
}

/*
 * A texture over memory the CALLER allocated, which CoreAnimation's update_texture stores and
 * uses (docs/metal.md 10.48, selector 5 of the class-declared list). It is answered by name
 * rather than left unrecognized, because an unrecognized selector is terminate() and a named nil
 * is a line in the log -- mediaserverd died 43 times on the one above this before it was
 * answered at all.
 *
 * nil and not a texture, because the contract has no call for it. rwa_texture_from_surface takes
 * an IOSurface, which the kernel hands over as a buffer (kHakiosSurface); a bare pointer into
 * the caller's address space is a different import, and a texture made by copying instead would
 * be wrong in a way nothing would report: the caller writes to its own pages and expects the
 * texture to change.
 */
- (id)newTextureWithBytesNoCopy:(void *)bytes length:(NSUInteger)length
		     descriptor:(MTLTextureDescriptor *)descriptor
		    deallocator:(void (^)(void *, NSUInteger))deallocator
{
	(void)bytes;
	(void)length;
	(void)descriptor;
	(void)deallocator;
	RW_ONCE("aliothmetal: a texture over the caller's own memory was asked for, and the "
		"contract has no import for a bare pointer -- only for an IOSurface. Copying "
		"instead would be worse than nil: the caller writes to its pages and expects the "
		"texture to follow\n");
	return nil;
}

- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
{
	char why[256] = { 0 };

	if (_mesa == NULL) {
		rw_print("a texture needs the compiler library\n");
		return nil;
	}
	struct rwa_texture_shape shape = {
		.pixel_format = (unsigned)[descriptor pixelFormat],
		.type = (unsigned)[descriptor textureType],
		.width = (unsigned)[descriptor width],
		.height = (unsigned)[descriptor height],
		.depth = (unsigned)[descriptor depth],
		.array_length = (unsigned)[descriptor arrayLength],
		.mip_levels = (unsigned)[descriptor mipmapLevelCount],
		.sample_count = (unsigned)[descriptor sampleCount],
		.usage = (unsigned)[descriptor usage],
	};
	/*
	 * (the K40's, 11-16) MTLStorageModeMemoryless: a texture whose contents live only in the GPU's tile memory during a
	 * pass (Metal allows it only as an attachment that is not loaded or stored). Its memory is made at its first real
	 * use (-mesaTexture), not here: a multisample attachment resolved in the tiles (alioth_tile_resolve_fits) is never
	 * used at all -- Flutter's Impeller makes its 4x targets memoryless on an Apple-family device, ~44 MB for a
	 * full-screen BGRA8 one. One with a swizzle is made at once (rare). Boot-arg metal_lazy_memoryless=0: at once.
	 */
	BOOL lazy = [descriptor storageMode] == MTLStorageModeMemoryless && alioth_lazy_memoryless() &&
	    alioth_swizzle_is_identity([descriptor swizzle]);
	struct rwa_texture *texture = lazy ? NULL : mesa.texture_create(_mesa, &shape, why, sizeof(why));

	if (texture == NULL && !lazy) {
		rw_print("%s\n", why);
		return nil;
	}
	AliothMetalTexture *made = [[AliothMetalTexture alloc] initWithAliothDevice:self texture:texture shape:&shape];

	if (made != nil && lazy) {
		[made aliothSetLazy];
		__atomic_fetch_add(&alioth_memoryless_counts[0], 1, __ATOMIC_RELAXED);
		return made;
	}

	/* (the K40's) MTLTextureDescriptor.swizzle: what sampling it reads (nil when that cannot be done: a
	 * texture whose channels came back in another order would be found much later, by a picture) */
	if (made != nil && ![made aliothSetSwizzle:[descriptor swizzle]]) {
		[made release];
		return nil;
	}
	return made;
}

- (id)aliothTileProxyLike:(id)texture
{
	NSUInteger format = [texture pixelFormat], w = [texture width], h = [texture height];
	NSString *key = [NSString stringWithFormat:@"%lu %lux%lu", (unsigned long)format, (unsigned long)w, (unsigned long)h];
	id proxy;

	@synchronized (self) {
		if (_tileProxies == nil) {
			_tileProxies = [[NSMutableDictionary alloc] init];
		}
		if ((proxy = [_tileProxies objectForKey:key]) == nil && [_tileProxies count] < 8) {
			MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h
			    mipmapped:NO];

			d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
			d.storageMode = MTLStorageModePrivate;
			if ((proxy = [self newTextureWithDescriptor:d]) != nil) {
				[_tileProxies setObject:proxy forKey:key];
				[proxy release];
				rw_print("a multisample pass into an IOSurface resolves in the tiles into a texture of the driver's own "
				         "(%s), copied into the surface by a blit\n", [key UTF8String]);
			}
		}
	}
	return proxy;
}

/* The sampler's own base class exists and owes its protocol nothing, so this is the cheapest
 * object in the driver: the state goes to the compiler library, which maps it the same way it
 * maps a shader's own `constexpr sampler` word -- one vocabulary, so the two can be checked
 * against each other (docs/air.md 3.3). */
- (id)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)descriptor
{
	char why[256] = { 0 };

	if (_mesa == NULL) {
		rw_print("a sampler needs the compiler library\n");
		return nil;
	}
	struct rwa_sampler_state state = {
		.address = { (unsigned)[descriptor sAddressMode],
			     (unsigned)[descriptor tAddressMode],
			     (unsigned)[descriptor rAddressMode] },
		.min_filter = (unsigned)[descriptor minFilter],
		.mag_filter = (unsigned)[descriptor magFilter],
		.mip_filter = (unsigned)[descriptor mipFilter],
		.compare_function = (unsigned)[descriptor compareFunction],
		.max_anisotropy = (unsigned)[descriptor maxAnisotropy],
		.normalized_coordinates = [descriptor normalizedCoordinates] ? 1 : 0,
		.lod_min = [descriptor lodMinClamp],
		.lod_max = [descriptor lodMaxClamp],
	};
	struct rwa_sampler *sampler = mesa.sampler_create(_mesa, &state, why, sizeof(why));

	if (sampler == NULL) {
		rw_print("%s\n", why);
		return nil;
	}
	return [[AliothMetalSampler alloc] initWithAliothDevice:self
							 sampler:sampler
						      descriptor:descriptor];
}

/*
 * The depth/stencil state, which _MTLDevice does not implement at all: unlike -compiler,
 * whose body is `mov x0, #0; ret`, this selector is simply absent from the base class's
 * method list, so the whole of it is a driver's. (Apple's own is AGXA11FamilyDepthStencilState
 * over the same _MTLDepthStencilState this one inherits.)
 *
 * MTLDepthStencilDescriptor is read here, in Metal's words, and translated by the compiler
 * library -- which is where the two enumerations that do NOT line up are turned over:
 * MTLStencilOperationInvert is 5 and Gallium's INVERT is 7, so a cast would turn "invert the
 * stencil" into "increment it and wrap", and that is a different picture rather than a
 * failure. This side only reads properties and names them.
 */
- (id)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)descriptor
{
	char why[256] = { 0 };

	if (descriptor == nil) {
		rw_print("a depth/stencil state needs a descriptor\n");
		return nil;
	}
	if (_mesa == NULL) {
		rw_print("a depth/stencil state needs the compiler library\n");
		return nil;
	}
	if (mesa.depth_stencil_create == NULL) {
		rw_print("this compiler library has no depth/stencil state, so it "
		         "is older than this driver and cannot test depth\n");
		return nil;
	}

	/* frontFaceStencil and backFaceStencil are null_resettable: the setter takes nil
	 * and the getter hands back Metal's default descriptor, so both are read without a
	 * nil check -- and when one is nil anyway, the zeroed face left behind is compare
	 * Always with every operation Keep, which is that same default. */
	MTLStencilDescriptor *faces[2] = { [descriptor frontFaceStencil],
					   [descriptor backFaceStencil] };
	struct rwa_depth_stencil_state state = {
		.depth_compare_function = (unsigned)[descriptor depthCompareFunction],
		.depth_write_enabled = [descriptor isDepthWriteEnabled] ? 1 : 0,
	};
	struct rwa_stencil_face *out[2] = { &state.front, &state.back };

	for (unsigned i = 0; i < 2; i++) {
		if (faces[i] == nil) {
			*out[i] = (struct rwa_stencil_face){
				.compare_function = MTLCompareFunctionAlways,
				.read_mask = 0xffffffff, .write_mask = 0xffffffff,
			};
			continue;
		}
		*out[i] = (struct rwa_stencil_face){
			.compare_function = (unsigned)[faces[i] stencilCompareFunction],
			.stencil_fail_operation = (unsigned)[faces[i] stencilFailureOperation],
			.depth_fail_operation = (unsigned)[faces[i] depthFailureOperation],
			.depth_stencil_pass_operation =
			    (unsigned)[faces[i] depthStencilPassOperation],
			.read_mask = (unsigned)[faces[i] readMask],
			.write_mask = (unsigned)[faces[i] writeMask],
		};
	}

	struct rwa_depth_stencil *made = mesa.depth_stencil_create(_mesa, &state, why,
								   sizeof(why));

	if (made == NULL) {
		rw_print("%s\n", why);
		return nil;
	}
	return [[AliothMetalDepthStencilState alloc] initWithAliothDevice:self
								     state:made
								descriptor:descriptor];
}

/* _MTLDevice's own newCommandQueue and newCommandQueueWithMaxCommandBufferCount: are real
 * and both end here, where its body is `mov x0, #0; ret` (0x181aac688) -- a refusal that
 * announces itself as nothing at all. */
/*
 * -[MTLDevice newArgumentEncoderWithArguments:], the path an application takes when it
 * describes the set itself instead of taking it from a shader.
 *
 * Everything this encoder needs is in the descriptors -- how many members, which kind
 * each is, and therefore the length and the alignment -- and that is the whole of the
 * layout, because the records are keyed by Metal's `[[id(n)]]` and the FLAT index each
 * member is bound at comes from the pipeline's own shader at the draw. So an encoder made
 * this way records exactly as one made from a module does.
 *
 * Three shapes are refused BY NAME rather than encoded into something, each because the
 * frontend refuses the matching shader when it translates it (docs/air.md 8.2.1), so a
 * record of ours could never be asked for:
 *
 *   - a member that is not a pointer, a texture or a sampler: a VALUE inside the set,
 *     which this frontend binds nothing for;
 *   - an array of descriptors (arrayLength above 1), which no module in reach declares
 *     and which a shader could index at run time;
 *   - indices with a gap in them. Metal's own encodedLength is over the highest index, so
 *     a set declaring [[id(0)]] and [[id(5)]] is 48 bytes and not 16 -- and this library
 *     answers 8 bytes per member. Saying so is better than handing back a length the
 *     application would allocate too little memory from.
 */
- (id)newArgumentEncoderWithArguments:(NSArray *)arguments
{
	struct rwa_argbuf_layout layout = { 0 };
	NSUInteger count = [arguments count];

	if (mesa.argbuf_encode_buffer == NULL || mesa.module_argbufs == NULL) {
		rw_print("this compiler library has no argument buffers in it, so "
		         "an encoder would record what no draw could read\n");
		return nil;
	}
	if (count == 0 || count > RWA_MAX_ARGBUF_MEMBERS) {
		rw_print("an argument encoder of %lu members: this driver records "
		         "1 to %u\n", (unsigned long)count, RWA_MAX_ARGBUF_MEMBERS);
		return nil;
	}
	layout.metal_index = ~0u;      /* the application binds it where it likes */
	layout.alignment = 8;
	layout.member_count = (unsigned)count;
	layout.encoded_length = 8 * (unsigned)count;

	uint64_t seen = 0;
	for (NSUInteger i = 0; i < count; i++) {
		MTLArgumentDescriptor *d = [arguments objectAtIndex:i];
		NSUInteger index = [d index];
		NSUInteger type = [d dataType];
		NSUInteger array = [d arrayLength];
		unsigned kind;

		switch (type) {
		case MTLDataTypePointer: kind = RWA_ARGBUF_BUFFER; break;
		case MTLDataTypeTexture: kind = RWA_ARGBUF_TEXTURE; break;
		case MTLDataTypeSampler: kind = RWA_ARGBUF_SAMPLER; break;
		default:
			rw_print("member %lu of this argument encoder is "
			         "MTLDataType %lu, and this port binds a buffer, a texture or a "
			         "sampler member: a value inside a set is refused when the "
			         "shader is translated\n", (unsigned long)index,
			         (unsigned long)type);
			return nil;
		}
		if (array > 1) {
			rw_print("member %lu of this argument encoder is an array "
			         "of %lu descriptors, and this port's frontend refuses a member "
			         "spanning more than one descriptor index\n",
			         (unsigned long)index, (unsigned long)array);
			return nil;
		}
		if (index >= count || (seen & (1ull << index)) != 0) {
			rw_print("this argument encoder has %lu members and one of "
			         "them is index %lu: Metal's encodedLength is over the highest "
			         "index, so this driver will not answer a length for indices "
			         "with a gap or a repeat in them\n", (unsigned long)count,
			         (unsigned long)index);
			return nil;
		}
		seen |= 1ull << index;
		layout.members[i].id = (unsigned)index;
		layout.members[i].kind = kind;
		/* The flat index is the SHADER's to allocate, and there is no shader here:
		 * the draw takes it from the pipeline's own resource list, where the member
		 * is named by (set, id) exactly as the application named it. */
		layout.members[i].index = ~0u;
	}
	return [[AliothMetalArgumentEncoder alloc] initWithAliothDevice:self layout:&layout
							      fromModule:NO];
}

/* The iOS 16 form, which takes a reflection object (MTLBufferBinding) instead of
 * descriptors. Declined by name: every reflection object in this process comes from
 * Metal's own compiler, which is nil here (docs/metal.md 10.7), so an application that
 * has one did not get it from us and this driver has nothing to read out of it. */
- (id)newArgumentEncoderWithBufferBinding:(id)binding
{
	(void)binding;
	rw_print("-newArgumentEncoderWithBufferBinding: takes a reflection "
	         "object, and reflection on this port needs Metal's own compiler, which is "
	         "nil; ask a function for an encoder (-newArgumentEncoderWithBufferIndex:) or "
	         "describe the set with MTLArgumentDescriptors\n");
	return nil;
}

/*
 * And the function path, which the method installed into Metal's own _MTLFunction
 * forwards here.
 * The layout is read out of the function's bitcode -- the one thing this port has that
 * Metal's reflection has not -- so the numbers are the module's own.
 */
- (id)aliothArgumentEncoderForFunction:(id)function bufferIndex:(NSUInteger)index
{
	static SEL bitcode;

	if (bitcode == NULL) {
		bitcode = sel_getUid("bitcodeData");
	}
	if (_mesa == NULL || mesa.module_argbufs == NULL) {
		rw_print("no compiler library, so the argument buffer layout of "
		         "this function cannot be read\n");
		return nil;
	}
	if (function == nil || ![function respondsToSelector:bitcode]) {
		rw_print("this function does not answer bitcodeData, so its "
		         "argument buffers cannot be read\n");
		return nil;
	}
	NSData *air = ((NSData *(*)(id, SEL))objc_msgSend)(function, bitcode);

	if (air == nil || [air length] == 0) {
		rw_print("this function has no bitcode\n");
		return nil;
	}

	char why[512] = { 0 };
	struct rwa_argbuf_layout sets[8];
	unsigned count = 0;

	if (mesa.module_argbufs(_mesa, [air bytes], [air length],
				[[function name] UTF8String], sets,
				(unsigned)(sizeof(sets) / sizeof(sets[0])), &count, why,
				sizeof(why)) != 0) {
		/* the frontend's own sentence, passed through: it names what it refused */
		rw_print("%s\n", why);
		return nil;
	}
	for (unsigned i = 0; i < count; i++) {
		if (sets[i].metal_index != (unsigned)index) {
			continue;
		}
		return [[AliothMetalArgumentEncoder alloc] initWithAliothDevice:self
									  layout:&sets[i]
								      fromModule:YES];
	}
	/* Metal's own words for this, and its own reason: there is no argument buffer at
	 * that index. Ours says which indices there ARE, because an application that asked
	 * for the wrong one has no other way to find out. */
	char which[96] = "";

	for (unsigned i = 0; i < count; i++) {
		char one[16];

		snprintf(one, sizeof(one), "%s%u", i ? ", " : " at ", sets[i].metal_index);
		strlcat(which, one, sizeof(which));
	}
	rw_print("bufferIndex %lu does not identify an argument buffer: this function "
	         "declares %u%s\n", (unsigned long)index, count, which);
	return nil;
}

- (id)newCommandQueueWithDescriptor:(id)descriptor
{
	/* Apple's own -newCommandQueue and -newCommandQueueWithMaxCommandBufferCount: build a
	 * descriptor and end here, so one usually arrives; when this is called directly with
	 * nil, one is made, because the base class validates it and refuses nil. */
	id use = descriptor != nil ? [[descriptor retain] autorelease] :
	    [[[MTLCommandQueueDescriptor alloc] init] autorelease];

	return [[AliothMetalCommandQueue alloc] initWithAliothDevice:self descriptor:use];
}

/*
 * Where subsystem (1) is finally asked to do its work.
 *
 * Both pipeline entry points of _MTLDevice route through -[_MTLDevice compiler], which is
 * `mov x0, #0; ret`, so a driver that leaves them alone gets nil and no error -- which is
 * exactly what this device did before this method existed. Overriding them, as AGX does, is
 * what keeps us out of Apple's compiler: the AIR comes from the function object and goes to
 * our own front end.
 *
 * The cost of that road, named in docs/metal.md 10.7, was that -newFunctionWithName:constantValues:
 * and -[MTLFunction reflectionWithOptions:] returned nil. (The K40's, corrected 11-16: function
 * constants work -- System Check's metal.constants, 11-09 -- and reflection is built from the
 * AIR's metadata, rwa_render_arguments.)
 */
- (id)newComputePipelineStateWithDescriptor:(id)descriptor
				    options:(NSUInteger)options
				 reflection:(id *)reflection
				      error:(NSError **)error
{
	(void)options;
	id state = [self pipelineForFunction:[descriptor computeFunction] descriptor:descriptor error:error];

	/* (the K40's) Metal's reflection of it, which was nil: AliothMetalArgument */
	if (reflection != NULL) {
		*reflection = state != nil ? [state aliothReflection] : nil;
	}
	return state;
}

- (id)newComputePipelineStateWithFunction:(id)function
				  options:(NSUInteger)options
			       reflection:(id *)reflection
				    error:(NSError **)error
{
	(void)options;
	id state = [self newComputePipelineStateWithFunction:function error:error];

	if (reflection != NULL) {
		*reflection = state != nil ? [state aliothReflection] : nil;
	}
	return state;
}

- (id)newComputePipelineStateWithDescriptor:(id)descriptor error:(NSError **)error
{
	return [self pipelineForFunction:[descriptor computeFunction] descriptor:descriptor
				  error:error];
}

/* _MTLDevice's own version of this builds an MTLComputePipelineDescriptorInternal and
 * re-sends to self, so overriding it is not strictly needed -- but a descriptor is what the
 * pipeline state's base class demands, and making one here keeps the three entry points
 * reaching the same code with the same arguments. */
/* The same hole on the compute side, and the same reason. */
- (void)newComputePipelineStateWithFunction:(id)function
			  completionHandler:(void (^)(id, NSError *))handler
{
	NSError *error = nil;
	id state = [self newComputePipelineStateWithFunction:function error:&error];

	if (handler != NULL) {
		handler(state, error);
	}
	[state release];
}

- (void)newComputePipelineStateWithDescriptor:(id)descriptor
				      options:(NSUInteger)options
			    completionHandler:(void (^)(id, id, NSError *))handler
{
	NSError *error = nil;
	id reflection = nil;
	id state = [self newComputePipelineStateWithDescriptor:descriptor
						      options:options
						   reflection:&reflection
							error:&error];

	if (handler != NULL) {
		handler(state, reflection, error);
	}
	[state release];
}

/* (the K40's) and the function form of it, which Metal's own sends to the nil compiler as well */
- (void)newComputePipelineStateWithFunction:(id)function
				    options:(NSUInteger)options
			  completionHandler:(void (^)(id, id, NSError *))handler
{
	NSError *error = nil;
	id reflection = nil;
	id state = [self newComputePipelineStateWithFunction:function options:options reflection:&reflection
						       error:&error];

	if (handler != NULL) {
		handler(state, reflection, error);
	}
	[state release];
}

- (id)newComputePipelineStateWithFunction:(id)function error:(NSError **)error
{
	Class internal = objc_getClass("MTLComputePipelineDescriptorInternal");
	id descriptor = internal != Nil ? [[internal alloc] init] :
	    (id)[[MTLComputePipelineDescriptor alloc] init];

	if (descriptor == nil) {
		return [self fail:error with:@"no pipeline descriptor class to build one from"];
	}
	[descriptor setComputeFunction:function];
	id state = [self pipelineForFunction:function descriptor:descriptor error:error];

	[descriptor release];
	return state;
}

/* One place where a function becomes a pipeline, so that the three entry points above
 * cannot drift apart. */
- (id)pipelineForFunction:(id)function descriptor:(id)descriptor error:(NSError **)error
{
	static SEL bitcode;

	if (bitcode == NULL) {
		bitcode = sel_getUid("bitcodeData");
	}
	if (function == nil) {
		return [self fail:error with:@"the descriptor has no compute function"];
	}
	if (_mesa == NULL) {
		return [self fail:error with:@"there is no GPU compiler here: either the Adreno "
					     @"was not started (gpu=1) or libhakios.air.dylib "
					     @"is missing"];
	}
	if (![function respondsToSelector:bitcode]) {
		return [self fail:error with:@"this function does not answer bitcodeData, so its "
					     @"AIR cannot be read"];
	}
	NSData *air = ((NSData *(*)(id, SEL))objc_msgSend)(function, bitcode);

	if (air == nil || [air length] == 0) {
		return [self fail:error with:@"the function has no bitcode"];
	}

	char why[512] = { 0 };
	struct rwa_compute_info info = { 0 };
	uint64_t made = mach_absolute_time();
	struct rwa_compute *compute = mesa.compute_create(_mesa, [air bytes], [air length],
							  [[function name] UTF8String], &info,
							  why, sizeof(why));

	alioth_stat(ST_PIPELINE, made);
	if (compute == NULL) {
		/* The front end's own sentence, passed through rather than replaced: it says
		 * which construct it refused, and an application can act on that. */
		return [self fail:error with:[NSString stringWithUTF8String:why]];
	}
	return [[AliothMetalComputePipeline alloc] initWithAliothDevice:self
								 compute:compute
								    info:&info
							      descriptor:descriptor];
}

- (id)fail:(NSError **)error with:(NSString *)reason
{
	if (error != NULL) {
		*error = [NSError errorWithDomain:@"AliothMetal" code:1
					 userInfo:@{ NSLocalizedDescriptionKey: reason }];
	}
	return nil;
}

/*
 * The rest of what MTLDevice and MTLDeviceSPI require.
 *
 * Measured on the phone: 44 of the methods those two protocols require are answered by
 * nothing in the _MTLDevice chain (docs/metal.md 10.8). Until they are answered, any
 * application that asks one gets "unrecognized selector" and dies -- and that matters more
 * than it looks, because the gates inside Metal are assertions, so a process that asks a
 * question this device cannot answer does not degrade, it aborts, and launchd restarts it.
 *
 * So each of these answers, and each answers HONESTLY: a capability we have not got is
 * declined rather than claimed, a quantity we do not track says so in its comment rather
 * than inventing a number that something would then rely on. Where a number is a placeholder
 * it is marked as one; where the right authority is the compiler library rather than this
 * file, that is written down, because the next person to touch it will want to know.
 */

- (uint64_t)registryID
{
	/* Not invented: the registry's own identifier for the service Metal handed us. */
	uint64_t id = 0;

	if (_acceleratorService != IO_OBJECT_NULL &&
	    IORegistryEntryGetRegistryEntryID(_acceleratorService, &id) == KERN_SUCCESS) {
		return id;
	}
	return 0;
}

/* The a635 runs up to 1024 threads in a threadgroup, which is also what every pipeline the
 * compiler library has compiled reports back (10.15). The per-dimension limits are Metal's
 * usual shape for that; the authority should become the library itself once the contract has
 * a call for it. */
- (MTLSize)maxThreadsPerThreadgroup { return MTLSizeMake(1024, 1024, 64); }

/* The number _MTLDevice's own limits table was filled with for this feature profile. Also a
 * placeholder in the same sense: the hardware's figure belongs to Mesa, not here. */
- (NSUInteger)maxThreadgroupMemoryLength { return 16384; }

- (BOOL)hasUnifiedMemory { return YES; }   /* one memory on this SoC, shared with the CPU */

/* Nothing here tracks allocation yet, and two of these are read by applications deciding how
 * much to allocate, so they answer a figure that is plausible for this phone rather than 0,
 * which would read as "allocate nothing". That they are not measured is the point of this
 * comment. */
- (uint64_t)recommendedMaxWorkingSetSize { return 512ULL << 20; }
- (uint64_t)currentAllocatedSize         { return 0; }
- (uint64_t)sharedMemorySize             { return 512ULL << 20; }
- (uint64_t)dedicatedMemorySize          { return 0; }   /* none: the memory is shared */
- (uint64_t)maxBufferLengthInternal      { return 256ULL << 20; }

- (BOOL)isLowPower      { return NO; }
- (BOOL)isHeadless      { return NO; }
- (BOOL)isRemovable     { return NO; }
- (BOOL)supportPriorityBand { return NO; }

/* Declined rather than claimed: no sparse textures, and a yes here would be acted on.
 *
 * Depth24Unorm_Stencil8 stays NO now that there IS a depth path, and it is not a leftover:
 * Metal's own header marks that format API_UNAVAILABLE(ios), the compiler library refuses it
 * by name for the same reason, and iOS depth is Depth16Unorm, Depth32Float or
 * Depth32Float_Stencil8 -- which this device does answer for. A yes here would offer a
 * format no texture could be made of. */
- (BOOL)isDepth24Stencil8PixelFormatSupported { return NO; }

/*
 * (2026-12-06, R-9 G5) Three answers CoreAnimation's new_metal_context reads, given here and no longer left to Apple's
 * tables. _MTLDevice's getters forward to its _MTLDeviceFeatureQueries (+0x160), whose answers follow the families the
 * feature profile pushed -- so a metal_profile= or one family more would move them without anybody deciding it, and
 * each decides a road of the compositor. Each is the answer Apple's table gives today at profile 1 (R-9 section 3), so
 * nothing a working application sees changes:
 *   - tile shaders NO (= supportsFamily:Apple4, NO): the tile entry points of AliothMetalRenderEncoder are stubs and
 *     the Adreno has no imageblocks; CA's get_tile_pipeline / tile_downsample_surface are taken only on YES;
 *   - extended XR10 formats NO (= Apple3, NO): alioth_drawable.m's IOSurface table refuses the XR family, whose
 *     IOSurfaces the kernel makes 'BGRA'; CA's offscreen surfaces stay BGRA8;
 *   - memoryless render targets YES (= Apple1, YES): a memoryless texture is made without memory and given it at a
 *     first real use (-newTextureWithDescriptor:, metal_lazy_memoryless). CA's add_memoryless_textures has not been
 *     tried on it, so boot-arg metal_memoryless=0 answers NO (a kill switch; CA_ENABLE_MEMORYLESS is CA's own).
 * The others it reads (FP16, raster order groups, SIMD-group, YCbCr 12-bit) are still Apple's: their values are to be
 * read on the phone first (R-9 S1), and answering one differently would change what applications see.
 */
- (BOOL)supportsTileShaders         { return NO; }
- (BOOL)supportsExtendedXR10Formats { return NO; }

static BOOL
alioth_memoryless_targets(void)
{
	static dispatch_once_t once;
	static BOOL yes = YES;

	dispatch_once(&once, ^{
		char args[1024] = "";
		size_t len = sizeof(args) - 1;

		if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0 && strstr(args, "metal_memoryless=0") != NULL) {
			yes = NO;
			rw_print("metal_memoryless=0: -supportsMemorylessRenderTargets answers NO\n");
		}
	});
	return yes;
}

- (BOOL)supportsMemorylessRenderTargets { return alioth_memoryless_targets(); }

/*
 * One sample, STILL -- and this one needs its reason written down, because it is now the
 * narrower statement of the two this driver could make.
 *
 * The compiler library does make multisample textures since docs/metal.md 10.34: the
 * Adreno gives 2 and 4 samples, a render pass of that count fills one, and a shader reads
 * one with read(coord, sample). So "count == 1" is no longer what this device CAN do with
 * a multisample texture.
 *
 * It is what this device can do with one for an APPLICATION, and that is what the
 * selector asks. An application that is told four samples makes a four-sample attachment
 * and then asks for its result in a one-sample texture -- MTLStoreActionMultisampleResolve,
 * or MTLRenderPassColorAttachmentDescriptor.resolveTexture -- and this driver has neither:
 * the contract stores what it has and resolves nothing. AppleMetalGLRenderer is exactly
 * such an application (its own six multisample fragment shaders are the ones 10.34 is
 * about), and a GL context given an MSAA config it cannot resolve is worse off than one
 * given none. So the yes waits for the resolve, and the measurement of the texture does
 * not wait for the yes: a test binds one without asking.
 *
 * (The K40, 2026-11-09: the resolve is here -- -endEncoding records it and the GPU does it,
 * rwa_texture_resolve -- so the answer is the Adreno's own, 1, 2 and 4.)
 *
 * Note also that -supportsTextureSampleCount: is not a second answer to keep in step. It
 * is one instruction in _MTLDevice (0x181a17890) that tail-calls -supportsSampleCount:,
 * which _MTLDevice itself does not implement at all -- so this method is the whole of
 * both, and without it that forward would die on an unrecognized selector naming OUR
 * class (docs/metal.md 10.1's trap).
 */
- (BOOL)supportsSampleCount:(NSUInteger)count
{
	return count == 1 || (mesa.texture_resolve != NULL && (count == 2 || count == 4));
}
- (MTLSize)sparseTileSizeWithTextureType:(NSUInteger)type
			     pixelFormat:(NSUInteger)format
			     sampleCount:(NSUInteger)samples
{
	(void)type; (void)format; (void)samples;
	return MTLSizeMake(0, 0, 0);
}
- (MTLSize)sparseTileSizeWithTextureType:(NSUInteger)type
			     pixelFormat:(NSUInteger)format
			     sampleCount:(NSUInteger)samples
			  sparsePageSize:(NSInteger)page
{
	(void)page;
	return [self sparseTileSizeWithTextureType:type pixelFormat:format sampleCount:samples];
}

/* These are bitfields of floating-point behaviours a device claims. Claiming none is the
 * honest answer while nothing has verified any of them on this hardware -- and docs/air.md
 * is precisely the document that would have to grow the evidence first. */
- (uint64_t)singleFPConfig { return 0; }
- (uint64_t)halfFPConfig   { return 0; }
- (uint64_t)doubleFPConfig { return 0; }

- (NSUInteger)minimumTextureBufferAlignmentForPixelFormat:(NSUInteger)format
{
	(void)format;
	return 16;   /* a placeholder: the real figure is per format and belongs to Mesa */
}

/* Heaps are suballocation of one big allocation, and nothing here suballocates. (The K40, 2026-11-09:) a heap is
 * served as separate allocations through this device (AliothMetalHeap), and the size-and-align questions are answered
 * with what such an allocation takes, so an engine that sizes its heaps sizes them sensibly. */
- (id)newHeapWithDescriptor:(MTLHeapDescriptor *)descriptor
{
	AliothMetalHeap *heap = [[AliothMetalHeap alloc] init];

	heap->device = self;
	heap->size = [descriptor size];
	heap->storageMode = [descriptor storageMode];
	heap->cpuCacheMode = [descriptor cpuCacheMode];
	heap->hazardTrackingMode = [descriptor hazardTrackingMode];
	heap->type = [descriptor type];
	return heap;
}
- (MTLSizeAndAlign)heapBufferSizeAndAlignWithLength:(NSUInteger)length options:(NSUInteger)options
{
	(void)options;
	return (MTLSizeAndAlign){ (length + 255) & ~(NSUInteger)255, 256 };
}
- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)d
{
	NSUInteger texel = alioth_texel_bytes([d pixelFormat]);
	NSUInteger faces = ([d textureType] == MTLTextureTypeCube || [d textureType] == MTLTextureTypeCubeArray) ? 6 : 1;
	NSUInteger total = 0;

	if (texel == 0) {
		texel = 4;      /* (a compressed or unusual format: an estimate rather than nothing) */
	}
	for (NSUInteger level = 0; level < MAX([d mipmapLevelCount], 1); level++) {
		total += MAX([d width] >> level, 1) * MAX([d height] >> level, 1) * MAX([d depth] >> level, 1) * texel;
	}
	total *= MAX([d arrayLength], 1) * faces * MAX([d sampleCount], 1);
	return (MTLSizeAndAlign){ (total + 4095) & ~(NSUInteger)4095, 4096 };
}

/* (the K40's) fences and events: see AliothMetalFence */
- (id)newFence
{
	AliothMetalFence *fence = [[AliothMetalFence alloc] init];

	fence->device = self;
	return fence;
}

- (id)newEvent
{
	AliothMetalEvent *event = [[AliothMetalEvent alloc] init];

	event->device = self;
	event->waiting = [[NSMutableArray alloc] init];
	return event;
}

- (id)newSharedEvent { return [self newEvent]; }

- (id)newSharedEventWithHandle:(id)handle
{
	(void)handle;
	RW_ONCE("a shared event from another process's handle; this driver's events live in one process, so there is none\n");
	return nil;
}

/*
 * The one method -[CAMetalLayer nextDrawable] asks of a device (docs/metal.md 10.46):
 * allocate_drawable_texture builds an ordinary MTLTextureDescriptor, sets its private
 * rotation/isDrawable/framebufferOnly/usage and sends this. The surface, its geometry and
 * every refusal live in src/alioth_drawable.m, because they answer CoreAnimation rather than
 * Metal; what is left here is the object, which has to be of this class.
 *
 * The refusal is printed rather than returned silently, and that is not a style choice:
 * CoreAnimation does not test what it gets back, so a bare nil becomes a CAMetalDrawable
 * whose -texture is nil, and the application finds out later and somewhere else.
 */
- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)d iosurface:(void *)s plane:(NSUInteger)p
{
	char why[512] = { 0 };
	struct rwd_surface took;
	struct rwa_texture_shape shape;   /* this file's own declaration; rwd_texture_shape is the
					   * same layout under the other file's name, and the cast
					   * below is the one place the two meet */
	struct rwa_texture *texture;

	if (_mesa == NULL) {
		rw_print("a drawable's texture needs the compiler library\n");
		return nil;
	}
	/* (the K40's) a plane of a surface of several -- a video frame's, through CVMetalTextureCache -- said as it comes
	 * (CoreAnimation's drawables, BGRA8 and its sRGB view, are not) */
	if (p != 0 || ([d pixelFormat] != MTLPixelFormatBGRA8Unorm && [d pixelFormat] != MTLPixelFormatBGRA8Unorm_sRGB)) {
		RW_AGAIN("a texture over plane %lu of an IOSurface asked for: MTLPixelFormat %lu, %lux%lu, usage %#lx\n",
			 (unsigned long)p, (unsigned long)[d pixelFormat], (unsigned long)[d width], (unsigned long)[d height],
			 (unsigned long)[d usage]);
	}
	memset(&shape, 0, sizeof(shape));
	shape.pixel_format = (unsigned)[d pixelFormat];
	shape.type = (unsigned)[d textureType];
	shape.width = (unsigned)[d width];
	shape.height = (unsigned)[d height];
	shape.depth = (unsigned)[d depth];
	shape.array_length = (unsigned)[d arrayLength];
	shape.mip_levels = (unsigned)[d mipmapLevelCount];
	shape.sample_count = (unsigned)[d sampleCount];
	/*
	 * (The K40: a texture over an IOSurface can always be drawn into. CAMetalLayer's drawable with framebufferOnly NO
	 * came with a usage that did not say so, and its first draw was refused -- "made without
	 * MTLTextureUsageRenderTarget" -- while a pass that only cleared it went through, Metal Check 2026-11-08.)
	 */
	shape.usage = (unsigned)([d usage] | MTLTextureUsageRenderTarget);
	/*
	 * (the K40's) MTLTextureUsageUnknown (0) is Metal's "anything", and stays that: the RenderTarget above would have
	 * narrowed it to drawing alone. CVMetalTextureCache's textures of a video frame's planes came so, and a kernel that
	 * read the luma plane was refused for want of ShaderRead (System Check metal.cvtexture, 11-10).
	 */
	if ([d usage] == MTLTextureUsageUnknown) {
		shape.usage = (unsigned)(MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget);
	}
	texture = rwd_texture_for_surface(_mesa, s, p, (const struct rwd_texture_shape *)&shape,
					  &took, why, sizeof(why));
	if (texture == NULL) {
		/*
		 * (the K40's) A surface around memory of the process's own -- Core Image wraps the bitmap of the CGImage it
		 * renders into one (SpriteKit's textureFromNode: then .CGImage, System Check spritekit.texture with
		 * metal_profile=1) -- is refused by the kernel: the GPU cannot take such memory (alioth_drawable.m says
		 * which answer that is). An ordinary texture stands in for it: filled from it now, written back into it after
		 * each command buffer that draws or computes into it (a SHADOW, -aliothShadowSurface:plane:).
		 */
		if (strstr(why, "wraps memory of the process's own") != NULL) {
			MTLTextureDescriptor *own = [[d copy] autorelease];
			AliothMetalTexture *shadow;

			[own setUsage:[d usage] | MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
			    MTLTextureUsageShaderWrite];
			shadow = [self newTextureWithDescriptor:own];
			if (shadow != nil && [shadow aliothShadowSurface:s plane:p]) {
				RW_ONCE("a texture over an IOSurface of the process's own memory: an ordinary texture in its "
					"place, filled from it and written back after each command buffer that draws into it\n");
				return shadow;
			}
			[shadow release];
		}
		RW_AGAIN("no drawable: %s\n", why);
		return nil;
	}
	{
		/* (the K40: which IOSurface, for the display's "surfaces in layers" lines -- the first few) */
		static _Atomic unsigned told;

		if (told < 4) {
			told++;
			rw_print("a texture over IOSurface %u (%ux%u, rows of %u bytes, format %#x, %u planes), GPU buffer %u\n",
			    took.surface, took.width, took.height, took.rowBytes, took.pixelFormat, took.planes, took.handle);
		}
	}
	AliothMetalTexture *made = [[AliothMetalTexture alloc] initWithAliothDevice:self texture:texture shape:&shape];

	[made aliothSetImportedSurface:s];
	/*
	 * (11-19) A CAMetalLayer's drawable (the descriptor's private isDrawable, plane 0): only GPUs touch its pixels --
	 * the app draws into it through this driver, and a processor read or write of ours maps the GPU's buffer, which the
	 * kernel sees (b->seen). Said to the kernel ("HakiosGPUOnly"), whose cache pass then need not push it out of this
	 * processor's cache every gpu_push_ms for writers that say nothing (boot-arg gpu_push_gpuonly=1): the census of
	 * 11-19 night measured those pushes of drawables at 12 GB in 5 s while Flutter animates. A video frame's planes
	 * (CVMetalTextureCache: written by a processor) are not drawables and are not said so.
	 */
	/*
	 * (11-19, census c4) ... and plane 0 of any surface the app asked for as a RENDER TARGET (its own usage, before this
	 * driver adds RenderTarget above): Flutter's FlutterMetalLayer makes its own IOSurfaces and draws into them -- no
	 * isDrawable -- and those were the 10.8 MB surfaces pushed 1133 times in 5 s while it animated. A processor that
	 * writes one through IOSurfaceLock moves its seed (pushed for that); a video frame's planes (CVMetalTextureCache)
	 * come as ShaderRead textures and are not said so.
	 */
	BOOL drawable = [d respondsToSelector:@selector(isDrawable)] && ((BOOL (*)(id, SEL))objc_msgSend)(d, @selector(isDrawable));

	if (p == 0 && (drawable || ([d usage] & MTLTextureUsageRenderTarget))) {
		static void (*set_value)(void *, CFStringRef, CFTypeRef);
		static dispatch_once_t once;
		/* (CoreAnimation keeps a few drawables' surfaces and comes back with them: each said once, not every frame --
		 * a pointer seen again that is another surface by now is only left unsaid, which is the old road) */
		static void *said[16];
		static _Atomic unsigned next;
		BOOL known = NO;

		dispatch_once(&once, ^{
			set_value = (void (*)(void *, CFStringRef, CFTypeRef))dlsym(RTLD_DEFAULT, "IOSurfaceSetValue");
		});
		for (unsigned i = 0; i < 16 && !known; i++) {
			known = __atomic_load_n(&said[i], __ATOMIC_RELAXED) == s;
		}
		if (set_value != NULL && !known) {
			set_value(s, CFSTR("HakiosGPUOnly"), kCFBooleanTrue);
			__atomic_store_n(&said[next++ % 16], s, __ATOMIC_RELAXED);
		}
	}
	return made;
}
- (id)newBufferWithIOSurface:(void *)surface        { (void)surface; return nil; }
- (id)newBufferWithBytesNoCopy:(void *)bytes
			length:(NSUInteger)length
		       options:(NSUInteger)options
		   deallocator:(void (^)(void *, NSUInteger))deallocator
{
	(void)bytes; (void)length; (void)options; (void)deallocator;
	return nil;   /* wrapping the caller's own pages needs the kernel to map them: not yet */
}
- (id)newIndirectCommandBufferWithDescriptor:(id)d
			      maxCommandCount:(NSUInteger)count
				      options:(NSUInteger)options
{
	(void)d; (void)count; (void)options;
	return nil;
}
- (id)newIndirectCommandBufferWithDescriptor:(id)d
				    maxCount:(NSUInteger)count
				     options:(NSUInteger)options
{
	(void)d; (void)count; (void)options;
	return nil;
}
- (id)newIndirectComputeCommandEncoderWithBuffer:(id)b { (void)b; return nil; }
- (id)newIndirectRenderCommandEncoderWithBuffer:(id)b  { (void)b; return nil; }
- (id)newIndirectArgumentBufferLayoutWithStructType:(id)t { (void)t; return nil; }
- (id)newVisibleFunctionTableWithDescriptor:(id)d      { (void)d; return nil; }
- (id)newIntersectionFunctionTableWithDescriptor:(id)d { (void)d; return nil; }

/*
 * The last paths in the chain that would still abort.
 *
 * Asking the device whether it responds to these says yes -- they are real entries in
 * _MTLDevice's method list -- and calling one aborts, because each body is
 * [self doesNotRecognizeSelector:_cmd]. Seven methods of _MTLDevice are abstract in that
 * way (tools/metal/absmeth.py), one of them is -initWithAcceleratorPort: which this driver
 * implements, and the other six are these: ray tracing. Overriding them to decline turns the
 * last aborting paths into ordinary nil, which is what the "0 unanswered" measurement needs
 * in order to mean anything.
 */
- (id)newAccelerationStructureWithSize:(NSUInteger)size { (void)size; return nil; }
- (id)newAccelerationStructureWithSize:(NSUInteger)size resourceIndex:(NSUInteger)index
{
	(void)size; (void)index;
	return nil;
}
- (id)newAccelerationStructureWithSize:(NSUInteger)size withDescriptor:(id)descriptor
{
	(void)size; (void)descriptor;
	return nil;
}
- (id)newAccelerationStructureWithBuffer:(id)buffer offset:(NSUInteger)offset
{
	(void)buffer; (void)offset;
	return nil;
}
- (id)newAccelerationStructureWithBuffer:(id)buffer
				  offset:(NSUInteger)offset
			   resourceIndex:(NSUInteger)index
{
	(void)buffer; (void)offset; (void)index;
	return nil;
}
- (MTLSizeAndAlign)heapAccelerationStructureSizeAndAlignWithSize:(NSUInteger)size
{
	(void)size;
	return (MTLSizeAndAlign){ 0, 0 };
}

- (BOOL)metalAssertionsEnabled { return _assertions; }
- (void)setMetalAssertionsEnabled:(BOOL)enabled { _assertions = enabled; }

/* Without this the device inherits _MTLDevice's own answer, which is "Apple GPU" -- true of
 * the code and false of the hardware. The name is Mesa's renderer string for this chip
 * (docs/air.md: `Adreno 7c+ Gen 3, chip 0x06030500`), and the identifier beside it is asked
 * of the kernel rather than written down, so a different phone says something different.
 * Nothing in Metal's registration reads this; a person reading a log does. */
- (NSString *)name
{
	uint64_t chip = 0;

	if (gpu_param(_gpu, 0x03, &chip)) {
		return [NSString stringWithFormat:@"Adreno 650 (chip %#x, K40)",
				 (unsigned)(chip & 0xffffffffu)];
	}
	return @"Adreno (K40; the GPU is not started)";
}

/*
 * The answer that could not be "nothing", and the first place in this driver where that is
 * true. logs/210311-run.log is backboardd dying every ten seconds on
 *
 *   signal 11 at 0x10, pc 0x181a3ca3c, called from 0x18847f6dc
 *
 * which is MTLPipelineLibraryBuilder::newLibraryWithFile + 836, reached from
 * CA::OGL::new_metal_context + 1808 -- QuartzCore asking this device for the precompiled
 * pipelines of its own default.pipelinelib. Nothing of ours is on that stack:
 * -[_MTLDevice newPipelineLibraryWithFilePath:error:] is three instructions (0x181a3d9b0,
 * `mov x1, x0; ldr x0, [x0, #0x180]; b`) that hand the device and its own builder ivar to
 * Apple's C++, which gets as far as parsing pipelines.desc out of the image and then asks us
 * one question. The three instructions that matter:
 *
 *   0x181a3c9ec  objc_opt_respondsToSelector(device, "targetDeviceInfo")   -> YES
 *   0x181a3c9f8  objc_msgSend$targetDeviceInfo                             -> NULL
 *   0x181a3ca3c  ldr x8, [x23, #0x10]                                      -> 0x10
 *
 * Both halves of that are Apple's. `_MTLDevice` HAS an entry for -targetDeviceInfo and its
 * body is `mov x0, #0; ret` (0x181aa8d98 -- tools/metal/absmeth.py calls that a nil-stub),
 * so the runtime answers the question YES on our behalf and the pointer is NULL; and the
 * caller treats a YES as a promise and dereferences what comes back. Declining is therefore
 * not on the table: returning nil IS what crashes, and the only way to make the runtime say
 * NO would be to lie in -respondsToSelector:, which would also lie to every caller that
 * does not ask first. Of the eight objc_opt_respondsToSelector sites in all of
 * Metal.framework this is the only one whose answer is a raw pointer rather than a scalar or
 * an object -- the other seven ask about -shaderDebugInfoCaching, -maximumComputeSubstreams
 * (twice), -presentWithOptions: (twice), -boolValue and one selector held in a register.
 *
 * The shape can recur, and the population is counted rather than feared: of `_MTLDevice`'s
 * 522 instance methods 74 are nil-stubs, and 14 of those are declared to return a raw
 * pointer (absmeth.py joined to protometh.py by implementation address). Thirteen of the
 * fourteen are the pipeline-cache key family -- `*FunctionKeyWith...:keySize:` and
 * `get*FunctionId:compilerOptions:compilerOptionsSize:` -- which is reached only once a
 * pipeline cache actually holds something; this is the fourteenth, and the first one
 * anything asked for.
 *
 * So the struct is real, and its contents are the ones Apple's own code writes in the branch
 * it takes for a device that does not respond (0x181a3ca04): zero, zero, and the device's
 * -name with the spaces removed. Its shape is known twice over, from two sources that agree
 * -- that branch, which builds one on its own stack, and the type MTLDeviceSPI records for
 * this method, `r^{MTLTargetDeviceArch=QI*}16@0:8`. Each field by its reader:
 *
 *   +0x00  nobody on this path reads it, and Apple's branch writes 0.
 *   +0x08  read by -[_MTLPipelineCache initWithFilePath:readOnly:deviceInfo:] (0x181a3b720),
 *          which pairs it with 1 into an MTLCompilerCache::Version for
 *          MTLCompilerCache::createPipelineDataCache. That version decides whether a cache
 *          FILE is stale; this cache is opened read-only (w3=1 at 0x181a3ca64) over a file
 *          no image here has, so there is nothing for it to invalidate, and 0 is the number
 *          Apple's own branch uses. It becomes a real question the day this driver WRITES a
 *          pipeline cache, and not before.
 *   +0x10  formatted into "%s/pipelines.%s" (0x181a3ca48) -- the per-GPU cache file inside
 *          QuartzCore.framework/default.pipelinelib. It must be a C string and not NULL:
 *          Metal's second cache, the one for `functions`, it builds with a zeroed struct and
 *          an EMPTY name itself (0x181a3ca7c), which is the measurement that says a zeroed
 *          struct is acceptable to _MTLPipelineCache.
 *
 * What this buys is a refusal with a reason instead of a crash, and the refusal is the
 * honest one: that image ships `functions` and `pipelines.desc` and no pipelines.* for any
 * GPU at all (not even the A11 this phone was born with), so the cache comes back nil,
 * Metal fills the NSError with "Could not open pipeline cache file: %s" (code 6,
 * 0x181a3cb2c), and QuartzCore logs "Metal failed to load pipeline library: %s" and carries
 * on -- 0x18847f6f0 is a `cbnz`, not an assert. Nothing is lost by it: a precompiled
 * pipeline in that cache would be A11 machine code, which this driver could not run anyway.
 * The pipelines CoreAnimation needs get compiled the ordinary way, through
 * -newRenderPipelineStateWithDescriptor: and AIR.
 */
- (const struct MTLTargetDeviceArch *)targetDeviceInfo
{
	/* The whole point of this method is that a NULL here is fatal, so it must not depend on
	 * an initialiser having run: an object built with plain -init rather than Metal's
	 * -initWithAcceleratorPort: has a zeroed ivar, and an empty name is what Apple's own
	 * second cache passes for itself anyway. The array is zeroed by the runtime, so it
	 * already spells "". */
	if (_target.name == NULL) {
		_target.name = _targetName;
	}
	RW_ONCE("Metal asked for targetDeviceInfo (pipelines.%s); it is answered "
		"with a real struct because Apple's own answer here is a NULL this driver does "
		"not get to decline\n", _target.name);
	return &_target;
}

/* The two buffer entry points of MTLDevice that nothing in the chain answers. Anything
 * Metal would ask about storage modes is answered by the buffer itself. */
- (id)newBufferWithLength:(NSUInteger)length options:(NSUInteger)options
{
	(void)options;   /* every allocation here is CPU-visible; the buffer says so honestly */
	return [[AliothMetalBuffer alloc] initWithDevice:self gpu:_gpu length:length];
}

- (id)newBufferWithBytes:(const void *)bytes length:(NSUInteger)length options:(NSUInteger)options
{
	AliothMetalBuffer *buffer = [self newBufferWithLength:length options:options];

	if (buffer != nil && bytes != NULL && [buffer contents] != NULL) {
		memcpy([buffer contents], bytes, length);
	}
	return buffer;
}

/* Profile 0's own table says maxVertexAmplificationCount is 1, so anything above one is
 * not supported, and saying otherwise would be a lie Metal would act on. */
- (BOOL)supportsVertexAmplificationCount:(NSUInteger)count
{
	return count <= 1;
}

@end

@implementation AliothMetalBuffer

+ (void)load
{
	Protocol *p = objc_getProtocol("MTLBuffer");

	if (p != NULL && !class_conformsToProtocol(self, p) && !class_addProtocol(self, p)) {
		rw_print("class_addProtocol(MTLBuffer) refused\n");
	}
}

- (instancetype)initWithDevice:(AliothMetalDevice *)device
			   gpu:(io_connect_t)gpu
			length:(NSUInteger)length
{
	struct gem_new request = { .size = length, .flags = 0, .handle = 0 };
	size_t size = sizeof(request);

	self = [super init];
	if (self == nil) {
		return nil;
	}

	/* Two ways to the same kernel. When the compiler library is loaded, the memory comes
	 * from Mesa, because only such a buffer can be handed to a dispatch; without it the
	 * kernel's GEM interface is used directly, so that a device with no GPU library still
	 * gives memory a program can write. Which one happened is visible in -mesaBuffer. */
	if (mesa_available() && [device mesaDevice] != NULL) {
		char why[256] = { 0 };

		_mesa = mesa.buffer_create([device mesaDevice], length, why, sizeof(why));
		if (_mesa == NULL) {
			rw_print("Mesa would not allocate %lu bytes: %s\n",
			         (unsigned long)length, why);
			[self release];
			return nil;
		}
		_owner = device;
		_length = length;
		_contents = mesa.buffer_map(_mesa);
		return self;
	}
	if (gpu == IO_OBJECT_NULL || length == 0) {
		rw_print("a buffer of %lu bytes needs a gpu client\n",
		         (unsigned long)length);
		[self release];
		return nil;
	}
	if (IOConnectCallStructMethod(gpu, kMsmGemNew, &request, sizeof(request), &request,
				      &size) != KERN_SUCCESS || request.handle == 0) {
		rw_print("the kernel would not allocate %lu bytes\n",
		         (unsigned long)length);
		[self release];
		return nil;
	}
	_owner = device;
	_gpu = gpu;
	_handle = request.handle;
	_length = length;

	/* the address the GPU will see, which is what a command stream carries */
	struct gem_info info = { .handle = _handle, .info = MSM_INFO_GET_IOVA };

	size = sizeof(info);
	if (IOConnectCallStructMethod(gpu, kMsmGemInfo, &info, sizeof(info), &info,
				      &size) == KERN_SUCCESS) {
		_iova = info.value;
	}

	/* and the address this processor will see: the mapping is as the memory is made,
	 * write-combined, exactly as Mesa takes it */
	mach_vm_address_t address = 0;
	mach_vm_size_t mapped = 0;

	if (IOConnectMapMemory64(gpu, _handle, mach_task_self(), &address, &mapped,
				 kIOMapAnywhere) == KERN_SUCCESS) {
		_contents = (void *)(uintptr_t)address;
	} else {
		rw_print("buffer %u is allocated but could not be mapped\n", _handle);
	}
	return self;
}

- (struct rwa_buffer *)mesaBuffer
{
	return _mesa;
}

- (void)dealloc
{
	if (_mesa != NULL) {
		mesa.buffer_destroy(_mesa);
		[super dealloc];
		return;
	}
	if (_contents != NULL) {
		IOConnectUnmapMemory64(_gpu, _handle, mach_task_self(),
				       (mach_vm_address_t)(uintptr_t)_contents);
	}
	if (_handle != 0) {
		struct gem_close request = { .handle = _handle, .pad = 0 };
		size_t size = sizeof(request);

		IOConnectCallStructMethod(_gpu, kDrmGemClose, &request, sizeof(request), &request,
					  &size);
	}
	[super dealloc];
}

- (void *)contents          { return _contents; }
- (NSUInteger)length        { return _length; }
- (id)device                { return _owner; }
- (uint64_t)gpuAddress      { return _iova; }
- (NSUInteger)allocatedSize { return _length; }

/* The memory is write-combined and the GPU reads it through no cache of ours, so there is
 * nothing to push out; saying so is not the same as doing nothing by accident. */
- (void)didModifyRange:(NSRange)range    { (void)range; }

/* What was asked for does not change what was given: every allocation here is one kind of
 * memory, and the honest answer is the kind it is. */
- (NSUInteger)storageMode        { return 0; }   /* MTLStorageModeShared */
- (NSUInteger)cpuCacheMode       { return 1; }   /* MTLCPUCacheModeWriteCombined */
- (NSUInteger)resourceOptions    { return 0; }
- (NSUInteger)hazardTrackingMode { return 0; }   /* MTLHazardTrackingModeDefault */

/* MTLPurgeableStateNonVolatile (2), whatever was asked for, and that is the answer and not
 * a refusal: this memory is never volatile -- the kernel holds it from kMsmGemNew to
 * kDrmGemClose -- so there is no state for a caller to change and none to report but this
 * one. (Zero, which this used to answer, is not an MTLPurgeableState at all, and Metal has
 * a path that then believes the resource was purged: see -addPurgedResource: on the command
 * buffer.) */
- (NSUInteger)setPurgeableState:(NSUInteger)state { (void)state; return 2; }
- (id)heap                      { return nil; }
- (NSUInteger)heapOffset        { return 0; }
- (BOOL)isAliasable             { return NO; }
- (void)makeAliasable           { }

/*
 * What <MTLResourceSPI> and <MTLBuffer> require and nothing in this chain answered: ten
 * methods, every one of them an abort in whatever daemon asked first. They are answers, and
 * most of them are true rather than evasive -- which is the point of counting what a
 * protocol demands instead of what our own tests happen to send.
 *
 * Aliasing: nothing here aliases anything. Every buffer is its own GEM allocation (or its
 * own Mesa allocation) -- a heap's too: a heap here hands out allocations of their own, it
 * does not sub-allocate one block -- and -makeAliasable does nothing, so "does this overlap
 * that" is NO for every pair, for certain.
 *
 * Completion: this driver's -commit runs the recorded work and -waitUntilCompleted fences
 * it, and nothing hands a resource back to a caller before the submission it was part of
 * has been made. There is no per-resource completion to wait for, so YES and a return are
 * the honest pair -- and if a second ring ever appears, these two are where it has to be
 * answered again.
 */
- (BOOL)doesAliasResource:(id)resource { (void)resource; return NO; }
- (BOOL)doesAliasAnyResources:(const id *)resources count:(NSUInteger)count
{
	(void)resources; (void)count;
	return NO;
}
- (BOOL)doesAliasAllResources:(const id *)resources count:(NSUInteger)count
{
	(void)resources; (void)count;
	return NO;
}
- (BOOL)isComplete        { return YES; }
- (void)waitUntilComplete { }
- (BOOL)isPurgeable       { return NO; }
/* Protected (DRM) memory is a kernel capability this port does not have; zero is "none of
 * the protection options", which is what this memory has. */
- (NSUInteger)protectionOptions { return 0; }
/* The options before the device filtered them: the device filters nothing, so this is the
 * same answer -resourceOptions gives. */
- (NSUInteger)unfilteredResourceOptions { return [self resourceOptions]; }
/* Whose allocation this is for the kernel's accounting. We do not tell the kernel, so the
 * only true answer is this process, and a setter that remembers what it was told. */
- (int)responsibleProcess
{
	return _responsibleProcess != 0 ? _responsibleProcess : getpid();
}
- (void)setResponsibleProcess:(int)pid { _responsibleProcess = pid; }
/*
 * A texture laid over this buffer's memory. Textures exist now -- the comment here used to say
 * they did not -- but the contract still has no call that lays one over a buffer we already own,
 * so this is nil with a reason rather than nil with a stale excuse.
 */
- (id)newTextureWithDescriptor:(id)descriptor offset:(NSUInteger)offset
		   bytesPerRow:(NSUInteger)bytesPerRow
{
	(void)descriptor; (void)offset; (void)bytesPerRow;
	RW_ONCE("aliothmetal: a texture over a buffer was asked for; the contract lays a texture "
		"over an IOSurface and over memory of its own, but not over a buffer this driver "
		"already holds\n");
	return nil;
}

- (id)newLinearTextureWithDescriptor:(id)descriptor offset:(NSUInteger)offset
			 bytesPerRow:(NSUInteger)bytesPerRow
		       bytesPerImage:(NSUInteger)bytesPerImage
{
	(void)bytesPerImage;
	return [self newTextureWithDescriptor:descriptor offset:offset bytesPerRow:bytesPerRow];
}
- (void)addDebugMarker:(NSString *)marker range:(NSRange)range { (void)marker; (void)range; }
- (void)removeAllDebugMarkers { }

@end

/*
 * (the K40's) A texture object this driver did not make answers no compiler-library texture, and the draw that binds
 * it is refused by name ("reads texture 0 and 0 textures were bound") instead of the process dying of an
 * unrecognized selector. SpriteKit is how it happens: in a process whose SKViews began with OpenGL ES, an SKRenderer
 * on this device was handed SpriteKit's GL-backed texture (System Check, 2026-11-09: -[EAGLContext mesaTexture]).
 */
@interface NSObject (AliothMetalForeign)
- (struct rwa_texture *)mesaTexture;
@end

@implementation NSObject (AliothMetalForeign)
- (struct rwa_texture *)mesaTexture
{
	RW_ONCE("a %s was bound where a texture of this driver belongs; it is taken as nothing bound\n",
		object_getClassName(self));
	return NULL;
}
@end

/* (the K40's) The IOSurface calls a shadow texture needs, by name: this library links no IOSurface.framework (as
 * alioth_drawable.m takes IOSurfaceGetID). A surface with no planes answers through the plain calls only. */
static struct {
	int (*lock)(void *, uint32_t, uint32_t *);
	int (*unlock)(void *, uint32_t, uint32_t *);
	size_t (*planes)(void *);
	void *(*base)(void *);
	size_t (*row)(void *), (*width)(void *), (*height)(void *);
	void *(*plane_base)(void *, size_t);
	size_t (*plane_row)(void *, size_t), (*plane_width)(void *, size_t), (*plane_height)(void *, size_t);
} alioth_surface;
static unsigned alioth_shadows;   /* shadow textures alive (__atomic_*): none, and a command buffer looks for none */

static BOOL
alioth_surface_calls(void)
{
	static dispatch_once_t once;

	dispatch_once(&once, ^{
		*(void **)&alioth_surface.lock = dlsym(RTLD_DEFAULT, "IOSurfaceLock");
		*(void **)&alioth_surface.unlock = dlsym(RTLD_DEFAULT, "IOSurfaceUnlock");
		*(void **)&alioth_surface.planes = dlsym(RTLD_DEFAULT, "IOSurfaceGetPlaneCount");
		*(void **)&alioth_surface.base = dlsym(RTLD_DEFAULT, "IOSurfaceGetBaseAddress");
		*(void **)&alioth_surface.row = dlsym(RTLD_DEFAULT, "IOSurfaceGetBytesPerRow");
		*(void **)&alioth_surface.width = dlsym(RTLD_DEFAULT, "IOSurfaceGetWidth");
		*(void **)&alioth_surface.height = dlsym(RTLD_DEFAULT, "IOSurfaceGetHeight");
		*(void **)&alioth_surface.plane_base = dlsym(RTLD_DEFAULT, "IOSurfaceGetBaseAddressOfPlane");
		*(void **)&alioth_surface.plane_row = dlsym(RTLD_DEFAULT, "IOSurfaceGetBytesPerRowOfPlane");
		*(void **)&alioth_surface.plane_width = dlsym(RTLD_DEFAULT, "IOSurfaceGetWidthOfPlane");
		*(void **)&alioth_surface.plane_height = dlsym(RTLD_DEFAULT, "IOSurfaceGetHeightOfPlane");
	});
	return alioth_surface.lock != NULL && alioth_surface.unlock != NULL && alioth_surface.planes != NULL &&
	    alioth_surface.base != NULL && alioth_surface.row != NULL && alioth_surface.width != NULL &&
	    alioth_surface.height != NULL && alioth_surface.plane_base != NULL && alioth_surface.plane_row != NULL &&
	    alioth_surface.plane_width != NULL && alioth_surface.plane_height != NULL;
}

/*
 * (the K40's, 11-16) metal_drawable_peek=1: once the GPU is done with a command buffer that drew or blitted into an
 * IOSurface (a drawable), what the surface's memory holds then -- 64 points of a grid, how many are not black, how
 * many have no opacity, and its centre -- one line every 2 s a process at most (the first 4 at once). Flutter's
 * screen stayed black whenever its drawable was resolved in the tiles (rounds b9, b10, b14, b15: straight in, by the
 * 2D engine, by a draw) while its own read-back checks passed. This says whether the picture is in the surface after
 * the GPU -- then the window server shows it wrong or reads it too early -- or is not, and the driver wrote it wrong.
 * Off by default: it reads the surface's memory on the completion queue.
 */
static BOOL
alioth_peek_on(void)
{
	static dispatch_once_t once;
	static BOOL on;

	dispatch_once(&once, ^{
		char args[1024] = "";
		size_t len = sizeof(args) - 1;

		if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0 && strstr(args, "metal_drawable_peek=1") != NULL) {
			on = alioth_surface_calls();
			rw_print("metal_drawable_peek=1: %s\n", on ? "an IOSurface drawn into is read back after the GPU (a test)" :
			    "no IOSurface calls found; nothing is read back");
		}
	});
	return on;
}

static BOOL alioth_surface_plane(void *surface, NSUInteger plane, uint8_t **base, size_t *row, size_t *width,
				 size_t *height);

static uint64_t alioth_peek_last;
static unsigned alioth_peek_told;

/* whether the next peek prints (one line every 2 s a process, the first 4 at once) -- the facts are read only then */
static BOOL
alioth_peek_due(void)
{
	static mach_timebase_info_data_t tb;
	uint64_t now = mach_absolute_time(), then = __atomic_load_n(&alioth_peek_last, __ATOMIC_RELAXED);

	if (tb.denom == 0) {
		mach_timebase_info(&tb);
	}
	return __atomic_load_n(&alioth_peek_told, __ATOMIC_RELAXED) < 4 || (now - then) * tb.numer / tb.denom >= 2000000000ull;
}

static void
alioth_peek(void *surface, id texture, unsigned passes, unsigned tiled, NSString *census)
{
#define last alioth_peek_last
#define told alioth_peek_told
	uint64_t now = mach_absolute_time(), then = __atomic_load_n(&last, __ATOMIC_RELAXED);
	static mach_timebase_info_data_t tb;
	uint8_t *base;
	size_t row, width, height;
	unsigned lit = 0, clear = 0;
	uint8_t c[4] = { 0, 0, 0, 0 };

	if (tb.denom == 0) {
		mach_timebase_info(&tb);
	}
	if (__atomic_load_n(&told, __ATOMIC_RELAXED) >= 4 && (now - then) * tb.numer / tb.denom < 2000000000ull) {
		return;
	}
	if (!__atomic_compare_exchange_n(&last, &then, now, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
		return;         /* (another thread's line this time) */
	}
	__atomic_fetch_add(&told, 1, __ATOMIC_RELAXED);
	(void)alioth_surface.lock(surface, 1 /* kIOSurfaceLockReadOnly */, NULL);
	if (alioth_surface.planes(surface) != 0 || !alioth_surface_plane(surface, 0, &base, &row, &width, &height) ||
	    row < width * 4) {
		(void)alioth_surface.unlock(surface, 1, NULL);
		rw_print("peek: an IOSurface that is not one plane of 4-byte pixels\n");
		return;
	}
	for (unsigned gy = 0; gy < 8; gy++) {
		for (unsigned gx = 0; gx < 8; gx++) {
			const uint8_t *px = base + row * ((2 * gy + 1) * height / 16) + 4 * ((2 * gx + 1) * width / 16);

			lit += (px[0] | px[1] | px[2]) != 0;
			clear += px[3] == 0;
		}
	}
	memcpy(c, base + row * (height / 2) + 4 * (width / 2), 4);
	/* and every second pixel of every second row: how many are not transparent and how many not black -- the 64
	 * points miss sparse content (a frame of small circles), which left round b26 unreadable */
	size_t opaque = 0, coloured = 0, looked = 0;

	for (size_t y = 0; y < height; y += 2) {
		const uint8_t *r = base + row * y;

		for (size_t x = 0; x < width; x += 2, looked++) {
			const uint8_t *px = r + 4 * x;

			opaque += px[3] != 0;
			coloured += (px[0] | px[1] | px[2]) != 0;
		}
	}
	(void)alioth_surface.unlock(surface, 1, NULL);
	/* the same centre through the GPU driver's own read (what an application's -getBytes: sees): if this has the picture
	 * and the memory above has not, the processor's view of the surface is stale, not the drawing */
	uint8_t g[4] = { 0, 0, 0, 0 };
	BOOL read = NO;

	if ([texture isKindOfClass:[AliothMetalTexture class]] && [texture width] == width && [texture height] == height) {
		[texture getBytes:g bytesPerRow:4 fromRegion:MTLRegionMake2D(width / 2, height / 2, 1, 1) mipmapLevel:0];
		read = YES;
	}
	rw_print("peek: after the GPU, an IOSurface of %zux%zu (%u passes into it, %u resolved in the tiles): of 64 "
	    "points in its memory %u not black, %u with opacity 0; the centre B G R A %u %u %u %u in memory, %s %u %u %u %u\n",
	    width, height, passes, tiled, lit, clear, c[0], c[1], c[2], c[3], read ? "through the driver" : "(not read through "
	    "the driver)", g[0], g[1], g[2], g[3]);
	rw_print("peek:   a quarter of its pixels looked at (%zu): %zu not transparent (%.1f%%), %zu not black (%.1f%%)\n", looked,
	    opaque, looked ? 100.0 * opaque / looked : 0.0, coloured, looked ? 100.0 * coloured / looked : 0.0);
	if ([census length] != 0) {
		rw_print("peek:   its draws by pipeline label: %s\n", [census UTF8String]);
	}
#undef last
#undef told
}

/*
 * (the K40's, 11-16) metal_present_after_gpu=1 (a test road): a buffer's scheduled handlers -- a present is one -- are
 * delivered once the GPU has finished it, not once it is submitted. The GPU's one ring puts a frame before the window
 * server's reading of it, but not before the display's own reading of a surface it was handed as a layer (the kernel's
 * framebuffer takes an application's surface straight into a layer: "swap N layer 0: surface ... 1125x2436"). If
 * Flutter's black screen is a present that came too early for that, this draws it.
 */
static BOOL
alioth_present_after_gpu(void)
{
	static dispatch_once_t once;
	static BOOL on;

	dispatch_once(&once, ^{
		char args[1024] = "";
		size_t len = sizeof(args) - 1;

		if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0 && strstr(args, "metal_present_after_gpu=1") != NULL) {
			on = YES;
			rw_print("metal_present_after_gpu=1: scheduled handlers (presents) once the GPU is done (a test road)\n");
		}
	});
	return on;
}

@implementation AliothMetalTexture

+ (void)load
{
	/* MTLTexture is what an application sees. MTLTextureImplementation is what Metal
	 * itself checks: -[MTLRenderPassColorAttachmentDescriptorInternal setTexture:]
	 * (0x181a350a0) asks conformsToProtocol: for it and reports "texture is not a
	 * MTLTextureImplementation." Only the conformance is tested on that path -- nothing
	 * sends its 68 members -- so declaring it is honest and is what lets a texture of ours
	 * be a render target at all. */
	const char *names[] = { "MTLTexture", "MTLTextureImplementation" };

	for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
		Protocol *p = objc_getProtocol(names[i]);

		if (p == NULL) {
			continue;
		}
		if (!class_conformsToProtocol(self, p) && !class_addProtocol(self, p)) {
			rw_print("class_addProtocol(%s) refused\n", names[i]);
		}
	}
}

- (instancetype)initWithAliothDevice:(AliothMetalDevice *)device
			      texture:(struct rwa_texture *)texture
				shape:(const struct rwa_texture_shape *)shape
{
	self = [super init];
	if (self == nil) {
		mesa.texture_destroy(texture);
		return nil;
	}
	_owner = device;
	_texture = texture;
	_shape = *shape;
	return self;
}

- (void)dealloc
{
	[_attachmentViews release];
	if (_texture != NULL) {
		mesa.texture_destroy(_texture);
	}
	[_parent release];
	if (_shadowSurface != NULL) {
		CFRelease(_shadowSurface);
		__atomic_fetch_sub(&alioth_shadows, 1, __ATOMIC_RELAXED);
	}
	if (_peekSurface != NULL) {
		CFRelease(_peekSurface);
	}
	[super dealloc];
}

/* (the K40's) the surface's plane as memory: its base, rows and size, or NO (locked by the caller) */
static BOOL
alioth_surface_plane(void *surface, NSUInteger plane, uint8_t **base, size_t *row, size_t *width, size_t *height)
{
	if (alioth_surface.planes(surface) == 0) {
		*base = alioth_surface.base(surface);
		*row = alioth_surface.row(surface);
		*width = alioth_surface.width(surface);
		*height = alioth_surface.height(surface);
	} else {
		*base = alioth_surface.plane_base(surface, plane);
		*row = alioth_surface.plane_row(surface, plane);
		*width = alioth_surface.plane_width(surface, plane);
		*height = alioth_surface.plane_height(surface, plane);
	}
	return *base != NULL && *row != 0 && *width != 0 && *height != 0;
}

- (BOOL)aliothShadowSurface:(void *)surface plane:(NSUInteger)plane
{
	uint8_t *base;
	size_t row, width, height;
	BOOL ok;

	if (!alioth_surface_calls() || surface == NULL || _shape.mip_levels > 1 || _shape.type != MTLTextureType2D) {
		return NO;
	}
	(void)alioth_surface.lock(surface, 1 /* kIOSurfaceLockReadOnly */, NULL);
	ok = alioth_surface_plane(surface, plane, &base, &row, &width, &height) && width >= _shape.width &&
	    height >= _shape.height;
	if (ok) {
		[self replaceRegion:MTLRegionMake2D(0, 0, _shape.width, _shape.height) mipmapLevel:0 withBytes:base
			bytesPerRow:row];
	}
	(void)alioth_surface.unlock(surface, 1, NULL);
	if (!ok) {
		return NO;
	}
	_shadowSurface = (void *)CFRetain(surface);
	_shadowPlane = plane;
	__atomic_fetch_add(&alioth_shadows, 1, __ATOMIC_RELAXED);
	return YES;
}

- (AliothMetalTexture *)aliothShadowRoot
{
	AliothMetalTexture *t = self;

	while (t->_shadowSurface == NULL && t->_parent != nil && [t->_parent isKindOfClass:[AliothMetalTexture class]]) {
		t = t->_parent;
	}
	return t->_shadowSurface != NULL ? t : nil;
}

- (void)aliothShadowWriteBack
{
	uint8_t *base;
	size_t row, width, height;

	if (_shadowSurface == NULL) {
		return;
	}
	(void)alioth_surface.lock(_shadowSurface, 0, NULL);
	if (alioth_surface_plane(_shadowSurface, _shadowPlane, &base, &row, &width, &height)) {
		[self getBytes:base bytesPerRow:row fromRegion:MTLRegionMake2D(0, 0, _shape.width, _shape.height)
		    mipmapLevel:0];
	}
	(void)alioth_surface.unlock(_shadowSurface, 0, NULL);
}

/* (the K40's, 11-16) a memoryless texture's memory, made here at its first real use (-newTextureWithDescriptor:) */
- (void)aliothSetLazy { _lazy = YES; }
- (void)aliothNoTileOnly { _noTileOnly = YES; }

/* (the K40's, 11-17) boot-arg metal_tile_depth=0: a memoryless multisample depth/stencil texture gets all its samples
 * in memory, as before */
static BOOL
alioth_tile_depth_on(void)
{
	static dispatch_once_t once;
	static BOOL on = YES;

	dispatch_once(&once, ^{
		char args[1024] = "";
		size_t len = sizeof(args) - 1;

		if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0 && strstr(args, "metal_tile_depth=0") != NULL) {
			on = NO;
			rw_print("metal_tile_depth=0: memoryless multisample depth/stencil textures get every sample in memory\n");
		}
	});
	return on;
}
- (void)aliothSetImported { _imported = YES; }
- (BOOL)aliothImported { return _imported || (_parent != nil && [_parent aliothImported]); }
- (void)aliothSetImportedSurface:(void *)surface
{
	_imported = YES;
	if (surface != NULL && _peekSurface == NULL && alioth_peek_on()) {
		_peekSurface = (void *)CFRetain(surface);
	}
}
- (void *)aliothPeekSurface
{
	if (_peekSurface != NULL) {
		return _peekSurface;
	}
	return [_parent isKindOfClass:[AliothMetalTexture class]] ? [(AliothMetalTexture *)_parent aliothPeekSurface] : NULL;
}

- (struct rwa_texture *)mesaTexture
{
	struct rwa_texture *t = __atomic_load_n(&_texture, __ATOMIC_ACQUIRE);

	if (t == NULL && _lazy) {
		@synchronized (self) {
			if ((t = _texture) == NULL) {
				char why[256] = { 0 };

				/*
				 * (the K40's, 11-17) A MEMORYLESS MULTISAMPLE DEPTH/STENCIL texture with one sample of memory: its
				 * samples live in the GPU's tiles only (the library renders it through a surface of the pass's
				 * samples, as Metal's tile GPUs keep a memoryless attachment), and nothing may load, store or read
				 * it. Flutter's Impeller makes a full-screen 4x Depth32Float_Stencil8 one: 55 MB from the kernel,
				 * ~60 ms at every launch (b46), 13.7 MB this way. Not when a pass resolves its depth
				 * (-aliothNoTileOnly). metal_tile_depth=0: as before. The library makes any other shape as asked.
				 */
				t = !_noTileOnly && mesa.texture_create_tile_only != NULL && alioth_tile_depth_on()
				    ? mesa.texture_create_tile_only([_owner mesaDevice], &_shape, why, sizeof(why))
				    : mesa.texture_create([_owner mesaDevice], &_shape, why, sizeof(why));
				if (t == NULL) {
					RW_AGAIN("a memoryless texture's memory, made at its first use: %s\n", why);
				} else {
					__atomic_store_n(&_texture, t, __ATOMIC_RELEASE);
					__atomic_fetch_add(&alioth_memoryless_counts[1], 1, __ATOMIC_RELAXED);
				}
			}
		}
	}
	return t;
}

- (id)device                       { return _owner; }
- (NSUInteger)width                { return _shape.width; }
- (NSUInteger)height               { return _shape.height; }
- (NSUInteger)depth                { return _shape.depth; }
- (NSUInteger)mipmapLevelCount     { return _shape.mip_levels; }
- (NSUInteger)arrayLength          { return _shape.array_length; }
- (NSUInteger)sampleCount          { return _shape.sample_count; }
- (NSUInteger)pixelFormat          { return _shape.pixel_format; }
- (NSUInteger)textureType          { return _shape.type; }
- (NSUInteger)usage                { return _shape.usage; }
- (BOOL)isFramebufferOnly          { return NO; }
- (BOOL)allowGPUOptimizedContents  { return NO; }
- (id)parentTexture                { return _parent; }
- (NSUInteger)parentRelativeLevel  { return _parentLevel; }
- (NSUInteger)parentRelativeSlice  { return _parentSlice; }
- (id)buffer                       { return nil; }
- (NSUInteger)bufferOffset         { return 0; }
- (NSUInteger)bufferBytesPerRow    { return 0; }
- (id)iosurface                    { return nil; }
- (NSUInteger)iosurfacePlane       { return 0; }
/* MTLStorageModeShared, except for a multisample texture, which Metal does not allow to be
 * one: "MTLTextureDescriptor: Multisample textures cannot be allocated with
 * MTLStorageModeShared on this device" is Metal's own sentence, in the framework's own
 * __cstring and not in the validation layer. Answering Private for one is not bookkeeping
 * -- Shared is what makes -replaceRegion: and -getBytes: legal, and those are exactly the
 * two calls the compiler library refuses on a multisample texture (and refuses because
 * neither side can give the samples of a texel a defined order through a map). So the
 * storage mode this reports and the calls that work on it say the same thing. */
- (NSUInteger)storageMode
{
	return _shape.sample_count > 1 ? 2 : 0;   /* MTLStorageModePrivate : Shared */
}
- (NSUInteger)cpuCacheMode         { return 1; }
- (NSUInteger)resourceOptions      { return 0; }
- (NSUInteger)hazardTrackingMode   { return 0; }
- (NSUInteger)allocatedSize        { return 0; }   /* not accounted for yet, and says so */
/* MTLPurgeableStateNonVolatile, for the reason written over the buffer's own: a texture of
 * the compiler library's is held until it is destroyed, so there is no volatile state to
 * report and zero was not a state at all. */
- (NSUInteger)setPurgeableState:(NSUInteger)state { (void)state; return 2; }
- (id)heap                         { return nil; }
- (NSUInteger)heapOffset           { return 0; }
- (BOOL)isAliasable                { return NO; }
- (void)makeAliasable              { }

/*
 * (the K40's) A PVRTC level: no Adreno samples PVRTC, so the library stores the texture as RGBA8 (air_metal.c's table)
 * and the blocks are decoded here by the GL library's decoder (pvrtc.h) -- the whole level at once, because PVRTC1's
 * texels take colour from the neighbouring blocks too, and Metal writes a PVRTC level only whole. A level smaller than
 * a block grid (8x8 texels, 16x8 at 2 bits) comes as that grid and its top-left corner is kept.
 */
- (void)aliothWritePVRTC:(const void *)bytes level:(NSUInteger)level slice:(NSUInteger)slice region:(MTLRegion)region
{
	NSUInteger format = _shape.pixel_format;
	int two = format == MTLPixelFormatPVRTC_RGB_2BPP || format == MTLPixelFormatPVRTC_RGB_2BPP_sRGB ||
	    format == MTLPixelFormatPVRTC_RGBA_2BPP || format == MTLPixelFormatPVRTC_RGBA_2BPP_sRGB;
	BOOL alpha = format >= MTLPixelFormatPVRTC_RGBA_2BPP;
	NSUInteger w = MAX(_shape.width >> level, 1u), h = MAX(_shape.height >> level, 1u);
	NSUInteger pw = MAX(w, two ? 16u : 8u), ph = MAX(h, 8u);
	unsigned origin[3] = { 0, 0, 0 }, size[3] = { (unsigned)w, (unsigned)h, 1 };
	char why[256] = { 0 };
	uint8_t *pixels;

	if (region.origin.x != 0 || region.origin.y != 0 || region.size.width != w || region.size.height != h ||
	    (w & (w - 1)) != 0 || (h & (h - 1)) != 0 || bytes == NULL) {
		RW_AGAIN("a PVRTC write of %lux%lu at (%lu, %lu) into a %lux%lu level: PVRTC is written whole, with sides "
			 "that are powers of two; not written\n", (unsigned long)region.size.width,
			 (unsigned long)region.size.height, (unsigned long)region.origin.x, (unsigned long)region.origin.y,
			 (unsigned long)w, (unsigned long)h);
		return;
	}
	if ((pixels = malloc(pw * ph * 4)) == NULL) {
		rw_print("no memory to decode a %lux%lu PVRTC level\n", (unsigned long)w, (unsigned long)h);
		return;
	}
	pvr_decode(bytes, two, (int)pw, (int)ph, pixels);
	for (size_t i = 3; !alpha && i < pw * ph * 4; i += 4) {
		pixels[i] = 255;
	}
	if (mesa.texture_write([self mesaTexture], (unsigned)level, (unsigned)slice, origin, size, pixels, pw * 4, why,
			       sizeof(why)) != 0) {
		rw_print("writing decoded PVRTC texels: %s\n", why);
	}
	free(pixels);
}

- (void)replaceRegion:(MTLRegion)region
	  mipmapLevel:(NSUInteger)level
		slice:(NSUInteger)slice
	    withBytes:(const void *)bytes
	  bytesPerRow:(NSUInteger)stride
	bytesPerImage:(NSUInteger)image
{
	char why[256] = { 0 };
	unsigned origin[3] = { (unsigned)region.origin.x, (unsigned)region.origin.y,
			       (unsigned)region.origin.z };
	unsigned size[3] = { (unsigned)region.size.width, (unsigned)region.size.height,
			     (unsigned)region.size.depth };

	if (_shape.pixel_format >= MTLPixelFormatPVRTC_RGB_2BPP && _shape.pixel_format <= MTLPixelFormatPVRTC_RGBA_4BPP_sRGB) {
		[self aliothWritePVRTC:bytes level:level slice:slice region:region];
		return;
	}
	/* (the K40's) planes of a 3D region one at a time when the caller says how far apart they are: the library takes
	 * them packed, rows times height, and bytesPerImage may be more (it was ignored: a padded volume came in sheared) */
	if (size[2] > 1 && image != 0) {
		for (unsigned z = 0; z < size[2]; z++) {
			unsigned at[3] = { origin[0], origin[1], origin[2] + z }, one[3] = { size[0], size[1], 1 };

			if (mesa.texture_write([self mesaTexture], (unsigned)level, (unsigned)slice, at, one,
					       (const char *)bytes + (size_t)z * image, stride, why, sizeof(why)) != 0) {
				rw_print("writing texels: %s\n", why);
				return;
			}
		}
		return;
	}
	if (mesa.texture_write([self mesaTexture], (unsigned)level, (unsigned)slice, origin, size, bytes,
			       stride, why, sizeof(why)) != 0) {
		rw_print("writing texels: %s\n", why);
	}
}

- (void)replaceRegion:(MTLRegion)region
	  mipmapLevel:(NSUInteger)level
	    withBytes:(const void *)bytes
	  bytesPerRow:(NSUInteger)stride
{
	[self replaceRegion:region mipmapLevel:level slice:0 withBytes:bytes bytesPerRow:stride
	      bytesPerImage:0];
}

- (void)getBytes:(void *)bytes
     bytesPerRow:(NSUInteger)stride
   bytesPerImage:(NSUInteger)image
      fromRegion:(MTLRegion)region
     mipmapLevel:(NSUInteger)level
	   slice:(NSUInteger)slice
{
	char why[256] = { 0 };
	unsigned origin[3] = { (unsigned)region.origin.x, (unsigned)region.origin.y,
			       (unsigned)region.origin.z };
	unsigned size[3] = { (unsigned)region.size.width, (unsigned)region.size.height,
			     (unsigned)region.size.depth };

	/* (the K40's) a 3D region plane by plane at the caller's bytesPerImage, as -replaceRegion: above */
	if (size[2] > 1 && image != 0) {
		for (unsigned z = 0; z < size[2]; z++) {
			unsigned at[3] = { origin[0], origin[1], origin[2] + z }, one[3] = { size[0], size[1], 1 };

			if (mesa.texture_read([self mesaTexture], (unsigned)level, (unsigned)slice, at, one,
					      (char *)bytes + (size_t)z * image, stride, why, sizeof(why)) != 0) {
				rw_print("reading texels: %s\n", why);
				return;
			}
		}
		return;
	}
	if (mesa.texture_read([self mesaTexture], (unsigned)level, (unsigned)slice, origin, size, bytes,
			      stride, why, sizeof(why)) != 0) {
		rw_print("reading texels: %s\n", why);
	}
}

- (void)getBytes:(void *)bytes
     bytesPerRow:(NSUInteger)stride
      fromRegion:(MTLRegion)region
     mipmapLevel:(NSUInteger)level
{
	[self getBytes:bytes bytesPerRow:stride bytesPerImage:0 fromRegion:region
	   mipmapLevel:level slice:0];
}

- (BOOL)aliothReadDepth:(float *)depth
		 stencil:(uint8_t *)stencil
	      fromRegion:(MTLRegion)region
{
	char why[256] = { 0 };
	unsigned origin[3] = { (unsigned)region.origin.x, (unsigned)region.origin.y,
			       (unsigned)region.origin.z };
	unsigned size[3] = { (unsigned)region.size.width, (unsigned)region.size.height,
			     (unsigned)region.size.depth };

	if (mesa.depth_read == NULL) {
		rw_print("this compiler library has no rwa_depth_read, so it is "
		         "older than this driver and cannot say what a depth buffer holds\n");
		return NO;
	}
	if (mesa.depth_read([self mesaTexture], 0, 0, origin, size, depth, stencil, why,
			    sizeof(why)) != 0) {
		rw_print("reading the depth of a texture: %s\n", why);
		return NO;
	}
	return YES;
}

/* A view of a texture is another texture over the same memory. (The K40, 2026-11-09: nil until
 * the compiler library had rwa_texture_view; SceneKit asks for both forms.) */
- (id)newTextureViewWithPixelFormat:(NSUInteger)format
{
	return [self newTextureViewWithPixelFormat:format textureType:_shape.type
					    levels:NSMakeRange(0, MAX(_shape.mip_levels, 1))
					    slices:NSMakeRange(0, [self aliothSlices])];
}

/* the slices a view of the whole texture spans: Metal counts a cube's faces as slices */
- (NSUInteger)aliothSlices
{
	return MAX(_shape.array_length, 1) * ((_shape.type == 5 || _shape.type == 6) ? 6 : 1);
}

/*
 * THE REST OF WHAT <MTLTexture>, <MTLTextureSPI>, <MTLResource> AND <MTLResourceSPI>
 * REQUIRE: 27 methods with no answer anywhere in this chain before this section. The same
 * three kinds as everywhere else -- served, true by construction, or refused out loud.
 *
 * A view is the texture, or a range of its levels and slices (rwa_texture_subview, 11-09: a
 * pass into one level, a cube's faces sampled as a 2D array), in another format of its texel
 * size or another type Metal allows. With a library older than rwa_texture_subview a range is
 * refused out loud, nil, because a view that aliased the wrong part would be found much later,
 * by a picture that did not change.
 */
/* the shape of a view of `levels` and `slices` of a texture shaped `from`, in shape->type: its
 * own level 0's size -- rwa_texture_subview's, which the library keeps for itself */
static void
alioth_view_shape(struct rwa_texture_shape *shape, const struct rwa_texture_shape *from, NSRange levels,
    NSRange slices)
{
	unsigned l = (unsigned)levels.location;
	BOOL rows = from->type != MTLTextureType1D && from->type != MTLTextureType1DArray;
	BOOL arrayed = shape->type == MTLTextureType1DArray || shape->type == MTLTextureType2DArray ||
	    shape->type == MTLTextureType2DMultisampleArray;

	shape->width = MAX(from->width >> l, 1u);
	shape->height = rows ? MAX(from->height >> l, 1u) : 1;
	shape->depth = from->type == MTLTextureType3D ? MAX(from->depth >> l, 1u) : 1;
	shape->mip_levels = (unsigned)levels.length;
	shape->array_length = shape->type == MTLTextureTypeCubeArray ? (unsigned)slices.length / 6 :
	    arrayed ? (unsigned)slices.length : 1;
}

- (id)newTextureViewWithPixelFormat:(NSUInteger)format
			textureType:(NSUInteger)type
			     levels:(NSRange)levels
			     slices:(NSRange)slices
{
	char why[512] = { 0 };
	struct rwa_texture_shape shape = _shape;
	struct rwa_texture *view;
	BOOL whole = levels.location == 0 && levels.length == MAX(_shape.mip_levels, 1) && slices.location == 0 &&
	    slices.length == [self aliothSlices];

	if (mesa.texture_subview == NULL && (mesa.texture_view == NULL || !whole)) {
		RW_AGAIN("a texture view of levels %lu+%lu and slices %lu+%lu, and this compiler library has %s; nil\n",
			 (unsigned long)levels.location, (unsigned long)levels.length, (unsigned long)slices.location,
			 (unsigned long)slices.length, mesa.texture_view == NULL ? "no rwa_texture_view" :
			 "no rwa_texture_subview (views of the whole texture only)");
		return nil;
	}
	shape.pixel_format = (unsigned)format;
	shape.type = (unsigned)type;
	view = mesa.texture_subview != NULL ?
	    mesa.texture_subview([self mesaTexture], &shape, (unsigned)levels.location, (unsigned)levels.length,
		(unsigned)slices.location, (unsigned)slices.length, why, sizeof(why)) :
	    mesa.texture_view([self mesaTexture], &shape, why, sizeof(why));
	if (view == NULL) {
		RW_AGAIN("a texture view of levels %lu+%lu and slices %lu+%lu: %s; nil\n", (unsigned long)levels.location,
			 (unsigned long)levels.length, (unsigned long)slices.location, (unsigned long)slices.length, why);
		return nil;
	}
	alioth_view_shape(&shape, &_shape, levels, slices);
	AliothMetalTexture *texture = [[AliothMetalTexture alloc] initWithAliothDevice:_owner texture:view
										 shape:&shape];

	if (texture != nil) {
		texture->_parent = [self retain];
		texture->_parentLevel = levels.location;
		texture->_parentSlice = slices.location;
		/* (the library's view keeps the texture's swizzle: so does what it is asked) */
		texture->_swizzled = _swizzled;
		texture->_swizzle = _swizzle;
	}
	return texture;
}

/* (the K40's) sampling reads these channels (Metal's MTLTextureSwizzle, each of the texel as its format gives
 * it), by rwa_texture_swizzle; NO, said, when the library cannot. The identity needs nothing. */
- (BOOL)aliothSetSwizzle:(MTLTextureSwizzleChannels)swizzle
{
	const unsigned char channels[4] = { swizzle.red, swizzle.green, swizzle.blue, swizzle.alpha };
	BOOL identity = swizzle.red == MTLTextureSwizzleRed && swizzle.green == MTLTextureSwizzleGreen &&
	    swizzle.blue == MTLTextureSwizzleBlue && swizzle.alpha == MTLTextureSwizzleAlpha;
	char why[256] = { 0 };

	if (identity && !_swizzled) {
		return YES;
	}
	if (mesa.texture_swizzle == NULL) {
		RW_AGAIN("a texture swizzled %u %u %u %u, and this compiler library has no rwa_texture_swizzle; nil\n",
			 channels[0], channels[1], channels[2], channels[3]);
		return NO;
	}
	if (mesa.texture_swizzle([self mesaTexture], channels, why, sizeof(why)) != 0) {
		RW_AGAIN("a texture swizzled %u %u %u %u: %s; nil\n", channels[0], channels[1], channels[2], channels[3],
			 why);
		return NO;
	}
	_swizzled = !identity;
	_swizzle = swizzle;
	return YES;
}

/*
 * (the K40's) What a render pass draws into for an attachment of this texture at `level` and
 * `slice` (a mip level, a cube's face, an array's slice): itself when that is all of a 2D
 * texture, else a 2D view of that one level and slice, made once and kept with the texture --
 * the same object every pass, so its kept surface lets freedreno batch a pass's draws. The pass
 * drew into level 0 and slice 0 whatever it asked for, until 11-09. The view does not retain
 * this texture (it is kept BY it); nil when the library cannot make it.
 */
- (id)aliothAttachmentLevel:(NSUInteger)level slice:(NSUInteger)slice
{
	BOOL ms = _shape.type == MTLTextureType2DMultisample || _shape.type == MTLTextureType2DMultisampleArray;
	NSNumber *key = [NSNumber numberWithUnsignedLongLong:((unsigned long long)level << 32) | slice];
	struct rwa_texture_shape shape = _shape;
	char why[512] = { 0 };
	struct rwa_texture *t;
	AliothMetalTexture *view;

	if (level == 0 && slice == 0 && (_shape.type == MTLTextureType2D || _shape.type == MTLTextureType2DMultisample)) {
		return self;
	}
	@synchronized (self) {
		if ((view = [_attachmentViews objectForKey:key]) != nil) {
			return view;
		}
		if (mesa.texture_subview == NULL) {
			RW_ONCE("a pass into level %lu, slice %lu of a texture, and this compiler library has no "
				"rwa_texture_subview; drawn into the texture as it is\n", (unsigned long)level,
				(unsigned long)slice);
			return nil;
		}
		shape.type = ms ? MTLTextureType2DMultisample : MTLTextureType2D;
		t = mesa.texture_subview([self mesaTexture], &shape, (unsigned)level, 1, (unsigned)slice, 1, why, sizeof(why));
		if (t == NULL) {
			RW_AGAIN("a pass into level %lu, slice %lu of a texture: %s; drawn into the texture as it is\n",
				 (unsigned long)level, (unsigned long)slice, why);
			return nil;
		}
		alioth_view_shape(&shape, &_shape, NSMakeRange(level, 1), NSMakeRange(slice, 1));
		view = [[AliothMetalTexture alloc] initWithAliothDevice:_owner texture:t shape:&shape];
		if (view == nil) {
			return nil;
		}
		if ([self aliothImported]) {
			[view aliothSetImported];
		}
		if (_attachmentViews == nil) {
			_attachmentViews = [[NSMutableDictionary alloc] init];
		}
		[_attachmentViews setObject:view forKey:key];
		[view release];
		return view;
	}
}
- (id)newTextureViewWithPixelFormat:(NSUInteger)format
			textureType:(NSUInteger)type
			     levels:(NSRange)levels
			     slices:(NSRange)slices
			    swizzle:(MTLTextureSwizzleChannels)swizzle
{
	AliothMetalTexture *view = [self newTextureViewWithPixelFormat:format textureType:type levels:levels
							       slices:slices];

	/* (the K40's) the view's own channels, over the texel as its format gives it; until 11-09 ignored */
	if (view != nil && ![view aliothSetSwizzle:swizzle]) {
		[view release];
		return nil;
	}
	return view;
}
- (id)newSharedTextureHandle { return nil; }   /* nothing here is shared between processes */

/* Served out of the shape this texture was made with, which is the only place that
 * knowledge exists: a cube is six faces, everything else is one. (The K40, 2026-11-09:
 * MTLTextureTypeCube is 5 and CubeArray 6 in the iOS 16.5 SDK's MTLTexture.h; this said 3
 * and 4, which are 2DArray and 2DMultisample, and answered six faces for those.) */
- (NSUInteger)numFaces
{
	return (_shape.type == MTLTextureTypeCube || _shape.type == MTLTextureTypeCubeArray) ? 6 : 1;
}
/* The swizzle it was made with (descriptor or view, -aliothSetSwizzle:), else the identity --
 * MTLTextureSwizzleChannelsDefault's quadruple: nothing reorders its channels, red reads red. */
- (MTLTextureSwizzleChannels)swizzle
{
	return _swizzled ? _swizzle : MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen,
								      MTLTextureSwizzleBlue, MTLTextureSwizzleAlpha);
}
/* 0, the key of "nothing is swizzled"; else the four channels, a byte each */
- (unsigned int)swizzleKey
{
	return _swizzled ? (unsigned)_swizzle.red | (unsigned)_swizzle.green << 8 | (unsigned)_swizzle.blue << 16 |
	    (unsigned)_swizzle.alpha << 24 : 0;
}
/* Nothing here is a view, so every texture is its own root, and nil is what Apple's own
 * resource answers for one that was allocated rather than derived. */
- (id)rootResource { return nil; }

/*
 * True by construction, and each is a sentence about this driver rather than a shrug:
 *
 *   - nothing aliases: each texture is its own allocation of the compiler library's (a
 *     heap's too: no sub-allocation), and -makeAliasable does nothing, so "does this overlap
 *     that" is NO for every pair, for certain;
 *   - no compression to feed back: freedreno may compress a texture (UBWC; never one a
 *     shader writes since 11-16, air_metal.c texture_of_shape), but that is the GPU's own
 *     business, invisible through every call Metal has;
 *   - nothing is sparse: there is no tail, so its size and its first mipmap are zero;
 *   - nothing is a drawable: a texture of this driver never comes from a CAMetalLayer, it is
 *     the attachment a pass draws into and -getBytes: reads back;
 *   - nothing is purgeable or incomplete, for the reason written over the buffer's pair.
 */
- (BOOL)doesAliasResource:(id)resource { (void)resource; return NO; }
- (BOOL)doesAliasAnyResources:(const id *)resources count:(NSUInteger)count
{
	(void)resources; (void)count;
	return NO;
}
- (BOOL)doesAliasAllResources:(const id *)resources count:(NSUInteger)count
{
	(void)resources; (void)count;
	return NO;
}
- (BOOL)isCompressed             { return NO; }
- (NSInteger)compressionFeedback { return 0; }
- (BOOL)isSparse                 { return NO; }
- (NSUInteger)firstMipmapInTail  { return 0; }
- (NSUInteger)tailSizeInBytes    { return 0; }
- (BOOL)isShareable              { return NO; }
- (BOOL)isDrawable               { return NO; }
- (BOOL)isComplete               { return YES; }
- (void)waitUntilComplete        { }
- (BOOL)isPurgeable              { return NO; }
- (NSUInteger)protectionOptions  { return 0; }
- (NSUInteger)unfilteredResourceOptions { return [self resourceOptions]; }
/* Zero is "not rotated": this texture is not a rotated view of a display surface, which is
 * the only thing in Metal that sets this. */
- (NSUInteger)rotation { return 0; }
/*
 * The identifier an argument buffer would hold for this texture. This driver has no
 * argument buffers -- the device answers no to every tier of them -- and the compiler
 * library hands out no bindless handle, so there is no identifier to give; zero is the one
 * value that cannot be mistaken for a resource, and it is said once because a caller that
 * asks is a caller that was about to write it into a buffer a shader reads.
 */
- (MTLResourceID)gpuResourceID
{
	MTLResourceID resourceID = { 0 };

	RW_ONCE("a GPU resource ID was asked of a texture; this driver has no "
		"argument buffers and no bindless handles, so it answers zero\n");
	return resourceID;
}
- (NSUInteger)gpuHandle { return 0; }
/* Whose allocation this is for the kernel's accounting. We never tell the kernel, so the
 * true answer is this process until somebody says otherwise, and then it is what they said. */
- (int)responsibleProcess
{
	return _responsibleProcess != 0 ? _responsibleProcess : getpid();
}
- (void)setResponsibleProcess:(int)pid { _responsibleProcess = pid; }

@end

@implementation AliothMetalSampler

- (instancetype)initWithAliothDevice:(AliothMetalDevice *)device
			      sampler:(struct rwa_sampler *)sampler
			   descriptor:(id)descriptor
{
	/* the initialiser AGXA11FamilySampler sends to super; the descriptor is passed on
	 * because the base keeps it and the pipeline-state assertions taught us not to send
	 * nil to one of these */
	self = [super initWithDevice:device samplerDescriptor:descriptor];
	if (self == nil) {
		mesa.sampler_destroy(sampler);
		return nil;
	}
	_sampler = sampler;
	_descriptor = [descriptor copy];
	return self;
}

- (void)dealloc
{
	if (_sampler != NULL) {
		mesa.sampler_destroy(_sampler);
	}
	[_descriptor release];
	[_clamped release];
	[super dealloc];
}

- (struct rwa_sampler *)mesaSampler { return _sampler; }

/*
 * (the K40's) -set...SamplerState:lodMinClamp:lodMaxClamp:atIndex: replaces the sampler's own lod range for that one
 * binding. The compiler library takes the range when a sampler is made, so a binding with a range of its own gets a
 * sampler made for it: the same descriptor with the binding's range, made once per range and kept here. Until
 * 11-16 the range was said and dropped -- and in the compute encoder the saying also dropped every later dispatch of
 * the encoder (its one "refused" flag). At most 16 ranges are kept; past that the old ones are let go (a work that
 * uses one retains it).
 */
- (id)aliothWithLodMin:(float)lodMin max:(float)lodMax
{
	if (_descriptor == nil ||
	    ([_descriptor lodMinClamp] == lodMin && [_descriptor lodMaxClamp] == lodMax)) {
		return self;
	}
	NSString *key = [NSString stringWithFormat:@"%a %a", (double)lodMin, (double)lodMax];

	@synchronized (self) {
		id made = [_clamped objectForKey:key];

		if (made != nil) {
			return made;
		}
		MTLSamplerDescriptor *ranged = [[_descriptor copy] autorelease];

		[ranged setLodMinClamp:lodMin];
		[ranged setLodMaxClamp:lodMax];
		made = [[self device] newSamplerStateWithDescriptor:ranged];
		if (made == nil) {
			return self;    /* (the device said why) */
		}
		if (_clamped == nil) {
			_clamped = [[NSMutableDictionary alloc] init];
		} else if ([_clamped count] >= 16) {
			[_clamped removeAllObjects];
		}
		[_clamped setObject:made forKey:key];
		[made release];
		return made;
	}
}

@end

@implementation AliothMetalDepthStencilState

- (instancetype)initWithAliothDevice:(AliothMetalDevice *)device
				state:(struct rwa_depth_stencil *)state
			   descriptor:(MTLDepthStencilDescriptor *)descriptor
{
	/* The base class's own designated initialiser, which validates the descriptor,
	 * sends `init` to super and fills _device and _label (0x181a29b38). The descriptor
	 * is handed on for the same reason the sampler's is: the base reads it, and a nil
	 * there is reported by Apple's own validation. */
	self = [super initWithDevice:device depthStencilDescriptor:descriptor];
	if (self == nil) {
		mesa.depth_stencil_destroy(state);
		return nil;
	}
	_state = state;

	/*
	 * The four answers <MTLDepthStencilStateSPI> requires and the base class gives as
	 * NO (nil-stubs at 0x181b1b5e0 and its neighbours). They are the only methods of
	 * this object that are a statement about what it will do, so they are derived from
	 * the descriptor rather than left at a default that would be false for every state
	 * that writes anything.
	 *
	 * "Reads" means the test consults the buffer: MTLCompareFunctionAlways consults
	 * nothing, anything else does. For the stencil an operation other than Keep also
	 * reads it, because incrementing or inverting a value means fetching it first.
	 */
	MTLStencilDescriptor *faces[2] = { [descriptor frontFaceStencil],
					   [descriptor backFaceStencil] };

	_writesDepth = [descriptor isDepthWriteEnabled];
	_readsDepth = [descriptor depthCompareFunction] != MTLCompareFunctionAlways;
	for (unsigned i = 0; i < 2; i++) {
		MTLStencilDescriptor *f = faces[i];
		BOOL keeps;

		if (f == nil) {
			continue;   /* null_resettable, so this is Metal's default: no stencil */
		}
		keeps = [f stencilFailureOperation] == MTLStencilOperationKeep &&
			[f depthFailureOperation] == MTLStencilOperationKeep &&
			[f depthStencilPassOperation] == MTLStencilOperationKeep;
		if ([f stencilCompareFunction] != MTLCompareFunctionAlways || !keeps) {
			_readsStencil = YES;
		}
		if (!keeps && [f writeMask] != 0) {
			_writesStencil = YES;
		}
	}
	return self;
}

- (void)dealloc
{
	if (_state != NULL) {
		mesa.depth_stencil_destroy(_state);
	}
	[super dealloc];
}

- (struct rwa_depth_stencil *)mesaDepthStencil { return _state; }

- (BOOL)readsDepth    { return _readsDepth; }
- (BOOL)writesDepth   { return _writesDepth; }
- (BOOL)readsStencil  { return _readsStencil; }
- (BOOL)writesStencil { return _writesStencil; }

@end

/*
 * (the K40's) Metal's pipeline reflection, made of what the compiler library read out of Apple's metadata
 * (rwa_render_arguments, rwa_compute_arguments): MTLArgument and the iOS 16 MTLBinding in one object, MTLStructType,
 * MTLStructMember, MTLArrayType, and MTLRenderPipelineReflection / MTLComputePipelineReflection. Metal's own classes
 * are made by its compiler, which is nil here, so it was reflection that was nil -- and SpriteKit's renderer (Jet)
 * and SceneKit look every argument up BY NAME in -vertexArguments / -fragmentArguments and bind at the index it
 * reports (SceneKit also finds a buffer's members by name). With nil they bound nothing: "FastSingle_FragFunc reads
 * texture 0 and 0 textures were bound". These answer by the protocols' selectors; nothing checks their class.
 */

/* MTLDataType from a type name as Apple's metadata writes it ("float4x4", "half3", "packed_float3", "uint") */
static NSUInteger
alioth_data_type(const char *type)
{
	static const struct {
		const char *name;
		NSUInteger scalar;
	} bases[] = {
		{ "float", MTLDataTypeFloat }, { "half", MTLDataTypeHalf }, { "int", MTLDataTypeInt },
		{ "uint", MTLDataTypeUInt }, { "short", MTLDataTypeShort }, { "ushort", MTLDataTypeUShort },
		{ "char", MTLDataTypeChar }, { "uchar", MTLDataTypeUChar }, { "bool", MTLDataTypeBool },
	};

	if (type == NULL) {
		return MTLDataTypeNone;
	}
	if (strncmp(type, "packed_", 7) == 0) {
		type += 7;
	}
	for (size_t i = 0; i < sizeof(bases) / sizeof(bases[0]); i++) {
		size_t n = strlen(bases[i].name);
		const char *rest = type + n;

		if (strncmp(type, bases[i].name, n) != 0) {
			continue;
		}
		if (*rest == '\0') {
			return bases[i].scalar;
		}
		if (rest[0] >= '2' && rest[0] <= '4') {
			unsigned columns = (unsigned)(rest[0] - '0');

			if (rest[1] == '\0') {
				return bases[i].scalar + (columns - 1);         /* Float2 = Float + 1, ... */
			}
			if (rest[1] == 'x' && rest[2] >= '2' && rest[2] <= '4' && rest[3] == '\0') {
				unsigned rows = (unsigned)(rest[2] - '0');

				if (bases[i].scalar == MTLDataTypeFloat) {
					return MTLDataTypeFloat2x2 + (columns - 2) * 3 + (rows - 2);
				}
				if (bases[i].scalar == MTLDataTypeHalf) {
					return MTLDataTypeHalf2x2 + (columns - 2) * 3 + (rows - 2);
				}
			}
		}
	}
	return MTLDataTypeNone;
}

@interface AliothMetalArrayType : NSObject {
@public
	NSUInteger elementType, arrayLength, stride;
}
@end

@implementation AliothMetalArrayType
- (NSUInteger)dataType                  { return MTLDataTypeArray; }
- (NSUInteger)elementType               { return elementType; }
- (NSUInteger)arrayLength               { return arrayLength; }
- (NSUInteger)stride                    { return stride; }
- (NSUInteger)argumentIndexStride       { return 0; }
- (id)elementStructType                 { return nil; }
- (id)elementArrayType                  { return nil; }
- (id)elementTextureReferenceType       { return nil; }
- (id)elementPointerType                { return nil; }
@end

@interface AliothMetalStructType : NSObject {
@public
	NSArray *members;                       /* AliothMetalStructMember each */
}
@end

@interface AliothMetalStructMember : NSObject {
@public
	NSString *name;
	NSUInteger offset, dataType;
	AliothMetalStructType *structType;      /* a struct member: empty, its members are not kept */
	AliothMetalArrayType *arrayType;        /* "T[n]" */
}
@end

@implementation AliothMetalStructMember
- (NSString *)name                      { return name; }
- (NSUInteger)offset                    { return offset; }
- (NSUInteger)dataType                  { return dataType; }
- (id)structType                        { return structType; }
- (id)arrayType                         { return arrayType; }
- (id)textureReferenceType              { return nil; }
- (id)pointerType                       { return nil; }
- (NSUInteger)argumentIndex             { return 0; }

- (void)dealloc
{
	[name release];
	[structType release];
	[arrayType release];
	[super dealloc];
}
@end

@implementation AliothMetalStructType
- (NSUInteger)dataType                  { return MTLDataTypeStruct; }
- (NSArray *)members                    { return members; }

- (id)memberByName:(NSString *)name
{
	for (AliothMetalStructMember *m in members) {
		if ([m->name isEqualToString:name]) {
			return m;
		}
	}
	return nil;
}

- (void)dealloc
{
	[members release];
	[super dealloc];
}
@end

/* a buffer's struct, from air.struct_type_info's members */
static AliothMetalStructType *
alioth_struct_type(const struct rwa_struct_member *members, unsigned count)
{
	AliothMetalStructType *type = [[AliothMetalStructType alloc] init];
	NSMutableArray *list = [[NSMutableArray alloc] initWithCapacity:count];

	for (unsigned i = 0; i < count; i++) {
		AliothMetalStructMember *m = [[AliothMetalStructMember alloc] init];
		const char *tn = members[i].type_name ? members[i].type_name : "";
		const char *bracket = strchr(tn, '[');

		m->name = [[NSString alloc] initWithUTF8String:members[i].name ? members[i].name : ""];
		m->offset = members[i].offset;
		if (members[i].is_struct) {
			m->dataType = MTLDataTypeStruct;
			m->structType = [[AliothMetalStructType alloc] init];
		} else if (bracket != NULL) {
			char element[64];
			size_t n = MIN((size_t)(bracket - tn), sizeof(element) - 1);
			unsigned long length = strtoul(bracket + 1, NULL, 10);

			memcpy(element, tn, n);
			element[n] = '\0';
			m->dataType = MTLDataTypeArray;
			m->arrayType = [[AliothMetalArrayType alloc] init];
			m->arrayType->elementType = alioth_data_type(element);
			m->arrayType->arrayLength = length;
			m->arrayType->stride = length != 0 ? members[i].size / length : 0;
		} else {
			m->dataType = alioth_data_type(tn);
		}
		[list addObject:m];
		[m release];
	}
	type->members = list;
	return [type autorelease];
}

@interface AliothMetalArgument : NSObject {
@public
	NSString *name;
	NSUInteger type, access, index, size, align, dataType, textureType, textureDataType, arrayLength;
	BOOL active, depth;
	AliothMetalStructType *structType;
}
@end

@implementation AliothMetalArgument
/* MTLArgument */
- (NSString *)name                      { return name; }
- (NSUInteger)type                      { return type; }     /* MTLArgumentType and MTLBindingType agree */
- (NSUInteger)access                    { return access; }
- (NSUInteger)index                     { return index; }
- (BOOL)isActive                        { return active; }
- (NSUInteger)bufferAlignment           { return align; }
- (NSUInteger)bufferDataSize            { return size; }
- (NSUInteger)bufferDataType            { return dataType; }
- (id)bufferStructType                  { return structType; }
- (id)bufferPointerType                 { return nil; }
- (NSUInteger)threadgroupMemoryAlignment { return align; }
- (NSUInteger)threadgroupMemoryDataSize { return size; }
- (NSUInteger)textureType               { return textureType; }
- (NSUInteger)textureDataType           { return textureDataType; }
- (BOOL)isDepthTexture                  { return depth; }
- (NSUInteger)arrayLength               { return arrayLength; }
/* MTLBinding and its kin, iOS 16 */
- (BOOL)isUsed                          { return active; }
- (BOOL)isArgument                      { return NO; }
- (NSUInteger)objectPayloadAlignment    { return 0; }
- (NSUInteger)objectPayloadDataSize     { return 0; }

- (NSString *)description
{
	return [NSString stringWithFormat:@"<AliothMetalArgument %@: type %lu index %lu%s>", name, (unsigned long)type,
	    (unsigned long)index, active ? "" : ", inactive"];
}

- (void)dealloc
{
	[name release];
	[structType release];
	[super dealloc];
}
@end

static NSArray *
alioth_arguments(const struct rwa_argument *args, unsigned count)
{
	NSMutableArray *list = [NSMutableArray arrayWithCapacity:count];

	for (unsigned i = 0; i < count; i++) {
		const struct rwa_argument *a = &args[i];
		AliothMetalArgument *m = [[AliothMetalArgument alloc] init];
		BOOL half = a->element_bits == 16;

		m->name = [[NSString alloc] initWithUTF8String:a->name ? a->name : ""];
		m->type = a->kind;
		m->access = a->access;
		m->index = a->index;
		m->active = a->active != 0;
		m->size = a->size;
		m->align = a->align;
		m->arrayLength = a->array_length != 0 ? a->array_length : 1;
		m->textureType = a->type_known ? a->texture_type : MTLTextureType2D;
		m->textureDataType = a->element == 1 ? (half ? MTLDataTypeHalf : MTLDataTypeFloat) :
		    a->element == 2 ? (half ? MTLDataTypeShort : MTLDataTypeInt) :
		    a->element == 3 ? (half ? MTLDataTypeUShort : MTLDataTypeUInt) : MTLDataTypeNone;
		m->depth = a->is_depth != 0;
		if (a->kind == MTLArgumentTypeBuffer) {
			m->dataType = alioth_data_type(a->type_name);
			/* a struct: its members when the metadata lists them, an empty struct when it does not */
			if (a->member_count != 0 || (m->dataType == MTLDataTypeNone && a->type_name && a->type_name[0])) {
				m->dataType = MTLDataTypeStruct;
				m->structType = [alioth_struct_type(a->members, a->member_count) retain];
			}
		}
		[list addObject:m];
		[m release];
	}
	return list;
}

@interface AliothMetalReflection : NSObject {
@public
	NSArray *vertex, *fragment;             /* a compute pipeline's arguments are `vertex` */
}
@end

@implementation AliothMetalReflection
- (NSArray *)vertexArguments            { return vertex; }
- (NSArray *)fragmentArguments          { return fragment; }
- (NSArray *)tileArguments              { return @[]; }
- (NSArray *)vertexBindings             { return vertex; }
- (NSArray *)fragmentBindings           { return fragment; }
- (NSArray *)tileBindings               { return @[]; }
- (NSArray *)objectBindings             { return @[]; }
- (NSArray *)meshBindings               { return @[]; }
- (NSArray *)arguments                  { return vertex; }
- (NSArray *)bindings                   { return vertex; }

- (void)dealloc
{
	[vertex release];
	[fragment release];
	[super dealloc];
}
@end

/* The first few reflections of a process written down: what a framework is told it may bind, by name */
static void
alioth_reflection_note(const char *what, const struct rwa_argument *args, unsigned count)
{
	static _Atomic unsigned told;
	char line[640];
	size_t k;

	if (told >= 12) {
		return;
	}
	told++;
	k = (size_t)snprintf(line, sizeof(line), "reflection of %s:", what);
	for (unsigned i = 0; i < count && k < sizeof(line) - 1; i++) {
		static const char *const kinds[] = { "buffer", "threadgroup", "texture", "sampler" };

		k += (size_t)snprintf(line + k, sizeof(line) - k, " %s=%s %u%s", args[i].name ? args[i].name : "?",
		    args[i].kind < 4 ? kinds[args[i].kind] : "?", args[i].index, args[i].active ? "" : " (unused)");
	}
	rw_print("%s\n", line);
}

@implementation AliothMetalComputePipeline

- (instancetype)initWithAliothDevice:(AliothMetalDevice *)device
			     compute:(struct rwa_compute *)compute
				info:(const struct rwa_compute_info *)info
			  descriptor:(id)descriptor
{
	/* _MTLComputePipelineState's designated initialiser is the one AGX sends to super
	 * (0x2092477e0 -> 0x181a2e068). The descriptor must not be nil: the base asserts on
	 * that at its own line 1504, and the first version of this passed nil and was killed
	 * by it. */
	self = [super initWithDevice:device pipelineStateDescriptor:descriptor];
	if (self == nil) {
		mesa.compute_destroy(compute);
		return nil;
	}
	_owner = device;
	_compute = compute;
	_info = *info;
	/* and the same for a kernel with a set, for the same reason */
	if (_info.argbuf_mask != 0) {
		RW_ONCE("a compute pipeline declares argument buffers at Metal buffer indices "
			"%#x; their members are bound from what an MTLArgumentEncoder "
			"recorded\n", _info.argbuf_mask);
	}
	return self;
}

- (void)dealloc
{
	if (_compute != NULL) {
		mesa.compute_destroy(_compute);
	}
	[super dealloc];
}

- (struct rwa_compute *)compute
{
	return _compute;
}

- (id)aliothReflection
{
	enum { MAX_ARGS = 128 };
	struct rwa_argument *args;
	unsigned count = 0;
	char why[512] = { 0 };

	if (mesa.compute_arguments == NULL) {
		RW_ONCE("pipeline reflection was asked for and this compiler library has no rwa_compute_arguments: nil\n");
		return nil;
	}
	if ((args = calloc(MAX_ARGS, sizeof(*args))) == NULL) {
		return nil;
	}
	if (mesa.compute_arguments(_compute, args, MAX_ARGS, &count, why, sizeof(why)) != 0) {
		rw_print("pipeline reflection: %s\n", why);
		free(args);
		return nil;
	}
	alioth_reflection_note("a kernel", args, count);
	AliothMetalReflection *reflection = [[AliothMetalReflection alloc] init];

	reflection->vertex = [alioth_arguments(args, count) retain];
	reflection->fragment = [[NSArray alloc] init];
	free(args);
	return [reflection autorelease];
}

/* The three the base class answers with nothing at all (docs/metal.md 10.8), so they can
 * only come from whoever compiled the shader -- which is why the contract carries them. */
- (NSUInteger)maxTotalThreadsPerThreadgroup { return _info.max_threads_per_group; }
- (NSUInteger)threadExecutionWidth          { return _info.thread_execution_width; }
- (NSUInteger)staticThreadgroupMemoryLength { return _info.static_shared_bytes; }

- (id)device { return _owner; }

@end

@implementation AliothMetalRenderPipeline

- (instancetype)initWithAliothDevice:(AliothMetalDevice *)device
			       render:(struct rwa_render *)render
				 info:(const struct rwa_render_info *)info
			   descriptor:(id)descriptor
{
	/* the initialiser AGXA11FamilyRenderPipeline sends to super (0x181a294dc), and a real
	 * descriptor, for the reason the compute one learned at its own line 1504 */
	self = [super initWithDevice:device pipelineStateDescriptor:descriptor];
	if (self == nil) {
		mesa.render_destroy(render);
		return nil;
	}
	_owner = device;
	_render = render;
	_info = *info;
	if (info->generated_vertex_stage) {
		rw_print("this pipeline's vertex stage was generated, so what it "
		         "draws is the fragment shader over the whole attachment\n");
	}
	/* The first pipeline of this process whose shaders declare an ARGUMENT BUFFER, named
	 * once: every measurement this port has of argument buffers is on the host, and this
	 * line is how a boot says a pipeline with a set was built at all. The indices matter
	 * because the draw binds nothing of that set out of the buffer table -- it binds what
	 * the encoder recorded for whatever buffer is bound there. */
	if (info->vertex_argbuf_mask != 0 || info->fragment_argbuf_mask != 0) {
		RW_ONCE("a render pipeline declares argument buffers: the vertex stage at "
			"Metal buffer indices %#x and the fragment stage at %#x. Their members "
			"are bound from what an MTLArgumentEncoder recorded, and a buffer "
			"bound there that nobody encoded is refused by name\n",
			info->vertex_argbuf_mask, info->fragment_argbuf_mask);
	}
	return self;
}

- (void)dealloc
{
	if (_render != NULL) {
		mesa.render_destroy(_render);
	}
	[super dealloc];
}

- (struct rwa_render *)render { return _render; }

- (id)aliothReflection
{
	enum { MAX_ARGS = 128 };
	struct rwa_argument *args[2];
	unsigned count[2] = { 0, 0 };
	char why[512] = { 0 };
	AliothMetalReflection *reflection = nil;

	if (mesa.render_arguments == NULL) {
		RW_ONCE("pipeline reflection was asked for and this compiler library has no rwa_render_arguments: nil\n");
		return nil;
	}
	args[0] = calloc(MAX_ARGS, sizeof(struct rwa_argument));
	args[1] = calloc(MAX_ARGS, sizeof(struct rwa_argument));
	if (args[0] == NULL || args[1] == NULL) {
		goto out;
	}
	for (unsigned stage = 0; stage < 2; stage++) {
		if (mesa.render_arguments(_render, stage, args[stage], MAX_ARGS, &count[stage], why, sizeof(why)) != 0) {
			rw_print("pipeline reflection: %s\n", why);
			goto out;
		}
	}
	alioth_reflection_note("a vertex function", args[0], count[0]);
	alioth_reflection_note("a fragment function", args[1], count[1]);
	reflection = [[[AliothMetalReflection alloc] init] autorelease];
	reflection->vertex = [alioth_arguments(args[0], count[0]) retain];
	reflection->fragment = [alioth_arguments(args[1], count[1]) retain];
out:
	free(args[0]);
	free(args[1]);
	return reflection;
}

- (BOOL)writesDepth           { return _info.fragment_writes_depth != 0; }
- (unsigned)vertexStreamMask  { return _info.vertex_stream_mask; }
- (unsigned)vertexStreamCount { return _info.vertex_streams; }
- (unsigned)vertexElementCount { return _info.vertex_attribute_count; }
- (unsigned)vertexElementAttribute:(unsigned)index
{
	unsigned n = sizeof(_info.vertex_attribute_index) /
		     sizeof(_info.vertex_attribute_index[0]);

	/* ~0u and not 0 for an index past the end: attribute 0 is a real answer, and a
	 * caller that asked for element 5 of a pipeline with two would otherwise read the
	 * mapping as if it had five. */
	return index < _info.vertex_attribute_count && index < n
	    ? _info.vertex_attribute_index[index] : ~0u;
}
- (id)device                  { return _owner; }

/* The base class answers this one with `mov x0, #0; ret` (0x181b0eee0), and a zero would read
 * as "no threads"; the number is the one the compiler library reports for a compiled stage. */
- (NSUInteger)maxTotalThreadsPerThreadgroup { return 1024; }
- (BOOL)threadgroupSizeMatchesTileSize      { return NO; }
- (NSUInteger)imageblockSampleLength        { return 0; }
- (NSUInteger)imageblockMemoryLengthForDimensions:(MTLSize)dimensions
{
	(void)dimensions;
	return 0;
}

/* The last two of <MTLRenderPipelineStateSPI> that nothing in this chain answered. Shader
 * debug information is what Metal's own debugger reads out of a pipeline built with it;
 * there is none here, and nil is the answer Apple's driver gives for a pipeline that was
 * built without it, so the caller already has this path. */
- (id)newVertexShaderDebugInfo   { return nil; }
- (id)newFragmentShaderDebugInfo { return nil; }

@end

/*
 * (the K40's, 11-16) RECYCLED WORKS. One AliothMetalWork is made per draw (~2.4 KB: its binding tables are fixed
 * arrays of 32) and freed with its command buffer, and Flutter's raster thread spent ~12% of its running time in
 * malloc and free for them (round b10's psample of Runner: objc_alloc_init under -recordDraw: 7.3%,
 * small_free_list_add_ptr 5.9%; ~29000 draws a second). A work let go now goes back to a pool -- what the runtime
 * keeps for the object let go first (objc_destructInstance: side-table counts, weak references, associations) -- and
 * the next +allocWithZone: takes it back zeroed (objc_constructInstance), at most 512 kept, an exact AliothMetalWork
 * only. Boot-arg metal_work_pool=0: malloc and free every time, as before.
 */
static os_unfair_lock alioth_work_lock = OS_UNFAIR_LOCK_INIT;
/* (11-17: 2048, was 512 -- the run thread keeps ~9 of Flutter's 48-draw buffers in flight and their works alive until
 * each completes; 2048 x ~2.4 KB is at most ~5 MB kept, and only after such a peak) */
static void *alioth_work_pool[2048];
static unsigned alioth_work_pooled;

static BOOL
alioth_work_pool_on(void)
{
	static dispatch_once_t once;
	static BOOL on = YES;

	dispatch_once(&once, ^{
		char args[1024] = "";
		size_t len = sizeof(args) - 1;

		on = !(sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0 && strstr(args, "metal_work_pool=0") != NULL);
	});
	return on;
}

@implementation AliothMetalWork

+ (id)allocWithZone:(NSZone *)zone
{
	void *bytes = NULL;

	if (self == [AliothMetalWork class] && alioth_work_pool_on()) {
		os_unfair_lock_lock(&alioth_work_lock);
		if (alioth_work_pooled != 0) {
			bytes = alioth_work_pool[--alioth_work_pooled];
		}
		os_unfair_lock_unlock(&alioth_work_lock);
	}
	if (bytes == NULL) {
		__atomic_fetch_add(&alioth_work_counts[1], 1, __ATOMIC_RELAXED);
		return [super allocWithZone:zone];
	}
	__atomic_fetch_add(&alioth_work_counts[0], 1, __ATOMIC_RELAXED);
	memset(bytes, 0, class_getInstanceSize(self));
	return objc_constructInstance(self, bytes);
}

/*
 * (the K40's) What a recorded work refers to, kept alive until the work goes: Metal retains whatever a command buffer
 * references until it completes, and applications rely on that -- a pipeline, a texture or a buffer made for one pass
 * and released before -commit. The work held raw pointers, and a commit read a freed pipeline (System Check's
 * metal.view.range, 2026-11-09: -[work->render vertexStreamMask] faulted in objc_msgSend; the test's pipeline, made in
 * an inner block, was released by ARC at its end). The counts bound the arrays, as the run does.
 */
- (void)aliothRetainReferences
{
	if (retainsReferences) {
		return;
	}
	retainsReferences = YES;
	[pipeline retain];
	[render retain];
	[depth retain];
	[depthStencilState retain];
	[indexBuffer retain];
	keptIndirect = [indirectBuffer retain];
	for (unsigned i = 0; i < colorCount && i < 8; i++) {
		[color[i] retain];
	}
	for (unsigned i = 0; i < vertexBufferCount && i < RW_MAX_BUFFERS; i++) {
		[vertexBuffers[i] retain];
	}
	for (unsigned i = 0; i < count && i < RW_MAX_BUFFERS; i++) {
		[buffers[i] retain];
	}
	for (unsigned i = 0; i < textureCount && i < RW_MAX_BUFFERS; i++) {
		[textures[i] retain];
	}
	for (unsigned i = 0; i < samplerCount && i < RW_MAX_BUFFERS; i++) {
		[samplers[i] retain];
	}
	for (unsigned i = 0; i < vertexTextureCount && i < RW_MAX_BUFFERS; i++) {
		[vertexTextures[i] retain];
	}
	for (unsigned i = 0; i < vertexSamplerCount && i < RW_MAX_BUFFERS; i++) {
		[vertexSamplers[i] retain];
	}
}

/* (11-19) The same objects, kept by the command buffer once each (struct alioth_keep says why); nothing to let go here. */
- (void)aliothKeepReferencesIn:(struct alioth_keep *)keep
{
	if (retainsReferences || keptByBuffer) {
		return;
	}
	keptByBuffer = YES;
	alioth_keep(keep, pipeline);
	alioth_keep(keep, render);
	alioth_keep(keep, depth);
	alioth_keep(keep, depthStencilState);
	alioth_keep(keep, indexBuffer);
	alioth_keep(keep, indirectBuffer);      /* (read at the run and cleared then: the buffer's keep outlives that) */
	for (unsigned i = 0; i < colorCount && i < 8; i++) {
		alioth_keep(keep, color[i]);
	}
	for (unsigned i = 0; i < vertexBufferCount && i < RW_MAX_BUFFERS; i++) {
		alioth_keep(keep, vertexBuffers[i]);
	}
	for (unsigned i = 0; i < count && i < RW_MAX_BUFFERS; i++) {
		alioth_keep(keep, buffers[i]);
	}
	for (unsigned i = 0; i < textureCount && i < RW_MAX_BUFFERS; i++) {
		alioth_keep(keep, textures[i]);
	}
	for (unsigned i = 0; i < samplerCount && i < RW_MAX_BUFFERS; i++) {
		alioth_keep(keep, samplers[i]);
	}
	for (unsigned i = 0; i < vertexTextureCount && i < RW_MAX_BUFFERS; i++) {
		alioth_keep(keep, vertexTextures[i]);
	}
	for (unsigned i = 0; i < vertexSamplerCount && i < RW_MAX_BUFFERS; i++) {
		alioth_keep(keep, vertexSamplers[i]);
	}
}

- (void)dealloc
{
	if (retainsReferences) {
		[pipeline release];
		[render release];
		[depth release];
		[depthStencilState release];
		[indexBuffer release];
		[keptIndirect release];
		for (unsigned i = 0; i < colorCount && i < 8; i++) {
			[color[i] release];
		}
		for (unsigned i = 0; i < vertexBufferCount && i < RW_MAX_BUFFERS; i++) {
			[vertexBuffers[i] release];
		}
		for (unsigned i = 0; i < count && i < RW_MAX_BUFFERS; i++) {
			[buffers[i] release];
		}
		for (unsigned i = 0; i < textureCount && i < RW_MAX_BUFFERS; i++) {
			[textures[i] release];
		}
		for (unsigned i = 0; i < samplerCount && i < RW_MAX_BUFFERS; i++) {
			[samplers[i] release];
		}
		for (unsigned i = 0; i < vertexTextureCount && i < RW_MAX_BUFFERS; i++) {
			[vertexTextures[i] release];
		}
		for (unsigned i = 0; i < vertexSamplerCount && i < RW_MAX_BUFFERS; i++) {
			[vertexSamplers[i] release];
		}
	}
	/* (the K40's, 11-16) back to the pool (+allocWithZone: says why), or freed as NSObject's -dealloc would */
	if (object_getClass(self) == [AliothMetalWork class] && alioth_work_pool_on()) {
		BOOL kept = NO;

		objc_destructInstance(self);
		os_unfair_lock_lock(&alioth_work_lock);
		if (alioth_work_pooled < sizeof(alioth_work_pool) / sizeof(alioth_work_pool[0])) {
			alioth_work_pool[alioth_work_pooled++] = self;
			kept = YES;
		}
		os_unfair_lock_unlock(&alioth_work_lock);
		if (!kept) {
			free(self);
		}
		return;
	}
	[super dealloc];
}

@end

/*
 * THE SLOT EVERY COMMAND BUFFER TAKES FROM THE QUEUE, AND WHY IT HAS TO BE GIVEN BACK.
 *
 * -[_MTLCommandBuffer initWithQueue:retainedReferences:synchronousDebugMode:] -- the
 * designated initialiser this driver's command buffer calls, because docs/metal.md 10.13
 * says to call the real one -- does this, at 0x181a1ea14 and on:
 *
 *     ldr  x8, [x19, _MTLCommandBuffer._queue]
 *     ldr  x0, [x8, _MTLCommandQueue._commandBufferSemaphore]
 *     mov  x1, #-1                       ; DISPATCH_TIME_FOREVER
 *     bl   dispatch_semaphore_wait
 *
 * and just before it sets _MTLCommandBuffer._needsCommandBufferSemaphoreSignal to 1. The
 * semaphore is made in -[_MTLCommandQueue initWithDevice:descriptor:] (0x181a1d1fc), which
 * reads maxCommandBufferCount off the descriptor (0x181a1d268) and refuses zero; the
 * default for MTLCommandQueueDescriptor is 64. Every ivar name above is the cache's own
 * (`ipsw dyld a2s`: OBJC_IVAR_$__MTLCommandQueue._commandBufferSemaphore,
 * OBJC_IVAR_$__MTLCommandBuffer._needsCommandBufferSemaphoreSignal), not a guess.
 *
 * So each command buffer takes one of 64 slots AND OWES A SIGNAL -- that ivar is Apple's
 * own name for the debt. In Apple's driver something on the completion path pays it. This
 * driver has no completion path at all: it overrides -commit and -waitUntilCompleted and
 * never calls -enqueueCommandBuffer:, -commitCommandBuffer:wake: or any of the rest, so
 * nothing in Metal will ever pay it for us. The 65th -commandBuffer then waits for ever.
 *
 * MEASURED, not reasoned: logs/114823-run.log. A test that made 64 command buffers (one
 * per shader of an 8x8 mosaic) blocked on the 65th inside -[MTLCommandQueue commandBuffer]
 * and stayed blocked for four minutes, with a heartbeat thread proving the process alive.
 * It is not a test bug: an application makes a command buffer per frame, so this driver
 * would hang anything that drew for a couple of seconds.
 *
 * The debt is paid at -commit, and that is a choice with a reason. Metal holds the slot
 * until the buffer completes; here -commit IS the completion -- the recorded work runs
 * inside it and -waitUntilCompleted only fences -- so holding it any longer would throttle
 * an application for a wait this driver does not have. A buffer that is never committed
 * pays at -dealloc instead, which is the case Apple's flag exists for.
 *
 * Both are done through the runtime by ivar NAME, and a name that is not there is said out
 * loud rather than worked around: on an iOS whose Metal keeps this differently, the right
 * answer is to find out, not to run with a queue that silently blocks at 64.
 */
static dispatch_semaphore_t
alioth_queue_semaphore(id queue)
{
	static Ivar ivar;
	static BOOL looked;

	if (!looked) {
		Class base = objc_getClass("_MTLCommandQueue");

		looked = YES;
		ivar = base != Nil ? class_getInstanceVariable(base, "_commandBufferSemaphore")
				   : NULL;
		if (ivar == NULL) {
			rw_print("_MTLCommandQueue has no "
			         "_commandBufferSemaphore in this Metal, so the slot every "
			         "command buffer takes cannot be given back and this queue "
			         "will block on its maxCommandBufferCount'th buffer\n");
		}
	}
	return ivar != NULL ? (dispatch_semaphore_t)object_getIvar(queue, ivar) : nil;
}

/* Where a queue's completion queue lives: Apple's own _MTLCommandQueue._completionQueue,
 * found by NAME for the same reason the semaphore above is -- the base class already has
 * the getter for it, and a second copy in this file would mean a queue built from a
 * descriptor that carried one reading back as nil. A Metal without the ivar is said out
 * loud once and falls back to this driver's own field. */
static Ivar
alioth_completion_ivar(void)
{
	static Ivar ivar;
	static BOOL looked;

	if (!looked) {
		Class base = objc_getClass("_MTLCommandQueue");

		looked = YES;
		ivar = base != Nil ? class_getInstanceVariable(base, "_completionQueue") : NULL;
		if (ivar == NULL) {
			rw_print("_MTLCommandQueue has no _completionQueue in this "
			         "Metal, so -setCompletionQueue: keeps the queue in this driver's "
			         "own field instead of the one Apple's getter reads\n");
		}
	}
	return ivar;
}

/* Apple's own "this buffer still owes a signal" flag, cleared when we pay, so that its
 * bookkeeping and ours cannot disagree about a debt that has been settled. */
static void
alioth_clear_semaphore_debt(id commandBuffer)
{
	static Ivar ivar;
	static BOOL looked;

	if (!looked) {
		Class base = objc_getClass("_MTLCommandBuffer");

		looked = YES;
		ivar = base != Nil ?
		    class_getInstanceVariable(base, "_needsCommandBufferSemaphoreSignal") : NULL;
	}
	if (ivar != NULL) {
		*(unsigned char *)((char *)commandBuffer + ivar_getOffset(ivar)) = 0;
	}
}

@implementation AliothMetalCommandQueue {
	AliothMetalDevice *_owner;
	NSUInteger _outstanding;        /* buffers of this queue that still hold a slot */
	NSUInteger _made, _returned;
	/* What <MTLCommandQueueSPI> keeps about a queue and this driver cannot act on: the
	 * two priorities are remembered so that a caller reading back what it set is not
	 * lied to, and -setCompletionQueue: explains the third below. */
	NSUInteger _gpuPriority, _backgroundGPUPriority;
	dispatch_queue_t _completionQueue;   /* only used when Apple's own ivar is missing */
	dispatch_queue_t _waitQueue;         /* (the K40's) where this queue's buffers wait for the GPU, in order */
	NSMutableArray *_order;              /* (the K40's) buffers enqueued and not yet run, in enqueue order */
	BOOL _draining;                      /* (the K40's) a thread is running them (-aliothCommitInOrder:) */
	dispatch_queue_t _runQueue;          /* (the K40's, 11-17) metal_run_thread=1: where they run instead */
	dispatch_queue_t _submissionQueue;   /* (12-06) -setSubmissionQueue:'s, kept and not submitted from */
}

- (instancetype)initWithAliothDevice:(AliothMetalDevice *)device descriptor:(id)descriptor
{
	/* The initialiser IOGPUMetalCommandQueue itself sends to super (0x1ec16dabc). The
	 * descriptor is not optional: the base validates it at its own line 137 and the first
	 * version of this passed nil and was killed by that assertion. */
	self = [super initWithDevice:device descriptor:descriptor];
	if (self == nil) {
		return nil;
	}
	_owner = device;
	/* Said at birth and once: this number is how many command buffers may exist at a
	 * time before -commandBuffer blocks, and until this driver returned the slot it was
	 * also how many this process could ever make. */
	rw_print("this queue takes %lu command buffers at a time "
	         "(maxCommandBufferCount), and each one waits on the queue's semaphore in "
	         "-[_MTLCommandBuffer initWithQueue:...]; this driver gives the slot back at "
	         "-commit%s\n", (unsigned long)[self maxCommandBufferCount],
	         alioth_queue_semaphore(self) != nil ? "" :
	         ", EXCEPT that the semaphore was not found and it cannot");
	return self;
}

- (id)device { return _owner; }

/* What the queue itself thinks, for a test that wants the number rather than the
 * inference: how many command buffers of this queue still hold one of those slots. */
- (NSUInteger)aliothOutstandingCommandBuffers { return _outstanding; }
- (NSUInteger)aliothCommandBuffersMade        { return _made; }

- (void)aliothTookSlot
{
	_outstanding++;
	_made++;
}

- (void)aliothReturnedSlot
{
	if (_outstanding > 0) {
		_outstanding--;
	}
	_returned++;
}

- (id)commandBuffer
{
	return [[[AliothMetalCommandBuffer alloc] initWithAliothQueue:self] autorelease];
}

- (id)commandBufferWithUnretainedReferences
{
	return [self commandBuffer];
}

- (void)insertDebugCaptureBoundary { }

/*
 * THE TWO METHODS THE SYSTEM NAMED, AND WHAT THEY REALLY ARE.
 *
 * With metal=1 and launchd running, backboardd and mediaserverd sent this queue
 * -setGPUPriority: 58 times and -setCompletionQueue: 30 times in a hundred seconds, and
 * every one of them killed the daemon that sent it (logs/130132-run.log). Neither is in any
 * public header: both are required members of <MTLCommandQueueSPI>, which is declared in
 * AGXMetalA11.bundle and therefore does not exist in any process on this phone -- so
 * objc_getProtocol cannot be asked what this class owes, and the list was read out of the
 * cache instead (tools/metal/protometh.py, tools/metal/owes.py).
 *
 * -setGPUPriority: (B24@0:8Q16 -- NSUInteger in, BOOL out) is NOT bookkeeping.
 * -[IOGPUMetalCommandQueue setGPUPriority:] (0x1ec174cb8) calls _validateGPUPriority
 * (0x1ec178f74) and then -_setGPUPriority:backgroundPriority: (0x1ec178eec), which packs
 * the foreground and background numbers into a three-word request and hands it to the
 * kernel's own command-queue object (_IOGPUCommandQueueSetPriorityAndBackground); only if
 * the kernel accepts does it write the two ivars that -getGPUPriority reads back. So the
 * number is read by the GPU's scheduler, and the ivar is just a cache of what the scheduler
 * agreed to. The validation is worth copying exactly: anything above 5 is refused and 3 is
 * refused for a foreground queue -- "priority (%d) is not valid for foreground" is the
 * cache's own string -- and it only REPORTS, it does not stop the call, which is why
 * Apple's BOOL is the kernel's answer and not the validator's.
 *
 * This driver has one ring and one priority. Every command buffer goes to the kernel's
 * single msm ring in the order it was committed, and there is no second queue to be ahead
 * of; so there is nothing here to tell, and the honest answer is to remember the number,
 * report it back, and say once that it changes nothing.
 */
- (BOOL)setGPUPriority:(NSUInteger)priority
{
	if (priority > 5 || priority == 3) {
		RW_ONCE("GPU priority %lu is outside what Apple's own "
			"_validateGPUPriority allows (0..5, and 3 is the background-only "
			"one); it is remembered as asked, like Apple's own path, which "
			"reports such a value and carries on\n", (unsigned long)priority);
	}
	RW_ONCE("a GPU priority of %lu was asked for; this driver has one ring "
		"and one priority, so the number is remembered and reported back but nothing "
		"schedules by it\n", (unsigned long)priority);
	_gpuPriority = priority;
	return YES;
}

/* The offset is a place WITHIN a priority band (Apple's second argument is an unsigned
 * short, S24 in the encoding). With one ring there is no band to be placed in. */
- (BOOL)setGPUPriority:(NSUInteger)priority offset:(unsigned short)offset
{
	if (offset != 0) {
		RW_ONCE("a GPU priority offset of %u is ignored: this driver has "
			"one ring, so a place inside a priority band means nothing here\n",
			(unsigned)offset);
	}
	return [self setGPUPriority:priority];
}

/* The background priority is the one a queue gets while its process is not frontmost. Same
 * answer, kept separately so that the two reads do not lie about each other. */
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority
{
	RW_ONCE("a background GPU priority of %lu was asked for; remembered, "
		"not honoured, for the same reason as the foreground one\n",
		(unsigned long)priority);
	_backgroundGPUPriority = priority;
	return YES;
}

- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority offset:(unsigned short)offset
{
	(void)offset;
	return [self setBackgroundGPUPriority:priority];
}

- (NSUInteger)getGPUPriority           { return _gpuPriority; }
- (NSUInteger)getBackgroundGPUPriority { return _backgroundGPUPriority; }

/*
 * -setCompletionQueue: (v24@0:8@16) names the dispatch queue on which this command queue
 * delivers what finishes. -[IOGPUMetalCommandQueue setCompletionQueue:] (0x1ec178e88)
 * releases the queue it held, retains the new one into _MTLCommandQueue._completionQueue --
 * the ivar the base class already has a getter for -- and re-targets the queue's own
 * dispatch source at it (0x1ec1765e8), so that every command buffer's completion handler
 * runs there instead of on whichever thread the kernel's notification arrived on. That is
 * exactly why backboardd sets one: a completion handler that runs on a daemon's render
 * thread is a completion handler that can stall a frame.
 *
 * So this one is SERVED, not declined: the queue is kept, and -[AliothMetalCommandBuffer
 * commit] delivers the scheduled and completed handlers on it (see the note there -- before
 * this they ran inline, at the moment they were added, which is before the work they are
 * about). It is kept in Apple's ivar rather than in one of ours so that a queue built from
 * a descriptor that already carried a completion queue (there is a
 * -[MTLCommandQueueDescriptorInternal setCompletionQueue:]) reads back as what it is; the
 * retain is balanced by -[_MTLCommandQueue dealloc], the ivar's owner.
 */
- (void)setCompletionQueue:(dispatch_queue_t)queue
{
	Ivar ivar = alioth_completion_ivar();
	dispatch_queue_t held = ivar != NULL ?
	    (dispatch_queue_t)object_getIvar(self, ivar) : _completionQueue;

	if (held == queue) {
		return;
	}
	[queue retain];
	[held release];
	if (ivar != NULL) {
		object_setIvar(self, ivar, queue);
	} else {
		_completionQueue = queue;
	}
}

/* What this driver reads when it has something to deliver. Not an override of -completionQueue
 * (the base class's getter reads the same ivar): this is here for the Metal where that ivar
 * is not, so that one missing ivar does not quietly send every handler to the wrong thread. */
- (dispatch_queue_t)aliothCompletionQueue
{
	Ivar ivar = alioth_completion_ivar();

	return ivar != NULL ? (dispatch_queue_t)object_getIvar(self, ivar) : _completionQueue;
}

/*
 * (2026-12-06, R-9 G2) -setSubmissionQueue: is the third queue CoreAnimation's new_metal_context hands a
 * command queue (com.apple.coreanimation.mtl_submission), after the priorities and -setCompletionQueue:. Apple's base
 * (-[_MTLCommandQueue setSubmissionQueue:], 0x181a42bfc) is not bookkeeping either: it cancels the queue's
 * _commandQueueEventSource, puts the given queue in place of _commandQueueDispatch and makes a new event source on it
 * whose handler runs -_submitAvailableCommandBuffers -- the submission machinery of Apple's -commit, which no buffer of
 * this driver goes through (they run on -aliothRunQueue, in enqueue order: -aliothCommitInOrder:). So the queue is kept,
 * said once, and nothing is submitted from it; Apple's ivars stay as -initWithDevice:descriptor: made them. No getter:
 * _MTLCommandQueue has none, and QuartzCore sends none.
 */
- (void)setSubmissionQueue:(dispatch_queue_t)queue
{
	@synchronized (self) {
		if (queue != _submissionQueue) {
			[queue retain];
			[_submissionQueue release];
			_submissionQueue = queue;
		}
	}
	RW_ONCE("a submission queue was named for a command queue; kept, not used: this driver's command buffers run "
		"on its own serial queue, in enqueue order\n");
}

/*
 * (2026-12-06, R-9 G1) -[_MTLCommandQueue submitCommandBuffer:] (0x181a35664) dispatch_syncs onto _commandQueueDispatch
 * and submits what Apple's -commitCommandBuffer:wake: left in _pendingQueue, which for this driver's buffers is nothing.
 * Its two senders in Metal, -[_MTLCommandBuffer commitAndWaitUntilSubmitted] and its ...WithDeadline:, are answered by
 * AliothMetalCommandBuffer now; anything else that sends it gets this driver's meaning: the buffer's run waited for, and
 * YES when it was committed (an uncommitted buffer is not submitted, and waiting for it would be for ever).
 */
- (BOOL)submitCommandBuffer:(id)buffer
{
	if (![buffer isKindOfClass:[AliothMetalCommandBuffer class]]) {
		RW_ONCE("-submitCommandBuffer: with a command buffer that is not this driver's (%s): NO\n",
			buffer != nil ? class_getName(object_getClass(buffer)) : "nil");
		return NO;
	}
	if (![(AliothMetalCommandBuffer *)buffer aliothCommitted]) {
		return NO;
	}
	[buffer waitUntilScheduled];
	return YES;
}

/* (the K40's) One serial queue per command queue, made when first wanted: its buffers' GPU waits and completed
 * handlers run there one after another, which is Metal's promise -- a queue's buffers complete in commit order. */
- (dispatch_queue_t)aliothWaitQueue
{
	@synchronized (self) {
		if (_waitQueue == nil) {
			_waitQueue = dispatch_queue_create("aliothmetal.completion", DISPATCH_QUEUE_SERIAL);
		}
		return _waitQueue;
	}
}

/*
 * (the K40's) THE ORDER A QUEUE'S BUFFERS RUN IN: enqueue order, which is Metal's. A buffer takes its place at
 * -enqueue -- or at -commit, which enqueues one that was not -- and runs once it is committed and every buffer before
 * it has run: on the thread that commits the first of them, which then runs the committed ones behind it as well.
 * Until 11-10 each buffer ran at its own -commit. Flutter's Impeller enqueues a frame's buffer on its raster thread,
 * encodes and commits it on a worker, and presents from a "present waiter" buffer made after it -- which ran first
 * here, so every frame of a moving picture was handed to the window server before its drawing had been submitted,
 * and the screen showed black until the picture stood still (Flutter Check, 2026-11-10).
 *
 * A buffer enqueued and never committed holds back the ones after it for good, as in Metal. A handler run by this
 * loop that waits for a later buffer of the same queue to be scheduled would wait for itself.
 */
- (void)aliothEnqueue:(AliothMetalCommandBuffer *)buffer
{
	@synchronized (self) {
		if (_order == nil) {
			_order = [[NSMutableArray alloc] init];
		}
		if ([_order indexOfObjectIdenticalTo:buffer] == NSNotFound) {
			[_order addObject:buffer];
		}
	}
}

/*
 * (the K40's, 11-17) A committed buffer runs on a serial queue of the command queue's own, not on the thread that
 * committed it (boot-arg metal_run_thread=0: on that thread, as until 11-17). Running it -- the recorded draws into the compiler library, the
 * tiles' commands at the flush, the kernel's submit -- was 33% of Flutter's raster thread (psample, round b34), time in
 * which it could have been encoding its next frame; Metal's -commit promises nothing synchronous. The waits already
 * handle a buffer committed and not yet run (-waitUntilScheduled, -waitUntilCompleted wait for _ranGroup), as they had
 * to for one held back behind an earlier, uncommitted buffer.
 */
static BOOL
alioth_run_thread(void)
{
	static dispatch_once_t once;
	static BOOL on = YES;

	/* (11-17: the default since rounds b38/b39 -- Flutter's frame test 111-113 a second against 92-104, its slowest frame
	 * 95-126 ms against 152-187, metal.engine.screen 65.7 against 59.4, screen2 50.3 against 40.6; Metal tab 84 pass,
	 * GPU tab 83/83, Effects tab 17 scenarios at 121.4 a second, Map's Metal self-test drawn. metal_run_thread=0: each
	 * buffer runs on the thread that commits it, as before) */
	dispatch_once(&once, ^{
		char args[1024] = "";
		size_t len = sizeof(args) - 1;

		if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0 && strstr(args, "metal_run_thread=0") != NULL) {
			on = NO;
			rw_print("metal_run_thread=0: command buffers run on the thread that commits them\n");
		}
	});
	return on;
}

- (dispatch_queue_t)aliothRunQueue
{
	@synchronized (self) {
		if (_runQueue == nil) {
			dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
			    QOS_CLASS_USER_INTERACTIVE, 0);

			_runQueue = dispatch_queue_create("aliothmetal.run", attr);
		}
		return _runQueue;
	}
}

- (void)aliothCommitInOrder:(AliothMetalCommandBuffer *)buffer
{
	if (alioth_run_thread()) {
		[self aliothEnqueue:buffer];
		/* (the block keeps this queue, and the buffer is in _order, which keeps it, until it has run) */
		dispatch_async([self aliothRunQueue], ^{
			[self aliothDrainInOrder];
		});
		return;
	}
	[self aliothEnqueue:buffer];
	[self aliothDrainInOrder];
}

/* the queue's committed buffers, run in enqueue order, by whichever thread got here first (-aliothCommitInOrder:) */
- (void)aliothDrainInOrder
{
	@synchronized (self) {
		if (_draining) {
			return;         /* (the thread running this queue's buffers comes to it in its turn) */
		}
		_draining = YES;
	}
	for (;;) {
		AliothMetalCommandBuffer *next;

		@synchronized (self) {
			if ([_order count] == 0 || ![[_order objectAtIndex:0] aliothCommitted]) {
				_draining = NO;
				return;
			}
			next = [[_order objectAtIndex:0] retain];
			[_order removeObjectAtIndex:0];
		}
		[next aliothRun];
		[next release];
	}
}

- (void)dealloc
{
	/* Only the copy this driver keeps itself: the one in Apple's ivar belongs to
	 * -[_MTLCommandQueue dealloc], and releasing it twice would be worse than leaking
	 * one dispatch queue in the Metal where that dealloc does not. */
	[_completionQueue release];
	[_submissionQueue release];
	if (_waitQueue != nil) {
		dispatch_release(_waitQueue);
	}
	if (_runQueue != nil) {
		dispatch_release(_runQueue);
	}
	[_order release];
	[super dealloc];
}

@end

/*
 * MTLCommandBufferStatus, AND WHAT A LOG FROM BEFORE THIS CHANGE SAYS.
 *
 * These are Metal's own numbers (MTLCommandBuffer.h): NotEnqueued 0, Enqueued 1, Committed 2,
 * Scheduled 3, Completed 4, Error 5. -[MTLCommandBuffer status] is how real code decides that a
 * buffer is done, so they are not cosmetic.
 *
 * Until 2026-10-21 this file answered 3 for committed, 4 for scheduled and 6 for completed -- and
 * 6 is not a status at all. Under those numbers an application comparing with
 * MTLCommandBufferStatusCompleted (4) saw completion the moment -commit returned, BEFORE the GPU
 * fence of -waitUntilCompleted was paid, and after the fence it saw a number Metal does not
 * define. Error was 5 by coincidence and has not moved.
 *
 * Every boot log under logs/ was written by the old numbering and none of them is going to be
 * regenerated, so those numbers have to be DATED rather than reinterpreted. That is what the
 * banner in -initWithAliothQueue: below is for: it names the numbering of the log that carries
 * it, and it is printed out of these constants, so the line cannot drift from what -status
 * answers. A log without that line is older than this change, and in it "status 6" is this
 * completion, "status 4" is a buffer that was only submitted, and 2 and 3 do not occur at all.
 * That is the rule tools/air/metalcheck.py reads a log by, and the measurement that makes it
 * safe: over all 141 logs in logs/ the only statuses the test ever printed are 5 (128 times) and
 * 6 (990 times) -- never 4.
 *
 * One file more keys on the old numbers and is NOT part of this change: userland/src/
 * metal_drv_test.m compares [cmd status] with the literal 6 in five places (its lines 1200, 1526,
 * 2041, 2293, 2795) and prints the literal "status 6" in a sixth (2308). Until those move, a boot
 * with this driver has the test calling every completed buffer a failure: the sweep prints
 * "drvtest: drawall <name> status 4" with nothing after it and reads back no pixel, and the single
 * draw returns before its own readback. metalcheck.py names that shape when it sees it.
 */
enum {
	RW_CB_NOT_ENQUEUED = 0,
	RW_CB_ENQUEUED     = 1,
	RW_CB_COMMITTED    = 2,
	RW_CB_SCHEDULED    = 3,
	RW_CB_COMPLETED    = 4,
	RW_CB_ERROR        = 5,
};

/*
 * (2026-12-06, R-9 S0) ca_metal=1, this device in backboardd's compositor (the end of this file). Armed once the device is
 * registered there, and only there: then -commit counts command buffers, which is how the strike file learns that the
 * compositor works, and -commitAndWaitUntilSubmitted bounds its wait, which turns a hang into a strike.
 */
#define CA_METAL_STRIKES        "/private/var/tmp/ca_metal.strikes"
#define CA_METAL_STRIKE_LIMIT   2       /* at this many, not registered: OpenGL ES */
#define CA_METAL_ALIVE_S        30      /* the strikes are cleared after this long alive ... */
#define CA_METAL_ALIVE_BUFFERS  300     /* ... and this many command buffers committed */
#define CA_METAL_HANG_S         10      /* a compositor's buffer not run after this long: abort, a strike */
static BOOL alioth_ca_metal_armed;
static uint64_t alioth_ca_metal_buffers;
static void alioth_ca_metal_hung(void) __attribute__((noreturn));

@implementation AliothMetalCommandBuffer {
	AliothMetalCommandQueue *_queue;
	NSMutableArray *_work;
	NSError *_error;
	NSUInteger _status;
	BOOL _owesSlot;                 /* this buffer holds one of the queue's slots */
	NSMutableArray *_scheduled, *_completed;   /* handler blocks, copied to the heap */
	NSUInteger _protectionOptions;  /* what the window server asked for; see -setProtectionOptions: */
	dispatch_group_t _done;         /* (the K40's) left when the GPU wait off this thread is over */
	uint64_t _created;              /* (the K40's) mach time it was made, for metal_stats=1 */
	NSMutableArray *_signals;       /* (the K40's) its events' signals, set once the GPU has finished it */
	/* (the K40's) mach times: -commit began and its work was flushed (kernelStart/EndTime); the GPU took it -- after
	 * the flush and the queue's buffer before, its one ring being in order -- and was seen done (GPUStart/EndTime) */
	uint64_t _kernelStart, _kernelEnd, _gpuStart, _gpuEnd;
	/* (the K40's) -commit was called; it has run (-aliothRun: its work submitted, scheduled handlers delivered);
	 * _ranGroup is left once when it has, for -waitUntilScheduled (the queue's enqueue order decides when) */
	BOOL _committed, _ran;
	dispatch_group_t _ranGroup;
	/* (the K40's, 11-16) -setBytes:'s upload area: the buffer being filled, how far, its size, and every one made */
	id _upload;
	NSUInteger _uploadUsed, _uploadSize;
	NSMutableArray *_uploads;
	char *_uploadBase;              /* (11-16) _upload's contents, and the lock the area is filled under */
	os_unfair_lock _uploadLock;
	/* (the K40's, 11-16) render passes made on it; the visibility step whose query runs now (-aliothQueryStep:) */
	unsigned _passes;
	AliothMetalQuery *_activeQuery;
	struct alioth_keep _keep;       /* (11-19) what its works refer to, kept once each until it goes */
}

- (unsigned)aliothNextPass
{
	return ++_passes;
}

/* (the K40's, 11-16) a visibility step at -commit: the query before it in the pass ends, its own begins */
- (void)aliothQueryStep:(AliothMetalQuery *)step
{
	char why[256] = "";
	struct rwa_device *device = [[_queue device] mesaDevice];

	if (_activeQuery != nil) {
		if (mesa.query_end(_activeQuery->query, why, sizeof(why)) != 0) {
			RW_ONCE("a visibility query did not end: %s\n", why);
		}
		_activeQuery = nil;
	}
	if (step == nil || step->mode == 0 || step->buffer == nil) {
		return;
	}
	if (device == NULL || mesa.query_begin == NULL || mesa.query_end == NULL || mesa.query_result == NULL) {
		RW_ONCE("visibility results asked for, and this compiler library has no occlusion queries\n");
		return;
	}
	step->query = mesa.query_begin(device, step->mode == 1, why, sizeof(why));
	if (step->query == NULL) {
		RW_ONCE("a visibility query did not begin: %s\n", why);
		return;
	}
	_activeQuery = step;
}

/*
 * (the K40's, 11-16) The visibility results, once the GPU has finished the buffer (`write` NO: a failed buffer's, let
 * go of unwritten): each pass's queries at each offset summed and written there, the passes in order.
 */
- (void)aliothQueriesBack:(BOOL)write
{
	struct { unsigned pass; id buffer; NSUInteger offset; uint64_t sum; BOOL boolean; } got[64];
	unsigned count = 0;
	char why[256] = "";

	for (id item in _work) {
		if (![item isKindOfClass:[AliothMetalQuery class]] || ((AliothMetalQuery *)item)->query == NULL) {
			continue;
		}
		AliothMetalQuery *q = item;
		uint64_t r = 0;
		int rc = write ? mesa.query_result(q->query, 1, &r, why, sizeof(why)) : -1;

		if (write && rc != 0) {
			RW_ONCE("a visibility result could not be read: %s\n", why);
		}
		mesa.query_destroy(q->query);
		q->query = NULL;
		if (rc != 0) {
			continue;
		}
		unsigned i;

		for (i = 0; i < count && !(got[i].pass == q->pass && got[i].buffer == q->buffer && got[i].offset == q->offset); i++) {
		}
		if (i == count) {
			if (count == sizeof(got) / sizeof(got[0])) {
				RW_ONCE("more than 64 visibility results in one command buffer: the rest are not written\n");
				continue;
			}
			got[count++] = (typeof(got[0])) { .pass = q->pass, .buffer = q->buffer, .offset = q->offset };
		}
		got[i].sum += r;
		got[i].boolean = q->mode == 1;
	}
	for (unsigned i = 0; i < count; i++) {
		char *base = [got[i].buffer respondsToSelector:@selector(contents)] ? (char *)[got[i].buffer contents] : NULL;

		if (base == NULL || got[i].offset % 8 != 0 || got[i].offset + 8 > [got[i].buffer length]) {
			RW_ONCE("a visibility result at offset %lu does not fit its buffer (or the buffer has no contents here)\n",
			    (unsigned long)got[i].offset);
			continue;
		}
		*(uint64_t *)(base + got[i].offset) = got[i].boolean ? (got[i].sum != 0) : got[i].sum;
	}
}

/*
 * (the K40's, 11-16) -setBytes: / -setVertexBytes: / -setFragmentBytes: made a buffer of their own at every call -- an
 * allocation of GPU memory and its mapping into the GPU's space each time, for what is usually a few dozen bytes of
 * uniforms per draw. Now the bytes go into an area this command buffer keeps (64 KB first, twice the size each time
 * it fills) at a 256-byte boundary -- the GPU can fetch a constant or storage binding from there -- and the encoder
 * binds that buffer at that offset. The area lives as long as the command buffer, which outlives its work.
 */
- (id)aliothUpload:(const void *)bytes length:(NSUInteger)length offset:(NSUInteger *)offset
{
	/* (11-16) an unfair lock, not @synchronized: one is taken at every -setBytes:, and @synchronized looks its lock up
	 * in a table each time (id2data -- Flutter's own @synchronized was 14% of its raster thread, round b10) */
	id upload;

	os_unfair_lock_lock(&_uploadLock);
	NSUInteger at = (_uploadUsed + 255) & ~(NSUInteger)255;

	if (_upload == nil || at + length > _uploadSize) {
		NSUInteger size = _uploadSize != 0 ? _uploadSize * 2 : 65536;

		while (size < length) {
			size *= 2;
		}
		id made = [[self device] newBufferWithLength:size options:0];

		if (made == nil || [made contents] == NULL) {
			[made release];
			os_unfair_lock_unlock(&_uploadLock);
			return nil;
		}
		if (_uploads == nil) {
			_uploads = [[NSMutableArray alloc] init];
		}
		[_uploads addObject:made];
		[made release];
		_upload = made;
		_uploadBase = (char *)[made contents];
		_uploadSize = size;
		at = 0;
	}
	if (bytes != NULL && length != 0) {
		memcpy(_uploadBase + at, bytes, length);
	}
	_uploadUsed = at + length;
	*offset = at;
	upload = _upload;
	os_unfair_lock_unlock(&_uploadLock);
	return upload;
}

/*
 * The window server sends this to every command buffer it makes, and until it was answered the
 * boot of 22 October 01:51 ended it 78 times with
 *
 *   NSInvalidArgumentException: -[AliothMetalCommandBuffer setProtectionOptions:]:
 *   unrecognized selector sent to instance
 *
 * -- an uncaught Objective-C exception out of CA::WindowServer::IOMFBServer::thread_body, which
 * is terminate() and not a refusal we could read.
 *
 * It was missed by owes.py for a reason worth keeping: that tool counts what the PROTOCOLS
 * require, and this pair is declared on a CLASS -- IOGPUMetalCommandBuffer, whose own
 * _protectionOptions ivar it is. Our command buffer descends from _MTLCommandBuffer and not
 * from IOGPU's, so nothing in the chain answers it and nothing in the protocol lists says it is
 * missing. Every selector Apple's own counterpart class declares is a selector a caller may
 * send, and the protocols are only part of that list.
 *
 * The value is kept and not honoured. Protected content means memory the GPU can read and the
 * processor cannot, which this port has nothing to provide: a buffer of ours is ordinary memory
 * on both sides. So a non-zero request says so once rather than being refused -- the window
 * server asks for it on buffers that carry no protected content at all, and refusing would stop
 * a composite that is in no danger.
 */
- (void)setProtectionOptions:(NSUInteger)options
{
	if (options != 0 && _protectionOptions != options) {
		RW_ONCE("a command buffer was asked for protection options %lu, and this "
			"driver has no protected memory to give: the request is kept and not honoured, "
			"because nothing it would protect is protected here either\n",
			(unsigned long)options);
	}
	_protectionOptions = options;
}

- (NSUInteger)protectionOptions
{
	return _protectionOptions;
}

- (instancetype)initWithAliothQueue:(AliothMetalCommandQueue *)queue
{
	/* what IOGPUMetalCommandBuffer sends to super, retained references and no debug mode.
	 * THIS CALL BLOCKS when the queue's semaphore is empty -- see the long note above
	 * AliothMetalCommandQueue -- so by the time it returns, a slot is held and owed. */
	self = [super initWithQueue:queue retainedReferences:YES synchronousDebugMode:NO];
	if (self == nil) {
		return nil;
	}
	_queue = [queue retain];
	_work = [[NSMutableArray alloc] init];
	/* The numbering this log is written in, said once per process and printed out of the
	 * constants that answer -status: a log that does NOT carry this line was written before
	 * the numbers became Metal's, and says committed 3, scheduled 4, completed 6 (see the
	 * note above this class). */
	RW_ONCE("MTLCommandBufferStatus: committed %u, scheduled %u, completed %u, "
		"error %u -- Metal's own numbers; a log without this line was written by the old "
		"ones (committed 3, scheduled 4, completed 6)\n",
		(unsigned)RW_CB_COMMITTED, (unsigned)RW_CB_SCHEDULED,
		(unsigned)RW_CB_COMPLETED, (unsigned)RW_CB_ERROR);
	_status = RW_CB_ENQUEUED;   /* nothing is pending yet */
	_owesSlot = YES;
	[queue aliothTookSlot];
	_created = mach_absolute_time();
	_ranGroup = dispatch_group_create();
	dispatch_group_enter(_ranGroup);
	return self;
}

/*
 * Give the queue's slot back, exactly once. Called at the end of -commit, where this
 * driver's work is already done, and at -dealloc for a buffer that was never committed --
 * which is the case Apple's _needsCommandBufferSemaphoreSignal exists for and the one that
 * would otherwise lose a slot for the life of the process.
 */
- (void)aliothReturnSlot
{
	dispatch_semaphore_t semaphore;

	if (!_owesSlot) {
		return;
	}
	_owesSlot = NO;
	alioth_clear_semaphore_debt(self);
	[_queue aliothReturnedSlot];
	semaphore = alioth_queue_semaphore(_queue);
	if (semaphore != nil) {
		dispatch_semaphore_signal(semaphore);
	}
}

- (void)dealloc
{
	[self aliothReturnSlot];
	[_work release];
	alioth_keep_release(&_keep);    /* (11-19: after the works, which no longer let go of these themselves) */
	[_error release];
	[_scheduled release];
	[_completed release];
	[_signals release];
	[_uploads release];
	[_queue release];
	if (_done != nil) {
		dispatch_release(_done);
	}
	if (_ranGroup != nil) {
		if (!_ran) {
			dispatch_group_leave(_ranGroup);        /* (never committed: libdispatch wants a group even) */
		}
		dispatch_release(_ranGroup);
	}
	[super dealloc];
}

- (BOOL)aliothCommitted { return _committed; }

- (id)device       { return [_queue device]; }
- (id)commandQueue { return _queue; }
- (NSUInteger)status { return _status; }
- (NSError *)error { return _error; }
- (BOOL)retainedReferences { return YES; }

- (id)computeCommandEncoder
{
	return [[[AliothMetalComputeEncoder alloc] initWithAliothCommandBuffer:self]
		   autorelease];
}

- (id)renderCommandEncoderWithDescriptor:(id)descriptor
{
	if (descriptor == nil) {
		rw_print("a render pass needs a descriptor\n");
		return nil;
	}
	return [[[AliothMetalRenderEncoder alloc] initWithAliothCommandBuffer:self
								    descriptor:descriptor]
		   autorelease];
}

/* (the K40's) one pass, several sub-encoders: AliothMetalParallelRenderEncoder (it answered nil) */
- (id)parallelRenderCommandEncoderWithDescriptor:(id)descriptor
{
	if (descriptor == nil) {
		rw_print("a parallel render pass needs a descriptor\n");
		return nil;
	}
	return [[[AliothMetalParallelRenderEncoder alloc] initWithAliothCommandBuffer:self descriptor:descriptor]
		   autorelease];
}

/* The rest of what MTLCommandBuffer requires of a driver. Each declines rather than being
 * absent, for the reason the device's own 44 were answered: a missing selector aborts the
 * caller, and these are the four that were still missing. */
- (id)blitCommandEncoder
{
	return [[[AliothMetalBlitEncoder alloc] initWithAliothCommandBuffer:self] autorelease];
}

- (id)blitCommandEncoderWithDescriptor:(id)descriptor
{
	(void)descriptor;       /* (its sample buffer attachments: no counters here) */
	return [self blitCommandEncoder];
}

- (id)resourceStateCommandEncoder { return nil; }
- (id)accelerationStructureCommandEncoder { return nil; }
/* (the K40's) an event's signal or wait, in the command buffer's order (see AliothMetalFence) */
- (void)recordEvent:(id)event value:(uint64_t)value wait:(BOOL)wait
{
	if (![event isKindOfClass:[AliothMetalEvent class]]) {
		RW_ONCE("a command buffer was given an event this driver did not make; it is not signalled or waited for\n");
		return;
	}
	AliothMetalSignal *s = [[AliothMetalSignal alloc] init];

	s->event = [event retain];
	s->value = value;
	s->wait = wait;
	[_work addObject:s];
	[s release];
}

- (void)encodeSignalEvent:(id)event value:(uint64_t)value  { [self recordEvent:event value:value wait:NO]; }
- (void)encodeWaitForEvent:(id)event value:(uint64_t)value { [self recordEvent:event value:value wait:YES]; }

- (id)computeCommandEncoderWithDispatchType:(NSUInteger)type
{
	(void)type;   /* serial and concurrent dispatch are the same here: one queue, in order */
	return [self computeCommandEncoder];
}

- (void)recordWork:(AliothMetalWork *)work
{
	/* (the K40's: what it refers to lives until it has run, as in Metal; 11-19: kept by this buffer, once each) */
	[work aliothKeepReferencesIn:&_keep];
	[_work addObject:work];
}

- (void)recordBlit:(id)blit
{
	[_work addObject:blit];
}

/* the bytes of one texel of the formats the blit path copies between textures; 0: not one of them */
static NSUInteger
alioth_texel_bytes(NSUInteger format)
{
	switch (format) {
	case MTLPixelFormatA8Unorm: case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Unorm_sRGB:
	case MTLPixelFormatR8Snorm: case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint:
	case MTLPixelFormatStencil8:
		return 1;
	case MTLPixelFormatRG8Unorm: case MTLPixelFormatRG8Unorm_sRGB: case MTLPixelFormatRG8Snorm:
	case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Float: case MTLPixelFormatR16Uint: case MTLPixelFormatR16Sint:
	case MTLPixelFormatB5G6R5Unorm: case MTLPixelFormatA1BGR5Unorm: case MTLPixelFormatABGR4Unorm:
	case MTLPixelFormatBGR5A1Unorm: case MTLPixelFormatDepth16Unorm:
		return 2;
	case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatRGBA8Snorm:
	case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGBA8Sint: case MTLPixelFormatBGRA8Unorm:
	case MTLPixelFormatBGRA8Unorm_sRGB: case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatBGR10A2Unorm:
	case MTLPixelFormatRG11B10Float: case MTLPixelFormatRGB9E5Float: case MTLPixelFormatR32Float:
	case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint: case MTLPixelFormatRG16Float: case MTLPixelFormatRG16Unorm:
	case MTLPixelFormatRG16Uint: case MTLPixelFormatRG16Sint: case MTLPixelFormatDepth32Float:
		return 4;
	case MTLPixelFormatRGBA16Float: case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRGBA16Uint:
	case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRG32Float: case MTLPixelFormatRG32Uint:
	case MTLPixelFormatRG32Sint:
		return 8;
	case MTLPixelFormatRGBA32Float: case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint:
		return 16;
	default:
		return 0;
	}
}

/* a texture's region through the processor, slice by slice of a 3D region: what texture_read/write take is 2D */
static void
alioth_texture_out(id texture, void *bytes, NSUInteger stride, NSUInteger image, MTLOrigin origin, MTLSize size,
    NSUInteger level, NSUInteger slice)
{
	for (NSUInteger z = 0; z < MAX(size.depth, 1); z++) {
		[texture getBytes:(char *)bytes + z * image bytesPerRow:stride bytesPerImage:image
		       fromRegion:MTLRegionMake3D(origin.x, origin.y, origin.z + z, size.width, size.height, 1)
		      mipmapLevel:level slice:slice];
	}
}

static void
alioth_texture_in(id texture, const void *bytes, NSUInteger stride, NSUInteger image, MTLOrigin origin, MTLSize size,
    NSUInteger level, NSUInteger slice)
{
	for (NSUInteger z = 0; z < MAX(size.depth, 1); z++) {
		[texture replaceRegion:MTLRegionMake3D(origin.x, origin.y, origin.z + z, size.width, size.height, 1)
			   mipmapLevel:level slice:slice withBytes:(const char *)bytes + z * image bytesPerRow:stride
			 bytesPerImage:image];
	}
}

/* the next level of a mipmap chain from the one above it, a 2x2 box of each channel byte (8-bit formats only) */
static void
alioth_half_texels(const uint8_t *above, NSUInteger aw, NSUInteger ah, uint8_t *below, NSUInteger bw, NSUInteger bh,
    NSUInteger bpp)
{
	for (NSUInteger y = 0; y < bh; y++) {
		for (NSUInteger x = 0; x < bw; x++) {
			NSUInteger x0 = MIN(2 * x, aw - 1), x1 = MIN(2 * x + 1, aw - 1);
			NSUInteger y0 = MIN(2 * y, ah - 1), y1 = MIN(2 * y + 1, ah - 1);

			for (NSUInteger c = 0; c < bpp; c++) {
				unsigned sum = above[(y0 * aw + x0) * bpp + c] + above[(y0 * aw + x1) * bpp + c] +
				    above[(y1 * aw + x0) * bpp + c] + above[(y1 * aw + x1) * bpp + c];

				below[(y * bw + x) * bpp + c] = (uint8_t)((sum + 2) / 4);
			}
		}
	}
}

/* One blit record, by the processor (see AliothMetalBlit). NO and the reason when it cannot be done. */
- (BOOL)runBlit:(AliothMetalBlit *)b why:(char *)why size:(size_t)size
{
	struct rwa_device *device = [[_queue device] mesaDevice];

	/*
	 * (the K40's) A buffer copy or fill between buffers of the library's: done by the GPU in the work's own order
	 * (rwa_buffer_copy, rwa_buffer_fill), so nothing waits for what came before it. VectorKit's command buffers
	 * carry six or seven blits each and every one of them waited (metal_stats=1: 1242 in 2.1 s, logs/101521).
	 */
	if (b->kind == ALIOTH_BLIT_BUFFER_TO_BUFFER && mesa.buffer_copy != NULL) {
		struct rwa_buffer *src = [b->source respondsToSelector:@selector(mesaBuffer)] ? [b->source mesaBuffer] : NULL;
		struct rwa_buffer *dst = [b->destination respondsToSelector:@selector(mesaBuffer)] ?
		    [b->destination mesaBuffer] : NULL;

		if (src != NULL && dst != NULL) {
			alioth_stat(ST_BLIT_GPU, mach_absolute_time());
			if (mesa.buffer_copy(dst, b->destinationOffset, src, b->sourceOffset, b->length, why, size) != 0) {
				[self failWith:why];
				return NO;
			}
			return YES;
		}
	}
	if (b->kind == ALIOTH_BLIT_FILL && mesa.buffer_fill != NULL) {
		struct rwa_buffer *dst = [b->destination respondsToSelector:@selector(mesaBuffer)] ?
		    [b->destination mesaBuffer] : NULL;

		if (dst != NULL) {
			alioth_stat(ST_BLIT_GPU, mach_absolute_time());
			if (mesa.buffer_fill(dst, b->destinationOffset, b->length, (unsigned char)b->value, why, size) != 0) {
				[self failWith:why];
				return NO;
			}
			return YES;
		}
	}
	/*
	 * (the K40's) A multisample resolve is the GPU's too (rwa_texture_resolve: pipe->blit, which freedreno orders after
	 * the pass's draws by its resource tracking, and a flush without a wait), so nothing waits for it either: it waited
	 * here with everything else, once a frame for a renderer that resolves (VectorKit: 312 blits by the processor in
	 * 2 s with buffer copies and fills already off this road, logs/103919).
	 */
	if (b->kind == ALIOTH_BLIT_RESOLVE) {
		if (mesa.texture_resolve == NULL) {
			snprintf(why, size, "a multisample resolve, and this compiler library has no rwa_texture_resolve");
			[self failWith:why];
			return NO;
		}
		alioth_stat(ST_BLIT_GPU, mach_absolute_time());
		if (mesa.texture_resolve(device, [b->source mesaTexture], [b->destination mesaTexture], why, size) != 0) {
			[self failWith:why];
			return NO;
		}
		return YES;
	}
	/*
	 * (the K40's) A texture-to-texture copy between the library's textures: the GPU's too (rwa_texture_copy, the 2D
	 * engine in the work's order). VectorKit makes about five a frame (1083 in 2 s, logs/105822), each read out and
	 * written back by the processor after a finish.
	 */
	/*
	 * (On unless boot-arg metal_gpu_t2t=0. It was off for an afternoon on suspicion: GL work in the same process
	 * crashed with pc 0 after VectorKit had been copying textures this way. The crash was the GL library's -- a
	 * context freed on one thread while current on another, its address reused (hk f7b94ce, "a freed context was
	 * this thread's current one ... forgotten" in the rounds after) -- and the copy was clean with the fix.)
	 */
	static int gpu_t2t = -1;

	if (gpu_t2t < 0) {
		char args[1024] = "";
		size_t len = sizeof(args) - 1;

		gpu_t2t = !(sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0 && strstr(args, "metal_gpu_t2t=0") != NULL);
	}
	if (b->kind == ALIOTH_BLIT_TEXTURE_TO_TEXTURE && mesa.texture_copy != NULL && gpu_t2t) {
		struct rwa_texture *src = [b->source mesaTexture], *dst = [b->destination mesaTexture];

		if (src != NULL && dst != NULL) {
			const unsigned so[3] = { (unsigned)b->sourceOrigin.x, (unsigned)b->sourceOrigin.y,
			    (unsigned)b->sourceOrigin.z };
			const unsigned dor[3] = { (unsigned)b->destinationOrigin.x, (unsigned)b->destinationOrigin.y,
			    (unsigned)b->destinationOrigin.z };
			const unsigned z[3] = { (unsigned)b->size.width, (unsigned)b->size.height,
			    (unsigned)MAX(b->size.depth, 1) };

			alioth_stat(ST_BLIT_GPU, mach_absolute_time());
			if (mesa.texture_copy(dst, (unsigned)b->destinationLevel, (unsigned)b->destinationSlice, dor, src,
			    (unsigned)b->sourceLevel, (unsigned)b->sourceSlice, so, z, why, size) != 0) {
				[self failWith:why];
				return NO;
			}
			return YES;
		}
	}
	/*
	 * (the K40's) Mipmaps by the GPU too (rwa_texture_mipmaps: a linear blit a level, every slice and face, in the
	 * work's order): no finish first, and every colour format the GPU renders -- the processor's road below makes
	 * slice 0 of 8-bit formats only, after waiting for everything. If the library declines, that road.
	 */
	if (b->kind == ALIOTH_BLIT_MIPMAPS && mesa.texture_mipmaps != NULL && [b->destination mesaTexture] != NULL) {
		alioth_stat(ST_BLIT_GPU, mach_absolute_time());
		if (mesa.texture_mipmaps([b->destination mesaTexture], why, size) == 0) {
			return YES;
		}
		RW_AGAIN("mipmaps by the GPU: %s; by the processor instead\n", why);
		why[0] = 0;
	}
	alioth_stat(ST_BLIT, mach_absolute_time());
	if (alioth_stats_on && b->kind < 8) {
		__atomic_fetch_add(&alioth_blit_kinds[b->kind], 1, __ATOMIC_RELAXED);
	}
	/*
	 * (the K40's) Between a buffer and a texture the processor copies, and waits only for the buffer's own GPU work
	 * (rwa_buffer_wait: its writes before reading it, everything on it before writing it); the texture side is
	 * waited for by the library's own write and read of it (texture_subdata, a READ transfer), which freedreno
	 * synchronises per resource. VectorKit uploads into textures about once a frame (284 in 2 s).
	 */
	BOOL waited = NO;

	if ((b->kind == ALIOTH_BLIT_BUFFER_TO_TEXTURE || b->kind == ALIOTH_BLIT_TEXTURE_TO_BUFFER) &&
	    mesa.buffer_wait != NULL) {
		id buffer = b->kind == ALIOTH_BLIT_BUFFER_TO_TEXTURE ? b->source : b->destination;
		struct rwa_buffer *mb = [buffer respondsToSelector:@selector(mesaBuffer)] ? [buffer mesaBuffer] : NULL;

		if (mb != NULL) {
			if (mesa.buffer_wait(mb, b->kind == ALIOTH_BLIT_TEXTURE_TO_BUFFER, why, size) != 0) {
				[self failWith:why];
				return NO;
			}
			waited = YES;
		}
	}
	/* what came before it in this buffer, finished: the processor reads and writes here */
	if (!waited && device != NULL && alioth_finish(device, why, size) != 0) {
		[self failWith:why];
		return NO;
	}
	switch (b->kind) {
	case ALIOTH_BLIT_FILL:
		memset((char *)[(id<MTLBuffer>)b->destination contents] + b->destinationOffset, b->value, b->length);
		return YES;
	case ALIOTH_BLIT_BUFFER_TO_BUFFER:
		memmove((char *)[(id<MTLBuffer>)b->destination contents] + b->destinationOffset,
			(const char *)[(id<MTLBuffer>)b->source contents] + b->sourceOffset, b->length);
		return YES;
	case ALIOTH_BLIT_BUFFER_TO_TEXTURE:
		alioth_texture_in(b->destination, (const char *)[(id<MTLBuffer>)b->source contents] + b->sourceOffset,
				  b->sourceBytesPerRow, b->sourceBytesPerImage, b->destinationOrigin, b->size,
				  b->destinationLevel, b->destinationSlice);
		return YES;
	case ALIOTH_BLIT_TEXTURE_TO_BUFFER:
		alioth_texture_out(b->source, (char *)[(id<MTLBuffer>)b->destination contents] + b->destinationOffset,
				   b->destinationBytesPerRow, b->destinationBytesPerImage, b->sourceOrigin, b->size,
				   b->sourceLevel, b->sourceSlice);
		return YES;
	case ALIOTH_BLIT_TEXTURE_TO_TEXTURE: {
		NSUInteger bpp = alioth_texel_bytes([(id<MTLTexture>)b->source pixelFormat]);
		NSUInteger stride = b->size.width * bpp, image = stride * b->size.height;
		void *staging;

		if (bpp == 0) {
			snprintf(why, size, "a texture-to-texture copy of pixel format %lu, whose texels this driver "
				 "does not know the size of", (unsigned long)[(id<MTLTexture>)b->source pixelFormat]);
			[self failWith:why];
			return NO;
		}
		if ((staging = malloc(image * MAX(b->size.depth, 1))) == NULL) {
			snprintf(why, size, "no memory for a texture copy of %lu bytes",
				 (unsigned long)(image * MAX(b->size.depth, 1)));
			[self failWith:why];
			return NO;
		}
		alioth_texture_out(b->source, staging, stride, image, b->sourceOrigin, b->size, b->sourceLevel,
				   b->sourceSlice);
		alioth_texture_in(b->destination, staging, stride, image, b->destinationOrigin, b->size,
				  b->destinationLevel, b->destinationSlice);
		free(staging);
		return YES;
	}
	case ALIOTH_BLIT_MIPMAPS: {
		id<MTLTexture> texture = b->destination;
		NSUInteger bpp = alioth_texel_bytes([texture pixelFormat]), w = [texture width], h = [texture height];
		NSUInteger levels = [texture mipmapLevelCount], format = [texture pixelFormat];
		uint8_t *above, *below;

		/* (a box of bytes is right for 8-bit channels only; sRGB is averaged as stored, a small error) */
		if (bpp == 0 || format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatR16Float ||
		    format == MTLPixelFormatRG16Float || format == MTLPixelFormatR32Float || format == MTLPixelFormatRGBA32Float ||
		    format == MTLPixelFormatRG32Float || format == MTLPixelFormatB5G6R5Unorm || format == MTLPixelFormatDepth32Float) {
			RW_ONCE("mipmaps of pixel format %lu are not made: this driver averages 8-bit channels only\n",
				(unsigned long)format);
			return YES;
		}
		if ((above = malloc(w * h * bpp)) == NULL) {
			snprintf(why, size, "no memory for a mipmap chain");
			[self failWith:why];
			return NO;
		}
		alioth_texture_out(texture, above, w * bpp, w * h * bpp, MTLOriginMake(0, 0, 0), MTLSizeMake(w, h, 1), 0, 0);
		for (NSUInteger level = 1; level < levels && (w > 1 || h > 1); level++) {
			NSUInteger bw = MAX(w / 2, 1), bh = MAX(h / 2, 1);

			if ((below = malloc(bw * bh * bpp)) == NULL) {
				break;
			}
			alioth_half_texels(above, w, h, below, bw, bh, bpp);
			alioth_texture_in(texture, below, bw * bpp, bw * bh * bpp, MTLOriginMake(0, 0, 0),
					  MTLSizeMake(bw, bh, 1), level, 0);
			free(above);
			above = below;
			w = bw;
			h = bh;
		}
		free(above);
		return YES;
	}
	}
	return YES;
}

/* (the K40's) a place in the queue's order, taken now (-[AliothMetalCommandQueue aliothCommitInOrder:]) */
- (void)enqueue
{
	[_queue aliothEnqueue:self];
}

/* (the K40's) run when every buffer enqueued before it has run -- now, or by the thread that runs those */
- (void)commit
{
	if (_committed) {
		return;         /* (committed twice: Metal's validation would stop the application; once is what ran) */
	}
	_committed = YES;
	_status = RW_CB_COMMITTED;
	if (alioth_ca_metal_armed) {
		__atomic_add_fetch(&alioth_ca_metal_buffers, 1, __ATOMIC_RELAXED);     /* (12-06: ca_metal=1's count) */
	}
	[_queue aliothCommitInOrder:self];
}

/* (the K40's, 11-16) boot-arg metal_strict=1: a refused piece of work fails its whole command buffer (the old way) */
static BOOL
alioth_strict(void)
{
	static dispatch_once_t once;
	static BOOL strict;

	dispatch_once(&once, ^{
		char args[1024] = "";
		size_t len = sizeof(args) - 1;

		strict = sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0 && strstr(args, "metal_strict=1") != NULL;
		if (strict) {
			rw_print("metal_strict=1: a refused draw, dispatch or blit fails its whole command buffer\n");
		}
	});
	return strict;
}

/*
 * (the K40's, 11-16) A pass's load actions without a draw: the clear-only pass, and a refused draw that carried them.
 * Colour attachments are cleared in groups of the same colour -- rwa_render_clear takes one colour, and an attachment
 * left NULL in its list is kept -- the depth/stencil with the first group.
 */
- (void)aliothClearPass:(AliothMetalWork *)work
{
	struct rwa_texture *color[8] = { NULL };
	struct rwa_device *device = [[_queue device] mesaDevice];
	char why[512] = { 0 };

	for (unsigned i = 0; i < work->colorCount && i < 8; i++) {
		color[i] = [work->color[i] mesaTexture];
	}
	if (device == NULL || mesa.render_clear == NULL) {
		rw_print("a pass that only clears, and %s: nothing was cleared\n", device == NULL ?
		         "no GPU to clear with" : "a compiler library without rwa_render_clear");
		return;
	}
	unsigned left = work->clearMask;
	BOOL first = YES;

	if (left == 0 && work->clears) {
		left = (1u << work->colorCount) - 1;     /* (recorded without the mask: every attachment, one colour) */
		for (unsigned i = 0; i < work->colorCount && i < 8; i++) {
			memcpy(work->clearColors[i], work->clearColor, sizeof(work->clearColor));
		}
	}
	do {
		struct rwa_texture *group[8] = { NULL };
		const float *colour = NULL;

		if (left != 0) {
			unsigned lead = (unsigned)__builtin_ctz(left);

			colour = work->clearColors[lead];
			for (unsigned i = lead; i < work->colorCount && i < 8; i++) {
				if ((left & (1u << i)) && memcmp(work->clearColors[i], colour, sizeof(work->clearColors[i])) == 0) {
					group[i] = color[i];
					left &= ~(1u << i);
				}
			}
		}
		BOOL zs = first && (work->clearsDepth || work->clearsStencil);

		if (colour != NULL || zs) {
			if (mesa.render_clear(device, group, work->colorCount, colour,
			    zs && work->depth != nil ? [work->depth mesaTexture] : NULL,
			    zs && work->clearsDepth ? &work->clearDepth : NULL,
			    zs && work->clearsStencil ? &work->clearStencil : NULL, why, sizeof(why)) != 0) {
				rw_print("a pass that only clears: %s\n", why);
			}
		}
		first = NO;
	} while (left != 0);
}

/*
 * (the K40's, 11-16) A refused piece of work LEFT OUT and the rest of the command buffer run. Apple's driver validates
 * nothing and runs a frame whatever is wrong in it; here one draw, dispatch or blit this driver refuses failed the
 * whole buffer -- a game with one unserved draw a frame would show none of its frames (the idea of hakios-metal's
 * setSkipRefused, oosexgang 210b145). The reason is said (the first 20 in a process, then every 500th) and the
 * buffer's error taken back; a refused draw's pass still gets its load actions. Not for a lack of memory, and not with
 * boot-arg metal_strict=1. YES: go on with the next work.
 */
- (BOOL)aliothSkipRefused:(id)item why:(const char *)why
{
	static unsigned skipped;

	if (alioth_strict() || strstr(why, "no memory") != NULL || strstr(why, "out of memory") != NULL) {
		return NO;
	}
	[_error release];
	_error = nil;
	_status = RW_CB_COMMITTED;
	unsigned n = __atomic_add_fetch(&skipped, 1, __ATOMIC_RELAXED);

	if (n <= 20 || n % 500 == 0) {
		rw_print("left out of its command buffer (refused work no. %u in this process; metal_strict=1 fails the "
		         "buffer instead): %s\n", n, why);
	}
	if ([item isKindOfClass:[AliothMetalWork class]]) {
		AliothMetalWork *work = item;

		if (work->render != nil && (work->clears || work->clearMask != 0 || work->clearsDepth ||
		    work->clearsStencil)) {
			[self aliothClearPass:work];
		}
	}
	return YES;
}

/* Metal's own rule, kept: the recorded dispatches run here and not when they were encoded. */
- (void)aliothRun
{
	char why[512] = { 0 };
	uint64_t committed = mach_absolute_time();

	_kernelStart = committed;
	alioth_stat(ST_ENCODE, _created);
	_status = RW_CB_COMMITTED;
	/*
	 * (11-19) A draw or a dispatch -- nearly every item -- is an AliothMetalWork exactly (it has no subclasses; the
	 * queries, blits and signals are classes of their own): known by its class alone, without the three
	 * -isKindOfClass: and three +class sends each item took on its way to the draw.
	 */
	Class work_class = [AliothMetalWork class];

	for (id item in _work) {
		AliothMetalWork *work = item;

		if (object_getClass(item) == work_class) {
			goto a_work;
		}
		if ([item isKindOfClass:[AliothMetalQuery class]]) {
			[self aliothQueryStep:item];
			continue;
		}
		if ([item isKindOfClass:[AliothMetalBlit class]]) {
			if (![self runBlit:item why:why size:sizeof(why)]) {
				rw_print("the blit failed: %s\n", why);
				if ([self aliothSkipRefused:item why:why]) {
					continue;
				}
				goto done;
			}
			continue;
		}
		if ([item isKindOfClass:[AliothMetalSignal class]]) {
			AliothMetalSignal *s = item;
			struct rwa_device *device = [[_queue device] mesaDevice];

			if (s->wait) {
				uint64_t now;

				@synchronized (s->event) {
					now = s->event->value;
				}
				if (now < s->value) {
					RW_ONCE("a command buffer waits for an event value that is not signalled yet; this "
						"driver runs a buffer's work at -commit and goes on without it\n");
				}
				continue;
			}
			/*
			 * What came before the signal, finished on the GPU: that is what the value says. (The K40's) It was
			 * waited for HERE, which makes the GPU and the processor take turns for a renderer that signals an
			 * event at every frame's end (VectorKit's buffers waited inside -commit once each, 3 ms, 186 in 2 s --
			 * signals or blits; metal_stats=1 now counts the two apart). Now the signals are set in the buffer's
			 * order once its fence has been paid, off this thread (-aliothDeliverHandlers): later than the point
			 * Metal names, never before the work it stands for.
			 */
			alioth_stat(ST_SIGNAL, mach_absolute_time());
			(void)device;
			if (_signals == nil) {
				_signals = [[NSMutableArray alloc] init];
			}
			[_signals addObject:s];
			continue;
		}
	a_work:
		if (work->render != nil) {
			if (![self runDraw:work why:why size:sizeof(why)]) {
				if ([self aliothSkipRefused:work why:why]) {
					continue;
				}
				goto done;
			}
			continue;
		}
		if (work->clearOnly) {
			[self aliothClearPass:work];
			continue;
		}
		/* (the K40's, 11-16) a pass's depth/stencil whose store actions let it go (-endEncoding) */
		if (work->discard) {
			struct rwa_device *device = [[_queue device] mesaDevice];

			if (device != NULL && mesa.texture_discard != NULL &&
			    mesa.texture_discard(device, [work->depth mesaTexture], why, sizeof(why)) != 0) {
				RW_ONCE("a pass's DontCare store: %s\n", why);
			}
			continue;
		}
		struct rwa_buffer *buffers[RW_MAX_BUFFERS] = { NULL };
		struct rwa_texture *textures[RW_MAX_BUFFERS] = { NULL };
		struct rwa_sampler *samplers[RW_MAX_BUFFERS] = { NULL };
		/* Metal's one [[buffer(n)]] table, passed BOTH ways: `buffers` is what is
		 * bound at each index, `table` is the same thing with Metal's own offset
		 * beside it, and the library takes from each side what that side owns -- an
		 * argument buffer's encoding offset and a buffer argument's own offset come
		 * from the table, and which an index is nobody but the shader knows. */
		struct rwa_buffer_bind table[RW_MAX_BUFFERS] = { { NULL, 0 } };

		for (unsigned i = 0; i < work->count; i++) {
			buffers[i] = [work->buffers[i] mesaBuffer];
			table[i].buffer = buffers[i];
			table[i].offset = work->bufferOffsets[i];
			if (buffers[i] == NULL && work->buffers[i] != nil) {
				rw_print("buffer %u of this dispatch did not come "
				         "from the compiler library, so it cannot be bound\n", i);
			}
		}
		for (unsigned i = 0; i < work->textureCount; i++) {
			textures[i] = [work->textures[i] mesaTexture];
		}
		for (unsigned i = 0; i < work->samplerCount; i++) {
			samplers[i] = [work->samplers[i] mesaSampler];
		}
		struct rwa_bindings bindings = {
			.buffers = buffers, .buffer_count = work->count,
			.textures = textures, .texture_count = work->textureCount,
			.samplers = samplers, .sampler_count = work->samplerCount,
		};

		/* (the K40's) an indirect dispatch's grid, read now: after the GPU's writes to its buffer, so a grid a
		 * kernel wrote earlier in this buffer is the grid run (-dispatchThreadgroupsWithIndirectBuffer:...) */
		if (work->indirectBuffer != nil) {
			const char *base = [work->indirectBuffer respondsToSelector:@selector(contents)] ?
			    (const char *)[work->indirectBuffer contents] : NULL;

			if (base == NULL || work->indirectOffset % 4 != 0 ||
			    work->indirectOffset + 12 > [work->indirectBuffer length]) {
				snprintf(why, sizeof(why), "an indirect dispatch whose grid (3 words at %lu) is not in its "
					 "buffer", (unsigned long)work->indirectOffset);
				[self failWith:why];
				goto done;
			}
			if (![self aliothWaitForWrites:work->indirectBuffer why:why size:sizeof(why)]) {
				[self failWith:why];
				goto done;
			}
			const uint32_t *g = (const uint32_t *)(base + work->indirectOffset);

			work->groups[0] = g[0];
			work->groups[1] = g[1];
			work->groups[2] = g[2];
			work->indirectBuffer = nil;     /* (read once) */
			if (g[0] == 0 || g[1] == 0 || g[2] == 0) {
				continue;       /* no threadgroups: Metal runs nothing, and so does this */
			}
		}

		/* (the K40's) the threadgroup buffers' sizes for this dispatch, kept on the pipeline by the library --
		 * (11-18) every index given (rwa_compute_set_threadgroup_bytes_at); a library without it takes index 0 */
		{
			BOOL tg_failed = NO;

			for (unsigned i = 0; i < 8 && !tg_failed; i++) {
				if (work->threadgroupBytes[i] == 0) {
					continue;
				}
				if (mesa.compute_threadgroup_bytes_at != NULL) {
					tg_failed = mesa.compute_threadgroup_bytes_at([work->pipeline compute], i,
					    work->threadgroupBytes[i], why, sizeof(why)) != 0;
				} else if (i == 0 && mesa.compute_threadgroup_bytes != NULL) {
					tg_failed = mesa.compute_threadgroup_bytes([work->pipeline compute],
					    work->threadgroupBytes[0], why, sizeof(why)) != 0;
				}
			}
			if (tg_failed) {
				rw_print("the dispatch's threadgroup memory: %s\n", why);
				[self failWith:why];
				goto done;
			}
		}
		/* rwa_dispatch_buffers when the library has it, which is the same call with
		 * Metal's offsets passed as well; a library too old to have it is used
		 * through rwa_dispatch, and then a kernel with a set is refused by name
		 * there and every offset is read as zero -- which is what an older library
		 * did with one in any case, out loud. */
		/* (the K40's, 11-17) a piece of a non-uniform grid by rwa_dispatch_base, at its first thread -- or by
		 * rwa_dispatch_grid with the whole grid's shape, every piece of it (the base-0 one too) */
		BOOL piece = (work->gridBase[0] | work->gridBase[1] | work->gridBase[2]) != 0;
		BOOL whole = work->gridThreads[0] != 0;
		int rc = whole && mesa.dispatch_grid != NULL
			    ? mesa.dispatch_grid([work->pipeline compute], &bindings, table, work->count, work->groups,
						 work->size, work->gridBase, work->gridThreads, work->gridSize, why,
						 sizeof(why))
			    : piece && mesa.dispatch_base != NULL
			    ? mesa.dispatch_base([work->pipeline compute], &bindings, table, work->count, work->groups,
						 work->size, work->gridBase, why, sizeof(why))
			    : mesa.dispatch_buffers != NULL
			    ? mesa.dispatch_buffers([work->pipeline compute], &bindings,
						    table, work->count, work->groups,
						    work->size, why, sizeof(why))
			    : mesa.dispatch([work->pipeline compute], &bindings, work->groups,
					    work->size, why, sizeof(why));
		if (rc != 0) {
			rw_print("the dispatch failed: %s\n", why);
			if ([self aliothSkipRefused:work why:why]) {
				continue;
			}
			_error = [[NSError errorWithDomain:@"AliothMetal" code:2
						  userInfo:@{ NSLocalizedDescriptionKey:
							      [NSString stringWithUTF8String:why] }]
				     retain];
			_status = RW_CB_ERROR;
			goto done;
		}
	}
	_status = RW_CB_SCHEDULED;   /* submitted; the fence below is what makes it completed */
done:
	if (_activeQuery != nil) {
		[self aliothQueryStep:nil];     /* (a pass left with its query running: ended with the buffer's work) */
	}
	alioth_stat(ST_RUN, committed);
	/* The queue's slot goes back here and on every way out of this method, a failed draw
	 * included: a buffer that errored is as finished as one that drew, and a slot kept
	 * because of an error would turn one bad draw into a queue that blocks for ever. */
	[self aliothReturnSlot];
	/* and only then the handlers, so that a handler which makes the next command buffer
	 * is not waiting for a slot this one still holds */
	[self aliothDeliverHandlers];
	alioth_stats_commit();
	/* (the K40's) scheduled, for -waitUntilScheduled and -waitUntilCompleted: its work is with the GPU */
	if (!_ran) {
		_ran = YES;
		dispatch_group_leave(_ranGroup);
	}
}

/* A draw, built out of what the encoder recorded. Separate from the dispatch loop because the
 * two have different bindings -- a draw has them per stage -- and folding them together would
 * mean a struct whose fields mean different things depending on a flag. */
/*
 * (the K40's, 11-16) boot-arg metal_tile_skip=PREFIX[,PREFIX...] (a test road): in a pass resolved in the tiles into an
 * IOSurface, the draws whose pipeline label begins with one of these are left out (a pass's first draw, which carries
 * its clears, never is). Flutter's on-screen pass so resolved is lost whole whenever freedreno bins it in hardware
 * (rounds b16-b24) while System Check's passes of every shape tried bin fine: leaving out one kind of Flutter's draws at
 * a time names the kind that empties the binning.
 */
static BOOL
alioth_tile_skips(NSString *label)
{
	static dispatch_once_t once;
	static char prefixes[8][48];
	static unsigned count;

	dispatch_once(&once, ^{
		char args[1024] = "";
		size_t len = sizeof(args) - 1;
		const char *at;

		if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) != 0 || (at = strstr(args, "metal_tile_skip=")) == NULL) {
			return;
		}
		at += strlen("metal_tile_skip=");
		while (*at != '\0' && *at != ' ' && count < 8) {
			size_t n = 0;

			while (at[n] != '\0' && at[n] != ' ' && at[n] != ',' && n + 1 < sizeof(prefixes[0])) {
				prefixes[count][n] = at[n] == '_' ? ' ' : at[n];       /* (a space in a label: written _) */
				n++;
			}
			prefixes[count][n] = '\0';
			if (n != 0) {
				rw_print("metal_tile_skip: draws of pipelines labelled \"%s...\" left out of passes resolved in the "
				    "tiles into IOSurfaces (a test road)\n", prefixes[count]);
				count++;
			}
			at += n;
			while (*at != '\0' && *at != ' ' && *at != ',') {
				at++;
			}
			if (*at == ',') {
				at++;
			}
		}
	});
	if (count == 0 || label == nil) {
		return NO;
	}
	const char *l = [label UTF8String];

	for (unsigned i = 0; i < count; i++) {
		/* ("*": every draw -- and the pass's first, which keeps its clears, drawn into one pixel only: runDraw) */
		if (strcmp(prefixes[i], "*") == 0 || (l != NULL && strncmp(l, prefixes[i], strlen(prefixes[i])) == 0)) {
			return YES;
		}
	}
	return NO;
}

/* (11-19) Whether metal_tile_skip= is there at all: runDraw asks this first, before the four sends the test takes. */
static BOOL
alioth_tile_skip_any(void)
{
	static dispatch_once_t once;
	static BOOL any;

	dispatch_once(&once, ^{
		char args[1024] = "";
		size_t len = sizeof(args) - 1;

		any = sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0 && strstr(args, "metal_tile_skip=") != NULL;
	});
	return any;
}

- (BOOL)runDraw:(AliothMetalWork *)work why:(char *)why size:(size_t)size
{
	/* (metal_tile_skip=*: the pass's first draw, which carries its clears, into the top-left pixel only) */
	static const unsigned one_pixel[4] = { 0, 0, 1, 1 };
	BOOL pixel_only = NO;

	if (work->tileMask != 0 && alioth_tile_skip_any() && [work->color[0] isKindOfClass:[AliothMetalTexture class]] &&
	    [(AliothMetalTexture *)work->color[0] aliothImported] && alioth_tile_skips([work->render label])) {
		if (!work->clears && !work->clearsDepth && !work->clearsStencil) {
			return YES;
		}
		pixel_only = alioth_tile_skips(@"*");  /* (true only when the list has "*": no label begins with it) */
	}
	/*
	 * (11-19) The tables are filled below for every index up to their counts, and the library reads none past its
	 * count (an index is checked against buffer_count / texture_count / sampler_count, a stream against
	 * vertex_stream_count) -- so only what a vertex loop may leave unwritten is zeroed: the vertex buffers' and the
	 * vertex table's indices, and the streams up to the larger count. Until 11-18 all ten tables, ~3 KB, were zeroed
	 * at every draw (~31700 a second in Flutter's frame test). The pipeline's stream mask and count: asked once.
	 */
	unsigned stream_mask = [work->render vertexStreamMask], stream_count = [work->render vertexStreamCount];

	if (stream_count > RW_MAX_BUFFERS) {
		snprintf(why, size, "this pipeline fetches from %u vertex stream slots and this driver's table holds %u",
		         stream_count, RW_MAX_BUFFERS);
		[self failWith:why];
		return NO;
	}
	unsigned vertex_count = MIN(work->vertexBufferCount, (unsigned)RW_MAX_BUFFERS);
	struct rwa_texture *color[8];
	struct rwa_buffer *vertex_buffers[RW_MAX_BUFFERS];
	struct rwa_vertex_stream vertex_streams[RW_MAX_BUFFERS];
	struct rwa_buffer *fragment_buffers[RW_MAX_BUFFERS];
	struct rwa_texture *fragment_textures[RW_MAX_BUFFERS];
	struct rwa_sampler *fragment_samplers[RW_MAX_BUFFERS];
	struct rwa_texture *vertex_textures[RW_MAX_BUFFERS];     /* (the K40's) the vertex stage's */
	struct rwa_sampler *vertex_samplers[RW_MAX_BUFFERS];
	/* and Metal's own table for each stage: the same entries as the arrays above with
	 * the OFFSET beside each, which rwa_bindings has nowhere to put. One array for
	 * both of the things an offset means -- which encoding of an argument buffer, and
	 * which block of a buffer argument -- because Metal has one call behind both. */
	struct rwa_buffer_bind vertex_table[RW_MAX_BUFFERS];
	struct rwa_buffer_bind fragment_table[RW_MAX_BUFFERS];

	memset(vertex_buffers, 0, sizeof(vertex_buffers[0]) * vertex_count);
	memset(vertex_table, 0, sizeof(vertex_table[0]) * vertex_count);
	memset(vertex_streams, 0, sizeof(vertex_streams[0]) * MAX(vertex_count, stream_count));

	if (mesa.render_draw == NULL) {
		snprintf(why, size, "this compiler library can compute but not yet draw");
		[self failWith:why];
		return NO;
	}
	/* (the K40's) An indirect draw whose arguments the GPU reads itself (rwa_draw.indirect_buffer, a library with
	 * RWA_DRAW_INDIRECT): nothing waits, as in Metal. An indexed one from an index-buffer offset other than 0 has no
	 * such form in Gallium and takes the road below. */
	struct rwa_buffer *gpu_indirect = NULL;

	if (work->indirectBuffer != nil && mesa.draw_features != NULL && (mesa.draw_features() & 1u) &&
	    (work->indexBuffer == nil || work->indexBufferOffset == 0)) {
		gpu_indirect = [work->indirectBuffer respondsToSelector:@selector(mesaBuffer)] ?
		    [work->indirectBuffer mesaBuffer] : NULL;
	}
	/* (the K40's) An indirect draw's arguments, read NOW: what came before it in this buffer finished on the GPU
	 * first, so a count a kernel wrote is the count drawn (see -drawPrimitives:indirectBuffer:...). Then the same
	 * road as any draw, with the numbers in the work. */
	if (work->indirectBuffer != nil && gpu_indirect == NULL) {
		BOOL indexed = work->indexBuffer != nil;
		NSUInteger words = indexed ? 5 : 4;
		const char *base = [work->indirectBuffer respondsToSelector:@selector(contents)] ?
		    (const char *)[work->indirectBuffer contents] : NULL;

		if (base == NULL || work->indirectOffset % 4 != 0 ||
		    work->indirectOffset + words * 4 > [work->indirectBuffer length]) {
			snprintf(why, size, "an indirect draw whose arguments (%lu words at %lu) are not in its buffer",
			         (unsigned long)words, (unsigned long)work->indirectOffset);
			[self failWith:why];
			return NO;
		}
		/* (only that buffer's writes since 11-09; it was a finish of everything) */
		if (![self aliothWaitForWrites:work->indirectBuffer why:why size:size]) {
			[self failWith:why];
			return NO;
		}
		const uint32_t *a = (const uint32_t *)(base + work->indirectOffset);

		if (a[0] == 0 || a[1] == 0) {
			return YES;     /* no vertices or no instances: Metal draws nothing, and so does this */
		}
		work->vertexCount = a[0];
		work->instanceCount = a[1];
		if (indexed) {
			unsigned index_bytes = work->indexType == MTLIndexTypeUInt32 ? 4 : 2;

			work->indexBufferOffset += (size_t)a[2] * index_bytes;
			work->baseVertex = (int)a[3];
			work->baseInstance = a[4];
		} else {
			work->vertexStart = a[2];
			work->baseInstance = a[3];
		}
		work->indirectBuffer = nil;     /* (read once: a second -commit of this work is not Metal's) */
	}
	for (unsigned i = 0; i < work->colorCount; i++) {
		color[i] = [work->color[i] mesaTexture];
	}
	/*
	 * Metal's one vertex buffer table, split in two by the pipeline's own mask: an index
	 * the vertex descriptor fetches attributes from is a STREAM, with its offset, and
	 * every other index is a [[buffer(n)]] ARGUMENT of the vertex stage. The library
	 * refuses a descriptor that claims an index the module also reads as a buffer
	 * (air_metal.h), so the two sets cannot overlap and this split cannot drop a
	 * binding.
	 *
	 * The offset is honoured on the stream side and still unimplemented on the argument
	 * side, and that asymmetry is said out loud rather than left in a comment: the
	 * library takes a stream's offset as Metal's own `offset:` and rwa_bindings has
	 * nowhere to put one.
	 */
	for (unsigned i = 0; i < work->vertexBufferCount; i++) {
		/* Metal's own offset, for whichever of the other two things index i is: an
		 * argument buffer (which encoding to read) or a buffer argument (which
		 * block). The library takes it from here and judges it there, where the
		 * shader's own address space is in hand; a stream's offset is the stream
		 * array's below and an index is never both. */
		if (!(stream_mask & (1u << i))) {
			vertex_table[i].buffer = [work->vertexBuffers[i] mesaBuffer];
			vertex_table[i].offset = work->vertexBufferOffsets[i];
		}
		if (i < RWA_MAX_VERTEX_BUFFERS && (stream_mask & (1u << i))) {
			vertex_streams[i].buffer = [work->vertexBuffers[i] mesaBuffer];
			vertex_streams[i].offset = work->vertexBufferOffsets[i];
			if (work->vertexBuffers[i] != nil &&
			    vertex_streams[i].buffer == NULL) {
				snprintf(why, size, "the buffer bound as vertex stream %u did "
						    "not come from the compiler library, so "
						    "there is nothing to fetch vertices out "
						    "of", i);
				[self failWith:why];
				return NO;
			}
			continue;
		}
		vertex_buffers[i] = [work->vertexBuffers[i] mesaBuffer];
	}
	for (unsigned i = 0; i < work->count; i++) {
		fragment_buffers[i] = [work->buffers[i] mesaBuffer];
		fragment_table[i].buffer = fragment_buffers[i];
		fragment_table[i].offset = work->bufferOffsets[i];
		if (work->buffers[i] != nil && fragment_buffers[i] == NULL) {
			snprintf(why, size, "the buffer bound at fragment buffer index %u did "
					    "not come from the compiler library, so there is "
					    "nothing to bind", i);
			[self failWith:why];
			return NO;
		}
	}
	for (unsigned i = 0; i < work->textureCount; i++) {
		fragment_textures[i] = [work->textures[i] mesaTexture];
	}
	for (unsigned i = 0; i < work->samplerCount; i++) {
		fragment_samplers[i] = [work->samplers[i] mesaSampler];
	}
	for (unsigned i = 0; i < work->vertexTextureCount; i++) {
		vertex_textures[i] = [work->vertexTextures[i] mesaTexture];
	}
	for (unsigned i = 0; i < work->vertexSamplerCount; i++) {
		vertex_samplers[i] = [work->vertexSamplers[i] mesaSampler];
	}
	struct rwa_draw draw = {
		.color = color,
		.color_count = work->colorCount,
		.clear_color = work->clears ? work->clearColor : NULL,
		/* The depth attachment, its two load actions, the state that was bound and
		 * the depth range of the viewport -- which is where the quad's own depth
		 * comes from, the generated vertex stage putting every corner at clip z = 0
		 * (-setViewport: has the whole of it). Without a viewport the contract's
		 * default [0, 1] applies and the quad sits at 0, the near plane. */
		.depth = [work->depth mesaTexture],
		.clear_depth = work->clearsDepth ? &work->clearDepth : NULL,
		.clear_stencil = work->clearsStencil ? &work->clearStencil : NULL,
		.depth_stencil = [work->depthStencilState mesaDepthStencil],
		.stencil_reference = { work->stencilReference[0], work->stencilReference[1] },
		.depth_range = work->hasDepthRange ? work->depthRange : NULL,
		.vertex = {
			.buffers = vertex_buffers, .buffer_count = work->vertexBufferCount,
			.textures = vertex_textures, .texture_count = work->vertexTextureCount,
			.samplers = vertex_samplers, .sampler_count = work->vertexSamplerCount,
		},
		/* and the streams the layout fetches from, at Metal's own indices with
		 * Metal's own offsets; the count is what the library needs covered, which
		 * is the highest index the pipeline fetches from plus one. */
		.vertex_streams = vertex_streams,
		.vertex_stream_count = stream_count,
		.fragment = {
			.buffers = fragment_buffers, .buffer_count = work->count,
			.textures = fragment_textures, .texture_count = work->textureCount,
			.samplers = fragment_samplers, .sampler_count = work->samplerCount,
		},
		.primitive = work->primitive,
		.vertex_start = work->vertexStart,
		.vertex_count = work->vertexCount,
		/* The index buffer, by the same rule as every other resource here: it has to
		 * be one of ours, because what the library needs is the Gallium resource
		 * behind it and a buffer from the kernel path (or from another driver) has
		 * none. -mesaBuffer is nil for such a buffer, and nil here would be a draw
		 * the library reads as non-indexed -- the vertices in the wrong order, which
		 * is the one outcome worse than an error. So it is caught where the mapping
		 * fails and not left to the library, which has no way to tell the two apart. */
		.index_buffer = [work->indexBuffer mesaBuffer],
		.index_type = work->indexType,
		.index_buffer_offset = work->indexBufferOffset,
		.base_vertex = work->baseVertex,
		.instance_count = work->instanceCount,
		.base_instance = work->baseInstance,
		/* Metal's own table for each stage, at Metal's own indices: the offsets the
		 * arrays above have nowhere to put. The library takes an argument buffer's
		 * whole binding from here and a buffer argument's offset only, so the two
		 * readings cannot disagree -- and where both name a buffer it checks that
		 * they name the same one. */
		.vertex_buffer_table = vertex_table,
		.vertex_buffer_table_count = work->vertexBufferCount,
		.fragment_buffer_table = fragment_table,
		.fragment_buffer_table_count = work->count,
		.viewport = work->hasViewport ? work->viewport : NULL,
		.cull_mode = work->cullMode,
		.front_ccw = work->frontCCW,
		.scissor = pixel_only ? one_pixel : work->hasScissor ? work->scissor : NULL,
		.fill_lines = work->fillLines,
		/* (the K40's) the draws of this buffer batched into one pass; -commit's flush and fence, or
		 * -waitUntilCompleted's finish, say when they are done (each draw was waited for, 40 frames a second) */
		.keep_bound = 1,
		.blend_color = work->blendColor,
		.depth_bias = work->depthBias,
		.indirect_buffer = gpu_indirect,
		.indirect_offset = gpu_indirect != NULL ? work->indirectOffset : 0,
		/* (the K40's, 11-16) each attachment's own clear colour; MTLDepthClipModeClamp */
		.clear_colors = work->clearMask != 0 ? &work->clearColors[0][0] : NULL,
		.clear_color_mask = work->clearMask,
		.depth_clamp = work->depthClamp ? 1 : 0,
		/* (the K40's, 11-16) multisample resolved in the tiles (alioth_tile_resolve_fits) */
		.tile_resolve_mask = work->tileMask,
		.tile_samples = work->tileSamples,
	};

	if (work->indexBuffer != nil && draw.index_buffer == NULL) {
		snprintf(why, size, "the index buffer of this draw did not come from the "
		         "compiler library, so there is nothing to read the indices out of");
		[self failWith:why];
		return NO;
	}

	uint64_t drawn = mach_absolute_time();

	if (mesa.render_draw([work->render render], &draw, why, size) != 0) {
		rw_print("the draw failed: %s\n", why);
		[self failWith:why];
		return NO;
	}
	alioth_stat(ST_DRAW, drawn);
	return YES;
}

- (void)failWith:(const char *)reason
{
	_error = [[NSError errorWithDomain:@"AliothMetal" code:4
				  userInfo:@{ NSLocalizedDescriptionKey:
					      [NSString stringWithUTF8String:reason] }] retain];
	_status = RW_CB_ERROR;
}

/* (the K40's) What the GPU has been given so far that writes `buffer`, finished, so the processor can read what a kernel
 * left there (an indirect draw's or dispatch's arguments): that buffer's own wait when it is the library's
 * (rwa_buffer_wait), else everything. NO and why. */
- (BOOL)aliothWaitForWrites:(id)buffer why:(char *)why size:(size_t)size
{
	struct rwa_device *device = [[_queue device] mesaDevice];
	struct rwa_buffer *mb = [buffer respondsToSelector:@selector(mesaBuffer)] ? [buffer mesaBuffer] : NULL;

	if (mb != NULL && mesa.buffer_wait != NULL) {
		return mesa.buffer_wait(mb, 0, why, size) == 0;
	}
	return device == NULL || alioth_finish(device, why, size) == 0;
}

/*
 * (the K40's) Once the GPU is done with this buffer, before anyone is told: every shadow texture it drew or computed
 * into, or blitted to, written back into the IOSurface it stands in for (-[AliothMetalTexture aliothShadowSurface:...]),
 * so that what the surface's owner reads after a completed handler is what was drawn. A texture only sampled is left.
 */
- (void)aliothShadowsBack
{
	NSMutableSet *done = nil;

	if (__atomic_load_n(&alioth_shadows, __ATOMIC_RELAXED) == 0) {
		return;
	}
	for (id item in _work) {
		id candidates[RW_MAX_BUFFERS + 9];
		unsigned n = 0;

		if ([item isKindOfClass:[AliothMetalWork class]]) {
			AliothMetalWork *w = item;

			if (w->pipeline != nil) {
				for (unsigned i = 0; i < w->textureCount && n < RW_MAX_BUFFERS; i++) {
					candidates[n++] = w->textures[i];
				}
			} else {
				for (unsigned i = 0; i < w->colorCount && i < 8; i++) {
					candidates[n++] = w->color[i];
				}
				candidates[n++] = w->depth;
			}
		} else if ([item isKindOfClass:[AliothMetalBlit class]]) {
			candidates[n++] = ((AliothMetalBlit *)item)->destination;
		}
		for (unsigned i = 0; i < n; i++) {
			AliothMetalTexture *root = [candidates[i] isKindOfClass:[AliothMetalTexture class]] ?
			    [candidates[i] aliothShadowRoot] : nil;

			if (root == nil || [done containsObject:root]) {
				continue;
			}
			[root aliothShadowWriteBack];
			if (done == nil) {
				done = [NSMutableSet set];
			}
			[done addObject:root];
		}
	}
}

/* (the K40's, 11-16) metal_drawable_peek=1 (alioth_peek): the first IOSurface this buffer drew or blitted into, read
 * once the GPU is done with it, with how many of the buffer's draws went into it and how many of those resolved in
 * the tiles (into it, or into a proxy a blit then copied into it) */
- (void)aliothPeekBack
{
	void *surface = NULL;
	id texture = nil;
	unsigned passes = 0, tiled = 0, facts_told = 0;
	NSCountedSet *labels = nil;
	NSMutableString *facts = nil;

	if (!alioth_peek_on() || !alioth_peek_due()) {
		return;
	}
	/* (the old road: a pass renders into a multisample texture and a resolve blit copies it into the surface -- its
	 * draws are the works into that blit's source, so they are counted as the surface's too) */
	NSMutableSet *sources = nil;

	for (id item in _work) {
		if ([item isKindOfClass:[AliothMetalBlit class]] && ((AliothMetalBlit *)item)->kind == ALIOTH_BLIT_RESOLVE) {
			id d = ((AliothMetalBlit *)item)->destination;

			if ([d isKindOfClass:[AliothMetalTexture class]] && [d aliothPeekSurface] != NULL &&
			    ((AliothMetalBlit *)item)->source != nil) {
				if (sources == nil) {
					sources = [NSMutableSet set];
				}
				[sources addObject:((AliothMetalBlit *)item)->source];
				if (surface == NULL) {
					surface = [d aliothPeekSurface];
					texture = d;
				}
			}
		}
	}
	for (id item in _work) {
		if ([item isKindOfClass:[AliothMetalWork class]]) {
			AliothMetalWork *w = item;

			if (w->pipeline != nil) {
				continue;
			}
			for (unsigned i = 0; i < w->colorCount && i < 8; i++) {
				void *s = [w->color[i] isKindOfClass:[AliothMetalTexture class]] ? [w->color[i] aliothPeekSurface] : NULL;

				if (s == NULL && w->color[i] != nil && [sources containsObject:w->color[i]]) {
					s = surface;    /* (an old-road pass into the surface: counted with it, its draws not tiled) */
				}
				if (s != NULL && (surface == NULL || s == surface)) {
					surface = s;
					texture = texture != nil ? texture : w->color[i];
					passes++;
					tiled += (w->tileMask >> i) & 1u;
					if (labels == nil) {
						labels = [NSCountedSet set];
						facts = [NSMutableString string];
					}
					[labels addObject:w->render != nil ? ([w->render label] ?: @"(no label)") :
					    w->clearOnly ? @"(clear only)" : @"(no pipeline)"];
					/* the pass's clear colour, and what its texture-sampling draws read (size, imported, the centre
					 * texel after the GPU), the first few */
					if (w->clears && facts_told < 6) {
						const float *cc = (w->clearMask & 1u) ? w->clearColors[0] : w->clearColor;

						[facts appendFormat:@"; clear R G B A %.2f %.2f %.2f %.2f", cc[0], cc[1], cc[2], cc[3]];
						facts_told++;
					}
					if (w->textureCount > 0 && facts_told < 6 && [w->textures[0] isKindOfClass:[AliothMetalTexture class]]) {
						id t = w->textures[0];
						uint8_t texel[8] = { 0 };
						NSUInteger tw = [t width], th = [t height];

						if ([t pixelFormat] == MTLPixelFormatBGRA8Unorm || [t pixelFormat] == MTLPixelFormatRGBA8Unorm) {
							[t getBytes:texel bytesPerRow:4 fromRegion:MTLRegionMake2D(tw / 2, th / 2, 1, 1) mipmapLevel:0];
						}
						[facts appendFormat:@"; %@ samples a %lux%lu format %lu%s, centre %u %u %u %u",
						    [w->render label] ?: @"(no label)", (unsigned long)tw, (unsigned long)th,
						    (unsigned long)[t pixelFormat], [(AliothMetalTexture *)t aliothImported] ? " (an IOSurface)" : "",
						    texel[0], texel[1], texel[2], texel[3]];
						facts_told++;
					}
				}
			}
		} else if ([item isKindOfClass:[AliothMetalBlit class]]) {
			id d = ((AliothMetalBlit *)item)->destination;
			void *s = [d isKindOfClass:[AliothMetalTexture class]] ? [d aliothPeekSurface] : NULL;

			if (s != NULL && (surface == NULL || s == surface)) {
				surface = s;
				texture = texture != nil ? texture : d;
				passes++;
			}
		}
	}
	if (surface != NULL) {
		NSMutableString *census = [NSMutableString string];
		NSArray *byCount = [[labels allObjects] sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
			NSUInteger ca = [labels countForObject:a], cb = [labels countForObject:b];

			return ca > cb ? NSOrderedAscending : ca < cb ? NSOrderedDescending : [a compare:b];
		}];

		for (NSString *l in byCount) {
			if ([census length] > 400) {
				[census appendString:@" ..."];
				break;
			}
			[census appendFormat:@"%@%@ x%lu", [census length] ? @", " : @"", l, (unsigned long)[labels countForObject:l]];
		}
		if ([facts length] != 0) {
			[census appendString:facts];
		}
		alioth_peek(surface, texture, passes, tiled, census);
	}
}

/* The fence is the whole point: a dispatch that the GPU does not finish must not read as a
 * result. air_run learned that the expensive way (docs/air.md section 5). */
- (void)waitUntilCompleted
{
	char why[512] = { 0 };

	if (_status == RW_CB_ERROR || _status == RW_CB_COMPLETED) {
		return;
	}
	uint64_t waited = mach_absolute_time();

	/* (the K40's) committed and not yet run -- buffers enqueued before it are still to come: its run first */
	if (_committed && !_ran) {
		dispatch_group_wait(_ranGroup, DISPATCH_TIME_FOREVER);
		if (_status == RW_CB_ERROR || _status == RW_CB_COMPLETED) {
			return;
		}
	}

	/* (the K40's) the wait already going on off this thread (-aliothDeliverHandlers): its end, not a second one */
	if (_done != nil) {
		dispatch_group_wait(_done, DISPATCH_TIME_FOREVER);
		alioth_stat(ST_WAIT, waited);
		return;
	}
	int finished = alioth_flush_wait([[_queue device] mesaDevice], why, sizeof(why));

	alioth_stat(ST_WAIT, waited);
	if (finished != 0) {
		rw_print("THE GPU DID NOT FINISH: %s\n", why);
		_error = [[NSError errorWithDomain:@"AliothMetal" code:3
					  userInfo:@{ NSLocalizedDescriptionKey:
						      [NSString stringWithUTF8String:why] }] retain];
		_status = RW_CB_ERROR;
		return;
	}
	[self aliothShadowsBack];
	_status = RW_CB_COMPLETED;   /* the fence has been paid, and only now */
	if (_gpuEnd == 0) {
		_gpuStart = _kernelEnd != 0 ? _kernelEnd : waited;
		_gpuEnd = mach_absolute_time();
	}
}

/* (the K40's) until it has run: its work submitted, in the queue's enqueue order (-aliothCommitInOrder:) -- until
 * 11-10 this returned at once, which was true only while every buffer ran at its own -commit */
- (void)waitUntilScheduled
{
	if (_committed && !_ran) {
		dispatch_group_wait(_ranGroup, DISPATCH_TIME_FOREVER);
	}
}

/*
 * (2026-12-06, R-9 G1) -commitAndWaitUntilSubmitted (<MTLCommandBufferSPI>; a BOOL, the byte -submitCommandBuffer:'s
 * block leaves). CoreAnimation's MetalContext::flush(true) sends it at every flush that waits -- most frames of a Metal
 * compositor -- and only when it answers NO falls back to -waitUntilScheduled. Apple's base (-[_MTLCommandBuffer commitAndWaitUntilSubmitted],
 * 0x181a362f4) is [self commit] and then [_queue submitCommandBuffer:self]: a dispatch_sync onto the queue's
 * _commandQueueDispatch and a walk of Apple's _pendingQueue, which this driver's -commit never fills -- Apple's queue
 * machinery on our queue, answering a BOOL about work it never saw. Here it is what the name says, by this driver's
 * own road: -commit, then the buffer's run waited for exactly as -waitUntilScheduled waits for it (its work handed to the
 * kernel, in the queue's enqueue order), so that the IOMFB swap CoreAnimation queues next cannot overtake the frame
 * (R-9 risk 2). YES: submitted -- a buffer that failed has run too, and -status / -error say how.
 *
 * With ca_metal=1 in backboardd the wait is bounded: a buffer not run after CA_METAL_HANG_S ends the process, so that
 * a compositor hung here counts as a strike like a crash, instead of a frozen screen that never would.
 */
- (BOOL)commitAndWaitUntilSubmitted
{
	[self commit];
	if (alioth_ca_metal_armed && _committed && !_ran &&
	    dispatch_group_wait(_ranGroup, dispatch_time(DISPATCH_TIME_NOW, (int64_t)CA_METAL_HANG_S * (int64_t)NSEC_PER_SEC)) != 0) {
		alioth_ca_metal_hung();
	}
	[self waitUntilScheduled];
	return YES;
}

/* (2026-12-06) Its deadline twin (0x181b1ecd4: -commitWithDeadline:, then the same -submitCommandBuffer:), the same way;
 * QuartzCore does not send it, Apple's base would run the same queue machinery for whoever does. */
- (BOOL)commitAndWaitUntilSubmittedWithDeadline:(NSUInteger)deadline
{
	[self commitWithDeadline:deadline];
	[self waitUntilScheduled];
	return YES;
}

/* (the K40's) Metal's base class answered 0 for all four (System Check metal.api, 11-09); engines time their GPU
 * frames with GPUStartTime / GPUEndTime (dynamic resolution, frame pacing). The GPU's own timestamps are not read: the
 * start is when the work was flushed or the queue's buffer before was seen done, whichever came later, the end when
 * this one was -- within the fence wait's wake-up of the GPU's own. */
- (CFTimeInterval)kernelStartTime { return alioth_host_seconds(_kernelStart); }
- (CFTimeInterval)kernelEndTime   { return alioth_host_seconds(_kernelEnd); }
- (CFTimeInterval)GPUStartTime    { return alioth_host_seconds(_gpuStart); }
- (CFTimeInterval)GPUEndTime      { return alioth_host_seconds(_gpuEnd); }

/*
 * HANDLERS, AND WHERE THEY RUN.
 *
 * Both of these used to call the block the moment it was added -- which is before the work
 * the block is about, on whichever thread encoded it. That was defensible while the only
 * caller was this port's own test; it is not once backboardd is the caller, and it is the
 * other half of why the system sends -[MTLCommandQueueSPI setCompletionQueue:]: a daemon
 * says WHERE its completion handlers may run precisely because it must not have them on its
 * own thread.
 *
 * So handlers are kept and delivered where the work happens: -commit. A scheduled handler
 * is delivered as soon as the recorded work has been submitted, a completed handler after
 * the GPU fence has been paid for -- the fence is only taken when somebody is actually
 * waiting on one, because this driver's -commit is otherwise asynchronous and a fence
 * nobody asked for would cost every frame. A handler added after the fact is delivered at
 * once rather than dropped: Metal calls that undefined, and losing it would be the kind of
 * silence this driver is trying to stop having.
 */
- (void)aliothDeliver:(void (^)(id))handler
{
	dispatch_queue_t queue = [_queue aliothCompletionQueue];

	if (queue != nil) {
		/* dispatch_async copies the block, which retains both this buffer and the
		 * handler it carries, so the buffer outlives its own completion. */
		dispatch_async(queue, ^{ handler(self); });
		return;
	}
	handler(self);
}

- (void)addScheduledHandler:(void (^)(id))handler
{
	if (handler == NULL) {
		return;
	}
	/* scheduled or further, an error included (3, 4, 5): the work this handler is about has
	 * already run, so it is delivered rather than kept */
	if (_status >= RW_CB_SCHEDULED) {
		[self aliothDeliver:handler];
		return;
	}
	if (_scheduled == nil) {
		_scheduled = [[NSMutableArray alloc] init];
	}
	[_scheduled addObject:[[handler copy] autorelease]];
}

- (void)addCompletedHandler:(void (^)(id))handler
{
	if (handler == NULL) {
		return;
	}
	/* (the K40's) added while the GPU wait off the encoding thread is still on: delivered after it, as promised */
	if (_done != nil && _status == RW_CB_SCHEDULED) {
		void (^copied)(id) = [[handler copy] autorelease];

		dispatch_group_notify(_done, [_queue aliothWaitQueue], ^{ [self aliothDeliver:copied]; });
		return;
	}
	if (_status >= RW_CB_SCHEDULED) {
		[self aliothDeliver:handler];
		return;
	}
	if (_completed == nil) {
		_completed = [[NSMutableArray alloc] init];
	}
	[_completed addObject:[[handler copy] autorelease]];
}

/* Called from the one place the work is done. The order is Metal's: scheduled first, then
 * the fence, then completed. */
- (void)aliothDeliverHandlers
{
	NSArray *scheduled = _scheduled;
	NSArray *completed = _completed;
	NSArray *signals = _signals;    /* (the K40's) events to set once the GPU is done (-commit) */

	_scheduled = nil;
	_completed = nil;
	_signals = nil;

	/*
	 * (the K40's) THE WORK SUBMITTED FIRST. The draws of a buffer are one batch now (rwa_draw.keep_bound) and
	 * nothing waits for each of them, so nothing would hand them to the GPU unless this did -- before anyone is told
	 * the buffer is scheduled: a present is one of those handlers, and the GPU's one ring in order is what puts this
	 * frame before the window server's reading of it. With a fence when completed handlers will wait on it.
	 */
	struct rwa_device *device = [[_queue device] mesaDevice];
	/*
	 * (the K40's) Every buffer is fenced and waited for off this thread, handlers or not. Until 11-09 only those with
	 * completed handlers or events were (and every one with metal_stats=1, which all of that day's rounds ran with):
	 * a buffer with neither was never seen finished, so its -status stayed Scheduled for good -- an engine that polls
	 * for Completed would wait for ever -- and its GPUStartTime / GPUEndTime were Metal's base class's 0.
	 */
	BOOL async = _status != RW_CB_ERROR && device != NULL && mesa.flush != NULL && mesa.fence_wait != NULL;
	void *fence = NULL;
	uint64_t flushed = mach_absolute_time();

	if (device != NULL && mesa.flush != NULL && _status != RW_CB_ERROR) {
		fence = mesa.flush(device, async ? 1 : 0);
		alioth_stat(ST_FLUSH, flushed);
		flushed = mach_absolute_time();
	}
	_kernelEnd = flushed;
	/* (metal_present_after_gpu=1: kept for after the fence below) */
	BOOL late = async && [scheduled count] > 0 && alioth_present_after_gpu();

	if (!late) {
		for (id handler in scheduled) {
			[self aliothDeliver:(void (^)(id))handler];
		}
		[scheduled release];
		scheduled = nil;
	}

	/*
	 * (the K40's) THE WAIT OFF THIS THREAD. A completed handler is a promise about the GPU, so it is kept only once
	 * the GPU has finished -- and that wait was made here, in -commit, so the thread that commits (SceneKit's and
	 * SpriteKit's render loop, an MTKView's draw) stood still for the whole of the GPU's work before it could encode
	 * the next frame: 39 frames a second on this driver where OpenGL ES made 60 (System Check, 2026-11-09). Now the
	 * work is flushed with a fence here and the queue's own serial queue waits on it, sets the status and delivers
	 * the handlers (on the application's completion queue if it named one), in commit order; -waitUntilCompleted
	 * waits for that. The wait touches no context (rwa_fence_wait), and everything that does is under alioth_gpu.
	 */
	if (async) {
		dispatch_group_t done = dispatch_group_create();

		_done = done;
		dispatch_group_enter(done);
		dispatch_async([_queue aliothWaitQueue], ^{
			char why[512] = { 0 };

			int waited = mesa.fence_wait(device, fence, why, sizeof(why));
			uint64_t end = mach_absolute_time();

			alioth_stat(ST_GPU, flushed);
			/* (this queue's buffers are waited for in order, here: the one before was seen done at its end) */
			_gpuStart = MAX(flushed, _queue.aliothLastGPUEnd);
			_gpuEnd = end;
			_queue.aliothLastGPUEnd = end;
			if (late) {
				for (id handler in scheduled) {
					[self aliothDeliver:(void (^)(id))handler];
				}
				[scheduled release];
			}
			/* (the events first, in the buffer's order: the GPU reached them before it finished the buffer;
			 * set on a failure too, so that nothing waits for ever on a value a broken buffer owed) */
			for (AliothMetalSignal *s in signals) {
				[s->event aliothSignal:s->value];
			}
			[signals release];
			if (waited != 0) {
				rw_print("THE GPU DID NOT FINISH: %s\n", why);
				_error = [[NSError errorWithDomain:@"AliothMetal" code:3
							  userInfo:@{ NSLocalizedDescriptionKey:
								      [NSString stringWithUTF8String:why] }] retain];
				_status = RW_CB_ERROR;
			} else {
				[self aliothShadowsBack];
				[self aliothPeekBack];
				_status = RW_CB_COMPLETED;
			}
			[self aliothQueriesBack:waited == 0];
			for (id handler in completed) {
				[self aliothDeliver:(void (^)(id))handler];
			}
			[completed release];
			dispatch_group_leave(done);
		});
		return;
	}
	if (([completed count] > 0 || [signals count] > 0) && _status != RW_CB_ERROR) {
		/* the same promise, kept here where the library cannot split the wait */
		[self waitUntilCompleted];
	}
	/* (the K40's, 11-16) visibility results: query_result waits for its own work here */
	[self aliothQueriesBack:_status != RW_CB_ERROR];
	/* (the K40's) the events, after the wait as above -- or at once for a buffer that failed, so that no waiter is
	 * left with a value nothing will set */
	for (AliothMetalSignal *s in signals) {
		[s->event aliothSignal:s->value];
	}
	[signals release];
	for (id handler in completed) {
		[self aliothDeliver:(void (^)(id))handler];
	}
	[completed release];
}

/* -commitWithDeadline: is an abstract entry of _MTLCommandBuffer, so inheriting it aborts
 * rather than defaulting. The deadline is for work that is worthless if it is late (a frame
 * that misses its vsync); Apple's drivers hand it to the GPU's scheduler. There is one
 * scheduler here and one priority, so the deadline cannot be honoured -- but the COMMIT
 * must happen, and a deadline that is merely unmet is a late frame while a commit that
 * never happens is a daemon waiting for ever. */
- (void)commitWithDeadline:(NSUInteger)deadline
{
	(void)deadline;
	RW_ONCE("a command buffer was committed with a deadline; this driver "
		"has one ring and no scheduler to tell, so the work is committed and the "
		"deadline is not promised\n");
	[self commit];
}

- (void)addPurgedResource:(id)resource { (void)resource; [self aliothPurgedNote]; }
- (void)addPurgedHeap:(id)heap         { (void)heap; [self aliothPurgedNote]; }

/* Metal records on a command buffer every resource of its that was purged while the buffer
 * referenced it, so that -commit can fail the buffer instead of reading pages that are
 * gone. Nothing of this driver's is ever volatile -- -setPurgeableState: answers
 * MTLPurgeableStateNonVolatile for every resource, which is what they are -- so a report
 * here means Metal and this driver disagree about a resource, and that is worth a line
 * rather than a silent buffer that fails later for no stated reason. */
- (void)aliothPurgedNote
{
	RW_ONCE("Metal reported a purged resource on a command buffer, but "
		"nothing this driver allocates is volatile; the report is noted and the "
		"buffer is not failed\n");
}


@end

@implementation AliothMetalRenderEncoder {
	AliothMetalCommandBuffer *_commandBuffer;   /* not retained: it owns the encoder */
	id _recorder;                               /* (the K40's) -aliothSetRecorder:; _commandBuffer by default */
	AliothMetalRenderPipeline *_pipeline;
	id _color[8];
	id _resolve[8];         /* (the K40's) each colour attachment's resolveTexture, resolved at -endEncoding */
	/* (the K40's, 11-16) attachments resolved in the tiles: _color[i] is then the resolve texture, _msaa[i] the
	 * multisample one the pass named (used only if the pass draws nothing: -endEncoding) */
	id _msaa[8];
	unsigned _tileMask, _tileSamples;
	unsigned _proxyMask;    /* (11-16) of those, resolved into a proxy that the resolve blit copies into _resolve[i] */
	/* (the K40's, 11-16) the pass's visibilityResultBuffer, the mode and offset set last, the pass's number */
	id _visibility;
	NSUInteger _visMode, _visOffset;
	unsigned _pass;
	unsigned _colorCount;
	float _clearColor[4];
	BOOL _clears;
	/* (the K40's, 11-16) each colour attachment's own clear colour, and which of them clear (bit i: attachment i);
	 * _clearColor/_clears are the first cleared one's, for a library without RWA_DRAW_CLEAR_EACH */
	float _clearColors[8][4];
	unsigned _clearMask;
	/* (the K40's, 11-16) MTLDepthClipModeClamp; and the depth attachment's store action (-setDepthStoreAction: may
	 * set it after the descriptor's), DontCare letting the GPU skip writing it out at the pass's end */
	BOOL _depthClamp;
	NSUInteger _depthStore, _stencilStore;
	BOOL _depthNamed, _stencilNamed;
	id _depth;
	id _depthResolve;
	id _depthStencilState;
	float _clearDepth;
	unsigned _clearStencil;
	BOOL _clearsDepth, _clearsStencil;
	unsigned _stencilReference[2];
	float _depthRange[2];
	BOOL _hasDepthRange;
	float _viewport[4];
	BOOL _hasViewport;
	unsigned _cullMode, _frontCCW, _fillLines;      /* (the K40's) -setCullMode: and its kin */
	unsigned _scissor[4];
	BOOL _hasScissor;
	float _blendColor[4];                           /* (the K40's) blend colour, depth bias */
	float _depthBias[3];
	id _pendingIndirect;                            /* (the K40's) the indirect draw being recorded */
	NSUInteger _pendingIndirectOffset;
	id _vertexBuffers[RW_MAX_BUFFERS];
	NSUInteger _vertexBufferOffsets[RW_MAX_BUFFERS];
	id _fragmentBuffers[RW_MAX_BUFFERS];
	NSUInteger _fragmentBufferOffsets[RW_MAX_BUFFERS];
	id _fragmentTextures[RW_MAX_BUFFERS];
	id _fragmentSamplers[RW_MAX_BUFFERS];
	unsigned _vertexBufferCount, _fragmentBufferCount;
	unsigned _fragmentTextureCount, _fragmentSamplerCount;
	id _vertexTextures[RW_MAX_BUFFERS];             /* (the K40's) the vertex stage's, as the fragment's */
	id _vertexSamplers[RW_MAX_BUFFERS];
	unsigned _vertexTextureCount, _vertexSamplerCount;
	BOOL _complained;
	BOOL _drew, _ended;     /* (the K40's: a draw was recorded; -endEncoding has run) */
}

/* (the K40's) The texture a pass draws into for an attachment's texture, level, slice and depthPlane:
 * a view of that level and slice (-aliothAttachmentLevel:slice:), or the texture itself when it is all
 * of a 2D one. A 3D texture's plane is not served (the library refuses a 3D attachment by name). */
static id
alioth_attachment_texture(id texture, NSUInteger level, NSUInteger slice, NSUInteger plane)
{
	id view;

	if (texture == nil || ![texture isKindOfClass:[AliothMetalTexture class]]) {
		return texture;
	}
	if (plane != 0) {
		RW_ONCE("a pass into depth plane %lu of a 3D texture: not served here\n", (unsigned long)plane);
		return texture;
	}
	view = [(AliothMetalTexture *)texture aliothAttachmentLevel:level slice:slice];
	return view != nil ? view : texture;
}

/*
 * (the K40's, 11-16) MULTISAMPLE RESOLVED IN THE TILES. A pass whose multisample colour attachment ends in
 * MTLStoreActionMultisampleResolve -- the samples not wanted after it -- and does not load them: the draws render into
 * the one-sample resolve texture through a surface of the pass's sample count, so the GPU keeps the samples in its
 * tile memory and averages them into the resolve texture as each tile is written out (rwa_draw.tile_resolve_mask;
 * freedreno a6xx's resolve at the tile store, EXT_multisampled_render_to_texture's road). Until now the samples went
 * out to memory whole and a blit read them back: at 1125x2436 RGBA16Float x4 (System Check's metal.engine.screen)
 * ~88 MB written and read again every frame, then a flush of its own. Metal's own tile GPUs do the same with
 * memoryless multisample textures. Not for: a load (the samples are read), StoreAndMultisampleResolve (they are
 * kept), a resolve texture of another format or size or without MTLTextureUsageRenderTarget, a parallel pass
 * (its later sub-encoders load the earlier ones' samples -- the parallel encoder asks to store them), 3D planes.
 * Boot-arg metal_tile_resolve=0: the old road.
 */
enum { ALIOTH_TILE_NO, ALIOTH_TILE_DIRECT, ALIOTH_TILE_PROXY };

static int
alioth_tile_resolve_fits(MTLRenderPassColorAttachmentDescriptor *attachment)
{
	static dispatch_once_t once;
	static BOOL off, iosurfaces = YES, proxies;
	id texture = [attachment texture], resolve = [attachment resolveTexture];
	NSUInteger level = [attachment level], resolveLevel = [attachment resolveLevel];

	dispatch_once(&once, ^{
		char args[1024] = "";
		size_t len = sizeof(args) - 1;

		if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0) {
			off = strstr(args, "metal_tile_resolve=0") != NULL;
			/* (11-17: straight into IOSurfaces is the default again; 4 = the old road for them as 83f0925 had it,
			 * 3 = into a proxy then a blit as 78b7ef9 did -- a test road) */
			proxies = strstr(args, "metal_tile_resolve=3") != NULL;
			iosurfaces = strstr(args, "metal_tile_resolve=4") == NULL && !proxies;
		}
		if (off || !iosurfaces) {
			rw_print("metal_tile_resolve=%d: multisample resolves %s\n", off ? 0 : proxies ? 3 : 4, off ? "go through "
			    "memory and a blit" : proxies ? "in the tiles into a proxy for an IOSurface, then a blit (a test road)" :
			    "in the tiles, but into IOSurfaces through memory and a blit");
		}
	});
	if (off || mesa.draw_features == NULL || !(mesa.draw_features() & RWA_DRAW_TILE_RESOLVE) ||
	    [attachment storeAction] != MTLStoreActionMultisampleResolve || [attachment loadAction] == MTLLoadActionLoad ||
	    ![texture isKindOfClass:[AliothMetalTexture class]] || ![resolve isKindOfClass:[AliothMetalTexture class]] ||
	    [attachment depthPlane] != 0 || [attachment resolveDepthPlane] != 0) {
		return ALIOTH_TILE_NO;
	}
	if (!([texture sampleCount] > 1 && [resolve sampleCount] == 1 && [texture pixelFormat] == [resolve pixelFormat] &&
	    ([resolve usage] & MTLTextureUsageRenderTarget) != 0 &&
	    MAX([texture width] >> level, 1u) == MAX([resolve width] >> resolveLevel, 1u) &&
	    MAX([texture height] >> level, 1u) == MAX([resolve height] >> resolveLevel, 1u))) {
		return ALIOTH_TILE_NO;
	}
	/*
	 * (11-17) INTO AN IOSURFACE TOO, AGAIN. On 11-16 Flutter's on-screen pass resolved in the tiles into its drawable
	 * came out empty, and IOSurfaces were kept on the old road (83f0925). The cause was not the IOSurface: freedreno's
	 * hardware binning read Impeller's vertex positions from the wrong register (its vertex stages put the position
	 * last; fixed in the compiler library, 4d0fde0), and a pass resolved in the tiles is always binned. Since the fix
	 * (round b34): Flutter drawn, its frame test 91-100 a second against 74 on the old road, its GPU time a command
	 * buffer 4.5-6.1 ms against 9.6. metal_tile_resolve=4: IOSurfaces through memory and a blit as before; =3: a proxy.
	 */
	if ([(AliothMetalTexture *)resolve aliothImported]) {
		return iosurfaces ? ALIOTH_TILE_DIRECT : proxies ? ALIOTH_TILE_PROXY : ALIOTH_TILE_NO;
	}
	return ALIOTH_TILE_DIRECT;
}

- (instancetype)initWithAliothCommandBuffer:(AliothMetalCommandBuffer *)commandBuffer
				  descriptor:(MTLRenderPassDescriptor *)descriptor
{
	self = [super initWithCommandBuffer:commandBuffer];
	if (self == nil) {
		return nil;
	}
	_commandBuffer = commandBuffer;
	_recorder = commandBuffer;
	_visibility = [descriptor visibilityResultBuffer];
	_pass = [commandBuffer aliothNextPass];

	/* What the pass is drawing into, and whether it begins by clearing. Metal keeps this in
	 * the pass descriptor rather than in the pipeline, so it belongs to the encoder. */
	for (unsigned i = 0; i < 8; i++) {
		MTLRenderPassColorAttachmentDescriptor *attachment =
		    [[descriptor colorAttachments] objectAtIndexedSubscript:i];
		id texture = attachment != nil ? [attachment texture] : nil;

		if (texture == nil) {
			continue;
		}
		texture = alioth_attachment_texture(texture, [attachment level], [attachment slice],
						    [attachment depthPlane]);
		_color[i] = texture;
		_colorCount = i + 1;
		/*
		 * A resolve. The compiler library makes multisample attachments and renders
		 * into them (docs/metal.md 10.34), and the one-sample texture an application
		 * means to READ is the resolveTexture. (The K40, 2026-11-09: this driver
		 * resolved nothing and said so; now -endEncoding records the resolve after the
		 * pass's work, and the GPU does it at -commit, rwa_texture_resolve.) A resolve
		 * store action with no resolve texture is Metal's validation error; it is said
		 * and the attachment is stored.
		 */
		NSUInteger store = [attachment storeAction];

		if (store == MTLStoreActionMultisampleResolve ||
		    store == MTLStoreActionStoreAndMultisampleResolve) {
			if ([attachment resolveTexture] != nil) {
				_resolve[i] = alioth_attachment_texture([attachment resolveTexture],
				    [attachment resolveLevel], [attachment resolveSlice],
				    [attachment resolveDepthPlane]);
				int road = alioth_tile_resolve_fits(attachment);
				id proxy = road == ALIOTH_TILE_PROXY ?
				    [(AliothMetalDevice *)[commandBuffer device] aliothTileProxyLike:_resolve[i]] : nil;

				if (road == ALIOTH_TILE_DIRECT) {
					/* resolved in the tiles: the draws render into the resolve texture at the pass's
					 * sample count, and no resolve blit follows (alioth_tile_resolve_fits says why) */
					_msaa[i] = texture;
					_color[i] = _resolve[i];
					_resolve[i] = nil;
					_tileMask |= 1u << i;
					_tileSamples = (unsigned)[[attachment texture] sampleCount];
				} else if (proxy != nil) {
					/* resolved in the tiles into the proxy, which the resolve blit at -endEncoding copies
					 * into the drawable (_resolve[i] stays it) */
					_msaa[i] = texture;
					_color[i] = proxy;
					_tileMask |= 1u << i;
					_proxyMask |= 1u << i;
					_tileSamples = (unsigned)[[attachment texture] sampleCount];
				}
			} else {
				rw_print("colour attachment %u asks for a multisample resolve "
				         "(storeAction %lu) with no resolveTexture; the attachment is "
				         "stored and nothing is resolved\n", i, (unsigned long)store);
			}
		}
		/* (the K40's, 11-16) every attachment's own load action and colour: only attachment 0's was read, and
		 * the library cleared EVERY colour attachment with it -- a G-buffer's normals cleared to the albedo's
		 * colour, an attachment that loads cleared anyway */
		if ([attachment loadAction] == MTLLoadActionClear) {
			MTLClearColor c = [attachment clearColor];

			_clearColors[i][0] = (float)c.red;
			_clearColors[i][1] = (float)c.green;
			_clearColors[i][2] = (float)c.blue;
			_clearColors[i][3] = (float)c.alpha;
			if (_clearMask == 0) {
				memcpy(_clearColor, _clearColors[i], sizeof(_clearColor));
			}
			_clearMask |= 1u << i;
			_clears = YES;
		}
	}
	/*
	 * The depth/stencil attachment, which is two descriptors over one texture: for
	 * MTLPixelFormatDepth32Float_Stencil8 an application sets the same texture on
	 * both, and for a depth-only format it sets only the first. So whichever of the
	 * two carries a texture is the attachment, and both carrying DIFFERENT textures is
	 * refused out loud -- a Gallium framebuffer has one zsbuf, and quietly taking the
	 * depth one would drop the stencil half of what was asked for.
	 *
	 * Each aspect keeps its own load action, because the one struct Metal has behind
	 * both descriptors holds clearDepth and clearStencil separately
	 * (MTLRenderPassAttachmentDescriptorPrivate) and a pass that clears the depth and
	 * loads the stencil is an ordinary pass.
	 */
	MTLRenderPassDepthAttachmentDescriptor *za = [descriptor depthAttachment];
	MTLRenderPassStencilAttachmentDescriptor *sa = [descriptor stencilAttachment];
	id ztex = [za texture];
	id stex = [sa texture];

	if (ztex != nil && stex != nil && ztex != stex) {
		rw_print("the depth attachment and the stencil attachment are two "
		         "different textures; one texture carries both aspects here, so this "
		         "pass is encoded with neither\n");
	} else {
		/* (the K40's) at its level and slice: a shadow cube's face is a slice */
		MTLRenderPassAttachmentDescriptor *zd = ztex != nil ? (MTLRenderPassAttachmentDescriptor *)za : sa;

		_depth = alioth_attachment_texture(ztex != nil ? ztex : stex, [zd level], [zd slice], [zd depthPlane]);
		if (ztex != nil && [za loadAction] == MTLLoadActionClear) {
			_clearDepth = (float)[za clearDepth];
			_clearsDepth = YES;
		}
		/* a depth resolve takes sample 0 (Gallium's blit of depth); Min and Max are said */
		if (ztex != nil && [za resolveTexture] != nil &&
		    ([za storeAction] == MTLStoreActionMultisampleResolve ||
		     [za storeAction] == MTLStoreActionStoreAndMultisampleResolve)) {
			_depthResolve = alioth_attachment_texture([za resolveTexture], [za resolveLevel],
			    [za resolveSlice], [za resolveDepthPlane]);
			/* (the K40's, 11-17) a memoryless one resolved: its samples in memory, not only in the tiles */
			if ([ztex respondsToSelector:@selector(aliothNoTileOnly)]) {
				[ztex aliothNoTileOnly];
			}
			if ([za depthResolveFilter] != MTLMultisampleDepthResolveFilterSample0) {
				RW_ONCE("a depth resolve asks for the minimum or maximum of the samples; "
					"this driver resolves depth to sample 0\n");
			}
		}
		if (stex != nil && [sa loadAction] == MTLLoadActionClear) {
			_clearStencil = (unsigned)[sa clearStencil];
			_clearsStencil = YES;
		}
		/* (the K40's, 11-16) the store actions, for -endEncoding's discard, and which aspects the pass named */
		_depthStore = ztex != nil ? [za storeAction] : MTLStoreActionDontCare;
		_stencilStore = stex != nil ? [sa storeAction] : MTLStoreActionDontCare;
		_depthNamed = ztex != nil;
		_stencilNamed = stex != nil;
	}
	alioth_pass_census(descriptor, _tileMask);
	return self;
}

- (id)device { return [_commandBuffer device]; }

- (void)aliothSetRecorder:(id)recorder { _recorder = recorder != nil ? recorder : _commandBuffer; }

/* (the K40's) retained, as Metal's encoder does (the compute encoder says why) */
- (void)setRenderPipelineState:(id)state
{
	if (state != _pipeline) {
		[_pipeline release];
		_pipeline = [state retain];
	}
}

- (void)dealloc
{
	[_pipeline release];
	[super dealloc];
}

/*
 * One table, two meanings, and the offset is no longer thrown away.
 *
 * Metal keeps vertex streams and the vertex stage's [[buffer(n)]] arguments in the SAME
 * table, and which an index is depends on the pipeline's vertex descriptor -- which may
 * not even be set yet when this is called. So the offset is RECORDED here and judged at
 * the draw: for a stream it is Metal's own `offset:` and goes to the library, and for a
 * buffer argument it is still unimplemented and the draw says so by name, having the
 * pipeline's own mask to tell the two apart. Dropping it here is what would draw the
 * wrong mesh out of a buffer that holds several.
 */
- (void)setVertexBuffer:(id)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (index >= RW_MAX_BUFFERS) {
		rw_print("vertex buffer %lu is past this driver's limit of %u\n",
		         (unsigned long)index, RW_MAX_BUFFERS);
		_complained = YES;
		return;
	}
	_vertexBuffers[index] = buffer;
	_vertexBufferOffsets[index] = offset;
	if (index + 1 > _vertexBufferCount) {
		_vertexBufferCount = (unsigned)index + 1;
	}
}

/*
 * And the fragment stage's table, which is now the same shape as the vertex one: the
 * offset is RECORDED and judged at the draw rather than refused here.
 *
 * It used to be refused on the spot, because the contract bound whole buffers and
 * ignoring an offset would read the wrong bytes quietly. An ARGUMENT BUFFER is bound
 * through this very call with an offset of its own -- Metal lets one allocation hold many
 * encodings and the offset is which one -- and whether index n is a set or a plain buffer
 * argument is the pipeline's answer and may not be known yet when this is called. So the
 * draw decides: a set takes the offset, a buffer argument with a non-zero offset is still
 * refused there, by name.
 */
- (void)setFragmentBuffer:(id)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (index >= RW_MAX_BUFFERS) {
		rw_print("fragment buffer %lu is past this driver's limit of %u\n",
		         (unsigned long)index, RW_MAX_BUFFERS);
		_complained = YES;
		return;
	}
	_fragmentBuffers[index] = buffer;
	_fragmentBufferOffsets[index] = offset;
	if (index + 1 > _fragmentBufferCount) {
		_fragmentBufferCount = (unsigned)index + 1;
	}
}

/* (the K40's, 11-16) the bytes in the command buffer's upload area, not a buffer of their own (-aliothUpload:...) */
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
	NSUInteger offset = 0;
	id buffer = [_commandBuffer aliothUpload:bytes length:length offset:&offset];

	if (buffer != nil) {
		[self setVertexBuffer:buffer offset:offset atIndex:index];
	}
}

- (void)setFragmentBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
	NSUInteger offset = 0;
	id buffer = [_commandBuffer aliothUpload:bytes length:length offset:&offset];

	if (buffer != nil) {
		[self setFragmentBuffer:buffer offset:offset atIndex:index];
	}
}

- (void)setFragmentTexture:(id)texture atIndex:(NSUInteger)index
{
	if (index >= RW_MAX_BUFFERS) {
		return;
	}
	_fragmentTextures[index] = texture;
	if (index + 1 > _fragmentTextureCount) {
		_fragmentTextureCount = (unsigned)index + 1;
	}
}

- (void)setFragmentSamplerState:(id)sampler atIndex:(NSUInteger)index
{
	if (index >= RW_MAX_BUFFERS) {
		return;
	}
	_fragmentSamplers[index] = sampler;
	if (index + 1 > _fragmentSamplerCount) {
		_fragmentSamplerCount = (unsigned)index + 1;
	}
}

/*
 * The viewport, of which exactly one half is served and the other half is declined, and the
 * split is the contract's: rwa_draw carries znear and zfar and carries no rectangle, because
 * the library's draw always covers the whole attachment.
 *
 * The depth range half is not a convenience either. It is the only thing in Metal that moves
 * a quad in z through this driver -- the generated vertex stage puts all four corners at
 * clip z = 0, and Metal's NDC z starts at 0 on the near plane, so the window depth of what
 * is drawn is znear exactly. Without it every draw here would be at depth 0 and no depth
 * test could ever be measured on the device.
 *
 * The rectangle half says so once, as it did before: a viewport silently ignored draws the
 * right triangle in the wrong place.
 */
- (void)setViewport:(MTLViewport)viewport
{
	id<MTLTexture> first = _colorCount > 0 ? _color[0] : _depth;
	NSUInteger w = [first width], h = [first height];

	/* (the K40's) the rectangle is carried now (rwa_draw.viewport); the whole attachment is sent as none, which
	 * is the draw every caller before the rectangle existed made */
	_hasViewport = viewport.originX != 0.0 || viewport.originY != 0.0 || (NSUInteger)viewport.width != w ||
	    (NSUInteger)viewport.height != h;
	_viewport[0] = (float)viewport.originX;
	_viewport[1] = (float)viewport.originY;
	_viewport[2] = (float)viewport.width;
	_viewport[3] = (float)viewport.height;
	_depthRange[0] = (float)viewport.znear;
	_depthRange[1] = (float)viewport.zfar;
	_hasDepthRange = YES;
}
/* (the K40's) The rasterizer state, recorded like everything else and drawn with (rwa_draw's cull_mode, front_ccw,
 * scissor, fill_lines); they were ignored, and SceneKit and SpriteKit set all four. A scissor of the whole
 * attachment is no scissor. */
- (void)setScissorRect:(MTLScissorRect)rect
{
	id first = _colorCount != 0 ? _color[0] : _depth;
	BOOL whole = first != nil && rect.x == 0 && rect.y == 0 && rect.width >= [first width] &&
	    rect.height >= [first height];

	_scissor[0] = (unsigned)rect.x;
	_scissor[1] = (unsigned)rect.y;
	_scissor[2] = (unsigned)MIN(rect.width, UINT32_MAX);
	_scissor[3] = (unsigned)MIN(rect.height, UINT32_MAX);
	_hasScissor = !whole;
}
- (void)setCullMode:(NSUInteger)mode                  { _cullMode = mode <= MTLCullModeBack ? (unsigned)mode : 0; }
- (void)setFrontFacingWinding:(NSUInteger)winding     { _frontCCW = winding == MTLWindingCounterClockwise; }
- (void)setTriangleFillMode:(NSUInteger)mode          { _fillLines = mode == MTLTriangleFillModeLines; }

/* The depth/stencil state, recorded like the pipeline state: nothing runs at encode time,
 * so what a draw tests against is whatever was bound when that draw was encoded. A state
 * from another driver -- or nil, which is Metal's "no test, no write" -- is passed on as
 * nil, and the library draws with its own zeroed state, which is the same thing. */
- (void)setDepthStencilState:(id)state
{
	if (state != nil && ![state isKindOfClass:[AliothMetalDepthStencilState class]]) {
		rw_print("this depth/stencil state is a %s and not one of ours, so "
		         "it cannot be bound; this pass draws with no depth test\n",
		         class_getName(object_getClass(state)));
		state = nil;
	}
	_depthStencilState = state;
}
/* (the K40's) the blend colour, for the pipelines whose factors are BlendColor / BlendAlpha (rwa_draw.blend_color) */
- (void)setBlendColorRed:(float)r green:(float)g blue:(float)b alpha:(float)a
{
	_blendColor[0] = r;
	_blendColor[1] = g;
	_blendColor[2] = b;
	_blendColor[3] = a;
}

- (void)recordDraw:(NSUInteger)primitive
       vertexStart:(NSUInteger)start
	     count:(NSUInteger)count
       indexBuffer:(id)indexBuffer
	 indexType:(NSUInteger)indexType
       indexOffset:(NSUInteger)indexOffset
	baseVertex:(NSInteger)baseVertex
     instanceCount:(NSUInteger)instances
      baseInstance:(NSUInteger)baseInstance
{
	AliothMetalWork *work = [[AliothMetalWork alloc] init];

	if (_pipeline == nil || (_colorCount == 0 && _depth == nil)) {
		rw_print("this draw has %s and is dropped\n",
		         _pipeline == nil ? "no pipeline state" : "nothing to draw into");
		[work release];
		return;
	}
	/*
	 * What the contract carries in 32 bits and Metal hands over in 64. These are not
	 * limits of this driver's choosing: `index_bias` in Gallium is a signed int and
	 * instance counts there are unsigned, so a number that does not fit is a number
	 * that would be recorded as a DIFFERENT number -- a base vertex of 2^32 as 0, and
	 * an instance count of 2^32 + 3 as 3. Saying so is the only answer that is not a
	 * wrong picture.
	 */
	if (baseVertex < INT32_MIN || baseVertex > INT32_MAX || instances > UINT32_MAX ||
	    baseInstance > UINT32_MAX || count > UINT32_MAX || start > UINT32_MAX) {
		rw_print("this draw does not fit the contract's 32 bits (count %lu, "
		         "start %lu, base vertex %ld, %lu instances from %lu) and is dropped "
		         "rather than wrapped\n", (unsigned long)count, (unsigned long)start,
		         (long)baseVertex, (unsigned long)instances, (unsigned long)baseInstance);
		[work release];
		return;
	}
	/* Said at the draw and not at the pass, because it is the pipeline that knows:
	 * Metal drops a [[depth]] write when there is no depth attachment, and so does
	 * this -- but a caller measuring such a shader would otherwise be left reading a
	 * colour attachment that holds its clear value and nothing else. */
	if ([_pipeline writesDepth] && _depth == nil && !_complained) {
		rw_print("this pipeline's fragment shader stores to [[depth]] and "
		         "this pass has no depth attachment, so those writes go nowhere\n");
		_complained = YES;
	}
	work->render = _pipeline;
	work->colorCount = _colorCount;
	for (unsigned i = 0; i < _colorCount; i++) {
		work->color[i] = _color[i];
	}
	work->tileMask = _tileMask;
	work->tileSamples = _tileSamples;
	work->clears = _clears;
	for (unsigned i = 0; i < 4; i++) {
		work->clearColor[i] = _clearColor[i];
	}
	work->clearMask = _clearMask;
	memcpy(work->clearColors, _clearColors, sizeof(work->clearColors));
	work->depthClamp = _depthClamp;
	work->depth = _depth;
	work->depthStencilState = _depthStencilState;
	work->clearDepth = _clearDepth;
	work->clearStencil = _clearStencil;
	work->clearsDepth = _clearsDepth;
	work->clearsStencil = _clearsStencil;
	work->stencilReference[0] = _stencilReference[0];
	work->stencilReference[1] = _stencilReference[1];
	work->depthRange[0] = _depthRange[0];
	work->depthRange[1] = _depthRange[1];
	work->hasDepthRange = _hasDepthRange;
	work->hasViewport = _hasViewport;
	for (unsigned i = 0; i < 4; i++) {
		work->viewport[i] = _viewport[i];
		work->scissor[i] = _scissor[i];
	}
	work->hasScissor = _hasScissor;
	work->cullMode = _cullMode;
	work->frontCCW = _frontCCW;
	work->fillLines = _fillLines;
	memcpy(work->blendColor, _blendColor, sizeof(work->blendColor));
	memcpy(work->depthBias, _depthBias, sizeof(work->depthBias));
	/* (the K40's) an indirect draw's arguments: read at -commit, when what wrote them is done (-runDraw) */
	work->indirectBuffer = _pendingIndirect;
	work->indirectOffset = _pendingIndirectOffset;
	_pendingIndirect = nil;
	work->primitive = (unsigned)primitive;
	work->vertexStart = (unsigned)start;
	work->vertexCount = (unsigned)count;
	work->indexBuffer = indexBuffer;
	work->indexType = (unsigned)indexType;
	work->indexBufferOffset = indexOffset;
	work->baseVertex = (int)baseVertex;
	work->instanceCount = (unsigned)instances;
	work->baseInstance = (unsigned)baseInstance;
	work->vertexBufferCount = _vertexBufferCount;
	for (unsigned i = 0; i < _vertexBufferCount; i++) {
		work->vertexBuffers[i] = _vertexBuffers[i];
		work->vertexBufferOffsets[i] = (size_t)_vertexBufferOffsets[i];
	}
	work->count = _fragmentBufferCount;
	for (unsigned i = 0; i < _fragmentBufferCount; i++) {
		work->buffers[i] = _fragmentBuffers[i];
		work->bufferOffsets[i] = (size_t)_fragmentBufferOffsets[i];
	}
	work->textureCount = _fragmentTextureCount;
	for (unsigned i = 0; i < _fragmentTextureCount; i++) {
		work->textures[i] = _fragmentTextures[i];
	}
	work->samplerCount = _fragmentSamplerCount;
	for (unsigned i = 0; i < _fragmentSamplerCount; i++) {
		work->samplers[i] = _fragmentSamplers[i];
	}
	work->vertexTextureCount = _vertexTextureCount;
	for (unsigned i = 0; i < _vertexTextureCount; i++) {
		work->vertexTextures[i] = _vertexTextures[i];
	}
	work->vertexSamplerCount = _vertexSamplerCount;
	for (unsigned i = 0; i < _vertexSamplerCount; i++) {
		work->vertexSamplers[i] = _vertexSamplers[i];
	}
	[_recorder recordWork:work];
	[work release];
	_drew = YES;
	/* (the K40's) the pass's load actions belong to its FIRST draw: every draw is its own rwa_render_draw, and
	 * one that carried the clears again cleared what the draws before it had drawn -- the depth buffer included,
	 * so a farther triangle drawn later covered a nearer one (System Check's metal.depth), and a pass of many
	 * sprites would have kept only the last. */
	_clears = NO;
	_clearMask = 0;
	_clearsDepth = NO;
	_clearsStencil = NO;
}

- (void)drawPrimitives:(NSUInteger)primitive
	   vertexStart:(NSUInteger)start
	   vertexCount:(NSUInteger)count
{
	[self recordDraw:primitive vertexStart:start count:count indexBuffer:nil indexType:0
	     indexOffset:0 baseVertex:0 instanceCount:1 baseInstance:0];
}

- (void)drawPrimitives:(NSUInteger)primitive
	   vertexStart:(NSUInteger)start
	   vertexCount:(NSUInteger)count
	 instanceCount:(NSUInteger)instances
{
	[self recordDraw:primitive vertexStart:start count:count indexBuffer:nil indexType:0
	     indexOffset:0 baseVertex:0 instanceCount:instances baseInstance:0];
}

/*
 * The rest of what MTLRenderCommandEncoder requires. Each is here for the reason the
 * device's own 44 were: a selector that is absent aborts the caller, and an application's
 * encoder sends a good many of these without thinking about it.
 *
 * The division is deliberate. A form that can be served by the single-binding path forwards
 * to it. A form that cannot be served -- the INDIRECT draws, whose whole argument list is
 * read out of a buffer the GPU may be writing -- DECLINES out loud, because drawing the
 * wrong primitives is worse than drawing none. A form that is merely state we do not vary
 * yet (store actions: we always store; residency: everything is resident) is a no-op, and
 * that is said here rather than guessed at by the next reader.
 */
- (void)setVertexBuffers:(const id *)buffers
		 offsets:(const NSUInteger *)offsets
	       withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setVertexBuffer:buffers[i] offset:offsets[i] atIndex:range.location + i];
	}
}

- (void)setFragmentBuffers:(const id *)buffers
		   offsets:(const NSUInteger *)offsets
		 withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setFragmentBuffer:buffers[i] offset:offsets[i] atIndex:range.location + i];
	}
}

/* The offset alone, which an application changes between draws out of one buffer. It is
 * the same table entry -setVertexBuffer:offset:atIndex: filled, so it is the same field:
 * for a stream the library honours it, and for a buffer argument the draw says it cannot
 * (it has the pipeline's mask and this method has not). */
- (void)setVertexBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (index >= RW_MAX_BUFFERS) {
		return;
	}
	_vertexBufferOffsets[index] = offset;
	if (index + 1 > _vertexBufferCount) {
		_vertexBufferCount = (unsigned)index + 1;
	}
}

/* The same for the fragment stage, and now with the same answer as the vertex one: the
 * offset is recorded against the index already bound there, and the draw judges it. An
 * application that moves an argument buffer's offset between draws -- which is the
 * ordinary way to walk a table of encodings -- is doing nothing this driver has to
 * refuse. */
- (void)setFragmentBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (index >= RW_MAX_BUFFERS) {
		return;
	}
	_fragmentBufferOffsets[index] = offset;
	if (index + 1 > _fragmentBufferCount) {
		_fragmentBufferCount = (unsigned)index + 1;
	}
}

/*
 * (the K40's) The vertex stage's textures and samplers, kept as the fragment stage's are and handed to the library in
 * rwa_draw.vertex, which has had room for them all along. Until 11-09 they were dropped here ("the contract binds
 * textures to the fragment stage only"), and a vertex shader that reads a texture had its draw refused: MapKit's
 * labels with a halo (GlyphWithNormalHalo's vertex function reads texture 7), 8 to 22 refusals in each run's map test.
 */
- (void)setVertexTexture:(id)texture atIndex:(NSUInteger)index
{
	if (index >= RW_MAX_BUFFERS) {
		return;
	}
	_vertexTextures[index] = texture;
	if (index + 1 > _vertexTextureCount) {
		_vertexTextureCount = (unsigned)index + 1;
	}
}
- (void)setVertexTextures:(const id *)textures withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setVertexTexture:textures[i] atIndex:range.location + i];
	}
}
- (void)setVertexSamplerState:(id)sampler atIndex:(NSUInteger)index
{
	if (index >= RW_MAX_BUFFERS) {
		return;
	}
	_vertexSamplers[index] = sampler;
	if (index + 1 > _vertexSamplerCount) {
		_vertexSamplerCount = (unsigned)index + 1;
	}
}
- (void)setVertexSamplerState:(id)sampler
		  lodMinClamp:(float)lodMin
		  lodMaxClamp:(float)lodMax
		      atIndex:(NSUInteger)index
{
	/* (the K40's, 11-16) the binding's own lod range: a sampler made for it (-aliothWithLodMin:max:) */
	if ([sampler isKindOfClass:[AliothMetalSampler class]]) {
		sampler = [(AliothMetalSampler *)sampler aliothWithLodMin:lodMin max:lodMax];
	}
	[self setVertexSamplerState:sampler atIndex:index];
}
- (void)setVertexSamplerStates:(const id *)samplers withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setVertexSamplerState:samplers[i] atIndex:range.location + i];
	}
}
- (void)setFragmentTextures:(const id *)textures withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setFragmentTexture:textures[i] atIndex:range.location + i];
	}
}
- (void)setFragmentSamplerState:(id)sampler
		    lodMinClamp:(float)lodMin
		    lodMaxClamp:(float)lodMax
			atIndex:(NSUInteger)index
{
	if ([sampler isKindOfClass:[AliothMetalSampler class]]) {
		sampler = [(AliothMetalSampler *)sampler aliothWithLodMin:lodMin max:lodMax];
	}
	[self setFragmentSamplerState:sampler atIndex:index];
}
- (void)setFragmentSamplerStates:(const id *)samplers withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setFragmentSamplerState:samplers[i] atIndex:range.location + i];
	}
}

- (void)drawPrimitives:(NSUInteger)primitive
	   vertexStart:(NSUInteger)start
	   vertexCount:(NSUInteger)count
	 instanceCount:(NSUInteger)instances
	  baseInstance:(NSUInteger)base
{
	[self recordDraw:primitive vertexStart:start count:count indexBuffer:nil indexType:0
	     indexOffset:0 baseVertex:0 instanceCount:instances baseInstance:base];
}

/*
 * Indexed drawing, which is what every drawing call in a real application is. All three
 * direct forms are one call here, because that is what they are in Metal: the shorter two
 * are the longest with instanceCount 1, baseVertex 0 and baseInstance 0, and Metal's own
 * header documents them that way (the parameter lists are identical as far as they go).
 *
 * Nothing is checked here except what the LIBRARY cannot check: that there is an index
 * buffer at all, and that it is one of ours (its Gallium resource is what the draw needs,
 * and a buffer allocated on the kernel path has none -- -mesaBuffer is nil for it, and
 * nil in the draw would read as "not indexed", which is the vertices in the wrong order).
 * The index type, the offset against the index size, the count against the buffer's
 * length and the indices against the quad are all refused BY NAME in air_metal.c, and
 * that refusal reaches the application as the command buffer's NSError, with the numbers
 * in it. Two readers of the same rule is how the two drift apart.
 */
- (void)drawIndexedPrimitives:(NSUInteger)primitive
		   indexCount:(NSUInteger)count
		    indexType:(NSUInteger)type
		  indexBuffer:(id)buffer
	    indexBufferOffset:(NSUInteger)offset
		instanceCount:(NSUInteger)instances
		   baseVertex:(NSInteger)baseVertex
		 baseInstance:(NSUInteger)baseInstance
{
	if (buffer == nil) {
		rw_print("an indexed draw with no index buffer is refused rather "
		         "than drawn as if the indices were 0, 1, 2, ...\n");
		return;
	}
	[self recordDraw:primitive vertexStart:0 count:count indexBuffer:buffer
		indexType:type indexOffset:offset baseVertex:baseVertex
	    instanceCount:instances baseInstance:baseInstance];
}
- (void)drawIndexedPrimitives:(NSUInteger)primitive
		   indexCount:(NSUInteger)count
		    indexType:(NSUInteger)type
		  indexBuffer:(id)buffer
	    indexBufferOffset:(NSUInteger)offset
{
	[self drawIndexedPrimitives:primitive indexCount:count indexType:type
			indexBuffer:buffer indexBufferOffset:offset instanceCount:1
			 baseVertex:0 baseInstance:0];
}
- (void)drawIndexedPrimitives:(NSUInteger)primitive
		   indexCount:(NSUInteger)count
		    indexType:(NSUInteger)type
		  indexBuffer:(id)buffer
	    indexBufferOffset:(NSUInteger)offset
		instanceCount:(NSUInteger)instances
{
	[self drawIndexedPrimitives:primitive indexCount:count indexType:type
			indexBuffer:buffer indexBufferOffset:offset
		      instanceCount:instances baseVertex:0 baseInstance:0];
}

/*
 * The INDIRECT forms: the draw's whole argument list out of a buffer, MTLDrawPrimitives-
 * IndirectArguments (vertexCount, instanceCount, vertexStart, baseInstance) or MTLDraw-
 * IndexedPrimitivesIndirectArguments (indexCount, instanceCount, indexStart, baseVertex,
 * baseInstance), 32-bit words at an offset.
 *
 * They declined, because the point of an indirect draw is a count the GPU writes and a count
 * read at ENCODE time would be the wrong one. (The K40, 2026-11-09:) they are recorded with
 * the buffer and read at -commit instead, when the work before them in the command buffer
 * has been finished on the GPU (-runDraw), so a count a kernel wrote earlier is the count
 * drawn; the draw then takes the same validated road as any other.
 */
- (void)drawPrimitives:(NSUInteger)primitive
	indirectBuffer:(id)indirectBuffer
  indirectBufferOffset:(NSUInteger)offset
{
	if (indirectBuffer == nil) {
		return;
	}
	_pendingIndirect = indirectBuffer;
	_pendingIndirectOffset = offset;
	[self recordDraw:primitive vertexStart:0 count:1 indexBuffer:nil indexType:0
	     indexOffset:0 baseVertex:0 instanceCount:1 baseInstance:0];
	_pendingIndirect = nil;
}
- (void)drawIndexedPrimitives:(NSUInteger)primitive
		    indexType:(NSUInteger)type
		  indexBuffer:(id)buffer
	    indexBufferOffset:(NSUInteger)offset
	       indirectBuffer:(id)indirectBuffer
	 indirectBufferOffset:(NSUInteger)indirectOffset
{
	if (indirectBuffer == nil || buffer == nil) {
		return;
	}
	_pendingIndirect = indirectBuffer;
	_pendingIndirectOffset = indirectOffset;
	[self recordDraw:primitive vertexStart:0 count:1 indexBuffer:buffer indexType:type
	     indexOffset:offset baseVertex:0 instanceCount:1 baseInstance:0];
	_pendingIndirect = nil;
}

/* Raster state the contract does not carry yet. Collected here with one line each so that
 * the next person can see at a glance what the draw ignores. */
- (void)setViewports:(const MTLViewport *)viewports count:(NSUInteger)count
{
	if (count > 1 && !_complained) {
		rw_print("%lu viewports are not implemented; the first one is "
		         "taken\n", (unsigned long)count);
		_complained = YES;
	}
	if (count >= 1 && viewports != NULL) {
		[self setViewport:viewports[0]];
	}
}
- (void)setScissorRects:(const MTLScissorRect *)rects count:(NSUInteger)count
{
	/* one viewport here, so the first rectangle (as -setViewports:count: takes the first viewport) */
	if (rects != NULL && count != 0) {
		[self setScissorRect:rects[0]];
	}
}
/* MTLDepthClipModeClip is what the library's rasterizer state does (depth_clip_near and
 * _far are both on); MTLDepthClipModeClamp, which keeps a primitive outside the depth range
 * and clamps its z instead, is a different picture and the contract has nowhere to ask for
 * it. Said once rather than ignored. */
/* (the K40's, 11-16) MTLDepthClipModeClamp: fragments beyond the near and far planes are kept and their depth clamped
 * to the range (a shadow map's casters behind the light's near plane) -- Gallium's depth_clip_near/far off and
 * depth_clamp on, rwa_draw.depth_clamp (a library with RWA_DRAW_DEPTH_CLAMP). It was said and clipped until then. */
- (void)setDepthClipMode:(NSUInteger)mode
{
	_depthClamp = mode == MTLDepthClipModeClamp;
	if (_depthClamp && !(mesa.draw_features != NULL && (mesa.draw_features() & RWA_DRAW_DEPTH_CLAMP)) &&
	    !_complained) {
		rw_print("MTLDepthClipModeClamp needs a compiler library with depth clamping; this pass clips "
		         "against the depth range instead of clamping to it\n");
		_complained = YES;
	}
}
/* (the K40's) Gallium's polygon offset, number for number (rwa_draw.depth_bias): a shadow map's bias */
- (void)setDepthBias:(float)bias slopeScale:(float)scale clamp:(float)clamp
{
	_depthBias[0] = bias;
	_depthBias[1] = scale;
	_depthBias[2] = clamp;
}
/* The stencil reference, which Metal keeps on the encoder and not in the state object, so
 * it is recorded with the draw like the clear colour. */
- (void)setStencilReferenceValue:(uint32_t)value
{
	_stencilReference[0] = value;
	_stencilReference[1] = value;
}
- (void)setStencilFrontReferenceValue:(uint32_t)front backReferenceValue:(uint32_t)back
{
	_stencilReference[0] = front;
	_stencilReference[1] = back;
}
/* (the K40's, 11-16) a step in the buffer's order (AliothMetalQuery says the rest) */
- (void)setVisibilityResultMode:(NSUInteger)mode offset:(NSUInteger)offset
{
	if (mode != 0 && _visibility == nil) {
		RW_ONCE("visibility results asked for in a pass with no visibilityResultBuffer (Metal's validation error); "
			"nothing is counted\n");
		return;
	}
	if (mode == _visMode && (mode == 0 || offset == _visOffset)) {
		return;
	}
	AliothMetalQuery *q = [[AliothMetalQuery alloc] init];

	q->mode = mode;
	q->offset = offset;
	q->buffer = [_visibility retain];
	q->pass = _pass;
	[_recorder recordBlit:q];
	[q release];
	_visMode = mode;
	_visOffset = offset;
}
- (void)setVertexAmplificationCount:(NSUInteger)count viewMappings:(const void *)mappings
{
	(void)count; (void)mappings;
}

/*
 * Colour attachments are always stored, so their store action records nothing: keeping the
 * contents is a superset of every store action Metal has (DontCare only permits leaving them
 * undefined).
 *
 * (The K40's, 11-16) The DEPTH/STENCIL attachment's DontCare is honoured: at -endEncoding the
 * pass records a discard, and the GPU then skips writing the attachment out of its tile memory
 * at the pass's end (Gallium's invalidate_resource, freedreno's batch->resolve) -- for a
 * full-screen Depth32Float, 11 MB written and later read back per pass for nothing. Not when
 * the pass resolves the depth (the resolve reads what is stored), not for a sub-encoder of a
 * parallel pass (the next sub-encoder draws on), and not for an IOSurface's texture.
 */
- (void)setColorStoreAction:(NSUInteger)action atIndex:(NSUInteger)index
{
	(void)action; (void)index;
}
/* (the K40's, 11-16) a store action given late (MTLStoreActionUnknown at the start) counts for -endEncoding's discard */
- (void)setDepthStoreAction:(NSUInteger)action                 { _depthStore = action; }
- (void)setStencilStoreAction:(NSUInteger)action               { _stencilStore = action; }
- (void)setColorStoreActionOptions:(NSUInteger)options atIndex:(NSUInteger)index
{
	(void)options; (void)index;
}
- (void)setDepthStoreActionOptions:(NSUInteger)options         { (void)options; }
- (void)setStencilStoreActionOptions:(NSUInteger)options       { (void)options; }

/* Residency: every allocation here is resident for its lifetime, so there is nothing to
 * make resident. */
/*
 * RESIDENCY, which on this driver is nothing to arrange, and that is worth saying rather
 * than implementing in silence.
 *
 * In Metal these calls exist because an argument buffer holds raw handles: the GPU reads
 * them, so the resources they name have to be made resident separately. Here every member
 * of every set is bound explicitly from the encoder's record (air_metal.h), so a resource
 * that is encoded is bound and a resource that is not encoded is a refusal at the draw --
 * there is no third state for residency to be about. What the application still owes is
 * what Metal makes it owe: keeping the resource alive, and this driver turns a resource
 * destroyed after it was encoded into a sentence rather than a read of freed memory.
 */
- (void)useResource:(id)resource usage:(NSUInteger)usage stages:(NSUInteger)stages
{
	(void)resource; (void)usage; (void)stages;
}
- (void)useResource:(id)resource usage:(NSUInteger)usage
{
	(void)resource; (void)usage;
	RW_ONCE("-useResource: is a no-op here: every member of an argument "
		"buffer is bound explicitly from what the encoder recorded, so there is no "
		"residency to arrange and no handle for the GPU to follow\n");
}
- (void)useResources:(const id *)resources count:(NSUInteger)count usage:(NSUInteger)usage
{
	(void)resources; (void)count; (void)usage;
}
- (void)useResources:(const id *)resources
	       count:(NSUInteger)count
	       usage:(NSUInteger)usage
	      stages:(NSUInteger)stages
{
	(void)resources; (void)count; (void)usage; (void)stages;
}
- (void)useHeap:(id)heap
{
	(void)heap;
	RW_ONCE("-useHeap: is a no-op here, for -useResource:'s reason: a heap's allocations are "
		"each resident for their lifetime\n");
}
- (void)useHeap:(id)heap stages:(NSUInteger)stages             { (void)heap; (void)stages; }
- (void)useHeaps:(const id *)heaps count:(NSUInteger)count     { (void)heaps; (void)count; }
- (void)useHeaps:(const id *)heaps count:(NSUInteger)count stages:(NSUInteger)stages
{
	(void)heaps; (void)count; (void)stages;
}

/*
 * THE REST OF WHAT <MTLRenderCommandEncoder> AND <MTLRenderCommandEncoderSPI> REQUIRE.
 *
 * 125 + 34 required methods between them, read out of the cache rather than the runtime
 * (MTLRenderCommandEncoderSPI is declared in AGXMetalA11.bundle, so no process on this
 * phone has it; tools/metal/owes.py does the subtraction). 48 of them had no answer
 * anywhere in this chain before this section, and an answer is the difference between a
 * daemon that keeps running and one launchd restarts for ever.
 *
 * Each one either serves, or refuses and says so once. Nothing here claims.
 */

/* Served, by forwarding: Metal's own shorthands for what this encoder already does. */
- (void)setFragmentTexture:(id)texture
	   atTextureIndex:(NSUInteger)textureIndex
	     samplerState:(id)sampler
	   atSamplerIndex:(NSUInteger)samplerIndex
{
	[self setFragmentTexture:texture atIndex:textureIndex];
	[self setFragmentSamplerState:sampler atIndex:samplerIndex];
}
- (void)setFragmentSamplerStates:(const id *)samplers
		    lodMinClamps:(const float *)lodMin
		    lodMaxClamps:(const float *)lodMax
		       withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setFragmentSamplerState:samplers[i] lodMinClamp:lodMin[i]
				  lodMaxClamp:lodMax[i] atIndex:range.location + i];
	}
}
- (void)setVertexSamplerStates:(const id *)samplers
		  lodMinClamps:(const float *)lodMin
		  lodMaxClamps:(const float *)lodMax
		     withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setVertexSamplerState:samplers[i] lodMinClamp:lodMin[i]
				lodMaxClamp:lodMax[i] atIndex:range.location + i];
	}
}
/* The SPI spelling of -setDepthClipMode:, which already says what it cannot do. */
- (void)setDepthClipModeSPI:(NSUInteger)mode { [self setDepthClipMode:mode]; }

/*
 * Served by construction, which is a different thing from ignored.
 *
 * A barrier and a fence both say "do not start this until that has finished". Everything
 * this driver submits goes to the kernel's single msm ring in the order it was committed,
 * and a command buffer's recorded work runs inside one -commit; there is no second queue
 * and no reordering, so the ordering a barrier asks for is already the only ordering there
 * is. If that ever stops being true -- a second ring, or work submitted from -endEncoding
 * -- these stop being correct, which is why it is written down here and not assumed.
 */
- (void)memoryBarrierWithScope:(NSUInteger)scope
		   afterStages:(NSUInteger)after
		  beforeStages:(NSUInteger)before
{
	(void)scope; (void)after; (void)before;
}
- (void)memoryBarrierWithResources:(const id *)resources
			     count:(NSUInteger)count
		       afterStages:(NSUInteger)after
		      beforeStages:(NSUInteger)before
{
	(void)resources; (void)count; (void)after; (void)before;
}
- (void)textureBarrier { }
- (void)updateFence:(id)fence afterStages:(NSUInteger)stages
{
	(void)fence; (void)stages;
}
- (void)waitForFence:(id)fence beforeStages:(NSUInteger)stages
{
	(void)fence; (void)stages;
}

/* Answers about this pass, and they are answers rather than placeholders: the attachments
 * are real textures in real memory (nothing memoryless), and there is no tile pipeline at
 * all, so there is no tile size to report. Zero is the only honest number for a feature
 * that does not exist -- a plausible 32x32 would be a claim, and the device already answers
 * no to every tile-shading query, so a caller that asks this has already been told. */
- (BOOL)isMemorylessRender { return NO; }
- (NSUInteger)tileWidth    { return 0; }
- (NSUInteger)tileHeight   { return 0; }

/* Refused, each with its name in the log once.
 *
 * Tessellation: the library has no tessellator, so a patch draw records nothing. Said out
 * loud because a draw that silently does nothing is the one failure this driver has already
 * paid for twice (docs/metal.md 10.21, 10.26). */
- (void)aliothNoTessellation
{
	RW_ONCE("tessellation is not implemented; this patch draw records "
		"nothing\n");
}
- (void)drawPatches:(NSUInteger)controlPoints
	 patchStart:(NSUInteger)start
	 patchCount:(NSUInteger)count
   patchIndexBuffer:(id)indexBuffer
patchIndexBufferOffset:(NSUInteger)offset
      instanceCount:(NSUInteger)instances
       baseInstance:(NSUInteger)baseInstance
{
	(void)controlPoints; (void)start; (void)count; (void)indexBuffer; (void)offset;
	(void)instances; (void)baseInstance;
	[self aliothNoTessellation];
}
- (void)drawPatches:(NSUInteger)controlPoints
   patchIndexBuffer:(id)indexBuffer
patchIndexBufferOffset:(NSUInteger)offset
     indirectBuffer:(id)indirectBuffer
indirectBufferOffset:(NSUInteger)indirectOffset
{
	(void)controlPoints; (void)indexBuffer; (void)offset; (void)indirectBuffer;
	(void)indirectOffset;
	[self aliothNoTessellation];
}
- (void)drawIndexedPatches:(NSUInteger)controlPoints
		patchStart:(NSUInteger)start
		patchCount:(NSUInteger)count
	  patchIndexBuffer:(id)indexBuffer
    patchIndexBufferOffset:(NSUInteger)offset
   controlPointIndexBuffer:(id)controlPointBuffer
controlPointIndexBufferOffset:(NSUInteger)controlPointOffset
	     instanceCount:(NSUInteger)instances
	      baseInstance:(NSUInteger)baseInstance
{
	(void)controlPoints; (void)start; (void)count; (void)indexBuffer; (void)offset;
	(void)controlPointBuffer; (void)controlPointOffset; (void)instances;
	(void)baseInstance;
	[self aliothNoTessellation];
}
- (void)drawIndexedPatches:(NSUInteger)controlPoints
	  patchIndexBuffer:(id)indexBuffer
    patchIndexBufferOffset:(NSUInteger)offset
   controlPointIndexBuffer:(id)controlPointBuffer
controlPointIndexBufferOffset:(NSUInteger)controlPointOffset
	    indirectBuffer:(id)indirectBuffer
      indirectBufferOffset:(NSUInteger)indirectOffset
{
	(void)controlPoints; (void)indexBuffer; (void)offset; (void)controlPointBuffer;
	(void)controlPointOffset; (void)indirectBuffer; (void)indirectOffset;
	[self aliothNoTessellation];
}
- (void)setTessellationFactorBuffer:(id)buffer
			     offset:(NSUInteger)offset
		     instanceStride:(NSUInteger)stride
{
	(void)buffer; (void)offset; (void)stride;
	[self aliothNoTessellation];
}
- (void)setTessellationFactorScale:(float)scale
{
	(void)scale;
	[self aliothNoTessellation];
}

/* Indirect command buffers: a buffer of commands the GPU reads for itself. The device
 * answers no to every indirect-command-buffer query, so this is a path a correct caller
 * does not take; the draws in it would be lost silently if it did. */
- (void)aliothNoIndirectCommands
{
	RW_ONCE("indirect command buffers are not implemented; the commands in "
		"this one are not executed\n");
}
- (void)executeCommandsInBuffer:(id)buffer withRange:(NSRange)range
{
	(void)buffer; (void)range;
	[self aliothNoIndirectCommands];
}
- (void)executeCommandsInBuffer:(id)buffer
		 indirectBuffer:(id)indirectBuffer
	   indirectBufferOffset:(NSUInteger)offset
{
	(void)buffer; (void)indirectBuffer; (void)offset;
	[self aliothNoIndirectCommands];
}

/* Tile shading and imageblocks: a whole second pipeline kind (a tile function that runs over
 * the pass's imageblock), which this driver does not have. Every binding of it is refused
 * together, because one of them answering and the rest not would be worse than all of them
 * refusing: a tile dispatch would then run with half its bindings. */
- (void)aliothNoTileShading
{
	RW_ONCE("tile shading and imageblocks are not implemented; this tile "
		"binding or dispatch is dropped\n");
}
- (void)dispatchThreadsPerTile:(MTLSize)size
{
	(void)size;
	[self aliothNoTileShading];
}
- (void)setThreadgroupMemoryLength:(NSUInteger)length
			    offset:(NSUInteger)offset
			   atIndex:(NSUInteger)index
{
	(void)length; (void)offset; (void)index;
	[self aliothNoTileShading];
}
- (void)setTileBuffer:(id)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	(void)buffer; (void)offset; (void)index;
	[self aliothNoTileShading];
}
- (void)setTileBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	(void)offset; (void)index;
	[self aliothNoTileShading];
}
- (void)setTileBuffers:(const id *)buffers
	       offsets:(const NSUInteger *)offsets
	     withRange:(NSRange)range
{
	(void)buffers; (void)offsets; (void)range;
	[self aliothNoTileShading];
}
- (void)setTileBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
	(void)bytes; (void)length; (void)index;
	[self aliothNoTileShading];
}
- (void)setTileTexture:(id)texture atIndex:(NSUInteger)index
{
	(void)texture; (void)index;
	[self aliothNoTileShading];
}
- (void)setTileTextures:(const id *)textures withRange:(NSRange)range
{
	(void)textures; (void)range;
	[self aliothNoTileShading];
}
- (void)setTileSamplerState:(id)sampler atIndex:(NSUInteger)index
{
	(void)sampler; (void)index;
	[self aliothNoTileShading];
}
- (void)setTileSamplerState:(id)sampler
		lodMinClamp:(float)lodMin
		lodMaxClamp:(float)lodMax
		    atIndex:(NSUInteger)index
{
	(void)sampler; (void)lodMin; (void)lodMax; (void)index;
	[self aliothNoTileShading];
}
- (void)setTileSamplerStates:(const id *)samplers withRange:(NSRange)range
{
	(void)samplers; (void)range;
	[self aliothNoTileShading];
}
- (void)setTileSamplerStates:(const id *)samplers
		lodMinClamps:(const float *)lodMin
		lodMaxClamps:(const float *)lodMax
		   withRange:(NSRange)range
{
	(void)samplers; (void)lodMin; (void)lodMax; (void)range;
	[self aliothNoTileShading];
}

/* Function tables: pointers to shader functions, which an AIR module of ours never names
 * and the device answers no to (no ray tracing, no function pointers). A table bound here
 * would be a table a shader cannot call. */
- (void)aliothNoFunctionTables
{
	RW_ONCE("visible and intersection function tables are not implemented; "
		"this binding is dropped\n");
}
- (void)setVertexVisibleFunctionTable:(id)table atBufferIndex:(NSUInteger)index
{
	(void)table; (void)index;
	[self aliothNoFunctionTables];
}
- (void)setVertexVisibleFunctionTables:(const id *)tables withBufferRange:(NSRange)range
{
	(void)tables; (void)range;
	[self aliothNoFunctionTables];
}
- (void)setFragmentVisibleFunctionTable:(id)table atBufferIndex:(NSUInteger)index
{
	(void)table; (void)index;
	[self aliothNoFunctionTables];
}
- (void)setFragmentVisibleFunctionTables:(const id *)tables withBufferRange:(NSRange)range
{
	(void)tables; (void)range;
	[self aliothNoFunctionTables];
}
- (void)setTileVisibleFunctionTable:(id)table atBufferIndex:(NSUInteger)index
{
	(void)table; (void)index;
	[self aliothNoFunctionTables];
}
- (void)setTileVisibleFunctionTables:(const id *)tables withBufferRange:(NSRange)range
{
	(void)tables; (void)range;
	[self aliothNoFunctionTables];
}
- (void)setVertexIntersectionFunctionTable:(id)table atBufferIndex:(NSUInteger)index
{
	(void)table; (void)index;
	[self aliothNoFunctionTables];
}
- (void)setVertexIntersectionFunctionTables:(const id *)tables withBufferRange:(NSRange)range
{
	(void)tables; (void)range;
	[self aliothNoFunctionTables];
}
- (void)setFragmentIntersectionFunctionTable:(id)table atBufferIndex:(NSUInteger)index
{
	(void)table; (void)index;
	[self aliothNoFunctionTables];
}
- (void)setFragmentIntersectionFunctionTables:(const id *)tables
			      withBufferRange:(NSRange)range
{
	(void)tables; (void)range;
	[self aliothNoFunctionTables];
}
- (void)setTileIntersectionFunctionTable:(id)table atBufferIndex:(NSUInteger)index
{
	(void)table; (void)index;
	[self aliothNoFunctionTables];
}
- (void)setTileIntersectionFunctionTables:(const id *)tables withBufferRange:(NSRange)range
{
	(void)tables; (void)range;
	[self aliothNoFunctionTables];
}

/* A line width other than 1 would change the picture, so it is said; the rasterizer this
 * driver drives has one width. */
- (void)setLineWidth:(float)width
{
	if (width != 1.0f) {
		RW_ONCE("a line width of %g is not implemented; lines are one "
			"pixel wide\n", (double)width);
	}
}

/* Vertex amplification: one vertex shader run writing several positions (what stereo
 * rendering uses). The device answers 1 to -supportsVertexAmplificationCount:, so the only
 * mode a correct caller sets is the one that amplifies nothing. */
- (void)setVertexAmplificationMode:(NSUInteger)mode value:(NSUInteger)value
{
	if (value > 1) {
		RW_ONCE("vertex amplification to %lu views is not implemented; "
			"this pass draws one\n", (unsigned long)value);
	}
	(void)mode;
}

/* Counter sampling: the device has no counter sets (every query answers nil or zero), so
 * there is no sample buffer this could write into. */
- (void)sampleCountersInBuffer:(id)buffer
		  atSampleIndex:(NSUInteger)index
		    withBarrier:(BOOL)barrier
{
	(void)buffer; (void)index; (void)barrier;
}

/*
 * MESH AND OBJECT STAGE BINDINGS, AND WHY THEY ARE HERE AT ALL.
 *
 * These 26 are not missing from the chain: _MTLCommandEncoder has an entry for every one of
 * them. Each entry is one of Apple's ABSTRACT methods -- a body that calls
 * doesNotRecognizeSelector: -- and that is the trap docs/metal.md 10.1 was written about:
 * `respondsToSelector:` answers YES, the method list lists it, and the abort when it is
 * called names the RECEIVER, so the log would read "-[AliothMetalRenderEncoder
 * setMeshTexture:atIndex:]: unrecognized selector" and send the next reader looking for a
 * method that is not the problem. An entry in a method table is not behaviour, and the only
 * way to tell these apart from working methods is to read the bodies out of the cache
 * (tools/metal/protometh.py --verdicts, which found exactly 28 of them under this driver's
 * classes: these, -commitWithDeadline: and -setThreadgroupPackingDisabled:).
 *
 * A mesh pipeline is two stages before the fragment one -- an object stage that decides how
 * much geometry to make and a mesh stage that makes it. This driver compiles a vertex and a
 * fragment function and nothing else, and the device answers no when asked whether mesh
 * shaders are supported, so there is no stage for any of this to bind to. They are refused
 * together for the same reason the tile bindings are: half of a stage's bindings arriving
 * would be worse than none.
 */
- (void)aliothNoMeshStages
{
	RW_ONCE("mesh and object shader stages are not implemented (the device "
		"answers no to them); this binding is dropped\n");
}
- (void)setObjectBuffer:(id)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	(void)buffer; (void)offset; (void)index;
	[self aliothNoMeshStages];
}
- (void)setObjectBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	(void)offset; (void)index;
	[self aliothNoMeshStages];
}
- (void)setObjectBuffers:(const id *)buffers
		 offsets:(const NSUInteger *)offsets
	       withRange:(NSRange)range
{
	(void)buffers; (void)offsets; (void)range;
	[self aliothNoMeshStages];
}
- (void)setObjectBytes:(const void *)bytes
		length:(NSUInteger)length
	       atIndex:(NSUInteger)index
{
	(void)bytes; (void)length; (void)index;
	[self aliothNoMeshStages];
}
- (void)setObjectTexture:(id)texture atIndex:(NSUInteger)index
{
	(void)texture; (void)index;
	[self aliothNoMeshStages];
}
- (void)setObjectTextures:(const id *)textures withRange:(NSRange)range
{
	(void)textures; (void)range;
	[self aliothNoMeshStages];
}
- (void)setObjectSamplerState:(id)sampler atIndex:(NSUInteger)index
{
	(void)sampler; (void)index;
	[self aliothNoMeshStages];
}
- (void)setObjectSamplerState:(id)sampler
		  lodMinClamp:(float)lodMin
		  lodMaxClamp:(float)lodMax
		      atIndex:(NSUInteger)index
{
	(void)sampler; (void)lodMin; (void)lodMax; (void)index;
	[self aliothNoMeshStages];
}
- (void)setObjectSamplerStates:(const id *)samplers withRange:(NSRange)range
{
	(void)samplers; (void)range;
	[self aliothNoMeshStages];
}
- (void)setObjectSamplerStates:(const id *)samplers
		  lodMinClamps:(const float *)lodMin
		  lodMaxClamps:(const float *)lodMax
		     withRange:(NSRange)range
{
	(void)samplers; (void)lodMin; (void)lodMax; (void)range;
	[self aliothNoMeshStages];
}
- (void)setObjectThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index
{
	(void)length; (void)index;
	[self aliothNoMeshStages];
}
- (void)setObjectVisibleFunctionTable:(id)table atBufferIndex:(NSUInteger)index
{
	(void)table; (void)index;
	[self aliothNoMeshStages];
}
- (void)setObjectVisibleFunctionTables:(const id *)tables withBufferRange:(NSRange)range
{
	(void)tables; (void)range;
	[self aliothNoMeshStages];
}
- (void)setObjectIntersectionFunctionTables:(const id *)tables withBufferRange:(NSRange)range
{
	(void)tables; (void)range;
	[self aliothNoMeshStages];
}
- (void)setMeshBuffer:(id)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	(void)buffer; (void)offset; (void)index;
	[self aliothNoMeshStages];
}
- (void)setMeshBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	(void)offset; (void)index;
	[self aliothNoMeshStages];
}
- (void)setMeshBuffers:(const id *)buffers
	       offsets:(const NSUInteger *)offsets
	     withRange:(NSRange)range
{
	(void)buffers; (void)offsets; (void)range;
	[self aliothNoMeshStages];
}
- (void)setMeshBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
	(void)bytes; (void)length; (void)index;
	[self aliothNoMeshStages];
}
- (void)setMeshTexture:(id)texture atIndex:(NSUInteger)index
{
	(void)texture; (void)index;
	[self aliothNoMeshStages];
}
- (void)setMeshTextures:(const id *)textures withRange:(NSRange)range
{
	(void)textures; (void)range;
	[self aliothNoMeshStages];
}
- (void)setMeshSamplerState:(id)sampler atIndex:(NSUInteger)index
{
	(void)sampler; (void)index;
	[self aliothNoMeshStages];
}
- (void)setMeshSamplerState:(id)sampler
		lodMinClamp:(float)lodMin
		lodMaxClamp:(float)lodMax
		    atIndex:(NSUInteger)index
{
	(void)sampler; (void)lodMin; (void)lodMax; (void)index;
	[self aliothNoMeshStages];
}
- (void)setMeshSamplerStates:(const id *)samplers withRange:(NSRange)range
{
	(void)samplers; (void)range;
	[self aliothNoMeshStages];
}
- (void)setMeshSamplerStates:(const id *)samplers
		lodMinClamps:(const float *)lodMin
		lodMaxClamps:(const float *)lodMax
		   withRange:(NSRange)range
{
	(void)samplers; (void)lodMin; (void)lodMax; (void)range;
	[self aliothNoMeshStages];
}
- (void)setMeshVisibleFunctionTable:(id)table atBufferIndex:(NSUInteger)index
{
	(void)table; (void)index;
	[self aliothNoMeshStages];
}
- (void)setMeshVisibleFunctionTables:(const id *)tables withBufferRange:(NSRange)range
{
	(void)tables; (void)range;
	[self aliothNoMeshStages];
}
- (void)setMeshIntersectionFunctionTables:(const id *)tables withBufferRange:(NSRange)range
{
	(void)tables; (void)range;
	[self aliothNoMeshStages];
}
/*
 * The last four of the mesh group are OPTIONAL members of <MTLRenderCommandEncoderSPI>, and
 * optional is the worse case rather than the lighter one: an optional method is the one
 * Apple asks about with respondsToSelector: before sending it, and an abstract entry in
 * _MTLCommandEncoder makes that question answer YES. So the probe passes, the call goes
 * out, and the abort names our class for a method we were never asked to have. Overriding
 * them turns the yes into a yes that is true.
 */
- (void)setMeshIntersectionFunctionTable:(id)table atBufferIndex:(NSUInteger)index
{
	(void)table; (void)index;
	[self aliothNoMeshStages];
}
- (void)setObjectIntersectionFunctionTable:(id)table atBufferIndex:(NSUInteger)index
{
	(void)table; (void)index;
	[self aliothNoMeshStages];
}
- (void)setMeshAccelerationStructure:(id)structure atBufferIndex:(NSUInteger)index
{
	(void)structure; (void)index;
	[self aliothNoMeshStages];
}
- (void)setObjectAccelerationStructure:(id)structure atBufferIndex:(NSUInteger)index
{
	(void)structure; (void)index;
	[self aliothNoMeshStages];
}

/* A split handler is called when Metal splits one render pass into several submissions,
 * which this driver never does: a pass is one draw list and one submission. */
- (void)addSplitHandler:(void (^)(id, NSUInteger, NSUInteger))handler
{
	(void)handler;
	RW_ONCE("a render-pass split handler was installed; this driver never "
		"splits a pass, so it will not be called\n");
}

/*
 * Ending a pass is Apple's bookkeeping, and this override used to skip it.
 * `_MTLCommandEncoder` RETAINS the command buffer in -initWithCommandBuffer: -- the
 * designated initialiser this driver sends to super -- and releases it in exactly one place,
 * the tail of its own -endEncoding (0x181a1f4a8: `objc_release(_commandBuffer);
 * _commandBuffer = nil`). An override that does nothing leaves that ivar set, and Apple's
 * -dealloc checks it:
 *
 *   0x181a1e5f4  cbz x8, +124      ; _commandBuffer nil -> nothing to say
 *   0x181a1e610  MTLReportFailure(0, "-[_MTLCommandEncoder dealloc]", 131,
 *                                 @"Command encoder released without endEncoding")
 *
 * and MTLReportFailure here is an abort(). That is the whole of logs/214841-run.log: that
 * line 86 times and 43 aborts of backboardd, one every ten seconds, all from
 * CA::OGL::MetalContext::warmup_shaders -- which for each attachment combination it warms
 * opens a render encoder, ends it immediately, and pops the autorelease pool it made it in
 * (0x188476304, 0x188476308, then the pop whose return address is +1064). So every warmed
 * pass cost one abort. It also leaked a retain on every command buffer any encoder touched,
 * which is the quieter half of the same mistake.
 *
 * So the superclass is called, and what that runs for us is measured rather than hoped --
 * every step is Apple's own code, and the long middle of the function is skipped:
 *
 *   [_commandBuffer executeSynchronizationNotifications:1]   real; our list is empty
 *   [_commandBuffer setCurrentCommandEncoder:nil]            real; an ivar write
 *   _isProgressTrackingEncoder is 0, so no short cut through, and then
 *   [_commandBuffer errorOptions] with bit 0 clear jumps straight to the tail
 *   objc_release(_commandBuffer); _commandBuffer = nil
 *
 * Calling it twice is safe: the second time every message goes to a nil ivar and the release
 * is a release of nil. The one branch not taken is framework-assisted error tracking
 * (`errorOptions` bit 0, MTLCommandBufferErrorOptionEncoderExecutionStatus): it would build
 * an `_MTLCommandBufferEncoderInfo` and ask this encoder -getDriverUniqueID, which is a
 * one-instruction forward to -globalTraceObjectID. Nothing here turns that option on, and if
 * something ever does, that selector is where to look.
 *
 * What this deliberately does NOT do is seal the encoder. Metal calls encoding after
 * -endEncoding undefined, and this driver would still record it; refusing that is separate
 * work and nothing has asked for it.
 *
 * (The K40, 2026-11-08: a pass that clears and draws nothing -- an application's first frame
 * of one colour -- did nothing at all here, its clear being made only on the way to a draw.
 * Such a pass is recorded now as work of its own, the first time -endEncoding is called,
 * and the command buffer has the compiler library clear the attachments, rwa_render_clear.
 * CoreAnimation's warmed passes, if this driver ever serves the window server, clear nothing.)
 */
- (void)endEncoding
{
	/*
	 * (the K40's, 11-16) a pass meant to resolve in the tiles that drew nothing: its clear goes to the multisample
	 * texture it named and is resolved by a blit as before (a one-sample colour surface and a multisample depth one
	 * in one framebuffer would disagree on the sample count, and only a draw brings the surface of the right count)
	 */
	for (unsigned i = 0; !_ended && !_drew && _tileMask != 0 && i < _colorCount; i++) {
		if (_tileMask & (1u << i)) {
			if (!(_proxyMask & (1u << i))) {
				_resolve[i] = _color[i];        /* (a proxy's pass keeps the drawable in _resolve[i]) */
			}
			_color[i] = _msaa[i];
		}
	}
	if (!_drew) {
		_tileMask = _proxyMask = 0;
	}
	/* (the K40's, 11-16) a visibility query still on ends with the pass */
	if (!_ended && _visMode != 0) {
		[self setVisibilityResultMode:0 offset:0];
	}
	if (!_ended && !_drew && (_clears || _clearsDepth || _clearsStencil) &&
	    (_colorCount != 0 || _depth != nil)) {
		AliothMetalWork *work = [[AliothMetalWork alloc] init];

		work->clearOnly = YES;
		work->colorCount = _colorCount;
		for (unsigned i = 0; i < _colorCount; i++) {
			work->color[i] = _color[i];
		}
		work->clears = _clears;
		for (unsigned i = 0; i < 4; i++) {
			work->clearColor[i] = _clearColor[i];
		}
		work->clearMask = _clearMask;
		memcpy(work->clearColors, _clearColors, sizeof(work->clearColors));
		work->depth = _depth;
		work->clearDepth = _clearDepth;
		work->clearStencil = _clearStencil;
		work->clearsDepth = _clearsDepth;
		work->clearsStencil = _clearsStencil;
		[_recorder recordWork:work];
		[work release];
	}
	/* (the K40's) the pass's resolves, after its work in the command buffer's order */
	for (unsigned i = 0; !_ended && i <= _colorCount; i++) {
		id from = i < _colorCount ? _color[i] : _depth;
		id to = i < _colorCount ? _resolve[i] : _depthResolve;

		if (from == nil || to == nil) {
			continue;
		}
		AliothMetalBlit *b = [[AliothMetalBlit alloc] init];

		b->kind = ALIOTH_BLIT_RESOLVE;
		b->source = [from retain];
		b->destination = [to retain];
		[_recorder recordBlit:b];
		[b release];
	}
	/*
	 * (the K40's, 11-16) The depth/stencil attachment let go when the pass's store actions say its contents are not
	 * wanted (the comment above -setColorStoreAction: says why and when not). Both aspects the texture has must be
	 * DontCare: a pass naming only the depth of a depth+stencil texture leaves the stencil to be kept.
	 */
	if (!_ended && _drew && _depth != nil && _depthResolve == nil && _recorder == (id)_commandBuffer &&
	    mesa.texture_discard != NULL) {
		NSUInteger zf = [_depth pixelFormat];
		BOOL hasDepth = zf != MTLPixelFormatStencil8;
		BOOL hasStencil = zf != MTLPixelFormatDepth32Float && zf != MTLPixelFormatDepth16Unorm;
		BOOL depthGoes = hasDepth ? _depthNamed && _depthStore == MTLStoreActionDontCare : YES;
		BOOL stencilGoes = hasStencil ? _stencilNamed && _stencilStore == MTLStoreActionDontCare : YES;

		if (depthGoes && stencilGoes) {
			AliothMetalWork *work = [[AliothMetalWork alloc] init];

			work->discard = YES;
			work->depth = _depth;
			[_recorder recordWork:work];
			[work release];
		}
	}
	_ended = YES;
	[super endEncoding];
}

@end

/*
 * (the K40's) One sub-encoder's work, kept until its parallel encoder ends: a parallel pass's sub-encoders may encode
 * at the same time on different threads, and Metal runs them in the order they were MADE, not the order their
 * commands arrive -- so each records here, and -[AliothMetalParallelRenderEncoder endEncoding] hands the lists to the
 * command buffer one after the other. A work's references are kept from the moment it is recorded, as the command
 * buffer's own -recordWork: keeps them.
 */
@interface AliothMetalRecorder : NSObject {
@public
	NSMutableArray *items;
}
@end

@implementation AliothMetalRecorder

- (instancetype)init
{
	if ((self = [super init]) != nil) {
		items = [[NSMutableArray alloc] init];
	}
	return self;
}

- (void)dealloc
{
	[items release];
	[super dealloc];
}

- (void)recordWork:(AliothMetalWork *)work
{
	[work aliothRetainReferences];
	@synchronized (self) {
		[items addObject:work];
	}
}

- (void)recordBlit:(id)blit
{
	@synchronized (self) {
		[items addObject:blit];
	}
}

@end

/*
 * (the K40's) MTLParallelRenderCommandEncoder: one render pass encoded by several sub-encoders, each on a thread of
 * the application's (Unreal's Metal back end, Unity's graphics jobs). It answered nil, and an engine that asks for one
 * does not expect nil. Each -renderCommandEncoder is an ordinary render encoder of this driver over the same pass --
 * the first with the pass's load actions, the later ones loading what the earlier ones drew -- recording into its own
 * AliothMetalRecorder; -endEncoding gives the command buffer every sub-encoder's work in the order they were made, and
 * the pass's resolves once, after the last.
 */
@implementation AliothMetalParallelRenderEncoder

+ (void)load
{
	Protocol *p = objc_getProtocol("MTLParallelRenderCommandEncoder");

	if (p != NULL && !class_conformsToProtocol(self, p) && !class_addProtocol(self, p)) {
		rw_print("class_addProtocol(MTLParallelRenderCommandEncoder) refused\n");
	}
}

- (instancetype)initWithAliothCommandBuffer:(AliothMetalCommandBuffer *)commandBuffer
				  descriptor:(MTLRenderPassDescriptor *)descriptor
{
	if ((self = [super init]) == nil) {
		return nil;
	}
	_commandBuffer = commandBuffer;
	_descriptor = [descriptor copy];
	_recorders = [[NSMutableArray alloc] init];
	return self;
}

- (void)dealloc
{
	[_descriptor release];
	[_recorders release];
	[_label release];
	[super dealloc];
}

- (id)device                                  { return [_commandBuffer device]; }
- (NSString *)label                           { return _label; }
- (void)setLabel:(NSString *)label            { [_label release]; _label = [label copy]; }
- (void)pushDebugGroup:(NSString *)group      { (void)group; }
- (void)popDebugGroup                         { }
- (void)insertDebugSignpost:(NSString *)name  { (void)name; }
/* a store action the descriptor left MTLStoreActionUnknown, given now: the sub-encoders made after it take it */
- (void)setColorStoreAction:(MTLStoreAction)action atIndex:(NSUInteger)index
{
	_descriptor.colorAttachments[index].storeAction = action;
}
- (void)setDepthStoreAction:(MTLStoreAction)action    { _descriptor.depthAttachment.storeAction = action; }
- (void)setStencilStoreAction:(MTLStoreAction)action  { _descriptor.stencilAttachment.storeAction = action; }
- (void)setColorStoreActionOptions:(MTLStoreActionOptions)options atIndex:(NSUInteger)index
{
	(void)options; (void)index;
}
- (void)setDepthStoreActionOptions:(MTLStoreActionOptions)options    { (void)options; }
- (void)setStencilStoreActionOptions:(MTLStoreActionOptions)options  { (void)options; }

- (id)renderCommandEncoder
{
	MTLRenderPassDescriptor *d = [[_descriptor copy] autorelease];
	AliothMetalRecorder *recorder = [[[AliothMetalRecorder alloc] init] autorelease];
	AliothMetalRenderEncoder *encoder;

	/* (the K40's, 11-16) the samples kept between sub-encoders: no resolve in the tiles (alioth_tile_resolve_fits) */
	for (unsigned i = 0; i < 8; i++) {
		if (d.colorAttachments[i].texture != nil && d.colorAttachments[i].storeAction == MTLStoreActionMultisampleResolve) {
			d.colorAttachments[i].storeAction = MTLStoreActionStoreAndMultisampleResolve;
		}
	}
	@synchronized (self) {
		/* the first sub-encoder clears as the pass says; the later ones load what the earlier ones drew */
		if (_recorders.count != 0) {
			for (unsigned i = 0; i < 8; i++) {
				if (d.colorAttachments[i].texture != nil) {
					d.colorAttachments[i].loadAction = MTLLoadActionLoad;
				}
			}
			d.depthAttachment.loadAction = MTLLoadActionLoad;
			d.stencilAttachment.loadAction = MTLLoadActionLoad;
		}
		[_recorders addObject:recorder];
	}
	encoder = [[[AliothMetalRenderEncoder alloc] initWithAliothCommandBuffer:_commandBuffer descriptor:d] autorelease];
	[encoder aliothSetRecorder:recorder];
	return encoder;
}

- (void)endEncoding
{
	NSUInteger n;

	if (_ended) {
		return;
	}
	_ended = YES;
	n = _recorders.count;
	for (NSUInteger k = 0; k < n; k++) {
		AliothMetalRecorder *r = _recorders[k];

		for (id item in r->items) {
			if ([item isKindOfClass:[AliothMetalWork class]]) {
				[_commandBuffer recordWork:item];
			} else if (![item isKindOfClass:[AliothMetalBlit class]] || k + 1 == n ||
			    ((AliothMetalBlit *)item)->kind != ALIOTH_BLIT_RESOLVE) {
				/* (11-16: not every item that is not a work is a blit -- a visibility step is neither) */
				/* (a resolve once, the last sub-encoder's: an earlier one's would resolve part of the pass) */
				[_commandBuffer recordBlit:item];
			}
		}
	}
}

@end

@implementation AliothMetalBlit

- (void)dealloc
{
	[source release];
	[destination release];
	[super dealloc];
}

@end

@implementation AliothMetalFence

- (id)device                       { return device; }
- (NSString *)label                { return label; }
- (void)setLabel:(NSString *)text  { [label release]; label = [text copy]; }

- (void)dealloc
{
	[label release];
	[super dealloc];
}

@end

@implementation AliothMetalEvent

- (id)device                       { return device; }
- (NSString *)label                { return label; }
- (void)setLabel:(NSString *)text  { [label release]; label = [text copy]; }
- (id)newSharedEventHandle         { return nil; }     /* one process: see -newSharedEventWithHandle: */

- (uint64_t)signaledValue
{
	@synchronized (self) {
		return value;
	}
}

- (void)setSignaledValue:(uint64_t)v { [self aliothSignal:v]; }

/* the value set, and every listener whose value it reached told on its own queue */
- (void)aliothSignal:(uint64_t)v
{
	NSMutableArray *due = [NSMutableArray array];

	@synchronized (self) {
		value = v;
		for (NSArray *w in waiting) {
			if ([w[1] unsignedLongLongValue] <= v) {
				[due addObject:w];
			}
		}
		[waiting removeObjectsInArray:due];
	}
	for (NSArray *w in due) {
		void (^block)(id, uint64_t) = w[2];

		dispatch_async(w[0], ^{ block(self, v); });
	}
}

/* (the K40's) the queue a listener's blocks run on: its own -- or, for a nil listener, a global queue rather than an
 * exception (Metal's own MTLSharedEventListener initialisers answer nil on this port; alioth_listener_fix) */
static dispatch_queue_t
alioth_listener_queue(id listener)
{
	dispatch_queue_t queue = [listener respondsToSelector:@selector(dispatchQueue)] ? [listener dispatchQueue] : nil;

	return queue != nil ? queue : dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
}

- (void)notifyListener:(id)listener atValue:(uint64_t)v block:(void (^)(id, uint64_t))block
{
	dispatch_queue_t queue = alioth_listener_queue(listener);
	uint64_t now;

	if (block == nil) {
		return;
	}
	@synchronized (self) {
		now = value;
		if (now < v) {
			id copied = [block copy];

			[waiting addObject:@[ (id)queue, @(v), copied ]];
			[copied release];
			return;
		}
	}
	dispatch_async(queue, ^{ block(self, now); });
}

- (void)dealloc
{
	[label release];
	[waiting release];
	[super dealloc];
}

@end

@implementation AliothMetalSignal

- (void)dealloc
{
	[event release];
	[super dealloc];
}

@end

@implementation AliothMetalQuery

- (void)dealloc
{
	/* (one whose results were never read: a buffer that failed or was never committed) */
	if (query != NULL && mesa.query_destroy != NULL) {
		mesa.query_destroy(query);
	}
	[buffer release];
	[super dealloc];
}

@end

@implementation AliothMetalHeap

- (id)device                       { return device; }
- (NSString *)label                { return label; }
- (void)setLabel:(NSString *)text  { [label release]; label = [text copy]; }
- (NSUInteger)storageMode          { return storageMode; }
- (NSUInteger)cpuCacheMode         { return cpuCacheMode; }
- (NSUInteger)hazardTrackingMode   { return hazardTrackingMode; }
- (NSUInteger)resourceOptions
{
	return (storageMode << MTLResourceStorageModeShift) | (cpuCacheMode << MTLResourceCPUCacheModeShift) |
	    (hazardTrackingMode << MTLResourceHazardTrackingModeShift);
}
- (NSUInteger)size                 { return size; }
- (NSUInteger)type                 { return type; }
- (NSUInteger)usedSize             { return MIN(used, size); }
- (NSUInteger)currentAllocatedSize { return size; }

- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)alignment
{
	(void)alignment;
	return size > used ? size - used : 0;
}

- (id)newBufferWithLength:(NSUInteger)length options:(NSUInteger)options
{
	id buffer = [device newBufferWithLength:length options:options];

	if (buffer != nil) {
		used += length;
	}
	return buffer;
}

- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
{
	id texture = [device newTextureWithDescriptor:descriptor];

	if (texture != nil) {
		used += [device heapTextureSizeAndAlignWithDescriptor:descriptor].size;
	}
	return texture;
}

/* placement at an offset is the one thing a heap of separate allocations cannot do: nil, Metal's own failure */
- (id)newBufferWithLength:(NSUInteger)length options:(NSUInteger)options offset:(NSUInteger)offset
{
	(void)length; (void)options; (void)offset;
	RW_ONCE("a resource placed at an offset of a heap; this driver's heaps are separate allocations: nil\n");
	return nil;
}

- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor offset:(NSUInteger)offset
{
	(void)descriptor; (void)offset;
	RW_ONCE("a resource placed at an offset of a heap; this driver's heaps are separate allocations: nil\n");
	return nil;
}

- (NSUInteger)setPurgeableState:(NSUInteger)state
{
	(void)state;
	return MTLPurgeableStateNonVolatile;    /* nothing here is volatile (-aliothPurgedNote) */
}

- (void)dealloc
{
	[label release];
	[super dealloc];
}

@end

@implementation AliothMetalBlitEncoder {
	AliothMetalCommandBuffer *_commandBuffer;   /* not retained: it owns the encoder's life */
}

- (instancetype)initWithAliothCommandBuffer:(AliothMetalCommandBuffer *)commandBuffer
{
	self = [super initWithCommandBuffer:commandBuffer];
	if (self == nil) {
		return nil;
	}
	_commandBuffer = commandBuffer;
	return self;
}

- (id)device { return [_commandBuffer device]; }

/* a record, handed to the command buffer (which keeps the order) */
- (AliothMetalBlit *)record:(int)kind from:(id)source to:(id)destination
{
	AliothMetalBlit *b = [[AliothMetalBlit alloc] init];

	b->kind = kind;
	b->source = [source retain];
	b->destination = [destination retain];
	[_commandBuffer recordBlit:b];
	[b release];
	return b;       /* (the command buffer holds it) */
}

- (void)fillBuffer:(id)buffer range:(NSRange)range value:(uint8_t)value
{
	AliothMetalBlit *b = [self record:ALIOTH_BLIT_FILL from:nil to:buffer];

	b->destinationOffset = range.location;
	b->length = range.length;
	b->value = value;
}

- (void)copyFromBuffer:(id)source sourceOffset:(NSUInteger)sourceOffset toBuffer:(id)destination
     destinationOffset:(NSUInteger)destinationOffset size:(NSUInteger)size
{
	AliothMetalBlit *b = [self record:ALIOTH_BLIT_BUFFER_TO_BUFFER from:source to:destination];

	b->sourceOffset = sourceOffset;
	b->destinationOffset = destinationOffset;
	b->length = size;
}

- (void)copyFromBuffer:(id)source sourceOffset:(NSUInteger)offset sourceBytesPerRow:(NSUInteger)stride
   sourceBytesPerImage:(NSUInteger)image sourceSize:(MTLSize)size toTexture:(id)texture
      destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level destinationOrigin:(MTLOrigin)origin
{
	AliothMetalBlit *b = [self record:ALIOTH_BLIT_BUFFER_TO_TEXTURE from:source to:texture];

	b->sourceOffset = offset;
	b->sourceBytesPerRow = stride;
	b->sourceBytesPerImage = image;
	b->size = size;
	b->destinationSlice = slice;
	b->destinationLevel = level;
	b->destinationOrigin = origin;
}

- (void)copyFromBuffer:(id)source sourceOffset:(NSUInteger)offset sourceBytesPerRow:(NSUInteger)stride
   sourceBytesPerImage:(NSUInteger)image sourceSize:(MTLSize)size toTexture:(id)texture
      destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level destinationOrigin:(MTLOrigin)origin
	       options:(NSUInteger)options
{
	(void)options;  /* (depth or stencil from a combined format: one aspect here) */
	[self copyFromBuffer:source sourceOffset:offset sourceBytesPerRow:stride sourceBytesPerImage:image sourceSize:size
		   toTexture:texture destinationSlice:slice destinationLevel:level destinationOrigin:origin];
}

- (void)copyFromTexture:(id)texture sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level
	   sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)size toBuffer:(id)buffer
      destinationOffset:(NSUInteger)offset destinationBytesPerRow:(NSUInteger)stride
destinationBytesPerImage:(NSUInteger)image
{
	AliothMetalBlit *b = [self record:ALIOTH_BLIT_TEXTURE_TO_BUFFER from:texture to:buffer];

	b->sourceSlice = slice;
	b->sourceLevel = level;
	b->sourceOrigin = origin;
	b->size = size;
	b->destinationOffset = offset;
	b->destinationBytesPerRow = stride;
	b->destinationBytesPerImage = image;
}

- (void)copyFromTexture:(id)texture sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level
	   sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)size toBuffer:(id)buffer
      destinationOffset:(NSUInteger)offset destinationBytesPerRow:(NSUInteger)stride
destinationBytesPerImage:(NSUInteger)image options:(NSUInteger)options
{
	(void)options;
	[self copyFromTexture:texture sourceSlice:slice sourceLevel:level sourceOrigin:origin sourceSize:size
		     toBuffer:buffer destinationOffset:offset destinationBytesPerRow:stride destinationBytesPerImage:image];
}

- (void)copyFromTexture:(id)source sourceSlice:(NSUInteger)sourceSlice sourceLevel:(NSUInteger)sourceLevel
	   sourceOrigin:(MTLOrigin)sourceOrigin sourceSize:(MTLSize)size toTexture:(id)destination
       destinationSlice:(NSUInteger)destinationSlice destinationLevel:(NSUInteger)destinationLevel
      destinationOrigin:(MTLOrigin)destinationOrigin
{
	AliothMetalBlit *b = [self record:ALIOTH_BLIT_TEXTURE_TO_TEXTURE from:source to:destination];

	b->sourceSlice = sourceSlice;
	b->sourceLevel = sourceLevel;
	b->sourceOrigin = sourceOrigin;
	b->size = size;
	b->destinationSlice = destinationSlice;
	b->destinationLevel = destinationLevel;
	b->destinationOrigin = destinationOrigin;
}

- (void)copyFromTexture:(id)source sourceSlice:(NSUInteger)sourceSlice sourceLevel:(NSUInteger)sourceLevel
	      toTexture:(id)destination destinationSlice:(NSUInteger)destinationSlice
       destinationLevel:(NSUInteger)destinationLevel sliceCount:(NSUInteger)slices levelCount:(NSUInteger)levels
{
	for (NSUInteger l = 0; l < levels; l++) {
		NSUInteger w = MAX([(id<MTLTexture>)source width] >> (sourceLevel + l), 1),
		    h = MAX([(id<MTLTexture>)source height] >> (sourceLevel + l), 1);

		for (NSUInteger s = 0; s < slices; s++) {
			[self copyFromTexture:source sourceSlice:sourceSlice + s sourceLevel:sourceLevel + l
				 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toTexture:destination
			     destinationSlice:destinationSlice + s destinationLevel:destinationLevel + l
			    destinationOrigin:MTLOriginMake(0, 0, 0)];
		}
	}
}

- (void)copyFromTexture:(id)source toTexture:(id)destination
{
	[self copyFromTexture:source sourceSlice:0 sourceLevel:0 toTexture:destination destinationSlice:0
	     destinationLevel:0 sliceCount:MAX([(id<MTLTexture>)source arrayLength], 1)
	   levelCount:MIN([(id<MTLTexture>)source mipmapLevelCount], [(id<MTLTexture>)destination mipmapLevelCount])];
}

- (void)generateMipmapsForTexture:(id)texture
{
	[self record:ALIOTH_BLIT_MIPMAPS from:nil to:texture];
}

/* what a blit encoder may also be asked, with nothing to do on memory both sides see alike */
- (void)synchronizeResource:(id)resource { (void)resource; }
- (void)synchronizeTexture:(id)texture slice:(NSUInteger)slice level:(NSUInteger)level
{
	(void)texture; (void)slice; (void)level;
}
- (void)optimizeContentsForGPUAccess:(id)texture { (void)texture; }
- (void)optimizeContentsForGPUAccess:(id)texture slice:(NSUInteger)slice level:(NSUInteger)level
{
	(void)texture; (void)slice; (void)level;
}
- (void)optimizeContentsForCPUAccess:(id)texture { (void)texture; }
- (void)optimizeContentsForCPUAccess:(id)texture slice:(NSUInteger)slice level:(NSUInteger)level
{
	(void)texture; (void)slice; (void)level;
}
- (void)updateFence:(id)fence  { (void)fence; }
- (void)waitForFence:(id)fence { (void)fence; }
- (void)resetCommandsInBuffer:(id)buffer withRange:(NSRange)range
{
	(void)buffer; (void)range;
	RW_ONCE("indirect command buffers are not implemented; a blit encoder's reset of one does nothing\n");
}
- (void)copyIndirectCommandBuffer:(id)source sourceRange:(NSRange)range destination:(id)destination
		 destinationIndex:(NSUInteger)index
{
	(void)source; (void)range; (void)destination; (void)index;
	RW_ONCE("indirect command buffers are not implemented; a blit encoder's copy of one does nothing\n");
}
- (void)optimizeIndirectCommandBuffer:(id)buffer withRange:(NSRange)range { (void)buffer; (void)range; }
- (void)sampleCountersInBuffer:(id)buffer atSampleIndex:(NSUInteger)index withBarrier:(BOOL)barrier
{
	(void)buffer; (void)index; (void)barrier;
}
- (void)resolveCounters:(id)buffer inRange:(NSRange)range destinationBuffer:(id)destination
      destinationOffset:(NSUInteger)offset
{
	(void)buffer; (void)range; (void)destination; (void)offset;
}

- (void)endEncoding
{
	[super endEncoding];
}

@end

@implementation AliothMetalComputeEncoder {
	AliothMetalCommandBuffer *_commandBuffer;   /* not retained: it owns the encoder's life */
	AliothMetalComputePipeline *_pipeline;
	id _buffers[RW_MAX_BUFFERS];
	NSUInteger _offsets[RW_MAX_BUFFERS];
	id _textures[RW_MAX_BUFFERS];
	id _samplers[RW_MAX_BUFFERS];
	unsigned _highest, _highestTexture, _highestSampler;
	unsigned _threadgroupBytes[8];  /* (the K40's) -setThreadgroupMemoryLength: by index (11-18: up to 8, as the library) */
}

- (instancetype)initWithAliothCommandBuffer:(AliothMetalCommandBuffer *)commandBuffer
{
	/* the initialiser IOGPUMetalCommandEncoder sends to super (0x1ec171d14 -> 0x181a1ee6c) */
	self = [super initWithCommandBuffer:commandBuffer];
	if (self == nil) {
		return nil;
	}
	_commandBuffer = commandBuffer;
	return self;
}

- (id)device { return [_commandBuffer device]; }

/* (the K40's) retained, as Metal's encoder does: a pipeline made in the call that sets it (ARC releases it after the
 * statement) is still there at the dispatch */
- (void)setComputePipelineState:(id)state
{
	if (state != _pipeline) {
		[_pipeline release];
		_pipeline = [state retain];
	}
}

- (void)dealloc
{
	[_pipeline release];
	[super dealloc];
}

- (void)setBuffer:(id)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (index >= RW_MAX_BUFFERS) {
		rw_print("buffer index %lu is past this driver's %d\n",
		         (unsigned long)index, RW_MAX_BUFFERS);
		return;
	}
	/* The offset is RECORDED and judged at the dispatch, as the render encoder's is.
	 * An argument buffer is bound through this call with an offset of its own -- which
	 * encoding in that buffer to read -- and a plain buffer argument with one is an
	 * application packing several blocks into an allocation, which is served: the
	 * library takes a `constant` binding at any offset (uploading the block when the
	 * GPU cannot fetch from that offset) and refuses a `device` one the GPU cannot
	 * fetch from, by name, where the shader's own address space is in hand. */
	_buffers[index] = buffer;
	_offsets[index] = offset;
	if (index + 1 > _highest) {
		_highest = (unsigned)index + 1;
	}
}

- (void)setTexture:(id)texture atIndex:(NSUInteger)index
{
	if (index >= RW_MAX_BUFFERS) {
		rw_print("texture index %lu is past this driver's %d\n",
		         (unsigned long)index, RW_MAX_BUFFERS);
		return;
	}
	_textures[index] = texture;
	if (index + 1 > _highestTexture) {
		_highestTexture = (unsigned)index + 1;
	}
}

- (void)setTextures:(const id *)textures withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setTexture:textures[i] atIndex:range.location + i];
	}
}

- (void)setSamplerState:(id)sampler atIndex:(NSUInteger)index
{
	if (index >= RW_MAX_BUFFERS) {
		rw_print("sampler index %lu is past this driver's %d\n",
		         (unsigned long)index, RW_MAX_BUFFERS);
		return;
	}
	_samplers[index] = sampler;
	if (index + 1 > _highestSampler) {
		_highestSampler = (unsigned)index + 1;
	}
}

/* Metal lets a binding narrow the sampler's lod range. The compiler library takes the range
 * when the sampler is made, so a binding with a range of its own gets a sampler made for that
 * range (the K40's, 11-16: -aliothWithLodMin:max:). Until then the range was said once -- and
 * the saying set the encoder's one refusal flag, so every later dispatch of the encoder was
 * dropped. */
- (void)setSamplerState:(id)sampler
	    lodMinClamp:(float)lodMin
	    lodMaxClamp:(float)lodMax
		atIndex:(NSUInteger)index
{
	if ([sampler isKindOfClass:[AliothMetalSampler class]]) {
		sampler = [(AliothMetalSampler *)sampler aliothWithLodMin:lodMin max:lodMax];
	}
	[self setSamplerState:sampler atIndex:index];
}

- (void)setSamplerStates:(const id *)samplers withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setSamplerState:samplers[i] atIndex:range.location + i];
	}
}

/* Metal's own shorthand for small constant data; it is a buffer here, because that is what
 * the shader's binding is. */
- (void)setBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
	NSUInteger offset = 0;
	id buffer = [_commandBuffer aliothUpload:bytes length:length offset:&offset];

	if (buffer != nil) {
		[self setBuffer:buffer offset:offset atIndex:index];
	}
}

/* a dispatch's work from what is bound now, its grid left to the caller; nil (said) when it is dropped */
- (AliothMetalWork *)aliothDispatchWork:(MTLSize)size
{
	AliothMetalWork *work;

	if (_pipeline == nil) {
		rw_print("this dispatch has no pipeline state and is dropped\n");
		return nil;
	}
	work = [[[AliothMetalWork alloc] init] autorelease];
	work->pipeline = _pipeline;
	work->count = _highest;
	work->textureCount = _highestTexture;
	work->samplerCount = _highestSampler;
	for (unsigned i = 0; i < _highest; i++) {
		work->buffers[i] = _buffers[i];
		work->bufferOffsets[i] = (size_t)_offsets[i];
	}
	for (unsigned i = 0; i < _highestTexture; i++) {
		work->textures[i] = _textures[i];
	}
	for (unsigned i = 0; i < _highestSampler; i++) {
		work->samplers[i] = _samplers[i];
	}
	work->size[0] = (unsigned)size.width;
	work->size[1] = (unsigned)size.height;
	work->size[2] = (unsigned)size.depth;
	memcpy(work->threadgroupBytes, _threadgroupBytes, sizeof(_threadgroupBytes));
	return work;
}

/* (the K40's) An indirect dispatch: its grid is three words a kernel may have written earlier in this command buffer,
 * so they are read at -commit, after the GPU's writes to that buffer (-aliothWaitForWrites:), as an indirect draw's
 * are. It was dropped with a sentence until 11-09. */
- (void)dispatchThreadgroupsWithIndirectBuffer:(id)buffer
			  indirectBufferOffset:(NSUInteger)offset
			 threadsPerThreadgroup:(MTLSize)size
{
	AliothMetalWork *work;

	if (buffer == nil) {
		rw_print("an indirect dispatch with no indirect buffer is dropped\n");
		return;
	}
	if ((work = [self aliothDispatchWork:size]) == nil) {
		return;
	}
	work->indirectBuffer = buffer;
	work->indirectOffset = offset;
	[_commandBuffer recordWork:work];
}

- (void)dispatchThreadgroups:(MTLSize)groups threadsPerThreadgroup:(MTLSize)size
{
	AliothMetalWork *work = [self aliothDispatchWork:size];

	if (work == nil) {
		return;
	}
	work->groups[0] = (unsigned)groups.width;
	work->groups[1] = (unsigned)groups.height;
	work->groups[2] = (unsigned)groups.depth;
	[_commandBuffer recordWork:work];
}

/* Metal counts threads here and threadgroups above; the division is Metal's own, and a
 * grid that does not divide evenly is refused rather than rounded, because rounding runs
 * threads the application did not ask for. */
- (void)dispatchThreads:(MTLSize)threads threadsPerThreadgroup:(MTLSize)size
{
	MTLSize groups;

	if (threads.width == 0 || threads.height == 0 || threads.depth == 0) {
		return;         /* no threads: Metal runs nothing */
	}
	if (size.width != 0 && size.height != 0 && size.depth != 0 &&
	    (threads.width % size.width != 0 || threads.height % size.height != 0 || threads.depth % size.depth != 0)) {
		/*
		 * (the K40's, 11-17) NON-UNIFORM THREADGROUPS, which Metal gives every GPU this API runs on: the groups at
		 * the grid's far edges are smaller. Run as a launch per region -- in each dimension the whole groups, then
		 * one group as wide as what is left over -- up to 8 for a 3D grid, each a work of its own whose
		 * thread_position_in_grid starts at the region's first thread (rwa_dispatch_base). Each launch's groups
		 * are whole, so barriers see every thread of a group, and threads_per_threadgroup is the edge group's own
		 * size, as on Apple's. Until 11-17 such a dispatch was dropped with a sentence. A kernel that reads the
		 * grid's shape in threadgroups (threadgroup_position_in_grid, threadgroups_per_grid, threads_per_grid)
		 * gets the whole grid's from every piece's kernel inputs (rwa_dispatch_grid: gridThreads / gridSize,
		 * 11-17 evening); with a library older than that it is still dropped, with why.
		 */
		struct rwa_compute *compute = [_pipeline respondsToSelector:@selector(compute)] ? [_pipeline compute] : NULL;

		if (_pipeline == nil || mesa.dispatch_base == NULL || mesa.compute_grid_split_ok == NULL || compute == NULL ||
		    !mesa.compute_grid_split_ok(compute)) {
			RW_ONCE("%lux%lux%lu threads do not divide into groups of %lux%lux%lu: %s; dropped\n",
			        (unsigned long)threads.width, (unsigned long)threads.height, (unsigned long)threads.depth,
			        (unsigned long)size.width, (unsigned long)size.height, (unsigned long)size.depth,
			        mesa.dispatch_base == NULL ? "the compiler library is older than non-uniform grids" :
			        "its kernel reads threadgroup_position_in_grid, threadgroups_per_grid or threads_per_grid, "
			        "which a piece of the grid would get wrong");
			return;
		}
		const NSUInteger t[3] = { threads.width, threads.height, threads.depth };
		const NSUInteger s[3] = { size.width, size.height, size.depth };
		/* per dimension: [0] the whole groups (count, width, first thread), [1] the edge group */
		NSUInteger count[3][2], width[3][2], first[3][2];
		unsigned parts[3];

		for (unsigned d = 0; d < 3; d++) {
			NSUInteger whole = t[d] / s[d], left = t[d] % s[d];

			parts[d] = 0;
			if (whole != 0) {
				count[d][parts[d]] = whole, width[d][parts[d]] = s[d], first[d][parts[d]] = 0, parts[d]++;
			}
			if (left != 0) {
				count[d][parts[d]] = 1, width[d][parts[d]] = left, first[d][parts[d]] = whole * s[d], parts[d]++;
			}
		}
		for (unsigned z = 0; z < parts[2]; z++) {
			for (unsigned y = 0; y < parts[1]; y++) {
				for (unsigned x = 0; x < parts[0]; x++) {
					AliothMetalWork *work = [self aliothDispatchWork:MTLSizeMake(width[0][x], width[1][y],
												width[2][z])];

					if (work == nil) {
						return;
					}
					work->groups[0] = (unsigned)count[0][x];
					work->groups[1] = (unsigned)count[1][y];
					work->groups[2] = (unsigned)count[2][z];
					work->gridBase[0] = (unsigned)first[0][x];
					work->gridBase[1] = (unsigned)first[1][y];
					work->gridBase[2] = (unsigned)first[2][z];
					for (unsigned d = 0; d < 3; d++) {
						work->gridThreads[d] = (unsigned)t[d];
						work->gridSize[d] = (unsigned)s[d];
					}
					[_commandBuffer recordWork:work];
				}
			}
		}
		return;
	}
	if (size.width == 0 || size.height == 0 || size.depth == 0) {
		rw_print("a threadgroup of %lux%lux%lu threads has no threads in it; the dispatch is dropped\n",
		         (unsigned long)size.width, (unsigned long)size.height, (unsigned long)size.depth);
		return;
	}
	groups.width = threads.width / size.width;
	groups.height = threads.height / size.height;
	groups.depth = threads.depth / size.depth;
	[self dispatchThreadgroups:groups threadsPerThreadgroup:size];
}

- (void)useResource:(id)resource usage:(NSUInteger)usage { (void)resource; (void)usage; }
- (void)useResources:(const id *)resources count:(NSUInteger)count usage:(NSUInteger)usage
{
	(void)resources; (void)count; (void)usage;
}
- (void)memoryBarrierWithScope:(NSUInteger)scope { (void)scope; }
- (void)setThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index
{
	/* (the K40's) carried to the dispatch (rwa_compute_set_threadgroup_bytes_at) -- (11-18) indices 0 to 7, the
	 * buffers the compiler library lays out after a kernel's own threadgroup memory; another index is said once */
	if (index < sizeof(_threadgroupBytes) / sizeof(_threadgroupBytes[0])) {
		_threadgroupBytes[index] = (unsigned)MIN(length, (NSUInteger)UINT32_MAX);
	} else {
		RW_ONCE("threadgroup memory at index %lu is not given: the compiler library places indices 0 to 7\n",
			(unsigned long)index);
	}
}

/*
 * THE REST OF WHAT <MTLComputeCommandEncoder> AND <MTLComputeCommandEncoderSPI> REQUIRE:
 * 20 methods that had no answer in this chain, each of which was an abort waiting for the
 * first daemon to encode a kernel. Counted by tools/metal/owes.py off the cache, because
 * MTLComputeCommandEncoderSPI is declared in AGXMetalA11.bundle and is in no process here.
 */

/* Served, by forwarding to the singular form -- which is where this driver's refusal of a
 * non-zero buffer offset already lives, so a plural bind inherits it instead of slipping
 * past it. */
- (void)setBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (index >= RW_MAX_BUFFERS) {
		rw_print("buffer index %lu is past this driver's %d\n",
		         (unsigned long)index, RW_MAX_BUFFERS);
		return;
	}
	/* Metal's rule is that this moves a buffer that is already bound at that index, so
	 * with nothing bound there is nothing to move -- and binding nil here would add an
	 * empty slot to the dispatch's count and make it complain about a buffer nobody
	 * asked for. */
	if (_buffers[index] != nil) {
		[self setBuffer:_buffers[index] offset:offset atIndex:index];
	}
}
- (void)setBuffers:(const id *)buffers
	   offsets:(const NSUInteger *)offsets
	 withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setBuffer:buffers[i] offset:offsets[i] atIndex:range.location + i];
	}
}
- (void)setSamplerStates:(const id *)samplers
	    lodMinClamps:(const float *)lodMin
	    lodMaxClamps:(const float *)lodMax
	       withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setSamplerState:samplers[i] lodMinClamp:lodMin[i]
			  lodMaxClamp:lodMax[i] atIndex:range.location + i];
	}
}

/* Served by construction: one ring, one submission per command buffer, in commit order, so
 * the ordering a barrier or a fence asks for is the only ordering there is. Residency is
 * the same answer as on the render encoder: every allocation is resident for its lifetime. */
- (void)memoryBarrierWithResources:(const id *)resources count:(NSUInteger)count
{
	(void)resources; (void)count;
}
- (void)updateFence:(id)fence  { (void)fence; }
- (void)waitForFence:(id)fence { (void)fence; }
- (void)useHeap:(id)heap       { (void)heap; }
- (void)useHeaps:(const id *)heaps count:(NSUInteger)count { (void)heaps; (void)count; }
- (void)sampleCountersInBuffer:(id)buffer
		  atSampleIndex:(NSUInteger)index
		    withBarrier:(BOOL)barrier
{
	(void)buffer; (void)index; (void)barrier;   /* the device has no counter sets */
}

/* Declined: there is no debug information for a kernel of ours. nil is what Metal's own
 * driver returns when a pipeline was not built with it, so the caller has this path. */
- (id)newKernelDebugInfo { return nil; }

/* Declined, and each says its name once: a command that vanishes without a word is the worst
 * outcome available, hence the line. */
- (void)executeCommandsInBuffer:(id)buffer withRange:(NSRange)range
{
	(void)buffer; (void)range;
	RW_ONCE("indirect command buffers are not implemented; the commands in "
		"this one are not executed\n");
}
- (void)executeCommandsInBuffer:(id)buffer
		 indirectBuffer:(id)indirectBuffer
	   indirectBufferOffset:(NSUInteger)offset
{
	(void)buffer; (void)indirectBuffer; (void)offset;
	RW_ONCE("indirect command buffers are not implemented; the commands in "
		"this one are not executed\n");
}
/* The stage-in region is for a kernel whose arguments arrive as [[stage_in]] -- the
 * non-uniform-grid feature. Nothing in the AIR this driver compiles declares one. */
- (void)aliothNoStageIn
{
	RW_ONCE("a kernel stage-in region is not implemented; the dispatch "
		"covers the whole grid it was given\n");
}
- (void)setStageInRegion:(MTLRegion)region
{
	(void)region;
	[self aliothNoStageIn];
}
- (void)setStageInRegionWithIndirectBuffer:(id)buffer
		      indirectBufferOffset:(NSUInteger)offset
{
	(void)buffer; (void)offset;
	[self aliothNoStageIn];
}
- (void)setImageblockWidth:(NSUInteger)width height:(NSUInteger)height
{
	(void)width; (void)height;
	RW_ONCE("imageblocks are not implemented; this kernel's imageblock "
		"size is ignored\n");
}
/* An entry for this exists in _MTLCommandEncoder and it is one of Apple's abstract ones
 * (tools/metal/protometh.py --verdicts), so inheriting it is an abort rather than a
 * default. It is a hint about how the hardware packs threadgroups together; the compiler
 * library decides that for itself and there is nothing here to turn off. */
- (void)setThreadgroupPackingDisabled:(BOOL)disabled { (void)disabled; }

- (void)aliothNoFunctionTables
{
	RW_ONCE("visible and intersection function tables are not implemented; "
		"this binding is dropped\n");
}
- (void)setVisibleFunctionTable:(id)table atBufferIndex:(NSUInteger)index
{
	(void)table; (void)index;
	[self aliothNoFunctionTables];
}
- (void)setVisibleFunctionTables:(const id *)tables withBufferRange:(NSRange)range
{
	(void)tables; (void)range;
	[self aliothNoFunctionTables];
}
- (void)setIntersectionFunctionTable:(id)table atBufferIndex:(NSUInteger)index
{
	(void)table; (void)index;
	[self aliothNoFunctionTables];
}
- (void)setIntersectionFunctionTables:(const id *)tables withBufferRange:(NSRange)range
{
	(void)tables; (void)range;
	[self aliothNoFunctionTables];
}

/* The same as the render encoder's, for the same measured reason: the superclass retains the
 * command buffer in the initialiser and releases it only here, and its -dealloc aborts on an
 * encoder released without this. Nothing has deallocated a compute encoder of ours on the
 * phone yet -- the one that aborted 43 times was the render one, out of warmup_shaders -- so
 * this half is the same fix made before it is measured, not after. */
- (void)endEncoding
{
	[super endEncoding];
}

@end

/*
 * ---------------------------------------------------------------------------------------
 * MTLArgumentEncoder, which on this driver is a RECORDER and not a writer.
 *
 * Metal's encoder writes one 8-byte handle per member into a plain buffer, and those
 * handles are an Apple GPU's descriptors: a Gallium driver, which binds by index, cannot
 * read them. It also does not need to -- the AIR frontend resolves every member of every
 * set to a binding while translating (docs/air.md 8.2) -- so each -setBuffer:atIndex:
 * here RECORDS (resource, Metal id) against (the destination buffer, the destination
 * offset) in the compiler library, and the draw binds every member the pipeline's shaders
 * declare from those records. The buffer's contents are never read, and an argument
 * buffer the application filled by any other means is REFUSED BY NAME at the draw.
 *
 * Two things are deliberate about this object:
 *
 *   - IT HOLDS NO RECORDS ITSELF. Its state is (buffer, offset), and the records live
 *     with the destination buffer in the library, because that is what Metal's own object
 *     model allows: one buffer holds several encodings at several offsets, each reused
 *     across many draws, and an application may release the encoder and go on drawing
 *     with what it encoded.
 *   - -setArgumentBuffer:offset: DOES NOT CLEAR the encoding at that offset, which is
 *     Metal's behaviour: the bytes an earlier encoding wrote there are still there, so a
 *     second encoding that sets three of five members leaves the other two as they were.
 *
 * The layout comes from the module (`air.indirect_buffer`), so `encodedLength` and
 * `alignment` are Apple's own numbers -- 8 bytes per member the set declares and 8 --
 * which matters because the application allocates its buffer from them and then encodes
 * at multiples of them.
 */
@implementation AliothMetalArgumentEncoder {
	AliothMetalDevice *_owner;         /* not retained: the device owns everything here */
	NSString *_label;
	struct rwa_argbuf_layout _layout;
	BOOL _fromModule;                   /* the layout came from a shader, not descriptors */
	AliothMetalBuffer *_destination;   /* what -setArgumentBuffer:offset: named */
	NSUInteger _offset;
	BOOL _complained;
}

/* Conformance declared at runtime, as the device's MTLDeviceSPI is and for the same
 * reason: an application (or Metal's own validation) may ask conformsToProtocol: before
 * it sends anything, and the protocol is only in the process once Metal is. Every method
 * it requires is answered below -- some of them by declining out loud, which is an answer
 * and not an absence. */
+ (void)load
{
	Protocol *p = objc_getProtocol("MTLArgumentEncoder");

	if (p != NULL && !class_conformsToProtocol(self, p) && !class_addProtocol(self, p)) {
		rw_print("class_addProtocol(MTLArgumentEncoder) refused\n");
	}
}

- (instancetype)initWithAliothDevice:(AliothMetalDevice *)device
			       layout:(const struct rwa_argbuf_layout *)layout
			   fromModule:(BOOL)fromModule
{
	self = [super init];
	if (self == nil) {
		return nil;
	}
	_owner = device;
	_layout = *layout;
	_fromModule = fromModule;
	return self;
}

- (void)dealloc
{
	[_label release];
	[_destination release];
	[super dealloc];
}

- (id)device       { return _owner; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label
{
	[_label release];
	_label = [label copy];
}

/* The two numbers an application allocates from, and they are the module's own: 8 bytes
 * per member the set declares, used by this shader or not (air_metal.h). A length of ours
 * that was too small would have the application overlapping its own encodings. */
- (NSUInteger)encodedLength { return _layout.encoded_length; }
- (NSUInteger)alignment     { return _layout.alignment; }

/* Not part of MTLArgumentEncoder: what this encoder is for, so a test can read back the
 * mapping between Metal's [[id(n)]] and the index the GPU is programmed with instead of
 * trusting it. Metal's own pipeline reflection would report the same thing. */
- (NSUInteger)aliothMemberCount { return _layout.member_count; }
- (NSUInteger)aliothMetalIndex  { return _layout.metal_index; }
- (BOOL)aliothMember:(NSUInteger)i id:(NSUInteger *)mid kind:(NSUInteger *)kind
		index:(NSUInteger *)index
{
	if (i >= _layout.member_count) {
		return NO;
	}
	if (mid != NULL) {
		*mid = _layout.members[i].id;
	}
	if (kind != NULL) {
		*kind = _layout.members[i].kind;
	}
	if (index != NULL) {
		*index = _layout.members[i].index;
	}
	return YES;
}

/*
 * The destination. Metal checks the offset against the buffer's length and the encoder's
 * alignment, and so does this -- an application that encodes at an unaligned offset has
 * allocated its buffer from something other than -encodedLength, and every record made
 * afterwards would be keyed by an offset the draw will never look up.
 */
- (void)setArgumentBuffer:(id)buffer offset:(NSUInteger)offset
{
	if (buffer != nil && ![buffer isKindOfClass:[AliothMetalBuffer class]]) {
		rw_print("the argument buffer is a %s and not one of ours, so "
		         "nothing can be encoded into it\n",
		         class_getName(object_getClass(buffer)));
		[_destination release];
		_destination = nil;
		return;
	}
	if (buffer != nil && [buffer mesaBuffer] == NULL) {
		rw_print("the argument buffer did not come from the compiler "
		         "library, so nothing can be encoded into it\n");
		[_destination release];
		_destination = nil;
		return;
	}
	if (buffer != nil && _layout.alignment != 0 && offset % _layout.alignment != 0) {
		rw_print("an argument buffer offset of %lu is not a multiple of "
		         "this encoder's alignment (%u), so the draw would look for the "
		         "encoding somewhere else\n", (unsigned long)offset, _layout.alignment);
		[_destination release];
		_destination = nil;
		return;
	}
	/* Retained, unlike the other back-pointers in this file, and for a measured
	 * reason: the records live in the compiler library WITH that buffer, so an
	 * application that released it while this encoder still pointed at it would have
	 * rwa_buffer_destroy free the records (and scrub them out of everyone else's) and
	 * leave this object holding a freed MTLBuffer to send -mesaBuffer to. Metal's own
	 * encoder outliving its argument buffer is an application's mistake; a crash in
	 * the driver is ours. */
	[buffer retain];
	[_destination release];
	_destination = buffer;
	_offset = offset;
}

/* Metal's array form: the same destination with an element's worth of offset added. The
 * arithmetic is Metal's own -- encodedLength per element -- and it is here rather than
 * declined because an application that encodes an ARRAY of sets is doing nothing this
 * driver cannot record. */
- (void)setArgumentBuffer:(id)buffer startOffset:(NSUInteger)offset
	     arrayElement:(NSUInteger)element
{
	[self setArgumentBuffer:buffer offset:offset + element * _layout.encoded_length];
}

/* Whether this encoder is in a state to record, said once per site: an id past the set's
 * own members is the mistake worth naming, because Metal would write a handle into the
 * buffer and the shader would read a descriptor that is not there. */
- (BOOL)aliothReady:(NSUInteger)index for:(const char *)what
{
	if (_destination == nil) {
		if (!_complained) {
			rw_print("%s was encoded at id %lu with no argument buffer "
			         "set (Metal's -setArgumentBuffer:offset: has to name one "
			         "first)\n", what, (unsigned long)index);
			_complained = YES;
		}
		return NO;
	}
	if (index >= _layout.member_count) {
		/* Which of the two layouts this is matters to whoever reads the line: a
		 * shader's set is the shader's business and an application cannot change
		 * it, while a set described with MTLArgumentDescriptors is the
		 * application's own and the id it just used is one it did not describe. */
		rw_print("%s was encoded at id %lu of %s that declares %u member%s\n", what,
		         (unsigned long)index,
		         _fromModule ? "a set a shader declares" : "an encoder this "
		                       "application described",
		         _layout.member_count, _layout.member_count == 1 ? "" : "s");
		return NO;
	}
	return YES;
}

/*
 * The three that record. The KIND is the call, as it is in Metal; a member encoded with
 * the wrong one is refused at the draw, by name, where the shader's own declaration is in
 * hand -- not here, because one buffer may be encoded for a set this driver has never
 * seen a shader for.
 *
 * The library's sentence is passed through rather than replaced: it names the id and what
 * went wrong with it.
 */
- (void)setBuffer:(id)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	char why[512] = { 0 };

	if (![self aliothReady:index for:"a buffer"]) {
		return;
	}
	if (buffer != nil && ![buffer isKindOfClass:[AliothMetalBuffer class]]) {
		rw_print("the buffer encoded at id %lu is a %s and not one of "
		         "ours\n", (unsigned long)index,
		         class_getName(object_getClass(buffer)));
		return;
	}
	if (mesa.argbuf_encode_buffer([_destination mesaBuffer], _offset, (unsigned)index,
				      [buffer mesaBuffer], offset, why, sizeof(why)) != 0) {
		rw_print("%s\n", why);
	}
}

- (void)setBuffers:(const id *)buffers
	   offsets:(const NSUInteger *)offsets
	 withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setBuffer:buffers[i] offset:offsets ? offsets[i] : 0
			atIndex:range.location + i];
	}
}

- (void)setTexture:(id)texture atIndex:(NSUInteger)index
{
	char why[512] = { 0 };

	if (![self aliothReady:index for:"a texture"]) {
		return;
	}
	if (texture != nil && ![texture isKindOfClass:[AliothMetalTexture class]]) {
		rw_print("the texture encoded at id %lu is a %s and not one of "
		         "ours\n", (unsigned long)index,
		         class_getName(object_getClass(texture)));
		return;
	}
	if (mesa.argbuf_encode_texture([_destination mesaBuffer], _offset, (unsigned)index,
				       [texture mesaTexture], why, sizeof(why)) != 0) {
		rw_print("%s\n", why);
	}
}

- (void)setTextures:(const id *)textures withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setTexture:textures[i] atIndex:range.location + i];
	}
}

- (void)setSamplerState:(id)sampler atIndex:(NSUInteger)index
{
	char why[512] = { 0 };

	if (![self aliothReady:index for:"a sampler"]) {
		return;
	}
	if (sampler != nil && ![sampler isKindOfClass:[AliothMetalSampler class]]) {
		rw_print("the sampler encoded at id %lu is a %s and not one of "
		         "ours\n", (unsigned long)index,
		         class_getName(object_getClass(sampler)));
		return;
	}
	if (mesa.argbuf_encode_sampler([_destination mesaBuffer], _offset, (unsigned)index,
				       [sampler mesaSampler], why, sizeof(why)) != 0) {
		rw_print("%s\n", why);
	}
}

- (void)setSamplerStates:(const id *)samplers withRange:(NSRange)range
{
	for (NSUInteger i = 0; i < range.length; i++) {
		[self setSamplerState:samplers[i] atIndex:range.location + i];
	}
}

/*
 * -constantDataAtIndex: is where an application writes a VALUE member -- an `int` or a
 * `float4` inside the set rather than a descriptor -- and it is answered with the real
 * bytes of the argument buffer at that member's place, which is what Metal answers.
 *
 * Nothing of this driver ever reads those bytes, and that is said here because it is the
 * kind of silence that costs a day: a shader that reads a value out of a set is refused
 * when it is TRANSLATED ("a value read out of the set instead of a descriptor",
 * docs/air.md 8.2.1), so an application writing here is writing into memory no shader of
 * ours will be compiled to read. Answering a real pointer is still the right answer --
 * the write lands in the application's own buffer and nothing is corrupted -- while
 * answering NULL would be a crash in the application's memcpy.
 */
- (void *)constantDataAtIndex:(NSUInteger)index
{
	if (![self aliothReady:index for:"constant data"]) {
		return NULL;
	}
	void *bytes = [_destination contents];

	if (bytes == NULL) {
		return NULL;
	}
	RW_ONCE("-constantDataAtIndex: hands back the argument buffer's own "
		"bytes, and nothing in this driver reads them: a shader that reads a VALUE "
		"out of an argument buffer is refused when it is translated, because every "
		"member this frontend binds is a descriptor\n");
	return (char *)bytes + _offset + 8 * index;
}

/*
 * A SET INSIDE A SET, declined by name. The frontend refuses a nested `air.indirect_buffer`
 * when it translates the shader -- one module of Resident Evil 4's 7 620 has one, the
 * kernel that encodes draws on the GPU -- so an encoder for one would be an object whose
 * records no pipeline could ever ask for.
 */
- (id)newArgumentEncoderForBufferAtIndex:(NSUInteger)index
{
	rw_print("-newArgumentEncoderForBufferAtIndex:%lu asks for an encoder for "
	         "a set INSIDE a set, and this port's frontend refuses a nested argument buffer "
	         "when it translates the shader, so there is nothing to encode for\n",
	         (unsigned long)index);
	return nil;
}

/*
 * The members that are not a buffer, a texture or a sampler. Every one of them is declined
 * BY NAME and for the same reason: the frontend refuses such a member when it translates
 * the shader ("a member that is not a buffer, a texture or a sampler"), so a record here
 * would be a record no draw could use -- and a silent no-op would leave the application
 * believing its set was encoded.
 */
- (void)aliothNoSuchMember:(const char *)what atIndex:(NSUInteger)index
{
	rw_print("%s was encoded at id %lu of an argument buffer, and this port "
	         "binds a buffer, a texture or a sampler member and refuses the rest when the "
	         "shader is translated; this encoding is dropped\n", what, (unsigned long)index);
}

- (void)setRenderPipelineState:(id)state atIndex:(NSUInteger)index
{
	(void)state;
	[self aliothNoSuchMember:"a render pipeline state" atIndex:index];
}
- (void)setRenderPipelineStates:(const id *)states withRange:(NSRange)range
{
	(void)states;
	[self aliothNoSuchMember:"render pipeline states" atIndex:range.location];
}
- (void)setComputePipelineState:(id)state atIndex:(NSUInteger)index
{
	(void)state;
	[self aliothNoSuchMember:"a compute pipeline state" atIndex:index];
}
- (void)setComputePipelineStates:(const id *)states withRange:(NSRange)range
{
	(void)states;
	[self aliothNoSuchMember:"compute pipeline states" atIndex:range.location];
}
- (void)setIndirectCommandBuffer:(id)buffer atIndex:(NSUInteger)index
{
	(void)buffer;
	[self aliothNoSuchMember:"an indirect command buffer" atIndex:index];
}
- (void)setIndirectCommandBuffers:(const id *)buffers withRange:(NSRange)range
{
	(void)buffers;
	[self aliothNoSuchMember:"indirect command buffers" atIndex:range.location];
}
- (void)setAccelerationStructure:(id)structure atIndex:(NSUInteger)index
{
	(void)structure;
	[self aliothNoSuchMember:"an acceleration structure" atIndex:index];
}
- (void)setVisibleFunctionTable:(id)table atIndex:(NSUInteger)index
{
	(void)table;
	[self aliothNoSuchMember:"a visible function table" atIndex:index];
}
- (void)setVisibleFunctionTables:(const id *)tables withRange:(NSRange)range
{
	(void)tables;
	[self aliothNoSuchMember:"visible function tables" atIndex:range.location];
}
- (void)setIntersectionFunctionTable:(id)table atIndex:(NSUInteger)index
{
	(void)table;
	[self aliothNoSuchMember:"an intersection function table" atIndex:index];
}
- (void)setIntersectionFunctionTables:(const id *)tables withRange:(NSRange)range
{
	(void)tables;
	[self aliothNoSuchMember:"intersection function tables" atIndex:range.location];
}

@end

/*
 * ---------------------------------------------------------------------------------------
 * -[MTLFunction newArgumentEncoderWithBufferIndex:], which is a method of METAL'S OWN
 * class and is therefore installed at RUNTIME here rather than written as a category.
 *
 * Two decisions, and the first one is measured. Metal's own implementation cannot work on
 * this port:
 *
 *   -[_MTLFunction newArgumentEncoderWithBufferIndex:] (0x181aef7f4) forwards to
 *   ...reflection:binaryArchives: (0x181aef85c), which asks
 *   -[_MTLFunction reflectionWithOptions:binaryArchives:] (0x181aef458) for the
 *   function's reflection -- and that one calls -compiler, which on this port is
 *   -[_MTLDevice compiler] (0x181aac128), a two-instruction stub answering nil
 *   (docs/metal.md 10.7: everything behind Metal's own compiler is nil here). The
 *   builder then walks `[reflection arguments]`, finds a count of zero, and takes its
 *   failure path (0x181aef924):
 *
 *     MTLReportFailure(0, "-[_MTLFunction newArgumentEncoderWithBufferIndex:reflection:"
 *                      "functionReflection:]", 0x22fc,
 *                      @"bufferIndex %lu does not identify an argument buffer")
 *
 *   and returns nil.
 *
 * So the choice is not between Apple's implementation and ours; it is between nil and an
 * encoder. And what Metal was missing is what this port HAS: -[_MTLFunction bitcodeData]
 * works (docs/metal.md 10.12, checked over all eleven functions of AV1SW.metallib), and
 * the frontend reads the set's layout straight out of those bytes. Resident Evil 4 sends
 * this selector; so does any application that writes `[[id(n)]]` structs in MSL instead
 * of building MTLArgumentDescriptors.
 *
 * The second decision is HOW, and a category is the obvious way and the wrong one: a
 * category on `_MTLFunction` makes this dylib import `_OBJC_CLASS_$__MTLFunction`, and a
 * private class symbol that does not bind is a dylib that does not LOAD -- which would
 * take the whole driver down for every Metal client in the process, not just this
 * selector. The one private class symbol this driver does import,
 * `_OBJC_CLASS_$__MTLDevice`, is imported by IOGPU.framework too and has been measured
 * loading on the phone; `ipsw dyld symaddr -b` finds nothing in the cache that imports
 * _MTLFunction's, so nothing says it would bind. class_replaceMethod needs no symbol at
 * all, and it is the same move ensure_spi already makes for MTLDeviceSPI.
 *
 * What it costs, said plainly: the method is replaced for every MTLFunction in the
 * process, Apple's daemons included. Nothing is lost by that -- the implementation it
 * replaces returns nil for all of them, for the reason above -- and nothing else of
 * _MTLFunction is touched.
 */
static id
rw_function_argument_encoder(id self, SEL cmd, NSUInteger index)
{
	id device = ((id (*)(id, SEL))objc_msgSend)(self, sel_getUid("device"));

	(void)cmd;
	if (![device isKindOfClass:[AliothMetalDevice class]]) {
		rw_print("-newArgumentEncoderWithBufferIndex: on a function whose device is "
		         "a %s and not ours\n", class_getName(object_getClass(device)));
		return nil;
	}
	return [(AliothMetalDevice *)device aliothArgumentEncoderForFunction:self
								  bufferIndex:index];
}

/* The same with Metal's out-parameter, which is answered nil: a reflection object needs
 * Metal's own compiler, and every pipeline path of this driver already says so. */
static id
rw_function_argument_encoder_reflection(id self, SEL cmd, NSUInteger index, id *reflection)
{
	if (reflection != NULL) {
		*reflection = nil;
	}
	return rw_function_argument_encoder(self, cmd, index);
}

/* Installed once per process, from ensure_spi -- which runs at +load (Metal loaded us, so
 * Metal is there) and again before the first device is made (a library can also be
 * brought in by hand, before Metal). A process without Metal's class simply has no
 * MTLFunction to answer for. */
static void
ensure_function_encoder(void)
{
	static BOOL installed;
	Class fn = objc_lookUpClass("_MTLFunction");

	if (installed || fn == NULL) {
		return;
	}
	installed = YES;
	class_replaceMethod(fn, sel_getUid("newArgumentEncoderWithBufferIndex:"),
			    (IMP)rw_function_argument_encoder, "@@:Q");
	class_replaceMethod(fn, sel_getUid("newArgumentEncoderWithBufferIndex:reflection:"),
			    (IMP)rw_function_argument_encoder_reflection, "@@:Q^@");
}

/*
 * ---- (2026-12-06, R-9 S0) boot-arg ca_metal=1: this device inside backboardd, for CoreAnimation's Metal compositor ----
 *
 * CoreAnimation composites with Metal whenever its process has a Metal device, and with OpenGL ES only when
 * MTLCreateSystemDefaultDevice() answers nil (CA::WindowServer::EAGLServer::renderer(); CA_ENABLE_OGL is 1 by default).
 * Once its Metal context is made there is no way back inside CA: its asserts and abort_with_payload end the process
 * (R-9 section 1). So "backboardd on Metal" is this device registered there before EAGLServer is made -- the way
 * libhakios.ui registers it in an application, inject_ui.c metal_for_allowed() -- and "back to OpenGL ES" is not
 * registering it.
 *
 * Off by default. The constructor below does it when this library is loaded into backboardd and the boot-arg is there;
 * in any other process, or without the boot-arg, it returns at once and says nothing. Nothing loads this library into
 * backboardd by itself: libhakios.dylib's backboardd branch has to dlopen it when ca_metal=1 is given (before
 * opengl_es(), so the GL library still loads for the fallback), or build.sh's INJECT name backboardd for it.
 *
 * THE STRIKES. A crash of the compositor is a black screen until launchd has started backboardd again; a Metal
 * compositor that crashed at every start would be a black screen for good. So a registration is counted BEFORE it is
 * tried, in CA_METAL_STRIKES (one number; init.c empties /private/var/tmp at every boot, so it is this boot's count), and
 * cleared only once the compositor has shown that it works: CA_METAL_ALIVE_S alive and CA_METAL_ALIVE_BUFFERS command
 * buffers committed on this device (a still screen keeps the strike until enough frames came). At CA_METAL_STRIKE_LIMIT
 * the device is not registered and CA takes OpenGL ES by itself -- a crash loop costs at most two starts of black
 * (R-9 S2 a). A strike that cannot be written is a registration not made: never Metal without the count that brings
 * the screen back. A start that failed cleanly (no device, no compiler library) takes its strike back. Deleting the
 * file, or a reboot, tries Metal again.
 *
 * THE HANG. A compositor waiting for ever is not a crash and would never count: -commitAndWaitUntilSubmitted, sent at
 * every flush that waits, aborts backboardd when its buffer has not run after CA_METAL_HANG_S -- a strike like any crash
 * (the part of R-9 S2 b that is inside this driver; a hang elsewhere still needs the render_update watchdog).
 *
 * Every decision is one "ca_metal=1: ..." line (aliothmetal[backboardd PID]), for the round script to grep.
 */

/* this boot's strikes; a file that is there and cannot be read or holds no number counts as the limit (the safe side) */
static int
alioth_ca_metal_strikes(void)
{
	char text[24] = "", *end;
	int fd = open(CA_METAL_STRIKES, O_RDONLY);
	ssize_t got;
	long n;

	if (fd < 0) {
		return errno == ENOENT ? 0 : CA_METAL_STRIKE_LIMIT;
	}
	got = read(fd, text, sizeof(text) - 1);
	close(fd);
	text[got > 0 ? got : 0] = '\0';
	n = strtol(text, &end, 10);
	if (end == text || n < 0) {
		return CA_METAL_STRIKE_LIMIT;
	}
	return n > 1000 ? 1000 : (int)n;
}

/* written whole or not at all (a new file renamed over the old: a crash mid-write leaves the old count); 0 removes it.
 * NO with errno set. O_EXCL: /private/var/tmp is everyone's, and a link left there is not followed. */
static BOOL
alioth_ca_metal_set_strikes(int strikes)
{
	char text[24];
	int fd, n, saved;
	BOOL ok;

	if (strikes <= 0) {
		return unlink(CA_METAL_STRIKES) == 0 || errno == ENOENT;
	}
	n = snprintf(text, sizeof(text), "%d\n", strikes);
	(void)unlink(CA_METAL_STRIKES ".new");
	if ((fd = open(CA_METAL_STRIKES ".new", O_WRONLY | O_CREAT | O_EXCL, 0644)) < 0) {
		return NO;
	}
	ok = write(fd, text, (size_t)n) == n;
	if (close(fd) != 0) {
		ok = NO;
	}
	if (ok && rename(CA_METAL_STRIKES ".new", CA_METAL_STRIKES) == 0) {
		return YES;
	}
	saved = errno;
	(void)unlink(CA_METAL_STRIKES ".new");
	errno = saved;
	return NO;
}

static void
alioth_ca_metal_hung(void)
{
	rw_print("ca_metal=1: a command buffer of the compositor had not run %d s after -commitAndWaitUntilSubmitted: "
	         "backboardd is ended (abort) so that the hang counts as a strike (" CA_METAL_STRIKES ")\n",
	         CA_METAL_HANG_S);
	abort();
}

/* the strikes cleared once the compositor works: first asked after CA_METAL_ALIVE_S, then every 5 s until enough
 * command buffers were committed */
static void
alioth_ca_metal_watch(void)
{
	static dispatch_source_t timer;

	timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
	if (timer == NULL) {
		rw_print("ca_metal=1: no timer to clear the strikes with: this start's strike stays\n");
		return;
	}
	dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)CA_METAL_ALIVE_S * (int64_t)NSEC_PER_SEC),
	    5ull * NSEC_PER_SEC, NSEC_PER_SEC);
	dispatch_source_set_event_handler(timer, ^{
		static BOOL waiting_said;
		uint64_t buffers = __atomic_load_n(&alioth_ca_metal_buffers, __ATOMIC_RELAXED);

		if (buffers < CA_METAL_ALIVE_BUFFERS) {
			if (!waiting_said) {
				waiting_said = YES;
				rw_print("ca_metal=1: %d s alive, %llu command buffers so far: the strike stays until %d\n",
				         CA_METAL_ALIVE_S, (unsigned long long)buffers, CA_METAL_ALIVE_BUFFERS);
			}
			return;
		}
		if (alioth_ca_metal_set_strikes(0)) {
			rw_print("ca_metal=1: the compositor runs on Metal (%llu command buffers, %d s or more): strikes cleared\n",
			         (unsigned long long)buffers, CA_METAL_ALIVE_S);
		} else {
			rw_print("ca_metal=1: the strikes could not be cleared (%s): the next start of backboardd counts on\n",
			         strerror(errno));
		}
		dispatch_source_cancel(timer);
	});
	dispatch_resume(timer);
}

static void
alioth_ca_metal_register(void)
{
	void (*add)(id) = (void (*)(id))dlsym(RTLD_DEFAULT, "MTLAddDevice");
	int strikes = alioth_ca_metal_strikes();
	io_service_t service;
	AliothMetalDevice *device;
	id found;

	if (strikes >= CA_METAL_STRIKE_LIMIT) {
		rw_print("ca_metal=1: %d strikes in " CA_METAL_STRIKES " (starts of the compositor on Metal that crashed or "
		         "hung this boot): NOT registered, CoreAnimation composites with OpenGL ES; remove the file or reboot "
		         "to try Metal again\n", strikes);
		return;
	}
	if (add == NULL) {
		rw_print("ca_metal=1: Metal has no MTLAddDevice: not registered, OpenGL ES\n");
		return;
	}
	/* Metal's own discovery first: MTLAddDevice asserts the _deviceArray it makes (inject_ui.c says how that was
	 * learnt), and a device Metal found by itself is left alone */
	found = MTLCreateSystemDefaultDevice();
	if (found != nil) {
		[found release];
		rw_print("ca_metal=1: Metal has a device of its own here already; nothing added\n");
		return;
	}
	if ((service = IOServiceGetMatchingService(0, IOServiceMatching("IOAcceleratorES"))) == IO_OBJECT_NULL) {
		rw_print("ca_metal=1: no IOAcceleratorES service to hand the device: not registered, OpenGL ES\n");
		return;
	}
	/* the strike first: from here on a crash -- the device's own start included, its GPU client and Mesa's screen --
	 * is counted */
	if (!alioth_ca_metal_set_strikes(strikes + 1)) {
		IOObjectRelease(service);
		rw_print("ca_metal=1: the strike could not be written to " CA_METAL_STRIKES " (%s): NOT registered -- never "
		         "Metal in the compositor without the count that brings OpenGL ES back\n", strerror(errno));
		return;
	}
	device = [[AliothMetalDevice alloc] initWithAcceleratorPort:service];
	IOObjectRelease(service);       /* (the device keeps its own reference) */
	if (device == nil || [device mesaDevice] == NULL) {
		/* without the compiler library every pipeline CA asks for would be refused, and CA ends its process on a
		 * pipeline it does not get (create_pipeline_state's abort_with_payload) */
		rw_print("ca_metal=1: %s: not registered, OpenGL ES (the strike taken back)\n", device == nil ?
		         "the device would not start (-initWithAcceleratorPort: gave nil)" :
		         "the device has no compiler library (libhakios.air, a started GPU)");
		[device release];
		(void)alioth_ca_metal_set_strikes(strikes);
		return;
	}
	/* CoreAnimation's own switches for this compositor (R-9 section 1), read from the environment first -- unless
	 * caenv= already named them: the precompiled-pipeline lookup skipped (its 5 MB of pipelines.desc + functions hold
	 * no pipeline for this GPU), and tile shaders off as well as answered NO */
	setenv("CA_DISABLE_PRECOMPILED_PIPELINES", "1", 0);
	setenv("CA_DISABLE_TILE_SHADERS", "1", 0);
	add(device);                    /* (kept for the process's life, as in an application) */
	alioth_ca_metal_armed = YES;
	alioth_ca_metal_watch();
	rw_print("ca_metal=1: the port's Metal device is registered in backboardd before its compositor starts -- strike "
	         "%d of %d (" CA_METAL_STRIKES "), cleared after %d s and %d command buffers\n", strikes + 1,
	         CA_METAL_STRIKE_LIMIT, CA_METAL_ALIVE_S, CA_METAL_ALIVE_BUFFERS);
}

__attribute__((constructor))
static void
alioth_ca_metal_backboardd(void)
{
	char args[1024] = "";
	size_t len = sizeof(args) - 1;
	const char *name = getprogname(), *at;

	if (name == NULL || strcmp(name, "backboardd") != 0 || sysctlbyname("kern.bootargs", args, &len, NULL, 0) != 0) {
		return;
	}
	for (at = args; (at = strstr(at, "ca_metal=1")) != NULL; at += strlen("ca_metal=1")) {
		if ((at == args || at[-1] == ' ') && (at[10] == '\0' || at[10] == ' ')) {
			break;
		}
	}
	if (at == NULL) {
		return;                 /* (off, the default: nothing done, nothing said) */
	}
	@autoreleasepool {
		alioth_ca_metal_register();
	}
}

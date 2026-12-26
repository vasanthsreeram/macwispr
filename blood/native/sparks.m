// Draws the text on its way to the cursor (`particles.blood`): one click-through window with a small Metal layer.
// Motion is a function of time in the vertex shader, so everything is uploaded once.
// The window and its display link exist only while something moves.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <simd/simd.h>
#include "paint.h"

typedef struct { // as in the shader
    simd_float4 from, to;
    simd_float2 viewport, origin, atlas;
    float time, seconds, peak, pad;
} Uniforms;

// What is on its way; there is one flight at a time.
static struct {
    id<MTLBuffer> buffer;
    id<MTLTexture> atlas; // the words, or nil for dots
    CGSize atlas_size;
    uint64_t count;
    double started, seconds, peak;
    bool dark;
} g_flight;

static id<MTLDevice> g_device;
static id<MTLCommandQueue> g_queue;
static id<MTLRenderPipelineState> g_dots, g_words;
static NSPanel *g_window;
static CAMetalLayer *g_layer;
static CADisplayLink *g_sparks_link;
static CGRect g_area; // screen points, y down

static NSString *const kShader = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "\n"
    "struct Dot { float2 start; float2 target; float bend; float delay; float size; float pad; };\n"
    "struct Word { float4 frame; float2 target; float2 atlas; float bend; float delay; float2 pad; };\n"
    "struct Flight {\n"
    "    float4 from; float4 to; float2 viewport; float2 origin; float2 atlas;\n"
    "    float time; float seconds; float peak; float pad;\n"
    "};\n"
    "struct Out { float4 position [[position]]; float2 uv; float4 color; float blur; };\n"
    "\n"
    "// Part of the way, 0 to 1: everybody has arrived when the time is up.\n"
    "static float progress(constant Flight &f, float delay) { return clamp((f.time - delay) / max(f.seconds - 0.10, 0.01), 0.0, 1.0); }\n"
    "\n"
    "// One shallow curve that slows down towards the cursor.\n"
    "static float2 along(float2 a, float2 b, float bend, float t) {\n"
    "    float e = 1.0 - pow(1.0 - t, 2.6);\n"
    "    float2 d = b - a;\n"
    "    float2 side = normalize(float2(-d.y, d.x) + 1e-4);\n"
    "    return mix(a, b, e) + side * (bend + min(length(d) * 0.04, 10.0)) * 4.0 * e * (1.0 - e);\n"
    "}\n"
    "\n"
    "// Soft in and out; gone after three quarters.\n"
    "static float4 tone(constant Flight &f, float t) {\n"
    "    float alpha = f.peak * smoothstep(0.0, 0.22, t) * (1.0 - smoothstep(0.34, 0.75, t));\n"
    "    return float4(mix(f.from.rgb, f.to.rgb, smoothstep(0.0, 0.25, t)), alpha);\n"
    "}\n"
    "\n"
    "static float4 place(constant Flight &f, float2 p) {\n"
    "    return float4((p.x + f.origin.x) / f.viewport.x * 2.0 - 1.0, 1.0 - (p.y + f.origin.y) / f.viewport.y * 2.0, 0.0, 1.0);\n"
    "}\n"
    "\n"
    "vertex Out dotVertex(uint v [[vertex_id]], uint i [[instance_id]], const device Dot *dots [[buffer(0)]], constant Flight &f [[buffer(1)]]) {\n"
    "    Dot d = dots[i];\n"
    "    float t = progress(f, d.delay);\n"
    "    float2 corner = float2(v & 1 ? 1.0 : -1.0, v & 2 ? 1.0 : -1.0);\n"
    "    Out out;\n"
    "    out.position = place(f, along(d.start, d.target, d.bend, t) + corner * d.size);\n"
    "    out.uv = corner;\n"
    "    out.color = tone(f, t);\n"
    "    out.blur = 0.0;\n"
    "    return out;\n"
    "}\n"
    "\n"
    "fragment float4 dotFragment(Out in [[stage_in]]) {\n"
    "    float a = in.color.a * (1.0 - smoothstep(0.35, 1.0, length(in.uv)));\n"
    "    return float4(in.color.rgb * a, a);\n"
    "}\n"
    "\n"
    "vertex Out wordVertex(uint v [[vertex_id]], uint i [[instance_id]], const device Word *words [[buffer(0)]], constant Flight &f [[buffer(1)]]) {\n"
    "    Word w = words[i];\n"
    "    float t = progress(f, w.delay);\n"
    "    float2 corner = float2(v & 1 ? 1.0 : 0.0, v & 2 ? 1.0 : 0.0);\n"
    "    Out out;\n"
    "    out.position = place(f, along(w.frame.xy, w.target, w.bend, t) + corner * w.frame.zw);\n"
    "    out.uv = (w.atlas + corner * w.frame.zw) / f.atlas;\n"
    "    out.color = tone(f, t);\n"
    "    out.blur = 0.4 + 2.6 * smoothstep(0.0, 0.7, t); // points\n"
    "    return out;\n"
    "}\n"
    "\n"
    "fragment float4 wordFragment(Out in [[stage_in]], constant Flight &f [[buffer(1)]], texture2d<float> atlas [[texture(0)]]) {\n"
    "    constexpr sampler s(filter::linear, address::clamp_to_zero);\n"
    "    float sum = 0.0, all = 0.0;\n"
    "    for (int y = -3; y <= 3; y++) for (int x = -3; x <= 3; x++) {\n"
    "        float2 d = float2(x, y) / 3.0;\n"
    "        float w = exp(-dot(d, d) * 2.0);\n"
    "        sum += w * atlas.sample(s, in.uv + d * in.blur * 1.6 / f.atlas).r;\n"
    "        all += w;\n"
    "    }\n"
    "    float a = in.color.a * sum / all;\n"
    "    return float4(in.color.rgb * a, a);\n"
    "}\n";

static id<MTLRenderPipelineState> pipeline(id<MTLDevice> device, id<MTLLibrary> library, NSString *vertex, NSString *fragment) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:vertex];
    d.fragmentFunction = [library newFunctionWithName:fragment];
    MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[0];
    c.pixelFormat = MTLPixelFormatBGRA8Unorm;
    c.blendingEnabled = YES; // premultiplied alpha
    c.sourceRGBBlendFactor = c.sourceAlphaBlendFactor = MTLBlendFactorOne;
    c.destinationRGBBlendFactor = c.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    return [device newRenderPipelineStateWithDescriptor:d error:nil];
}

// Compiling the shader takes a moment, so the app does it at launch, off the main thread.
void mw_sparks_prepare(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLLibrary> library = [device newLibraryWithSource:kShader options:nil error:nil];
        if (!library) return;
        g_words = pipeline(device, library, @"wordVertex", @"wordFragment");
        g_queue = [device newCommandQueue];
        g_device = device;
        g_dots = pipeline(device, library, @"dotVertex", @"dotFragment");
    });
}

uint32_t mw_sparks_available(void) {
    if (NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) return 0;
    mw_sparks_prepare();
    return g_dots && g_words;
}

// The ink of one word: x, y pairs. Any thread.
static NSData *ink_of(NSString *s, NSFont *font) {
    static NSCache<NSString *, NSData *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 600; });
    NSData *known = [cache objectForKey:s];
    if (known) return known;
    NSMutableData *out = [NSMutableData new];
    NSAttributedString *string = [[NSAttributedString alloc] initWithString:s attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: NSColor.whiteColor}];
    NSSize size = string.size;
    int w = (int)ceil(size.width), h = (int)ceil(size.height);
    if (w <= 0 || h <= 0 || w >= 2000) return out;
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, w, gray, (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:NO];
    [string drawAtPoint:NSZeroPoint];
    [NSGraphicsContext restoreGraphicsState];
    const uint8_t *p = CGBitmapContextGetData(c);
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        if (p[y * w + x] <= 90) continue;
        float at[2] = {x + 0.5f, y + 0.5f};
        [out appendBytes:at length:sizeof at];
    }
    CGContextRelease(c);
    [cache setObject:out forKey:s];
    return out;
}

uint64_t mw_sparks_ink(const uint8_t *text, uint64_t n, float *out, uint64_t cap) {
    NSData *d = ink_of([[NSString alloc] initWithBytes:text length:n encoding:NSUTF8StringEncoding] ?: @"", mw_font(14, 1, 1, 0));
    uint64_t k = MIN(d.length / (2 * sizeof(float)), cap / 2);
    memcpy(out, d.bytes, k * 2 * sizeof(float));
    return k;
}

// Prepares words while somebody still speaks, one a line, off the main thread. Then nothing has to be drawn when the key is released.
void mw_sparks_warm(const uint8_t *text, uint64_t n) {
    static dispatch_queue_t queue;
    if (!queue) queue = dispatch_queue_create("macwispr.ink", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    NSString *s = [[NSString alloc] initWithBytes:text length:n encoding:NSUTF8StringEncoding] ?: @"";
    NSFont *font = mw_font(14, 1, 1, 0); // its cache belongs to the main thread
    dispatch_async(queue, ^{ @autoreleasepool { for (NSString *w in [s componentsSeparatedByString:@"\n"]) if (w.length) ink_of(w, font); } });
}

// ---- Drawing ---------------------------------------------------------------------------

// The colour of text with a fifth of the accent colour. On the page it is a middle tone, because
// a dark app may show a light page: readable on both, bright on neither.
static simd_float4 ink_color(double gray) {
    NSColor *tint = [NSColor.controlAccentColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace] ?: NSColor.systemBlueColor;
    simd_float4 accent = simd_make_float4(tint.redComponent, tint.greenComponent, tint.blueComponent, 1);
    return simd_mix(simd_make_float4(gray, gray, gray, 1), accent, simd_make_float4(0.2f, 0.2f, 0.2f, 0));
}

static void draw(id<MTLCommandBuffer> commands, id<MTLTexture> texture, CGRect area, bool dark, double now) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new];
    pass.colorAttachments[0].texture = texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    if (g_flight.count && now >= g_flight.started) {
        Uniforms u = {
            .from = ink_color(g_flight.dark || dark ? 0.95 : 0.1), .to = ink_color(dark ? 0.75 : 0.22),
            .viewport = simd_make_float2(area.size.width, area.size.height), .origin = simd_make_float2(-area.origin.x, -area.origin.y),
            .atlas = simd_make_float2(g_flight.atlas_size.width, g_flight.atlas_size.height),
            .time = now - g_flight.started, .seconds = g_flight.seconds, .peak = g_flight.peak,
        };
        [e setRenderPipelineState:g_flight.atlas ? g_words : g_dots];
        [e setVertexBuffer:g_flight.buffer offset:0 atIndex:0];
        [e setVertexBytes:&u length:sizeof u atIndex:1];
        [e setFragmentBytes:&u length:sizeof u atIndex:1];
        if (g_flight.atlas) [e setFragmentTexture:g_flight.atlas atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:g_flight.count];
    }
    [e endEncoding];
}

static double primary_height(void) { return NSMaxY(NSScreen.screens.firstObject.frame); }

static void land(void) {
    g_flight.buffer = nil;
    g_flight.atlas = nil;
    g_flight.count = 0;
    [g_sparks_link invalidate];
    g_sparks_link = nil;
    [g_window orderOut:nil];
    g_window.contentView = nil;
    g_window = nil;
    g_layer = nil;
}

@interface MWSparks : NSObject
@end
@implementation MWSparks
- (void)tick:(CADisplayLink *)link {
    double now = CACurrentMediaTime();
    if (now - g_flight.started >= g_flight.seconds) { land(); return; }
    @autoreleasepool {
        id<CAMetalDrawable> drawable = [g_layer nextDrawable];
        id<MTLCommandBuffer> commands = [g_queue commandBuffer];
        if (!drawable || !commands) return;
        bool dark = [[NSApp.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua];
        draw(commands, drawable.texture, g_area, dark, now);
        [commands presentDrawable:drawable];
        [commands commit];
    }
}
@end

static void start(id<MTLBuffer> buffer, uint64_t count, double started, double seconds, double peak, bool dark, CGRect area) {
    static MWSparks *ticker;
    if (!ticker) ticker = [MWSparks new];
    if (g_window) land();
    g_flight.buffer = buffer;
    g_flight.count = count;
    g_flight.started = started;
    g_flight.seconds = seconds;
    g_flight.peak = peak;
    g_flight.dark = dark;
    if (mw_sparks_offscreen) return;
    g_area = CGRectIntegral(area);
    g_window = mw_clear_panel();
    g_window.level = NSMainMenuWindowLevel + 3;
    g_window.animationBehavior = NSWindowAnimationBehaviorNone;
    [g_window setFrame:NSMakeRect(g_area.origin.x, primary_height() - CGRectGetMaxY(g_area), g_area.size.width, g_area.size.height) display:NO];
    // Across a big screen at 1x: it keeps the pictures small, and nobody sees it in a third of a second.
    double scale = g_area.size.width * g_area.size.height > 1000 * 700 ? 1 : (g_window.screen ?: NSScreen.mainScreen).backingScaleFactor;
    g_layer = [CAMetalLayer layer];
    g_layer.device = g_device;
    g_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    g_layer.opaque = NO;
    g_layer.framebufferOnly = YES;
    g_layer.maximumDrawableCount = 2;
    g_layer.contentsScale = scale;
    g_layer.drawableSize = CGSizeMake(g_area.size.width * scale, g_area.size.height * scale);
    NSView *view = [NSView new];
    view.layer = g_layer;
    view.wantsLayer = YES;
    g_window.contentView = view;
    g_sparks_link = [NSScreen.mainScreen displayLinkWithTarget:ticker selector:@selector(tick:)];
    [g_sparks_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    [ticker tick:g_sparks_link];
    [g_window orderFrontRegardless];
}

// ---- Called from Blood --------------------------------------------------------------------

void mw_sparks_fly(const float *p, uint64_t n, double started, double seconds, double peak, uint32_t dark, double x, double y, double w, double h) {
    if (!g_dots || n < 8) return;
    g_flight.atlas = nil;
    id<MTLBuffer> b = [g_device newBufferWithBytes:p length:n * sizeof(float) options:MTLResourceStorageModeShared];
    start(b, n / 8, started, seconds, peak, dark, CGRectMake(x, y, w, h));
}

// words: x, y, target x, target y, bend, delay for every line of `text`.
void mw_sparks_glide(const uint8_t *text, uint64_t n, const float *words, uint64_t k, double started, double seconds, double peak, uint32_t dark, double x, double y, double w, double h) {
    enum { MOST = 60, PAD = 6 };
    typedef struct { simd_float4 frame; simd_float2 target, atlas; float bend, delay; simd_float2 pad; } Word;
    if (!g_words) return;
    NSArray<NSString *> *lines = [[[NSString alloc] initWithBytes:text length:n encoding:NSUTF8StringEncoding] ?: @"" componentsSeparatedByString:@"\n"];
    NSDictionary *look = @{NSFontAttributeName: mw_font(14, 1, 1, 0), NSForegroundColorAttributeName: NSColor.whiteColor};
    Word all[MOST];
    NSUInteger count = MIN(MIN(lines.count, k / 6), MOST);
    double ax = 0, ay = 0, wide = 0;
    double tall = ceil([@"Ag" sizeWithAttributes:look].height) + 2 * PAD;
    for (NSUInteger i = 0; i < count; i++) {
        const float *q = words + i * 6;
        double ww = ceil([lines[i] sizeWithAttributes:look].width) + 2 * PAD;
        if (ax + ww > 1000) { ax = 0; ay += tall; }
        all[i] = (Word){simd_make_float4(q[0] - PAD, q[1] - PAD, ww, tall), simd_make_float2(q[2] - PAD, q[3] - PAD), simd_make_float2(ax, ay), q[4], q[5], simd_make_float2(0, 0)};
        ax += ww;
        wide = MAX(wide, ax);
    }
    if (count == 0 || wide > 8000) return;
    int pw = (int)ceil(wide * 2), ph = (int)ceil((ay + tall) * 2);
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGContextRef c = CGBitmapContextCreate(NULL, pw, ph, 8, pw, gray, (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    CGContextScaleCTM(c, 2, 2);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:NO];
    for (NSUInteger i = 0; i < count; i++)
        [lines[i] drawAtPoint:NSMakePoint(all[i].atlas.x + PAD, ph / 2.0 - all[i].atlas.y - tall + PAD) withAttributes:look];
    [NSGraphicsContext restoreGraphicsState];
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:pw height:ph mipmapped:NO];
    id<MTLTexture> atlas = [g_device newTextureWithDescriptor:d];
    [atlas replaceRegion:MTLRegionMake2D(0, 0, pw, ph) mipmapLevel:0 withBytes:CGBitmapContextGetData(c) bytesPerRow:pw];
    CGContextRelease(c);
    id<MTLBuffer> b = [g_device newBufferWithBytes:all length:count * sizeof(Word) options:MTLResourceStorageModeShared];
    if (g_window) land();
    g_flight.atlas = atlas;
    g_flight.atlas_size = CGSizeMake(pw / 2.0, ph / 2.0);
    start(b, count, started, seconds, peak, dark, CGRectMake(x, y, w, h));
}

// Tests: the flight at `now` as a PNG of the given part of the screen.
bool mw_sparks_offscreen;
int32_t mw_sparks_png(double now, double x, double y, double w, double h, double scale, uint32_t dark, const uint8_t *path, uint64_t n) {
    mw_sparks_offscreen = true;
    if (!mw_sparks_available()) return 1;
    @autoreleasepool {
        int pw = (int)lround(w * scale), ph = (int)lround(h * scale);
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:pw height:ph mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget;
        d.storageMode = MTLStorageModeShared;
        id<MTLTexture> t = [g_device newTextureWithDescriptor:d];
        id<MTLCommandBuffer> commands = [g_queue commandBuffer];
        if (g_flight.count && now - g_flight.started >= g_flight.seconds) g_flight.count = 0;
        draw(commands, t, CGRectMake(x, y, w, h), dark, now);
        [commands commit];
        [commands waitUntilCompleted];
        if (getenv("SPARKS_TIME") && g_flight.count) fprintf(stderr, "gpu_ms %.4f\n", (commands.GPUEndTime - commands.GPUStartTime) * 1000);
        NSMutableData *data = [NSMutableData dataWithLength:pw * ph * 4];
        [t getBytes:data.mutableBytes bytesPerRow:pw * 4 fromRegion:MTLRegionMake2D(0, 0, pw, ph) mipmapLevel:0];
        CGColorSpaceRef s = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(data.mutableBytes, pw, ph, 8, pw * 4, s, (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        CGImageRef image = CGBitmapContextCreateImage(c);
        NSString *to = [[NSString alloc] initWithBytes:path length:n encoding:NSUTF8StringEncoding];
        bool ok = [[[[NSBitmapImageRep alloc] initWithCGImage:image] representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:to atomically:NO];
        CGImageRelease(image);
        CGContextRelease(c);
        CGColorSpaceRelease(s);
        return ok ? 0 : 1;
    }
}

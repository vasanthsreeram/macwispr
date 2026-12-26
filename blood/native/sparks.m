// Draws the particle text of `particles.blood`: one click-through window with a small Metal layer.
// Motion is a function of time in the vertex shader, so a word is uploaded once.
// The window and its display link exist only while something moves.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <simd/simd.h>
#include "paint.h"

enum { MOST_GROUPS = 128 };

typedef struct {
    id<MTLBuffer> buffer;
    uint64_t name, count;
    double started, duration, fade, x, y;
    bool flight, dark;
} Group;

typedef struct { // as in the shader
    simd_float4 text, accent;
    simd_float2 viewport, origin;
    float time, duration, fade, flight;
} Uniforms;

static Group g_groups[MOST_GROUPS];
static int g_n;
static id<MTLDevice> g_device;
static id<MTLCommandQueue> g_queue;
static id<MTLRenderPipelineState> g_pipeline;
static NSPanel *g_window;
static CAMetalLayer *g_layer;
static CADisplayLink *g_sparks_link;
static CGRect g_area, g_flight_area; // screen points, y down

static NSString *const kShader = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "\n"
    "struct Particle { float2 start; float2 target; float2 seed; float delay; float size; };\n"
    "struct Group {\n"
    "    float4 textColor; float4 accent; float2 viewport; float2 origin;\n"
    "    float time; float duration; float fade; float isFlight;\n"
    "};\n"
    "struct Out { float4 position [[position]]; float2 uv; float4 color; float shine; };\n"
    "\n"
    "// Swirl in from around the word and settle on the glyph.\n"
    "static float2 formAt(Particle p, float t) {\n"
    "    float e = 1.0 - pow(1.0 - t, 3.0);\n"
    "    float2 from = p.start - p.target;\n"
    "    float turn = (1.0 - e) * (p.seed.x - 0.5) * 2.4;\n"
    "    float2 swirl = float2(from.x * cos(turn) - from.y * sin(turn), from.x * sin(turn) + from.y * cos(turn));\n"
    "    return p.target + swirl * (1.0 - e);\n"
    "}\n"
    "\n"
    "// Sag, then stream along a curve into the text field.\n"
    "static float2 flyAt(Particle p, float t) {\n"
    "    float e = t * t * (3.0 - 2.0 * t);\n"
    "    // Already at the cursor: a small splash, not a dive.\n"
    "    float reach = clamp(length(p.target - p.start) / 160.0, 0.3, 1.0);\n"
    "    float2 sag = p.start + reach * float2((p.seed.x - 0.5) * 14.0, 16.0 + p.seed.y * 22.0);\n"
    "    float2 d = p.target - p.start;\n"
    "    // Gather into a few strands instead of one wide sheet.\n"
    "    float strand = (floor(p.seed.x * 5.0) + 0.5) / 5.0 - 0.5 + (p.seed.y - 0.5) * 0.05;\n"
    "    float2 middle = float2(mix(p.start.x, p.target.x, 0.55), mix(p.start.y, p.target.y, 0.55));\n"
    "    float2 side = normalize(float2(-d.y, d.x) + 1e-4) * strand * min(length(d) * 0.30, 110.0);\n"
    "    float2 bend = middle + side + float2(0.0, 18.0) * reach;\n"
    "    float u = 1.0 - e;\n"
    "    return u*u*u * p.start + 3.0*u*u*e * sag + 3.0*u*e*e * bend + e*e*e * p.target;\n"
    "}\n"
    "\n"
    "vertex Out particleVertex(uint v [[vertex_id]], uint i [[instance_id]],\n"
    "                       const device Particle *particles [[buffer(0)]],\n"
    "                       constant Group &g [[buffer(1)]]) {\n"
    "    Particle p = particles[i];\n"
    "    bool flight = g.isFlight > 0.5;\n"
    "    float span = max(g.duration - (flight ? 0.32 : 0.19), 0.01);\n"
    "    float t = clamp((g.time - p.delay) / span, 0.0, 1.0);\n"
    "    float before = max(t - 0.05, 0.0);\n"
    "    float2 at = flight ? flyAt(p, t) : formAt(p, t);\n"
    "    float2 velocity = at - (flight ? flyAt(p, before) : formAt(p, before));\n"
    "\n"
    "    // Shades of the accent colour, so it shows on light and dark pages.\n"
    "    float3 tint = mix(g.accent.rgb * 0.72, mix(g.accent.rgb, float3(1.0), 0.28), p.seed.y);\n"
    "    float ink, alpha, size;\n"
    "    if (flight) {\n"
    "        // Everything takes the tint at once: the card behind the text is leaving.\n"
    "        ink = (1.0 - smoothstep(0.0, 0.22, t)) * (1.0 - smoothstep(0.02, 0.14, g.time));\n"
    "        alpha = 1.0 - smoothstep(0.86, 1.0, t);\n"
    "        // Mostly fine spray with a few heavy ones.\n"
    "        float heavy = pow(fract(p.seed.y * 7.31 + p.seed.x * 3.7), 7.0);\n"
    "        size = p.size * (1.0 + sin(t * 3.14159) * (0.25 + 2.6 * heavy));\n"
    "    } else {\n"
    "        ink = smoothstep(0.78, 1.0, t);\n"
    "        alpha = smoothstep(0.0, 0.25, t) * (1.0 - smoothstep(0.4, 1.0, (g.time - g.duration) / max(g.fade, 0.001)));\n"
    "        size = p.size * mix(1.3 + p.seed.x * 0.5, 1.0, smoothstep(0.55, 0.9, t));\n"
    "    }\n"
    "    alpha *= mix(1.0, g.textColor.a, ink);\n"
    "\n"
    "    // Stretch along the motion.\n"
    "    float speed = length(velocity);\n"
    "    float2 along = speed > 0.01 ? velocity / speed : float2(0.0, 1.0);\n"
    "    float2 across = float2(-along.y, along.x);\n"
    "    float2 corner = float2(v & 1 ? 1.0 : -1.0, v & 2 ? 1.0 : -1.0);\n"
    "    float stretch = 1.0 + min(speed * 0.16, 2.6);\n"
    "    float2 pixel = g.origin + at + (across * corner.x + along * corner.y * stretch) * size * 0.72;\n"
    "\n"
    "    Out out;\n"
    "    out.position = float4(pixel.x / g.viewport.x * 2.0 - 1.0, 1.0 - pixel.y / g.viewport.y * 2.0, 0.0, 1.0);\n"
    "    out.uv = corner;\n"
    "    out.shine = (1.0 - ink) * smoothstep(1.8, 3.2, size);\n"
    "    out.color = float4(mix(tint, g.textColor.rgb, ink), alpha);\n"
    "    return out;\n"
    "}\n"
    "\n"
    "fragment float4 particleFragment(Out in [[stage_in]]) {\n"
    "    float a = in.color.a * (1.0 - smoothstep(0.55, 1.0, length(in.uv)));\n"
    "    // A highlight on particles big enough to show one.\n"
    "    float spot = 1.0 - smoothstep(0.0, 0.38, length(in.uv - float2(-0.28, -0.30)));\n"
    "    float3 rgb = mix(in.color.rgb, float3(1.0), spot * in.shine * 0.6);\n"
    "    return float4(rgb * a, a);\n"
    "}\n";

// Compiling the shader takes a moment, so the app does it at launch, off the main thread.
void mw_sparks_prepare(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLLibrary> library = [device newLibraryWithSource:kShader options:nil error:nil];
        if (!library) return;
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"particleVertex"];
        d.fragmentFunction = [library newFunctionWithName:@"particleFragment"];
        MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[0];
        c.pixelFormat = MTLPixelFormatBGRA8Unorm;
        c.blendingEnabled = YES; // premultiplied alpha
        c.sourceRGBBlendFactor = c.sourceAlphaBlendFactor = MTLBlendFactorOne;
        c.destinationRGBBlendFactor = c.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        g_pipeline = [device newRenderPipelineStateWithDescriptor:d error:nil];
        g_queue = [device newCommandQueue];
        g_device = device;
    });
}

uint32_t mw_sparks_available(void) {
    if (NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) return 0;
    mw_sparks_prepare();
    return g_pipeline != nil;
}

uint64_t mw_sparks_ink(const uint8_t *text, uint64_t n, float *out, uint64_t cap) {
    NSString *s = [[NSString alloc] initWithBytes:text length:n encoding:NSUTF8StringEncoding] ?: @"";
    NSAttributedString *string = [[NSAttributedString alloc] initWithString:s attributes:@{
        NSFontAttributeName: mw_font(14, 1, 1, 0), NSForegroundColorAttributeName: NSColor.whiteColor}];
    NSSize size = string.size;
    int w = (int)ceil(size.width), h = (int)ceil(size.height);
    if (w <= 0 || h <= 0 || w >= 2000) return 0;
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, w, gray, (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:NO];
    [string drawAtPoint:NSZeroPoint];
    [NSGraphicsContext restoreGraphicsState];
    const uint8_t *p = CGBitmapContextGetData(c);
    uint64_t k = 0;
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        if (p[y * w + x] <= 90 || k * 2 + 2 > cap) continue;
        out[k * 2] = x + 0.5f;
        out[k * 2 + 1] = y + 0.5f;
        k++;
    }
    CGContextRelease(c);
    return k;
}

// ---- Drawing ---------------------------------------------------------------------------

static void draw(id<MTLCommandBuffer> commands, id<MTLTexture> texture, CGRect area, CGPoint card, bool dark, double now) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new];
    pass.colorAttachments[0].texture = texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:g_pipeline];
    NSColor *tint = [NSColor.controlAccentColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace] ?: NSColor.systemBlueColor;
    for (int i = 0; i < g_n; i++) {
        Group *g = &g_groups[i];
        if (now < g->started) continue;
        Uniforms u = {
            .text = dark || g->dark ? simd_make_float4(1, 1, 1, 0.88) : simd_make_float4(0, 0, 0, 0.86),
            .accent = simd_make_float4(tint.redComponent, tint.greenComponent, tint.blueComponent, 1),
            .viewport = simd_make_float2(area.size.width, area.size.height),
            .origin = simd_make_float2(g->x + (g->flight ? 0 : card.x) - area.origin.x, g->y + (g->flight ? 0 : card.y) - area.origin.y),
            .time = now - g->started, .duration = g->duration, .fade = g->fade, .flight = g->flight,
        };
        [e setVertexBuffer:g->buffer offset:0 atIndex:0];
        [e setVertexBytes:&u length:sizeof u atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:g->count];
    }
    [e endEncoding];
}

static double primary_height(void) { return NSMaxY(NSScreen.screens.firstObject.frame); }

static CGRect card_area(void) {
    NSRect f = mw_hud_frame();
    return CGRectMake(NSMinX(f), primary_height() - NSMaxY(f), f.size.width, f.size.height);
}

static void remove_at(int i) {
    g_n--;
    for (; i < g_n; i++) g_groups[i] = g_groups[i + 1];
    g_groups[g_n].buffer = nil;
}

@interface MWSparks : NSObject
@end
@implementation MWSparks
- (void)tick:(CADisplayLink *)link {
    double now = CACurrentMediaTime();
    for (int i = g_n - 1; i >= 0; i--) if (now - g_groups[i].started >= g_groups[i].duration + g_groups[i].fade) remove_at(i);
    if (g_n == 0) {
        [g_sparks_link invalidate];
        g_sparks_link = nil;
        [g_window orderOut:nil];
        g_window.contentView = nil;
        g_window = nil;
        g_layer = nil;
        g_area = g_flight_area = CGRectZero;
        return;
    }
    @autoreleasepool {
        // The window covers the card, and the way to the cursor during a flight.
        CGRect card = card_area(), want = CGRectInset(card, -12, -14);
        bool flight = false;
        for (int i = 0; i < g_n; i++) flight |= g_groups[i].flight;
        if (flight) want = g_flight_area;
        if (!CGRectContainsRect(g_area, want)) {
            g_area = CGRectIntegral(flight || CGRectIsEmpty(g_area) ? want : CGRectUnion(g_area, want));
            [g_window setFrame:NSMakeRect(g_area.origin.x, primary_height() - CGRectGetMaxY(g_area), g_area.size.width, g_area.size.height) display:NO];
            // A flight can cross the whole screen; 1x keeps its buffers small.
            double scale = g_area.size.width * g_area.size.height > 700 * 500 ? 1 : (g_window.screen ?: NSScreen.mainScreen).backingScaleFactor;
            g_layer.contentsScale = scale;
            g_layer.drawableSize = CGSizeMake(g_area.size.width * scale, g_area.size.height * scale);
        }
        id<CAMetalDrawable> drawable = [g_layer nextDrawable];
        id<MTLCommandBuffer> commands = [g_queue commandBuffer];
        if (!drawable || !commands) return;
        bool dark = [[NSApp.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua];
        draw(commands, drawable.texture, g_area, card.origin, dark, now);
        [commands presentDrawable:drawable];
        [commands commit];
    }
}
@end

static void show(void) {
    static MWSparks *ticker;
    if (!ticker) ticker = [MWSparks new];
    if (!g_window) {
        g_window = mw_clear_panel();
        g_window.level = NSMainMenuWindowLevel + 3;
        g_layer = [CAMetalLayer layer];
        g_layer.device = g_device;
        g_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        g_layer.opaque = NO;
        g_layer.framebufferOnly = YES;
        g_layer.maximumDrawableCount = 2;
        NSView *view = [NSView new];
        view.layer = g_layer;
        view.wantsLayer = YES;
        g_window.contentView = view;
    }
    if (!g_sparks_link) {
        g_sparks_link = [NSScreen.mainScreen displayLinkWithTarget:ticker selector:@selector(tick:)];
        [g_sparks_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
    [ticker tick:g_sparks_link];
    [g_window orderFrontRegardless];
}

// ---- Called from Blood --------------------------------------------------------------------

static Group *add(uint64_t name, const float *p, uint64_t n, double started) {
    if (!g_pipeline || n < 8 || g_n == MOST_GROUPS) return NULL;
    Group *g = &g_groups[g_n++];
    *g = (Group){.buffer = [g_device newBufferWithBytes:p length:n * sizeof(float) options:MTLResourceStorageModeShared],
                 .name = name, .count = n / 8, .started = started};
    return g;
}

void mw_sparks_form(uint64_t name, const float *p, uint64_t n, double started, double x, double y, uint32_t dark) {
    for (int i = 0; i < g_n; i++) if (!g_groups[i].flight && g_groups[i].name == name) return;
    Group *g = add(name, p, n, started);
    if (!g) return;
    g->duration = 0.42;
    g->fade = 0.24;
    g->x = x;
    g->y = y;
    g->dark = dark;
    if (!mw_sparks_offscreen) show();
}

void mw_sparks_move(uint64_t name, double x, double y) {
    for (int i = 0; i < g_n; i++) if (!g_groups[i].flight && g_groups[i].name == name) { g_groups[i].x = x; g_groups[i].y = y; }
}

void mw_sparks_drop(uint64_t name) {
    for (int i = g_n - 1; i >= 0; i--) if (!g_groups[i].flight && g_groups[i].name == name) remove_at(i);
}

void mw_sparks_stop_forming(void) {
    for (int i = g_n - 1; i >= 0; i--) if (!g_groups[i].flight) remove_at(i);
}

void mw_sparks_fly(const float *p, uint64_t n, double started, uint32_t dark, double x, double y, double w, double h) {
    while (g_n) remove_at(g_n - 1);
    Group *g = add(0, p, n, started);
    if (!g) return;
    g->duration = 0.78;
    g->flight = true;
    g->dark = dark;
    g_flight_area = CGRectMake(x, y, w, h);
    if (!mw_sparks_offscreen) show();
}

// Tests: the particles at `now` as a PNG of the given part of the screen; the card is at 0, 0.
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
        for (int i = g_n - 1; i >= 0; i--) if (now - g_groups[i].started >= g_groups[i].duration + g_groups[i].fade) remove_at(i);
        draw(commands, t, CGRectMake(x, y, w, h), CGPointZero, dark, now);
        [commands commit];
        [commands waitUntilCompleted];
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

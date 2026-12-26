#include "paint.h"
#include "ui.h"
#include <math.h>

enum { OP_FILL, OP_STROKE, OP_TEXT, OP_SYMBOL, OP_PUSH, OP_POP, OP_CLIP, OP_PARA, OP_SHADOW, OP_HIT, OP_BRAND };
enum { MAX_SURFACES = 8 };

typedef struct {
    uint8_t op, weight, design, flags;
    uint32_t color, text, text_n;
    float x, y, w, h, a, b, alpha;
} Op;

typedef struct { Op *ops; uint32_t n, cap; char *bytes; uint32_t bn, bcap; } List;

static List g_back[MAX_SURFACES], g_front[MAX_SURFACES];
static uint32_t g_now;
void (*mw_paint_changed)(uint32_t surface);
bool mw_paint_live;

static Op *add(uint8_t op) {
    List *l = &g_back[g_now];
    if (l->n == l->cap) { l->cap = l->cap ? l->cap * 2 : 64; l->ops = realloc(l->ops, l->cap * sizeof(Op)); }
    Op *o = &l->ops[l->n++];
    memset(o, 0, sizeof *o);
    o->op = op;
    o->alpha = 1;
    return o;
}

static uint32_t keep(const uint8_t *text, uint64_t n) {
    List *l = &g_back[g_now];
    if (l->bn + n > l->bcap) { l->bcap = (uint32_t)(l->bn + n) * 2 + 256; l->bytes = realloc(l->bytes, l->bcap); }
    memcpy(l->bytes + l->bn, text, n);
    l->bn += (uint32_t)n;
    return l->bn - (uint32_t)n;
}

// ---- Called from Blood ----------------------------------------------------------

void mw_paint_begin(uint32_t surface) {
    g_now = surface < MAX_SURFACES ? surface : 0;
    g_back[g_now].n = g_back[g_now].bn = 0;
}

void mw_paint_end(void) {
    List t = g_front[g_now];
    g_front[g_now] = g_back[g_now];
    g_back[g_now] = t;
    if (mw_paint_changed) mw_paint_changed(g_now);
}

// A box with separate top and bottom corner radii.
void mw_paint_fill(double x, double y, double w, double h, double top, double bottom, uint32_t color, double alpha) {
    Op *o = add(OP_FILL);
    o->x = x; o->y = y; o->w = w; o->h = h; o->a = top; o->b = bottom; o->color = color; o->alpha = alpha;
}

void mw_paint_stroke(double x, double y, double w, double h, double radius, double width, uint32_t color, double alpha) {
    Op *o = add(OP_STROKE);
    o->x = x; o->y = y; o->w = w; o->h = h; o->a = radius; o->b = width; o->color = color; o->alpha = alpha;
}

// `x`, `y` is the top left of the line. style: weight | design << 8 | tabular << 16.
void mw_paint_text(const uint8_t *text, uint64_t n, double x, double y, double size, uint32_t style, uint32_t color, double alpha) {
    uint32_t at = keep(text, n);
    Op *o = add(OP_TEXT);
    o->text = at; o->text_n = (uint32_t)n; o->x = x; o->y = y; o->a = size;
    o->weight = style & 255; o->design = style >> 8 & 255; o->flags = style >> 16 & 255; o->color = color; o->alpha = alpha;
}

// An SF Symbol centred on `x`, `y`.
void mw_paint_symbol(const uint8_t *name, uint64_t n, double x, double y, double size, uint32_t weight, uint32_t color, double alpha) {
    uint32_t at = keep(name, n);
    Op *o = add(OP_SYMBOL);
    o->text = at; o->text_n = (uint32_t)n; o->x = x; o->y = y; o->a = size; o->weight = weight; o->color = color; o->alpha = alpha;
}

// Everything until the matching pop: moved, faded as one, blurred, clipped to a box.
void mw_paint_push(double dx, double dy, double alpha, double blur) {
    Op *o = add(OP_PUSH);
    o->x = dx; o->y = dy; o->alpha = alpha; o->a = blur;
}

void mw_paint_clip(double x, double y, double w, double h, double top, double bottom) {
    Op *o = add(OP_CLIP);
    o->x = x; o->y = y; o->w = w; o->h = h; o->a = top; o->b = bottom;
}

void mw_paint_pop(void) { add(OP_POP); }

void mw_paint_para(const uint8_t *text, uint64_t n, double x, double y, double w, double size, uint32_t style, uint32_t color, double alpha, double gap, uint32_t lines) {
    uint32_t at = keep(text, n);
    Op *o = add(OP_PARA);
    o->text = at; o->text_n = (uint32_t)n; o->x = x; o->y = y; o->w = w; o->a = size; o->b = gap; o->h = lines;
    o->weight = style & 255; o->design = style >> 8 & 255; o->flags = style >> 16 & 255; o->color = color; o->alpha = alpha;
}

void mw_paint_shadow(double x, double y, double w, double h, double radius, double blur, double dy, double alpha) {
    Op *o = add(OP_SHADOW);
    o->x = x; o->y = y; o->w = w; o->h = h; o->a = radius; o->b = blur; o->color = (uint32_t)lround(dy * 16); o->alpha = alpha;
}

void mw_paint_hit(uint32_t id, double x, double y, double w, double h, const uint8_t *name, uint64_t n) {
    uint32_t at = keep(name, n);
    Op *o = add(OP_HIT);
    o->text = at; o->text_n = (uint32_t)n; o->x = x; o->y = y; o->w = w; o->h = h; o->color = id;
}

void mw_paint_brand(uint32_t what, double x, double y, double w, double h, double radius, double alpha) {
    Op *o = add(OP_BRAND);
    o->x = x; o->y = y; o->w = w; o->h = h; o->a = radius; o->color = what; o->alpha = alpha;
}

void mw_paint_hits(uint32_t surface, void (^each)(uint32_t id, CGRect where, NSString *name)) {
    List *l = &g_front[surface < MAX_SURFACES ? surface : 0];
    for (uint32_t i = 0; i < l->n; i++) {
        Op *o = &l->ops[i];
        if (o->op == OP_HIT) each(o->color, CGRectMake(o->x, o->y, o->w, o->h), [[NSString alloc] initWithBytes:l->bytes + o->text length:o->text_n encoding:NSUTF8StringEncoding] ?: @"");
    }
}

// ---- Fonts and colours -------------------------------------------------------------

NSFont *mw_font(double size, uint32_t weight, uint32_t design, uint32_t tabular) {
    static NSMutableDictionary<NSNumber *, NSFont *> *cache;
    if (!cache) cache = [NSMutableDictionary new];
    NSNumber *key = @((uint64_t)lround(size * 64) << 24 | weight << 16 | design << 8 | tabular);
    NSFont *f = cache[key];
    if (f) return f;
    static const CGFloat weights[] = {0, 0.23, 0.3, 0.4, -0.4}; // regular, medium, semibold, bold, light
    CGFloat w = weights[weight < 5 ? weight : 0];
    f = design == 2 ? [NSFont monospacedSystemFontOfSize:size weight:w]
        : tabular ? [NSFont monospacedDigitSystemFontOfSize:size weight:w] : [NSFont systemFontOfSize:size weight:w];
    if (design == 1) f = [NSFont fontWithDescriptor:[f.fontDescriptor fontDescriptorWithDesign:NSFontDescriptorSystemDesignRounded] size:size] ?: f;
    return cache[key] = f;
}

// Below 0x100: colours that follow the appearance. Otherwise 0x1RRGGBB.
static NSColor *color(uint32_t c, double alpha) {
    NSColor *base;
    switch (c) {
        case 0: base = NSColor.labelColor; break;
        case 1: base = NSColor.secondaryLabelColor; break;
        case 2: base = NSColor.tertiaryLabelColor; break;
        case 3: base = NSColor.windowBackgroundColor; break;
        case 4: base = NSColor.controlBackgroundColor; break;
        case 5: base = NSColor.controlAccentColor; break;
        case 6: base = NSColor.systemGreenColor; break;
        case 7: base = NSColor.systemOrangeColor; break;
        case 8: base = NSColor.separatorColor; break;
        case 9: base = NSColor.linkColor; break;
        case 10: base = [NSColor.textColor colorWithAlphaComponent:1]; break; // black or white
        case 11: { // stands in for the window's material
            if (mw_paint_live) return NSColor.clearColor;
            bool dark = [[NSAppearance.currentDrawingAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua];
            base = [NSColor colorWithSRGBRed:dark ? 35 / 255.0 : 241 / 255.0 green:dark ? 35 / 255.0 : 241 / 255.0 blue:dark ? 35 / 255.0 : 241 / 255.0 alpha:1];
            break;
        }
        default: base = [NSColor colorWithSRGBRed:(c >> 16 & 255) / 255.0 green:(c >> 8 & 255) / 255.0 blue:(c & 255) / 255.0 alpha:1];
    }
    return alpha >= 1 ? base : [base colorWithAlphaComponent:base.alphaComponent * alpha];
}

static CTLineRef line(NSString *text, NSFont *f, NSColor *c) {
    NSDictionary *look = c ? @{NSFontAttributeName: f, NSForegroundColorAttributeName: c} : @{NSFontAttributeName: f};
    return CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)[[NSAttributedString alloc] initWithString:text attributes:look]);
}

double mw_text_width(const uint8_t *text, uint64_t n, double size, uint32_t style) {
    NSString *s = [[NSString alloc] initWithBytes:text length:n encoding:NSUTF8StringEncoding] ?: @"";
    CTLineRef l = line(s, mw_font(size, style & 255, style >> 8 & 255, style >> 16 & 255), nil);
    double w = CTLineGetTypographicBounds(l, NULL, NULL, NULL);
    CFRelease(l);
    return w;
}

double mw_text_height(double size, uint32_t style) {
    NSFont *f = mw_font(size, style & 255, style >> 8 & 255, style >> 16 & 255);
    return ceil(f.ascender) + ceil(-f.descender) + f.leading;
}

// A wrapped text, laid out by the system.
static NSTextStorage *para(NSString *text, double w, double size, uint32_t style, NSColor *c, double gap, uint32_t lines) {
    NSMutableParagraphStyle *p = [NSMutableParagraphStyle new];
    p.lineSpacing = gap;
    NSDictionary *look = @{NSFontAttributeName: mw_font(size, style & 255, style >> 8 & 255, style >> 16 & 255),
                           NSForegroundColorAttributeName: c ?: NSColor.labelColor, NSParagraphStyleAttributeName: p};
    NSTextStorage *store = [[NSTextStorage alloc] initWithString:text attributes:look];
    NSLayoutManager *m = [NSLayoutManager new];
    NSTextContainer *box = [[NSTextContainer alloc] initWithSize:NSMakeSize(w, 1e7)];
    box.lineFragmentPadding = 0;
    box.maximumNumberOfLines = lines;
    box.lineBreakMode = lines ? NSLineBreakByTruncatingTail : NSLineBreakByWordWrapping;
    [m addTextContainer:box];
    [store addLayoutManager:m];
    [m ensureLayoutForTextContainer:box];
    return store;
}

double mw_para_height(const uint8_t *text, uint64_t n, double w, double size, uint32_t style, double gap, uint32_t lines) {
    NSString *s = [[NSString alloc] initWithBytes:text length:n encoding:NSUTF8StringEncoding] ?: @"";
    NSTextStorage *store = para(s, w, size, style, nil, gap, lines);
    NSLayoutManager *m = store.layoutManagers[0];
    double h = NSMaxY([m usedRectForTextContainer:m.textContainers[0]]);
    return ceil(h - gap > 0 && gap > 0 ? h - gap : h);
}

// ---- Shapes ------------------------------------------------------------------------

// One of Apple's continuous corners, from the end of one side to the start of the next.
static void corner(CGMutablePathRef p, CGPoint at, CGVector in, CGVector out, double r) {
    #define P(i, o) at.x + in.dx * (i) * r + out.dx * (o) * r, at.y + in.dy * (i) * r + out.dy * (o) * r
    CGPathAddLineToPoint(p, NULL, P(1.528665, 0));
    CGPathAddCurveToPoint(p, NULL, P(1.08849296, 0), P(0.86840694, 0), P(0.63149379, 0.07491139));
    CGPathAddCurveToPoint(p, NULL, P(0.37282383, 0.16905956), P(0.16905956, 0.37282383), P(0.07491139, 0.63149379));
    CGPathAddCurveToPoint(p, NULL, P(0, 0.86840694), P(0, 1.08849296), P(0, 1.52866498));
    #undef P
}

static CGPathRef box(double x, double y, double w, double h, double top, double bottom) {
    CGMutablePathRef p = CGPathCreateMutable();
    double most = MIN(w, h) / 2;
    if (top >= most - 0.01 && bottom >= most - 0.01 && most > 0) {
        CGPathAddRoundedRect(p, NULL, CGRectMake(x, y, w, h), most, most);
        return p;
    }
    double t = MIN(top, most / 1.0), b = MIN(bottom, most / 1.0);
    CGPathMoveToPoint(p, NULL, x + w / 2, y);
    if (t > 0) corner(p, CGPointMake(x + w, y), CGVectorMake(-1, 0), CGVectorMake(0, 1), t); else CGPathAddLineToPoint(p, NULL, x + w, y);
    if (b > 0) corner(p, CGPointMake(x + w, y + h), CGVectorMake(0, -1), CGVectorMake(-1, 0), b); else CGPathAddLineToPoint(p, NULL, x + w, y + h);
    if (b > 0) corner(p, CGPointMake(x, y + h), CGVectorMake(1, 0), CGVectorMake(0, -1), b); else CGPathAddLineToPoint(p, NULL, x, y + h);
    if (t > 0) corner(p, CGPointMake(x, y), CGVectorMake(0, 1), CGVectorMake(1, 0), t); else CGPathAddLineToPoint(p, NULL, x, y);
    CGPathCloseSubpath(p);
    return p;
}

CGPathRef mw_box_path(CGRect r, double radius) { return box(r.origin.x, r.origin.y, r.size.width, r.size.height, radius, radius); }

void mw_paint_replay(uint32_t surface) {
    List *l = &g_front[surface < MAX_SURFACES ? surface : 0];
    CGContextRef c = NSGraphicsContext.currentContext.CGContext;
    int depth = 0;
    bool layers[32] = {0};
    double blurs[33] = {0}; // of the text, in points
    double scale = fabs(CGContextGetCTM(c).a);
    for (uint32_t i = 0; i < l->n; i++) {
        Op *o = &l->ops[i];
        switch (o->op) {
            case OP_FILL: {
                CGPathRef p = box(o->x, o->y, o->w, o->h, o->a, o->b);
                CGContextAddPath(c, p);
                CGContextSetFillColorWithColor(c, color(o->color, o->alpha).CGColor);
                CGContextFillPath(c);
                CGPathRelease(p);
                break;
            }
            case OP_STROKE: {
                double in = o->b / 2;
                CGPathRef p = box(o->x + in, o->y + in, o->w - o->b, o->h - o->b, o->a - in, o->a - in);
                CGContextAddPath(c, p);
                CGContextSetStrokeColorWithColor(c, color(o->color, o->alpha).CGColor);
                CGContextSetLineWidth(c, o->b);
                CGContextStrokePath(c);
                CGPathRelease(p);
                break;
            }
            case OP_TEXT: {
                NSString *s = [[NSString alloc] initWithBytes:l->bytes + o->text length:o->text_n encoding:NSUTF8StringEncoding] ?: @"";
                NSFont *f = mw_font(o->a, o->weight, o->design, o->flags);
                CTLineRef t = line(s, f, color(o->color, o->alpha));
                CGContextSaveGState(c);
                CGContextSetTextMatrix(c, CGAffineTransformIdentity);
                CGContextTranslateCTM(c, o->x, o->y + ceil(f.ascender));
                CGContextScaleCTM(c, 1, -1);
                double soft = blurs[MIN(depth, 32)] * scale; // in pixels
                if (soft < 0.15) {
                    CGContextSetTextPosition(c, 0, 0);
                    CTLineDraw(t, c);
                } else {
                    // A blur of a pixel or less: the sum of copies a pixel apart, with Gaussian weights.
                    int r = soft < 0.6 ? 1 : 2;
                    double sum = 0, weight[5];
                    for (int i = -r; i <= r; i++) sum += weight[i + r] = exp(-i * i / (2 * soft * soft));
                    CGContextBeginTransparencyLayer(c, NULL);
                    CGContextSetBlendMode(c, kCGBlendModePlusLighter);
                    for (int i = -r; i <= r; i++) for (int j = -r; j <= r; j++) {
                        CGContextSetAlpha(c, weight[i + r] * weight[j + r] / (sum * sum));
                        CGContextSetTextPosition(c, i / scale, j / scale);
                        CTLineDraw(t, c);
                    }
                    CGContextEndTransparencyLayer(c);
                }
                CGContextRestoreGState(c);
                CFRelease(t);
                break;
            }
            case OP_SYMBOL: {
                NSString *s = [[NSString alloc] initWithBytes:l->bytes + o->text length:o->text_n encoding:NSUTF8StringEncoding];
                static const CGFloat weights[] = {0, 0.23, 0.3, 0.4, -0.4};
                NSImageSymbolConfiguration *look = [NSImageSymbolConfiguration configurationWithPointSize:o->a weight:weights[o->weight < 5 ? o->weight : 0]];
                look = [look configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationPreferringMonochrome]];
                NSImage *image = [[NSImage imageWithSystemSymbolName:s accessibilityDescription:nil] imageWithSymbolConfiguration:look];
                NSSize z = image.size;
                NSRect at = NSMakeRect(o->x - z.width / 2, o->y - z.height / 2, z.width, z.height);
                // The shape in one colour.
                CGContextSaveGState(c);
                CGContextSetAlpha(c, o->alpha);
                CGContextBeginTransparencyLayerWithRect(c, NSInsetRect(at, -1, -1), NULL);
                [image drawInRect:at fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
                [color(o->color, 1) set];
                NSRectFillUsingOperation(NSInsetRect(at, -1, -1), NSCompositingOperationSourceIn);
                CGContextEndTransparencyLayer(c);
                CGContextRestoreGState(c);
                break;
            }
            case OP_PARA: {
                NSString *s = [[NSString alloc] initWithBytes:l->bytes + o->text length:o->text_n encoding:NSUTF8StringEncoding] ?: @"";
                NSTextStorage *store = para(s, o->w, o->a, o->weight | o->design << 8 | (uint32_t)o->flags << 16, color(o->color, o->alpha), o->b, (uint32_t)o->h);
                NSLayoutManager *m = store.layoutManagers[0];
                [m drawGlyphsForGlyphRange:[m glyphRangeForTextContainer:m.textContainers[0]] atPoint:NSMakePoint(o->x, o->y)];
                break;
            }
            case OP_SHADOW: {
                // Only what lies outside the box: the box itself may be see-through.
                CGPathRef p = box(o->x, o->y, o->w, o->h, o->a, o->a);
                CGContextSaveGState(c);
                CGContextAddRect(c, CGRectInset(CGRectMake(o->x, o->y, o->w, o->h), -200, -200));
                CGContextAddPath(c, p);
                CGContextEOClip(c);
                CGColorRef dark = CGColorCreateGenericGray(0, o->alpha);
                CGContextSetShadowWithColor(c, CGSizeMake(0, -(int32_t)o->color / 16.0 * scale), o->b * 2 * scale, dark);
                CGContextAddPath(c, p);
                CGContextSetGrayFillColor(c, 0, 1);
                CGContextFillPath(c);
                CGColorRelease(dark);
                CGContextRestoreGState(c);
                CGPathRelease(p);
                break;
            }
            case OP_BRAND: mw_brand_draw(c, o->color, CGRectMake(o->x, o->y, o->w, o->h), o->a, o->alpha); break;
            case OP_PUSH:
                CGContextSaveGState(c);
                CGContextTranslateCTM(c, o->x, o->y);
                if (depth < 32) layers[depth] = o->alpha < 1;
                if (o->alpha < 1) { CGContextSetAlpha(c, MAX(0, o->alpha)); CGContextBeginTransparencyLayer(c, NULL); }
                depth++;
                if (depth <= 32) blurs[depth] = o->a;
                break;
            case OP_CLIP: {
                CGPathRef p = box(o->x, o->y, o->w, o->h, o->a, o->b);
                CGContextAddPath(c, p);
                CGContextClip(c);
                CGPathRelease(p);
                break;
            }
            case OP_POP:
                if (depth == 0) break;
                depth--;
                if (depth < 32 && layers[depth]) CGContextEndTransparencyLayer(c);
                CGContextRestoreGState(c);
                break;
        }
    }
}

// Tests: the display list as a PNG, `scale` pixels to a point. Returns 0 when it is written.
int32_t mw_paint_png(uint32_t surface, double w, double h, double scale, uint32_t dark, const uint8_t *path, uint64_t n) {
    __block int32_t failed = 1;
    @autoreleasepool {
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:lround(w * scale) pixelsHigh:lround(h * scale)
            bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        rep = [rep bitmapImageRepByRetaggingWithColorSpace:NSColorSpace.sRGBColorSpace];
        NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:context.CGContext flipped:YES];
        CGContextTranslateCTM(context.CGContext, 0, h * scale);
        CGContextScaleCTM(context.CGContext, scale, -scale);
        [[NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua] performAsCurrentDrawingAppearance:^{
            double t = CFAbsoluteTimeGetCurrent();
            mw_paint_replay(surface);
            if (getenv("PAINT_TIME")) fprintf(stderr, "paint_ms %.3f\n", (CFAbsoluteTimeGetCurrent() - t) * 1000);
        }];
        [NSGraphicsContext restoreGraphicsState];
        NSString *to = [[NSString alloc] initWithBytes:path length:n encoding:NSUTF8StringEncoding];
        failed = ![[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:to atomically:NO];
    }
    return failed;
}

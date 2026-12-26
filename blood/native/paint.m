#include "paint.h"
#include "ui.h"
#include <math.h>
#include <string.h>

enum { OP_FILL, OP_STROKE, OP_TEXT, OP_SYMBOL, OP_PUSH, OP_POP, OP_CLIP, OP_PARA, OP_SHADOW, OP_HIT, OP_BRAND };
enum { MAX_SURFACES = 8, TEXT_CACHE_CAP = 128, WIDTH_CACHE_CAP = 256, SYM_CACHE_CAP = 32, INLINE_TEXT_MAX = 64 };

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

static uint64_t fnv1a(const void *p, size_t n) {
    const uint8_t *b = (const uint8_t *)p;
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < n; i++) { h ^= b[i]; h *= 1099511628211ULL; }
    return h;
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

// ---- Fonts, colours and caches --------------------------------------------------

static uint64_t font_key(double size, uint32_t weight, uint32_t design, uint32_t tabular) {
    return (uint64_t)lround(size * 64.0) << 24 | (uint64_t)(weight & 255) << 16 |
           (uint64_t)(design & 255) << 8 | (uint64_t)(tabular & 255);
}

typedef struct {
    uint64_t key;
    NSFont *font;
    double ascender_ceil;
    double line_height;
} FontSlot;

static FontSlot g_fonts[64];
static uint32_t g_font_n;

static const FontSlot *font_slot(double size, uint32_t weight, uint32_t design, uint32_t tabular) {
    uint64_t key = font_key(size, weight, design, tabular);
    for (uint32_t i = 0; i < MIN(g_font_n, 64u); i++) {
        if (g_fonts[i].key == key) return &g_fonts[i];
    }
    static const CGFloat weights[] = {0, 0.23, 0.3, 0.4, -0.4}; // regular, medium, semibold, bold, light
    CGFloat w = weights[weight < 5 ? weight : 0];
    NSFont *f = design == 2 ? [NSFont monospacedSystemFontOfSize:size weight:w]
        : tabular ? [NSFont monospacedDigitSystemFontOfSize:size weight:w] : [NSFont systemFontOfSize:size weight:w];
    if (design == 1) f = [NSFont fontWithDescriptor:[f.fontDescriptor fontDescriptorWithDesign:NSFontDescriptorSystemDesignRounded] size:size] ?: f;
    uint32_t idx = g_font_n++ % 64; // the oldest makes room
    g_fonts[idx] = (FontSlot){
        .key = key,
        .font = f,
        .ascender_ceil = ceil(f.ascender),
        .line_height = ceil(f.ascender) + ceil(-f.descender) + f.leading,
    };
    return &g_fonts[idx];
}

NSFont *mw_font(double size, uint32_t weight, uint32_t design, uint32_t tabular) { return font_slot(size, weight, design, tabular)->font; }

static bool current_is_dark(void) {
    return [[NSAppearance.currentDrawingAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]]
            isEqual:NSAppearanceNameDarkAqua];
}

// Below 0x100: colours that follow the appearance. Otherwise 0x1RRGGBB.
static NSColor *base_color(uint32_t c, bool dark) {
    switch (c) {
        case 0: return NSColor.labelColor;
        case 1: return NSColor.secondaryLabelColor;
        case 2: return NSColor.tertiaryLabelColor;
        case 3: return NSColor.windowBackgroundColor;
        case 4: return NSColor.controlBackgroundColor;
        case 5: return NSColor.controlAccentColor;
        case 6: return NSColor.systemGreenColor;
        case 7: return NSColor.systemOrangeColor;
        case 8: return NSColor.separatorColor;
        case 9: return NSColor.linkColor;
        case 10: return [NSColor.textColor colorWithAlphaComponent:1];
        case 11: { // stands in for the window's material
            if (mw_paint_live) return NSColor.clearColor;
            double v = dark ? 35 / 255.0 : 241 / 255.0;
            return [NSColor colorWithSRGBRed:v green:v blue:v alpha:1];
        }
        default:
            return [NSColor colorWithSRGBRed:(c >> 16 & 255) / 255.0 green:(c >> 8 & 255) / 255.0 blue:(c & 255) / 255.0 alpha:1];
    }
}

static NSColor *color_with_alpha(uint32_t c, double alpha, bool dark) {
    NSColor *base = base_color(c, dark);
    return alpha >= 1.0 ? base : [base colorWithAlphaComponent:base.alphaComponent * alpha];
}

static CTLineRef make_line(NSString *text, NSFont *f, NSColor *c) {
    NSDictionary *look = c ? @{NSFontAttributeName: f, NSForegroundColorAttributeName: c} : @{NSFontAttributeName: f};
    return CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)[[NSAttributedString alloc] initWithString:text attributes:look]);
}

// Fixed-size open-addressed width cache: eliminates CoreText layout on unchanged words/timers.
typedef struct {
    uint64_t hash, fkey;
    uint16_t len;
    double width;
    char text[INLINE_TEXT_MAX];
} WidthEntry;
static WidthEntry g_wcache[WIDTH_CACHE_CAP];

double mw_text_width(const uint8_t *text, uint64_t n, double size, uint32_t style) {
    uint32_t wt = style & 255, des = style >> 8 & 255, tab = style >> 16 & 255;
    uint64_t fkey = font_key(size, wt, des, tab);
    if (n <= INLINE_TEXT_MAX) {
        uint64_t h = fnv1a(text, (size_t)n) ^ (fkey * 0x9e3779b97f4a7c15ULL);
        WidthEntry *e = &g_wcache[h & (WIDTH_CACHE_CAP - 1)];
        if (e->hash == h && e->fkey == fkey && e->len == (uint16_t)n && (n == 0 || memcmp(e->text, text, (size_t)n) == 0)) {
            return e->width;
        }
        NSString *s = [[NSString alloc] initWithBytes:text length:(NSUInteger)n encoding:NSUTF8StringEncoding] ?: @"";
        CTLineRef l = make_line(s, font_slot(size, wt, des, tab)->font, nil);
        double w = CTLineGetTypographicBounds(l, NULL, NULL, NULL);
        CFRelease(l);
        e->hash = h; e->fkey = fkey; e->len = (uint16_t)n; e->width = w;
        if (n > 0) memcpy(e->text, text, (size_t)n);
        return w;
    }
    NSString *s = [[NSString alloc] initWithBytes:text length:(NSUInteger)n encoding:NSUTF8StringEncoding] ?: @"";
    CTLineRef l = make_line(s, font_slot(size, wt, des, tab)->font, nil);
    double w = CTLineGetTypographicBounds(l, NULL, NULL, NULL);
    CFRelease(l);
    return w;
}

double mw_text_height(double size, uint32_t style) {
    return font_slot(size, style & 255, style >> 8 & 255, style >> 16 & 255)->line_height;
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

// Fixed-size CTLine cache keyed by (text, font, color, dark); alpha is applied via CGContextSetAlpha.
typedef struct {
    uint64_t hash, fkey;
    uint32_t color;
    uint16_t len;
    uint8_t dark;
    CTLineRef line;
    char text[INLINE_TEXT_MAX];
} LineEntry;
static LineEntry g_lcache[TEXT_CACHE_CAP];

static CTLineRef cached_line(const char *bytes, uint32_t n, const FontSlot *fs, uint32_t col, bool dark, bool *owned) {
    // Skip cache for dynamic system accent/link colours (user could change accent) or very long strings.
    if (n <= INLINE_TEXT_MAX && col != 5 && col != 9 && col != 11) {
        uint64_t h = fnv1a(bytes, n) ^ (fs->key * 0x9e3779b97f4a7c15ULL) ^ ((uint64_t)col << 1) ^ (uint64_t)dark;
        LineEntry *e = &g_lcache[h & (TEXT_CACHE_CAP - 1)];
        if (e->line && e->hash == h && e->fkey == fs->key && e->color == col && e->dark == (uint8_t)dark &&
            e->len == (uint16_t)n && (n == 0 || memcmp(e->text, bytes, n) == 0)) {
            *owned = false;
            return e->line;
        }
        NSString *s = [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding] ?: @"";
        CTLineRef l = make_line(s, fs->font, base_color(col, dark));
        if (e->line) CFRelease(e->line);
        e->line = l; e->hash = h; e->fkey = fs->key; e->color = col; e->dark = (uint8_t)dark; e->len = (uint16_t)n;
        if (n > 0) memcpy(e->text, bytes, n);
        *owned = false;
        return l;
    }
    NSString *s = [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding] ?: @"";
    *owned = true;
    return make_line(s, fs->font, base_color(col, dark));
}

// Fixed-size cache of SF Symbols, as shapes without a colour.
typedef struct {
    uint64_t hash;
    uint32_t size_q, weight;
    uint16_t len;
    char name[48];
    NSImage *image;
} SymEntry;
static SymEntry g_scache[SYM_CACHE_CAP];

static NSImage *cached_symbol(const char *bytes, uint32_t n, double size, uint32_t weight) {
    uint32_t sq = (uint32_t)lround(size * 16.0);
    uint64_t h = fnv1a(bytes, n) ^ ((uint64_t)sq << 32) ^ ((uint64_t)weight << 24);
    SymEntry *e = &g_scache[(h ^ h >> 32) & (SYM_CACHE_CAP - 1)];
    if (e->image && e->hash == h && e->size_q == sq && e->weight == weight && e->len == (uint16_t)n && memcmp(e->name, bytes, n) == 0) return e->image;
    NSString *s = [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding] ?: @"";
    static const CGFloat weights[] = {0, 0.23, 0.3, 0.4, -0.4};
    NSImageSymbolConfiguration *look = [NSImageSymbolConfiguration configurationWithPointSize:size weight:weights[weight < 5 ? weight : 0]];
    look = [look configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationPreferringMonochrome]];
    NSImage *image = [[NSImage imageWithSystemSymbolName:s accessibilityDescription:nil] imageWithSymbolConfiguration:look];
    if (!image || n > sizeof e->name) return image;
    e->hash = h; e->size_q = sq; e->weight = weight; e->len = (uint16_t)n;
    memcpy(e->name, bytes, n);
    e->image = image;
    return image;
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
    double most = MIN(w, h) / 2;
    if (top >= most - 0.01 && bottom >= most - 0.01 && most > 0) {
        return CGPathCreateWithRoundedRect(CGRectMake(x, y, w, h), most, most, NULL);
    }
    CGMutablePathRef p = CGPathCreateMutable();
    double t = MIN(top, most), b = MIN(bottom, most);
    CGPathMoveToPoint(p, NULL, x + w / 2, y);
    if (t > 0) corner(p, CGPointMake(x + w, y), CGVectorMake(-1, 0), CGVectorMake(0, 1), t); else CGPathAddLineToPoint(p, NULL, x + w, y);
    if (b > 0) corner(p, CGPointMake(x + w, y + h), CGVectorMake(0, -1), CGVectorMake(-1, 0), b); else CGPathAddLineToPoint(p, NULL, x + w, y + h);
    if (b > 0) corner(p, CGPointMake(x, y + h), CGVectorMake(1, 0), CGVectorMake(0, -1), b); else CGPathAddLineToPoint(p, NULL, x, y + h);
    if (t > 0) corner(p, CGPointMake(x, y), CGVectorMake(0, 1), CGVectorMake(1, 0), t); else CGPathAddLineToPoint(p, NULL, x, y);
    CGPathCloseSubpath(p);
    return p;
}

CGPathRef mw_box_path(CGRect r, double radius) { return box(r.origin.x, r.origin.y, r.size.width, r.size.height, radius, radius); }

// Returns true when every op up to the matching OP_POP is non-overlapping (so multiplying child
// alpha directly is pixel-identical to an offscreen CGContextBeginTransparencyLayer, without its cost).
static bool push_children_disjoint(const List *l, uint32_t push_idx, uint32_t *out_pop_idx) {
    CGRect rects[64];
    int nrect = 0;
    bool ok = true;
    int depth = 1;
    uint32_t j = push_idx + 1;
    for (; j < l->n && depth > 0; j++) {
        const Op *o = &l->ops[j];
        if (o->op == OP_PUSH) { depth++; ok = false; continue; }
        if (o->op == OP_POP) { depth--; if (depth == 0) break; continue; }
        if (!ok || depth != 1) continue;
        if (o->op == OP_STROKE || o->op == OP_CLIP || o->op == OP_PARA || o->op == OP_SHADOW || o->op == OP_BRAND) { ok = false; continue; }
        if (o->op == OP_FILL) {
            if (nrect >= 64) { ok = false; continue; }
            CGRect r = CGRectMake(o->x, o->y, o->w, o->h);
            for (int k = 0; k < nrect; k++) if (CGRectIntersectsRect(rects[k], r)) { ok = false; break; }
            rects[nrect++] = r;
        } else if (o->op == OP_TEXT || o->op == OP_SYMBOL) {
            // Words/symbols laid out by hud.blood never overlap each other or bars,
            // as long as no OP_FILL spans them. Conservatively verify against any fills.
            if (nrect > 0) {
                CGRect r = (o->op == OP_SYMBOL)
                    ? CGRectMake(o->x - o->a, o->y - o->a, o->a * 2, o->a * 2)
                    : CGRectMake(o->x, o->y, o->text_n * o->a, o->a * 1.6);
                for (int k = 0; k < nrect; k++) if (CGRectIntersectsRect(rects[k], r)) { ok = false; break; }
            }
        }
    }
    if (out_pop_idx) *out_pop_idx = j;
    return ok && depth == 0;
}

void mw_paint_replay(uint32_t surface) {
    List *l = &g_front[surface < MAX_SURFACES ? surface : 0];
    CGContextRef c = NSGraphicsContext.currentContext.CGContext;
    if (!c || l->n == 0) return;
    bool dark = current_is_dark();

    int depth = 0;
    bool layers[32] = {0};
    double alpha_stack[33];
    alpha_stack[0] = 1.0;
    double blurs[33] = {0}; // of the text, in points
    double scale = fabs(CGContextGetCTM(c).a);

    for (uint32_t i = 0; i < l->n; i++) {
        Op *o = &l->ops[i];
        double ga = alpha_stack[depth < 32 ? depth : 32];
        switch (o->op) {
            case OP_FILL: {
                double a = o->alpha * ga;
                if (a <= 0.0005) break;
                CGContextSetFillColorWithColor(c, color_with_alpha(o->color, a, dark).CGColor);
                if (o->a <= 0.0 && o->b <= 0.0) {
                    CGContextFillRect(c, CGRectMake(o->x, o->y, o->w, o->h));
                } else {
                    CGPathRef p = box(o->x, o->y, o->w, o->h, o->a, o->b);
                    CGContextAddPath(c, p);
                    CGContextFillPath(c);
                    CGPathRelease(p);
                }
                break;
            }
            case OP_STROKE: {
                double a = o->alpha * ga;
                if (a <= 0.0005) break;
                double in = o->b / 2;
                CGPathRef p = box(o->x + in, o->y + in, o->w - o->b, o->h - o->b, o->a - in, o->a - in);
                CGContextAddPath(c, p);
                CGContextSetStrokeColorWithColor(c, color_with_alpha(o->color, a, dark).CGColor);
                CGContextSetLineWidth(c, o->b);
                CGContextStrokePath(c);
                CGPathRelease(p);
                break;
            }
            case OP_TEXT: {
                double a = o->alpha * ga;
                if (a <= 0.0005) break;
                const FontSlot *fs = font_slot(o->a, o->weight, o->design, o->flags);
                bool owned = false;
                CTLineRef t = cached_line(l->bytes + o->text, o->text_n, fs, o->color, dark, &owned);
                CGContextSaveGState(c);
                if (a < 0.9995) CGContextSetAlpha(c, a);
                CGContextSetTextMatrix(c, CGAffineTransformIdentity);
                CGContextTranslateCTM(c, o->x, o->y + fs->ascender_ceil);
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
                if (owned) CFRelease(t);
                break;
            }
            case OP_SYMBOL: {
                double a = o->alpha * ga;
                if (a <= 0.0005) break;
                NSImage *image = cached_symbol(l->bytes + o->text, o->text_n, o->a, o->weight);
                if (!image) break;
                NSSize z = image.size;
                NSRect at = NSMakeRect(o->x - z.width / 2, o->y - z.height / 2, z.width, z.height);
                // The shape in one colour.
                CGContextSaveGState(c);
                CGContextSetAlpha(c, a);
                CGContextBeginTransparencyLayerWithRect(c, NSInsetRect(at, -1, -1), NULL);
                [image drawInRect:at fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
                [base_color(o->color, dark) set];
                NSRectFillUsingOperation(NSInsetRect(at, -1, -1), NSCompositingOperationSourceIn);
                CGContextEndTransparencyLayer(c);
                CGContextRestoreGState(c);
                break;
            }
            case OP_PARA: {
                NSString *s = [[NSString alloc] initWithBytes:l->bytes + o->text length:o->text_n encoding:NSUTF8StringEncoding] ?: @"";
                NSTextStorage *store = para(s, o->w, o->a, o->weight | o->design << 8 | (uint32_t)o->flags << 16, color_with_alpha(o->color, o->alpha * ga, dark), o->b, (uint32_t)o->h);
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
                CGColorRef shade = CGColorCreateGenericGray(0, o->alpha * ga);
                CGContextSetShadowWithColor(c, CGSizeMake(0, -(int32_t)o->color / 16.0 * scale), o->b * 2 * scale, shade);
                CGContextAddPath(c, p);
                CGContextSetGrayFillColor(c, 0, 1);
                CGContextFillPath(c);
                CGColorRelease(shade);
                CGContextRestoreGState(c);
                CGPathRelease(p);
                break;
            }
            case OP_BRAND: mw_brand_draw(c, o->color, CGRectMake(o->x, o->y, o->w, o->h), o->a, o->alpha * ga); break;
            case OP_PUSH: {
                uint32_t pop_idx = i;
                bool disjoint = (o->alpha < 0.9995) ? push_children_disjoint(l, i, &pop_idx) : true;
                if (o->alpha <= 0.0005 && pop_idx < l->n) {
                    i = pop_idx; // skip invisible subtree entirely
                    break;
                }
                CGContextSaveGState(c);
                if (o->x != 0.0f || o->y != 0.0f) CGContextTranslateCTM(c, o->x, o->y);
                bool need_layer = (o->alpha < 0.9995) && !disjoint;
                if (depth < 32) {
                    layers[depth] = need_layer;
                    alpha_stack[depth + 1] = need_layer ? ga : (ga * MAX(0.0, (double)o->alpha));
                }
                if (need_layer) {
                    CGContextSetAlpha(c, MAX(0.0, (double)o->alpha));
                    CGRect clip_rect = CGContextGetClipBoundingBox(c); // in the coordinates of the moved content
                    if (!CGRectIsEmpty(clip_rect) && !CGRectIsInfinite(clip_rect))
                        CGContextBeginTransparencyLayerWithRect(c, clip_rect, NULL);
                    else
                        CGContextBeginTransparencyLayer(c, NULL);
                }
                depth++;
                if (depth <= 32) blurs[depth] = o->a;
                break;
            }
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

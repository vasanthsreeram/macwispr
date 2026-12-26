// The app's own surfaces, in the middle of a display list: graphite with an ember glow, and the logo.
#import <AppKit/AppKit.h>
#include "ui.h"

enum { BRAND = 1, TILE = 2, BACKDROP = 3, LOGO = 4, GLOW = 5 };

static CGColorRef rgb(double r, double g, double b, double a) { return (CGColorRef)CFAutorelease(CGColorCreateSRGB(r, g, b, a)); }

static void gradient(CGContextRef c, CGColorRef a, CGColorRef b, CGPoint from, CGPoint to) {
    CGGradientRef g = CGGradientCreateWithColors(NULL, (__bridge CFArrayRef)@[(__bridge id)a, (__bridge id)b], NULL);
    CGContextDrawLinearGradient(c, g, from, to, kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
}

static void glow(CGContextRef c, CGPoint at, double radius, double alpha) {
    CGGradientRef g = CGGradientCreateWithColors(NULL, (__bridge CFArrayRef)@[(__bridge id)rgb(1, 0.27, 0.23, alpha), (__bridge id)rgb(1, 0.27, 0.23, 0)], NULL);
    CGContextDrawRadialGradient(c, g, at, 0, at, radius, 0);
    CGGradientRelease(g);
}

static NSImage *logo(void) {
    static NSImage *image;
    if (!image) {
        image = [NSImage imageNamed:@"AppIcon"];
        // Development tools have no bundle.
        if (!image) image = [[NSImage alloc] initWithContentsOfFile:NSProcessInfo.processInfo.environment[@"MACWISPR_LOGO"] ?: @""];
    }
    return image;
}

void mw_brand_draw(CGContextRef c, uint32_t what, CGRect r, double radius, double alpha) {
    double scale = fabs(CGContextGetCTM(c).a);
    if (what == GLOW) { // a status dot with its light; the colour is the caller's: 0 green, 1 orange
        CGColorRef colour = (radius > 0 ? NSColor.systemOrangeColor : NSColor.systemGreenColor).CGColor;
        CGContextSaveGState(c);
        CGColorRef light = CGColorCreateCopyWithAlpha(colour, 0.6);
        CGContextSetShadowWithColor(c, CGSizeZero, 6 * scale, light);
        CGColorRelease(light);
        CGContextSetFillColorWithColor(c, colour);
        CGContextFillEllipseInRect(c, r);
        CGContextRestoreGState(c);
        return;
    }
    if (what == LOGO) {
        CGContextSaveGState(c);
        if (radius > 0) CGContextSetShadowWithColor(c, CGSizeMake(0, -8 * scale), 36 * scale, rgb(1, 0.27, 0.23, 0.25));
        [logo() drawInRect:r fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:alpha respectFlipped:YES hints:@{NSImageHintInterpolation: @(NSImageInterpolationHigh)}];
        CGContextRestoreGState(c);
        return;
    }
    CGPathRef p = mw_box_path(r, radius);
    CGContextSaveGState(c);
    CGContextAddPath(c, p);
    CGContextClip(c);
    gradient(c, rgb(0.25, 0.25, 0.28, 1), rgb(0.07, 0.07, 0.09, 1), r.origin, CGPointMake(r.origin.x, CGRectGetMaxY(r)));
    if (what == BRAND) glow(c, CGPointMake(r.origin.x + 0.85 * r.size.width, r.origin.y + 1.1 * r.size.height), 320, 0.28);
    if (what == BACKDROP) glow(c, CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r)), 70, 0.45);
    CGContextRestoreGState(c);
    CGPathRelease(p);
    if (what == BACKDROP) return;
    double line = what == TILE ? 0.5 : 1;
    CGPathRef edge = mw_box_path(CGRectInset(r, line / 2, line / 2), radius - line / 2);
    CGContextAddPath(c, edge);
    CGContextSetStrokeColorWithColor(c, rgb(1, 1, 1, 0.08));
    CGContextSetLineWidth(c, line);
    CGContextStrokePath(c);
    CGPathRelease(edge);
}

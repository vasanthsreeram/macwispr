// Windows whose content Blood draws: the view with its clickable places, and the problem banner.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include "paint.h"

// ---- A place to click --------------------------------------------------------------------

@interface MWHit : NSAccessibilityElement
@property uint32_t number;
@end
@implementation MWHit
- (BOOL)accessibilityPerformPress { mw_post(EV_HIT, @"", self.number); return YES; }
@end

@implementation MWPaintView {
    uint32_t _down;
}
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (void)drawRect:(NSRect)dirty { mw_paint_replay(self.surface); }

- (uint32_t)hitAt:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    __block uint32_t found = 0;
    mw_paint_hits(self.surface, ^(uint32_t id, CGRect where, NSString *name) { if (CGRectContainsPoint(where, p)) found = id; });
    return found;
}
- (void)mouseDown:(NSEvent *)event { _down = [self hitAt:event]; }
- (void)mouseUp:(NSEvent *)event {
    uint32_t up = [self hitAt:event];
    if (up && up == _down) mw_post(EV_HIT, @"", up);
    _down = 0;
}
- (void)resetCursorRects {
    mw_paint_hits(self.surface, ^(uint32_t id, CGRect where, NSString *name) { [self addCursorRect:where cursor:NSCursor.pointingHandCursor]; });
}
- (BOOL)isAccessibilityElement { return NO; }
- (NSArray *)accessibilityChildren {
    NSMutableArray *all = [NSMutableArray arrayWithArray:[super accessibilityChildren] ?: @[]];
    mw_paint_hits(self.surface, ^(uint32_t id, CGRect where, NSString *name) {
        MWHit *e = [MWHit accessibilityElementWithRole:NSAccessibilityButtonRole frame:[self.window convertRectToScreen:[self convertRect:where toView:nil]] label:name parent:self];
        e.number = id;
        [all addObject:e];
    });
    return all;
}
@end

// ---- Problem banner ------------------------------------------------------------------------

static NSPanel *g_banner;
static MWPaintView *g_banner_view;
static NSVisualEffectView *g_banner_glass;

// Under the menu bar of the screen the pointer is on. `say` is read out by VoiceOver.
void mw_banner_show(uint32_t surface, double w, double h, const uint8_t *say, uint64_t n) {
    if (!g_banner) {
        g_banner = mw_clear_panel();
        g_banner.ignoresMouseEvents = NO;
        g_banner.level = NSStatusWindowLevel;
        g_banner.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
        NSView *root = [NSView new];
        g_banner_glass = [NSVisualEffectView new];
        g_banner_glass.state = NSVisualEffectStateActive;
        g_banner_glass.material = NSVisualEffectMaterialPopover;
        g_banner_glass.wantsLayer = YES;
        g_banner_glass.layer.cornerCurve = kCACornerCurveContinuous;
        g_banner_glass.layer.cornerRadius = 14;
        g_banner_glass.layer.masksToBounds = YES;
        g_banner_view = [MWPaintView new];
        [root addSubview:g_banner_glass];
        [root addSubview:g_banner_view];
        g_banner.contentView = root;
        mw_paint_live = true;
    }
    g_banner_view.surface = surface;
    NSScreen *screen = NSScreen.mainScreen;
    for (NSScreen *s in NSScreen.screens) if (NSMouseInRect(NSEvent.mouseLocation, s.frame, NO)) screen = s;
    NSRect v = screen.visibleFrame;
    [g_banner setFrame:NSMakeRect(NSMidX(v) - w / 2, NSMaxY(v) - h, w, h) display:NO];
    g_banner_view.frame = NSMakeRect(0, 0, w, h);
    g_banner_glass.frame = NSMakeRect(20, 26, w - 40, h - 34); // the card, without the room for its shadow
    g_banner_view.needsDisplay = YES;
    [g_banner orderFrontRegardless];
    [g_banner invalidateCursorRectsForView:g_banner_view];
    NSString *text = [[NSString alloc] initWithBytes:say length:n encoding:NSUTF8StringEncoding] ?: @"";
    NSAccessibilityPostNotificationWithUserInfo(NSApp, NSAccessibilityAnnouncementRequestedNotification,
        @{NSAccessibilityAnnouncementKey: text, NSAccessibilityPriorityKey: @(NSAccessibilityPriorityHigh)});
}

void mw_banner_hide(void) { [g_banner orderOut:nil]; }

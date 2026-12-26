// The menu bar icon and the panel under it. Blood decides what they show.
#import <AppKit/AppKit.h>
#include "paint.h"
#include "ui.h"

enum { PANEL = 4 };
enum { READY, LISTENING, WRITING, DONE, FAILED, SETUP, LOADING, MEETING };

@interface MWBar : NSObject <NSPopoverDelegate>
@end

static MWBar *g_bar;
static NSStatusItem *g_item;
static NSPopover *g_popover;
static MWPaintView *g_panel;
static NSRunningApplication *g_before; // the app in front before the panel opened

@implementation MWBar
// Blood draws the panel first and then shows it.
- (void)clicked:(id)sender {
    if (g_popover.shown) [g_popover performClose:nil];
    else mw_post(EV_PANEL, @"", 1);
}
- (void)popoverDidClose:(NSNotification *)note {
    [g_item.button highlight:NO];
    mw_post(EV_PANEL, @"", 0);
}
@end

void mw_bar_start(void) {
    g_bar = [MWBar new];
    g_item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    g_item.button.target = g_bar;
    g_item.button.action = @selector(clicked:);
    [g_item.button sendActionOn:NSEventMaskLeftMouseUp];
}

static NSImage *icon(NSString *name, NSColor *tint) {
    NSImageSymbolConfiguration *look = [NSImageSymbolConfiguration configurationWithPointSize:15 weight:NSFontWeightSemibold];
    NSImage *image = [[NSImage imageWithSystemSymbolName:name accessibilityDescription:@"MacWispr"] imageWithSymbolConfiguration:look];
    if (!tint) { image.template = YES; return image; }
    NSImage *shape = image;
    image = [NSImage imageWithSize:shape.size flipped:NO drawingHandler:^BOOL(NSRect r) {
        [tint set];
        NSRectFill(r);
        [shape drawInRect:r fromRect:NSZeroRect operation:NSCompositingOperationDestinationIn fraction:1];
        return YES;
    }];
    image.template = NO;
    return image;
}

// `title` stands beside the icon: the time, or how long it took.
void mw_bar_state(uint32_t state, const uint8_t *title, uint64_t n, const uint8_t *tip, uint64_t k) {
    static NSString *last;
    NSString *t = [[NSString alloc] initWithBytes:title length:n encoding:NSUTF8StringEncoding] ?: @"", *help = [[NSString alloc] initWithBytes:tip length:k encoding:NSUTF8StringEncoding] ?: @"";
    NSString *now = [NSString stringWithFormat:@"%u|%@|%@", state, t, help];
    if ([now isEqual:last]) return;
    last = now;
    NSStatusBarButton *b = g_item.button;
    NSString *name = @"waveform.circle";
    NSColor *tint = nil;
    double width = 0;
    switch (state) {
        case LISTENING: name = @"mic.fill"; tint = NSColor.systemRedColor; width = 72; break;
        case WRITING: name = @"ellipsis.circle.fill"; tint = NSColor.systemOrangeColor; width = 56; break;
        case DONE: name = @"checkmark.circle.fill"; tint = NSColor.systemGreenColor; width = 64; break;
        case FAILED: name = @"exclamationmark.circle.fill"; tint = NSColor.systemOrangeColor; break;
        case MEETING: name = @"record.circle.fill"; tint = NSColor.systemRedColor; width = 76; break;
    }
    b.image = icon(name, tint);
    b.contentTintColor = tint;
    b.appearsDisabled = state == SETUP;
    b.toolTip = help;
    b.accessibilityLabel = help;
    if (t.length) {
        g_item.length = width; // fixed, so that the icons beside it do not move with every second
        b.imagePosition = NSImageLeading;
        b.attributedTitle = [[NSAttributedString alloc] initWithString:[@" " stringByAppendingString:t] attributes:@{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightSemibold], NSForegroundColorAttributeName: tint ?: NSColor.labelColor}];
    } else {
        g_item.length = NSSquareStatusItemLength;
        b.title = @"";
        b.imagePosition = NSImageOnly;
    }
}

void mw_extra_height(NSView *view, double height) {
    if (view != g_panel) return;
    [view setFrameSize:NSMakeSize(300, height)];
    g_popover.contentSize = NSMakeSize(300, height);
}

// Makes the view, so that Blood can draw into it before it is seen.
void mw_panel_show(double height) {
    if (!g_popover) {
        g_panel = [[MWPaintView alloc] initWithFrame:NSMakeRect(0, 0, 300, height)];
        g_panel.surface = PANEL;
        NSViewController *c = [NSViewController new];
        c.view = g_panel;
        g_popover = [NSPopover new];
        g_popover.behavior = NSPopoverBehaviorTransient;
        g_popover.animates = NO;
        g_popover.delegate = g_bar;
        g_popover.contentViewController = c;
    }
    mw_extra_height(g_panel, height);
    if (g_popover.shown || !g_item.button.window) return;
    [g_popover showRelativeToRect:g_item.button.bounds ofView:g_item.button preferredEdge:NSRectEdgeMinY];
    [g_item.button highlight:YES];
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (front.processIdentifier != getpid()) g_before = front;
    [NSApp activateIgnoringOtherApps:YES];
}

// Gives the keyboard back to the app that had it, so that text can go there.
void mw_panel_back(void) { [g_before activateWithOptions:0]; }

void mw_panel_hide(void) { [g_popover performClose:nil]; }

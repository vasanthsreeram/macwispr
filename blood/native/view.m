// The view that shows what Blood has drawn, with the real controls and clickable places that belong to it.
// Blood names everything by number; what a control reports comes back as an event with that number.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include "paint.h"
#include "ui.h"

static NSString *text_of(const uint8_t *p, uint64_t n) { return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @""; }

// ---- A place to click --------------------------------------------------------------------

@implementation MWHitView {
    bool _inside;
}
- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
// As for a button: only with "Keyboard navigation" on in System Settings.
- (BOOL)acceptsFirstResponder { return NSApp.fullKeyboardAccessEnabled; }
- (BOOL)canBecomeKeyView { return self.acceptsFirstResponder && !self.hiddenOrHasHiddenAncestor; }
- (void)drawFocusRingMask { [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:6 yRadius:6] fill]; }
- (NSRect)focusRingMaskBounds { return self.bounds; }
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:NSCursor.pointingHandCursor]; }
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *a in self.trackingAreas.copy) [self removeTrackingArea:a];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp | NSTrackingInVisibleRect owner:self userInfo:nil]];
}
- (void)mouseEntered:(NSEvent *)event { mw_post(EV_HOVER, @"in", self.number); }
- (void)mouseExited:(NSEvent *)event { mw_post(EV_HOVER, @"out", self.number); }
- (void)mouseDown:(NSEvent *)event { _inside = true; mw_post(EV_HOVER, @"down", self.number); }
- (void)mouseUp:(NSEvent *)event {
    bool over = NSPointInRect([self convertPoint:event.locationInWindow fromView:nil], self.bounds);
    mw_post(EV_HOVER, over ? @"in" : @"out", self.number);
    if (_inside && over) mw_post(EV_HIT, @"", self.number);
    _inside = false;
}
- (void)keyDown:(NSEvent *)event {
    NSString *c = event.charactersIgnoringModifiers;
    if ([c isEqual:@" "] || [c isEqual:@"\r"]) mw_post(EV_HIT, @"", self.number);
    else [super keyDown:event];
}
- (void)rightMouseDown:(NSEvent *)event {
    if (!self.items) { [super rightMouseDown:event]; return; }
    [NSMenu popUpContextMenu:mw_menu(self.items, -1, self) withEvent:event forView:self];
}
- (void)picked:(NSMenuItem *)item { mw_post(EV_VALUE, @(item.tag).stringValue, self.number); }
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityButtonRole; }
- (BOOL)accessibilityPerformPress { mw_post(EV_HIT, @"", self.number); return YES; }
@end

// One item a line; "-" is a separator, "#Title" a heading. Tags count the lines.
NSMenu *mw_menu(NSString *lines, NSInteger checked, id target) {
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    NSInteger i = 0;
    for (NSString *line in [lines componentsSeparatedByString:@"\n"]) {
        if ([line isEqual:@"-"]) [menu addItem:NSMenuItem.separatorItem];
        else if ([line hasPrefix:@"#"]) [menu addItem:[NSMenuItem sectionHeaderWithTitle:[line substringFromIndex:1]]];
        else {
            NSMenuItem *item = [menu addItemWithTitle:line action:@selector(picked:) keyEquivalent:@""];
            item.target = target;
            item.tag = i;
            item.state = i == checked ? NSControlStateValueOn : NSControlStateValueOff;
        }
        i++;
    }
    return menu;
}

// ---- The view --------------------------------------------------------------------------------

// What Blood asked for since the last mw_ui_begin.
@interface MWWant : NSObject
@property uint32_t number, kind, sort;
@property NSRect frame;
@property NSString *text, *name, *more;
@property double value, low, high, step;
@end
@implementation MWWant
@end

static NSMutableArray<MWWant *> *g_wants;
static NSHashTable<MWPaintView *> *g_views;

@implementation MWPaintView {
    NSMutableDictionary<NSNumber *, NSView *> *_hits, *_controls;
}
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    _hits = [NSMutableDictionary new];
    _controls = [NSMutableDictionary new];
    if (!g_views) g_views = [NSHashTable weakObjectsHashTable];
    [g_views addObject:self];
    return self;
}
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)drawRect:(NSRect)dirty { mw_paint_replay(self.surface); }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; self.needsDisplay = YES; }

// ---- Reports from the controls ----

- (void)pressed:(NSView *)v { mw_post(EV_HIT, @"", v.tag); }
- (void)switched:(NSControl *)v { mw_post(EV_VALUE, v.integerValue ? @"1" : @"0", v.tag); }
- (void)slid:(NSSlider *)v { mw_post(EV_VALUE, @(v.doubleValue).stringValue, v.tag); }
- (void)segment:(NSSegmentedControl *)v { mw_post(EV_VALUE, @(v.selectedSegment).stringValue, v.tag); }
- (void)picked:(NSMenuItem *)item { mw_post(EV_VALUE, @(item.tag).stringValue, item.menu.supermenu ? 0 : [item.menu.title integerValue]); }
- (void)popped:(NSPopUpButton *)v { mw_post(EV_VALUE, @(v.selectedItem.tag).stringValue, v.tag); }
- (void)entered:(NSTextField *)v { mw_post(EV_VALUE, @"return", v.tag); }
- (void)controlTextDidChange:(NSNotification *)note { NSTextField *f = note.object; mw_post(EV_TEXT, f.stringValue, f.tag); }
- (void)textDidChange:(NSNotification *)note { MWEditor *t = note.object; mw_post(EV_TEXT, t.string, t.number); }

// ---- Bringing the controls in line with what Blood wants ----

- (NSView *)make:(MWWant *)w {
    switch (w.sort) {
        case UI_BUTTON: {
            NSButton *b = [NSButton buttonWithTitle:w.text target:self action:@selector(pressed:)];
            b.tag = w.number;
            return b;
        }
        case UI_SWITCH: {
            NSControl *s = w.kind & UI_CHECKBOX ? (NSControl *)[NSButton checkboxWithTitle:w.text target:self action:@selector(switched:)] : [NSSwitch new];
            s.controlSize = w.kind & UI_SMALL ? NSControlSizeMini : NSControlSizeRegular;
            s.target = self;
            s.action = @selector(switched:);
            s.tag = w.number;
            return s;
        }
        case UI_SLIDER: {
            NSSlider *s = [NSSlider sliderWithTarget:self action:@selector(slid:)];
            s.continuous = YES;
            s.tag = w.number;
            return s;
        }
        case UI_SEGMENTS: {
            NSArray *names = [w.text componentsSeparatedByString:@"\n"];
            NSSegmentedControl *s = [NSSegmentedControl segmentedControlWithLabels:names trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(segment:)];
            s.segmentDistribution = NSSegmentDistributionFillEqually;
            s.tag = w.number;
            return s;
        }
        case UI_POPUP: {
            NSPopUpButton *p = [[NSPopUpButton alloc] initWithFrame:w.frame pullsDown:NO];
            p.target = self;
            p.action = @selector(popped:);
            p.tag = w.number;
            if (w.kind & UI_CLEAR) p.transparent = YES; // Blood draws what it looks like
            return p;
        }
        case UI_FIELD: {
            if (w.kind & UI_EDITOR) {
                NSScrollView *scroll = [NSScrollView new];
                MWEditor *t = [[MWEditor alloc] initWithFrame:NSMakeRect(0, 0, w.frame.size.width, w.frame.size.height)];
                t.number = w.number;
                t.delegate = (id)self;
                t.richText = NO;
                t.allowsUndo = YES;
                t.font = [NSFont systemFontOfSize:13];
                t.drawsBackground = NO;
                t.textContainerInset = NSMakeSize(1, 6);
                t.autoresizingMask = NSViewWidthSizable;
                t.string = w.text;
                scroll.drawsBackground = NO;
                scroll.hasVerticalScroller = YES;
                scroll.autohidesScrollers = YES;
                scroll.documentView = t;
                return scroll;
            }
            NSTextField *f = w.kind & UI_SEARCH ? [NSSearchField new] : [NSTextField textFieldWithString:@""];
            f.stringValue = w.text;
            f.delegate = (id)self;
            f.target = self;
            f.action = @selector(entered:);
            f.tag = w.number;
            return f;
        }
        case UI_LABEL: {
            NSTextField *f = [NSTextField wrappingLabelWithString:@""];
            f.selectable = YES;
            f.allowsEditingTextAttributes = NO;
            f.tag = w.number;
            return f;
        }
    }
    return [NSView new];
}

- (void)update:(NSView *)v from:(MWWant *)w {
    v.accessibilityLabel = w.name;
    if ([v isKindOfClass:NSControl.class]) ((NSControl *)v).enabled = !(w.kind & UI_DISABLED);
    switch (w.sort) {
        case UI_BUTTON: mw_style_button((NSButton *)v, w.text, w.name, w.kind); break;
        case UI_SWITCH:
            if (((NSControl *)v).integerValue != (NSInteger)w.value) ((NSControl *)v).integerValue = (NSInteger)w.value;
            break;
        case UI_SLIDER: {
            NSSlider *s = (NSSlider *)v;
            s.minValue = w.low;
            s.maxValue = w.high;
            // A step without its marks: the value is rounded where it is used.
            if (fabs(s.doubleValue - w.value) > w.step / 2 + 1e-9) s.doubleValue = w.value;
            break;
        }
        case UI_SEGMENTS: ((NSSegmentedControl *)v).selectedSegment = (NSInteger)w.value; break;
        case UI_POPUP: {
            NSPopUpButton *p = (NSPopUpButton *)v;
            if (![p.toolTip isEqual:w.name]) p.toolTip = w.name;
            if (![w.text isEqual:p.identifier]) {
                p.identifier = w.text;
                p.menu = mw_menu(w.text, -1, nil);
                for (NSMenuItem *i in p.menu.itemArray) i.action = nil;
            }
            [p selectItemWithTag:(NSInteger)w.value];
            break;
        }
        case UI_FIELD: {
            NSString *given = objc_getAssociatedObject(v, "given");
            if (w.kind & UI_EDITOR) {
                NSTextView *t = ((NSScrollView *)v).documentView;
                if (given && ![given isEqual:w.text] && ![t.string isEqual:w.text]) t.string = w.text;
                t.accessibilityLabel = w.name;
            } else {
                NSTextField *f = (NSTextField *)v;
                f.placeholderString = w.more;
                // Never under the fingers of somebody who is typing.
                if (![f.stringValue isEqual:w.text] && (!f.currentEditor || !w.text.length)) f.stringValue = w.text;
            }
            objc_setAssociatedObject(v, "given", w.text, OBJC_ASSOCIATION_COPY);
            break;
        }
        case UI_LABEL: {
            NSTextField *f = (NSTextField *)v;
            uint32_t style = w.kind;
            NSMutableParagraphStyle *p = [NSMutableParagraphStyle new];
            p.lineSpacing = w.step;
            f.attributedStringValue = [[NSAttributedString alloc] initWithString:w.text attributes:@{
                NSFontAttributeName: mw_font(w.value, style & 255, style >> 8 & 255, style >> 16 & 255),
                NSForegroundColorAttributeName: w.low ? NSColor.secondaryLabelColor : NSColor.labelColor, NSParagraphStyleAttributeName: p}];
            break;
        }
    }
}

- (void)place:(NSView *)v from:(MWWant *)w {
    NSRect r = w.frame;
    // A height of 0 means the control's own; it is then centred on y.
    if (r.size.height == 0) {
        NSSize s = v.fittingSize;
        if (r.size.width == 0) r.size.width = s.width;
        r.origin.y -= s.height / 2;
        r.size.height = s.height;
    }
    // The text field's own lines are a little taller than the drawn ones, and it leaves out a last line that does not fit.
    if (w.sort == UI_LABEL) r.size.height = MAX(r.size.height, ceil([((NSTextField *)v).cell cellSizeForBounds:NSMakeRect(0, 0, r.size.width, 1e6)].height));
    if (w.kind & UI_RIGHT && w.sort != UI_LABEL) r.origin.x -= r.size.width; // x is the right edge
    if (!NSEqualRects(v.frame, r)) v.frame = r;
}

- (void)take:(NSArray<MWWant *> *)wants {
    NSMutableDictionary *old = _controls;
    _controls = [NSMutableDictionary new];
    for (MWWant *w in wants) {
        // The same number with another sort of control is another control.
        NSNumber *key = @((uint64_t)w.sort << 40 | (uint64_t)(w.sort == UI_FIELD ? w.kind & (UI_EDITOR | UI_SEARCH) : 0) << 48 | w.number);
        NSView *v = old[key];
        if (!v) { v = [self make:w]; [self addSubview:v]; }
        [old removeObjectForKey:key];
        _controls[key] = v;
        [self update:v from:w];
        [self place:v from:w];
        if (w.sort == UI_FIELD && w.kind & UI_FOCUS && ![objc_getAssociatedObject(v, "focused") boolValue]) {
            objc_setAssociatedObject(v, "focused", @YES, OBJC_ASSOCIATION_RETAIN);
            [self.window makeFirstResponder:w.kind & UI_EDITOR ? ((NSScrollView *)v).documentView : v];
        }
    }
    for (NSView *v in old.allValues) [v removeFromSuperview];

    NSMutableDictionary *gone = _hits;
    _hits = [NSMutableDictionary new];
    mw_paint_hits(self.surface, ^(uint32_t number, CGRect where, NSString *name) {
        MWHitView *v = (MWHitView *)gone[@(number)];
        if (!v) {
            v = [[MWHitView alloc] initWithFrame:where];
            v.number = number;
            [self addSubview:v positioned:NSWindowBelow relativeTo:nil]; // under the real controls
        }
        [gone removeObjectForKey:@(number)];
        self->_hits[@(number)] = v;
        // "name\ttool tip\tmenu lines"
        NSArray *parts = [name componentsSeparatedByString:@"\t"];
        v.accessibilityLabel = parts[0];
        v.toolTip = parts.count > 1 && [parts[1] length] ? parts[1] : nil;
        v.items = parts.count > 2 ? parts[2] : nil;
        if (!NSEqualRects(v.frame, where)) v.frame = where;
    });
    for (NSView *v in gone.allValues) [v removeFromSuperview];
    self.needsDisplay = YES;
}
@end

@implementation MWEditor
@end

void mw_style_button(NSButton *b, NSString *title, NSString *name, uint32_t kind) {
    b.controlSize = kind & UI_SMALL ? NSControlSizeSmall : kind & UI_LARGE ? NSControlSizeLarge : NSControlSizeRegular;
    b.font = [NSFont systemFontOfSize:[NSFont systemFontSizeForControlSize:b.controlSize == NSControlSizeLarge ? NSControlSizeRegular : b.controlSize]];
    b.keyEquivalent = kind & UI_RETURN ? @"\r" : kind & UI_ESCAPE ? @"\e" : @"";
    b.keyEquivalentModifierMask = kind & UI_COMMAND ? NSEventModifierFlagCommand : 0;
    b.hasDestructiveAction = (kind & UI_RED) != 0;
    if (kind & UI_SYMBOL) { // the title names an SF Symbol
        b.image = [NSImage imageWithSystemSymbolName:title accessibilityDescription:name];
        b.imagePosition = NSImageOnly;
        b.bordered = NO;
        b.title = @"";
        b.toolTip = name;
    } else if (kind & UI_LINK) {
        b.bordered = NO;
        b.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{NSForegroundColorAttributeName: NSColor.linkColor, NSFontAttributeName: b.font}];
    } else if (kind & UI_RED) {
        b.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{NSForegroundColorAttributeName: kind & UI_DISABLED ? NSColor.disabledControlTextColor : NSColor.systemRedColor, NSFontAttributeName: b.font}];
    } else if (kind & UI_STRONG && !(kind & UI_DISABLED)) {
        b.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{NSForegroundColorAttributeName: NSColor.whiteColor, NSFontAttributeName: b.font}];
    } else if (![b.title isEqual:title]) b.title = title;
    if (!(kind & (UI_SYMBOL | UI_LINK))) b.bezelColor = kind & UI_STRONG && !(kind & UI_DISABLED) ? NSColor.controlAccentColor : nil;
}

// ---- Called from Blood -----------------------------------------------------------------------

void mw_ui_begin(uint32_t surface) {
    mw_paint_begin(surface);
    g_wants = [NSMutableArray new];
}

static MWWant *want(uint32_t sort, uint32_t number, double x, double y, double w, double h, const uint8_t *text, uint64_t n, const uint8_t *name, uint64_t k, uint32_t kind) {
    MWWant *v = [MWWant new];
    v.sort = sort;
    v.number = number;
    v.frame = NSMakeRect(x, y, w, h);
    v.text = text_of(text, n);
    v.name = text_of(name, k);
    v.kind = kind;
    [g_wants addObject:v];
    return v;
}

void mw_ui_button(uint32_t number, double x, double y, double w, const uint8_t *title, uint64_t n, const uint8_t *name, uint64_t k, uint32_t kind) {
    want(UI_BUTTON, number, x, y, w, 0, title, n, k ? name : title, k ? k : n, kind);
}
void mw_ui_switch(uint32_t number, double x, double y, uint32_t on, const uint8_t *name, uint64_t k, uint32_t kind) {
    want(UI_SWITCH, number, x, y, 0, 0, name, k, name, k, kind).value = on;
}
void mw_ui_slider(uint32_t number, double x, double y, double w, double value, double low, double high, double step, const uint8_t *name, uint64_t k) {
    MWWant *v = want(UI_SLIDER, number, x, y, w, 0, name, k, name, k, 0);
    v.value = value; v.low = low; v.high = high; v.step = step;
}
void mw_ui_segments(uint32_t number, double x, double y, double w, const uint8_t *titles, uint64_t n, uint32_t selected, const uint8_t *name, uint64_t k, uint32_t kind) {
    want(UI_SEGMENTS, number, x, y, w, 0, titles, n, name, k, kind).value = selected;
}
void mw_ui_popup(uint32_t number, double x, double y, double w, double h, const uint8_t *items, uint64_t n, uint32_t selected, const uint8_t *name, uint64_t k, uint32_t kind) {
    want(UI_POPUP, number, x, y, w, h, items, n, name, k, kind).value = selected;
}
void mw_ui_field(uint32_t number, double x, double y, double w, double h, const uint8_t *text, uint64_t n, const uint8_t *hint, uint64_t m, const uint8_t *name, uint64_t k, uint32_t kind) {
    want(UI_FIELD, number, x, y, w, h, text, n, name, k, kind).more = text_of(hint, m);
}
void mw_ui_label(uint32_t number, double x, double y, double w, double h, const uint8_t *text, uint64_t n, double size, uint32_t style, uint32_t second, double gap) {
    // The text field insets its text by 2 points; the drawn text does not.
    MWWant *v = want(UI_LABEL, number, x - 2, y, w + 4, h, text, n, text, 0, style);
    v.value = size; v.low = second; v.step = gap;
}

double mw_ui_button_width(const uint8_t *title, uint64_t n, uint32_t kind) {
    static NSButton *b;
    if (!b) b = [NSButton buttonWithTitle:@"" target:nil action:nil];
    b.bordered = YES;
    mw_style_button(b, text_of(title, n), @"", kind & ~UI_SYMBOL);
    double w = ceil(b.fittingSize.width);
    return w;
}

void mw_ui_end(uint32_t surface, double height) {
    mw_paint_end();
    NSArray *wants = g_wants;
    g_wants = nil;
    for (MWPaintView *v in g_views.allObjects) {
        if (v.surface != surface) continue;
        [v take:wants];
        mw_ui_height(v, height);
    }
}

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
    [g_banner_view take:@[]];
    [g_banner orderFrontRegardless];
    NSAccessibilityPostNotificationWithUserInfo(NSApp, NSAccessibilityAnnouncementRequestedNotification,
        @{NSAccessibilityAnnouncementKey: text_of(say, n), NSAccessibilityPriorityKey: @(NSAccessibilityPriorityHigh)});
}

void mw_banner_hide(void) { [g_banner orderOut:nil]; }

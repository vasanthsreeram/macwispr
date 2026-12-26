// The window toolkit: `ui.blood` describes it. Implemented in view.m, window.m and brand.m.
#pragma once
#import <AppKit/AppKit.h>

// Sorts of controls.
enum { UI_BUTTON = 1, UI_SWITCH, UI_SLIDER, UI_SEGMENTS, UI_POPUP, UI_FIELD, UI_LABEL };
// Kinds, as `ui.blood` numbers them.
enum {
    UI_SMALL = 1, UI_LARGE = 2, UI_RETURN = 16, UI_ESCAPE = 32, UI_RED = 64, UI_LINK = 128, UI_DISABLED = 256, UI_COMMAND = 512, UI_SYMBOL = 1024,
    UI_CHECKBOX = 2048, UI_CLEAR = 4096, UI_SEARCH = 8192, UI_EDITOR = 16384, UI_FOCUS = 32768, UI_RIGHT = 65536, UI_STRONG = 131072,
};
// Events; the first 14 are in host.m and paint.h.
enum { EV_VALUE = 15, EV_TEXT = 16, EV_HOVER = 17, EV_SCROLL = 18, EV_SIZE = 19, EV_WINDOW = 20, EV_KEYS = 21, EV_DEVICES = 22, EV_MODEL = 23, EV_PANEL = 24 };

@interface MWHitView : NSView
@property uint32_t number;
@property NSString *items; // of its context menu
@end
@interface MWEditor : NSTextView
@property uint32_t number;
@end

NSMenu *mw_menu(NSString *lines, NSInteger checked, id target);
void mw_style_button(NSButton *b, NSString *title, NSString *name, uint32_t kind);
void mw_ui_height(NSView *view, double height);
void mw_extra_height(NSView *view, double height); // the menu bar panel
CGPathRef mw_box_path(CGRect r, double radius); // paint.m; release it
void mw_paint_begin(uint32_t surface);
void mw_paint_end(void);
// Drawn in the middle of a display list: the app's graphite surfaces and its logo (brand.m).
void mw_brand_draw(CGContextRef c, uint32_t what, CGRect r, double radius, double alpha);

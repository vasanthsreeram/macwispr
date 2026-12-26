// Drawing for the Blood app: Blood decides what goes where, AppKit draws the text,
// symbols and shapes, so they look exactly like the system's.
#pragma once
#import <AppKit/AppKit.h>

// Draws the display list of `surface` into the current graphics context (flipped, points).
void mw_paint_replay(uint32_t surface);
extern void (*mw_paint_changed)(uint32_t surface);
// In a real window colour 11 is see-through, because the window's material is behind it.
extern bool mw_paint_live;
int32_t mw_paint_png(uint32_t surface, double w, double h, double scale, uint32_t dark, const uint8_t *path, uint64_t n);
// weight: 0 regular, 1 medium, 2 semibold, 3 bold, 4 light. design: 0 system, 1 rounded, 2 mono.
NSFont *mw_font(double size, uint32_t weight, uint32_t design, uint32_t tabular);

// A borderless, click-through window for all spaces that may sit on the menu bar.
NSPanel *mw_clear_panel(void);
// The recording window, in AppKit's coordinates.
NSRect mw_hud_frame(void);
void mw_sparks_prepare(void);
extern bool mw_sparks_offscreen;

// A view that shows a surface and reports clicks on its hits as events.
@interface MWPaintView : NSView
@property uint32_t surface;
@end
void mw_paint_hits(uint32_t surface, void (^each)(uint32_t id, CGRect where, NSString *name));
void mw_post(uint32_t kind, NSString *text, double value);
enum { EV_HIT = 14 };

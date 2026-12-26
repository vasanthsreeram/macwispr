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

// Drawing for the Blood app: Blood decides what goes where, AppKit draws the text,
// symbols and shapes, so they look exactly like the system's.
#pragma once
#import <AppKit/AppKit.h>

// Draws the display list of `surface` into the current graphics context (flipped, points).
void mw_paint_replay(uint32_t surface);
extern void (*mw_paint_changed)(uint32_t surface);

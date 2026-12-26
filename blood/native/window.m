// The main window: a sidebar and a page, both drawn by Blood, in macOS's own split view and toolbar.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#include "paint.h"
#include "ui.h"

enum { PAGE = 2, SIDEBAR = 3, SHEET = 5 };
enum { TOOLBAR_MIC = 30 };

static NSString *text_of(const uint8_t *p, uint64_t n) { return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @""; }

@interface MWWindow : NSObject <NSApplicationDelegate, NSWindowDelegate, NSToolbarDelegate, NSSearchFieldDelegate>
@end

static MWWindow *g_owner;
static NSWindow *g_window, *g_sheet;
static NSScrollView *g_scroll;
static MWPaintView *g_page, *g_side, *g_sheet_view;
static NSPopUpButton *g_mic;
static NSString *g_mic_items = @"";
static NSSearchToolbarItem *g_search;
static uint32_t g_search_number;
static NSString *g_search_hint = @"";

static NSToolbarItemIdentifier const kMic = @"mic", kSearch = @"search";

@implementation MWWindow
// The menus at the top come as hits: 31 About, 32 updates, 33 Settings, 34 Quit; 35 when the app is opened again.
- (void)chosen:(NSMenuItem *)item { mw_post(EV_HIT, @"", item.tag); }
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)any { mw_post(EV_HIT, @"", 35); return NO; }
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
    mw_post(EV_HIT, @"", 34); // Blood ends the program itself, after saving
    return NSTerminateCancel;
}
- (void)windowWillClose:(NSNotification *)note {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    mw_post(EV_WINDOW, @"", 0);
}
- (void)windowDidBecomeKey:(NSNotification *)note { mw_post(EV_WINDOW, @"", 1); }
- (void)resized:(NSNotification *)note {
    // What was drawn stays in the middle until Blood has drawn the new size.
    NSRect f = g_page.frame;
    f.size.width = g_scroll.contentSize.width;
    f.size.height = MAX(f.size.height, g_scroll.contentSize.height);
    if (!NSEqualRects(f, g_page.frame)) g_page.frame = f;
    mw_post(EV_SIZE, @"", 0);
}
- (void)scrolled:(NSNotification *)note { mw_post(EV_SCROLL, @"", g_scroll.contentView.bounds.origin.y); }
- (void)micPicked:(NSPopUpButton *)p { mw_post(EV_VALUE, @(p.selectedItem.tag).stringValue, TOOLBAR_MIC); }
- (void)controlTextDidChange:(NSNotification *)note { mw_post(EV_TEXT, ((NSSearchField *)note.object).stringValue, g_search_number); }

- (NSArray *)toolbarAllowedItemIdentifiers:(NSToolbar *)t { return @[NSToolbarToggleSidebarItemIdentifier, NSToolbarSidebarTrackingSeparatorItemIdentifier, NSToolbarFlexibleSpaceItemIdentifier, kMic, kSearch]; }
- (NSArray *)toolbarDefaultItemIdentifiers:(NSToolbar *)t { return @[NSToolbarToggleSidebarItemIdentifier, NSToolbarSidebarTrackingSeparatorItemIdentifier, NSToolbarFlexibleSpaceItemIdentifier, kMic]; }
- (NSToolbarItem *)toolbar:(NSToolbar *)t itemForItemIdentifier:(NSToolbarItemIdentifier)name willBeInsertedIntoToolbar:(BOOL)now {
    if ([name isEqual:kSearch]) {
        g_search = [[NSSearchToolbarItem alloc] initWithItemIdentifier:kSearch];
        g_search.searchField.delegate = self;
        g_search.searchField.placeholderString = g_search_hint;
        return g_search;
    }
    if (![name isEqual:kMic]) return nil;
    NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:kMic];
    g_mic = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    g_mic.target = self;
    g_mic.action = @selector(micPicked:);
    g_mic.accessibilityLabel = @"Microphone";
    item.view = g_mic;
    item.label = @"Microphone";
    return item;
}
@end

static void observe(NSString *name, id object, SEL what) { [NSNotificationCenter.defaultCenter addObserver:g_owner selector:what name:name object:object]; }

static void make_window(void) {
    if (g_window) return;
    if (!g_owner) g_owner = [MWWindow new];
    g_side = [MWPaintView new];
    g_side.surface = SIDEBAR;
    g_page = [MWPaintView new];
    g_page.surface = PAGE;
    g_scroll = [NSScrollView new];
    g_scroll.hasVerticalScroller = YES;
    g_scroll.autohidesScrollers = YES;
    g_scroll.drawsBackground = NO;
    g_scroll.documentView = g_page;
    g_scroll.contentView.postsBoundsChangedNotifications = YES;
    g_scroll.postsFrameChangedNotifications = YES;

    NSViewController *side = [NSViewController new], *page = [NSViewController new];
    side.view = g_side;
    page.view = g_scroll;
    NSSplitViewController *split = [NSSplitViewController new];
    NSSplitViewItem *a = [NSSplitViewItem sidebarWithViewController:side], *b = [NSSplitViewItem splitViewItemWithViewController:page];
    a.minimumThickness = 200;
    a.maximumThickness = 280;
    b.minimumThickness = 440;
    split.splitViewItems = @[a, b];
    split.splitView.autosaveName = @"MacWisprSidebar";

    g_window = [NSWindow windowWithContentViewController:split];
    g_window.styleMask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView;
    g_window.title = @"MacWispr";
    g_window.releasedWhenClosed = NO;
    g_window.contentMinSize = NSMakeSize(680, 480);
    [g_window setContentSize:NSMakeSize(720, 640)];
    g_window.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace;
    g_window.tabbingMode = NSWindowTabbingModeDisallowed;
    g_window.autorecalculatesKeyViewLoop = YES;
    g_window.delegate = g_owner;
    NSToolbar *bar = [[NSToolbar alloc] initWithIdentifier:@"MacWisprMain"];
    bar.delegate = g_owner;
    bar.displayMode = NSToolbarDisplayModeIconOnly;
    bar.allowsUserCustomization = NO;
    g_window.toolbar = bar;
    observe(NSViewFrameDidChangeNotification, g_scroll, @selector(resized:));
    g_side.postsFrameChangedNotifications = YES;
    observe(NSViewFrameDidChangeNotification, g_side, @selector(resized:));
    observe(NSViewBoundsDidChangeNotification, g_scroll.contentView, @selector(scrolled:));
}

// ---- Called from Blood -----------------------------------------------------------------------

static NSMenu *menu(NSString *title) {
    NSMenuItem *top = [NSApp.mainMenu addItemWithTitle:title action:nil keyEquivalent:@""];
    return top.submenu = [[NSMenu alloc] initWithTitle:title];
}

static void ours(NSMenu *m, NSString *title, NSString *key, NSInteger tag) {
    NSMenuItem *i = [m addItemWithTitle:title action:@selector(chosen:) keyEquivalent:key];
    i.target = g_owner;
    i.tag = tag;
}

// The menus at the top of the screen, which also give text fields their Cut, Copy and Paste keys.
void mw_window_prepare(void) {
    if (!g_owner) g_owner = [MWWindow new];
    NSApp.delegate = g_owner;
    NSApp.mainMenu = [NSMenu new];
    NSMenu *m = menu(@"MacWispr");
    ours(m, @"About MacWispr", @"", 31);
    ours(m, @"Check for Updates…", @"", 32);
    [m addItem:NSMenuItem.separatorItem];
    ours(m, @"Settings…", @",", 33);
    [m addItem:NSMenuItem.separatorItem];
    [m addItemWithTitle:@"Hide MacWispr" action:@selector(hide:) keyEquivalent:@"h"];
    [m addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"].keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [m addItem:NSMenuItem.separatorItem];
    ours(m, @"Quit MacWispr", @"q", 34);
    m = menu(@"Edit");
    [m addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    [m addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"Z"];
    [m addItem:NSMenuItem.separatorItem];
    [m addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [m addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [m addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [m addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    m = menu(@"Window");
    [m addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [m addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    [m addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    NSApp.windowsMenu = m;
}

// Shows the window in front; the app has a Dock icon while it is open.
void mw_window_show(void) {
    bool fresh = !g_window;
    make_window();
    if (fresh && ![g_window setFrameUsingName:@"MacWisprMain"]) [g_window center];
    [g_window setFrameAutosaveName:@"MacWisprMain"];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    [g_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

void mw_window_title(const uint8_t *title, uint64_t n) { g_window.title = text_of(title, n); }

// Room for a surface: the page or the sidebar. The page's height is what can be seen at once.
void mw_ui_size(uint32_t surface, double *w, double *h) {
    NSSize s = surface == SIDEBAR ? g_side.bounds.size : g_scroll.contentSize;
    if (surface == PAGE) s.height -= g_scroll.contentInsets.top + g_scroll.contentInsets.bottom;
    *w = s.width;
    *h = s.height;
    if (surface == SIDEBAR) *h -= g_side.safeAreaInsets.top;
}

// The sidebar runs under the title bar: its first free point.
double mw_ui_top(uint32_t surface) { return surface == SIDEBAR ? g_side.safeAreaInsets.top : 0; }

void mw_ui_height(NSView *view, double height) {
    if (view == g_page) {
        NSSize s = NSMakeSize(g_scroll.contentSize.width, MAX(height, g_scroll.contentSize.height - g_scroll.contentInsets.top - g_scroll.contentInsets.bottom));
        if (!NSEqualSizes(s, view.frame.size)) [view setFrameSize:s];
    } else mw_extra_height(view, height);
}

void mw_page_top(void) { [g_scroll.contentView scrollToPoint:NSMakePoint(0, -g_scroll.contentInsets.top)]; [g_scroll reflectScrolledClipView:g_scroll.contentView]; }

// The microphone menu in the toolbar.
void mw_toolbar_mic(const uint8_t *items, uint64_t n, uint32_t selected, const uint8_t *tip, uint64_t k) {
    if (!g_mic) return;
    NSString *s = text_of(items, n);
    if (![s isEqual:g_mic_items]) {
        g_mic_items = s;
        g_mic.menu = mw_menu(s, -1, nil);
        for (NSMenuItem *i in g_mic.menu.itemArray) i.action = nil;
    }
    [g_mic selectItemWithTag:selected];
    g_mic.toolTip = text_of(tip, k);
    [g_mic sizeToFit];
}

// A search field in the toolbar while a page wants one; number 0 takes it away.
void mw_toolbar_search(uint32_t number, const uint8_t *hint, uint64_t n) {
    if (number == g_search_number) return;
    NSToolbar *bar = g_window.toolbar;
    if (!number) {
        for (NSInteger i = bar.items.count - 1; i >= 0; i--) if ([bar.items[i].itemIdentifier isEqual:kSearch]) [bar removeItemAtIndex:i];
        g_search = nil;
    } else {
        g_search_hint = text_of(hint, n);
        if (!g_search) [bar insertItemWithItemIdentifier:kSearch atIndex:bar.items.count];
        g_search.searchField.stringValue = @"";
    }
    g_search_number = number;
}

// ---- Sheet and questions -------------------------------------------------------------------------

void mw_sheet_show(double w, double h) {
    make_window();
    if (!g_sheet) {
        g_sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, w, h) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
        g_sheet.releasedWhenClosed = NO;
        g_sheet_view = [MWPaintView new];
        g_sheet_view.surface = SHEET;
        g_sheet.contentView = g_sheet_view;
    }
    [g_sheet setContentSize:NSMakeSize(w, h)];
    if (!g_sheet.sheetParent && g_window.visible) [g_window beginSheet:g_sheet completionHandler:nil];
}

void mw_sheet_hide(void) { if (g_sheet.sheetParent) [g_window endSheet:g_sheet]; }

// Asks before something that cannot be undone. A yes comes back as a hit on `number`.
void mw_ui_ask(uint32_t number, const uint8_t *title, uint64_t n, const uint8_t *text, uint64_t m, const uint8_t *yes, uint64_t k) {
    NSAlert *a = [NSAlert new];
    a.messageText = text_of(title, n);
    a.informativeText = text_of(text, m);
    [a addButtonWithTitle:text_of(yes, k)].hasDestructiveAction = YES;
    [a addButtonWithTitle:@"Cancel"].keyEquivalent = @"\e";
    void (^done)(NSModalResponse) = ^(NSModalResponse r) { if (r == NSAlertFirstButtonReturn) mw_post(EV_HIT, @"", number); };
    if (g_window.visible) [a beginSheetModalForWindow:g_window completionHandler:done];
    else done([a runModal]);
}

// ---- Recording a shortcut ----------------------------------------------------------------------------

static id g_keys;

// The next key press in the app comes as a keys event: "keyCode modifiers", or nothing for Esc alone.
void mw_keys_listen(uint32_t on) {
    if (g_keys) { [NSEvent removeMonitor:g_keys]; g_keys = nil; }
    if (!on) return;
    g_keys = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        NSEventModifierFlags f = e.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
        uint32_t m = (f & NSEventModifierFlagCommand ? cmdKey : 0) | (f & NSEventModifierFlagShift ? shiftKey : 0)
            | (f & NSEventModifierFlagOption ? optionKey : 0) | (f & NSEventModifierFlagControl ? controlKey : 0);
        mw_post(EV_KEYS, e.keyCode == kVK_Escape && !m ? @"" : [NSString stringWithFormat:@"%d %u", e.keyCode, m], 0);
        return nil;
    }];
}

// What a key types in the current layout, in capitals.
int64_t mw_key_name(uint32_t key, uint8_t *out, uint64_t cap) {
    TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
    CFDataRef data = source ? TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) : NULL;
    UniChar c[4];
    UniCharCount len = 0;
    UInt32 dead = 0;
    if (data) UCKeyTranslate((const UCKeyboardLayout *)CFDataGetBytePtr(data), key, kUCKeyActionDisplay, 0, LMGetKbdType(), kUCKeyTranslateNoDeadKeysMask, &dead, 4, &len, c);
    if (source) CFRelease(source);
    NSString *s = [[NSString stringWithCharacters:c length:len] uppercaseString];
    if (!len || [NSCharacterSet.controlCharacterSet characterIsMember:c[0]]) s = [NSString stringWithFormat:@"Key%u", key];
    NSUInteger used = 0;
    [s getBytes:out maxLength:cap usedLength:&used encoding:NSUTF8StringEncoding options:0 range:NSMakeRange(0, s.length) remainingRange:NULL];
    return (int64_t)used;
}

// ---- Pictures for a look at a screen --------------------------------------------------------------------

static NSBitmapImageRep *picture(NSView *v) {
    [v layoutSubtreeIfNeeded];
    NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
    [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
    return rep;
}

static bool save(NSBitmapImageRep *rep, NSString *path) { return [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:NO]; }

// The sidebar's glass cannot be pictured off the screen, so the two halves are put on plain colours; the whole page, however long.
static bool shoot_window(NSString *path) {
    double side = 220, w = side + g_page.frame.size.width, h = MAX(g_page.frame.size.height, g_side.frame.size.height);
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:w * 2 pixelsHigh:h * 2 bitsPerSample:8 samplesPerPixel:4
                                                                      hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    rep.size = NSMakeSize(w, h);
    NSBitmapImageRep *a = picture(g_side), *b = picture(g_page);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [NSApp.appearance performAsCurrentDrawingAppearance:^{
        [NSColor.windowBackgroundColor set];
        NSRectFill(NSMakeRect(0, 0, w, h));
        [NSColor.separatorColor set];
        NSRectFillUsingOperation(NSMakeRect(side - 1, 0, 1, h), NSCompositingOperationSourceOver);
        [a drawInRect:NSMakeRect(0, h - a.size.height, a.size.width, a.size.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:NO hints:nil];
        [b drawInRect:NSMakeRect(side, h - b.size.height, b.size.width, b.size.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:NO hints:nil];
    }];
    [NSGraphicsContext restoreGraphicsState];
    return save(rep, path);
}

// Development: prepares the window off the screen, `w` by `h`.
void mw_shot_begin(double w, double h, uint32_t dark) {
    [NSApplication sharedApplication];
    NSApp.appearance = [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    make_window();
    [g_window setContentSize:NSMakeSize(w, h)];
    [g_window.contentView layoutSubtreeIfNeeded];
}

// 0: the window; otherwise the view of a surface, `w` by `h`.
int32_t mw_shot(uint32_t surface, double w, double h, const uint8_t *path, uint64_t n) {
    if (!surface) return !shoot_window(text_of(path, n));
    static MWPaintView *v;
    if (!v) { v = [MWPaintView new]; NSWindow *back = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, w, h) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO]; back.releasedWhenClosed = NO; back.contentView = v; }
    [v.window setContentSize:NSMakeSize(w, h)];
    if (v.surface == surface) return !save(picture(v), text_of(path, n));
    v.surface = surface; // drawn by the next mw_ui_end; call again then
    return 2;
}

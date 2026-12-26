// Where the text is about to be typed, for the fly-in. Reads positions only, never what is written there.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>

static AXUIElementRef copy_element(AXUIElementRef parent, CFStringRef name) {
    CFTypeRef v = NULL;
    if (AXUIElementCopyAttributeValue(parent, name, &v) != kAXErrorSuccess || !v) return NULL;
    if (CFGetTypeID(v) != AXUIElementGetTypeID()) { CFRelease(v); return NULL; }
    return (AXUIElementRef)v;
}

static bool get_value(CFTypeRef v, AXValueType type, void *out) {
    bool ok = v && CFGetTypeID(v) == AXValueGetTypeID() && AXValueGetValue((AXValueRef)v, type, out);
    if (v) CFRelease(v);
    return ok;
}

static bool frame_of(AXUIElementRef e, CGRect *out) {
    CFTypeRef p = NULL, s = NULL;
    AXUIElementCopyAttributeValue(e, kAXPositionAttribute, &p);
    AXUIElementCopyAttributeValue(e, kAXSizeAttribute, &s);
    bool a = get_value(p, kAXValueTypeCGPoint, &out->origin), b = get_value(s, kAXValueTypeCGSize, &out->size);
    return a && b && out->size.width > 4 && out->size.height > 4;
}

static bool bounds_of(AXUIElementRef e, CFRange range, CGRect *out) {
    AXValueRef r = AXValueCreate(kAXValueTypeCFRange, &range);
    CFTypeRef v = NULL;
    AXUIElementCopyParameterizedAttributeValue(e, kAXBoundsForRangeParameterizedAttribute, r, &v);
    CFRelease(r);
    return get_value(v, kAXValueTypeCGRect, out) && out->size.height > 2 && out->size.height < 200;
}

static bool caret_of(AXUIElementRef e, CGRect *out) {
    CFTypeRef v = NULL;
    CFRange s;
    if (AXUIElementCopyAttributeValue(e, kAXSelectedTextRangeAttribute, &v) != kAXErrorSuccess || !get_value(v, kAXValueTypeCFRange, &s)) return false;
    if (bounds_of(e, s, out)) return true;
    // Browsers give no box for an empty selection: use the right edge of the letter before it.
    CGRect letter;
    if (s.location <= 0 || !bounds_of(e, CFRangeMake(s.location - 1, 1), &letter)) return false;
    *out = CGRectMake(CGRectGetMaxX(letter), letter.origin.y, 1, letter.size.height);
    return true;
}

// No caret: one line inside the field, its middle if it is short, its bottom if it is a tall editor.
static CGRect line_in(CGRect f) {
    double h = MIN(20, f.size.height);
    double y = f.size.height <= 90 ? CGRectGetMidY(f) - h / 2 : CGRectGetMaxY(f) - h - 16;
    return CGRectMake(f.origin.x + MIN(4, f.size.width / 4), y, MIN(320, MAX(24, f.size.width - 24)), h);
}

// Can block for a moment, so never on the main thread. Screen points, y down.
bool mw_find_caret(pid_t front, CGRect *out) {
    if (front <= 0 || !AXIsProcessTrusted()) return false;
    // Ask the app itself: the system-wide element fails for Chromium browsers.
    AXUIElementRef app = AXUIElementCreateApplication(front);
    AXUIElementSetMessagingTimeout(app, 0.15);
    AXUIElementRef e = copy_element(app, kAXFocusedUIElementAttribute);
    CFRelease(app);
    if (!e) return false;
    AXUIElementSetMessagingTimeout(e, 0.15);
    CGRect field, caret;
    bool has_field = frame_of(e, &field), found = false;
    if (caret_of(e, &caret)) {
        // Some web views report a caret far outside the field; ignore those.
        if (has_field && !CGRectIntersectsRect(CGRectInset(field, -8, -8), caret)) *out = line_in(field);
        else {
            double right = has_field ? MAX(caret.origin.x + 24, CGRectGetMaxX(field) - 8) : caret.origin.x + 240;
            *out = CGRectMake(caret.origin.x, caret.origin.y, MIN(320, right - caret.origin.x), MAX(14, caret.size.height));
        }
        found = true;
    } else if (has_field) {
        // Without a caret only a real text field will do, not a page or a window.
        CFTypeRef role = NULL;
        AXUIElementCopyAttributeValue(e, kAXRoleAttribute, &role);
        if (role) {
            found = CFEqual(role, kAXTextAreaRole) || CFEqual(role, kAXTextFieldRole) || CFEqual(role, kAXComboBoxRole);
            CFRelease(role);
        }
        if (found) *out = line_in(field);
    }
    CFRelease(e);
    return found;
}

// ---- Apps that hide their text fields until asked --------------------------------------------

// Browsers and Electron apps need a few seconds to get ready. Ask only in apps the user dictates
// in, remember them so the next dictation finds the field at once, and undo it on quit.
static NSString *const kKnown = @"cursorReportingApps";
static NSMutableDictionary<NSNumber *, NSString *> *g_asked;

static AXError ask(pid_t pid, NSString *what, bool on) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 0.1);
    AXError e = AXUIElementSetAttributeValue(app, (__bridge CFStringRef)what, on ? kCFBooleanTrue : kCFBooleanFalse);
    CFRelease(app);
    return e;
}

static bool ask_app(NSRunningApplication *app) {
    static NSSet *browsers;
    if (!browsers) browsers = [NSSet setWithArray:@[@"com.google.Chrome", @"com.brave.Browser", @"com.microsoft.edgemac", @"com.vivaldi.Vivaldi",
        @"com.operasoftware.Opera", @"company.thebrowser.Browser", @"company.thebrowser.dia", @"org.chromium.Chromium", @"com.openai.atlas", @"ai.perplexity.comet"]];
    NSNumber *pid = @(app.processIdentifier);
    if (g_asked[pid] || !AXIsProcessTrusted()) return false;
    bool browser = app.bundleIdentifier && [browsers containsObject:app.bundleIdentifier];
    NSString *what = browser ? @"AXEnhancedUserInterface" : @"AXManualAccessibility";
    // Chromium answers "not implemented" and does it anyway.
    if (ask(pid.intValue, what, true) != kAXErrorSuccess && !browser) return false;
    g_asked[pid] = what;
    return true;
}

static void ask_if_known(NSRunningApplication *app) {
    if (app.bundleIdentifier && [[NSUserDefaults.standardUserDefaults stringArrayForKey:kKnown] containsObject:app.bundleIdentifier]) ask_app(app);
}

// Dictation starts in the app in front.
void mw_caret_prepare(void) {
    if (!AXIsProcessTrusted()) return;
    if (!g_asked) {
        g_asked = [NSMutableDictionary new];
        [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceDidActivateApplicationNotification object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(NSNotification *note) { ask_if_known(note.userInfo[NSWorkspaceApplicationKey]); }];
    }
    NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
    NSString *name = app.bundleIdentifier;
    if (!app || !ask_app(app) || !name) return;
    NSArray *known = [NSUserDefaults.standardUserDefaults stringArrayForKey:kKnown] ?: @[];
    if (![known containsObject:name]) [NSUserDefaults.standardUserDefaults setObject:[known arrayByAddingObject:name] forKey:kKnown];
}

void mw_caret_undo(void) {
    for (NSNumber *pid in g_asked) if ([NSRunningApplication runningApplicationWithProcessIdentifier:pid.intValue]) ask(pid.intValue, g_asked[pid], false);
    [g_asked removeAllObjects];
}

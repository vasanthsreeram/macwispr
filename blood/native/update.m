#import <AppKit/AppKit.h>
#import <Security/Security.h>
#include "ed25519/ed25519.h"
#include "update.h"

@implementation MWUpdate
@end

int mw_version_order(NSString *a, NSString *b) {
    NSArray *x = [a componentsSeparatedByString:@"-"], *y = [b componentsSeparatedByString:@"-"];
    NSArray *p = [x[0] componentsSeparatedByString:@"."], *q = [y[0] componentsSeparatedByString:@"."];
    for (NSUInteger i = 0; i < MAX(p.count, q.count); i++) {
        long long m = i < p.count ? [p[i] longLongValue] : 0, n = i < q.count ? [q[i] longLongValue] : 0;
        if (m != n) return m < n ? -1 : 1;
    }
    if (x.count == 1 || y.count == 1) return (int)(y.count > 1) - (int)(x.count > 1);
    NSComparisonResult r = [[a substringFromIndex:[x[0] length]] compare:[b substringFromIndex:[y[0] length]] options:NSNumericSearch];
    return (int)r;
}

// ---- Feed ----------------------------------------------------------------------------

static NSString *first(NSXMLElement *item, NSString *name) {
    NSXMLNode *n = [item elementsForName:name].firstObject;
    return [n.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

MWUpdate *mw_update_pick(NSData *feed, NSString *current, NSString *os) {
    // No external entities: the feed comes from the network.
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithData:feed options:NSXMLNodeLoadExternalEntitiesNever error:nil];
    MWUpdate *best = nil;
    for (NSXMLElement *item in [doc nodesForXPath:@"/rss/channel/item" error:nil]) {
        NSXMLElement *file = (NSXMLElement *)[item elementsForName:@"enclosure"].firstObject;
        MWUpdate *u = [MWUpdate new];
        u.version = first(item, @"sparkle:version") ?: [file attributeForName:@"sparkle:version"].stringValue;
        u.url = [NSURL URLWithString:[file attributeForName:@"url"].stringValue ?: @""];
        u.signature = [[NSData alloc] initWithBase64EncodedString:[file attributeForName:@"sparkle:edSignature"].stringValue ?: @"" options:0];
        u.length = [file attributeForName:@"length"].stringValue.longLongValue;
        u.notes = first(item, @"description") ?: @"";
        NSString *least = first(item, @"sparkle:minimumSystemVersion");
        if (!u.version.length || !u.url || u.signature.length != 64 || u.length <= 0) continue;
        if ([item elementsForName:@"sparkle:channel"].count) continue; // betas are opt-in
        if (least.length && mw_version_order(os, least) < 0) continue;
        if (mw_version_order(u.version, best ? best.version : current) > 0) best = u;
    }
    return best;
}

// ---- Checks ----------------------------------------------------------------------------

static bool code_ok(NSURL *app, NSString *requirement) {
    SecStaticCodeRef code = NULL;
    SecRequirementRef need = NULL;
    if (requirement && SecRequirementCreateWithString((__bridge CFStringRef)requirement, kSecCSDefaultFlags, &need) != errSecSuccess) return false;
    bool ok = SecStaticCodeCreateWithPath((__bridge CFURLRef)app, kSecCSDefaultFlags, &code) == errSecSuccess
        && SecStaticCodeCheckValidity(code, kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode, need) == errSecSuccess;
    if (code) CFRelease(code);
    if (need) CFRelease(need);
    return ok;
}

NSURL *mw_update_unpack(NSData *archive, MWUpdate *u, NSString *key, NSString *bundle, NSString *current,
                        NSString *requirement, NSURL *dir, NSString **why) {
    NSData *k = [[NSData alloc] initWithBase64EncodedString:key ?: @"" options:0];
    if (k.length != 32 || u.signature.length != 64) { *why = @"The update has no usable signature."; return nil; }
    if ((int64_t)archive.length != u.length) { *why = @"The download is incomplete."; return nil; }
    if (!ed25519_verify(u.signature.bytes, archive.bytes, archive.length, k.bytes)) { *why = @"The update was not signed by MacWispr."; return nil; }

    // Only now is anything in the archive touched.
    NSURL *zip = [dir URLByAppendingPathComponent:@"update.zip"], *out = [dir URLByAppendingPathComponent:@"out"];
    if (![archive writeToURL:zip options:NSDataWritingWithoutOverwriting error:nil]) { *why = @"There is no room to unpack the update."; return nil; }
    NSTask *ditto = [NSTask new];
    ditto.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
    ditto.arguments = @[@"-x", @"-k", zip.path, out.path];
    if (![ditto launchAndReturnError:nil]) { *why = @"The update could not be unpacked."; return nil; }
    [ditto waitUntilExit];
    if (ditto.terminationStatus != 0) { *why = @"The update could not be unpacked."; return nil; }

    NSURL *app = nil;
    for (NSURL *f in [NSFileManager.defaultManager contentsOfDirectoryAtURL:out includingPropertiesForKeys:nil options:0 error:nil]) {
        if (![f.pathExtension isEqual:@"app"]) continue;
        if (app) { *why = @"The update holds more than one app."; return nil; }
        app = f;
    }
    NSNumber *link = nil;
    [app getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:nil];
    NSDictionary *info = app && !link.boolValue ? [NSDictionary dictionaryWithContentsOfURL:[app URLByAppendingPathComponent:@"Contents/Info.plist"] error:nil] : nil;
    if (![info[@"CFBundleIdentifier"] isEqual:bundle]) { *why = @"The update is not MacWispr."; return nil; }
    // The feed is not signed. An old, truly signed release must not pass as a new one.
    NSString *inside = [info[@"CFBundleVersion"] description] ?: @"0";
    if (mw_version_order(inside, u.version) != 0) { *why = @"The update is not the version it claims to be."; return nil; }
    if (mw_version_order(inside, current) <= 0) { *why = @"The update is older than this version."; return nil; }
    if (!code_ok(app, requirement)) { *why = @"The update’s code signature is not valid."; return nil; }
    return app;
}

// ---- App ---------------------------------------------------------------------------------

#ifndef MW_UPDATE_TEST

extern void mw_quit_soon(void);

@interface MWUpdater : NSObject
@property NSWindow *window;
@property MWUpdate *update;
@property bool asked; // the user chose Check for Updates, so every outcome is shown
@end

static MWUpdater *g_updater;
static const NSTimeInterval kDay = 86400;

static NSString *plist(NSString *key) {
    NSString *s = [NSBundle.mainBundle objectForInfoDictionaryKey:key];
    return [s isKindOfClass:NSString.class] && s.length ? s : nil;
}

// Same bundle id, signed by the same Apple developer team as the running app.
static NSString *own_requirement(void) {
    SecCodeRef self = NULL;
    SecStaticCodeRef code = NULL;
    CFDictionaryRef info = NULL;
    NSString *team = nil;
    if (SecCodeCopySelf(kSecCSDefaultFlags, &self) == errSecSuccess && SecCodeCopyStaticCode(self, kSecCSDefaultFlags, &code) == errSecSuccess
        && SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info) == errSecSuccess)
        team = ((__bridge NSDictionary *)info)[(__bridge NSString *)kSecCodeInfoTeamIdentifier];
    if (info) CFRelease(info);
    if (code) CFRelease(code);
    if (self) CFRelease(self);
    if (!team) return nil;
    return [NSString stringWithFormat:@"anchor apple generic and identifier \"%@\" and certificate leaf[subject.OU] = \"%@\"", NSBundle.mainBundle.bundleIdentifier, team];
}

@implementation MWUpdater

// A window that does not stop dictation, unlike a modal alert.
- (void)show:(NSString *)title text:(NSString *)text notes:(NSString *)html buttons:(NSArray<NSString *> *)names actions:(NSArray<NSString *> *)actions {
    [self.window orderOut:nil];
    NSAlert *alert = [NSAlert new];
    alert.messageText = title;
    alert.informativeText = text;
    for (NSUInteger i = 0; i < names.count; i++) {
        NSButton *b = [alert addButtonWithTitle:names[i]];
        b.target = self;
        b.action = NSSelectorFromString(actions[i]);
    }
    if (html.length) {
        NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 420, 200)];
        NSTextView *view = [[NSTextView alloc] initWithFrame:scroll.bounds];
        // Plain text: the notes are not signed, so they load nothing and link nowhere.
        NSString *plain = [html stringByReplacingOccurrencesOfString:@"<li>" withString:@"• "];
        plain = [plain stringByReplacingOccurrencesOfString:@"<[^>]*>" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, plain.length)];
        for (NSArray *pair in @[@[@"&lt;", @"<"], @[@"&gt;", @">"], @[@"&quot;", @"\""], @[@"&amp;", @"&"]]) plain = [plain stringByReplacingOccurrencesOfString:pair[0] withString:pair[1]];
        plain = [plain stringByReplacingOccurrencesOfString:@"\\n\\s+" withString:@"\n" options:NSRegularExpressionSearch range:NSMakeRange(0, plain.length)];
        view.string = [plain stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        view.font = [NSFont systemFontOfSize:12];
        view.editable = NO;
        view.textContainerInset = NSMakeSize(4, 6);
        scroll.documentView = view;
        scroll.hasVerticalScroller = YES;
        scroll.borderType = NSBezelBorder;
        alert.accessoryView = scroll;
    }
    [alert layout];
    self.window = alert.window;
    self.window.level = NSFloatingWindowLevel;
    [self.window center];
    if (self.asked) [NSApp activateIgnoringOtherApps:YES];
    [self.window orderFrontRegardless];
}

- (void)close:(id)sender { [self.window orderOut:nil]; self.window = nil; }

- (void)skip:(id)sender {
    [NSUserDefaults.standardUserDefaults setObject:self.update.version forKey:@"SUSkippedVersion"];
    [self close:nil];
}

- (void)failed:(NSString *)why {
    if (!self.asked) return;
    [self show:@"Couldn’t update MacWispr" text:why notes:nil buttons:@[@"Open Download Page", @"Close"] actions:@[@"page:", @"close:"]];
}

- (void)page:(id)sender {
    [self close:nil];
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://github.com/vasanthsreeram/macwispr/releases/latest"]];
}

- (void)fetch:(NSURL *)url then:(void (^)(NSData *data, NSString *why))done {
    if (![url.scheme isEqual:@"https"]) { done(nil, @"The update address is not secure."); return; }
    NSURLRequest *request = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:60];
    [[[NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error || status != 200) done(nil, @"Check your internet connection and try again.");
            else done(data, nil);
        });
    }] resume];
}

- (void)check:(id)sender {
    self.asked = sender != nil;
    [NSUserDefaults.standardUserDefaults setObject:NSDate.date forKey:@"SULastCheckTime"];
    [self fetch:[NSURL URLWithString:plist(@"SUFeedURL")] then:^(NSData *feed, NSString *why) {
        if (!feed) { [self failed:why]; return; }
        NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
        NSString *current = plist(@"CFBundleVersion");
        MWUpdate *u = mw_update_pick(feed, current, [NSString stringWithFormat:@"%ld.%ld.%ld", v.majorVersion, v.minorVersion, v.patchVersion]);
        if (!u) {
            if (self.asked) [self show:@"You’re up to date" text:[NSString stringWithFormat:@"MacWispr %@ is the newest version.", current] notes:nil buttons:@[@"OK"] actions:@[@"close:"]];
            return;
        }
        if (!self.asked && [[NSUserDefaults.standardUserDefaults stringForKey:@"SUSkippedVersion"] isEqual:u.version]) return;
        self.update = u;
        [self show:[NSString stringWithFormat:@"MacWispr %@ is available", u.version] text:[NSString stringWithFormat:@"You have %@. The download is %.1f MB.", current, u.length / 1e6]
             notes:u.notes buttons:@[@"Install and Relaunch", @"Later", @"Skip This Version"] actions:@[@"install:", @"close:", @"skip:"]];
    }];
}

- (void)install:(id)sender {
    self.asked = true;
    MWUpdate *u = self.update;
    [self show:@"Updating MacWispr…" text:@"Downloading and checking the update." notes:nil buttons:@[@"Hide"] actions:@[@"close:"]];
    [self fetch:u.url then:^(NSData *archive, NSString *why) {
        if (!archive) { [self failed:why]; return; }
        NSURL *home = NSBundle.mainBundle.bundleURL;
        NSString *requirement = own_requirement(), *current = plist(@"CFBundleVersion"), *key = plist(@"SUPublicEDKey");
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSFileManager *files = NSFileManager.defaultManager;
            NSString *problem = nil;
            NSError *error = nil;
            // On the app's own disk, so that the swap is one step.
            NSURL *dir = [files URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask appropriateForURL:home create:YES error:&error];
            NSURL *app = dir ? mw_update_unpack(archive, u, key, NSBundle.mainBundle.bundleIdentifier, current, requirement, dir, &problem) : nil;
            if (app && ![files replaceItemAtURL:home withItemAtURL:app backupItemName:nil options:0 resultingItemURL:nil error:&error]) app = nil;
            if (dir) [files removeItemAtURL:dir error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!app) { [self failed:problem ?: @"MacWispr can’t replace itself here. Move it to the Applications folder, or download the new version."]; return; }
                NSTask *again = [NSTask new];
                again.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
                again.arguments = @[@"-c", @"while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; exec /usr/bin/open \"$2\"", @"sh",
                                    @(NSProcessInfo.processInfo.processIdentifier).stringValue, home.path];
                [again launchAndReturnError:nil];
                mw_quit_soon();
            });
        });
    }];
}

- (void)tick:(NSTimer *)timer {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if ([d objectForKey:@"SUEnableAutomaticChecks"] && ![d boolForKey:@"SUEnableAutomaticChecks"]) return;
    NSDate *last = [d objectForKey:@"SULastCheckTime"];
    if ([last isKindOfClass:NSDate.class] && fabs(last.timeIntervalSinceNow) < kDay) return;
    if (!self.window) [self check:nil];
}
@end

// Looks once a day. Apps without a feed, such as previews, never update.
void mw_update_start(void) {
    if (!plist(@"SUFeedURL") || !plist(@"SUPublicEDKey") || !plist(@"CFBundleVersion")) return;
    g_updater = [MWUpdater new];
    [NSTimer scheduledTimerWithTimeInterval:3600 target:g_updater selector:@selector(tick:) userInfo:nil repeats:YES];
    [g_updater performSelector:@selector(tick:) withObject:nil afterDelay:30];
}

uint32_t mw_update_possible(void) { return g_updater != nil; }

// The user asked; without a feed the download page opens, as in 1.4.
void mw_update_check(void) {
    if (g_updater) [g_updater check:NSApp];
    else [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://github.com/vasanthsreeram/macwispr/releases/latest"]];
}
#endif

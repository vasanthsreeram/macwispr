#import <Foundation/Foundation.h>
#include "ed25519/ed25519.h"
#include "update.h"

static NSString *g_work;
static int g_failed, g_count;
static unsigned char g_public[32], g_private[64];

static void check(bool ok, NSString *what) {
    g_count++;
    if (!ok) g_failed++;
    printf("%s %s\n", ok ? "ok  " : "FAIL", what.UTF8String);
}

static void run(NSString *tool, NSArray *args) {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:tool];
    t.arguments = args;
    t.standardError = NSFileHandle.fileHandleWithNullDevice;
    [t launchAndReturnError:nil];
    [t waitUntilExit];
    if (t.terminationStatus) { printf("setup failed: %s\n", tool.UTF8String); exit(2); }
}

static NSURL *empty(void) {
    NSString *p = [g_work stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:p withIntermediateDirectories:YES attributes:nil error:nil];
    return [NSURL fileURLWithPath:p];
}

// A signed app in a zip. `spoil` changes the program after signing.
static NSData *archive(NSString *bundle, NSString *version, bool spoil) {
    NSString *dir = empty().path, *app = [dir stringByAppendingPathComponent:@"in/MacWispr.app"], *mac = [app stringByAppendingPathComponent:@"Contents/MacOS"];
    [NSFileManager.defaultManager createDirectoryAtPath:mac withIntermediateDirectories:YES attributes:nil error:nil];
    run(@"/bin/cp", @[@"/usr/bin/true", [mac stringByAppendingPathComponent:@"MacWispr"]]);
    [@{@"CFBundleIdentifier": bundle, @"CFBundleVersion": version, @"CFBundleExecutable": @"MacWispr", @"CFBundlePackageType": @"APPL"}
        writeToFile:[app stringByAppendingPathComponent:@"Contents/Info.plist"] atomically:NO];
    run(@"/usr/bin/codesign", @[@"--force", @"-s", @"-", app]);
    if (spoil) [@{@"CFBundleIdentifier": bundle, @"CFBundleVersion": version, @"CFBundleExecutable": @"MacWispr", @"Extra": @"x"}
        writeToFile:[app stringByAppendingPathComponent:@"Contents/Info.plist"] atomically:NO];
    NSString *zip = [dir stringByAppendingPathComponent:@"a.zip"];
    run(@"/usr/bin/ditto", @[@"-c", @"-k", @"--keepParent", app, zip]);
    return [NSData dataWithContentsOfFile:zip];
}

static MWUpdate *offer(NSData *file, NSString *version) {
    unsigned char s[64];
    ed25519_sign(s, file.bytes, file.length, g_public, g_private);
    MWUpdate *u = [MWUpdate new];
    u.version = version;
    u.length = (int64_t)file.length;
    u.signature = [NSData dataWithBytes:s length:64];
    return u;
}

static NSString *const kID = @"com.example.macwispr";

static NSString *refused(NSData *file, MWUpdate *u, NSData *key, NSString *need) {
    NSString *why = nil;
    NSURL *dir = empty();
    NSURL *app = mw_update_unpack(file, u, [key base64EncodedStringWithOptions:0], kID, @"1.4.0", need, dir, &why);
    return app ? nil : why ?: @"?";
}

static NSData *feed(NSString *items) {
    return [[NSString stringWithFormat:@"<?xml version=\"1.0\"?><rss xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\"><channel>%@</channel></rss>", items] dataUsingEncoding:NSUTF8StringEncoding];
}

static NSString *item(NSString *version, NSString *more) {
    NSString *sig = [[NSMutableData dataWithLength:64] base64EncodedStringWithOptions:0];
    return [NSString stringWithFormat:@"<item><sparkle:version>%@</sparkle:version>%@<enclosure url=\"https://example.com/a.zip\" length=\"9\" sparkle:edSignature=\"%@\"/></item>", version, more, sig];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        g_work = @(argv[1]);
        unsigned char seed[32], other_public[32], other_private[64];
        arc4random_buf(seed, 32);
        ed25519_create_keypair(g_public, g_private, seed);
        arc4random_buf(seed, 32);
        ed25519_create_keypair(other_public, other_private, seed);
        NSData *key = [NSData dataWithBytes:g_public length:32];

        // RFC 8032, test 2: the code agrees with the standard, not only with itself.
        const unsigned char pk[] = {0x3d,0x40,0x17,0xc3,0xe8,0x43,0x89,0x5a,0x92,0xb7,0x0a,0xa7,0x4d,0x1b,0x7e,0xbc,0x9c,0x98,0x2c,0xcf,0x2e,0xc4,0x96,0x8c,0xc0,0xcd,0x55,0xf1,0x2a,0xf4,0x66,0x0c};
        const unsigned char sg[] = {0x92,0xa0,0x09,0xa9,0xf0,0xd4,0xca,0xb8,0x72,0x0e,0x82,0x0b,0x5f,0x64,0x25,0x40,0xa2,0xb2,0x7b,0x54,0x16,0x50,0x3f,0x8f,0xb3,0x76,0x22,0x23,0xeb,0xdb,0x69,0xda,
                                    0x08,0x5a,0xc1,0xe4,0x3e,0x15,0x99,0x6e,0x45,0x8f,0x36,0x13,0xd0,0xf1,0x1d,0x8c,0x38,0x7b,0x2e,0xae,0xb4,0x30,0x2a,0xee,0xb0,0x0d,0x29,0x16,0x12,0xbb,0x0c,0x00};
        const unsigned char msg = 0x72;
        check(ed25519_verify(sg, &msg, 1, pk), @"standard test vector is accepted");

        NSData *good = archive(kID, @"1.5.0", false);
        check(refused(good, offer(good, @"1.5.0"), key, nil) == nil, @"a real update is accepted");

        NSMutableData *bent = [good mutableCopy];
        ((uint8_t *)bent.mutableBytes)[bent.length / 2] ^= 1;
        check([refused(bent, offer(good, @"1.5.0"), key, nil) containsString:@"not signed"], @"one changed bit is refused");
        MWUpdate *u = offer(good, @"1.5.0");
        check([refused([good subdataWithRange:NSMakeRange(0, good.length - 1)], u, key, nil) containsString:@"incomplete"], @"a cut-off download is refused");
        check([refused(good, u, [NSData dataWithBytes:other_public length:32], nil) containsString:@"not signed"], @"another key is refused");
        u.signature = [NSMutableData dataWithLength:64];
        check([refused(good, u, key, nil) containsString:@"not signed"], @"an all-zero signature is refused");
        check(refused(good, offer(good, @"1.5.0"), [NSMutableData dataWithLength:32], nil) != nil, @"an all-zero key is refused");
        u.signature = NSData.data;
        check([refused(good, u, key, nil) containsString:@"no usable"], @"no signature is refused");
        check([refused(good, offer(good, @"1.5.0"), NSData.data, nil) containsString:@"no usable"], @"no key is refused");

        NSData *old = archive(kID, @"1.3.0", false);
        check([refused(old, offer(old, @"1.3.0"), key, nil) containsString:@"older"], @"a signed older version is refused");
        check([refused(old, offer(old, @"9.0.0"), key, nil) containsString:@"claims"], @"a signed older version under a new number is refused");
        NSData *same = archive(kID, @"1.4.0", false);
        check([refused(same, offer(same, @"1.4.0"), key, nil) containsString:@"older"], @"the same version is refused");
        NSData *foreign = archive(@"com.example.other", @"1.5.0", false);
        check([refused(foreign, offer(foreign, @"1.5.0"), key, nil) containsString:@"not MacWispr"], @"another app is refused");
        NSData *spoiled = archive(kID, @"1.5.0", true);
        check([refused(spoiled, offer(spoiled, @"1.5.0"), key, nil) containsString:@"code signature"], @"a broken code signature is refused");
        NSString *team = @"anchor apple generic and certificate leaf[subject.OU] = \"UTSTY3J6NS\"";
        check([refused(good, offer(good, @"1.5.0"), key, team) containsString:@"code signature"], @"another developer's code signature is refused");

        check(mw_version_order(@"1.10.0", @"1.9.9") > 0 && mw_version_order(@"1.4", @"1.4.0") == 0, @"versions compare as numbers");
        check(mw_version_order(@"1.4.0-beta.2", @"1.4.0") < 0 && mw_version_order(@"1.4.0-beta.10", @"1.4.0-beta.2") > 0, @"betas come before the release");
        NSString *all = [@[item(@"1.3.0", @""), item(@"1.5.0", @""), item(@"1.6.0", @"<sparkle:minimumSystemVersion>99.0</sparkle:minimumSystemVersion>"),
                           item(@"1.7.0", @"<sparkle:channel>beta</sparkle:channel>")] componentsJoinedByString:@""];
        check([mw_update_pick(feed(all), @"1.4.0", @"15.0").version isEqual:@"1.5.0"], @"the feed gives the newest release that runs here");
        check(mw_update_pick(feed(all), @"1.5.0", @"15.0") == nil, @"nothing is offered when up to date");
        check(mw_update_pick([@"<html>login</html" dataUsingEncoding:NSUTF8StringEncoding], @"1.4.0", @"15.0") == nil, @"a page that is no feed is ignored");
        if (argc > 2) {
            MWUpdate *real = mw_update_pick([NSData dataWithContentsOfFile:@(argv[2])], @"1.3.0", @"15.0");
            if (real) printf("the live feed offers %s\n", real.version.UTF8String);
            check(real && mw_version_order(real.version, @"1.5.1") >= 0 && real.signature.length == 64, @"the live feed is understood");
            NSString *why = nil;
            NSURL *app = argc < 5 ? nil : mw_update_unpack([NSData dataWithContentsOfFile:@(argv[3])], real, @(argv[4]), @"com.vasanthsreeram.macwispr", @"1.3.0",
                [@"identifier \"com.vasanthsreeram.macwispr\" and " stringByAppendingString:team], empty(), &why);
            if (argc >= 5) { check(app != nil, @"the released version passes every check"); if (why) puts(why.UTF8String); }
        }
        printf("%d of %d passed\n", g_count - g_failed, g_count);
    }
    return g_failed != 0;
}

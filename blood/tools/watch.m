// Times what reaches the screen. Loaded into a program that shows the recording window:
//   DYLD_INSERT_LIBRARIES=watch.dylib WATCH=out.txt program
// It asks the window server for the picture of the program's own window again and again, and writes the
// time whenever that picture has changed. A program may read its own windows without any permission.
//   clang -O2 -dynamiclib -fobjc-arc -framework AppKit -framework QuartzCore tools/watch.m -o watch.dylib
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <pthread.h>

typedef CGImageRef (*Capture)(CGRect, uint32_t, uint32_t, uint32_t);

static void *watch(void *arg) {
    Capture capture = (Capture)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
    FILE *f = fopen(getenv("WATCH"), "w");
    if (!capture || !f) return NULL;
    uint64_t last = 0; bool shown = false; int polls = 0;
    double from = CACurrentMediaTime();
    for (;;) @autoreleasepool {
        uint32_t window = 0;
        NSArray *all = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
        for (NSDictionary *w in all) {
            if ([w[(id)kCGWindowOwnerPID] intValue] != getpid()) continue;
            CGRect r;
            CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &r);
            // The recording window: 180 wide or more, near the top. Not the menu bar item, not the particles.
            int level = [w[(id)kCGWindowLayer] intValue];
            if (r.size.width >= 170 && r.size.height < 260 && (level == 3 || level == 26)) window = [w[(id)kCGWindowNumber] unsignedIntValue];
        }
        double now = CACurrentMediaTime();
        uint64_t hash = 0;
        if (window) {
            CGImageRef image = capture(CGRectNull, 1 << 3, window, 1 << 0 | 1 << 4); // this window only, no shadow, 1x
            if (image) {
                CFDataRef d = CGDataProviderCopyData(CGImageGetDataProvider(image));
                const uint64_t *p = (const uint64_t *)CFDataGetBytePtr(d);
                hash = 1469598103934665603ull;
                for (CFIndex i = 0; i < CFDataGetLength(d) / 8; i++) hash = (hash ^ p[i]) * 1099511628211ull;
                CFRelease(d);
                CGImageRelease(image);
            }
        }
        polls++;
        if (hash != last) { fprintf(f, "%s %.5f\n", hash ? shown ? "change" : "shown" : "gone", now); fflush(f); }
        shown = hash != 0;
        last = hash;
        if (polls == 200) { fprintf(f, "poll_ms %.3f\n", (CACurrentMediaTime() - from) / polls * 1000); fflush(f); }
        usleep(500);
    }
}

__attribute__((constructor)) static void start(void) {
    if (!getenv("WATCH")) return;
    pthread_t t;
    pthread_create(&t, NULL, watch, NULL);
}

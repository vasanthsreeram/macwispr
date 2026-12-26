// compare <sheet.png> <reference> <ours>...: folders of PNGs with the same names. Prints the difference
// of every frame, against the closest of ours, and draws the worst as reference | ours | difference.
//   clang -O2 -fobjc-arc -framework AppKit tools/compare.m -o compare
#import <AppKit/AppKit.h>

typedef struct { int w, h; uint8_t *p; } Pic;

static Pic load(NSString *path) {
    NSBitmapImageRep *r = [NSBitmapImageRep imageRepWithData:[NSData dataWithContentsOfFile:path] ?: [NSData data]];
    Pic pic = {0, 0, NULL};
    if (!r) return pic;
    pic.w = (int)r.pixelsWide; pic.h = (int)r.pixelsHigh;
    pic.p = calloc(4, pic.w * pic.h);
    CGColorSpaceRef s = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(pic.p, pic.w, pic.h, 8, pic.w * 4, s, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextSetRGBFillColor(c, 0.5, 0.5, 0.5, 1); // see-through parts are compared on grey
    CGContextFillRect(c, CGRectMake(0, 0, pic.w, pic.h));
    // MASK_SHADOW=1: outside the card nothing counts (the real window ends there).
    static int mask = -1; if (mask < 0) mask = getenv("MASK_SHADOW") != NULL;
    CGContextDrawImage(c, CGRectMake(0, 0, pic.w, pic.h), r.CGImage);
    if (mask && [r bitsPerPixel] == 32) {
        CGContextRef k = CGBitmapContextCreate(NULL, pic.w, pic.h, 8, pic.w * 4, s, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGContextDrawImage(k, CGRectMake(0, 0, pic.w, pic.h), r.CGImage);
        uint8_t *q = CGBitmapContextGetData(k);
        for (size_t i = 0; i < (size_t)pic.w * pic.h; i++) if (q[i * 4 + 3] < 40) memset(pic.p + i * 4, 128, 3);
        CGContextRelease(k);
    }
    CGContextRelease(c); CGColorSpaceRelease(s);
    return pic;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 4) return 2;
        NSString *a = @(argv[2]);
        NSMutableArray *rows = [NSMutableArray new];
        double sum = 0, sumOff = 0; int count = 0, missing = 0;
        for (NSString *name in [[NSFileManager.defaultManager contentsOfDirectoryAtPath:a error:nil] sortedArrayUsingSelector:@selector(compare:)]) {
            if (![name.pathExtension isEqual:@"png"]) continue;
            Pic x = load([a stringByAppendingPathComponent:name]);
            double bestMean = 1e9, bestPart = 0; int bestMost = 0, bestAt = -1;
            for (int o = 3; o < argc; o++) {
            Pic y = load([@(argv[o]) stringByAppendingPathComponent:name]);
            if (!x.p || !y.p || x.w != y.w || x.h != y.h) { printf("%s size %dx%d vs %dx%d\n", name.UTF8String, x.w, x.h, y.w, y.h); free(y.p); continue; }
            uint64_t total = 0, off = 0; int most = 0; size_t n = (size_t)x.w * x.h;
            for (size_t i = 0; i < n; i++) {
                int d = 0;
                for (int k = 0; k < 3; k++) d = MAX(d, abs(x.p[i * 4 + k] - y.p[i * 4 + k]));
                total += d; most = MAX(most, d); off += d > 12;
            }
            double mean = (double)total / n, part = 100.0 * off / n;
            free(y.p);
            if (mean < bestMean) { bestMean = mean; bestPart = part; bestMost = most; bestAt = o; }
            }
            free(x.p);
            if (bestAt < 0) { missing++; continue; }
            printf("%s mean %.3f worst %d visible %.3f%% with %s\n", name.UTF8String, bestMean, bestMost, bestPart, [@(argv[bestAt]).lastPathComponent UTF8String]);
            sum += bestMean; sumOff += bestPart; count++;
            [rows addObject:@[@(bestPart), name, @(argv[bestAt])]];
        }
        printf("ALL %d frames, mean %.4f of 255, visible %.4f%%, missing %d\n", count, sum / MAX(1, count), sumOff / MAX(1, count), missing);
        [rows sortUsingComparator:^(NSArray *p, NSArray *q) { return [q[0] compare:p[0]]; }];
        int show = (int)MIN(4, rows.count);
        if (!show) return 1;
        Pic first = load([a stringByAppendingPathComponent:rows[0][1]]);
        int w = first.w, h = first.h;
        uint8_t *out = calloc(4, (size_t)w * 3 * h * show);
        for (int r = 0; r < show; r++) {
            Pic x = load([a stringByAppendingPathComponent:rows[r][1]]), y = load([rows[r][2] stringByAppendingPathComponent:rows[r][1]]);
            printf("sheet row %d: %s %.3f%%\n", r + 1, [rows[r][1] UTF8String], [rows[r][0] doubleValue]);
            if (x.w != w || x.h != h) continue;
            for (int j = 0; j < h; j++) for (int i = 0; i < w; i++) for (int k = 0; k < 4; k++) {
                size_t at = ((size_t)(r * h + j) * w * 3 + i) * 4 + k, from = ((size_t)j * w + i) * 4 + k;
                out[at] = x.p[from]; out[at + w * 4] = y.p[from];
                out[at + w * 8] = k == 3 ? 255 : MIN(255, 4 * abs(x.p[from] - y.p[from]));
            }
        }
        CGColorSpaceRef s = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(out, w * 3, h * show, 8, w * 12, s, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
        CGImageRef image = CGBitmapContextCreateImage(c);
        [[[[NSBitmapImageRep alloc] initWithCGImage:image] representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:@(argv[1]) atomically:NO];
    }
    return 0;
}

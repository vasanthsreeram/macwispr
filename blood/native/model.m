// The speech model on disk: is it there, and the download. Files, sizes and hashes are fixed here, so any host may
// serve them: a file is used only when its SHA-256 matches. An interrupted download goes on where it stopped.
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#include "paint.h"
#include "ui.h"

typedef struct { const char *name; int64_t bytes; const char *sha256; } File;
static const File kFiles[] = {
    {"config.json", 154797, "f81b6980ce488b6c4be9ffa61f0bb815e4a4bf57cc218a83d9a5b4a822bcda45"},
    {"LICENSE", 11358, "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"},
    {"NOTICE", 698, "cea9330f0bb9d8b550c26f4824740c8a18f7064d3cd7ffb558781ad4cdeff269"},
    {"model.safetensors", 472493568, "32f9d8a6f586f5972cc31357ef2125c3f9e48d97b935bd5c834154883da48c62"},
};
enum { FILES = 4 };
static const int64_t kTotal = 154797 + 11358 + 698 + 472493568;

static NSArray<NSString *> *mirrors(void) {
    // Tests serve the files from this Mac; the hashes hold for them too.
    NSString *test = NSProcessInfo.processInfo.environment[@"MACWISPR_MODEL_MIRROR"];
    if (test) return @[test];
    return @[@"https://github.com/vasanthsreeram/macwispr/releases/download/model-cohere-nano-q8-1/", @"https://codegraff.com/cohere-transcribe/files/weights/"];
}

static int64_t size_of(NSString *path) { return [[NSFileManager.defaultManager attributesOfItemAtPath:path error:nil][NSFileSize] longLongValue]; }

// All files are there with the right size. The hashes were checked when they came.
uint32_t mw_model_there(const uint8_t *dir, uint64_t n) {
    NSString *d = [[NSString alloc] initWithBytes:dir length:n encoding:NSUTF8StringEncoding];
    for (int i = 0; i < FILES; i++) if (size_of([d stringByAppendingPathComponent:@(kFiles[i].name)]) != kFiles[i].bytes) return 0;
    return 1;
}

static NSString *hash_of(NSString *path) {
    NSFileHandle *f = [NSFileHandle fileHandleForReadingAtPath:path];
    CC_SHA256_CTX c;
    CC_SHA256_Init(&c);
    for (;;) @autoreleasepool {
        NSData *d = [f readDataUpToLength:8 << 20 error:nil];
        if (!d.length) break;
        CC_SHA256_Update(&c, d.bytes, (CC_LONG)d.length);
    }
    unsigned char h[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(h, &c);
    NSMutableString *s = [NSMutableString new];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [s appendFormat:@"%02x", h[i]];
    return s;
}

// One run of the download; a newer run, or a stop, makes it end without a word.
@interface MWFetch : NSObject <NSURLSessionDataDelegate>
@property NSString *dir;
@end

static MWFetch *g_fetch;

@implementation MWFetch {
    NSURLSession *_session;
    NSFileHandle *_file;
    int _index;
    NSUInteger _mirror;
    int64_t _have, _before, _told;
    NSString *_why; // the last mirror's trouble
}

- (NSString *)part { return [self.dir stringByAppendingPathComponent:[@(kFiles[_index].name) stringByAppendingString:@".partial"]]; }

- (void)tell:(bool)always {
    if (!always && _have - _told < 2000000) return;
    _told = _have;
    mw_post(EV_MODEL, @"part", (double)(_before + _have) / kTotal);
}

- (void)end:(NSString *)why {
    [_file closeFile];
    _file = nil;
    [_session invalidateAndCancel];
    if (g_fetch != self) return;
    g_fetch = nil;
    mw_post(EV_MODEL, why ? [@"failed " stringByAppendingString:why] : @"done", 1);
}

- (void)start {
    NSOperationQueue *q = [NSOperationQueue new];
    q.maxConcurrentOperationCount = 1;
    _session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration delegate:self delegateQueue:q];
    NSError *e = nil;
    [NSFileManager.defaultManager createDirectoryAtPath:self.dir withIntermediateDirectories:YES attributes:nil error:&e];
    if (e) { [self end:e.localizedDescription]; return; }
    [q addOperationWithBlock:^{ [self next]; }];
}

// The next file that is missing.
- (void)next {
    while (_index < FILES && size_of([self.dir stringByAppendingPathComponent:@(kFiles[_index].name)]) == kFiles[_index].bytes) _before += kFiles[_index++].bytes;
    if (_index == FILES) { [self end:nil]; return; }
    _mirror = 0;
    [self ask];
}

- (void)ask {
    if (g_fetch != self) { [self end:nil]; return; }
    NSFileManager *files = NSFileManager.defaultManager;
    if (![files fileExistsAtPath:self.part]) [files createFileAtPath:self.part contents:nil attributes:nil];
    _file = [NSFileHandle fileHandleForWritingAtPath:self.part];
    if (!_file) { [self end:@"write failed"]; return; }
    unsigned long long end = 0;
    [_file seekToEndReturningOffset:&end error:nil];
    _have = (int64_t)end;
    if (_have > kFiles[_index].bytes) { [_file truncateAtOffset:0 error:nil]; _have = 0; }
    [self tell:true];
    if (_have == kFiles[_index].bytes) { [self check]; return; }
    NSURL *url = [NSURL URLWithString:[mirrors()[_mirror] stringByAppendingString:@(kFiles[_index].name)]];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:30];
    if (_have) [r setValue:[NSString stringWithFormat:@"bytes=%lld-", _have] forHTTPHeaderField:@"Range"];
    [[_session dataTaskWithRequest:r] resume];
}

- (void)check {
    [_file closeFile];
    _file = nil;
    if (![hash_of(self.part) isEqual:@(kFiles[_index].sha256)]) {
        // Wrong bytes must not be continued.
        [NSFileManager.defaultManager removeItemAtPath:self.part error:nil];
        [self another:[NSString stringWithFormat:@"checksum mismatch for %s", kFiles[_index].name]];
        return;
    }
    if (g_fetch != self) { [self end:nil]; return; }
    NSString *to = [self.dir stringByAppendingPathComponent:@(kFiles[_index].name)];
    [NSFileManager.defaultManager removeItemAtPath:to error:nil];
    NSError *e = nil;
    if (![NSFileManager.defaultManager moveItemAtPath:self.part toPath:to error:&e]) { [self end:e.localizedDescription]; return; }
    _before += kFiles[_index++].bytes;
    _have = _told = 0;
    [self next];
}

- (void)another:(NSString *)why {
    _why = why;
    if (++_mirror < mirrors().count) [self ask];
    else [self end:_why];
}

- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)t didReceiveResponse:(NSURLResponse *)r completionHandler:(void (^)(NSURLSessionResponseDisposition))then {
    NSInteger status = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
    _why = nil;
    if (status == 200 && _have) { [_file truncateAtOffset:0 error:nil]; _have = _told = 0; } // the host starts over
    else if (status != 200 && status != 206) _why = [NSString stringWithFormat:@"network: HTTP %ld from %@", status, r.URL.host];
    then(_why ? NSURLSessionResponseCancel : NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)t didReceiveData:(NSData *)d {
    NSError *e = nil;
    if (g_fetch != self) { [t cancel]; return; }
    if (_have + (int64_t)d.length > kFiles[_index].bytes) _why = @"checksum: the file is larger than expected";
    else if (![_file writeData:d error:&e]) { [self end:e.localizedDescription ?: @"No space left on device"]; return; }
    if (_why) { [t cancel]; return; }
    _have += (int64_t)d.length;
    [self tell:false];
}

- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)error {
    if (g_fetch != self) { [_file closeFile]; _file = nil; [_session invalidateAndCancel]; return; }
    if (!_file) return;
    [_file synchronizeAndReturnError:nil];
    if (!_why && !error && _have == kFiles[_index].bytes) { [self check]; return; }
    [_file closeFile];
    _file = nil;
    [self another:_why ?: error.localizedDescription ?: @"connection closed early"];
}
@end

void mw_model_fetch(const uint8_t *dir, uint64_t n) {
    if (g_fetch) return;
    g_fetch = [MWFetch new];
    g_fetch.dir = [[NSString alloc] initWithBytes:dir length:n encoding:NSUTF8StringEncoding];
    [g_fetch start];
}

// What has come so far stays for the next time.
void mw_model_stop(void) { g_fetch = nil; }

// Only our own four files and their parts; never a folder with something else in it.
void mw_model_delete(const uint8_t *dir, uint64_t n) {
    NSString *d = [[NSString alloc] initWithBytes:dir length:n encoding:NSUTF8StringEncoding];
    for (int i = 0; i < FILES; i++) for (NSString *more in @[@"", @".partial"])
        [NSFileManager.defaultManager removeItemAtPath:[[d stringByAppendingPathComponent:@(kFiles[i].name)] stringByAppendingString:more] error:nil];
}

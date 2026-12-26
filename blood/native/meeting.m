// Meetings: records the microphone and other apps' sound to two files, writes the finished recording
// as .m4a, and plays it. What to record, the words for people and all other files are Blood's.
//
// Tests: MACWISPR_FAKE_MEETING names a folder with mic.wav and system.wav, which are then played into the
// recording in real time. No microphone and no other app is opened, with that or with MACWISPR_FAKE_MIC.
#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <AppKit/AppKit.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/CoreAudio.h>
#include <fcntl.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <unistd.h>
#include "paint.h"

// Events, as `recorder.blood` reads them.
enum { EV_TICK = 40, EV_ISSUE = 41, EV_WAKE = 42, EV_PART = 43, EV_PROGRESS = 44, EV_TRACK = 45, EV_SAVED = 46, EV_PLAYED = 47 };
// Of EV_ISSUE.
enum { MIC_SWITCHED = 1, MIC_LOST = 2, APPS_LOST = 3 };
enum { MIC = 0, APPS = 1 };

static const double kRate = 16000;
static const int64_t kGap = 8000;             // shorter gaps are only buffering
static const int64_t kStall = 5 * 16000;      // a drop-out worth telling
static const size_t kChunk = 16000 * 10;
static const int kAttempts = 5;

static NSString *text_of(const uint8_t *p, uint64_t n) {
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}
static int64_t give(NSString *s, uint8_t *out, uint64_t cap) {
    NSUInteger used = 0;
    [s getBytes:out maxLength:cap usedLength:&used encoding:NSUTF8StringEncoding options:0 range:NSMakeRange(0, s.length) remainingRange:NULL];
    return (int64_t)used;
}
static NSError *problem(NSString *what) { return [NSError errorWithDomain:@"MacWispr" code:1 userInfo:@{NSLocalizedDescriptionKey: what}]; }
static NSError *failure(NSString *what, OSStatus status) { return problem([NSString stringWithFormat:@"%@ failed (OSStatus %d)", what, (int)status]); }

// Does not advance while the Mac sleeps, so sleep is skipped and not filled with silence.
static double awake(void) { return NSProcessInfo.processInfo.systemUptime; }
static NSString *fake_folder(void) { return NSProcessInfo.processInfo.environment[@"MACWISPR_FAKE_MEETING"]; }
static bool faked(void) { return fake_folder() || NSProcessInfo.processInfo.environment[@"MACWISPR_FAKE_MIC"]; }

// ---- One track: any format in, 16 kHz mono 16-bit samples in a file ---------------------------------

static bool write_all(int fd, const void *p, size_t n) {
    while (n) {
        ssize_t k = write(fd, p, n);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return false;
        p = (const char *)p + k;
        n -= (size_t)k;
    }
    return true;
}

@interface MWTrack : NSObject
@end
@implementation MWTrack {
    int _fd;
    double _start;
    dispatch_queue_t _disk;
    os_unfair_lock _lock; // guards the numbers below
    int64_t _samples;     // on disk or on their way
    float _level, _peak;
    bool _closed, _failed;
    NSMutableArray<NSNumber *> *_stalls; // at, length, at, length ...
    NSLock *_turn;        // a restart can briefly have two callers
    AVAudioConverter *_converter;
    AVAudioFormat *_from, *_to;
}

- (instancetype)initWithPath:(NSString *)path start:(double)start {
    self = [super init];
    _fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (_fd < 0) return nil;
    _start = start;
    _lock = OS_UNFAIR_LOCK_INIT;
    _turn = [NSLock new];
    _stalls = [NSMutableArray new];
    _disk = dispatch_queue_create("macwispr.meeting.disk", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    _to = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:kRate channels:1 interleaved:NO];
    return self;
}

- (bool)reserve:(int64_t)n {
    os_unfair_lock_lock(&_lock);
    bool ok = !_closed && !_failed;
    if (ok) _samples += n;
    os_unfair_lock_unlock(&_lock);
    return ok;
}

// On _disk. After the first failure nothing more is written.
- (void)put:(const void *)p count:(int64_t)n {
    os_unfair_lock_lock(&_lock);
    bool failed = _failed;
    os_unfair_lock_unlock(&_lock);
    if (!failed && write_all(_fd, p, (size_t)n * 2)) return;
    os_unfair_lock_lock(&_lock);
    _failed = true;
    _samples -= n;
    os_unfair_lock_unlock(&_lock);
}

- (void)consume:(AVAudioPCMBuffer *)buffer {
    if (buffer.frameLength == 0) return;
    if (buffer.floatChannelData) {
        float rms = 0, peak = 0;
        AVAudioChannelCount channels = buffer.format.channelCount;
        for (AVAudioChannelCount c = 0; c < channels; c++) {
            float one = 0;
            if (c == 0) vDSP_rmsqv(buffer.floatChannelData[c], (vDSP_Stride)buffer.stride, &rms, buffer.frameLength);
            vDSP_maxmgv(buffer.floatChannelData[c], (vDSP_Stride)buffer.stride, &one, buffer.frameLength);
            peak = MAX(peak, one);
        }
        os_unfair_lock_lock(&_lock);
        _level = rms;
        _peak = MAX(_peak, peak);
        os_unfair_lock_unlock(&_lock);
    }
    [_turn lock];
    NSData *samples = [self convert:buffer];
    int64_t n = (int64_t)samples.length / 2;
    if (n > 0) {
        os_unfair_lock_lock(&_lock);
        int64_t at = _samples;
        os_unfair_lock_unlock(&_lock);
        int64_t gap = (int64_t)((awake() - _start) * kRate) - n - at;
        if (gap > kGap && [self reserve:gap]) {
            if (gap >= kStall) {
                os_unfair_lock_lock(&_lock);
                [_stalls addObjectsFromArray:@[@(at), @(gap)]];
                os_unfair_lock_unlock(&_lock);
            }
            dispatch_async(_disk, ^{
                NSData *quiet = [NSMutableData dataWithLength:kChunk * 2];
                for (int64_t left = gap; left > 0; left -= (int64_t)kChunk) [self put:quiet.bytes count:MIN(left, (int64_t)kChunk)];
            });
        }
        if ([self reserve:n]) dispatch_async(_disk, ^{ [self put:samples.bytes count:n]; });
    }
    [_turn unlock];
}

- (NSData *)convert:(AVAudioPCMBuffer *)buffer {
    if (!_converter || ![_from isEqual:buffer.format]) {
        _from = buffer.format;
        _converter = [[AVAudioConverter alloc] initFromFormat:_from toFormat:_to];
        _converter.downmix = YES;
    }
    if (!_converter) return nil;
    AVAudioFrameCount room = (AVAudioFrameCount)(buffer.frameLength * kRate / _from.sampleRate) + 64;
    AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_to frameCapacity:room];
    __block bool given = false;
    NSError *error = nil;
    AVAudioConverterOutputStatus status = [_converter convertToBuffer:out error:&error withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount n, AVAudioConverterInputStatus *s) {
        if (given) { *s = AVAudioConverterInputStatus_NoDataNow; return nil; }
        given = true;
        *s = AVAudioConverterInputStatus_HaveData;
        return buffer;
    }];
    if (status == AVAudioConverterOutputStatus_Error || out.frameLength == 0) return nil;
    AVAudioFrameCount n = out.frameLength;
    float *x = out.floatChannelData[0], scale = 32767, low = -32768, high = 32767;
    vDSP_vsmul(x, 1, &scale, x, 1, n);
    vDSP_vclip(x, 1, &low, &high, x, 1, n);
    NSMutableData *samples = [NSMutableData dataWithLength:n * 2];
    vDSP_vfixr16(x, 1, samples.mutableBytes, 1, n);
    return samples;
}

- (void)close {
    os_unfair_lock_lock(&_lock);
    bool again = _closed;
    _closed = true;
    os_unfair_lock_unlock(&_lock);
    if (again) return;
    dispatch_sync(_disk, ^{
        bool ok = fsync(self->_fd) == 0;
        close(self->_fd);
        os_unfair_lock_lock(&self->_lock);
        if (!ok) self->_failed = true;
        os_unfair_lock_unlock(&self->_lock);
    });
}

- (float)level { os_unfair_lock_lock(&_lock); float v = _level; os_unfair_lock_unlock(&_lock); return v; }
- (float)peak { os_unfair_lock_lock(&_lock); float v = _peak; os_unfair_lock_unlock(&_lock); return v; }
- (bool)failed { os_unfair_lock_lock(&_lock); bool v = _failed; os_unfair_lock_unlock(&_lock); return v; }

// Samples missing at the end, then where each drop-out began and how long it was.
- (NSString *)gaps {
    os_unfair_lock_lock(&_lock);
    int64_t missing = MAX(0, (int64_t)((awake() - _start) * kRate) - _samples);
    NSString *all = [_stalls componentsJoinedByString:@" "];
    os_unfair_lock_unlock(&_lock);
    return [NSString stringWithFormat:@"%lld %@", missing, all];
}
@end

// ---- Devices ----------------------------------------------------------------------------------------

static OSStatus read_property(AudioObjectID object, AudioObjectPropertySelector what, UInt32 qn, const void *q, UInt32 size, void *out) {
    AudioObjectPropertyAddress a = {what, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    return AudioObjectGetPropertyData(object, &a, qn, q, &size, out);
}

static AudioDeviceID device_named(NSString *uid) {
    if (uid.length == 0) return kAudioObjectUnknown;
    CFStringRef name = (__bridge CFStringRef)uid;
    AudioDeviceID found = kAudioObjectUnknown;
    return read_property(kAudioObjectSystemObject, kAudioHardwarePropertyTranslateUIDToDevice, sizeof name, &name, sizeof found, &found) == noErr ? found : kAudioObjectUnknown;
}

static NSString *output_name(NSError **error) {
    AudioDeviceID device = kAudioObjectUnknown;
    OSStatus s = read_property(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultSystemOutputDevice, 0, NULL, sizeof device, &device);
    if (s != noErr) { *error = failure(@"Finding the output device", s); return nil; }
    CFStringRef uid = NULL;
    s = read_property(device, kAudioDevicePropertyDeviceUID, 0, NULL, sizeof uid, &uid);
    if (s != noErr || !uid) { *error = failure(@"Reading the output device", s); return nil; }
    return CFBridgingRelease(uid);
}

// A source of sound that is rebuilt when devices change, into the same track.
@interface MWSource : NSObject {
@protected
    dispatch_queue_t _control;
    MWTrack *_track; // nil once stopped; only on _control
}
@end
@implementation MWSource {
    bool _pending;
    AudioObjectPropertyListenerBlock _listener;
    NSArray<NSNumber *> *_watched;
}
- (instancetype)init {
    self = [super init];
    _control = dispatch_queue_create("macwispr.meeting.source", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    return self;
}
// For subclasses; all on _control.
- (NSError *)build { return nil; }
- (void)teardown {}
- (bool)healthy { return true; }
- (void)rebuilt {}
- (uint32_t)lost { return 0; }
- (NSArray<NSNumber *> *)properties { return @[]; }

- (NSError *)startInto:(MWTrack *)track {
    __block NSError *error = nil;
    dispatch_sync(_control, ^{
        self->_track = track;
        error = [self build];
        if (error) { [self teardown]; self->_track = nil; }
    });
    if (error) return error;
    __weak MWSource *me = self;
    _listener = ^(UInt32 n, const AudioObjectPropertyAddress *a) { [me restart:false]; };
    _watched = self.properties;
    for (NSNumber *p in _watched) {
        AudioObjectPropertyAddress a = {p.unsignedIntValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &a, _control, _listener);
    }
    return nil;
}

// Changes come in bursts: wait until they settle, then rebuild once.
- (void)restart:(bool)force {
    dispatch_async(_control, ^{
        if (!self->_track || self->_pending) return;
        self->_pending = true;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), self->_control, ^{
            self->_pending = false;
            [self rebuild:force attempt:1];
        });
    });
}

- (void)rebuild:(bool)force attempt:(int)attempt {
    if (!_track || (!force && self.healthy)) return;
    [self teardown];
    NSError *error = [self build];
    if (!error) { [self rebuilt]; return; }
    [self teardown];
    if (attempt >= kAttempts) { mw_post(EV_ISSUE, error.localizedDescription, self.lost); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), _control, ^{ [self rebuild:true attempt:attempt + 1]; });
}

- (void)stop {
    for (NSNumber *p in _watched) {
        AudioObjectPropertyAddress a = {p.unsignedIntValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &a, _control, _listener);
    }
    _watched = nil;
    dispatch_sync(_control, ^{ self->_track = nil; [self teardown]; });
}
@end

// The room. Its own engine, so dictation keeps working during a meeting.
@interface MWRoom : MWSource
@property (copy) NSString *uid; // of the chosen microphone, or empty
@end
@implementation MWRoom {
    AVAudioEngine *_engine;
    AudioDeviceID _device;
    id _observer;
    bool _tapped;
}
- (NSArray<NSNumber *> *)properties { return @[@(kAudioHardwarePropertyDefaultInputDevice), @(kAudioHardwarePropertyDevices)]; }
- (uint32_t)lost { return MIC_LOST; }

- (AudioDeviceID)wanted {
    AudioDeviceID chosen = device_named(self.uid), standard = kAudioObjectUnknown;
    if (chosen != kAudioObjectUnknown) return chosen;
    read_property(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice, 0, NULL, sizeof standard, &standard);
    return standard;
}

- (NSError *)build {
    NSString *none = @"No microphone input available. Check the microphone and MacWispr's Microphone permission.";
    @try {
        if (!_engine) {
            _engine = [AVAudioEngine new];
            __weak MWRoom *me = self;
            _observer = [NSNotificationCenter.defaultCenter addObserverForName:AVAudioEngineConfigurationChangeNotification object:_engine queue:nil
                                                                    usingBlock:^(NSNotification *n) { [me restart:false]; }];
        }
        AVAudioInputNode *input = _engine.inputNode;
        AudioDeviceID device = self.wanted;
        _device = kAudioObjectUnknown;
        if (device != kAudioObjectUnknown && input.audioUnit
            && AudioUnitSetProperty(input.audioUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, sizeof device) == noErr) _device = device;
        AVAudioFormat *format = [input outputFormatForBus:0];
        if (format.sampleRate <= 0 || format.channelCount == 0) return problem(none);
        MWTrack *track = _track;
        [input installTapOnBus:0 bufferSize:4096 format:format block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) { [track consume:buffer]; }];
        _tapped = true;
        NSError *error = nil;
        return [_engine startAndReturnError:&error] ? nil : error ?: problem(none);
    } @catch (NSException *e) { // AVFAudio throws when a device disappears half way
        return problem(e.reason ?: none);
    }
}

- (void)teardown {
    @try {
        if (_tapped) [_engine.inputNode removeTapOnBus:0];
        [_engine stop];
    } @catch (NSException *e) {}
    _tapped = false;
    if (!_track && _observer) { [NSNotificationCenter.defaultCenter removeObserver:_observer]; _observer = nil; }
}
- (bool)healthy { return _engine.running && _device == self.wanted; }
- (void)rebuilt { if (self.uid.length && device_named(self.uid) == kAudioObjectUnknown) mw_post(EV_ISSUE, @"", MIC_SWITCHED); }
@end

// Everything other apps play, through a private tap on the output device.
@interface MWApps : MWSource
@end
@implementation MWApps {
    AudioObjectID _tap, _device;
    AudioDeviceIOProcID _proc;
    NSString *_output;
    dispatch_queue_t _io; // not _control, so that stopping never waits for itself
}
- (NSArray<NSNumber *> *)properties {
    return @[@(kAudioHardwarePropertyDefaultSystemOutputDevice), @(kAudioHardwarePropertyDefaultOutputDevice), @(kAudioHardwarePropertyDevices)];
}
- (uint32_t)lost { return APPS_LOST; }

- (NSError *)build {
    if (!_io) _io = dispatch_queue_create("macwispr.meeting.apps", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    // Without MacWispr's own sounds.
    pid_t pid = getpid();
    AudioObjectID me = kAudioObjectUnknown;
    OSStatus s = read_property(kAudioObjectSystemObject, kAudioHardwarePropertyTranslatePIDToProcessObject, sizeof pid, &pid, sizeof me, &me);
    CATapDescription *tap = [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:s == noErr && me != kAudioObjectUnknown ? @[@(me)] : @[]];
    tap.UUID = NSUUID.UUID;
    tap.name = @"MacWispr Meeting";
    tap.muteBehavior = CATapUnmuted;
    tap.privateTap = YES;
    s = AudioHardwareCreateProcessTap(tap, &_tap);
    if (s != noErr) return failure(@"Creating the system audio tap", s);
    NSError *error = nil;
    if (!(_output = output_name(&error))) return error;
    NSDictionary *whole = @{
        @kAudioAggregateDeviceNameKey: @"MacWispr Meeting Tap",
        @kAudioAggregateDeviceUIDKey: [@"com.macwispr.meeting." stringByAppendingString:NSUUID.UUID.UUIDString],
        @kAudioAggregateDeviceMainSubDeviceKey: _output,
        @kAudioAggregateDeviceIsPrivateKey: @YES,
        @kAudioAggregateDeviceIsStackedKey: @NO,
        @kAudioAggregateDeviceTapAutoStartKey: @YES,
        @kAudioAggregateDeviceSubDeviceListKey: @[@{@kAudioSubDeviceUIDKey: _output}],
        @kAudioAggregateDeviceTapListKey: @[@{@kAudioSubTapDriftCompensationKey: @YES, @kAudioSubTapUIDKey: tap.UUID.UUIDString}],
    };
    s = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)whole, &_device);
    if (s != noErr) return failure(@"Creating the system audio device", s);
    AudioStreamBasicDescription about = {0};
    s = read_property(_tap, kAudioTapPropertyFormat, 0, NULL, sizeof about, &about);
    if (s != noErr) return failure(@"Reading the system audio format", s);
    AVAudioFormat *format = [[AVAudioFormat alloc] initWithStreamDescription:&about];
    if (!format) return problem(@"System audio has an unsupported format.");
    MWTrack *track = _track;
    s = AudioDeviceCreateIOProcIDWithBlock(&_proc, _device, _io, ^(const AudioTimeStamp *now, const AudioBufferList *in, const AudioTimeStamp *t, AudioBufferList *out, const AudioTimeStamp *u) {
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format bufferListNoCopy:in deallocator:nil];
        if (buffer) [track consume:buffer];
    });
    if (s == noErr) s = AudioDeviceStart(_device, _proc);
    return s == noErr ? nil : failure(@"Starting system audio", s);
}

- (void)teardown {
    if (_device != kAudioObjectUnknown) {
        if (_proc) { AudioDeviceStop(_device, _proc); AudioDeviceDestroyIOProcID(_device, _proc); }
        AudioHardwareDestroyAggregateDevice(_device);
    }
    if (_tap != kAudioObjectUnknown) AudioHardwareDestroyProcessTap(_tap);
    _proc = NULL;
    _device = _tap = kAudioObjectUnknown;
    _output = nil;
}
- (bool)healthy {
    NSError *error = nil;
    NSString *now = output_name(&error);
    return _device != kAudioObjectUnknown && now && [now isEqual:_output];
}
@end

// Tests: a sound file at the speed of real sound.
@interface MWFake : MWSource
@property (copy) NSString *path;
@end
@implementation MWFake { dispatch_source_t _timer; }
- (NSError *)build {
    NSError *error = nil;
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:self.path] error:&error];
    if (!file) return error;
    MWTrack *track = _track;
    AVAudioFrameCount part = (AVAudioFrameCount)(file.processingFormat.sampleRate / 10);
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _control);
    dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 10, NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_timer, ^{
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:part];
        if (file.framePosition < file.length && [file readIntoBuffer:buffer frameCount:part error:nil]) { [track consume:buffer]; return; }
        buffer.frameLength = part; // silence after the end
        for (AVAudioChannelCount c = 0; c < buffer.format.channelCount; c++) memset(buffer.floatChannelData[c], 0, part * sizeof(float));
        [track consume:buffer];
    });
    dispatch_resume(_timer);
    return nil;
}
- (void)teardown { if (_timer) dispatch_source_cancel(_timer); _timer = nil; }
@end

// ---- Recording: called from Blood ----------------------------------------------------------------------

static MWTrack *g_track[2];
static MWSource *g_source[2];
static NSTimer *g_tick;
static double g_start;

// Opens one source (0 microphone, 1 other apps) into `path`. Returns 0, or the length of the reason in `why`, or -1 when
// the file cannot be made. `device` is the chosen microphone's UID.
int64_t mw_meeting_open(uint32_t source, const uint8_t *path, uint64_t n, const uint8_t *device, uint64_t m, uint8_t *why, uint64_t cap) {
    if (source > APPS || g_track[source]) return -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if (!g_track[MIC] && !g_track[APPS]) return;
            for (int i = 0; i < 2; i++) [g_source[i] restart:true]; // devices start over after sleep
            mw_post(EV_WAKE, @"", 0);
        }];
    });
    // Both tracks count from the same moment.
    if (!g_track[MIC] && !g_track[APPS]) g_start = awake();
    MWTrack *track = [[MWTrack alloc] initWithPath:text_of(path, n) start:g_start];
    if (!track) return -1;
    MWSource *from;
    if (faked()) {
        MWFake *fake = [MWFake new];
        fake.path = [fake_folder() ?: @"/nowhere" stringByAppendingPathComponent:source == MIC ? @"mic.wav" : @"system.wav"];
        from = fake;
    } else if (source == MIC) {
        MWRoom *room = [MWRoom new];
        room.uid = [text_of(device, m) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        from = room;
    } else from = [MWApps new];
    NSError *error = [from startInto:track];
    if (error) {
        [track close];
        unlink(text_of(path, n).fileSystemRepresentation);
        return MAX(1, give(error.localizedDescription ?: @"unknown error", why, cap));
    }
    g_track[source] = track;
    g_source[source] = from;
    if (!g_tick) g_tick = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) { mw_post(EV_TICK, @"", 0); }];
    return 0;
}

double mw_meeting_level(uint32_t source) { return source > APPS ? 0 : g_track[source].level; }
double mw_meeting_peak(uint32_t source) { return source > APPS ? 0 : g_track[source].peak; }
// The disk is full, or the file cannot be written for another reason.
uint32_t mw_meeting_failed(void) { return g_track[MIC].failed || g_track[APPS].failed; }
// "missing at length at length ..." in samples; empty when the source is not recorded.
int64_t mw_meeting_gaps(uint32_t source, uint8_t *out, uint64_t cap) { return source > APPS || !g_track[source] ? 0 : give(g_track[source].gaps, out, cap); }

// Stops both sources and finishes their files. Returns 1 when something could not be written.
uint32_t mw_meeting_close(void) {
    [g_tick invalidate];
    g_tick = nil;
    for (int i = 0; i < 2; i++) [g_source[i] stop];
    for (int i = 0; i < 2; i++) [g_track[i] close];
    uint32_t failed = mw_meeting_failed();
    for (int i = 0; i < 2; i++) { g_source[i] = nil; g_track[i] = nil; }
    return failed;
}

// ---- After the recording ----------------------------------------------------------------------------

static dispatch_queue_t work(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("macwispr.meeting.work", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)); });
    return queue;
}

static NSString *in_folder(NSString *dir, uint32_t source, NSString *kind) { return [dir stringByAppendingPathComponent:[source == MIC ? @"mic." : @"system." stringByAppendingString:kind]]; }

// Samples `at`..`at + n` of a raw file, added to `mix`. Returns how many there were.
static size_t add_samples(int fd, int64_t at, size_t n, float *mix) {
    int16_t *raw = malloc(n * 2);
    ssize_t got = pread(fd, raw, n * 2, at * 2);
    size_t k = got > 0 ? (size_t)got / 2 : 0;
    float *x = malloc((k + 1) * sizeof(float)), scale = 1.0f / 32767;
    vDSP_vflt16(raw, 1, x, 1, k);
    vDSP_vsma(x, 1, &scale, mix, 1, mix, 1, k);
    free(raw);
    free(x);
    return k;
}

// A finished meeting only has its .m4a left: back to raw samples, through a second file so that a crash leaves no half track.
static NSError *unpack(NSString *from, NSString *to) {
    NSError *error = nil;
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:from] commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:&error];
    if (!file) return error;
    if (file.processingFormat.sampleRate != kRate || file.processingFormat.channelCount != 1) return problem(@"The saved recording has an unexpected format.");
    NSString *part = [to stringByAppendingString:@".part"];
    int fd = open(part.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) return problem(@(strerror(errno)));
    bool ok = true;
    while (ok && file.framePosition < file.length) @autoreleasepool {
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:kChunk];
        if (![file readIntoBuffer:buffer error:&error]) { ok = false; break; }
        AVAudioFrameCount n = buffer.frameLength;
        if (n == 0) break;
        float *x = buffer.floatChannelData[0], scale = 32767, low = -32768, high = 32767;
        vDSP_vsmul(x, 1, &scale, x, 1, n);
        vDSP_vclip(x, 1, &low, &high, x, 1, n);
        NSMutableData *samples = [NSMutableData dataWithLength:n * 2];
        vDSP_vfixr16(x, 1, samples.mutableBytes, 1, n);
        if (!write_all(fd, samples.bytes, samples.length)) { error = problem(@(strerror(errno))); ok = false; }
    }
    close(fd);
    if (ok && rename(part.fileSystemRepresentation, to.fileSystemRepresentation) == 0) return nil;
    unlink(part.fileSystemRepresentation);
    return error ?: problem(@"The saved recording could not be read.");
}

// THE ONE PLACE THAT NEEDS THE SPEECH ENGINE.
// Reads `pcm` (raw 16 kHz mono 16-bit, no header), calls `part` with seconds and text for every stretch of speech in order,
// and `done` with 0 to 1. Returns nil when all of it is transcribed. Runs on the work queue and may block it.
//
// mw_transcribe (transcribe.h) cuts at pauses as 1.4 did, skips silence, lets dictation go first and stops at the first part that
// fails, so that the whole meeting can be tried again. Until that file is in this folder, meetings are recorded but not transcribed.
static volatile int g_cancel;

#if __has_include("transcribe.h")
#include "transcribe.h"

typedef struct { __unsafe_unretained void (^part)(double, double, NSString *), (^done)(double); } Tell;
static void on_part(size_t from, size_t to, const char *text, void *ctx) { ((Tell *)ctx)->part(from / kRate, to / kRate, @(text) ?: @""); }
static void on_share(double share, void *ctx) { ((Tell *)ctx)->done(share); }

// The engine reads WAV files: the same samples behind a header, beside the recording, for as long as it takes.
static NSString *as_wav(NSString *pcm, NSError **error) {
    NSString *path = [pcm.stringByDeletingPathExtension stringByAppendingString:@".part.wav"];
    int from = open(pcm.fileSystemRepresentation, O_RDONLY | O_CLOEXEC), to = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    bool ok = from >= 0 && to >= 0;
    if (ok) {
        uint32_t size = (uint32_t)MIN(lseek(from, 0, SEEK_END) & ~1LL, (off_t)0xFFFFFF00);
        lseek(from, 0, SEEK_SET);
        struct __attribute__((packed)) { char riff[4]; uint32_t all; char wave[8]; uint32_t n; uint16_t format, channels; uint32_t rate, bytes; uint16_t frame, bits; char data[4]; uint32_t size; } head =
            {{'R','I','F','F'}, size + 36, {'W','A','V','E','f','m','t',' '}, 16, 1, 1, 16000, 32000, 2, 16, {'d','a','t','a'}, size};
        ok = write_all(to, &head, sizeof head);
        void *block = malloc(1 << 20);
        for (uint32_t left = size; ok && left;) {
            ssize_t k = read(from, block, MIN(left, 1u << 20));
            if (k <= 0) { ok = false; break; }
            ok = write_all(to, block, (size_t)k);
            left -= (uint32_t)k;
        }
        free(block);
    }
    if (!ok) *error = problem(@(strerror(errno)));
    if (from >= 0) close(from);
    if (to >= 0) close(to);
    if (!ok) unlink(path.fileSystemRepresentation);
    return ok ? path : nil;
}

static NSError *transcribe_file(NSString *pcm, void (^part)(double from, double to, NSString *text), void (^done)(double share)) {
    NSError *error = nil;
    NSString *wav = as_wav(pcm, &error);
    if (!wav) return error;
    Tell tell = {part, done};
    int32_t code = mw_transcribe(NULL, 0, wav.fileSystemRepresentation, "auto", &g_cancel, on_part, on_share, &tell, NULL);
    unlink(wav.fileSystemRepresentation);
    static NSString *const why[] = {nil, @"The speech model could not be loaded.", @"The recording could not be read.", @"The speech engine failed.", @"out of memory", @"cancelled"};
    return code == 0 ? nil : problem(code > 0 && code < 6 ? why[code] : @"The speech engine failed.");
}
#else
static NSError *transcribe_file(NSString *pcm, void (^part)(double from, double to, NSString *text), void (^done)(double share)) {
    return problem(@"Meeting transcription is not connected to the speech engine yet.");
}
#endif

// The app is about to quit: whoever transcribes should stop. The meeting is offered again at the next start.
void mw_meeting_cancel(void) { g_cancel = 1; }

// Transcribes one source of the meeting in `dir`. Answers with EV_PART "from to text" and EV_PROGRESS, then EV_TRACK with an error or nothing.
void mw_meeting_transcribe(const uint8_t *path, uint64_t n, uint32_t source) {
    NSString *dir = text_of(path, n);
    dispatch_async(work(), ^{ @autoreleasepool {
        NSString *pcm = in_folder(dir, source, @"pcm"), *packed = in_folder(dir, source, @"m4a");
        NSError *error = nil;
        if (![NSFileManager.defaultManager fileExistsAtPath:pcm]) error = unpack(packed, pcm);
        if (!error) error = transcribe_file(pcm, ^(double from, double to, NSString *text) {
            mw_post(EV_PART, [NSString stringWithFormat:@"%.3f %.3f %@", from, to, text], source);
        }, ^(double share) { mw_post(EV_PROGRESS, @"", share); });
        mw_post(EV_TRACK, error ? error.localizedDescription ?: @"unknown error" : @"", source);
    } });
}

// One .m4a from one or two raw files, mixed. Written beside the old one, which it then replaces.
static NSError *encode(NSString *to, const int *fds, int count) {
    int64_t length = 0;
    for (int i = 0; i < count; i++) length = MAX(length, lseek(fds[i], 0, SEEK_END) / 2);
    NSString *part = [to.stringByDeletingPathExtension stringByAppendingString:@".part.m4a"];
    [NSFileManager.defaultManager removeItemAtPath:part error:nil];
    NSError *error = nil;
    @autoreleasepool {
        NSDictionary *how = @{AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @(kRate), AVNumberOfChannelsKey: @1, AVEncoderBitRateKey: @32000};
        AVAudioFile *file = [[AVAudioFile alloc] initForWriting:[NSURL fileURLWithPath:part] settings:how commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:&error];
        for (int64_t at = 0; file && at < length; at += (int64_t)kChunk) @autoreleasepool {
            AVAudioFrameCount n = (AVAudioFrameCount)MIN((int64_t)kChunk, length - at);
            AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:n];
            buffer.frameLength = n;
            float *x = buffer.floatChannelData[0], low = -1, high = 1;
            memset(x, 0, n * sizeof(float));
            for (int i = 0; i < count; i++) add_samples(fds[i], at, n, x);
            vDSP_vclip(x, 1, &low, &high, x, 1, n);
            NSError *e = nil;
            if (![file writeFromBuffer:buffer error:&e]) { error = e ?: problem(@"The audio could not be written."); break; }
        }
    } // the file is complete once it is let go
    if (!error && rename(part.fileSystemRepresentation, to.fileSystemRepresentation) != 0) error = problem(@(strerror(errno)));
    if (error) unlink(part.fileSystemRepresentation);
    return error;
}

// Writes mic.m4a, system.m4a and audio.m4a from the raw files that are there, then removes those. Answers with EV_SAVED.
void mw_meeting_export(const uint8_t *path, uint64_t n) {
    NSString *dir = text_of(path, n);
    dispatch_async(work(), ^{ @autoreleasepool {
        int fds[2], count = 0;
        NSMutableArray<NSString *> *raw = [NSMutableArray new];
        NSError *error = nil;
        for (uint32_t i = 0; i < 2; i++) {
            NSString *pcm = in_folder(dir, i, @"pcm");
            int fd = open(pcm.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
            if (fd < 0) continue;
            fds[count++] = fd;
            [raw addObject:pcm];
            if (!error) error = encode(in_folder(dir, i, @"m4a"), &fd, 1);
        }
        if (!error && count) error = encode([dir stringByAppendingPathComponent:@"audio.m4a"], fds, count);
        for (int i = 0; i < count; i++) close(fds[i]);
        if (!error) for (NSString *pcm in raw) unlink(pcm.fileSystemRepresentation);
        mw_post(EV_SAVED, error ? error.localizedDescription ?: @"unknown error" : @"", 0);
    } });
}

// ---- Playing ----------------------------------------------------------------------------------------

static AVAudioPlayer *g_player;
static NSTimer *g_player_tick;

static void player_ticks(bool on) {
    [g_player_tick invalidate];
    g_player_tick = on ? [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        if (!g_player.playing) player_ticks(false);
        mw_post(EV_PLAYED, @"", 0);
    }] : nil;
}

// Returns the length in seconds, or -1 when there is nothing to play. Stops what was playing.
double mw_player_open(const uint8_t *path, uint64_t n) {
    player_ticks(false);
    [g_player stop];
    g_player = n ? [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:text_of(path, n)] error:nil] : nil;
    return g_player ? g_player.duration : -1;
}
void mw_player_toggle(void) {
    if (faked()) return;
    if (g_player.playing) [g_player pause]; else [g_player play];
    player_ticks(g_player.playing);
}
uint32_t mw_player_playing(void) { return g_player.playing; }
double mw_player_position(void) { return g_player.currentTime; }

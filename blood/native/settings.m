// Saving settings, and which microphones there are.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreAudio/CoreAudio.h>
#include "paint.h"
#include "ui.h"

extern void mw_sound(const uint8_t *name, uint64_t n, double volume); // host.m

static NSString *text_of(const uint8_t *p, uint64_t n) { return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @""; }

static int64_t give(NSString *s, uint8_t *out, uint64_t cap) {
    NSUInteger used = 0;
    [s getBytes:out maxLength:cap usedLength:&used encoding:NSUTF8StringEncoding options:0 range:NSMakeRange(0, s.length) remainingRange:NULL];
    return (int64_t)used;
}

void mw_save(const uint8_t *name, uint64_t n, uint32_t sort, const uint8_t *value, uint64_t k) {
    NSString *key = text_of(name, n), *v = text_of(value, k);
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    switch (sort) {
        case 0: [d setObject:v forKey:key]; break;
        case 1: [d setBool:[v isEqual:@"1"] forKey:key]; break;
        case 2: [d setDouble:v.doubleValue forKey:key]; break;
        case 3: [d setObject:[v dataUsingEncoding:NSUTF8StringEncoding] forKey:key]; break;
        default: [d removeObjectForKey:key];
    }
}

// ---- Microphones -----------------------------------------------------------------------------

static AudioObjectPropertyAddress at(AudioObjectPropertySelector what, AudioObjectPropertyScope scope) {
    return (AudioObjectPropertyAddress){what, scope, kAudioObjectPropertyElementMain};
}

static NSString *string_of(AudioObjectID device, AudioObjectPropertySelector what) {
    AudioObjectPropertyAddress a = at(what, kAudioObjectPropertyScopeGlobal);
    CFStringRef s = NULL;
    UInt32 size = sizeof s;
    return AudioObjectGetPropertyData(device, &a, 0, NULL, &size, &s) == noErr && s ? CFBridgingRelease(s) : nil;
}

static bool hears(AudioObjectID device) {
    AudioObjectPropertyAddress a = at(kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput);
    UInt32 size = 0, channels = 0;
    if (AudioObjectGetPropertyDataSize(device, &a, 0, NULL, &size) != noErr || size < sizeof(AudioBufferList)) return false;
    AudioBufferList *list = malloc(size);
    if (AudioObjectGetPropertyData(device, &a, 0, NULL, &size, list) == noErr)
        for (UInt32 i = 0; i < list->mNumberBuffers; i++) channels += list->mBuffers[i].mNumberChannels;
    free(list);
    return channels > 0;
}

static void watch_devices(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        AudioObjectPropertySelector both[] = {kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice};
        for (int i = 0; i < 2; i++) {
            AudioObjectPropertyAddress a = at(both[i], kAudioObjectPropertyScopeGlobal);
            AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &a, dispatch_get_main_queue(), ^(UInt32 n, const AudioObjectPropertyAddress *x) { mw_post(EV_DEVICES, @"", 0); });
        }
    });
}

// "uid\tname" a line, by name. Only asks what is there; no microphone is opened.
int64_t mw_mics(uint8_t *out, uint64_t cap) {
    watch_devices();
    AudioObjectPropertyAddress a = at(kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, NULL, &size) != noErr || !size) return 0;
    AudioObjectID *ids = malloc(size);
    NSMutableArray *all = [NSMutableArray new];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, ids) == noErr)
        for (UInt32 i = 0; i < size / sizeof *ids; i++) {
            NSString *uid = string_of(ids[i], kAudioDevicePropertyDeviceUID), *name = string_of(ids[i], kAudioObjectPropertyName);
            UInt32 alive = 1, n = sizeof alive;
            AudioObjectPropertyAddress b = at(kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal);
            AudioObjectGetPropertyData(ids[i], &b, 0, NULL, &n, &alive);
            if (uid.length && name && alive && hears(ids[i])) [all addObject:@[uid, name]];
        }
    free(ids);
    [all sortUsingComparator:^(NSArray *p, NSArray *q) { return [p[1] localizedCaseInsensitiveCompare:q[1]]; }];
    NSMutableString *s = [NSMutableString new];
    for (NSArray *m in all) [s appendFormat:@"%@\t%@\n", m[0], [m[1] stringByReplacingOccurrencesOfString:@"\n" withString:@" "]];
    return give(s, out, cap);
}

static AudioObjectID default_device(AudioObjectPropertySelector what) {
    AudioObjectPropertyAddress a = at(what, kAudioObjectPropertyScopeGlobal);
    AudioObjectID d = kAudioObjectUnknown;
    UInt32 size = sizeof d;
    return AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, &d) == noErr ? d : kAudioObjectUnknown;
}

int64_t mw_default_mic(uint8_t *out, uint64_t cap) {
    AudioObjectID d = default_device(kAudioHardwarePropertyDefaultInputDevice);
    return give((d ? string_of(d, kAudioObjectPropertyName) : nil) ?: @"System Default", out, cap);
}

// The chimes cannot be heard: the sound is off or the volume is at zero.
uint32_t mw_muted(void) {
    AudioObjectID d = default_device(kAudioHardwarePropertyDefaultOutputDevice);
    if (!d) return 0;
    AudioObjectPropertyAddress a = at(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput);
    UInt32 mute = 0, size = sizeof mute;
    if (AudioObjectHasProperty(d, &a) && AudioObjectGetPropertyData(d, &a, 0, NULL, &size, &mute) == noErr && mute) return 1;
    a = at('vmvc', kAudioDevicePropertyScopeOutput); // kAudioHardwareServiceDeviceProperty_VirtualMainVolume
    Float32 volume = 1;
    size = sizeof volume;
    return AudioObjectHasProperty(d, &a) && AudioObjectGetPropertyData(d, &a, 0, NULL, &size, &volume) == noErr && volume < 0.01;
}

uint32_t mw_at_login(void) {
    NSAppleEventDescriptor *e = NSAppleEventManager.sharedAppleEventManager.currentAppleEvent;
    return e.eventID == kAEOpenApplication && [e paramDescriptorForKeyword:keyAEPropData].enumCodeValue == keyAELaunchedAsLogInItem;
}

int64_t mw_version(uint8_t *out, uint64_t cap) { return give([NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"dev", out, cap); }

void mw_sound_after(const uint8_t *name, uint64_t n, double volume, double seconds) {
    NSData *d = [NSData dataWithBytes:name length:n];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ mw_sound(d.bytes, d.length, volume); });
}

// ---- Saved test recordings -----------------------------------------------------------------------

uint32_t mw_captures(const uint8_t *dir, uint64_t n) {
    return (uint32_t)[NSFileManager.defaultManager contentsOfDirectoryAtURL:[NSURL fileURLWithPath:text_of(dir, n)] includingPropertiesForKeys:nil
                                                                    options:NSDirectoryEnumerationSkipsHiddenFiles error:nil].count;
}

void mw_captures_open(const uint8_t *dir, uint64_t n) {
    NSURL *u = [NSURL fileURLWithPath:text_of(dir, n)];
    [NSFileManager.defaultManager createDirectoryAtURL:u withIntermediateDirectories:YES attributes:nil error:nil];
    [NSWorkspace.sharedWorkspace openURL:u];
}

void mw_captures_clear(const uint8_t *dir, uint64_t n) {
    NSURL *u = [NSURL fileURLWithPath:text_of(dir, n)];
    if (![u.lastPathComponent isEqual:@"dev-captures"]) return; // nothing else is ever emptied
    for (NSURL *f in [NSFileManager.defaultManager contentsOfDirectoryAtURL:u includingPropertiesForKeys:nil options:0 error:nil]) [NSFileManager.defaultManager removeItemAtURL:f error:nil];
}

// ---- Accessibility --------------------------------------------------------------------------------

// macOS ties the permission to the app's signature. After an update it can be shown as on and still be denied:
// take the app's own entry away, then ask again.
void mw_reset_accessibility(void) {
    NSString *me = NSBundle.mainBundle.bundleIdentifier;
    if (!me || AXIsProcessTrusted()) return;
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/tccutil"];
    t.arguments = @[@"reset", @"Accessibility", me];
    t.standardOutput = t.standardError = NSFileHandle.fileHandleWithNullDevice;
    if ([t launchAndReturnError:nil]) [t waitUntilExit];
}

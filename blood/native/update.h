// Updates from the appcast that MacWispr 1.x uses with Sparkle: same feed, same key.
#pragma once
#import <Foundation/Foundation.h>

@interface MWUpdate : NSObject
@property NSString *version, *notes;
@property NSURL *url;
@property NSData *signature;
@property int64_t length;
@end

// -1, 0 or 1. "1.4.0-beta.2" comes before "1.4.0", "1.10" after "1.9".
int mw_version_order(NSString *a, NSString *b);

// The newest release in the feed that is newer than `current` and runs on macOS `os`, or nil.
MWUpdate *mw_update_pick(NSData *feed, NSString *current, NSString *os);

// Checks the archive and unpacks it into `dir`, which must be empty and private. Returns nil and
// sets `*why` unless everything holds: the length and Ed25519 signature from the feed, one app with
// this bundle id, the version the feed promised, newer than `current`, and an intact code signature
// that meets `requirement` (nil: any).
NSURL *mw_update_unpack(NSData *archive, MWUpdate *update, NSString *key, NSString *bundle, NSString *current,
                        NSString *requirement, NSURL *dir, NSString **why);

// What Home, History and Meetings need from macOS besides sound: dates and numbers as the user's
// region writes them, the system's search, the Trash, Finder, and the `macwispr` command's link.
#import <AppKit/AppKit.h>

static NSString *text_of(const uint8_t *p, uint64_t n) {
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

static int64_t give(NSString *s, uint8_t *out, uint64_t cap) {
    NSUInteger used = 0;
    [s getBytes:out maxLength:cap usedLength:&used encoding:NSUTF8StringEncoding options:0 range:NSMakeRange(0, s.length) remainingRange:NULL];
    return (int64_t)used;
}

// Days since 1970 on the user's calendar.
int64_t mw_local_day(double unix_time) {
    return (int64_t)floor((unix_time + [NSTimeZone.localTimeZone secondsFromGMTForDate:[NSDate dateWithTimeIntervalSince1970:unix_time]]) / 86400);
}

enum { DATE_DAY = 0, DATE_TIME = 1, DATE_LONG = 2, DATE_WEEKDAY = 3, DATE_ID = 4, DATE_TITLE = 5 };

// 0 "Saturday, 26 December", 1 "14:05", 2 "26 Dec 2026 at 14:05", 3 "Sat", 4 "2026-12-26_140509", 5 "2026-12-26 14:05".
int64_t mw_date_text(uint32_t style, double unix_time, uint8_t *out, uint64_t cap) {
    static NSDateFormatter *all[6];
    if (style > 5) return 0;
    NSDateFormatter *f = all[style];
    if (!f) {
        f = all[style] = [NSDateFormatter new];
        switch (style) {
            case DATE_DAY: f.dateFormat = @"EEEE, d MMMM"; break;
            case DATE_TIME: [f setLocalizedDateFormatFromTemplate:@"jmm"]; break;
            case DATE_LONG: f.dateStyle = NSDateFormatterMediumStyle; f.timeStyle = NSDateFormatterShortStyle; break;
            case DATE_WEEKDAY: f.dateFormat = @"EEE"; break;
            default:
                f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
                f.dateFormat = style == DATE_ID ? @"yyyy-MM-dd_HHmmss" : @"yyyy-MM-dd HH:mm";
        }
    }
    f.timeZone = NSTimeZone.localTimeZone;
    return give([f stringFromDate:[NSDate dateWithTimeIntervalSince1970:unix_time]], out, cap);
}

// "12,345" as the user's region groups digits.
int64_t mw_number_text(uint64_t n, uint8_t *out, uint64_t cap) {
    return give([NSNumberFormatter localizedStringFromNumber:@(n) numberStyle:NSNumberFormatterDecimalStyle], out, cap);
}

// Whether `text` holds `query`, ignoring case the way the user's language does.
uint32_t mw_text_has(const uint8_t *text, uint64_t n, const uint8_t *query, uint64_t m) {
    @autoreleasepool { return [text_of(text, n) localizedCaseInsensitiveContainsString:text_of(query, m)]; }
}

// Bytes free for something the user asked for, or -1 when macOS does not say.
int64_t mw_free_space(const uint8_t *path, uint64_t n) {
    NSNumber *free = [[NSURL fileURLWithPath:text_of(path, n)] resourceValuesForKeys:@[NSURLVolumeAvailableCapacityForImportantUsageKey] error:nil][NSURLVolumeAvailableCapacityForImportantUsageKey];
    return free ? free.longLongValue : -1;
}

// Returns 0 when the file or folder is in the Trash.
int32_t mw_trash(const uint8_t *path, uint64_t n) {
    return [NSFileManager.defaultManager trashItemAtURL:[NSURL fileURLWithPath:text_of(path, n)] resultingItemURL:nil error:nil] ? 0 : 1;
}

void mw_reveal(const uint8_t *path, uint64_t n) { [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:text_of(path, n)]]]; }
void mw_open_folder(const uint8_t *path, uint64_t n) { [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:text_of(path, n) isDirectory:YES]]; }

// ---- The command line tool ------------------------------------------------------------------

static NSString *tool(void) {
    NSString *path = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents/Helpers/macwispr"];
    return [NSFileManager.defaultManager isExecutableFileAtPath:path] ? path : nil;
}
static NSString *tool_link(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@".local/bin/macwispr"]; }

// The path of the command in this app; 0 when this build has none.
int64_t mw_tool_path(uint8_t *out, uint64_t cap) { return give(tool() ?: @"", out, cap); }

uint32_t mw_tool_linked(void) {
    NSString *to = [NSFileManager.defaultManager destinationOfSymbolicLinkAtPath:tool_link() error:nil];
    return to && [to isEqual:tool()];
}

// Links the command into ~/.local/bin and answers with what happened. Only an older link is replaced, never a file.
int64_t mw_tool_link(uint8_t *out, uint64_t cap) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *from = tool(), *to = tool_link();
    if (!from) return give(@"The macwispr tool is missing from this build.", out, cap);
    NSError *error = nil;
    [fm createDirectoryAtPath:to.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    if ([fm destinationOfSymbolicLinkAtPath:to error:nil]) [fm removeItemAtPath:to error:nil];
    if (![fm createSymbolicLinkAtPath:to withDestinationPath:from error:&error]) return give(error.localizedDescription, out, cap);
    return give([@"Linked " stringByAppendingString:to], out, cap);
}

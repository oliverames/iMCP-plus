#import "NotesPrivateRules.h"
#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/message.h>

static NSDictionary *changed(NSString *selector) {
    return @{
        @"code" : @"notes_private_changed",
        @"message" : [NSString stringWithFormat:@"NotesShared no longer provides -%@, so iMCP cannot tell whether the note has downloaded. Nothing was changed.", selector],
    };
}

@implementation IMCPNotesRules

+ (NSArray<NSDictionary *> *)checklistItemsFromBlocks:(NSArray<NSDictionary *> *)blocks {
    NSMutableArray *items = [NSMutableArray array];
    for (NSDictionary *block in blocks) {
        if (![block[@"style"] isEqualToString:@"checklist"]) continue;
        [items addObject:@{
            @"index" : @(items.count),
            @"paragraph" : block[@"index"],
            @"text" : block[@"text"],
            @"done" : block[@"done"] ?: @NO,
            @"id" : block[@"checklistItemId"] ?: [NSNull null],
        }];
    }
    return items;
}

+ (NSArray<NSDictionary *> *)checklistItems:(NSArray<NSDictionary *> *)items matching:(NSString *)match {
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSString *needle = [match stringByTrimmingCharactersInSet:space].lowercaseString;
    if (!needle.length) return @[];
    NSMutableArray *exact = [NSMutableArray array], *containing = [NSMutableArray array];
    for (NSDictionary *item in items) {
        NSString *text = [item[@"text"] stringByReplacingOccurrencesOfString:@"\uFFFC" withString:@""];
        text = [text stringByTrimmingCharactersInSet:space].lowercaseString;
        if ([text isEqualToString:needle]) [exact addObject:item];
        else if ([text rangeOfString:needle].location != NSNotFound) [containing addObject:item];
    }
    return exact.count ? exact : containing;
}

+ (NSString *)revisionOfText:(NSString *)text modified:(NSDate *)modified blocks:(NSArray<NSDictionary *> *)blocks {
    return [self revisionOfText:text modified:modified blocks:blocks state:nil];
}

+ (NSString *)revisionOfText:(NSString *)text
                    modified:(NSDate *)modified
                      blocks:(NSArray<NSDictionary *> *)blocks
                       state:(NSDictionary<NSString *, NSNumber *> *)noteState {
    NSMutableDictionary *state = [@{
        @"text" : text ?: @"",
        @"modified" : [NSString stringWithFormat:@"%.6f", modified.timeIntervalSinceReferenceDate],
        @"blocks" : blocks ?: @[],
    } mutableCopy];
    if (noteState) state[@"note"] = noteState;
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:state options:NSJSONWritingSortedKeys error:&error];
    if (!data) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:2 * CC_SHA256_DIGEST_LENGTH];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

+ (NSDictionary<NSString *, NSString *> *)bodyProblemForNote:(id)note {
    for (NSString *name in @[ @"needsInitialFetchFromCloud", @"noteData" ]) {
        if (![note respondsToSelector:NSSelectorFromString(name)]) return changed(name);
    }
    BOOL placeholder = [[note valueForKey:@"needsInitialFetchFromCloud"] boolValue];
    id noteData = [note valueForKey:@"noteData"];
    if (noteData && ![noteData respondsToSelector:NSSelectorFromString(@"data")]) return changed(@"data");
    id data = [noteData valueForKey:@"data"];
    if (!placeholder && [data isKindOfClass:[NSData class]] && [(NSData *)data length] > 0) return nil;
    return @{
        @"code" : @"note_not_downloaded",
        @"message" : @"This Mac does not have the note's text yet, so saving it could replace what the note holds. Open the note in Notes, let it finish syncing, and try again. Nothing was changed.",
    };
}

+ (NSArray<NSDictionary *> *)noteLinkRangesInText:(NSAttributedString *)text range:(NSRange)range targets:(NSArray<NSString *> *)targets {
    NSMutableArray *found = [NSMutableArray array];
    static const NSUInteger uuidLength = 36;
    [text enumerateAttribute:NSLinkAttributeName inRange:range options:0 usingBlock:^(id value, NSRange run, BOOL *stop) {
        NSString *address = [value isKindOfClass:[NSURL class]] ? [value absoluteString] : value;
        if (![address isKindOfClass:[NSString class]]) return;
        // Two links to one note, side by side, share a run.
        if (run.length == 0 || run.length % uuidLength != 0) return;
        for (NSUInteger at = run.location; at < NSMaxRange(run); at += uuidLength) {
            NSString *name = [[text.string substringWithRange:NSMakeRange(at, uuidLength)] uppercaseString];
            if (![targets containsObject:name] || ![address.uppercaseString hasSuffix:name]) return;
            [found addObject:@{ @"location" : @(at), @"length" : @(uuidLength), @"target" : name }];
        }
    }];
    return found;
}

/// Portions ported from viticci/notesctl (MIT), Copyright (c) 2026 Federico Viticci: claimSharedNoteWriter in
/// notesctl-private.m. See THIRD-PARTY-NOTICES.md.
+ (BOOL)recordSharedWriterOfNote:(id)note {
    SEL shared = NSSelectorFromString(@"isSharedViaICloud"), addUser = NSSelectorFromString(@"addUserID:forReplicaID:");
    SEL setVersion = NSSelectorFromString(@"setNotesVersion:forReplicaID:"), current = NSSelectorFromString(@"currentNotesVersion");
    if (![note respondsToSelector:shared] || !((BOOL (*)(id, SEL))objc_msgSend)(note, shared)) return NO;
    if (![note respondsToSelector:addUser] || ![note respondsToSelector:setVersion] || ![[note class] respondsToSelector:current]) return NO;
    id user = nil, writer = nil;
    NSDictionary *writers = nil;
    @try {
        user = [note valueForKeyPath:@"cloudAccount.userRecordName"];
        writer = [note valueForKeyPath:@"mergeableString.replicaUUID"];
        writers = [note valueForKey:@"replicaIDToUserID"];
    } @catch (NSException *e) { return NO; }
    if (![user isKindOfClass:[NSString class]] || ![user length] || ![writer isKindOfClass:[NSUUID class]]) return NO;
    if ([writers isKindOfClass:[NSDictionary class]] && (writers.count >= 500 || writers[writer] || writers[[writer UUIDString]])) return NO;
    long long version = ((long long (*)(id, SEL))objc_msgSend)([note class], current);
    ((BOOL (*)(id, SEL, id, id))objc_msgSend)(note, addUser, user, writer);
    ((void (*)(id, SEL, id, id))objc_msgSend)(note, setVersion, @(version), writer);
    return YES;
}

+ (NSArray<NSDictionary *> *)linkRangesInText:(NSString *)text {
    static NSDataDetector *detector;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ detector = [NSDataDetector dataDetectorWithTypes:NSTextCheckingTypeLink error:nil]; });
    if (!detector || text.length == 0) return @[];
    NSMutableArray *found = [NSMutableArray array];
    for (NSTextCheckingResult *r in [detector matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
        NSURL *url = r.URL;
        NSString *scheme = url.scheme.lowercaseString;
        if (!url || !scheme) continue;
        BOOL mail = [scheme isEqualToString:@"mailto"];
        NSString *matched = [[text substringWithRange:r.range] lowercaseString];
        BOOL web = ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"])
            && ([matched hasPrefix:@"http://"] || [matched hasPrefix:@"https://"] || [matched hasPrefix:@"www."]);
        if (!mail && !web) continue;
        // An address typed without a scheme opens over HTTPS, whichever scheme this macOS version's detector guesses.
        NSString *address = url.absoluteString;
        if ([scheme isEqualToString:@"http"] && [matched hasPrefix:@"www."] && [address.lowercaseString hasPrefix:@"http://"]) {
            address = [@"https://" stringByAppendingString:[address substringFromIndex:7]];
        }
        [found addObject:@{ @"location" : @(r.range.location), @"length" : @(r.range.length), @"url" : address }];
    }
    return found;
}

+ (NSAttributedString *)linkedAttributedString:(NSAttributedString *)text inRange:(NSRange)range added:(NSUInteger *)added {
    if (added) *added = 0;
    if (NSMaxRange(range) > text.length || range.length == 0) return text;
    NSArray *found = [self linkRangesInText:[text.string substringWithRange:range]];
    if (found.count == 0) return text;
    NSMutableAttributedString *out = [text mutableCopy];
    NSUInteger count = 0;
    for (NSDictionary *f in found) {
        NSRange r = NSMakeRange(range.location + [f[@"location"] unsignedIntegerValue], [f[@"length"] unsignedIntegerValue]);
        NSURL *url = [NSURL URLWithString:f[@"url"]];
        // An existing link, or an attachment (U+FFFC), is left alone.
        __block BOOL taken = url == nil;
        [text enumerateAttribute:NSLinkAttributeName inRange:r options:0 usingBlock:^(id v, NSRange rr, BOOL *stop) { if (v) { taken = YES; *stop = YES; } }];
        [text enumerateAttribute:NSAttachmentAttributeName inRange:r options:0 usingBlock:^(id v, NSRange rr, BOOL *stop) { if (v) { taken = YES; *stop = YES; } }];
        if (taken) continue;
        [out addAttribute:NSLinkAttributeName value:url range:r];
        count++;
    }
    if (added) *added = count;
    return count ? out : text;
}

@end

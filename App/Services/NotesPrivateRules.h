#import <Foundation/Foundation.h>

/// The rules `NotesSharedBridge.m` applies to what it reads from NotesShared.
/// They live apart from the bridge so that the tests can run them on plain objects,
/// without the private framework or a Notes database.
@interface IMCPNotesRules : NSObject

/// A note's checklist items, from its paragraph blocks. `index` is the item's number among the
/// checklist items, counted from 0, which is what `notes_checklist set` takes. `paragraph` is the
/// index of its block.
+ (NSArray<NSDictionary *> *)checklistItemsFromBlocks:(NSArray<NSDictionary *> *)blocks;

/// The checklist items that `match` names: those whose whole text it is, ignoring case, or, when there are none,
/// those that contain it. Ends are trimmed and attachment glyphs dropped. More than one is ambiguous.
/// The Swift side applies the same rule in a preview (`workspaceResolveChecklistMatch`).
+ (NSArray<NSDictionary *> *)checklistItems:(NSArray<NSDictionary *> *)items matching:(NSString *)match;

/// A digest of a note's saved state: when it was last changed, its text, and every paragraph's
/// block, which holds its style and checklist state. A guarded write compares it just before
/// editing.
+ (NSString *)revisionOfText:(NSString *)text modified:(NSDate *)modified blocks:(NSArray<NSDictionary *> *)blocks;

/// The same digest with the note's own state in it (whether it is shared, locked, or a Quick Note), which can change
/// without a new modification date.
+ (NSString *)revisionOfText:(NSString *)text
                    modified:(NSDate *)modified
                      blocks:(NSArray<NSDictionary *> *)blocks
                       state:(NSDictionary<NSString *, NSNumber *> *)state;

/// Why a note must not be saved because its text may not be on this Mac,
/// as a `code` and a `message`, or nil when the text is there.
+ (NSDictionary<NSString *, NSString *> *)bodyProblemForNote:(id)note;

/// The web and mail addresses in `text` that become links: each as `location` and `length` (UTF-16 units)
/// and `url`. `NSDataDetector` finds them. One is kept when it starts with http://, https://, mailto: or www.,
/// or is a bare mail address, so that a bare domain or a file name such as readme.md stays text.
/// The Swift side applies the same rule to the HTML that scripting takes (`NotesLinks.accepts`).
+ (NSArray<NSDictionary *> *)linkRangesInText:(NSString *)text;

/// `text` with Notes' link attribute (`NSLinkAttributeName`, an `NSURL`, the key Notes stores in a run's link field)
/// on each address inside `range` that has no link yet. Nothing else about the text changes.
/// `added`, when given, receives how many links were added.
+ (NSAttributedString *)linkedAttributedString:(NSAttributedString *)text inRange:(NSRange)range added:(NSUInteger *)added;

/// The spots in `text`, within `range`, where a compose block's noteLink run stands: a link whose text is the UUID of one
/// of `targets` and whose address names the same note. Each as `location`, `length` and `target` (the uppercased UUID).
+ (NSArray<NSDictionary *> *)noteLinkRangesInText:(NSAttributedString *)text range:(NSRange)range targets:(NSArray<NSString *> *)targets;

/// Records on a shared note which iCloud user the writer of its text belongs to, so that Notes names the author of what
/// iMCP adds. Notes records only its own writers. Does nothing for a note that is not shared, for a writer already
/// recorded, or once the note holds 500 writers, since Notes never removes one. Returns whether it recorded the writer.
+ (BOOL)recordSharedWriterOfNote:(id)note;

@end

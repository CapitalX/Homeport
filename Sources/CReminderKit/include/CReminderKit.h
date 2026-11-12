#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Reminders structure EventKit does not expose (list groups, sections, tags,
// subtasks), written through Apple's private ReminderKit framework, the same
// store Reminders.app saves through, so every change syncs over iCloud.
//
// Every function returns nil on success or a human-readable error. Nothing
// here crashes on a missing class or selector: each is checked first, so a
// macOS update that renames one turns into an error, not a dead bridge.
// Identifiers are the uppercase UUIDs EventKit already uses (a reminder's
// calendarItemIdentifier, a list's calendarIdentifier) or, for groups and
// sections, the identifiers the Reminders database reports.

/// nil when ReminderKit and every selector used below are present.
NSString *_Nullable HPRKProbe(void);

NSString *_Nullable HPRKCreateGroup(NSString *name, NSString *_Nullable *_Nonnull outId);
/// Move a list into a group, or out of any group when `groupId` is nil.
NSString *_Nullable HPRKSetListGroup(NSString *listId, NSString *_Nullable groupId);
/// Rename a list or a group (groups are invisible to EventKit).
NSString *_Nullable HPRKRenameList(NSString *listId, NSString *name);
/// Delete a group. The caller checks it is empty first.
NSString *_Nullable HPRKDeleteGroup(NSString *groupId);

NSString *_Nullable HPRKCreateSection(NSString *listId, NSString *name,
                                      NSArray<NSString *> *existingSectionIds,
                                      NSString *_Nullable *_Nonnull outId);
NSString *_Nullable HPRKRenameSection(NSString *sectionId, NSString *name);
/// Delete a section. Its reminders stay in the list, outside any section.
NSString *_Nullable HPRKDeleteSection(NSString *sectionId);
/// Put a reminder in `sectionId`, or take it out of `currentSectionId` when
/// `sectionId` is nil.
NSString *_Nullable HPRKSetSection(NSString *reminderId, NSString *_Nullable sectionId,
                                   NSString *_Nullable currentSectionId);

/// Add `tags`, or replace every tag with them when `replace` is YES.
NSString *_Nullable HPRKSetTags(NSString *reminderId, NSArray<NSString *> *tags, BOOL replace);
/// Make a reminder a subtask of `parentId` (same list), or top-level when nil.
NSString *_Nullable HPRKSetParent(NSString *reminderId, NSString *_Nullable parentId);

NS_ASSUME_NONNULL_END

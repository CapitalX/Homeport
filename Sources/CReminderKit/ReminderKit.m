#import "CReminderKit.h"
#import <dlfcn.h>

// Call sequences follow RemCTL's ReminderKit helper (MIT, see THIRD_PARTY_NOTICES.md).
// Classes come from NSClassFromString so nothing links against the private framework.

@interface NSObject (HPRKReminderKit)
+ (id)objectIDWithURL:(NSURL *)url;
- (NSUUID *)uuid;
- (instancetype)initWithStore:(id)store;
- (id)fetchReminderWithObjectID:(id)objectID error:(NSError **)error;
- (id)fetchListWithObjectID:(id)objectID error:(NSError **)error;
- (id)fetchListSectionWithObjectID:(id)objectID error:(NSError **)error;
- (id)fetchPrimaryActiveCloudKitAccountWithError:(NSError **)error;
- (id)fetchDefaultAccountWithError:(NSError **)error;
- (id)updateAccount:(id)account;
- (id)updateList:(id)list;
- (id)updateReminder:(id)reminder;
- (id)updateListSection:(id)section;
- (id)groupContext;
- (id)addGroupWithName:(NSString *)name toAccountGroupContextChangeItem:(id)context;
- (id)addListSectionWithDisplayName:(NSString *)name toListSectionContextChangeItem:(id)context;
- (BOOL)saveSynchronouslyWithError:(NSError **)error;
- (id)remObjectID;
- (id)account;
- (id)list;
- (BOOL)isSubtask;
- (void)setName:(NSString *)name;
- (void)setDisplayName:(NSString *)name;
- (void)setParentOwnerID:(id)objectID;
- (void)setParentSubContainerID:(id)objectID;
- (void)removeFromParentWithAccountChangeItem:(id)accountChangeItem;
- (void)removeFromList;
- (void)removeFromParentReminder;
- (id)sectionsContextChangeItem;
- (void)setUnsavedSectionIDsOrdering:(NSArray *)ordering;
- (void)setShouldUpdateSectionsOrdering:(BOOL)update;
- (void)setUnsavedMembershipsOfRemindersInSections:(id)memberships;
- (instancetype)initWithMemberIdentifier:(NSUUID *)member groupIdentifier:(NSUUID *)group
                              isObsolete:(BOOL)obsolete modifiedOn:(NSDate *)date;
- (instancetype)initWithMemberships:(NSArray *)memberships;
- (id)hashtagContext;
- (id)addHashtagWithType:(NSInteger)type name:(NSString *)name;
- (void)removeAllHashtags;
- (id)subtaskContext;
- (void)addReminderChangeItem:(id)changeItem;
@end

static NSString *const kFramework = @"/System/Library/PrivateFrameworks/ReminderKit.framework/ReminderKit";

static Class cls(NSString *name) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dlopen(kFramework.fileSystemRepresentation, RTLD_NOW); });
    return NSClassFromString(name);
}

static id objectID(NSString *entity, NSString *identifier) {
    NSString *s = [NSString stringWithFormat:@"x-apple-reminderkit://%@/%@", entity, identifier];
    NSURL *url = [NSURL URLWithString:s];
    return url ? [cls(@"REMObjectID") objectIDWithURL:url] : nil;
}

static NSString *uuidString(id objectIdentifier) {
    return [objectIdentifier respondsToSelector:@selector(uuid)] ? [[objectIdentifier uuid] UUIDString] : nil;
}

static NSString *errorText(NSError *error, NSString *fallback) {
    return error.localizedDescription ?: fallback;
}

/// Runs `body` with a fresh store and save request; turns exceptions into errors.
static NSString *withSave(NSString *(^body)(id store, id save)) {
    @try {
        Class storeClass = cls(@"REMStore"), saveClass = cls(@"REMSaveRequest");
        if (!storeClass || !saveClass) return @"ReminderKit is not available on this macOS version.";
        id store = [storeClass new];
        id save = [[saveClass alloc] initWithStore:store];
        if (!store || !save) return @"Could not open the Reminders store.";
        return body(store, save);
    } @catch (NSException *exception) {
        return [NSString stringWithFormat:@"ReminderKit refused the change: %@", exception.reason ?: exception.name];
    }
}

static NSString *commit(id save, NSString *what) {
    NSError *error = nil;
    return [save saveSynchronouslyWithError:&error] ? nil : errorText(error, [what stringByAppendingString:@" failed"]);
}

static id fetchAccount(id store, NSError **error) {
    id account = [store respondsToSelector:@selector(fetchPrimaryActiveCloudKitAccountWithError:)]
        ? [store fetchPrimaryActiveCloudKitAccountWithError:error] : nil;
    if (!account && [store respondsToSelector:@selector(fetchDefaultAccountWithError:)]) {
        account = [store fetchDefaultAccountWithError:error];
    }
    return account;
}

#define REQUIRE(target, sel, what) \
    if (![(target) respondsToSelector:@selector(sel)]) return @"ReminderKit on this macOS cannot " what "."

NSString *HPRKProbe(void) {
    struct { const char *cls; SEL sel; } needed[] = {
        {"REMObjectID", @selector(uuid)},
        {"REMStore", @selector(fetchReminderWithObjectID:error:)},
        {"REMStore", @selector(fetchListWithObjectID:error:)},
        {"REMStore", @selector(fetchListSectionWithObjectID:error:)},
        {"REMSaveRequest", @selector(initWithStore:)},
        {"REMSaveRequest", @selector(addGroupWithName:toAccountGroupContextChangeItem:)},
        {"REMSaveRequest", @selector(addListSectionWithDisplayName:toListSectionContextChangeItem:)},
        {"REMSaveRequest", @selector(saveSynchronouslyWithError:)},
        {"REMListChangeItem", @selector(setParentSubContainerID:)},
        {"REMListChangeItem", @selector(sectionsContextChangeItem)},
        {"REMReminderChangeItem", @selector(hashtagContext)},
        {"REMReminderChangeItem", @selector(subtaskContext)},
        {"REMMembership", @selector(initWithMemberIdentifier:groupIdentifier:isObsolete:modifiedOn:)},
        {"REMMemberships", @selector(initWithMemberships:)},
    };
    for (size_t i = 0; i < sizeof(needed) / sizeof(needed[0]); i++) {
        Class c = cls(@(needed[i].cls));
        if (!c) return [NSString stringWithFormat:@"missing class %s", needed[i].cls];
        if (![c instancesRespondToSelector:needed[i].sel]) {
            return [NSString stringWithFormat:@"missing %s.%@", needed[i].cls, NSStringFromSelector(needed[i].sel)];
        }
    }
    if (![cls(@"REMObjectID") respondsToSelector:@selector(objectIDWithURL:)]) return @"missing REMObjectID.objectIDWithURL:";
    return nil;
}

// MARK: groups and lists

NSString *HPRKCreateGroup(NSString *name, NSString **outId) {
    __block NSString *created = nil;
    NSString *failed = withSave(^NSString *(id store, id save) {
        NSError *error = nil;
        id account = fetchAccount(store, &error);
        if (!account) return errorText(error, @"No iCloud Reminders account found.");
        id accountChange = [save updateAccount:account];
        REQUIRE(accountChange, groupContext, "create list groups");
        id change = [save addGroupWithName:name toAccountGroupContextChangeItem:[accountChange groupContext]];
        if (!change) return @"Could not create the group.";
        if ([change respondsToSelector:@selector(setParentOwnerID:)]) [change setParentOwnerID:[account remObjectID]];
        NSString *failed = commit(save, @"Saving the group");
        if (!failed) created = uuidString([change remObjectID]);
        return failed;
    });
    *outId = created;
    return failed;
}

static NSString *withList(NSString *listId, NSString *(^body)(id store, id save, id list)) {
    return withSave(^NSString *(id store, id save) {
        NSError *error = nil;
        id list = [store fetchListWithObjectID:objectID(@"REMCDList", listId) error:&error];
        return list ? body(store, save, list) : errorText(error, @"List not found in ReminderKit.");
    });
}

NSString *HPRKSetListGroup(NSString *listId, NSString *groupId) {
    return withList(listId, ^NSString *(id store, id save, id list) {
        id groupObjectID = nil;
        if (groupId) {
            NSError *error = nil;
            groupObjectID = objectID(@"REMCDList", groupId);
            if (![store fetchListWithObjectID:groupObjectID error:&error]) return errorText(error, @"Group not found.");
        }
        id change = [save updateList:list];
        REQUIRE(change, setParentSubContainerID:, "move lists between groups");
        id account = [list respondsToSelector:@selector(account)] ? [list account] : nil;
        if (account && [change respondsToSelector:@selector(setParentOwnerID:)]) {
            [change setParentOwnerID:[account remObjectID]];
        }
        [change setParentSubContainerID:groupObjectID];
        return commit(save, @"Moving the list");
    });
}

NSString *HPRKRenameList(NSString *listId, NSString *name) {
    return withList(listId, ^NSString *(id store, id save, id list) {
        id change = [save updateList:list];
        REQUIRE(change, setName:, "rename lists");
        [change setName:name];
        return commit(save, @"Renaming");
    });
}

NSString *HPRKDeleteGroup(NSString *groupId) {
    return withList(groupId, ^NSString *(id store, id save, id group) {
        NSError *error = nil;
        id account = [group respondsToSelector:@selector(account)] ? [group account] : fetchAccount(store, &error);
        if (!account) return errorText(error, @"No iCloud Reminders account found.");
        id accountChange = [save updateAccount:account];
        id change = [save updateList:group];
        REQUIRE(change, removeFromParentWithAccountChangeItem:, "delete groups");
        [change removeFromParentWithAccountChangeItem:accountChange];
        return commit(save, @"Deleting the group");
    });
}

// MARK: sections

NSString *HPRKCreateSection(NSString *listId, NSString *name, NSArray<NSString *> *existing, NSString **outId) {
    __block NSString *created = nil;
    NSString *failed = withList(listId, ^NSString *(id store, id save, id list) {
        id listChange = [save updateList:list];
        REQUIRE(listChange, sectionsContextChangeItem, "create sections");
        id context = [listChange sectionsContextChangeItem];
        id change = [save addListSectionWithDisplayName:name toListSectionContextChangeItem:context];
        id newID = [change remObjectID];
        if (!newID) return @"Could not create the section.";
        // Without an explicit ordering the new section can land anywhere; keep it last.
        NSMutableArray *ordering = [NSMutableArray array];
        for (NSString *s in existing) {
            id oid = objectID(@"REMCDListSection", s);
            if (oid) [ordering addObject:oid];
        }
        [ordering addObject:newID];
        if ([context respondsToSelector:@selector(setUnsavedSectionIDsOrdering:)]) {
            [context setUnsavedSectionIDsOrdering:ordering];
            [context setShouldUpdateSectionsOrdering:YES];
        }
        NSString *failed = commit(save, @"Saving the section");
        if (!failed) created = uuidString(newID);
        return failed;
    });
    *outId = created;
    return failed;
}

static NSString *withSection(NSString *sectionId, NSString *(^body)(id save, id change)) {
    return withSave(^NSString *(id store, id save) {
        NSError *error = nil;
        id section = [store fetchListSectionWithObjectID:objectID(@"REMCDListSection", sectionId) error:&error];
        if (!section) return errorText(error, @"Section not found.");
        id change = [save updateListSection:section];
        return change ? body(save, change) : @"Could not edit the section.";
    });
}

NSString *HPRKRenameSection(NSString *sectionId, NSString *name) {
    return withSection(sectionId, ^NSString *(id save, id change) {
        REQUIRE(change, setDisplayName:, "rename sections");
        [change setDisplayName:name];
        return commit(save, @"Renaming the section");
    });
}

NSString *HPRKDeleteSection(NSString *sectionId) {
    return withSection(sectionId, ^NSString *(id save, id change) {
        REQUIRE(change, removeFromList, "delete sections");
        [change removeFromList];
        return commit(save, @"Deleting the section");
    });
}

// MARK: reminders

static NSString *withReminder(NSString *reminderId, NSString *(^body)(id store, id save, id reminder)) {
    return withSave(^NSString *(id store, id save) {
        NSError *error = nil;
        id reminder = [store fetchReminderWithObjectID:objectID(@"REMCDReminder", reminderId) error:&error];
        return reminder ? body(store, save, reminder) : errorText(error, @"Reminder not found in ReminderKit.");
    });
}

NSString *HPRKSetSection(NSString *reminderId, NSString *sectionId, NSString *currentSectionId) {
    NSString *target = sectionId ?: currentSectionId;
    if (!target) return nil;  // asked to leave a section it is not in
    return withReminder(reminderId, ^NSString *(id store, id save, id reminder) {
        NSError *error = nil;
        id sectionObjectID = objectID(@"REMCDListSection", target);
        if (sectionId && ![store fetchListSectionWithObjectID:sectionObjectID error:&error]) {
            return errorText(error, @"Section not found.");
        }
        id listChange = [save updateList:[reminder list]];
        id context = [listChange respondsToSelector:@selector(sectionsContextChangeItem)]
            ? [listChange sectionsContextChangeItem] : nil;
        REQUIRE(context, setUnsavedMembershipsOfRemindersInSections:, "move reminders between sections");
        // An obsolete membership is how ReminderKit records "no longer in that section".
        id membership = [[cls(@"REMMembership") alloc] initWithMemberIdentifier:[[reminder remObjectID] uuid]
                                                               groupIdentifier:[sectionObjectID uuid]
                                                                    isObsolete:(sectionId == nil)
                                                                    modifiedOn:[NSDate date]];
        [context setUnsavedMembershipsOfRemindersInSections:[[cls(@"REMMemberships") alloc] initWithMemberships:@[membership]]];
        return commit(save, @"Saving the section");
    });
}

NSString *HPRKSetTags(NSString *reminderId, NSArray<NSString *> *tags, BOOL replace) {
    return withReminder(reminderId, ^NSString *(id store, id save, id reminder) {
        id change = [save updateReminder:reminder];
        id context = [change respondsToSelector:@selector(hashtagContext)] ? [change hashtagContext] : nil;
        REQUIRE(context, addHashtagWithType:name:, "tag reminders");
        if (replace) {
            REQUIRE(context, removeAllHashtags, "replace tags");
            [context removeAllHashtags];
        }
        for (NSString *tag in tags) [context addHashtagWithType:1 name:tag];
        return commit(save, @"Saving tags");
    });
}

NSString *HPRKSetParent(NSString *reminderId, NSString *parentId) {
    return withReminder(reminderId, ^NSString *(id store, id save, id reminder) {
        id moving = [save updateReminder:reminder];
        if (!moving) return @"Could not edit the reminder.";
        if (parentId) {
            NSError *error = nil;
            id parent = [store fetchReminderWithObjectID:objectID(@"REMCDReminder", parentId) error:&error];
            if (!parent) return errorText(error, @"Parent reminder not found.");
            if ([parent respondsToSelector:@selector(isSubtask)] && [parent isSubtask]) {
                return @"Subtasks are one level deep: the parent is itself a subtask.";
            }
            id context = [[save updateReminder:parent] subtaskContext];
            REQUIRE(context, addReminderChangeItem:, "nest subtasks");
            [context addReminderChangeItem:moving];
        } else {
            if (!([reminder respondsToSelector:@selector(isSubtask)] && [reminder isSubtask])) return nil;
            id listChange = [save updateList:[reminder list]];
            REQUIRE(moving, removeFromParentReminder, "un-nest subtasks");
            REQUIRE(listChange, addReminderChangeItem:, "un-nest subtasks");
            [moving removeFromParentReminder];
            [listChange addReminderChangeItem:moving];
        }
        return commit(save, @"Saving the subtask");
    });
}

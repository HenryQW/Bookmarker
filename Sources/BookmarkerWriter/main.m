#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <dlfcn.h>

extern int chrome_to_safari_commit(const char *, const char *, const char *, char *, size_t);

@protocol SafariGroup
- (int)load;
- (int)save;
@end

@interface NSObject (SafariBookmarks)
- (instancetype)initWithBookmarkFilePath:(NSString *)path;
- (instancetype)initFromDictionaryRepresentation:(NSDictionary *)dictionary withGroup:(id)group;
- (int)load;
- (int)save;
- (id)topBookmark;
- (NSArray *)folderAndLeafChildren;
- (id)bookmarkForUUID:(NSUUID *)uuid;
- (id)UUID;
- (void)insertChild:(id)child atIndex:(NSUInteger)index;
- (void)removeChild:(id)child;
- (instancetype)initWithUndoManager:(id)manager dataStore:(id)dataStore bookmarksController:(id)controller;
- (BOOL)moveBookmarks:(NSArray *)bookmarks to:(id)folder startingIndex:(NSUInteger)index;
- (void)setTitle:(NSString *)title changeWasInteractive:(BOOL)interactive;
- (void)setURLString:(NSString *)url changeWasInteractive:(BOOL)interactive;
@end

static void fail(NSString *message) { @throw [NSException exceptionWithName:@"WriterError" reason:message userInfo:nil]; }
static void require(BOOL condition, NSString *message) { if (!condition) fail(message); }
static NSString *uuid(id value) {
    require([value isKindOfClass:NSString.class], @"A UUID is missing or is not a string.");
    NSUUID *parsed = [[NSUUID alloc] initWithUUIDString:value];
    require(parsed != nil, @"A UUID is malformed.");
    return parsed.UUIDString;
}
static NSString *revision(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *result = [NSMutableString stringWithCapacity:64];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [result appendFormat:@"%02x", digest[i]];
    return result;
}
static NSMutableDictionary *plist(NSData *data) {
    NSError *error = nil;
    id result = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainersAndLeaves format:NULL error:&error];
    require([result isKindOfClass:NSMutableDictionary.class], [@"Cannot read Safari bookmarks: " stringByAppendingString:error.localizedDescription ?: @"invalid plist"]);
    return result;
}
static NSData *serialized(id object) {
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:object format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
    require(data != nil, [@"Cannot encode Safari bookmarks: " stringByAppendingString:error.localizedDescription ?: @"invalid plist"]);
    return data;
}
static BOOL samePlist(id a, id b) {
    if (!a || !b) return a == b;
    CFTypeID type = CFGetTypeID((__bridge CFTypeRef)a);
    if (type != CFGetTypeID((__bridge CFTypeRef)b)) return NO;
    if (type == CFDictionaryGetTypeID()) {
        if ([a count] != [b count]) return NO;
        for (id key in a) if (!samePlist(a[key], b[key])) return NO;
        return YES;
    }
    if (type == CFArrayGetTypeID()) {
        if ([a count] != [b count]) return NO;
        for (NSUInteger i = 0; i < [a count]; i++) if (!samePlist(a[i], b[i])) return NO;
        return YES;
    }
    if (type == CFNumberGetTypeID() && CFNumberIsFloatType((__bridge CFNumberRef)a) != CFNumberIsFloatType((__bridge CFNumberRef)b)) return NO;
    return [a isEqual:b];
}
static NSString *kind(NSDictionary *node) {
    NSString *type = node[@"WebBookmarkType"];
    if ([type isEqual:@"WebBookmarkTypeList"]) return @"folder";
    if ([type isEqual:@"WebBookmarkTypeLeaf"]) return @"bookmark";
    return nil;
}
static NSMutableArray *children(NSMutableDictionary *node) {
    id items = node[@"Children"];
    require(items == nil || [items isKindOfClass:NSMutableArray.class], @"A bookmark folder has invalid children.");
    if (!items) { items = [NSMutableArray array]; node[@"Children"] = items; }
    return items;
}
static void collect(NSMutableDictionary *node, NSMutableDictionary *nodes, NSMutableDictionary *parents) {
    require([node isKindOfClass:NSMutableDictionary.class], @"The bookmark tree contains an invalid node.");
    NSString *identifier = uuid(node[@"WebBookmarkUUID"]);
    require(!nodes[identifier], @"The bookmark tree contains duplicate UUIDs.");
    nodes[identifier] = node;
    id list = node[@"Children"];
    require(!list || [list isKindOfClass:NSArray.class], @"The bookmark tree contains invalid children.");
    for (id child in list) { collect(child, nodes, parents); parents[uuid(child[@"WebBookmarkUUID"])] = identifier; }
}
static NSMutableDictionary *favorites(NSMutableDictionary *root) {
    NSMutableArray *matches = [NSMutableArray array];
    for (NSMutableDictionary *node in children(root)) if ([node[@"Title"] isEqual:@"BookmarksBar"]) [matches addObject:node];
    require(matches.count == 1 && [kind(matches.firstObject) isEqual:@"folder"], @"Safari Favorites is missing or ambiguous.");
    require(!matches.firstObject[@"URLString"], @"Safari Favorites unexpectedly contains a URL.");
    return matches.firstObject;
}
static void snapshotItems(NSMutableDictionary *folder, NSMutableArray *items) {
    NSString *parent = uuid(folder[@"WebBookmarkUUID"]);
    NSArray *list = children(folder);
    for (NSUInteger i = 0; i < list.count; i++) {
        NSMutableDictionary *node = list[i]; NSString *k = kind(node);
        require(k != nil, @"Favorites contains an unsupported Safari item; move it out before syncing.");
        NSString *title = [k isEqual:@"folder"] ? node[@"Title"] : node[@"URIDictionary"][@"title"];
        NSString *url = node[@"URLString"];
        require([title isKindOfClass:NSString.class] && ([k isEqual:@"folder"] || [url isKindOfClass:NSString.class]), @"Favorites contains a malformed item.");
        if ([k isEqual:@"bookmark"]) require(!node[@"Children"], @"A bookmark unexpectedly contains children.");
        else require(!url, @"A folder unexpectedly contains a URL; move it out before syncing.");
        [items addObject:@{@"uuid":uuid(node[@"WebBookmarkUUID"]), @"parentUUID":parent, @"index":@(i), @"kind":k, @"title":title, @"url":url ?: NSNull.null}];
        if ([k isEqual:@"folder"]) snapshotItems(node, items);
    }
}
static BOOL inFolder(NSString *identifier, NSString *folder, NSDictionary *parents) {
    for (NSString *p = identifier; p; p = parents[p]) if ([p isEqual:folder]) return YES;
    return NO;
}
static BOOL allDescendantsOwned(NSDictionary *node, NSSet *owned) {
    for (NSDictionary *child in node[@"Children"] ?: @[]) {
        if (![owned containsObject:uuid(child[@"WebBookmarkUUID"])] || !allDescendantsOwned(child, owned)) return NO;
    }
    return YES;
}
static id jsonString(id value, NSString *name) {
    require([value isKindOfClass:NSString.class], [NSString stringWithFormat:@"%@ must be a string.", name]); return value;
}
static NSUInteger indexValue(id value, NSUInteger maximum) {
    require([value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() && [value doubleValue] == [value unsignedIntegerValue] && [value unsignedIntegerValue] <= maximum, @"Operation index is invalid.");
    return [value unsignedIntegerValue];
}
static void updateFields(NSMutableDictionary *node, NSString *title, id url) {
    NSString *k = kind(node);
    require(k != nil, @"Cannot change an unsupported item.");
    if ([k isEqual:@"folder"]) { require(url == NSNull.null, @"A folder URL must be null."); node[@"Title"] = title; }
    else {
        require([url isKindOfClass:NSString.class], @"A bookmark URL must be a string.");
        node[@"URLString"] = url;
        NSMutableDictionary *uri = node[@"URIDictionary"];
        require([uri isKindOfClass:NSMutableDictionary.class], @"A bookmark has invalid metadata.");
        uri[@"title"] = title;
    }
}
static void validateAndApply(NSDictionary *request, NSMutableDictionary *root, NSMutableDictionary *nodes, NSMutableDictionary *parents, NSMutableSet *changed) {
    NSString *folderID = uuid(request[@"folderUUID"]);
    id ownedValues = request[@"ownedUUIDs"], operations = request[@"operations"], create = request[@"createFolder"];
    require([ownedValues isKindOfClass:NSArray.class] && [operations isKindOfClass:NSArray.class] && create && CFGetTypeID((__bridge CFTypeRef)create) == CFBooleanGetTypeID(), @"Invalid apply request fields.");
    NSMutableSet *owned = [NSMutableSet set], *used = [NSMutableSet setWithArray:nodes.allKeys];
    for (id value in ownedValues) { NSString *identifier = uuid(value); require(![owned containsObject:identifier] && ![identifier isEqual:folderID], @"Owned UUIDs must be unique and exclude the destination folder."); [owned addObject:identifier]; }
    require(![create boolValue], @"Creating a destination folder is no longer supported.");
    NSMutableDictionary *folder = favorites(root);
    require([uuid(folder[@"WebBookmarkUUID"]) isEqual:folderID], @"The Safari Favorites root is missing or has changed identity.");
    NSMutableArray *snapshot = [NSMutableArray array]; snapshotItems(folder, snapshot);
    for (id raw in operations) {
        require([raw isKindOfClass:NSDictionary.class], @"An operation is not an object.");
        NSDictionary *op = raw; NSString *type = jsonString(op[@"type"], @"Operation type"), *identifier = uuid(op[@"uuid"]);
        require([owned containsObject:identifier], @"An operation targets an item that is not owned.");
        NSMutableDictionary *node = nodes[identifier];
        if ([type isEqual:@"create"]) {
            require(![used containsObject:identifier], @"A new item UUID already exists or was already used in this request.");
            [used addObject:identifier];
            NSString *parentID = uuid(op[@"parentUUID"]), *k = jsonString(op[@"kind"], @"Item kind"), *title = jsonString(op[@"title"], @"Item title");
            require(([parentID isEqual:folderID] || [owned containsObject:parentID]) && inFolder(parentID, folderID, parents) && [kind(nodes[parentID]) isEqual:@"folder"], @"The new item's parent is not an owned folder in Favorites.");
            require([k isEqual:@"folder"] || [k isEqual:@"bookmark"], @"Unsupported item kind.");
            node = [@{@"WebBookmarkUUID":identifier, @"WebBookmarkType":[k isEqual:@"folder"] ? @"WebBookmarkTypeList" : @"WebBookmarkTypeLeaf"} mutableCopy];
            if ([k isEqual:@"folder"]) node[@"Children"] = [NSMutableArray array]; else node[@"URIDictionary"] = [NSMutableDictionary dictionary];
            updateFields(node, title, op[@"url"]); NSMutableArray *list = children(nodes[parentID]); NSUInteger index = indexValue(op[@"index"], list.count);
            [list insertObject:node atIndex:index]; nodes[identifier] = node; parents[identifier] = parentID;
        } else {
            require(node && inFolder(identifier, folderID, parents) && ![identifier isEqual:folderID], @"An owned item is missing or outside Favorites.");
            if ([type isEqual:@"update"]) updateFields(node, jsonString(op[@"title"], @"Item title"), op[@"url"]);
            else if ([type isEqual:@"delete"]) {
                if ([kind(node) isEqual:@"folder"]) require(children(node).count == 0, @"Cannot delete a nonempty folder, including unmanaged items.");
                [children(nodes[parents[identifier]]) removeObjectIdenticalTo:node]; [nodes removeObjectForKey:identifier]; [parents removeObjectForKey:identifier];
            } else if ([type isEqual:@"move"]) {
                NSString *parentID = uuid(op[@"parentUUID"]);
                require(([parentID isEqual:folderID] || [owned containsObject:parentID]) && inFolder(parentID, folderID, parents) && [kind(nodes[parentID]) isEqual:@"folder"] && !inFolder(parentID, identifier, parents), @"Move destination is invalid or would create a cycle.");
                require([parents[identifier] isEqual:parentID] || allDescendantsOwned(node, owned), @"Cannot move a folder containing unmanaged items to another parent.");
                NSMutableArray *old = children(nodes[parents[identifier]]), *next = children(nodes[parentID]);
                [old removeObjectIdenticalTo:node]; NSUInteger index = indexValue(op[@"index"], next.count); [next insertObject:node atIndex:index]; parents[identifier] = parentID;
            } else fail(@"Unsupported operation type.");
        }
        [changed addObject:identifier];
    }
}
static id findNative(id node, NSString *identifier) {
    NSString *candidate = [[node UUID] description];
    if ([candidate.uppercaseString isEqual:identifier]) return node;
    if ([node respondsToSelector:@selector(folderAndLeafChildren)]) for (id child in [node folderAndLeafChildren]) { id found = findNative(child, identifier); if (found) return found; }
    return nil;
}
static id nativeNode(id root, NSString *identifier) {
    id result = findNative(root, identifier);
    require(result != nil, @"Safari framework could not find a validated bookmark.");
    return result;
}
static void nativeApply(id group, NSDictionary *request) {
    id top = [group topBookmark];
    for (NSDictionary *op in request[@"operations"]) {
        NSString *type = op[@"type"], *identifier = uuid(op[@"uuid"]);
        if ([type isEqual:@"create"]) {
            id parent = nativeNode(top, uuid(op[@"parentUUID"]));
            BOOL isFolder = [op[@"kind"] isEqual:@"folder"];
            NSDictionary *dictionary = isFolder ? @{@"WebBookmarkType":@"WebBookmarkTypeList", @"WebBookmarkUUID":identifier, @"Title":op[@"title"], @"Children":@[]} : @{@"WebBookmarkType":@"WebBookmarkTypeLeaf", @"WebBookmarkUUID":identifier, @"URLString":op[@"url"], @"URIDictionary":@{@"title":op[@"title"]}};
            id node = [[NSClassFromString(isFolder ? @"SafariWebBookmarkList" : @"WebBookmarkLeaf") alloc] initFromDictionaryRepresentation:dictionary withGroup:group];
            require(node != nil && [[[node UUID] description].uppercaseString isEqual:identifier], @"Safari cannot create an item with the requested identity.");
            [parent insertChild:node atIndex:[op[@"index"] unsignedIntegerValue]];
        } else {
            id node = nativeNode(top, identifier);
            if ([type isEqual:@"update"]) {
                [node setTitle:op[@"title"] changeWasInteractive:YES];
                if (op[@"url"] != NSNull.null) [node setURLString:op[@"url"] changeWasInteractive:YES];
            } else {
                id parent = [node valueForKey:@"parent"];
                require(parent != nil, @"Safari framework lost the item's parent.");
                if ([type isEqual:@"delete"]) [parent removeChild:node];
                else {
                    id next = nativeNode(top, uuid(op[@"parentUUID"]));
                    id undo = [[NSClassFromString(@"BookmarksUndoController") alloc] initWithUndoManager:[[NSUndoManager alloc] init] dataStore:group bookmarksController:nil];
                    NSUInteger index = [op[@"index"] unsignedIntegerValue];
                    if (parent == next && [[parent folderAndLeafChildren] indexOfObjectIdenticalTo:node] < index) index++;
                    require(undo && [undo moveBookmarks:@[node] to:next startingIndex:index], @"Safari cannot move this bookmark.");
                }
            }
        }
    }
}
static void restoreSpecialIdentity(NSMutableDictionary *original, NSMutableDictionary *staged) {
    staged[@"WebBookmarkUUID"] = original[@"WebBookmarkUUID"];
    NSMutableDictionary *oldSync = original[@"Sync"], *newSync = staged[@"Sync"];
    require([oldSync isKindOfClass:NSDictionary.class] && [newSync isKindOfClass:NSMutableDictionary.class], @"Safari sync metadata is missing.");
    if (oldSync[@"CloudKitDeviceIdentifier"]) newSync[@"CloudKitDeviceIdentifier"] = oldSync[@"CloudKitDeviceIdentifier"];
    else [newSync removeObjectForKey:@"CloudKitDeviceIdentifier"];
    NSArray *oldChildren = original[@"Children"], *newChildren = staged[@"Children"];
    for (NSDictionary *old in oldChildren) if ([old[@"WebBookmarkType"] isEqual:@"WebBookmarkTypeProxy"]) {
        NSMutableArray *matches = [NSMutableArray array];
        for (NSMutableDictionary *node in newChildren) if ([node[@"WebBookmarkType"] isEqual:@"WebBookmarkTypeProxy"] && [node[@"WebBookmarkIdentifier"] isEqual:old[@"WebBookmarkIdentifier"]]) [matches addObject:node];
        require(matches.count == 1, @"Safari changed a system proxy unexpectedly.");
        matches.firstObject[@"WebBookmarkUUID"] = old[@"WebBookmarkUUID"];
    }
}
static void verifyStage(NSMutableDictionary *original, NSMutableDictionary *expected, NSMutableDictionary *staged, NSSet *changed, NSSet *originalIDs, NSDictionary *request) {
    restoreSpecialIdentity(original, staged);
    NSMutableDictionary *actualNodes = [NSMutableDictionary dictionary], *actualParents = [NSMutableDictionary dictionary];
    collect(staged, actualNodes, actualParents);
    NSMutableDictionary *expectedNodes = [NSMutableDictionary dictionary], *expectedParents = [NSMutableDictionary dictionary];
    collect(expected, expectedNodes, expectedParents);
    NSMutableDictionary *oldNodes = [NSMutableDictionary dictionary], *oldParents = [NSMutableDictionary dictionary]; collect(original, oldNodes, oldParents);
    for (NSString *identifier in expectedNodes) {
        NSMutableDictionary *want = expectedNodes[identifier], *got = actualNodes[identifier];
        if ([want[@"Children"] isKindOfClass:NSArray.class] && [want[@"Children"] count] == 0 && !got[@"Children"]) {
            if (oldNodes[identifier][@"Children"]) got[@"Children"] = [NSMutableArray array];
            else [want removeObjectForKey:@"Children"];
        }
    }
    // Framework-generated metadata on new nodes is accepted only after their requested fields and tree position match.
    for (NSString *identifier in expectedNodes) if (![originalIDs containsObject:identifier]) {
        NSMutableDictionary *want = expectedNodes[identifier], *got = actualNodes[identifier];
        require(got && [kind(got) isEqual:kind(want)], @"Safari generated an unexpected item.");
        if (got[@"ReadingListNonSync"]) {
            require([got[@"ReadingListNonSync"] isEqual:@{@"neverFetchMetadata":@NO}], @"Safari created an unsupported Reading List item.");
            want[@"ReadingListNonSync"] = got[@"ReadingListNonSync"];
        }
        NSMutableDictionary *a = [want mutableCopy], *b = [got mutableCopy];
        for (NSString *key in @[@"Children", @"Sync", @"dateAdded"]) { [a removeObjectForKey:key]; [b removeObjectForKey:key]; }
        require([a isEqual:b] && [expectedParents[identifier] isEqual:actualParents[identifier]], @"Safari did not produce the requested new item.");
        for (NSString *key in @[@"Sync", @"dateAdded"]) if (got[key]) want[key] = got[key];
    }
    NSDictionary *oldSync = original[@"Sync"]; NSMutableDictionary *expectedSync = expected[@"Sync"], *actualSync = staged[@"Sync"];
    NSArray *oldChanges = oldSync[@"Changes"] ?: @[], *newChanges = actualSync[@"Changes"] ?: @[];
    require([oldChanges isKindOfClass:NSArray.class] && [newChanges isKindOfClass:NSArray.class], @"Safari has an invalid iCloud change queue.");
    require(newChanges.count >= oldChanges.count && samePlist(oldChanges, [newChanges subarrayWithRange:NSMakeRange(0, oldChanges.count)]), @"Safari needs to finish syncing earlier changes before this batch can be saved. Open Safari, then use Sync Now after it finishes.");
    for (NSDictionary *pending in oldChanges) {
        require([pending isKindOfClass:NSDictionary.class], @"Safari has an unrecognized pending change. Open Safari to finish syncing.");
        NSString *pendingID = uuid(pending[@"BookmarkUUID"]);
        for (NSString *identifier in changed) {
            require(!inFolder(identifier, pendingID, expectedParents) && !inFolder(identifier, pendingID, oldParents) &&
                    !inFolder(pendingID, identifier, expectedParents) && !inFolder(pendingID, identifier, oldParents),
                    @"This batch overlaps a bookmark waiting for iCloud. Open Safari to sync it, then quit Safari and choose Sync Now.");
        }
    }
    NSArray *appended = [newChanges subarrayWithRange:NSMakeRange(oldChanges.count, newChanges.count - oldChanges.count)];
    require(changed.count == 0 || appended.count > 0, @"Safari did not record native bookmark changes.");
    NSMutableSet *deleted = [NSMutableSet set], *recorded = [NSMutableSet set], *recordedAdds = [NSMutableSet set], *recordedDeletes = [NSMutableSet set], *moves = [NSMutableSet set], *recordedMoves = [NSMutableSet set];
    for (NSDictionary *op in request[@"operations"]) {
        if ([op[@"type"] isEqual:@"delete"]) [deleted addObject:uuid(op[@"uuid"])];
        if ([op[@"type"] isEqual:@"move"]) [moves addObject:uuid(op[@"uuid"])];
    }
    for (NSDictionary *change in appended) {
        require([change isKindOfClass:NSDictionary.class] && [@[@"Add", @"Modify", @"Delete"] containsObject:change[@"Type"]], @"Safari generated an unsupported change order.");
        NSString *identifier = [change[@"BookmarkUUID"] isKindOfClass:NSString.class] ? [change[@"BookmarkUUID"] uppercaseString] : nil;
        require(!change[@"BookmarkServerID"] || [change[@"BookmarkServerID"] isKindOfClass:NSString.class], @"Safari generated an invalid server identifier.");
        NSString *server = change[@"BookmarkServerID"];
        require(identifier && [changed containsObject:identifier], @"Safari generated a change without a matching item identity.");
        NSString *nodeKind = kind(oldNodes[identifier] ?: expectedNodes[identifier]);
        require(([nodeKind isEqual:@"folder"] && [change[@"BookmarkType"] isEqual:@"Folder"]) || ([nodeKind isEqual:@"bookmark"] && [change[@"BookmarkType"] isEqual:@"Leaf"]), @"Safari generated a change for the wrong item kind.");
        require(![change[@"Type"] isEqual:@"Add"] || !oldNodes[identifier], @"Safari generated an unexpected add order for an existing item.");
        if (identifier && server) {
            NSString *expectedServer = oldNodes[identifier][@"Sync"][@"ServerID"];
            require(!expectedServer || [expectedServer isEqual:server], @"Safari generated a change with conflicting item identifiers.");
            for (NSString *oldID in oldNodes) if ([oldNodes[oldID][@"Sync"][@"ServerID"] isEqual:server]) require([oldID isEqual:identifier], @"Safari generated a change with conflicting item identifiers.");
        }
        if (identifier && [changed containsObject:identifier]) {
            [recorded addObject:identifier];
            if ([change[@"IsMove"] boolValue]) [recordedMoves addObject:identifier];
            if ([change[@"Type"] isEqual:@"Add"]) [recordedAdds addObject:identifier];
            if ([change[@"Type"] isEqual:@"Delete"]) [recordedDeletes addObject:identifier];
        }
        if ([change[@"Type"] isEqual:@"Delete"]) require([deleted containsObject:identifier], @"Safari generated an unexpected delete order; no bookmarks were saved.");
    }
    for (NSString *identifier in changed) {
        NSMutableDictionary *old = oldNodes[identifier], *want = expectedNodes[identifier];
        BOOL differs = (old == nil) != (want == nil);
        if (old && want) {
            NSMutableDictionary *a = [old mutableCopy], *b = [want mutableCopy];
            [a removeObjectForKey:@"Children"]; [b removeObjectForKey:@"Children"];
            differs = ![a isEqual:b] || ![oldParents[identifier] isEqual:expectedParents[identifier]];
            if (!differs && oldParents[identifier]) {
                NSArray *oldSiblings = oldNodes[oldParents[identifier]][@"Children"];
                NSArray *newSiblings = expectedNodes[expectedParents[identifier]][@"Children"];
                differs = [oldSiblings indexOfObjectIdenticalTo:old] != [newSiblings indexOfObjectIdenticalTo:want];
            }
        }
        require(!differs || [recorded containsObject:identifier], @"Safari did not record a change for every modified item.");
        if (!old && want) require([recordedAdds containsObject:identifier], @"Safari did not record an add for the new item.");
        if (old && !want) require([recordedDeletes containsObject:identifier], @"Safari did not record a delete for the removed item.");
        if (differs && old && want && [moves containsObject:identifier]) require([recordedMoves containsObject:identifier], @"Safari did not record the move with its original identity.");
    }
    if (actualSync[@"Changes"]) expectedSync[@"Changes"] = actualSync[@"Changes"]; else [expectedSync removeObjectForKey:@"Changes"];
    require(samePlist(expected, staged), @"Safari changed data outside the requested delta; no bookmarks were saved.");
}
static BOOL safariRunning(void) {
#ifdef CTS_FIXTURE
    return NO;
#else
    for (NSRunningApplication *application in NSWorkspace.sharedWorkspace.runningApplications) if ([application.bundleIdentifier isEqual:@"com.apple.Safari"]) return YES;
    return NO;
#endif
}
static BOOL commitAttempted = NO;

static NSDictionary *run(NSDictionary *request) {
    require([request isKindOfClass:NSDictionary.class] && [request[@"version"] isEqual:@1], @"Unsupported writer protocol version.");
    NSString *action = jsonString(request[@"action"], @"Action");
    require([action isEqual:@"snapshot"] || [action isEqual:@"apply"], @"Unsupported writer action.");
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Safari/Bookmarks.plist"];
#ifdef CTS_FIXTURE
    const char *fixture = getenv("CTS_FIXTURE_PATH");
    require(fixture && fixture[0], @"A disposable fixture path is required.");
    path = [NSString stringWithUTF8String:fixture];
    NSString *resolved = path.stringByResolvingSymlinksInPath.stringByStandardizingPath;
    NSString *temp = NSTemporaryDirectory().stringByResolvingSymlinksInPath.stringByStandardizingPath;
    require([resolved hasPrefix:[temp stringByAppendingString:@"/"]], @"Fixture files must be inside the temporary directory.");
    path = resolved;
#endif
    if ([action isEqual:@"apply"]) require(!safariRunning(), @"Quit Safari before applying bookmark changes.");
    NSError *error = nil; NSData *source = [NSData dataWithContentsOfFile:path options:0 error:&error];
    require(source != nil, [@"Cannot read Safari bookmarks: " stringByAppendingString:error.localizedDescription ?: @"unknown error"]);
    require(source.length <= UINT32_MAX, @"Safari bookmarks file is too large to fingerprint safely.");
    NSString *before = revision(source);
    NSMutableDictionary *root = plist(source), *nodes = [NSMutableDictionary dictionary], *parents = [NSMutableDictionary dictionary];
    collect(root, nodes, parents);
    NSMutableDictionary *folder = favorites(root); NSMutableArray *items = [NSMutableArray array];
    snapshotItems(folder, items);
    if ([action isEqual:@"snapshot"]) return @{@"version":@1, @"ok":@YES, @"revision":before, @"folderUUID":uuid(folder[@"WebBookmarkUUID"]), @"items":items, @"hasPendingChanges":([root[@"Sync"][@"Changes"] count] ? @YES : @NO)};
    require([jsonString(request[@"expectedRevision"], @"Expected revision") isEqual:before], @"Safari bookmarks changed since the snapshot. Take a new snapshot and retry.");
    NSMutableDictionary *expected = plist(source), *expectedNodes = [NSMutableDictionary dictionary], *expectedParents = [NSMutableDictionary dictionary];
    collect(expected, expectedNodes, expectedParents); NSMutableSet *changed = [NSMutableSet set]; NSSet *originalIDs = [NSSet setWithArray:nodes.allKeys];
    validateAndApply(request, expected, expectedNodes, expectedParents, changed);
    require(!safariRunning(), @"Quit Safari before applying bookmark changes.");
    require(dlopen("/System/Library/PrivateFrameworks/Safari.framework/Versions/A/Safari", RTLD_NOW) != NULL, @"Safari bookmark framework is unavailable on this macOS version.");
    NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    require([NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:&error], @"Cannot create a private staging directory.");
    NSString *stage = [directory stringByAppendingPathComponent:@"Bookmarks.plist"];
    @try {
        require([source writeToFile:stage options:NSDataWritingAtomic error:&error], @"Cannot create a disposable bookmarks copy.");
        id<SafariGroup> group = [[NSClassFromString(@"WebBookmarkGroup") alloc] initWithBookmarkFilePath:stage];
        require(group != nil && [group load] != 0, @"Safari could not load the disposable bookmarks copy.");
        nativeApply(group, request);
        require([group save] != 0, @"Safari could not save the disposable bookmarks copy.");
        NSData *result = [NSData dataWithContentsOfFile:stage]; require(result != nil, @"Cannot read the staged bookmarks copy.");
        NSMutableDictionary *staged = plist(result);
        verifyStage(plist(source), expected, staged, changed, originalIDs, request);
        NSData *verified = serialized(staged);
        require([verified writeToFile:stage options:NSDataWritingAtomic error:&error], @"Cannot write the verified staging copy.");
        char message[1024] = {0};
        commitAttempted = YES;
        int status = chrome_to_safari_commit(stage.fileSystemRepresentation, path.fileSystemRepresentation, before.UTF8String, message, sizeof(message));
        if (status == 1) commitAttempted = NO;
        require(status == 0, [NSString stringWithFormat:@"Bookmark commit refused: %s", message[0] ? message : "commit helper failed"]);
        return @{@"version":@1, @"ok":@YES, @"revision":revision(verified)};
    } @finally { [NSFileManager.defaultManager removeItemAtPath:directory error:NULL]; }
}
int main(void) { @autoreleasepool {
    @try {
        NSData *input = [NSFileHandle.fileHandleWithStandardInput readDataToEndOfFile]; NSError *error = nil;
        id request = [NSJSONSerialization JSONObjectWithData:input options:0 error:&error];
        require(request != nil, @"The request is not valid JSON.");
        NSDictionary *response = run(request);
        NSData *output = [NSJSONSerialization dataWithJSONObject:response options:NSJSONWritingFragmentsAllowed error:&error];
        require(output != nil, @"Cannot encode the writer response.");
        [NSFileHandle.fileHandleWithStandardOutput writeData:output]; [NSFileHandle.fileHandleWithStandardOutput writeData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
        return 0;
    } @catch (NSException *exception) {
        NSDictionary *response = @{@"version":@1, @"ok":@NO, @"definitelyUnchanged":(commitAttempted ? @NO : @YES), @"error":exception.reason ?: @"Unknown writer error."};
        NSData *output = [NSJSONSerialization dataWithJSONObject:response options:0 error:NULL];
        [NSFileHandle.fileHandleWithStandardOutput writeData:output]; [NSFileHandle.fileHandleWithStandardOutput writeData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
        return 1;
    }
} }

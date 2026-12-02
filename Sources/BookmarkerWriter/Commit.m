#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <dlfcn.h>
#import <sys/stat.h>
#import <unistd.h>

// These methods acquire the same directory lock used by Safari's bookmark controller.
@interface NSObject (CTSBookmarkLock)
- (instancetype)_initWithBookmarksFilePath:(NSString *)path builtInBookmarksURL:(NSURL *)defaultsURL migratedBookmarksFolder:(NSString *)folder siteMetadataManagerProvider:(id (^)(void))provider;
- (NSString *)bookmarksFileLockPath;
- (void)_lockFileLockerWithCompletionHandler:(void (^)(BOOL))completion;
- (void)_unlockFileLockerWithCompletionHandler:(void (^)(void))completion;
@end

static BOOL replacementStarted = NO;

static BOOL SafariIsRunning(void) {
    return [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.Safari"].count > 0;
}

static NSString *Revision(NSData *data) {
    unsigned char bytes[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, bytes);
    NSMutableString *value = [NSMutableString stringWithCapacity:sizeof(bytes) * 2];
    for (size_t i = 0; i < sizeof(bytes); i++) [value appendFormat:@"%02x", bytes[i]];
    return value;
}

static BOOL OwnsLock(NSURL *file) {
    NSURL *details = [[file URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"lock/details.plist"];
    NSDictionary *owner = [NSDictionary dictionaryWithContentsOfURL:details error:nil];
    return [owner[@"LockFileProcessID"] intValue] == getpid();
}

static NSString *CommitLocked(NSURL *staged, NSURL *file, NSString *revision, NSURL *backupDir, BOOL live) {
    if ((live && SafariIsRunning()) || !OwnsLock(file)) return @"Safari started or the bookmark lock changed. Retry after Safari quits.";
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *error = nil;
    NSData *original = [NSData dataWithContentsOfURL:file options:0 error:&error];
    if (!original) return error.localizedDescription;
    if (original.length > UINT32_MAX || ![Revision(original) isEqualToString:revision.lowercaseString]) return @"Safari bookmarks changed. Review the new changes before retrying.";
    NSData *newData = [NSData dataWithContentsOfURL:staged options:0 error:&error];
    if (!newData) return error.localizedDescription;
    if (![fm createDirectoryAtURL:backupDir withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:&error]) return error.localizedDescription;
    NSURL *backup = [backupDir URLByAppendingPathComponent:[NSString stringWithFormat:@"Bookmarks-%@.plist", revision]];
    if (![original writeToURL:backup options:NSDataWritingWithoutOverwriting error:&error]) {
        if (error.code != NSFileWriteFileExistsError || ![original isEqualToData:[NSData dataWithContentsOfURL:backup]]) return error.localizedDescription;
    }
    // Prepare the replacement on the destination volume. Foundation keeps the destination metadata.
    NSURL *scratch = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask appropriateForURL:file create:YES error:&error];
    if (!scratch) return error.localizedDescription;
    NSURL *replacement = [scratch URLByAppendingPathComponent:@"Bookmarks.plist"];
    @try {
        if (![newData writeToURL:replacement options:NSDataWritingWithoutOverwriting error:&error]) return error.localizedDescription;
        if (![original isEqualToData:[NSData dataWithContentsOfURL:file]] || !OwnsLock(file) || (live && SafariIsRunning())) return @"Safari bookmarks changed while preparing the save. Review the current bookmarks.";
        replacementStarted = YES;
        if (![fm replaceItemAtURL:file withItemAtURL:replacement backupItemName:nil options:0 resultingItemURL:nil error:&error]) return error.localizedDescription;
        return nil;
    } @finally {
        [fm removeItemAtURL:scratch error:nil];
    }
}

static NSString *WithBookmarkLock(NSURL *staged, NSURL *file, NSString *revision) {
    NSURL *home = NSFileManager.defaultManager.homeDirectoryForCurrentUser;
    NSURL *liveFile = [home URLByAppendingPathComponent:@"Library/Safari/Bookmarks.plist"];
    BOOL live = [liveFile.path isEqualToString:file.path];
#ifndef CTS_FIXTURE_COMMIT
    if (!live) return @"Unexpected Safari bookmark file.";
#else
    if (live) return @"Fixture builds cannot change live Safari bookmarks.";
#endif
    if (live && SafariIsRunning()) return @"Quit Safari to apply bookmark changes.";
    NSURL *backupDir = live ? [home URLByAppendingPathComponent:@"Library/Application Support/ChromeToSafari/backups"] : [[file URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"backups"];
    if (!dlopen("/System/Library/PrivateFrameworks/Safari.framework/Versions/A/Safari", RTLD_NOW)) return @"Safari bookmark locking is unavailable on this Mac.";
    Class cls = NSClassFromString(@"BookmarksController");
    if (![cls instancesRespondToSelector:@selector(_initWithBookmarksFilePath:builtInBookmarksURL:migratedBookmarksFolder:siteMetadataManagerProvider:)] || ![cls instancesRespondToSelector:@selector(bookmarksFileLockPath)] || ![cls instancesRespondToSelector:@selector(_lockFileLockerWithCompletionHandler:)] || ![cls instancesRespondToSelector:@selector(_unlockFileLockerWithCompletionHandler:)]) return @"This version of Safari uses an unsupported bookmark lock.";
    NSObject *controller = [[cls alloc] _initWithBookmarksFilePath:file.path builtInBookmarksURL:nil migratedBookmarksFolder:nil siteMetadataManagerProvider:^id{ return nil; }];
    if (![controller.bookmarksFileLockPath.stringByStandardizingPath isEqualToString:file.path.stringByDeletingLastPathComponent.stringByStandardizingPath]) return @"Safari reported an unexpected bookmark lock location.";
    __block BOOL done = NO, expired = NO;
    __block NSString *failure = nil;
    [controller _lockFileLockerWithCompletionHandler:^(BOOL acquired) {
        if (!acquired) { failure = @"Another process is updating Safari bookmarks. Retry after it finishes."; done = YES; return; }
        @try {
            if (!expired) failure = CommitLocked(staged, file, revision, backupDir, live);
        } @finally {
            [controller _unlockFileLockerWithCompletionHandler:^{ done = YES; }];
        }
    }];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8];
    while (!done && deadline.timeIntervalSinceNow > 0) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    expired = !done;
    return done ? failure : @"Safari did not finish the lock operation. Check the current bookmarks before retrying.";
}

int chrome_to_safari_commit(const char *stagedPath, const char *destinationPath, const char *expectedRevision, char *errorBuffer, size_t errorBufferSize) {
    @autoreleasepool {
        NSString *failure;
        @try {
            failure = WithBookmarkLock([NSURL fileURLWithPath:@(stagedPath)], [NSURL fileURLWithPath:@(destinationPath)], @(expectedRevision));
        } @catch (NSException *exception) {
            failure = [NSString stringWithFormat:@"Safari bookmark lock failed (%@).", exception.name];
        }
        if (!failure) return 0;
        if (errorBufferSize) snprintf(errorBuffer,errorBufferSize,"%s",failure.UTF8String);
        return replacementStarted ? 2 : 1;
    }
}

#define main chrome_to_safari_writer_main
#include "../../Sources/BookmarkerWriter/main.m"
#undef main

int chrome_to_safari_commit(const char *a, const char *b, const char *c, char *d, size_t e) { return 1; }

int main(int argc, const char **argv) { @autoreleasepool {
    if (argc != 5) return 2;
    @try {
        NSMutableDictionary *original = plist([NSData dataWithContentsOfFile:@(argv[1])]);
        NSData *result = [NSData dataWithContentsOfFile:@(argv[2])];
        NSMutableDictionary *expected = plist(result), *staged = plist(result);
        [expected[@"Sync"] removeObjectForKey:@"Changes"];
        NSString *identifier = @(argv[3]), *mode = @(argv[4]);
        NSMutableArray *orders = staged[@"Sync"][@"Changes"];
        if ([mode isEqual:@"drop-pending"]) [orders removeObjectAtIndex:0];
        else if ([mode isEqual:@"replace-pending"]) orders[0][@"Token"] = NSUUID.UUID.UUIDString;
        else if ([mode isEqual:@"wrong-server"]) orders.lastObject[@"BookmarkServerID"] = @"Favorites Bar";
        else if ([mode isEqual:@"missing-delete"]) orders.lastObject[@"Type"] = @"Modify";
        else if ([mode isEqual:@"metadata-type"]) { original[@"VerificationFlag"] = @YES; expected[@"VerificationFlag"] = @YES; staged[@"VerificationFlag"] = @1; }
        NSMutableDictionary *nodes = [NSMutableDictionary dictionary], *parents = [NSMutableDictionary dictionary];
        collect(original, nodes, parents);
        verifyStage(original, expected, staged, [NSSet setWithObject:identifier], [NSSet setWithArray:nodes.allKeys], @{@"operations":@[@{@"type":@"delete", @"uuid":identifier}]});
        return 0;
    } @catch (NSException *exception) {
        fprintf(stderr, "%s\n", exception.reason.UTF8String);
        return 1;
    }
} }

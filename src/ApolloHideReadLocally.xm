// Read posts are also dropped from feed pages inside the app.
//
// Apollo's "Auto Hide Read Posts" relies on Reddit's api/hide, and read posts
// still come back on refresh when a hide never reaches or sticks on Reddit.
// This leaves Apollo's permanent hide as it is and filters each loaded feed page
// against the app's own read history, so both apply.
//
// Feeds only (Home, subreddits, Popular, All, multireddits). Profiles, Saved,
// Hidden, search and comment listings are untouched. Stickied posts stay.

#import <Foundation/Foundation.h>
#import <objc/message.h>

#import "ApolloClasses.h"
#import "ApolloCommon.h"
#import "ApolloPostReadState.h"

@interface RDKClient : NSObject
@end

static BOOL ApolloHideReadIsFeedPath(NSString *path) {
    if (![path isKindOfClass:NSString.class] || path.length == 0) return NO;
    static NSRegularExpression *feed;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // "hot.json", "r/apple/new", "user/x/m/y/top.json", "r/all.json"
        feed = [NSRegularExpression regularExpressionWithPattern:
                    @"^/?((r/[^/]+|user/[^/]+/m/[^/]+)(/(hot|best|new|top|rising|controversial))?|hot|best|new|top|rising|controversial)/?(\\.json)?$"
                                                         options:NSRegularExpressionCaseInsensitive
                                                           error:NULL];
    });
    return [feed numberOfMatchesInString:path options:0 range:NSMakeRange(0, path.length)] > 0;
}

static BOOL ApolloHideReadIsRead(id item, NSSet<NSString *> *readIDs) {
    if (!ApolloClassRDKLink || ![item isKindOfClass:ApolloClassRDKLink]) return NO;
    if ([item respondsToSelector:@selector(stickied)] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(item, @selector(stickied))) return NO;
    NSString *postID = ApolloSendObject(item, @selector(identifier));
    if (![postID isKindOfClass:NSString.class] || postID.length == 0) return NO;
    return [readIDs containsObject:postID] || [readIDs containsObject:[@"t3_" stringByAppendingString:postID]];
}

static NSArray *ApolloHideReadFilter(NSArray *items) {
    if (![items isKindOfClass:NSArray.class] || items.count == 0) return items;
    NSArray<NSString *> *snapshot = ApolloReadPostIDsSnapshot();
    if (snapshot.count == 0) return items;
    NSSet<NSString *> *readIDs = [NSSet setWithArray:snapshot];
    NSMutableArray *unread = [NSMutableArray arrayWithCapacity:items.count];
    for (id item in items) {
        if (!ApolloHideReadIsRead(item, readIDs)) [unread addObject:item];
    }
    // Apollo only asks for the next page while the feed has at least one post
    // (see ApolloEmptyFeedNextPage.xm), so a fully read page keeps its last one.
    if (unread.count == 0) [unread addObject:items.lastObject];
    ApolloLog(@"[HideReadLocally] dropped %lu of %lu posts",
              (unsigned long)(items.count - unread.count), (unsigned long)items.count);
    return unread;
}

%hook RDKClient

- (id)listingTaskWithPath:(NSString *)path parameters:(id)parameters pagination:(id)pagination completion:(id)completion {
    if (!completion || !ApolloHideReadIsFeedPath(path)) return %orig;
    void (^original)(NSArray *, id, NSError *) = completion;
    void (^filtered)(NSArray *, id, NSError *) = ^(NSArray *items, id nextPagination, NSError *error) {
        original(ApolloHideReadFilter(items), nextPagination, error);
    };
    return %orig(path, parameters, pagination, filtered);
}

%end

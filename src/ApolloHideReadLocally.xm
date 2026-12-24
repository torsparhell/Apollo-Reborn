// Read posts are also dropped from feed pages inside the app.
//
// Apollo's "Auto Hide Read Posts" relies on Reddit's api/hide, and read posts
// still come back on refresh when a hide never reaches or sticks on Reddit.
// This leaves Apollo's permanent hide as it is and filters each loaded feed page
// against what the app itself shows as read, so both apply: the read history,
// the posts whose cells were drawn as read (`isRead`, what greys a title), and
// Reddit's own `visited` flag.
//
// Feeds only (Home, subreddits, Popular, All, multireddits). Profiles, Saved,
// Hidden, search and comment listings are untouched. Stickied posts stay.

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <os/lock.h>

#import "ApolloClasses.h"
#import "ApolloCommon.h"
#import "ApolloHideReadLocally.h"
#import "ApolloPostReadState.h"
#import "ApolloSwiftRuntime.h"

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

#pragma mark - What counts as read

// Bare post ID ("abc123"), the form the read history stores.
static NSString *ApolloHideReadBareID(id value) {
    if (![value isKindOfClass:NSString.class] || [(NSString *)value length] == 0) return nil;
    NSString *bare = [(NSString *)value lowercaseString];
    if ([bare hasPrefix:@"t3_"]) bare = [bare substringFromIndex:3];
    return bare.length > 0 ? bare : nil;
}

static NSString *ApolloHideReadLinkID(id link) {
    if (!ApolloClassRDKLink || ![link isKindOfClass:ApolloClassRDKLink]) return nil;
    return ApolloHideReadBareID(ApolloSendObject(link, @selector(fullName)))
        ?: ApolloHideReadBareID(ApolloSendObject(link, @selector(identifier)));
}

static BOOL ApolloHideReadFlag(id link, SEL getter) {
    return [link respondsToSelector:getter] && ((BOOL (*)(id, SEL))objc_msgSend)(link, getter);
}

// Posts seen drawn as read, oldest first. Kept across launches and capped like
// Apollo's own history.
static NSString *const kApolloHideReadSeenKey = @"ApolloHideReadLocallySeenIDs";
static NSUInteger const kApolloHideReadSeenMax = 5000;
static os_unfair_lock sSeenLock = OS_UNFAIR_LOCK_INIT;
static NSMutableOrderedSet<NSString *> *sSeen;

// Call with sSeenLock held.
static NSMutableOrderedSet<NSString *> *ApolloHideReadSeenLocked(void) {
    if (!sSeen) {
        NSArray *saved = [[NSUserDefaults standardUserDefaults] stringArrayForKey:kApolloHideReadSeenKey];
        sSeen = saved ? [NSMutableOrderedSet orderedSetWithArray:saved] : [NSMutableOrderedSet orderedSet];
    }
    return sSeen;
}

static void ApolloHideReadSetSeen(NSString *postID, BOOL read) {
    if (postID.length == 0) return;
    os_unfair_lock_lock(&sSeenLock);
    NSMutableOrderedSet<NSString *> *seen = ApolloHideReadSeenLocked();
    if (read) {
        [seen addObject:postID];
        if (seen.count > kApolloHideReadSeenMax) [seen removeObjectAtIndex:0];
    } else {
        [seen removeObject:postID];
    }
    os_unfair_lock_unlock(&sSeenLock);
}

static void ApolloHideReadSaveSeen(void) {
    os_unfair_lock_lock(&sSeenLock);
    // -array is a live view of the set, so copy it before unlocking.
    NSArray *ids = [[NSArray alloc] initWithArray:ApolloHideReadSeenLocked().array];
    os_unfair_lock_unlock(&sSeenLock);
    [[NSUserDefaults standardUserDefaults] setObject:ids forKey:kApolloHideReadSeenKey];
}

// Every post the app knows is read, as bare IDs. `historyCount` and `seenCount`
// are for the log.
static NSSet<NSString *> *ApolloHideReadKnownIDs(NSUInteger *historyCount, NSUInteger *seenCount) {
    NSArray<NSString *> *history = ApolloReadPostIDsSnapshot();
    NSMutableSet<NSString *> *known = [NSMutableSet set];
    for (id value in history) {
        NSString *bare = ApolloHideReadBareID(value);
        if (bare) [known addObject:bare];
    }
    os_unfair_lock_lock(&sSeenLock);
    NSMutableOrderedSet<NSString *> *seen = ApolloHideReadSeenLocked();
    // Clear Read History empties the history: nothing is read any more.
    if (history && history.count == 0) [seen removeAllObjects];
    [known addObjectsFromArray:seen.array];
    if (seenCount) *seenCount = seen.count;
    os_unfair_lock_unlock(&sSeenLock);
    if (historyCount) *historyCount = history.count;
    return known;
}

#pragma mark - Feed pages

static NSArray *ApolloHideReadFilter(NSArray *items) {
    if (![items isKindOfClass:NSArray.class] || items.count == 0) return items;
    NSUInteger historyCount = 0, seenCount = 0, known = 0, visited = 0, stickied = 0, unnamed = 0;
    NSSet<NSString *> *readIDs = ApolloHideReadKnownIDs(&historyCount, &seenCount);
    NSMutableArray *unread = [NSMutableArray arrayWithCapacity:items.count];
    for (id item in items) {
        NSString *postID = ApolloHideReadLinkID(item);
        if (!postID) unnamed++;
        BOOL inApp = postID && [readIDs containsObject:postID];
        BOOL onReddit = postID && ApolloHideReadFlag(item, @selector(visited));
        if (inApp) known++;
        if (onReddit) visited++;
        if (inApp || onReddit) {
            if (!ApolloHideReadFlag(item, @selector(stickied))) continue;
            stickied++;
        }
        [unread addObject:item];
    }
    // Apollo only asks for the next page while the feed has at least one post
    // (see ApolloEmptyFeedNextPage.xm), so a fully read page keeps its last one.
    if (unread.count == 0) [unread addObject:items.lastObject];
    ApolloLog(@"[HideReadLocally] dropped %lu of %lu posts (read in app %lu, visited on Reddit %lu, stickied kept %lu, no ID %lu; history %lu, seen read %lu)",
              (unsigned long)(items.count - unread.count), (unsigned long)items.count, (unsigned long)known,
              (unsigned long)visited, (unsigned long)stickied, (unsigned long)unnamed,
              (unsigned long)historyCount, (unsigned long)seenCount);
    return unread;
}

NSArray *ApolloHideReadUnreadPosts(NSArray *links) {
    NSSet<NSString *> *readIDs = ApolloHideReadKnownIDs(NULL, NULL);
    NSMutableArray *unread = [NSMutableArray arrayWithCapacity:links.count];
    for (id link in links) {
        NSString *postID = ApolloHideReadLinkID(link);
        if (!postID || [readIDs containsObject:postID] || ApolloHideReadFlag(link, @selector(visited))) continue;
        [unread addObject:link];
    }
    return unread;
}

// YES when every post in `fullnames` is known to be read, so the filter above
// keeps it out of the feeds even if Reddit never stores the hide.
static BOOL ApolloHideReadCoversAll(id fullnames) {
    if (![fullnames isKindOfClass:NSArray.class] || [(NSArray *)fullnames count] == 0) return NO;
    NSSet<NSString *> *readIDs = ApolloHideReadKnownIDs(NULL, NULL);
    for (id name in (NSArray *)fullnames) {
        NSString *bare = ApolloHideReadBareID(name);
        if (!bare || ![readIDs containsObject:bare]) return NO;
    }
    return YES;
}

// The HTTP status behind an api/hide failure, or 0 when no answer is attached.
static NSInteger ApolloHideReadStatus(NSError *error) {
    for (NSError *e = error; [e isKindOfClass:NSError.class]; e = e.userInfo[NSUnderlyingErrorKey]) {
        for (id value in e.userInfo.allValues) {
            if ([value isKindOfClass:NSHTTPURLResponse.class]) return ((NSHTTPURLResponse *)value).statusCode;
        }
    }
    return 0;
}

%hook RDKClient

// "Hide Read Posts" shows "Error hiding read posts" and leaves the posts in the
// feed when Reddit refuses the hide. They are read, so they can go from the feed
// anyway. Hiding an unread post still reports the failure: nothing local would
// keep that one away.
- (id)hideLinksWithFullnames:(id)fullnames completion:(id)completion {
    if (!completion) return %orig;
    void (^original)(NSError *) = completion;
    NSUInteger count = [fullnames isKindOfClass:NSArray.class] ? [(NSArray *)fullnames count] : 0;
    void (^wrapped)(NSError *) = ^(NSError *error) {
        if ([error isKindOfClass:NSError.class]) {
            BOOL covered = ApolloHideReadCoversAll(fullnames);
            ApolloLog(@"[HideReadLocally] Reddit refused hiding %lu post(s): HTTP %ld, %@ %ld, %@; hidden in the app instead: %@",
                      (unsigned long)count, (long)ApolloHideReadStatus(error), error.domain, (long)error.code,
                      error.localizedDescription, covered ? @"yes" : @"no");
            if (covered) error = nil;
        }
        original(error);
    };
    return %orig(fullnames, wrapped);
}

- (id)listingTaskWithPath:(NSString *)path parameters:(id)parameters pagination:(id)pagination completion:(id)completion {
    if (!completion || !ApolloHideReadIsFeedPath(path)) return %orig;
    void (^original)(NSArray *, id, NSError *) = completion;
    void (^filtered)(NSArray *, id, NSError *) = ^(NSArray *items, id nextPagination, NSError *error) {
        original(ApolloHideReadFilter(items), nextPagination, error);
    };
    return %orig(path, parameters, pagination, filtered);
}

%end

#pragma mark - Posts drawn as read

// `isRead` is what greys a post's title. `entering`: a post drawn unread again
// (marked unread, history cleared) is forgotten. Not on the way out: Mark Read
// on Scroll may set the flag a moment later.
static void ApolloHideReadNoteCell(id cellNode, BOOL entering) {
    BOOL read = ApolloReadBoolIvar(cellNode, "isRead", NO);
    if (!read && !entering) return;
    ApolloHideReadSetSeen(ApolloHideReadLinkID(ApolloObjectIvar(cellNode, "link")), read);
}

static void ApolloHideReadNoteCellExit(id cellNode) {
    ApolloHideReadNoteCell(cellNode, NO);
    __strong id cell = cellNode;
    dispatch_async(dispatch_get_main_queue(), ^{ ApolloHideReadNoteCell(cell, NO); });
}

%hook _TtC6Apollo17LargePostCellNode

- (void)didEnterVisibleState {
    %orig;
    ApolloHideReadNoteCell(self, YES);
}

- (void)didExitVisibleState {
    %orig;
    ApolloHideReadNoteCellExit(self);
}

%end

%hook _TtC6Apollo19CompactPostCellNode

- (void)didEnterVisibleState {
    %orig;
    ApolloHideReadNoteCell(self, YES);
}

- (void)didExitVisibleState {
    %orig;
    ApolloHideReadNoteCellExit(self);
}

%end

%ctor {
    %init;
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(__unused NSNotification *note) { ApolloHideReadSaveSeen(); }];
    ApolloLog(@"[HideReadLocally] module loaded");
}

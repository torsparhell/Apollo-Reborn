// Home sorted by Best also carries posts from Hot, Top today and Top this week.
//
// Reddit ranks the four lists differently, so each one leaves out posts the
// others show. Best stays the backbone: Apollo pages through it as before, and
// every page it loads is dealt out with the other lists as
//
//     Best, Top today, Hot, Best, Top this week
//
// that is 40 % Best, 40 % Top and 20 % Hot. When one list runs dry the rest go
// on without it. A post is shown once however many lists it is on, and posts
// already read are left out (ApolloHideReadLocally.xm).
//
// Home and Best only. Every other sort and feed is untouched, and so is Home
// while For You is on (that module answers Home's listings itself).
//
// Requests: up to three extra per feed load, 100 posts each, then one more per
// list only once its buffer runs low. A list that fails is skipped, and a slow
// one never holds Best back for more than kApolloBHTPatience.

#import <Foundation/Foundation.h>

#import "ApolloClasses.h"
#import "ApolloCommon.h"
#import "ApolloHideReadLocally.h"
#import "UserDefaultConstants.h"

@interface RDKPagination : NSObject
@property (copy, nonatomic) NSString *after;
@end

@interface RDKClient : NSObject
@end

typedef void (^ApolloBHTCompletion)(NSArray *items, RDKPagination *nextPagination, NSError *error);
typedef id (^ApolloBHTRequest)(NSString *path, NSDictionary *parameters, ApolloBHTCompletion completion);

static NSTimeInterval const kApolloBHTPatience = 3.0;  // how long a page waits for the other lists
static NSUInteger const kApolloBHTRefillBelow = 25;

@interface ApolloBHTSource : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSDictionary *parameters;
@property (nonatomic, strong) NSMutableArray *posts;
@property (nonatomic, copy) NSString *after;
@property (nonatomic) BOOL started;
@property (nonatomic) BOOL loading;
@end

@implementation ApolloBHTSource
+ (instancetype)sourceNamed:(NSString *)name path:(NSString *)path time:(NSString *)time {
    ApolloBHTSource *source = [self new];
    source.name = name;
    source.path = path;
    source.parameters = time ? @{ @"limit": @"100", @"t": time } : @{ @"limit": @"100" };
    source.posts = [NSMutableArray array];
    return source;
}
@end

// One load of Home: a first page (launch, refresh, sort change) starts a new
// one, its later pages go on with it. Guarded by @synchronized on itself.
@interface ApolloBHTFeed : NSObject
@property (nonatomic, strong) ApolloBHTSource *hot;
@property (nonatomic, strong) ApolloBHTSource *topDay;
@property (nonatomic, strong) ApolloBHTSource *topWeek;
@property (nonatomic, strong) NSMutableSet<NSString *> *shown;
@end

@implementation ApolloBHTFeed
- (instancetype)init {
    if ((self = [super init])) {
        _hot = [ApolloBHTSource sourceNamed:@"hot" path:@"hot.json" time:nil];
        _topDay = [ApolloBHTSource sourceNamed:@"top today" path:@"top.json" time:@"day"];
        _topWeek = [ApolloBHTSource sourceNamed:@"top week" path:@"top.json" time:@"week"];
        _shown = [NSMutableSet set];
    }
    return self;
}
- (NSArray<ApolloBHTSource *> *)sources {
    return @[ self.hot, self.topDay, self.topWeek ];
}
@end

// The feed on screen, by the client that loads it. Guarded by its own lock.
static NSMapTable<id, ApolloBHTFeed *> *ApolloBHTFeeds(void) {
    static NSMapTable *feeds;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ feeds = [NSMapTable weakToStrongObjectsMapTable]; });
    return feeds;
}

static BOOL ApolloBHTIsHomeBest(NSString *path) {
    if (![path isKindOfClass:NSString.class]) return NO;
    NSString *trimmed = [path.lowercaseString stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/"]];
    return [trimmed isEqualToString:@"best.json"] || [trimmed isEqualToString:@"best"] || [trimmed isEqualToString:@"best/.json"];
}

static NSString *ApolloBHTPostID(id link) {
    NSString *name = ApolloSendObject(link, @selector(fullName));
    return [name isKindOfClass:NSString.class] && name.length > 0 ? name.lowercaseString : nil;
}

// Takes the next post from `queue` that hasn't been shown.
static id ApolloBHTNext(NSMutableArray *queue, NSMutableSet<NSString *> *shown) {
    while (queue.count > 0) {
        id post = queue.firstObject;
        [queue removeObjectAtIndex:0];
        NSString *postID = ApolloBHTPostID(post);
        if (!postID || [shown containsObject:postID]) continue;
        [shown addObject:postID];
        return post;
    }
    return nil;
}

// `best` dealt out with the other lists. Ends with the last Best post, so the
// feed grows by a fixed share per page.
static NSArray *ApolloBHTMix(ApolloBHTFeed *feed, NSArray *best) {
    @synchronized (feed) {
        NSMutableArray *bestQueue = [ApolloHideReadUnreadPosts(best) mutableCopy];
        NSMutableArray *mixed = [NSMutableArray array];
        NSUInteger bestCount = 0, hotCount = 0, dayCount = 0, weekCount = 0;
        // Read since they were fetched.
        for (ApolloBHTSource *source in feed.sources) {
            source.posts = [ApolloHideReadUnreadPosts(source.posts) mutableCopy];
        }
        // Even a page of Best that is all read or repeats brings new posts.
        NSUInteger rounds = MAX((best.count + 1) / 2, (NSUInteger)4);
        for (NSUInteger round = 0; round < rounds; round++) {
            id post;
            if ((post = ApolloBHTNext(bestQueue, feed.shown))) { [mixed addObject:post]; bestCount++; }
            // One Top list stands in for the other when it is empty.
            if ((post = ApolloBHTNext(feed.topDay.posts, feed.shown))) { [mixed addObject:post]; dayCount++; }
            else if ((post = ApolloBHTNext(feed.topWeek.posts, feed.shown))) { [mixed addObject:post]; weekCount++; }
            if ((post = ApolloBHTNext(feed.hot.posts, feed.shown))) { [mixed addObject:post]; hotCount++; }
            if ((post = ApolloBHTNext(bestQueue, feed.shown))) { [mixed addObject:post]; bestCount++; }
            if ((post = ApolloBHTNext(feed.topWeek.posts, feed.shown))) { [mixed addObject:post]; weekCount++; }
            else if ((post = ApolloBHTNext(feed.topDay.posts, feed.shown))) { [mixed addObject:post]; dayCount++; }
        }
        ApolloLog(@"[BestHotTop] page of %lu: best %lu (of %lu), hot %lu, top today %lu, top week %lu; left hot %lu, today %lu, week %lu",
                  (unsigned long)mixed.count, (unsigned long)bestCount, (unsigned long)best.count, (unsigned long)hotCount,
                  (unsigned long)dayCount, (unsigned long)weekCount, (unsigned long)feed.hot.posts.count,
                  (unsigned long)feed.topDay.posts.count, (unsigned long)feed.topWeek.posts.count);
        // An empty page would leave Home without a next page to load.
        return mixed.count > 0 ? mixed : best;
    }
}

// Fetches the lists that are running low. `group` is left once per list.
static void ApolloBHTRefill(ApolloBHTFeed *feed, ApolloBHTRequest request, dispatch_group_t group) {
    for (ApolloBHTSource *source in feed.sources) {
        NSMutableDictionary *parameters;
        @synchronized (feed) {
            if (source.loading || source.posts.count >= kApolloBHTRefillBelow) continue;
            if (source.started && source.after.length == 0) continue;  // read to its end
            parameters = [source.parameters mutableCopy];
            if (source.after.length > 0) parameters[@"after"] = source.after;
            source.loading = YES;
        }
        dispatch_group_enter(group);
        request(source.path, parameters, ^(NSArray *items, RDKPagination *next, NSError *error) {
            @synchronized (feed) {
                source.loading = NO;
                if (error || ![items isKindOfClass:NSArray.class]) {
                    // Tried again with the next page.
                    ApolloLog(@"[BestHotTop] %@ failed: %@ %ld", source.name, error.domain ?: @"no posts", (long)error.code);
                } else {
                    source.started = YES;
                    source.after = [next respondsToSelector:@selector(after)] ? next.after : nil;
                    [source.posts addObjectsFromArray:items];
                    ApolloLog(@"[BestHotTop] %@: %lu posts", source.name, (unsigned long)items.count);
                }
            }
            dispatch_group_leave(group);
        });
    }
}

// Keep after ApolloHideReadLocally.xm in the Makefile, so this hook runs first
// and each list comes back with the read filter already applied.
%hook RDKClient

- (id)listingTaskWithPath:(NSString *)path parameters:(id)parameters pagination:(RDKPagination *)pagination completion:(id)completion {
    if (!completion || !pagination || !ApolloBHTIsHomeBest(path) ||
        [[NSUserDefaults standardUserDefaults] boolForKey:UDKeyHomeFeedForYou]) return %orig;

    BOOL firstPage = pagination.after.length == 0;
    ApolloBHTFeed *feed;
    NSMapTable *feeds = ApolloBHTFeeds();
    @synchronized (feeds) {
        feed = firstPage ? nil : [feeds objectForKey:self];
        if (!feed) {
            feed = [ApolloBHTFeed new];
            [feeds setObject:feed forKey:self];
        }
    }

    ApolloBHTCompletion original = completion;
    dispatch_group_t others = dispatch_group_create();
    ApolloBHTCompletion mixed = ^(NSArray *items, RDKPagination *next, NSError *error) {
        if (error || ![items isKindOfClass:NSArray.class] || items.count == 0) {
            original(items, next, error);
            return;
        }
        __block BOOL delivered = NO;  // main thread only
        dispatch_block_t deliver = ^{
            if (delivered) return;
            delivered = YES;
            original(ApolloBHTMix(feed, items), next, nil);
        };
        dispatch_group_notify(others, dispatch_get_main_queue(), deliver);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kApolloBHTPatience * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), deliver);
    };
    ApolloBHTRefill(feed, ^id(NSString *otherPath, NSDictionary *otherParameters, ApolloBHTCompletion otherCompletion) {
        return %orig(otherPath, otherParameters, nil, otherCompletion);
    }, others);
    return %orig(path, parameters, pagination, mixed);
}

%end

%ctor {
    %init;
    ApolloLog(@"[BestHotTop] module loaded");
}

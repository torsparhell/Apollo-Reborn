#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
__BEGIN_DECLS

// `links` (RDKLinks) without the posts the app or Reddit has marked read. Unlike
// a feed page's own filter this can return an empty array.
NSArray *ApolloHideReadUnreadPosts(NSArray *links);

__END_DECLS
NS_ASSUME_NONNULL_END

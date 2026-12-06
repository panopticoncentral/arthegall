#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
void AGInitSocket(void);
NSData * _Nullable AGPost(NSString *socketPath, NSData *body, NSError **error);
NS_ASSUME_NONNULL_END

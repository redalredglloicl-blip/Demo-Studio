#import <UIKit/UIKit.h>
NS_ASSUME_NONNULL_BEGIN
UIViewController *ZSAccountController(void);
NSString *ZSAccountSubtitle(void);
BOOL ZSAccountIsSignedIn(void);
BOOL ZSAccountIsGuest(void);
BOOL ZSAccountHasAccess(void);
UIViewController *ZSAccountGateController(void (^completion)(void));
NS_ASSUME_NONNULL_END

#import <UIKit/UIKit.h>
NS_ASSUME_NONNULL_BEGIN
UIViewController *ZSAccountController(void);
NSString *ZSAccountSubtitle(void);
BOOL ZSAccountIsSignedIn(void);
BOOL ZSAccountIsGuest(void);
BOOL ZSAccountHasAccess(void);
UIViewController *ZSAccountGateController(void (^completion)(void));
// Build 91: establish/refresh the Firebase session for the current Google
// or guest state (migration via refreshed Google id_token, anonymous guest,
// or Firebase refresh). No-op when Firebase config is empty.
void ZSAccountFirebaseBootstrap(void (^_Nullable done)(BOOL ok));
NS_ASSUME_NONNULL_END

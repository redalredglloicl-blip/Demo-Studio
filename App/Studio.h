#import <UIKit/UIKit.h>
UIViewController *TMCStudioHome(void);
#if TARGET_OS_SIMULATOR
UIViewController *TMCStudioSettingsRegression(void);
UIViewController *TMCStudioFileActionsRegression(void);
UIViewController *TMCStudioEditorRegression(void);
UIViewController *TMCStudioDiagnosticJumpRegression(void);
UIViewController *TMCStudioBuildPreferencesRegression(void);
UIViewController *TMCStudioProjectSettingsRegression(void);
UIViewController *TMCStudioRepairRegression(void);
#endif

#if TARGET_OS_SIMULATOR
UIViewController *TMCMaintenanceRegression(void);
#endif

UIViewController *TMCStudioRoot(void);

UIViewController *TMCStudioSDKRegression(void);

BOOL TMCStudioResumeBuild(NSString *root,UINavigationController *navigation);

/// Build 98 pre-build structural diagnostics (file/line/reason, Arabic).
NSArray<NSDictionary *> *TMCPreBuildDiagnostics(NSString *root);

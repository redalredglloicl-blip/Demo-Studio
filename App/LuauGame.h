#import <UIKit/UIKit.h>
@interface LuauGameViewController : UIViewController
@property (nonatomic, copy) NSString *projectPath;
@property (nonatomic, copy) void (^logHandler)(NSString *line);
@property (nonatomic, readonly) double currentFPS;
// When YES (set before the view loads, e.g. by the Studio live preview),
// viewDidLoad does NOT start the game: no script runs and no sound plays
// until startGame is called. Default NO = generated apps start as before.
@property (nonatomic) BOOL deferStart;
// Studio preview: Game.label (game name) is not shown.
@property (nonatomic) BOOL previewMode;
@property (nonatomic) NSInteger targetFPS; // 30/60/120, 0 = default
// Build 96: real loading tied to the game. Progress 0..1 with a stage
// label while project assets are warmed, then the scene/script builds;
// the update loop and queued sounds start only after completion(YES).
@property (nonatomic, copy) void (^loadProgressHandler)(double progress, NSString *stage);
- (BOOL)reloadGame;
- (void)startGame;
- (void)startGameWithCompletion:(void (^)(BOOL ok))completion;
- (void)reloadGameWithCompletion:(void (^)(BOOL ok))completion;
- (void)setPaused:(BOOL)paused;
@end

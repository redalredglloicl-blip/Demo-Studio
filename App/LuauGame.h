#import <UIKit/UIKit.h>
@interface LuauGameViewController : UIViewController
@property (nonatomic, copy) NSString *projectPath;
@property (nonatomic, copy) void (^logHandler)(NSString *line);
@property (nonatomic, readonly) double currentFPS;
- (void)reloadGame;
- (void)setPaused:(BOOL)paused;
@end

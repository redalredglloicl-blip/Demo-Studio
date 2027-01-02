#import <UIKit/UIKit.h>
NS_ASSUME_NONNULL_BEGIN
extern NSString * const ZSThemeChangedNotification;
@interface ZSTheme : NSObject
+ (UIColor *)accentColor;
+ (UIColor *)backgroundColor;
+ (UIColor *)cardColor;
+ (void)setAccentColor:(UIColor *)color;
+ (NSInteger)appearanceMode; // 0 auto, 1 dark, 2 light
+ (void)setAppearanceMode:(NSInteger)mode;
+ (UIUserInterfaceStyle)interfaceStyle;
+ (void)applyToViewController:(UIViewController *)vc;
+ (void)applyGlobally;
+ (UIColor *)colorForKey:(NSString *)key;
+ (UIColor *)colorForFileExtension:(NSString *)ext;
+ (NSString *)symbolForFileName:(NSString *)name isDirectory:(BOOL)isDirectory;
+ (CGFloat)iconTileSize;      // standard icon tile, every screen
+ (CGFloat)fileIconTileSize;  // file-list tile, slightly smaller
+ (void)styleIconView:(UIImageView *)imageView color:(UIColor *)color;
+ (void)styleIconView:(UIImageView *)imageView color:(UIColor *)color size:(CGFloat)size;
+ (void)solidFillView:(UIView *)view colors:(NSArray<UIColor *> *)colors;
+ (UIImage *)avatarImageForName:(NSString *)name size:(CGFloat)size;
+ (void)playCompletionFeedback;
+ (void)animateProjectOpenInNavigationController:(UINavigationController *)nav;
// Horizontally swipeable toolbar: buttons keep their own actions/menus,
// the row scrolls by finger inside the toolbar itself.
+ (UIBarButtonItem *)scrollableToolbarItemWithButtons:(NSArray<UIButton *> *)buttons visibleWidth:(CGFloat)visibleWidth;
+ (void)configureHorizontalToolbarScrollView:(UIScrollView *)scrollView;
@end
NS_ASSUME_NONNULL_END

#import "ZSTheme.h"
#import <AudioToolbox/AudioToolbox.h>
NSString * const ZSThemeChangedNotification = @"ZSThemeChangedNotification";
static NSString * const kAccent = @"ZSAccentColorRGBA";
static NSString * const kMode = @"ZSAppearanceMode";
@implementation ZSTheme
+ (UIColor *)accentColor {
    NSArray *rgba = [NSUserDefaults.standardUserDefaults arrayForKey:kAccent];
    if (rgba.count == 4) return [UIColor colorWithRed:[rgba[0] doubleValue] green:[rgba[1] doubleValue] blue:[rgba[2] doubleValue] alpha:[rgba[3] doubleValue]];
    return [UIColor colorWithRed:0.35 green:0.45 blue:1.0 alpha:1];
}
+ (void)setAccentColor:(UIColor *)color {
    CGFloat r=0,g=0,b=0,a=1; [color getRed:&r green:&g blue:&b alpha:&a];
    [NSUserDefaults.standardUserDefaults setObject:@[@(r),@(g),@(b),@(a)] forKey:kAccent];
    [self applyGlobally];
    [NSNotificationCenter.defaultCenter postNotificationName:ZSThemeChangedNotification object:nil];
}
+ (NSInteger)appearanceMode { return [NSUserDefaults.standardUserDefaults integerForKey:kMode]; }
+ (void)setAppearanceMode:(NSInteger)mode {
    [NSUserDefaults.standardUserDefaults setInteger:mode forKey:kMode];
    [self applyGlobally];
    [NSNotificationCenter.defaultCenter postNotificationName:ZSThemeChangedNotification object:nil];
}
+ (UIUserInterfaceStyle)interfaceStyle {
    NSInteger m = [self appearanceMode];
    return m == 1 ? UIUserInterfaceStyleDark : (m == 2 ? UIUserInterfaceStyleLight : UIUserInterfaceStyleUnspecified);
}
+ (void)applyToViewController:(UIViewController *)vc {
    UIUserInterfaceStyle style = [self interfaceStyle];
    vc.overrideUserInterfaceStyle = style;
    vc.navigationController.overrideUserInterfaceStyle = style;
    vc.view.window.overrideUserInterfaceStyle = style;
    vc.view.tintColor = [self accentColor];
    vc.navigationController.navigationBar.tintColor = [self accentColor];
    vc.tabBarController.tabBar.tintColor = [self accentColor];
}
+ (void)applyGlobally {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIWindowScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *window in scene.windows) {
                window.overrideUserInterfaceStyle = [self interfaceStyle];
                window.tintColor = [self accentColor];
                window.rootViewController.overrideUserInterfaceStyle = [self interfaceStyle];
                if ([window.rootViewController isKindOfClass:UITabBarController.class])
                    ((UITabBarController *)window.rootViewController).tabBar.tintColor = [self accentColor];
            }
        }
    });
}
+ (NSArray<UIColor *> *)palette {
    static NSArray *p; static dispatch_once_t once; dispatch_once(&once, ^{
        p = @[UIColor.systemBlueColor, UIColor.systemPurpleColor, UIColor.systemPinkColor,
              UIColor.systemOrangeColor, UIColor.systemGreenColor, UIColor.systemTealColor,
              UIColor.systemIndigoColor, UIColor.systemRedColor, UIColor.systemMintColor,
              UIColor.systemBrownColor];
    }); return p;
}
+ (UIColor *)colorForKey:(NSString *)key {
    NSUInteger hash = 5381; for (NSUInteger i=0;i<key.length;i++) hash = hash*33 + [key characterAtIndex:i];
    return [self palette][hash % [self palette].count];
}
+ (UIColor *)colorForFileExtension:(NSString *)ext {
    ext = ext.lowercaseString;
    if ([@[@"swift"] containsObject:ext]) return UIColor.systemOrangeColor;
    if ([@[@"m",@"mm",@"h",@"hpp",@"c",@"cpp",@"cc",@"xm",@"x"] containsObject:ext]) return UIColor.systemBlueColor;
    if ([@[@"js",@"mjs",@"ts"] containsObject:ext]) return UIColor.systemYellowColor;
    if ([@[@"json",@"plist",@"xml"] containsObject:ext]) return UIColor.systemPurpleColor;
    if ([@[@"png",@"jpg",@"jpeg",@"gif",@"webp",@"heic"] containsObject:ext]) return UIColor.systemPinkColor;
    if ([@[@"zip",@"ipa",@"deb",@"dylib",@"a",@"framework"] containsObject:ext]) return UIColor.systemIndigoColor;
    if ([@[@"md",@"txt"] containsObject:ext]) return UIColor.systemTealColor;
    if ([@[@"html",@"css"] containsObject:ext]) return UIColor.systemRedColor;
    if ([@[@"sh",@"py",@"rb",@"pl"] containsObject:ext]) return UIColor.systemGreenColor;
    return [self accentColor];
}
+ (void)styleIconView:(UIImageView *)imageView color:(UIColor *)color {
    imageView.tintColor = color;
    imageView.backgroundColor = [color colorWithAlphaComponent:0.16];
    imageView.layer.cornerRadius = 8;
    imageView.clipsToBounds = YES;
    imageView.contentMode = UIViewContentModeCenter;
}
+ (void)addGradientToView:(UIView *)view colors:(NSArray<UIColor *> *)colors {
    for (CALayer *layer in [view.layer.sublayers copy])
        if ([layer.name isEqual:@"ZSThemeGradient"]) [layer removeFromSuperlayer];
    CAGradientLayer *gradient = [CAGradientLayer layer];
    gradient.name = @"ZSThemeGradient";
    gradient.frame = view.bounds;
    NSMutableArray *cg = [NSMutableArray array];
    for (UIColor *c in colors) [cg addObject:(id)c.CGColor];
    gradient.colors = cg;
    gradient.startPoint = CGPointMake(0, 0); gradient.endPoint = CGPointMake(1, 1);
    gradient.cornerRadius = view.layer.cornerRadius;
    [view.layer insertSublayer:gradient atIndex:0];
}
+ (UIImage *)avatarImageForName:(NSString *)name size:(CGFloat)size {
    UIColor *color = [self colorForKey:name ?: @""];
    NSString *letter = name.length ? [[name substringToIndex:1] uppercaseString] : @"Z";
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(size, size)];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [color setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0,0,size,size) cornerRadius:size*0.28] fill];
        NSDictionary *attrs = @{NSFontAttributeName:[UIFont systemFontOfSize:size*0.48 weight:UIFontWeightBold],
                                NSForegroundColorAttributeName:UIColor.whiteColor};
        CGSize textSize = [letter sizeWithAttributes:attrs];
        [letter drawAtPoint:CGPointMake((size-textSize.width)/2, (size-textSize.height)/2) withAttributes:attrs];
    }];
}
+ (void)playCompletionFeedback {
    UINotificationFeedbackGenerator *gen = [UINotificationFeedbackGenerator new];
    [gen notificationOccurred:UINotificationFeedbackTypeSuccess];
    AudioServicesPlaySystemSound(1001);
}
@end

@interface ZSAppearanceViewController : UITableViewController <UIColorPickerViewControllerDelegate>
@end
@implementation ZSAppearanceViewController
- (void)viewDidLoad {
    [super viewDidLoad]; self.title = @"المظهر والألوان";
    [ZSTheme applyToViewController:self];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)t { return 3; }
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return s == 0 ? 3 : 1; }
- (NSString *)tableView:(UITableView *)t titleForHeaderInSection:(NSInteger)s {
    return @[@"الوضع", @"لون التطبيق", @"معاينة"][s];
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.textLabel.font = [UIFont systemFontOfSize:17];
    if (i.section == 0) {
        c.textLabel.text = @[@"تلقائي", @"داكن", @"فاتح"][i.row];
        c.imageView.image = [UIImage systemImageNamed:@[@"circle.lefthalf.filled", @"moon.fill", @"sun.max.fill"][i.row]];
        [ZSTheme styleIconView:c.imageView color:[ZSTheme colorForKey:c.textLabel.text]];
        c.accessoryType = [ZSTheme appearanceMode] == i.row ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    } else if (i.section == 1) {
        c.textLabel.text = @"اختر أي لون";
        c.imageView.image = [UIImage systemImageNamed:@"paintpalette.fill"];
        [ZSTheme styleIconView:c.imageView color:[ZSTheme accentColor]];
        UIColorWell *well = [[UIColorWell alloc] initWithFrame:CGRectMake(0,0,44,32)];
        well.selectedColor = [ZSTheme accentColor]; well.supportsAlpha = NO;
        [well addTarget:self action:@selector(colorWellChanged:) forControlEvents:UIControlEventValueChanged];
        c.accessoryView = well;
    } else {
        c.textLabel.text = @"Zenith Studio";
        c.textLabel.textColor = [ZSTheme accentColor];
        c.textLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
        c.imageView.image = [ZSTheme avatarImageForName:@"Zenith Studio" size:36];
        c.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return c;
}
- (void)colorWellChanged:(UIColorWell *)well {
    if (well.selectedColor) [ZSTheme setAccentColor:well.selectedColor];
    [self.tableView reloadData];
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i {
    [t deselectRowAtIndexPath:i animated:YES];
    if (i.section == 0) { [ZSTheme setAppearanceMode:i.row]; [self.tableView reloadData]; }
    else if (i.section == 1) {
        UIColorPickerViewController *picker = [UIColorPickerViewController new];
        picker.selectedColor = [ZSTheme accentColor]; picker.supportsAlpha = NO; picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    }
}
- (void)colorPickerViewControllerDidSelectColor:(UIColorPickerViewController *)picker {
    [ZSTheme setAccentColor:picker.selectedColor];
    [self.tableView reloadData];
}
@end
UIViewController *ZSAppearanceController(void) {
    return [[ZSAppearanceViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
}

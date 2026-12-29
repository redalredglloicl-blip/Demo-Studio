#import "ZSTheme.h"
#import <AudioToolbox/AudioToolbox.h>
#import <stdlib.h>
NSString * const ZSThemeChangedNotification = @"ZSThemeChangedNotification";
static NSString * const kAccent = @"ZSAccentColorRGBA";
static NSString * const kMode = @"ZSAppearanceMode";
@implementation ZSTheme
+ (UIColor *)accentColor {
    NSArray *rgba = [NSUserDefaults.standardUserDefaults arrayForKey:kAccent];
    CGFloat r=0.35,g=0.45,b=1.0;
    if (rgba.count == 4) { r=[rgba[0] doubleValue]; g=[rgba[1] doubleValue]; b=[rgba[2] doubleValue]; }
    // Safety: a near-white/near-black accent made text/icons invisible on
    // the matching background (blank white/black screen). Pull extreme
    // luminance back into a visible range while keeping the chosen hue.
    CGFloat lum = 0.2126*r + 0.7152*g + 0.0722*b;
    if (lum > 0.85) { CGFloat f = 0.85/lum; r*=f; g*=f; b*=f; }
    else if (lum < 0.12) { CGFloat f = (0.12-lum); r+=f; g+=f; b+=f; }
    return [UIColor colorWithRed:MIN(r,1) green:MIN(g,1) blue:MIN(b,1) alpha:1];
}
// Build 91: the app color recolors ONLY the tab bar icons. Every other
// icon keeps its original color, so nothing outside the tab bar may
// inherit the accent tint. This is the original window tint from
// main.m, restored wherever the accent used to be pushed.
+ (UIColor *)neutralTintColor {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *trait) {
        return trait.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithRed:0.789 green:0.789 blue:0.789 alpha:1]
            : [UIColor colorWithRed:0.322 green:0.322 blue:0.322 alpha:1];
    }];
}
// One icon geometry everywhere: standard tile 52 (was 44), file tile
// 44 (was 36, still slightly smaller than standard, as before).
+ (CGFloat)iconTileSize { return 52; }
+ (CGFloat)fileIconTileSize { return 44; }
+ (UIColor *)backgroundColor {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return traits.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithRed:0x20/255.0 green:0x20/255.0 blue:0x23/255.0 alpha:1]
            : [UIColor colorWithRed:0xf2/255.0 green:0xf2/255.0 blue:0xf7/255.0 alpha:1];
    }];
}
+ (UIColor *)cardColor {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return traits.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithRed:0x2e/255.0 green:0x2e/255.0 blue:0x31/255.0 alpha:1]
            : UIColor.whiteColor;
    }];
}
+ (void)setAccentColor:(UIColor *)color {
    CGFloat r=0,g=0,b=0,a=1; [color getRed:&r green:&g blue:&b alpha:&a];
    [NSUserDefaults.standardUserDefaults setObject:@[@(r),@(g),@(b),@(a)] forKey:kAccent];
    [self applyGlobally];
    [NSNotificationCenter.defaultCenter postNotificationName:ZSThemeChangedNotification object:nil];
}
+ (NSInteger)appearanceMode {
    if ([NSUserDefaults.standardUserDefaults objectForKey:kMode]) return [NSUserDefaults.standardUserDefaults integerForKey:kMode];
    NSInteger legacy = [NSUserDefaults.standardUserDefaults integerForKey:@"StudioTheme"];
    return legacy == 1 ? 1 : (legacy == 2 ? 2 : 0);
}
+ (void)setAppearanceMode:(NSInteger)mode {
    [NSUserDefaults.standardUserDefaults setInteger:mode forKey:kMode];
    [NSUserDefaults.standardUserDefaults setInteger:mode forKey:@"StudioTheme"];
    [self applyGlobally];
    [NSNotificationCenter.defaultCenter postNotificationName:ZSThemeChangedNotification object:nil];
}
+ (UIUserInterfaceStyle)interfaceStyle {
    NSInteger m = [self appearanceMode];
    return m == 1 ? UIUserInterfaceStyleDark : (m == 2 ? UIUserInterfaceStyleLight : UIUserInterfaceStyleUnspecified);
}
+ (void)applyToViewController:(UIViewController *)vc {
    // Build 88: back to the build-85-proven launch behaviour. Forcing
    // vc.view.backgroundColor on container VCs (tab/nav, build 86) and
    // walking every VC's .view unguarded (build 87) blanked the entry
    // screen black. Only table VCs get the natural-dark table background;
    // containers keep UIKit's own background.
    UIUserInterfaceStyle style = [self interfaceStyle];
    vc.overrideUserInterfaceStyle = style;
    vc.navigationController.overrideUserInterfaceStyle = style;
    if (vc.isViewLoaded) {
        vc.view.window.overrideUserInterfaceStyle = style;
        vc.view.tintColor = [self neutralTintColor];
        if ([vc isKindOfClass:UITableViewController.class])
            ((UITableViewController *)vc).tableView.backgroundColor = [self backgroundColor];
    }
    // Navigation-bar icons keep their original label color; only the
    // tab bar icons follow the app color.
    vc.navigationController.navigationBar.tintColor = UIColor.labelColor;
    vc.tabBarController.tabBar.tintColor = [self accentColor];
}
+ (void)applyToHierarchy:(UIViewController *)vc visited:(NSMutableSet *)visited {
    if (!vc || [visited containsObject:vc]) return;
    [visited addObject:vc];
    vc.overrideUserInterfaceStyle = [self interfaceStyle];
    if (vc.isViewLoaded) {
        vc.view.tintColor = [self neutralTintColor];
        if ([vc isKindOfClass:UITableViewController.class])
            ((UITableViewController *)vc).tableView.backgroundColor = [self backgroundColor];
        [self tintSubviews:vc.view];
    }
    if ([vc isKindOfClass:UINavigationController.class]) {
        UINavigationController *nav = (id)vc;
        nav.navigationBar.tintColor = UIColor.labelColor;
        nav.toolbar.tintColor = UIColor.labelColor;
        for (UIViewController *child in nav.viewControllers) [self applyToHierarchy:child visited:visited];
    }
    if ([vc isKindOfClass:UITabBarController.class]) {
        UITabBarController *tabs = (id)vc;
        tabs.tabBar.tintColor = [self accentColor];
        tabs.tabBar.unselectedItemTintColor = UIColor.secondaryLabelColor;
        for (UIViewController *child in tabs.viewControllers) [self applyToHierarchy:child visited:visited];
    }
    for (UIViewController *child in vc.childViewControllers) [self applyToHierarchy:child visited:visited];
    if (vc.presentedViewController) [self applyToHierarchy:vc.presentedViewController visited:visited];
}
+ (void)tintSubviews:(UIView *)view {
    for (UIView *sub in view.subviews) {
        // Build 91: never push the accent tint into subviews. Doing so
        // recolored every icon (white tile glyphs included); icons keep
        // the original color they were created with. Only accent text
        // (tag 8201) and card backgrounds are refreshed here.
        if ([sub isKindOfClass:UILabel.class] && sub.tag == 8201)
            ((UILabel *)sub).textColor = [self accentColor];
        if ([sub isKindOfClass:UITableViewCell.class])
            ((UITableViewCell *)sub).backgroundColor = [self cardColor];
        [self tintSubviews:sub];
    }
}
+ (void)applyGlobally {
    // Build-85-proven: coalesced async, no UIAppearance proxy (build 86
    // proxy repainted every table/collection at once), no unguarded
    // .view access forcing off-screen tabs to load (build 87).
    static NSUInteger generation = 0;
    NSUInteger mine = ++generation;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (mine != generation) return;
        for (UIWindowScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *window in scene.windows) {
                window.overrideUserInterfaceStyle = [self interfaceStyle];
                window.backgroundColor = [self backgroundColor];
                window.tintColor = [self neutralTintColor];
                [self applyToHierarchy:window.rootViewController visited:[NSMutableSet set]];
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
    return UIColor.systemGrayColor;
}
+ (NSString *)symbolForFileName:(NSString *)name isDirectory:(BOOL)isDirectory {
    if (isDirectory) return @"folder.fill";
    NSString *ext = name.pathExtension.lowercaseString;
    NSString *lower = name.lowercaseString;
    if ([lower isEqual:@"makefile"] || [lower isEqual:@"cmakelists.txt"]) return @"hammer.fill";
    if ([lower hasPrefix:@".git"]) return @"point.3.connected.trianglepath.dotted";
    NSDictionary *map = @{
        @"png":@"photo.fill", @"jpg":@"photo.fill", @"jpeg":@"photo.fill", @"gif":@"photo.fill",
        @"webp":@"photo.fill", @"heic":@"photo.fill", @"svg":@"photo.fill", @"bmp":@"photo.fill",
        @"swift":@"swift", @"m":@"chevron.left.forwardslash.chevron.right",
        @"mm":@"chevron.left.forwardslash.chevron.right", @"xm":@"chevron.left.forwardslash.chevron.right",
        @"x":@"chevron.left.forwardslash.chevron.right",
        @"h":@"h.square.fill", @"hpp":@"h.square.fill", @"hh":@"h.square.fill",
        @"c":@"c.square.fill", @"cpp":@"c.square.fill", @"cc":@"c.square.fill", @"cxx":@"c.square.fill",
        @"js":@"j.square.fill", @"mjs":@"j.square.fill", @"ts":@"t.square.fill",
        @"json":@"curlybraces.square.fill", @"plist":@"list.bullet.rectangle.fill",
        @"xml":@"chevron.left.forwardslash.chevron.right", @"html":@"globe", @"css":@"paintbrush.fill",
        @"md":@"doc.richtext.fill", @"txt":@"doc.text.fill", @"rtf":@"doc.richtext.fill",
        @"dylib":@"shippingbox.fill", @"framework":@"shippingbox.fill", @"a":@"shippingbox.fill",
        @"deb":@"shippingbox.fill", @"o":@"shippingbox.fill",
        @"ipa":@"app.fill", @"zip":@"archivebox.fill", @"tar":@"archivebox.fill",
        @"gz":@"archivebox.fill", @"xz":@"archivebox.fill", @"7z":@"archivebox.fill", @"rar":@"archivebox.fill",
        @"mp3":@"music.note", @"wav":@"waveform", @"m4a":@"music.note", @"aac":@"music.note", @"ogg":@"music.note",
        @"mp4":@"play.rectangle.fill", @"mov":@"play.rectangle.fill", @"mkv":@"play.rectangle.fill", @"avi":@"play.rectangle.fill",
        @"pdf":@"doc.fill", @"sh":@"terminal.fill", @"py":@"terminal.fill", @"rb":@"terminal.fill",
        @"entitlements":@"lock.shield.fill", @"cer":@"lock.shield.fill", @"p12":@"lock.shield.fill",
        @"mobileprovision":@"lock.shield.fill", @"ttf":@"textformat", @"otf":@"textformat",
        @"car":@"photo.stack.fill", @"storyboard":@"rectangle.3.group.fill", @"xib":@"rectangle.3.group.fill",
        @"strings":@"character.book.closed.fill", @"db":@"cylinder.fill", @"sqlite":@"cylinder.fill",
    };
    return map[ext] ?: @"doc.fill";
}
+ (void)styleIconView:(UIImageView *)imageView color:(UIColor *)color {
    [self styleIconView:imageView color:color size:[self iconTileSize]];
}
+ (void)styleIconView:(UIImageView *)imageView color:(UIColor *)color size:(CGFloat)size {
    // iOS Settings style: white glyph in solid colored rounded square,
    // exactly size x size everywhere (no stretched wide/tall tiles).
    imageView.tintColor = UIColor.whiteColor;
    imageView.backgroundColor = color;
    imageView.layer.cornerRadius = size * 0.26;
    imageView.layer.cornerCurve = kCACornerCurveContinuous;
    imageView.clipsToBounds = YES;
    imageView.contentMode = UIViewContentModeCenter;
    if (imageView.image && imageView.image.isSymbolImage) {
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:size*0.50 weight:UIImageSymbolWeightSemibold];
        UIImage *configured = [imageView.image imageByApplyingSymbolConfiguration:config];
        if (configured) imageView.image = [configured imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    }
    BOOL hasW = NO, hasH = NO;
    for (NSLayoutConstraint *c in imageView.constraints) {
        if (c.firstAttribute == NSLayoutAttributeWidth && c.secondItem == nil) { c.constant = size; hasW = YES; }
        if (c.firstAttribute == NSLayoutAttributeHeight && c.secondItem == nil) { c.constant = size; hasH = YES; }
    }
    if (!hasW) [imageView.widthAnchor constraintEqualToConstant:size].active = YES;
    if (!hasH) [imageView.heightAnchor constraintEqualToConstant:size].active = YES;
}
+ (void)solidFillView:(UIView *)view colors:(NSArray<UIColor *> *)colors {
    // No gradients (user order): solid accent-tinted fill only.
    for (CALayer *layer in [view.layer.sublayers copy])
        if ([layer.name isEqual:@"ZSSolidFill"]) [layer removeFromSuperlayer];
    view.backgroundColor = colors.firstObject ?: UIColor.systemBlueColor;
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
+ (void)animateProjectOpenInNavigationController:(UINavigationController *)nav {
    if (!nav || UIAccessibilityIsReduceMotionEnabled()) return;
    CATransition *transition = [CATransition animation];
    transition.duration = 0.38;
    transition.type = kCATransitionFade;
    transition.subtype = kCATransitionFromRight;
    transition.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [nav.view.layer addAnimation:transition forKey:@"ZSProjectOpen"];
    CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    scale.fromValue = @0.97; scale.toValue = @1.0; scale.duration = 0.38;
    scale.timingFunction = transition.timingFunction;
    [nav.view.layer addAnimation:scale forKey:@"ZSProjectOpenScale"];
}
+ (void)playCompletionFeedback {
    UINotificationFeedbackGenerator *gen = [UINotificationFeedbackGenerator new];
    [gen notificationOccurred:UINotificationFeedbackTypeSuccess];
    AudioServicesPlaySystemSound(1001);
}
@end

@interface ZSAppearanceViewController : UITableViewController <UIColorPickerViewControllerDelegate>
@property (nonatomic, strong) UIColor *pendingColor;
@end
static BOOL ZSAppearanceEnglish(void) {
    return [[NSUserDefaults.standardUserDefaults stringForKey:@"StudioLanguage"] isEqualToString:@"en"];
}
static NSString *ZSAppearanceLoc(NSString *arabic, NSString *english) {
    return ZSAppearanceEnglish() ? english : arabic;
}
@implementation ZSAppearanceViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZSAppearanceLoc(@"المظهر والألوان", @"Appearance & Colors");
    self.tableView.backgroundColor = [ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)t { return 3; }
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return s == 0 ? 3 : 1; }
- (NSString *)tableView:(UITableView *)t titleForHeaderInSection:(NSInteger)s { return nil; }
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.textLabel.font = [UIFont systemFontOfSize:17];
    if (i.section == 0) {
        c.textLabel.text = @[ZSAppearanceLoc(@"تلقائي", @"Automatic"),
                             ZSAppearanceLoc(@"داكن", @"Dark"),
                             ZSAppearanceLoc(@"فاتح", @"Light")][i.row];
        c.imageView.image = [UIImage systemImageNamed:@[@"circle.lefthalf.filled", @"moon.fill", @"sun.max.fill"][i.row]];
        [ZSTheme styleIconView:c.imageView color:[ZSTheme colorForKey:c.textLabel.text]];
        c.accessoryType = [ZSTheme appearanceMode] == i.row ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    } else if (i.section == 1) {
        c.textLabel.text = ZSAppearanceLoc(@"اختر أي لون", @"Pick Any Color");
        c.imageView.image = [UIImage systemImageNamed:@"paintpalette.fill"];
        [ZSTheme styleIconView:c.imageView color:[ZSTheme colorForKey:@"paintpalette"]];
        UIColorWell *well = [[UIColorWell alloc] initWithFrame:CGRectMake(0,0,44,32)];
        well.selectedColor = [ZSTheme accentColor]; well.supportsAlpha = NO;
        [well addTarget:self action:@selector(colorWellChanged:) forControlEvents:UIControlEventValueChanged];
        c.accessoryView = well;
    } else {
        c.textLabel.text = @"Demo Studio";
        c.textLabel.textColor = [ZSTheme accentColor];
        c.textLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
        c.imageView.image = [ZSTheme avatarImageForName:@"Demo Studio" size:[ZSTheme iconTileSize]];
        c.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return c;
}
// Appearance/color changes apply on relaunch only. Nothing is saved
// until the user confirms; cancelling reloads the picker from the
// still-current saved values, so the selection visibly reverts.
- (void)confirmRestartApplying:(void (^)(void))apply {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:ZSAppearanceLoc(@"يلزم إعادة تشغيل التطبيق لتطبيق التغيير",
                                                 @"Restart Required to Apply the Change")
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weak = self;
    [alert addAction:[UIAlertAction
        actionWithTitle:ZSAppearanceLoc(@"إلغاء", @"Cancel")
        style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
            weak.pendingColor = nil;
            [weak.tableView reloadData];
        }]];
    [alert addAction:[UIAlertAction
        actionWithTitle:ZSAppearanceLoc(@"إعادة التشغيل", @"Restart")
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            apply();
            [NSUserDefaults.standardUserDefaults synchronize];
            // iOS has no public self-restart API; closing is the
            // reliable way to make every screen rebuild with the
            // saved appearance/color on the next launch.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ exit(0); });
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (BOOL)color:(UIColor *)a equalsColor:(UIColor *)b {
    CGFloat ar=0,ag=0,ab=0,aa=0,br=0,bg=0,bb=0,ba=0;
    [a getRed:&ar green:&ag blue:&ab alpha:&aa];
    [b getRed:&br green:&bg blue:&bb alpha:&ba];
    return fabs(ar-br) < 0.001 && fabs(ag-bg) < 0.001 && fabs(ab-bb) < 0.001;
}
- (void)confirmColor:(UIColor *)color {
    if (!color || [self color:color equalsColor:[ZSTheme accentColor]]) {
        [self.tableView reloadData];
        return;
    }
    self.pendingColor = color;
    __weak typeof(self) weak = self;
    [self confirmRestartApplying:^{
        // Persist only; no live repaint before closing, so no
        // half-applied or blank screen can appear.
        CGFloat r=0,g=0,b=0,a=1;
        [weak.pendingColor getRed:&r green:&g blue:&b alpha:&a];
        [NSUserDefaults.standardUserDefaults setObject:@[@(r),@(g),@(b),@(a)]
                                                forKey:@"ZSAccentColorRGBA"];
    }];
}
- (void)colorWellChanged:(UIColorWell *)well {
    [self confirmColor:well.selectedColor];
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i {
    [t deselectRowAtIndexPath:i animated:YES];
    if (i.section == 0) {
        if ([ZSTheme appearanceMode] == i.row) return;
        NSInteger mode = i.row;
        [self confirmRestartApplying:^{
            [NSUserDefaults.standardUserDefaults setInteger:mode forKey:@"ZSAppearanceMode"];
            [NSUserDefaults.standardUserDefaults setInteger:mode forKey:@"StudioTheme"];
        }];
    } else if (i.section == 1) {
        UIColorPickerViewController *picker = [UIColorPickerViewController new];
        picker.selectedColor = [ZSTheme accentColor]; picker.supportsAlpha = NO; picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    }
}
- (void)colorPickerViewControllerDidSelectColor:(UIColorPickerViewController *)picker {
    // Track only; saving waits for finish + restart confirmation.
    self.pendingColor = picker.selectedColor;
}
- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)picker {
    [self confirmColor:picker.selectedColor ?: self.pendingColor];
}
@end
UIViewController *ZSAppearanceController(void) {
    return [[ZSAppearanceViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
}

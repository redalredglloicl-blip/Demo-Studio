#import "ZSAI.h"
#import "ZSTheme.h"
#import "Studio.h"
#import <Security/Security.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <CommonCrypto/CommonDigest.h>

// Demo Studio Build 102 — AI section.
// Honest limits: no bundled API key and no offline model. Every request
// needs the user's own key (Keychain) and an internet connection.

@class ZSAISettingsViewController;
@class ZSAIRootViewController;
@class ZSAIProjectPickerViewController;
@class ZSAIProjectFilePickerViewController;
@class ZSAIMessageCell;
@class ZSAITypingCell;

typedef void (^ZSAIReplyBlock)(NSString *_Nullable reply, NSString *_Nullable errorText);
typedef void (^ZSAIProjectBlock)(NSString *_Nullable path, NSString *_Nullable name);
typedef void (^ZSAIFileBlock)(NSString *relativePath);

@interface ZSAIChatViewController : UIViewController
    <UITableViewDataSource, UITableViewDelegate, UITextViewDelegate,
     PHPickerViewControllerDelegate, UIDocumentPickerDelegate,
     UIGestureRecognizerDelegate>
@property (nonatomic, copy) NSString *projectPath;
@property (nonatomic, copy) NSString *projectName;
@property (nonatomic, strong) NSMutableDictionary *group;
@property (nonatomic, strong) NSMutableDictionary *chat;
@property (nonatomic, assign) BOOL chatInserted;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UITextView *inputView;
@property (nonatomic, strong) UILabel *placeholderLabel;
@property (nonatomic, strong) UIButton *sendButton;
@property (nonatomic, strong) UISegmentedControl *modeControl; // 0 نفّذ, 1 اشرح بس
@property (nonatomic, strong) UIButton *projectChip;
@property (nonatomic, strong) UIView *attachmentBar;
@property (nonatomic, strong) UILabel *attachmentLabel;
@property (nonatomic, strong) UIView *emptyView;
@property (nonatomic, strong) NSLayoutConstraint *inputHeight;
@property (nonatomic, strong) NSLayoutConstraint *tableBottomToAttachment;
@property (nonatomic, strong) NSLayoutConstraint *tableBottomToInput;
@property (nonatomic, copy) NSString *pendingAttachmentName;
@property (nonatomic, copy) NSString *pendingAttachmentText;
@property (nonatomic, strong) NSData *pendingImageJPEG;
@property (nonatomic, assign) BOOL waiting;
@property (nonatomic, copy) NSString *streamFullText;
@property (nonatomic, assign) NSUInteger streamShown;
@property (nonatomic, strong) NSTimer *streamTimer;
@property (nonatomic, assign) NSInteger animateRow;
@property (nonatomic, strong) UIView *inputWrap;
@property (nonatomic, strong) UIView *inputBar;
@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) UIView *emptyCard;
@property (nonatomic, strong) UILabel *emptyHint;
@property (nonatomic, strong) NSArray<UIButton *> *emptySuggestions;
@property (nonatomic, assign) BOOL keyboardVisible;
@property (nonatomic, strong) UIStackView *emptyStack;
@property (nonatomic, assign) BOOL emptyAnimated;
@property (nonatomic, assign) BOOL sendWasEnabled;
- (instancetype)initWithProjectPath:(NSString *)projectPath projectName:(NSString *)projectName
                             chatId:(NSString *)chatId createNew:(BOOL)createNew;
@end


#pragma mark - Localization (inside ZSAI, StudioLanguage key)

static BOOL ZSAIIsEnglish(void) {
    return [[NSUserDefaults.standardUserDefaults stringForKey:@"StudioLanguage"] isEqual:@"en"];
}

// Every user-visible string in this file goes through here so the whole AI
// section is complete in Arabic and in English.
static NSString *ZSAILoc(NSString *arabic, NSString *english) {
    return ZSAIIsEnglish() ? english : arabic;
}

static UISemanticContentAttribute ZSAISemantic(void) {
    return ZSAIIsEnglish() ? UISemanticContentAttributeForceLeftToRight
                           : UISemanticContentAttributeForceRightToLeft;
}

// Stored defaults ("محادثة عامة" / "General chat") display in the current
// language; real project names are never touched.
static NSString *ZSAIDisplayGroupName(NSString *name) {
    if (!name.length || [name isEqual:@"محادثة عامة"] || [name isEqual:@"General chat"]) {
        return ZSAILoc(@"محادثة عامة", @"General chat");
    }
    return name;
}

#pragma mark - Glass / purple design (no gradients anywhere)

/// Vivid purple primary accent for the AI section (the app color).
static UIColor *ZSAIAccent(void) {
    return [UIColor colorWithRed:0.56 green:0.27 blue:0.96 alpha:1.0];
}

static const NSInteger ZSAIGlassTag = 9917;

/// Turns a plain container into a transparent frosted-glass surface: a blur
/// material pinned behind its existing/future content, hairline border and a
/// faint purple tint. The container itself stays unclipped so callers can
/// keep a soft shadow. Returns the glass view (tag ZSAIGlassTag).
static UIVisualEffectView *ZSAIApplyGlass(UIView *view, CGFloat cornerRadius) {
    UIVisualEffectView *existing = (UIVisualEffectView *)[view viewWithTag:ZSAIGlassTag];
    if ([existing isKindOfClass:UIVisualEffectView.class]) return existing;
    view.backgroundColor = UIColor.clearColor;
    view.layer.cornerRadius = cornerRadius;
    view.layer.cornerCurve = kCACornerCurveContinuous;
    UIVisualEffectView *glass = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
    glass.tag = ZSAIGlassTag;
    glass.translatesAutoresizingMaskIntoConstraints = NO;
    glass.userInteractionEnabled = NO;
    glass.clipsToBounds = YES;
    glass.layer.cornerRadius = cornerRadius;
    glass.layer.cornerCurve = kCACornerCurveContinuous;
    glass.layer.borderWidth = 1;
    glass.layer.borderColor = [UIColor.separatorColor colorWithAlphaComponent:0.55].CGColor;
    UIView *tint = [UIView new];
    tint.backgroundColor = [ZSAIAccent() colorWithAlphaComponent:0.05];
    tint.translatesAutoresizingMaskIntoConstraints = NO;
    tint.userInteractionEnabled = NO;
    [glass.contentView addSubview:tint];
    [view insertSubview:glass atIndex:0];
    [NSLayoutConstraint activateConstraints:@[
        [glass.topAnchor constraintEqualToAnchor:view.topAnchor],
        [glass.leadingAnchor constraintEqualToAnchor:view.leadingAnchor],
        [glass.trailingAnchor constraintEqualToAnchor:view.trailingAnchor],
        [glass.bottomAnchor constraintEqualToAnchor:view.bottomAnchor],
        [tint.topAnchor constraintEqualToAnchor:glass.contentView.topAnchor],
        [tint.leadingAnchor constraintEqualToAnchor:glass.contentView.leadingAnchor],
        [tint.trailingAnchor constraintEqualToAnchor:glass.contentView.trailingAnchor],
        [tint.bottomAnchor constraintEqualToAnchor:glass.contentView.bottomAnchor],
    ]];
    return glass;
}

static void ZSAIApplySoftShadow(UIView *view) {
    view.layer.shadowColor = UIColor.blackColor.CGColor;
    view.layer.shadowOpacity = 0.12;
    view.layer.shadowRadius = 18;
    view.layer.shadowOffset = CGSizeMake(0, 6);
}

/// Two soft solid-color circles behind the glass so the blur has something
/// to refract (solid translucent color only — no gradients).
static void ZSAIAddAmbientGlow(UIView *view) {
    UIView *purple = [UIView new];
    purple.backgroundColor = [ZSAIAccent() colorWithAlphaComponent:0.14];
    purple.layer.cornerRadius = 150;
    purple.userInteractionEnabled = NO;
    purple.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *violet = [UIView new];
    violet.backgroundColor = [[UIColor colorWithRed:0.30 green:0.45 blue:1.0 alpha:1.0]
                              colorWithAlphaComponent:0.10];
    violet.layer.cornerRadius = 130;
    violet.userInteractionEnabled = NO;
    violet.translatesAutoresizingMaskIntoConstraints = NO;
    [view insertSubview:purple atIndex:0];
    [view insertSubview:violet atIndex:0];
    [NSLayoutConstraint activateConstraints:@[
        [purple.widthAnchor constraintEqualToConstant:300],
        [purple.heightAnchor constraintEqualToConstant:300],
        [purple.topAnchor constraintEqualToAnchor:view.topAnchor constant:-130],
        [purple.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:90],
        [violet.widthAnchor constraintEqualToConstant:260],
        [violet.heightAnchor constraintEqualToConstant:260],
        [violet.bottomAnchor constraintEqualToAnchor:view.bottomAnchor constant:120],
        [violet.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:-100],
    ]];
}

/// Transparent glass navigation bar for this screen only.
static void ZSAIApplyGlassNavBar(UIViewController *vc) {
    UINavigationBarAppearance *appearance = [UINavigationBarAppearance new];
    [appearance configureWithDefaultBackground];
    appearance.backgroundEffect = [UIBlurEffect effectWithStyle:
                                   UIBlurEffectStyleSystemUltraThinMaterial];
    appearance.backgroundColor = [UIColor.systemBackgroundColor colorWithAlphaComponent:0.35];
    appearance.shadowColor = UIColor.clearColor;
    vc.navigationItem.standardAppearance = appearance;
    vc.navigationItem.scrollEdgeAppearance = appearance;
    vc.navigationItem.compactAppearance = appearance;
}

/// Ambient glow behind a grouped table + translucent cells = glass list.
static void ZSAIApplyTableGlass(UITableViewController *vc) {
    UIView *background = [UIView new];
    background.backgroundColor = ZSTheme.backgroundColor;
    background.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    ZSAIAddAmbientGlow(background);
    vc.tableView.backgroundView = background;
    vc.tableView.backgroundColor = UIColor.clearColor;
    vc.tableView.separatorColor = [UIColor.separatorColor colorWithAlphaComponent:0.45];
}

static UIColor *ZSAIGlassCellColor(void) {
    return [UIColor.secondarySystemGroupedBackgroundColor colorWithAlphaComponent:0.62];
}

#pragma mark - Providers / settings storage

typedef NS_ENUM(NSInteger, ZSAIProvider) {
    ZSAIProviderOpenAI = 0,
    ZSAIProviderGemini = 1,
    ZSAIProviderClaude = 2,
    ZSAIProviderCustom = 3,
};

static NSString *ZSAIProviderAccount(ZSAIProvider provider) {
    switch (provider) {
        case ZSAIProviderGemini: return @"gemini";
        case ZSAIProviderClaude: return @"claude";
        case ZSAIProviderCustom: return @"custom";
        default: return @"openai";
    }
}

static NSString *ZSAIProviderTitle(ZSAIProvider provider) {
    switch (provider) {
        case ZSAIProviderGemini: return @"Gemini";
        case ZSAIProviderClaude: return @"Claude";
        case ZSAIProviderCustom: return ZSAILoc(@"متوافق مع OpenAI", @"OpenAI-compatible");
        default: return @"OpenAI";
    }
}

// One-time marker for the build 101 Gemini default change (see
// ZSAIModelForProvider): once set, a saved gemini-3.8-flash is the user's
// own explicit choice and is never migrated away again.
static NSString *const ZSAIGeminiLiteMigrationKey = @"ZSAIGeminiLiteMigrationDone";

static NSString *ZSAIDefaultModel(ZSAIProvider provider) {
    switch (provider) {
        // Device-proven on build 100: gemini-3.5-flash-lite answers, while
        // the previous default gemini-3.8-flash returned HTTP 503.
        case ZSAIProviderGemini: return @"gemini-3.5-flash-lite";
        // claude-3-5-sonnet-20241022 is a retired dated snapshot; the
        // current Sonnet alias is the plausible default. gpt-4o-mini is
        // still a valid, cheap, vision-capable OpenAI model, so it stays.
        case ZSAIProviderClaude: return @"claude-sonnet-4-5";
        default: return @"gpt-4o-mini";
    }
}

static ZSAIProvider ZSAICurrentProvider(void) {
    NSInteger value = [NSUserDefaults.standardUserDefaults integerForKey:@"ZSAIProvider"];
    if (value < 0 || value > 3) value = 0;
    return (ZSAIProvider)value;
}

static NSString *ZSAIModelForProvider(ZSAIProvider provider) {
    NSString *key = [@"ZSAIModel." stringByAppendingString:ZSAIProviderAccount(provider)];
    NSString *model = [NSUserDefaults.standardUserDefaults stringForKey:key];
    model = [model stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    // Migrate saved values that were only ever an old default and are now
    // unavailable (settings saves the field even when untouched, so the
    // broken name is persisted): gemini-2.0-flash answers 404, the dated
    // Claude 3.5 snapshot is retired, and build 100's gemini-3.8-flash
    // default returns 503 on device while gemini-3.5-flash-lite works.
    // The 3.8 migration runs only once: builds up to 100 recorded no
    // "user edited the model field" flag, so a 3.8 saved by then cannot
    // be told apart from the untouched default. The marker is set here
    // and whenever the user saves the model field in settings, so
    // choosing gemini-3.8-flash explicitly from now on always sticks.
    NSString *bare = [model hasPrefix:@"models/"] ? [model substringFromIndex:7] : model;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    BOOL staleGemini = provider == ZSAIProviderGemini &&
                       ([bare isEqual:@"gemini-2.0-flash"] ||
                        ([bare isEqual:@"gemini-3.8-flash"] &&
                         ![defaults boolForKey:ZSAIGeminiLiteMigrationKey]));
    BOOL staleClaude = provider == ZSAIProviderClaude &&
                       [bare isEqual:@"claude-3-5-sonnet-20241022"];
    if (staleGemini || staleClaude) {
        model = ZSAIDefaultModel(provider);
        [defaults setObject:model forKey:key];
        if (staleGemini) [defaults setBool:YES forKey:ZSAIGeminiLiteMigrationKey];
    }
    return model.length ? model : ZSAIDefaultModel(provider);
}

static NSString *ZSAIBaseURL(void) {
    NSString *base = [NSUserDefaults.standardUserDefaults stringForKey:@"ZSAIBaseURL"];
    base = [base stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!base.length) base = @"https://api.openai.com/v1";
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    return base;
}

#pragma mark - Keychain (service com.demo.studio.ai, account per provider)

static NSString *const ZSAIKeychainService = @"com.demo.studio.ai";

static NSString *ZSAIKeychainGet(NSString *account) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: ZSAIKeychainService,
        (__bridge id)kSecAttrAccount: account ?: @"",
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status != errSecSuccess || !result) return nil;
    NSData *data = (__bridge_transfer NSData *)result;
    NSString *value = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return value.length ? value : nil;
}

static BOOL ZSAIKeychainSet(NSString *account, NSString *value) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: ZSAIKeychainService,
        (__bridge id)kSecAttrAccount: account ?: @"",
    };
    SecItemDelete((__bridge CFDictionaryRef)query);
    if (!value.length) return YES;
    NSMutableDictionary *item = [query mutableCopy];
    item[(__bridge id)kSecValueData] = [value dataUsingEncoding:NSUTF8StringEncoding];
    item[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlock;
    return SecItemAdd((__bridge CFDictionaryRef)item, NULL) == errSecSuccess;
}

static NSString *ZSAIAPIKey(ZSAIProvider provider) {
    return ZSAIKeychainGet(ZSAIProviderAccount(provider));
}

#pragma mark - Small helpers

static NSString *ZSAITrim(NSString *text) {
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
}

static void ZSAIAlert(UIViewController *vc, NSString *title, NSString *message) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                     message:message
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"حسناً", @"OK") style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:alert animated:YES completion:nil];
}

static UILabel *ZSAILabel(NSString *text, CGFloat size, BOOL bold, UIColor *color) {
    UILabel *label = [UILabel new];
    label.text = text;
    label.font = [UIFont systemFontOfSize:size weight:bold ? UIFontWeightSemibold : UIFontWeightRegular];
    label.textColor = color ?: UIColor.labelColor;
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentNatural;
    return label;
}

static UIImageView *ZSAIIconView(NSString *symbol, UIColor *color) {
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol]];
    [ZSTheme styleIconView:icon color:color];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    return icon;
}

static UIButton *ZSAIButton(NSString *title, NSString *symbol, BOOL primary, id target, SEL action) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *config = primary
        ? [UIButtonConfiguration filledButtonConfiguration]
        : [UIButtonConfiguration tintedButtonConfiguration];
    config.title = title;
    if (symbol.length) config.image = [UIImage systemImageNamed:symbol];
    config.imagePadding = 8;
    config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    config.contentInsets = NSDirectionalEdgeInsetsMake(13, 16, 13, 16);
    config.baseBackgroundColor = primary ? ZSAIAccent()
                                         : [ZSAIAccent() colorWithAlphaComponent:0.14];
    config.baseForegroundColor = primary ? UIColor.whiteColor : ZSAIAccent();
    button.configuration = config;
    if (target && action) {
        [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    }
    // Professional press feel: slight squeeze, spring back on release.
    __weak UIButton *weakButton = button;
    [button addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        if (UIAccessibilityIsReduceMotionEnabled()) return;
        [UIView animateWithDuration:0.16 delay:0 usingSpringWithDamping:0.7
              initialSpringVelocity:0.5 options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{ weakButton.transform = CGAffineTransformMakeScale(0.97, 0.97); }
                         completion:nil];
    }] forControlEvents:UIControlEventTouchDown];
    [button addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.55
              initialSpringVelocity:0.8 options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{ weakButton.transform = CGAffineTransformIdentity; }
                         completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside |
                        UIControlEventTouchCancel];
    return button;
}

static NSString *ZSAIDocumentsPath(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
}

static NSString *ZSAIAppSupportSubdir(NSString *name) {
    NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject ?: @"";
    NSString *path = [[base stringByAppendingPathComponent:@"DemoStudio"] stringByAppendingPathComponent:name];
    [NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
    return path;
}

static NSString *ZSAISHA256Hex(NSString *text) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

// Decode at most maxBytes of a file as text; nil when it looks binary.
static NSString *ZSAIReadTextFile(NSString *path, NSUInteger maxBytes, BOOL *truncated) {
    if (truncated) *truncated = NO;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    if (data.length > maxBytes) {
        data = [data subdataWithRange:NSMakeRange(0, maxBytes)];
        if (truncated) *truncated = YES;
    }
    const unsigned char *bytes = data.bytes;
    NSUInteger probe = MIN(data.length, (NSUInteger)4096);
    for (NSUInteger i = 0; i < probe; i++) if (bytes[i] == 0) return nil;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text && data.length > 3) { // a multi-byte character may be cut at the cap
        text = [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, data.length - 3)]
                                     encoding:NSUTF8StringEncoding];
    }
    if (!text) text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    return text;
}

static NSString *ZSAITruncate(NSString *text, NSUInteger maxLength) {
    if (text.length <= maxLength) return text ?: @"";
    return [[text substringToIndex:maxLength] stringByAppendingString:@"…"];
}

#pragma mark - Project scanning

static NSString *ZSAIProjectDisplayName(NSString *path) {
    for (NSString *manifest in @[@"MobileCompiler.json", @"IPAProject.json"]) {
        NSData *data = [NSData dataWithContentsOfFile:[path stringByAppendingPathComponent:manifest]];
        if (!data) continue;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([json isKindOfClass:NSDictionary.class]) {
            id name = json[@"name"];
            if ([name isKindOfClass:NSString.class] && ZSAITrim(name).length) return name;
        }
    }
    return path.lastPathComponent ?: ZSAILoc(@"مشروع", @"Project");
}

static BOOL ZSAIIsProjectDir(NSString *path) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:path isDirectory:&isDir] || !isDir) return NO;
    return [fm fileExistsAtPath:[path stringByAppendingPathComponent:@"MobileCompiler.json"]] ||
           [fm fileExistsAtPath:[path stringByAppendingPathComponent:@"IPAProject.json"]];
}

// Project kind: IPA projects carry IPAProject.json and live under
// Documents/IPAProjects (see ZSAccount's project roots); dylib/tweak
// projects carry MobileCompiler.json under Documents/المشاريع. A manifest
// that explicitly says otherwise wins over the folder guess.
static NSString *ZSAIProjectKind(NSString *path) {
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([fm fileExistsAtPath:[path stringByAppendingPathComponent:@"IPAProject.json"]]) {
        return @"ipa";
    }
    NSData *data = [NSData dataWithContentsOfFile:
                    [path stringByAppendingPathComponent:@"MobileCompiler.json"]];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if ([json isKindOfClass:NSDictionary.class]) {
        for (NSString *key in @[@"type", @"kind", @"product", @"productType", @"target"]) {
            id value = json[key];
            if (![value isKindOfClass:NSString.class]) continue;
            NSString *lower = [value lowercaseString];
            if ([lower containsString:@"ipa"] || [lower isEqual:@"app"]) return @"ipa";
            if ([lower containsString:@"dylib"] || [lower containsString:@"tweak"]) return @"dylib";
        }
    }
    if ([path.stringByDeletingLastPathComponent.lastPathComponent isEqual:@"IPAProjects"]) {
        return @"ipa";
    }
    return @"dylib";
}

static NSString *ZSAIProjectKindLabel(NSString *kind) {
    return [kind isEqual:@"ipa"] ? ZSAILoc(@"مشروع IPA", @"IPA project")
                                 : ZSAILoc(@"مشروع Dylib", @"Dylib project");
}

// Snapshot-<UUID> / Build-<UUID> folders in Documents are build copies of a
// project, not projects themselves; listing them duplicates every project.
static BOOL ZSAIIsSnapshotOrBuildDir(NSString *name) {
    return [name hasPrefix:@"Snapshot-"] || [name hasPrefix:@"Build-"];
}

// Projects live in Documents/المشاريع (dylib) and Documents/IPAProjects
// (IPA), sometimes one grouping folder deeper, so scan both roots two
// levels deep plus Documents itself two levels deep for older layouts.
// Found projects are never descended into.
static NSArray<NSDictionary *> *ZSAIScanProjects(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docs = ZSAIDocumentsPath();
    NSMutableDictionary<NSString *, NSDictionary *> *found = [NSMutableDictionary dictionary];
    NSArray<NSString *> *roots = @[docs,
                                   [docs stringByAppendingPathComponent:@"المشاريع"],
                                   [docs stringByAppendingPathComponent:@"IPAProjects"]];
    for (NSString *root in roots) {
        NSMutableArray<NSString *> *queue = [NSMutableArray arrayWithObject:root];
        NSMutableDictionary<NSString *, NSNumber *> *depth = [NSMutableDictionary dictionary];
        depth[root] = @0;
        while (queue.count) {
            NSString *dir = queue.firstObject;
            [queue removeObjectAtIndex:0];
            NSInteger level = depth[dir].integerValue;
            if (level > 0 && ZSAIIsProjectDir(dir)) {
                NSString *key = dir.stringByStandardizingPath;
                if (!found[key]) {
                    found[key] = @{@"path": key,
                                   @"name": ZSAIProjectDisplayName(key),
                                   @"kind": ZSAIProjectKind(key)};
                }
                continue; // never descend into a project
            }
            if (level >= 2) continue;
            for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[]) {
                if ([name hasPrefix:@"."] || ZSAIIsSnapshotOrBuildDir(name)) continue;
                NSString *child = [dir stringByAppendingPathComponent:name];
                BOOL isDir = NO;
                if (![fm fileExistsAtPath:child isDirectory:&isDir] || !isDir) continue;
                if (!depth[child]) {
                    depth[child] = @(level + 1);
                    [queue addObject:child];
                }
            }
        }
    }
    return [found.allValues sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult byName = [a[@"name"] localizedStandardCompare:b[@"name"]];
        if (byName != NSOrderedSame) return byName;
        return [a[@"kind"] compare:b[@"kind"]];
    }];
}

static BOOL ZSAIIsTextLikeExtension(NSString *ext) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[@"m", @"mm", @"h", @"hpp", @"hh", @"c", @"cpp", @"cc", @"cxx",
            @"swift", @"x", @"xm", @"js", @"mjs", @"ts", @"tsx", @"jsx", @"json", @"plist",
            @"xml", @"txt", @"md", @"py", @"sh", @"rb", @"html", @"css", @"luau", @"lua",
            @"yaml", @"yml", @"toml", @"ini", @"cfg", @"conf", @"kt", @"kts", @"java", @"cs",
            @"go", @"rs", @"php", @"sql", @"svg", @"gradle", @"properties", @"log", @"entitlements"]];
    });
    return [set containsObject:ext.lowercaseString ?: @""];
}

static BOOL ZSAIIsEditableRelativePath(NSString *relative) {
    NSString *base = relative.lastPathComponent;
    if ([@[@"Makefile", @"makefile", @"control", @"Podfile", @"CMakeLists.txt"] containsObject:base]) return YES;
    return ZSAIIsTextLikeExtension(relative.pathExtension);
}

// Relative paths of text-like files inside a project (hidden/build dirs skipped).
static NSArray<NSString *> *ZSAIProjectTextFiles(NSString *projectPath, NSUInteger cap) {
    NSMutableArray<NSString *> *files = [NSMutableArray array];
    if (!projectPath.length) return files;
    NSDirectoryEnumerator *enumerator = [NSFileManager.defaultManager enumeratorAtPath:projectPath];
    for (NSString *relative in enumerator) {
        NSString *name = relative.lastPathComponent;
        if ([name hasPrefix:@"."]) { [enumerator skipDescendants]; continue; }
        NSDictionary *attrs = enumerator.fileAttributes;
        if ([attrs[NSFileType] isEqual:NSFileTypeDirectory]) {
            if ([@[@"build", @"Build", @"DerivedData", @"Pods", @"node_modules"] containsObject:name]) {
                [enumerator skipDescendants];
            }
            continue;
        }
        if (![attrs[NSFileType] isEqual:NSFileTypeRegular]) continue;
        if (!ZSAIIsEditableRelativePath(relative)) continue;
        [files addObject:relative];
        if (files.count >= cap) break;
    }
    return [files sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
}

#pragma mark - Chat storage (Application Support/DemoStudio/AIChats/<hash>.json)

static NSString *ZSAIChatFilePath(NSString *projectPath) {
    NSString *key = projectPath.length ? projectPath.stringByStandardizingPath : @"general";
    NSString *name = [ZSAISHA256Hex(key) stringByAppendingPathExtension:@"json"];
    return [ZSAIAppSupportSubdir(@"AIChats") stringByAppendingPathComponent:name];
}

static NSMutableDictionary *ZSAILoadGroup(NSString *projectPath, NSString *projectName) {
    NSData *data = [NSData dataWithContentsOfFile:ZSAIChatFilePath(projectPath)];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data
                                                      options:NSJSONReadingMutableContainers
                                                        error:nil] : nil;
    NSMutableDictionary *group = [json isKindOfClass:NSMutableDictionary.class] ? json
                                                                                : [NSMutableDictionary dictionary];
    if (![group[@"chats"] isKindOfClass:NSMutableArray.class]) group[@"chats"] = [NSMutableArray array];
    group[@"projectPath"] = projectPath.length ? projectPath.stringByStandardizingPath : @"";
    if (projectName.length) group[@"projectName"] = projectName;
    else if (![group[@"projectName"] isKindOfClass:NSString.class]) {
        group[@"projectName"] = projectPath.length ? ZSAIProjectDisplayName(projectPath)
                                                   : ZSAILoc(@"محادثة عامة", @"General chat");
    }
    return group;
}

static void ZSAISaveGroup(NSDictionary *group) {
    NSString *projectPath = [group[@"projectPath"] isKindOfClass:NSString.class] ? group[@"projectPath"] : nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:group
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:nil];
    if (data) [data writeToFile:ZSAIChatFilePath(projectPath) options:NSDataWritingAtomic error:nil];
}

static NSArray<NSMutableDictionary *> *ZSAILoadAllGroups(void) {
    NSString *dir = ZSAIAppSupportSubdir(@"AIChats");
    NSMutableArray *groups = [NSMutableArray array];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil] ?: @[]) {
        if (![name.pathExtension.lowercaseString isEqual:@"json"]) continue;
        NSData *data = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:name]];
        id json = data ? [NSJSONSerialization JSONObjectWithData:data
                                                          options:NSJSONReadingMutableContainers
                                                            error:nil] : nil;
        if (![json isKindOfClass:NSMutableDictionary.class]) continue;
        if (![json[@"chats"] isKindOfClass:NSMutableArray.class]) json[@"chats"] = [NSMutableArray array];
        if ([json[@"chats"] count]) [groups addObject:json];
    }
    [groups sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double ta = 0, tb = 0;
        for (NSDictionary *chat in a[@"chats"]) ta = MAX(ta, [chat[@"updated"] doubleValue]);
        for (NSDictionary *chat in b[@"chats"]) tb = MAX(tb, [chat[@"updated"] doubleValue]);
        return ta > tb ? NSOrderedAscending : (ta < tb ? NSOrderedDescending : NSOrderedSame);
    }];
    return groups;
}

static NSMutableDictionary *ZSAINewChat(void) {
    double now = NSDate.date.timeIntervalSince1970;
    return [@{@"id": NSUUID.UUID.UUIDString,
              @"title": ZSAILoc(@"محادثة جديدة", @"New chat"),
              @"created": @(now),
              @"updated": @(now),
              @"messages": [NSMutableArray array]} mutableCopy];
}

#pragma mark - Network (OpenAI / Gemini / Claude / OpenAI-compatible)

// Provider detail with the user's key scrubbed out, capped for display.
static NSString *ZSAIProviderDetail(NSDictionary *json, NSString *apiKey) {
    NSString *message = nil;
    id error = json[@"error"];
    if ([error isKindOfClass:NSDictionary.class]) {
        id inner = error[@"message"];
        if ([inner isKindOfClass:NSString.class]) message = inner;
        if (!message.length && [error[@"status"] isKindOfClass:NSString.class]) {
            message = error[@"status"];
        }
    } else if ([error isKindOfClass:NSString.class]) {
        message = error;
    }
    if (!message.length && [json[@"message"] isKindOfClass:NSString.class]) message = json[@"message"];
    message = ZSAITrim(message);
    if (apiKey.length && [message containsString:apiKey]) {
        message = [message stringByReplacingOccurrencesOfString:apiKey withString:@"•••"];
    }
    return message.length ? ZSAITruncate(message, 300) : nil;
}

/// Clear, diagnosed HTTP failure — never a vague "network error". Names the
/// likely cause and the fix, in the UI language, with the status code and
/// the provider's own detail when it sent one.
static NSString *ZSAIProviderErrorText(ZSAIProvider provider, NSString *model,
                                       NSDictionary *json, NSInteger status,
                                       NSString *retryAfter, NSString *apiKey) {
    NSString *name = ZSAIProviderTitle(provider);
    NSString *detail = ZSAIProviderDetail(json, apiKey);
    NSString *suffix = detail.length
        ? [NSString stringWithFormat:ZSAILoc(@"\nتفاصيل المزود: %@", @"\nProvider detail: %@"), detail]
        : @"";
    NSString *reason = nil;
    if (status == 400) {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"رفض %@ الطلب لأنه غير صالح (400): غالباً اسم النموذج «%@» غير مكتوب بصيغة يقبلها المزود، أو المرفق/المحادثة أكبر مما يقبله. راجع اسم النموذج في الإعدادات أو قلّل حجم المرفق.",
            @"%@ rejected the request as invalid (400): usually the model name “%@” is not in a form the provider accepts, or the attachment/conversation is larger than it allows. Check the model name in Settings or use a smaller attachment."),
            name, model ?: @""];
    } else if (status == 401) {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"مفتاح API الخاص بـ %@ غير مقبول (401): المفتاح خاطئ أو منتهٍ أو ملغي. الصق مفتاحاً صحيحاً من حسابك عند المزود في إعدادات الذكاء الاصطناعي، وتأكد أنه بلا مسافات زائدة.",
            @"The %@ API key was not accepted (401): the key is wrong, expired, or revoked. Paste a valid key from your provider account in AI Settings, with no extra spaces."),
            name];
    } else if (status == 402) {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"رفض %@ الطلب لعدم كفاية الرصيد (402): حسابك عند المزود بلا رصيد أو بلا وسيلة دفع مفعّلة. اشحن حسابك عند المزود أو فعّل الدفع ثم حاول مجدداً.",
            @"%@ rejected the request for insufficient balance (402): your provider account has no credit or no active payment method. Top up or enable billing with the provider, then try again."),
            name];
    } else if (status == 403) {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"رفض %@ الوصول (403): المفتاح لا يملك صلاحية هذا النموذج أو هذه الخدمة، أو الخدمة غير مفعّلة في مشروعك/حسابك، أو منطقتك غير مدعومة. فعّل الخدمة عند المزود أو جرّب نموذجاً يسمح به حسابك.",
            @"%@ refused access (403): the key has no permission for this model or service, the service is not enabled on your project/account, or your region is not supported. Enable the service with the provider or try a model your account allows."),
            name];
    } else if (status == 404) {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"النموذج «%@» غير موجود أو غير متاح لحسابك عند %@ (404). غيّر اسم النموذج في إعدادات الذكاء الاصطناعي إلى نموذج متاح لمفتاحك، ثم أعد المحاولة.",
            @"The model “%@” does not exist or is not available to your %@ account (404). Change the model name in AI Settings to one your key can use, then try again."),
            model ?: @"", name];
    } else if (status == 408) {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"انتهت مهلة الطلب عند %@ (408): الخادم لم يرد في الوقت المحدد. أعد المحاولة، وإذا تكرر فجرّب رسالة أو مرفقاً أصغر.",
            @"The request timed out at %@ (408): the server did not answer in time. Try again; if it repeats, use a shorter message or a smaller attachment."),
            name];
    } else if (status == 413) {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"الطلب أكبر مما يقبله %@ (413): المرفق أو سياق المحادثة كبير جداً. أرفق ملفاً أصغر أو ابدأ محادثة جديدة.",
            @"The request is larger than %@ accepts (413): the attachment or conversation context is too big. Attach a smaller file or start a new chat."),
            name];
    } else if (status == 429) {
        NSString *wait = retryAfter.length
            ? [NSString stringWithFormat:ZSAILoc(@" انتظر نحو %@ ثانية قبل المحاولة التالية.",
                                                 @" Wait about %@ seconds before the next attempt."),
               retryAfter]
            : @"";
        reason = [NSString stringWithFormat:ZSAILoc(
            @"تجاوزت حد الاستخدام عند %@ (429): إما طلبات كثيرة بسرعة، أو نفد رصيد/حصة حسابك. انتظر قليلاً ثم حاول، وتحقق من رصيدك وحصتك عند المزود.%@",
            @"You hit the usage limit at %@ (429): either too many requests too fast, or your account credit/quota is exhausted. Wait a little and retry, and check your balance and quota with the provider.%@"),
            name, wait];
    } else if (status >= 500 && status < 600) {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"عطل مؤقت في خوادم %@ (رمز %ld)، وليس من مفتاحك أو جهازك. انتظر دقائق ثم أعد المحاولة.",
            @"A temporary fault on %@ servers (code %ld) — not your key or your device. Wait a few minutes and try again."),
            name, (long)status];
    } else if (status >= 400 && status < 500) {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"رفض %@ الطلب (رمز %ld). راجع المفتاح واسم النموذج «%@» في إعدادات الذكاء الاصطناعي.",
            @"%@ rejected the request (code %ld). Check the key and the model name “%@” in AI Settings."),
            name, (long)status, model ?: @""];
    } else {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"رد %@ برمز غير متوقع (%ld). أعد المحاولة، وإذا تكرر فغيّر النموذج في الإعدادات.",
            @"%@ replied with an unexpected code (%ld). Try again; if it repeats, change the model in Settings."),
            name, (long)status];
    }
    return [reason stringByAppendingString:suffix];
}

/// Clear, diagnosed transport failure (no HTTP response at all).
static NSString *ZSAINetworkErrorText(NSError *error, ZSAIProvider provider) {
    NSString *name = ZSAIProviderTitle(provider);
    NSInteger code = error.code;
    NSString *reason = nil;
    if (![error.domain isEqual:NSURLErrorDomain]) {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"تعذر إتمام الطلب إلى %@ قبل وصول أي رد. تحقق من الإنترنت ثم حاول مجدداً.",
            @"The request to %@ could not complete before any reply arrived. Check your internet connection and try again."),
            name];
    } else if (code == NSURLErrorNotConnectedToInternet ||
               code == NSURLErrorDataNotAllowed ||
               code == NSURLErrorInternationalRoamingOff) {
        reason = ZSAILoc(
            @"لا يوجد اتصال بالإنترنت على الجهاز، فلم يصل الطلب إلى المزود أصلاً. فعّل Wi-Fi أو بيانات الهاتف ثم حاول مجدداً.",
            @"The device has no internet connection, so the request never reached the provider. Turn on Wi-Fi or mobile data and try again.");
    } else if (code == NSURLErrorNetworkConnectionLost) {
        reason = ZSAILoc(
            @"انقطع الاتصال بالإنترنت أثناء إرسال الطلب. تأكد أن الشبكة ثابتة ثم حاول مجدداً.",
            @"The internet connection dropped while sending the request. Make sure the network is stable and try again.");
    } else if (code == NSURLErrorTimedOut) {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"انتهت مهلة الانتظار دون رد من %@ (120 ثانية): الاتصال بطيء أو الخادم مشغول. حاول مجدداً، ويفضل على شبكة أسرع أو برسالة أقصر.",
            @"Timed out waiting for %@ (120 seconds): the connection is slow or the server is busy. Try again, preferably on a faster network or with a shorter message."),
            name];
    } else if (code == NSURLErrorCannotFindHost || code == NSURLErrorDNSLookupFailed) {
        reason = provider == ZSAIProviderCustom
            ? ZSAILoc(@"تعذر العثور على خادم رابط القاعدة (Base URL): الاسم غير موجود أو مكتوب خطأ، أو DNS لا يعمل. راجع الرابط في الإعدادات وتحقق من الإنترنت.",
                      @"Could not find the Base URL server: the host name does not exist or is mistyped, or DNS is failing. Check the URL in Settings and your internet connection.")
            : [NSString stringWithFormat:ZSAILoc(
                @"تعذر العثور على خادم %@ (فشل DNS)، وغالباً السبب الشبكة. جرّب شبكة أخرى أو أعد المحاولة بعد قليل.",
                @"Could not find the %@ server (DNS failure), usually a network problem. Try another network or retry shortly."),
               name];
    } else if (code == NSURLErrorCannotConnectToHost) {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"تعذر الاتصال بخادم %@ رغم وجود شبكة: الخادم لا يستجيب أو الاتصال محجوب. حاول مجدداً بعد قليل أو على شبكة أخرى.",
            @"Could not connect to the %@ server even though a network is present: the server is not responding or the connection is blocked. Retry shortly or on another network."),
            name];
    } else if (code == NSURLErrorSecureConnectionFailed ||
               code == NSURLErrorServerCertificateHasBadDate ||
               code == NSURLErrorServerCertificateUntrusted ||
               code == NSURLErrorServerCertificateHasUnknownRoot ||
               code == NSURLErrorServerCertificateNotYetValid ||
               code == NSURLErrorClientCertificateRejected ||
               code == NSURLErrorClientCertificateRequired) {
        reason = provider == ZSAIProviderCustom
            ? ZSAILoc(@"فشل التحقق الأمني TLS مع خادم رابط القاعدة: شهادة الخادم غير موثوقة أو منتهية. تأكد أن الرابط https صحيح وأن تاريخ ووقت الجهاز مضبوطان تلقائياً.",
                      @"TLS verification failed with the Base URL server: its certificate is untrusted or expired. Make sure the https URL is correct and the device date/time are set automatically.")
            : [NSString stringWithFormat:ZSAILoc(
                @"فشل التحقق الأمني TLS مع %@، وغالباً السبب تاريخ/وقت الجهاز أو شبكة تعترض الاتصال. اضبط التاريخ والوقت تلقائياً وجرّب شبكة أخرى.",
                @"TLS verification failed with %@, usually caused by the device date/time or a network intercepting the connection. Set date and time automatically and try another network."),
               name];
    } else if (code == NSURLErrorCancelled) {
        reason = ZSAILoc(@"أُلغي الطلب قبل اكتماله، فلم يصل رد. أعد الإرسال إذا أردت.",
                         @"The request was cancelled before it finished, so no reply arrived. Send again if you want.");
    } else if (code == NSURLErrorBadURL || code == NSURLErrorUnsupportedURL) {
        reason = ZSAILoc(@"رابط الطلب غير صالح. راجع رابط القاعدة (Base URL) في الإعدادات وتأكد أنه يبدأ بـ https://.",
                         @"The request URL is invalid. Check the Base URL in Settings and make sure it starts with https://.");
    } else if (code == NSURLErrorBadServerResponse ||
               code == NSURLErrorCannotParseResponse ||
               code == NSURLErrorZeroByteResource) {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"وصل رد غير مفهوم من %@ (ليس رداً صالحاً من الخدمة). أعد المحاولة، وإذا تكرر فجرّب نموذجاً آخر.",
            @"%@ sent an unreadable response (not a valid service reply). Try again; if it repeats, try another model."),
            name];
    } else {
        reason = [NSString stringWithFormat:ZSAILoc(
            @"تعذر الاتصال بـ %@ قبل وصول أي رد. تحقق من الإنترنت ثم حاول مجدداً.",
            @"Could not reach %@ before any reply arrived. Check your internet connection and try again."),
            name];
    }
    return [NSString stringWithFormat:ZSAILoc(@"%@ (رمز الخطأ: %ld)", @"%@ (error code: %ld)"),
            reason, (long)code];
}

static NSString *ZSAIExtractReply(ZSAIProvider provider, NSDictionary *json) {
    if (provider == ZSAIProviderClaude) {
        NSMutableString *text = [NSMutableString string];
        for (id block in [json[@"content"] isKindOfClass:NSArray.class] ? json[@"content"] : @[]) {
            if (![block isKindOfClass:NSDictionary.class]) continue;
            if ([block[@"type"] isEqual:@"text"] && [block[@"text"] isKindOfClass:NSString.class]) {
                [text appendString:block[@"text"]];
            }
        }
        return text.length ? text : nil;
    }
    if (provider == ZSAIProviderGemini) {
        NSMutableString *text = [NSMutableString string];
        NSArray *candidates = [json[@"candidates"] isKindOfClass:NSArray.class] ? json[@"candidates"] : @[];
        NSDictionary *first = [candidates.firstObject isKindOfClass:NSDictionary.class] ? candidates.firstObject : nil;
        NSDictionary *content = [first[@"content"] isKindOfClass:NSDictionary.class] ? first[@"content"] : nil;
        for (id part in [content[@"parts"] isKindOfClass:NSArray.class] ? content[@"parts"] : @[]) {
            if ([part isKindOfClass:NSDictionary.class] && [part[@"text"] isKindOfClass:NSString.class]) {
                [text appendString:part[@"text"]];
            }
        }
        if (!text.length) {
            NSDictionary *feedback = [json[@"promptFeedback"] isKindOfClass:NSDictionary.class]
                ? json[@"promptFeedback"] : nil;
            if ([feedback[@"blockReason"] isKindOfClass:NSString.class]) {
                return [NSString stringWithFormat:ZSAILoc(@"حظر Gemini الرد بسبب مرشح الأمان (%@). جرّب صياغة أخرى.",
                                                     @"Gemini blocked the reply with its safety filter (%@). Try rephrasing."),
                        feedback[@"blockReason"]];
            }
        }
        return text.length ? text : nil;
    }
    NSArray *choices = [json[@"choices"] isKindOfClass:NSArray.class] ? json[@"choices"] : @[];
    NSDictionary *first = [choices.firstObject isKindOfClass:NSDictionary.class] ? choices.firstObject : nil;
    NSDictionary *message = [first[@"message"] isKindOfClass:NSDictionary.class] ? first[@"message"] : nil;
    id content = message[@"content"];
    if ([content isKindOfClass:NSString.class] && [content length]) return content;
    if ([content isKindOfClass:NSArray.class]) {
        NSMutableString *text = [NSMutableString string];
        for (id part in content) {
            if ([part isKindOfClass:NSDictionary.class] && [part[@"text"] isKindOfClass:NSString.class]) {
                [text appendString:part[@"text"]];
            }
        }
        if (text.length) return text;
    }
    if ([first[@"text"] isKindOfClass:NSString.class] && [first[@"text"] length]) return first[@"text"];
    return nil;
}

// history: [{role: user|assistant, text:…}] without the current message.
static void ZSAISendRequest(ZSAIProvider provider, NSString *model, NSString *baseURL, NSString *apiKey,
                            NSString *systemPrompt, NSArray<NSDictionary *> *history,
                            NSString *userText, NSData *imageJPEG, ZSAIReplyBlock completion) {
    if (!apiKey.length) { completion(nil, ZSAILoc(@"لا يوجد مفتاح API محفوظ لهذا المزود، فلم يُرسل أي طلب. أضف مفتاحك من إعدادات الذكاء الاصطناعي.", @"No API key is saved for this provider, so no request was sent. Add your key in AI Settings.")); return; }
    if (!model.length) { completion(nil, ZSAILoc(@"اسم النموذج فارغ، فلم يُرسل أي طلب. اكتبه في إعدادات الذكاء الاصطناعي.", @"The model name is empty, so no request was sent. Enter it in AI Settings.")); return; }

    NSMutableURLRequest *request = nil;
    NSDictionary *body = nil;
    NSString *imageB64 = imageJPEG.length ? [imageJPEG base64EncodedStringWithOptions:0] : nil;

    if (provider == ZSAIProviderClaude) {
        request = [NSMutableURLRequest requestWithURL:
                   [NSURL URLWithString:@"https://api.anthropic.com/v1/messages"]];
        [request setValue:apiKey forHTTPHeaderField:@"x-api-key"];
        [request setValue:@"2023-06-01" forHTTPHeaderField:@"anthropic-version"];
        NSMutableArray *messages = [NSMutableArray array];
        for (NSDictionary *item in history) {
            NSString *role = [item[@"role"] isEqual:@"assistant"] ? @"assistant" : @"user";
            if (!messages.count && [role isEqual:@"assistant"]) continue;
            NSDictionary *last = messages.lastObject;
            if ([last[@"role"] isEqual:role] && [last[@"content"] isKindOfClass:NSString.class]) {
                messages[messages.count - 1] = @{@"role": role,
                    @"content": [NSString stringWithFormat:@"%@\n\n%@", last[@"content"], item[@"text"] ?: @""]};
            } else {
                [messages addObject:@{@"role": role, @"content": item[@"text"] ?: @""}];
            }
        }
        id current = userText ?: @"";
        if (imageB64) {
            current = @[@{@"type": @"image",
                          @"source": @{@"type": @"base64", @"media_type": @"image/jpeg", @"data": imageB64}},
                        @{@"type": @"text", @"text": userText ?: @""}];
        }
        NSDictionary *last = messages.lastObject;
        if ([last[@"role"] isEqual:@"user"] && [last[@"content"] isKindOfClass:NSString.class] && !imageB64) {
            messages[messages.count - 1] = @{@"role": @"user",
                @"content": [NSString stringWithFormat:@"%@\n\n%@", last[@"content"], userText ?: @""]};
        } else {
            [messages addObject:@{@"role": @"user", @"content": current}];
        }
        NSMutableDictionary *payload = [@{@"model": model, @"max_tokens": @4096,
                                          @"messages": messages} mutableCopy];
        if (systemPrompt.length) payload[@"system"] = systemPrompt;
        body = payload;
    } else if (provider == ZSAIProviderGemini) {
        NSString *cleanModel = model;
        if ([cleanModel hasPrefix:@"models/"]) cleanModel = [cleanModel substringFromIndex:7];
        NSString *escapedModel = [cleanModel stringByAddingPercentEncodingWithAllowedCharacters:
                                  NSCharacterSet.URLPathAllowedCharacterSet];
        NSString *escapedKey = [apiKey stringByAddingPercentEncodingWithAllowedCharacters:
                                NSCharacterSet.URLQueryAllowedCharacterSet];
        NSString *url = [NSString stringWithFormat:
            @"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent?key=%@",
            escapedModel, escapedKey];
        request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
        NSMutableArray *contents = [NSMutableArray array];
        for (NSDictionary *item in history) {
            NSString *role = [item[@"role"] isEqual:@"assistant"] ? @"model" : @"user";
            if (!contents.count && [role isEqual:@"model"]) continue;
            NSDictionary *last = contents.lastObject;
            if ([last[@"role"] isEqual:role]) {
                NSString *old = last[@"parts"][0][@"text"] ?: @"";
                contents[contents.count - 1] = @{@"role": role, @"parts": @[@{@"text":
                    [NSString stringWithFormat:@"%@\n\n%@", old, item[@"text"] ?: @""]}]};
            } else {
                [contents addObject:@{@"role": role, @"parts": @[@{@"text": item[@"text"] ?: @""}]}];
            }
        }
        NSMutableArray *parts = [NSMutableArray array];
        if (imageB64) {
            [parts addObject:@{@"inline_data": @{@"mime_type": @"image/jpeg", @"data": imageB64}}];
        }
        [parts addObject:@{@"text": userText ?: @""}];
        [contents addObject:@{@"role": @"user", @"parts": parts}];
        NSMutableDictionary *payload = [@{@"contents": contents} mutableCopy];
        if (systemPrompt.length) {
            payload[@"systemInstruction"] = @{@"parts": @[@{@"text": systemPrompt}]};
        }
        body = payload;
    } else { // OpenAI + OpenAI-compatible
        NSString *base = provider == ZSAIProviderOpenAI ? @"https://api.openai.com/v1" : baseURL;
        while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
        NSURL *url = [NSURL URLWithString:[base stringByAppendingString:@"/chat/completions"]];
        if (!url || !url.host.length ||
            !([url.scheme.lowercaseString isEqual:@"https"] ||
              [url.scheme.lowercaseString isEqual:@"http"])) {
            completion(nil, ZSAILoc(@"رابط القاعدة (Base URL) غير صالح: يجب أن يكون رابطاً كاملاً يبدأ بـ https:// وله اسم خادم. صحّحه في الإعدادات.",
                                    @"The Base URL is invalid: it must be a complete URL starting with https:// with a host name. Fix it in Settings."));
            return;
        }
        request = [NSMutableURLRequest requestWithURL:url];
        [request setValue:[@"Bearer " stringByAppendingString:apiKey] forHTTPHeaderField:@"Authorization"];
        NSMutableArray *messages = [NSMutableArray array];
        if (systemPrompt.length) [messages addObject:@{@"role": @"system", @"content": systemPrompt}];
        for (NSDictionary *item in history) {
            [messages addObject:@{@"role": [item[@"role"] isEqual:@"assistant"] ? @"assistant" : @"user",
                                  @"content": item[@"text"] ?: @""}];
        }
        id current = userText ?: @"";
        if (imageB64) {
            current = @[@{@"type": @"text", @"text": userText ?: @""},
                        @{@"type": @"image_url",
                          @"image_url": @{@"url": [@"data:image/jpeg;base64," stringByAppendingString:imageB64]}}];
        }
        [messages addObject:@{@"role": @"user", @"content": current}];
        body = @{@"model": model, @"messages": messages};
    }

    request.HTTPMethod = @"POST";
    request.timeoutInterval = 120;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    NSError *jsonError = nil;
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:&jsonError];
    if (!request.HTTPBody) { completion(nil, ZSAILoc(@"تعذر تجهيز بيانات الطلب داخل التطبيق قبل الإرسال. قلّل حجم المرفق وحاول مجدداً.", @"The request data could not be prepared inside the app before sending. Use a smaller attachment and try again.")); return; }

    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 120;
    config.timeoutIntervalForResource = 180;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    [[session dataTaskWithRequest:request
                completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        [session finishTasksAndInvalidate];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                completion(nil, ZSAINetworkErrorText(error, provider));
                return;
            }
            if (![response isKindOfClass:NSHTTPURLResponse.class]) {
                completion(nil, [NSString stringWithFormat:ZSAILoc(
                    @"وصل رد غير صالح من %@ (ليس رد HTTP من الخدمة). أعد المحاولة، وإذا تكرر فراجع رابط القاعدة في الإعدادات.",
                    @"%@ sent an invalid response (not an HTTP reply from the service). Try again; if it repeats, check the Base URL in Settings."),
                    ZSAIProviderTitle(provider)]);
                return;
            }
            NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
            NSInteger status = http.statusCode;
            id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSDictionary *dict = [json isKindOfClass:NSDictionary.class] ? json : @{};
            if (status < 200 || status >= 300) {
                NSString *retryAfter = [http valueForHTTPHeaderField:@"Retry-After"];
                completion(nil, ZSAIProviderErrorText(provider, model, dict, status,
                                                      retryAfter, apiKey));
                return;
            }
            NSString *reply = ZSAIExtractReply(provider, dict);
            if (reply.length) completion(reply, nil);
            else completion(nil, [NSString stringWithFormat:ZSAILoc(
                @"وصل رد ناجح من %@ لكن بلا أي نص من النموذج «%@»: قد يكون مرشح الأمان حظر الرد أو توقف النموذج قبل الكتابة. أعد المحاولة بصياغة أخرى أو جرّب نموذجاً آخر.",
                @"%@ replied successfully but with no text from the model “%@”: a safety filter may have blocked it, or the model stopped before writing. Rephrase and retry, or try another model."),
                ZSAIProviderTitle(provider), model ?: @""]);
        });
    }] resume];
}

// Downscale to max 1568px and JPEG <= 1MB.
static NSData *ZSAIDownscaledJPEG(UIImage *image) {
    if (!image) return nil;
    CGSize size = image.size;
    CGFloat longest = MAX(size.width, size.height);
    UIImage *working = image;
    if (longest > 1568) {
        CGFloat scale = 1568.0 / longest;
        CGSize target = CGSizeMake(MAX(1, floor(size.width * scale)), MAX(1, floor(size.height * scale)));
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
        format.scale = 1;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
        working = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
            [image drawInRect:CGRectMake(0, 0, target.width, target.height)];
        }];
    }
    for (CGFloat quality = 0.85; quality >= 0.25; quality -= 0.15) {
        NSData *data = UIImageJPEGRepresentation(working, quality);
        if (data.length && data.length <= 1024 * 1024) return data;
        if (quality <= 0.3 && data.length) return data.length <= 1024 * 1024 ? data : nil;
    }
    return nil;
}


#pragma mark - Balance / quota (honest: real numbers only, never invented)

// Researched 2027-01-02:
// - OpenAI: no supported remaining-balance endpoint for a normal key.
//   The legacy undocumented /v1/dashboard/billing/credit_grants sometimes
//   still answers (total_available/used/granted); /v1/organization/costs
//   reports spend only and needs an Admin key (sk-admin-…).
// - Claude: no balance API. Admin keys can read cost reports (spend
//   only); the balance itself lives in the Console billing page.
// - Gemini: no balance/quota API for an API key at all; AI Studio pages
//   are the only source.
// - OpenAI-compatible: DeepSeek GET {origin}/user/balance (documented),
//   OpenRouter GET {base}/key (limit_remaining; null = explicitly no
//   per-key limit), some gateways mirror credit_grants.
// «لانهائي»/Unlimited is shown ONLY when the provider explicitly reports
// no limit; anything unknown is «غير متاح من المزود».

typedef void (^ZSAIBalanceBlock)(NSString *text);

static NSNumber *ZSAINumberValue(id value) {
    if ([value isKindOfClass:NSNumber.class]) return value;
    if ([value isKindOfClass:NSString.class]) {
        NSString *trimmed = ZSAITrim(value);
        if (!trimmed.length) return nil;
        NSNumberFormatter *formatter = [NSNumberFormatter new];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.numberStyle = NSNumberFormatterDecimalStyle;
        return [formatter numberFromString:trimmed];
    }
    return nil;
}

static NSString *ZSAIMoneyText(NSNumber *amount, NSString *currency) {
    NSNumberFormatter *formatter = [NSNumberFormatter new];
    formatter.numberStyle = NSNumberFormatterCurrencyStyle;
    formatter.currencyCode = currency.length ? currency : @"USD";
    formatter.locale = [NSLocale localeWithLocaleIdentifier:ZSAIIsEnglish() ? @"en" : @"ar"];
    return [formatter stringFromNumber:amount] ?: amount.stringValue;
}

static NSString *ZSAIBalanceUnavailable(NSString *reason) {
    return [NSString stringWithFormat:ZSAILoc(@"الرصيد: غير متاح من المزود. %@",
                                              @"Balance: not available from the provider. %@"),
            reason ?: @""];
}

static void ZSAIGETJSON(NSString *urlString, NSDictionary<NSString *, NSString *> *headers,
                        void (^completion)(NSDictionary *_Nullable json, NSInteger status)) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url || !url.host.length) { completion(nil, 0); return; }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"GET";
    request.timeoutInterval = 30;
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    for (NSString *field in headers) [request setValue:headers[field] forHTTPHeaderField:field];
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 30;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    [[session dataTaskWithRequest:request
                completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        [session finishTasksAndInvalidate];
        dispatch_async(dispatch_get_main_queue(), ^{
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
                ? ((NSHTTPURLResponse *)response).statusCode : 0;
            id json = (!error && data.length)
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            completion([json isKindOfClass:NSDictionary.class] ? json : nil, status);
        });
    }] resume];
}

// Parses the known balance shapes. Returns display text, or nil when the
// payload is not a shape we honestly understand.
static NSString *ZSAIParseBalanceJSON(NSDictionary *json) {
    if (!json) return nil;
    NSDictionary *data = [json[@"data"] isKindOfClass:NSDictionary.class] ? json[@"data"] : json;

    // Explicit unlimited, only when the provider says so itself.
    if ([data[@"is_unlimited"] respondsToSelector:@selector(boolValue)] &&
        [data[@"is_unlimited"] boolValue]) {
        return ZSAILoc(@"الرصيد: لانهائي (المزود يفيد بعدم وجود حد).",
                       @"Balance: Unlimited (the provider reports no limit).");
    }
    for (NSString *key in @[@"remaining", @"balance", @"total_available", @"limit_remaining"]) {
        id value = data[key];
        if ([value isKindOfClass:NSString.class]) {
            NSString *lower = [ZSAITrim(value) lowercaseString];
            if ([lower isEqual:@"unlimited"] || [lower isEqual:@"infinite"] ||
                [lower isEqual:@"inf"] || [lower isEqual:@"∞"]) {
                return ZSAILoc(@"الرصيد: لانهائي (المزود يفيد بعدم وجود حد).",
                               @"Balance: Unlimited (the provider reports no limit).");
            }
        }
    }

    // DeepSeek: {is_available, balance_infos:[{currency,total_balance,…}]}
    NSArray *infos = [json[@"balance_infos"] isKindOfClass:NSArray.class]
        ? json[@"balance_infos"] : nil;
    if (infos.count) {
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (id entry in infos) {
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            NSNumber *total = ZSAINumberValue(entry[@"total_balance"]);
            if (!total) continue;
            [parts addObject:ZSAIMoneyText(total,
                [entry[@"currency"] isKindOfClass:NSString.class] ? entry[@"currency"] : @"USD")];
        }
        if (parts.count) {
            BOOL available = ![json[@"is_available"] respondsToSelector:@selector(boolValue)] ||
                             [json[@"is_available"] boolValue];
            return [NSString stringWithFormat:ZSAILoc(@"الرصيد المتبقي: %@%@",
                                                      @"Remaining balance: %@%@"),
                    [parts componentsJoinedByString:@" + "],
                    available ? @"" : ZSAILoc(@" (غير كافٍ لطلبات جديدة)",
                                              @" (not sufficient for new requests)")];
        }
        return nil;
    }

    // OpenRouter key: {data:{limit, limit_remaining, usage,…}} — a null
    // limit_remaining is the provider explicitly reporting no per-key cap.
    if ([data objectForKey:@"limit_remaining"] &&
        [data objectForKey:@"usage"]) {
        id remaining = data[@"limit_remaining"];
        NSNumber *usage = ZSAINumberValue(data[@"usage"]);
        if (remaining == NSNull.null) {
            return [NSString stringWithFormat:ZSAILoc(
                @"حد هذا المفتاح: لانهائي (المزود يفيد بعدم وجود حد للمفتاح). المستخدَم: %@.",
                @"This key's limit: Unlimited (the provider reports no per-key cap). Used: %@."),
                usage ? ZSAIMoneyText(usage, @"USD") : @"—"];
        }
        NSNumber *remainingNumber = ZSAINumberValue(remaining);
        if (remainingNumber) {
            return [NSString stringWithFormat:ZSAILoc(
                @"المتبقي من حد هذا المفتاح: %@. المستخدَم: %@.",
                @"Remaining on this key's limit: %@. Used: %@."),
                ZSAIMoneyText(remainingNumber, @"USD"),
                usage ? ZSAIMoneyText(usage, @"USD") : @"—"];
        }
        return nil;
    }

    // Legacy credit_grants: {total_granted, total_used, total_available}
    NSNumber *available = ZSAINumberValue(data[@"total_available"]);
    if (available) {
        NSNumber *used = ZSAINumberValue(data[@"total_used"]);
        NSNumber *granted = ZSAINumberValue(data[@"total_granted"]);
        if (used && granted) {
            return [NSString stringWithFormat:ZSAILoc(
                @"الرصيد المتبقي: %@ (استُخدم %@ من %@).",
                @"Remaining balance: %@ (used %@ of %@)."),
                ZSAIMoneyText(available, @"USD"), ZSAIMoneyText(used, @"USD"),
                ZSAIMoneyText(granted, @"USD")];
        }
        return [NSString stringWithFormat:ZSAILoc(@"الرصيد المتبقي: %@.",
                                                  @"Remaining balance: %@."),
                ZSAIMoneyText(available, @"USD")];
    }

    // OpenRouter credits: {data:{total_credits,total_usage}}
    NSNumber *credits = ZSAINumberValue(data[@"total_credits"]);
    NSNumber *creditUsage = ZSAINumberValue(data[@"total_usage"]);
    if (credits && creditUsage) {
        return [NSString stringWithFormat:ZSAILoc(
            @"الرصيد المتبقي: %@ (استُخدم %@ من %@).",
            @"Remaining balance: %@ (used %@ of %@)."),
            ZSAIMoneyText(@(credits.doubleValue - creditUsage.doubleValue), @"USD"),
            ZSAIMoneyText(creditUsage, @"USD"), ZSAIMoneyText(credits, @"USD")];
    }
    return nil;
}

static void ZSAIFetchBalance(ZSAIProvider provider, NSString *baseURL, NSString *apiKey,
                             ZSAIBalanceBlock completion) {
    if (!apiKey.length) {
        completion(ZSAIBalanceUnavailable(ZSAILoc(
            @"لا يوجد مفتاح محفوظ لهذا المزود بعد.",
            @"No key is saved for this provider yet.")));
        return;
    }
    if (provider == ZSAIProviderClaude) {
        completion(ZSAIBalanceUnavailable(ZSAILoc(
            @"Claude لا يوفر أي واجهة برمجية لقراءة الرصيد بالمفتاح العادي؛ الرصيد يظهر فقط في صفحة الفوترة في Claude Console.",
            @"Claude offers no API to read the balance with a normal key; the balance is shown only on the Billing page in the Claude Console.")));
        return;
    }
    if (provider == ZSAIProviderGemini) {
        completion(ZSAIBalanceUnavailable(ZSAILoc(
            @"Gemini لا يوفر أي واجهة برمجية لقراءة الرصيد أو الحصة المتبقية بمفتاح API؛ تظهر فقط في صفحات الاستخدام والفوترة في Google AI Studio.",
            @"Gemini offers no API to read the remaining balance or quota with an API key; it is shown only on the Usage and Billing pages in Google AI Studio.")));
        return;
    }
    NSDictionary *bearer = @{@"Authorization": [@"Bearer " stringByAppendingString:apiKey]};
    if (provider == ZSAIProviderOpenAI) {
        // Best effort: the legacy grants endpoint; then, for Admin keys
        // only, the official costs endpoint (spend, clearly labelled).
        ZSAIGETJSON(@"https://api.openai.com/v1/dashboard/billing/credit_grants", bearer,
                    ^(NSDictionary *json, NSInteger status) {
            NSString *text = status >= 200 && status < 300 ? ZSAIParseBalanceJSON(json) : nil;
            if (text) { completion(text); return; }
            if (![apiKey hasPrefix:@"sk-admin-"]) {
                completion(ZSAIBalanceUnavailable(ZSAILoc(
                    @"OpenAI لا يوفر واجهة رسمية لقراءة الرصيد المتبقي بالمفتاح العادي؛ يظهر الرصيد في صفحة الفوترة في platform.openai.com.",
                    @"OpenAI provides no official API to read the remaining balance with a normal key; the balance is shown on the Billing page at platform.openai.com.")));
                return;
            }
            NSTimeInterval start = NSDate.date.timeIntervalSince1970 - 30 * 24 * 3600;
            NSString *url = [NSString stringWithFormat:
                @"https://api.openai.com/v1/organization/costs?start_time=%lld&limit=31",
                (long long)start];
            ZSAIGETJSON(url, bearer, ^(NSDictionary *costs, NSInteger costStatus) {
                double spent = 0;
                BOOL found = NO;
                NSArray *buckets = [costs[@"data"] isKindOfClass:NSArray.class]
                    ? costs[@"data"] : @[];
                for (id bucket in buckets) {
                    if (![bucket isKindOfClass:NSDictionary.class]) continue;
                    NSArray *results = [bucket[@"results"] isKindOfClass:NSArray.class]
                        ? bucket[@"results"] : @[];
                    for (id result in results) {
                        if (![result isKindOfClass:NSDictionary.class]) continue;
                        NSDictionary *amount = [result[@"amount"] isKindOfClass:NSDictionary.class]
                            ? result[@"amount"] : nil;
                        NSNumber *value = ZSAINumberValue(amount[@"value"]);
                        if (value) { spent += value.doubleValue; found = YES; }
                    }
                }
                if (costStatus >= 200 && costStatus < 300 && found) {
                    completion([NSString stringWithFormat:ZSAILoc(
                        @"الرصيد المتبقي: غير متاح من المزود. المصروف في آخر 30 يوماً (بمفتاح Admin): %@.",
                        @"Remaining balance: not available from the provider. Spent in the last 30 days (Admin key): %@."),
                        ZSAIMoneyText(@(spent), @"USD")]);
                } else {
                    completion(ZSAIBalanceUnavailable(ZSAILoc(
                        @"تعذرت قراءة المصروف بمفتاح Admin أيضاً؛ تحقق من الرصيد في صفحة الفوترة في platform.openai.com.",
                        @"Spend could not be read with the Admin key either; check the balance on the Billing page at platform.openai.com.")));
                }
            });
        });
        return;
    }
    // OpenAI-compatible custom: try the documented/known shapes on the
    // user's own host only, in order, and stop at the first real answer.
    NSString *base = baseURL.length ? baseURL : @"https://api.openai.com/v1";
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    NSURL *baseParsed = [NSURL URLWithString:base];
    NSString *origin = baseParsed.scheme.length && baseParsed.host.length
        ? [NSString stringWithFormat:@"%@://%@", baseParsed.scheme, baseParsed.host] : base;
    NSArray<NSString *> *candidates = @[
        [origin stringByAppendingString:@"/user/balance"],                 // DeepSeek
        [base stringByAppendingString:@"/key"],                            // OpenRouter
        [base stringByAppendingString:@"/credits"],                        // OpenRouter
        [base stringByAppendingString:@"/dashboard/billing/credit_grants"],
    ];
    __block void (^tryNext)(NSUInteger) = nil;
    void (^attempt)(NSUInteger) = ^(NSUInteger index) {
        if (index >= candidates.count) {
            completion(ZSAIBalanceUnavailable(ZSAILoc(
                @"هذا المزود المتوافق لا يعرض رصيداً عبر النقاط المعروفة (DeepSeek /user/balance أو OpenRouter /key أو credit_grants). تحقق من رصيدك في لوحة المزود.",
                @"This compatible provider exposes no balance through the known endpoints (DeepSeek /user/balance, OpenRouter /key, or credit_grants). Check your balance in the provider's dashboard.")));
            return;
        }
        ZSAIGETJSON(candidates[index], bearer, ^(NSDictionary *json, NSInteger status) {
            NSString *text = status >= 200 && status < 300 ? ZSAIParseBalanceJSON(json) : nil;
            if (text) completion(text);
            else tryNext(index + 1);
        });
    };
    tryNext = attempt;
    attempt(0);
}

#pragma mark - Settings

@interface ZSAISettingsViewController : UIViewController <UITextFieldDelegate>
@property (nonatomic, strong) UISegmentedControl *providerControl;
@property (nonatomic, strong) UITextField *modelField;
@property (nonatomic, strong) UITextField *baseField;
@property (nonatomic, strong) UITextField *keyField;
@property (nonatomic, strong) UIView *baseRow;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UIButton *testButton;
@property (nonatomic, strong) UILabel *balanceLabel;
@property (nonatomic, strong) UILabel *balanceCheckedLabel;
@property (nonatomic, strong) UIButton *balanceButton;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *balanceCheckedProviders;
@property (nonatomic, assign) ZSAIProvider provider;
@property (nonatomic, strong) UIStackView *stackView;
@property (nonatomic, assign) BOOL didAnimateIn;
@end

@implementation ZSAISettingsViewController

- (UITextField *)fieldWithPlaceholder:(NSString *)placeholder secure:(BOOL)secure {
    UITextField *field = [UITextField new];
    field.placeholder = placeholder;
    field.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightRegular];
    field.textAlignment = NSTextAlignmentLeft;
    field.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.spellCheckingType = UITextSpellCheckingTypeNo;
    field.secureTextEntry = secure;
    field.backgroundColor = [UIColor.secondarySystemGroupedBackgroundColor
                             colorWithAlphaComponent:0.55];
    field.layer.cornerRadius = 14;
    field.layer.cornerCurve = kCACornerCurveContinuous;
    field.layer.borderWidth = 1;
    field.layer.borderColor = [UIColor.separatorColor colorWithAlphaComponent:0.55].CGColor;
    field.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 1)];
    field.leftViewMode = UITextFieldViewModeAlways;
    field.delegate = self;
    [field.heightAnchor constraintEqualToConstant:50].active = YES;
    return field;
}

- (UIView *)sectionWithIcon:(NSString *)symbol colorKey:(NSString *)colorKey
                      title:(NSString *)title content:(UIView *)content {
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    UIStackView *header = [UIStackView new];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.spacing = 12;
    header.alignment = UIStackViewAlignmentCenter;
    [header addArrangedSubview:ZSAIIconView(symbol, [ZSTheme colorForKey:colorKey])];
    [header addArrangedSubview:ZSAILabel(title, 17, YES, nil)];
    [stack addArrangedSubview:header];
    [stack addArrangedSubview:content];
    UIView *card = [UIView new];
    ZSAIApplyGlass(card, 20);
    ZSAIApplySoftShadow(card);
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
    ]];
    return card;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZSAILoc(@"إعدادات الذكاء الاصطناعي", @"AI Settings");
    [ZSTheme applyToViewController:self];
    ZSAIApplyGlassNavBar(self);
    self.view.backgroundColor = ZSTheme.backgroundColor;
    self.view.clipsToBounds = YES;
    ZSAIAddAmbientGlow(self.view);
    self.view.semanticContentAttribute = ZSAISemantic();
    self.provider = ZSAICurrentProvider();

    UIScrollView *scroll = [UIScrollView new];
    scroll.backgroundColor = UIColor.clearColor;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [self.view addSubview:scroll];
    UIStackView *stack = [UIStackView new];
    self.stackView = stack;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 18;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:20],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-20],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-32],
    ]];

    UILabel *note = ZSAILabel(ZSAILoc(
        @"لا يوجد مفتاح مدمج في التطبيق. تحتاج مفتاح API خاصاً بك واتصالاً بالإنترنت، ويُحفظ المفتاح في Keychain على جهازك فقط ولا يُرسل إلا إلى المزود الذي تختاره.",
        @"There is no built-in key in the app. You need your own API key and an internet connection. The key is stored only in the Keychain on your device and is sent only to the provider you choose."),
        14, NO, UIColor.secondaryLabelColor);
    UIView *noteCard = [UIView new];
    ZSAIApplyGlass(noteCard, 20);
    note.translatesAutoresizingMaskIntoConstraints = NO;
    [noteCard addSubview:note];
    [NSLayoutConstraint activateConstraints:@[
        [note.topAnchor constraintEqualToAnchor:noteCard.topAnchor constant:16],
        [note.leadingAnchor constraintEqualToAnchor:noteCard.leadingAnchor constant:16],
        [note.trailingAnchor constraintEqualToAnchor:noteCard.trailingAnchor constant:-16],
        [note.bottomAnchor constraintEqualToAnchor:noteCard.bottomAnchor constant:-16],
    ]];
    [stack addArrangedSubview:noteCard];

    self.providerControl = [[UISegmentedControl alloc] initWithItems:
                            @[@"OpenAI", @"Gemini", @"Claude", ZSAILoc(@"مخصص", @"Custom")]];
    self.providerControl.selectedSegmentIndex = self.provider;
    self.providerControl.selectedSegmentTintColor = ZSAIAccent();
    [self.providerControl setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.whiteColor}
                                        forState:UIControlStateSelected];
    [self.providerControl addTarget:self action:@selector(providerChanged)
                   forControlEvents:UIControlEventValueChanged];
    [self.providerControl.heightAnchor constraintEqualToConstant:44].active = YES;
    [stack addArrangedSubview:[self sectionWithIcon:@"server.rack" colorKey:@"ai-provider"
                                              title:ZSAILoc(@"المزود", @"Provider") content:self.providerControl]];

    self.modelField = [self fieldWithPlaceholder:ZSAILoc(@"اسم النموذج", @"Model name") secure:NO];
    [stack addArrangedSubview:[self sectionWithIcon:@"cpu.fill" colorKey:@"ai-model"
                                              title:ZSAILoc(@"النموذج", @"Model") content:self.modelField]];

    self.baseField = [self fieldWithPlaceholder:@"https://api.openai.com/v1" secure:NO];
    self.baseField.keyboardType = UIKeyboardTypeURL;
    UILabel *baseHint = ZSAILabel(ZSAILoc(
        @"يُستخدم فقط مع مزود «مخصص»، ويُرسل الطلب إلى {base}/chat/completions.",
        @"Used only with the Custom provider; requests go to {base}/chat/completions."),
        13, NO, UIColor.secondaryLabelColor);
    UIStackView *baseStack = [UIStackView new];
    baseStack.axis = UILayoutConstraintAxisVertical;
    baseStack.spacing = 8;
    [baseStack addArrangedSubview:self.baseField];
    [baseStack addArrangedSubview:baseHint];
    self.baseRow = [self sectionWithIcon:@"link" colorKey:@"ai-base"
                                   title:ZSAILoc(@"رابط القاعدة (Base URL)", @"Base URL") content:baseStack];
    [stack addArrangedSubview:self.baseRow];

    self.keyField = [self fieldWithPlaceholder:ZSAILoc(@"الصق مفتاح API هنا", @"Paste your API key here") secure:YES];
    UIButton *eye = [UIButton buttonWithType:UIButtonTypeSystem];
    [eye setImage:[UIImage systemImageNamed:@"eye"] forState:UIControlStateNormal];
    eye.tintColor = UIColor.secondaryLabelColor;
    [eye addTarget:self action:@selector(toggleKeyVisibility) forControlEvents:UIControlEventTouchUpInside];
    [eye.widthAnchor constraintEqualToConstant:44].active = YES;
    self.keyField.rightView = eye;
    self.keyField.rightViewMode = UITextFieldViewModeAlways;
    [stack addArrangedSubview:[self sectionWithIcon:@"key.fill" colorKey:@"ai-key"
                                              title:ZSAILoc(@"مفتاح API", @"API Key") content:self.keyField]];

    UIButton *saveButton = ZSAIButton(ZSAILoc(@"حفظ", @"Save"), @"checkmark.circle.fill", YES, self, @selector(saveTapped));
    self.testButton = ZSAIButton(ZSAILoc(@"اختبار الاتصال", @"Test Connection"), @"antenna.radiowaves.left.and.right", NO,
                                 self, @selector(testTapped));
    UIButton *clearButton = ZSAIButton(ZSAILoc(@"مسح المفتاح", @"Clear Key"), @"trash", NO, self, @selector(clearKeyTapped));
    UIButtonConfiguration *clearConfig = clearButton.configuration;
    clearConfig.baseForegroundColor = UIColor.systemRedColor;
    clearConfig.baseBackgroundColor = [UIColor.systemRedColor colorWithAlphaComponent:0.12];
    clearButton.configuration = clearConfig;
    [stack addArrangedSubview:saveButton];
    [stack addArrangedSubview:self.testButton];
    UILabel *testHint = ZSAILabel(ZSAILoc(
        @"اختبار الاتصال يرسل طلباً حقيقياً صغيراً إلى المزود، وقد يستهلك جزءاً بسيطاً من حصتك.",
        @"Test Connection sends one small real request to the provider and may use a tiny part of your quota."),
        13, NO, UIColor.secondaryLabelColor);
    testHint.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:testHint];
    [stack addArrangedSubview:clearButton];

    self.balanceLabel = ZSAILabel(@"", 15, NO, nil);
    self.balanceCheckedLabel = ZSAILabel(@"", 13, NO, UIColor.secondaryLabelColor);
    self.balanceButton = ZSAIButton(ZSAILoc(@"تحديث الرصيد", @"Refresh Balance"),
                                    @"arrow.clockwise", NO, self, @selector(balanceTapped));
    UIStackView *balanceStack = [UIStackView new];
    balanceStack.axis = UILayoutConstraintAxisVertical;
    balanceStack.spacing = 8;
    [balanceStack addArrangedSubview:self.balanceLabel];
    [balanceStack addArrangedSubview:self.balanceCheckedLabel];
    [balanceStack addArrangedSubview:self.balanceButton];
    [stack addArrangedSubview:[self sectionWithIcon:@"wallet.pass.fill" colorKey:@"ai-balance"
                                              title:ZSAILoc(@"الرصيد والحصة", @"Balance & Quota")
                                            content:balanceStack]];

    UIStackView *statusRow = [UIStackView new];
    statusRow.axis = UILayoutConstraintAxisHorizontal;
    statusRow.spacing = 10;
    statusRow.alignment = UIStackViewAlignmentCenter;
    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:
                    UIActivityIndicatorViewStyleMedium];
    self.spinner.hidesWhenStopped = YES;
    self.statusLabel = ZSAILabel(@"", 14, NO, UIColor.secondaryLabelColor);
    [statusRow addArrangedSubview:self.spinner];
    [statusRow addArrangedSubview:self.statusLabel];
    [stack addArrangedSubview:statusRow];

    [self loadProviderFieldsAnimated:NO];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.view.backgroundColor = ZSTheme.backgroundColor;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.didAnimateIn || UIAccessibilityIsReduceMotionEnabled()) return;
    self.didAnimateIn = YES;
    [self.stackView.arrangedSubviews enumerateObjectsUsingBlock:
        ^(UIView *view, NSUInteger index, BOOL *stop) {
        view.alpha = 0;
        view.transform = CGAffineTransformMakeTranslation(0, 16);
        [UIView animateWithDuration:0.5 delay:index * 0.05
              usingSpringWithDamping:0.85 initialSpringVelocity:0.5
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
                             view.alpha = 1;
                             view.transform = CGAffineTransformIdentity;
                         } completion:nil];
    }];
}

- (void)loadProviderFieldsAnimated:(BOOL)animated {
    self.modelField.text = ZSAIModelForProvider(self.provider);
    self.baseField.text = ZSAIBaseURL();
    self.keyField.text = ZSAIAPIKey(self.provider) ?: @"";
    BOOL showBase = self.provider == ZSAIProviderCustom;
    void (^apply)(void) = ^{
        self.baseRow.hidden = !showBase;
        self.baseRow.alpha = showBase ? 1 : 0;
    };
    if (animated) {
        [UIView animateWithDuration:0.3 delay:0 usingSpringWithDamping:0.85
              initialSpringVelocity:0.4 options:UIViewAnimationOptionCurveEaseInOut
                         animations:apply completion:nil];
    } else apply();
    [self showCachedBalance];
    if (ZSAIAPIKey(self.provider).length &&
        ![self.balanceCheckedProviders containsObject:@(self.provider)]) {
        [self refreshBalance];
    }
    self.statusLabel.textColor = UIColor.secondaryLabelColor;
    self.statusLabel.text = ZSAIAPIKey(self.provider).length
        ? [NSString stringWithFormat:ZSAILoc(@"يوجد مفتاح محفوظ لمزود %@.",
                                             @"A key is saved for %@."),
           ZSAIProviderTitle(self.provider)]
        : [NSString stringWithFormat:ZSAILoc(@"لا يوجد مفتاح محفوظ لمزود %@ بعد.",
                                             @"No key is saved for %@ yet."),
           ZSAIProviderTitle(self.provider)];
}

- (BOOL)saveCurrentFields {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setInteger:self.provider forKey:@"ZSAIProvider"];
    NSString *model = ZSAITrim(self.modelField.text);
    if (model.length) {
        [defaults setObject:model forKey:[@"ZSAIModel." stringByAppendingString:
                                          ZSAIProviderAccount(self.provider)]];
        // Saving the Gemini model field is an explicit choice from now
        // on (the field was loaded through ZSAIModelForProvider, so an
        // untouched build-100 default has already been migrated): never
        // migrate this value away, even if it is gemini-3.8-flash.
        if (self.provider == ZSAIProviderGemini) {
            [defaults setBool:YES forKey:ZSAIGeminiLiteMigrationKey];
        }
    }
    NSString *base = ZSAITrim(self.baseField.text);
    if (base.length) [defaults setObject:base forKey:@"ZSAIBaseURL"];
    NSString *key = ZSAITrim(self.keyField.text);
    BOOL ok = ZSAIKeychainSet(ZSAIProviderAccount(self.provider), key);
    if (!ok) {
        self.statusLabel.text = ZSAILoc(@"تعذر حفظ المفتاح في Keychain على هذا الجهاز. جرّب مجدداً بعد فتح قفل الجهاز.", @"Could not save the key in the Keychain on this device. Unlock the device and try again.");
        self.statusLabel.textColor = UIColor.systemRedColor;
    }
    return ok;
}

- (void)providerChanged {
    [self saveCurrentFields]; // keep the previous provider's model/key intact
    self.provider = (ZSAIProvider)self.providerControl.selectedSegmentIndex;
    [NSUserDefaults.standardUserDefaults setInteger:self.provider forKey:@"ZSAIProvider"];
    [self loadProviderFieldsAnimated:YES];
    UISelectionFeedbackGenerator *feedback = [UISelectionFeedbackGenerator new];
    [feedback selectionChanged];
}

- (void)toggleKeyVisibility {
    self.keyField.secureTextEntry = !self.keyField.secureTextEntry;
    UIButton *eye = (UIButton *)self.keyField.rightView;
    [eye setImage:[UIImage systemImageNamed:self.keyField.secureTextEntry ? @"eye" : @"eye.slash"]
         forState:UIControlStateNormal];
}

- (void)saveTapped {
    [self.view endEditing:YES];
    if ([self saveCurrentFields]) {
        self.statusLabel.textColor = UIColor.systemGreenColor;
        self.statusLabel.text = [NSString stringWithFormat:ZSAILoc(
            @"حُفظت إعدادات %@. يمكنك التبديل بين المزودين والنماذج في أي وقت.",
            @"%@ settings saved. You can switch providers and models at any time."),
            ZSAIProviderTitle(self.provider)];
        [ZSTheme playCompletionFeedback];
    }
}

- (void)clearKeyTapped {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:ZSAILoc(@"مسح المفتاح", @"Clear Key")
                         message:[NSString stringWithFormat:ZSAILoc(
                             @"سيُحذف مفتاح %@ من Keychain نهائياً.",
                             @"The %@ key will be permanently deleted from the Keychain."),
                             ZSAIProviderTitle(self.provider)]
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"إلغاء", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"مسح", @"Clear") style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        ZSAIKeychainSet(ZSAIProviderAccount(self.provider), nil);
        self.keyField.text = @"";
        self.statusLabel.textColor = UIColor.secondaryLabelColor;
        self.statusLabel.text = ZSAILoc(@"حُذف المفتاح.", @"Key deleted.");
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSString *)balanceDefaultsKey:(NSString *)suffix {
    return [NSString stringWithFormat:@"ZSAIBalance.%@.%@",
            ZSAIProviderAccount(self.provider), suffix];
}

- (void)showCachedBalance {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *cached = [defaults stringForKey:[self balanceDefaultsKey:@"text"]];
    double checked = [defaults doubleForKey:[self balanceDefaultsKey:@"checked"]];
    self.balanceLabel.text = cached.length ? cached
        : ZSAILoc(@"الرصيد: لم يُفحص بعد. اضغط «تحديث الرصيد».",
                  @"Balance: not checked yet. Tap Refresh Balance.");
    if (checked > 0) {
        NSDateFormatter *formatter = [NSDateFormatter new];
        formatter.dateStyle = NSDateFormatterMediumStyle;
        formatter.timeStyle = NSDateFormatterShortStyle;
        formatter.locale = [NSLocale localeWithLocaleIdentifier:ZSAIIsEnglish() ? @"en" : @"ar"];
        self.balanceCheckedLabel.text = [NSString stringWithFormat:
            ZSAILoc(@"آخر فحص: %@", @"Last checked: %@"),
            [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:checked]]];
    } else {
        self.balanceCheckedLabel.text = @"";
    }
}

- (void)balanceTapped {
    [self.view endEditing:YES];
    if (![self saveCurrentFields]) return;
    [self refreshBalance];
}

- (void)refreshBalance {
    if (!self.balanceCheckedProviders) self.balanceCheckedProviders = [NSMutableSet set];
    [self.balanceCheckedProviders addObject:@(self.provider)];
    ZSAIProvider provider = self.provider;
    self.balanceButton.enabled = NO;
    self.balanceLabel.text = ZSAILoc(@"جارٍ فحص الرصيد عند المزود…",
                                     @"Checking the balance with the provider…");
    __weak typeof(self) weakSelf = self;
    ZSAIFetchBalance(provider, ZSAIBaseURL(), ZSAIAPIKey(provider), ^(NSString *text) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSString *account = ZSAIProviderAccount(provider);
        [defaults setObject:text ?: @"" forKey:
            [NSString stringWithFormat:@"ZSAIBalance.%@.text", account]];
        [defaults setDouble:NSDate.date.timeIntervalSince1970 forKey:
            [NSString stringWithFormat:@"ZSAIBalance.%@.checked", account]];
        if (self.provider == provider) {
            self.balanceButton.enabled = YES;
            [self showCachedBalance];
        }
    });
}

- (void)testTapped {
    [self.view endEditing:YES];
    if (![self saveCurrentFields]) return;
    NSString *key = ZSAIAPIKey(self.provider);
    if (!key.length) {
        self.statusLabel.textColor = UIColor.systemRedColor;
        self.statusLabel.text = ZSAILoc(@"الصق مفتاح API أولاً ثم اختبر الاتصال.", @"Paste an API key first, then test the connection.");
        return;
    }
    self.testButton.enabled = NO;
    [self.spinner startAnimating];
    self.statusLabel.textColor = UIColor.secondaryLabelColor;
    self.statusLabel.text = [NSString stringWithFormat:ZSAILoc(@"جارٍ اختبار الاتصال بـ %@…",
                                                               @"Testing the connection to %@…"),
                             ZSAIProviderTitle(self.provider)];
    __weak typeof(self) weakSelf = self;
    ZSAISendRequest(self.provider, ZSAIModelForProvider(self.provider), ZSAIBaseURL(), key,
                    nil, @[], ZSAILoc(@"رد بكلمة واحدة فقط: تم", @"Reply with one word only: OK"), nil,
                    ^(NSString *reply, NSString *errorText) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self.spinner stopAnimating];
        self.testButton.enabled = YES;
        if (reply.length) {
            self.statusLabel.textColor = UIColor.systemGreenColor;
            self.statusLabel.text = [NSString stringWithFormat:ZSAILoc(
                @"الاتصال ناجح. رد النموذج: %@", @"Connection successful. Model reply: %@"),
                ZSAITruncate(ZSAITrim(reply), 120)];
            [ZSTheme playCompletionFeedback];
        } else {
            self.statusLabel.textColor = UIColor.systemRedColor;
            self.statusLabel.text = errorText ?: ZSAILoc(@"فشل الاختبار دون رد من المزود. تحقق من الإنترنت والمفتاح واسم النموذج ثم حاول مجدداً.", @"The test failed with no reply from the provider. Check your internet, key, and model name, then try again.");
        }
    });
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

@end

#pragma mark - Project picker

@interface ZSAIProjectPickerViewController : UITableViewController <UISearchResultsUpdating>
@property (nonatomic, copy) ZSAIProjectBlock onPick;
@property (nonatomic, strong) NSArray<NSDictionary *> *projects;
@property (nonatomic, strong) NSArray<NSDictionary *> *visible;
@end

@implementation ZSAIProjectPickerViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = ZSAILoc(@"اختر مشروعاً", @"Choose a Project");
        self.projects = ZSAIScanProjects();
        self.visible = self.projects;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [ZSTheme applyToViewController:self];
    ZSAIApplyGlassNavBar(self);
    ZSAIApplyTableGlass(self);
    self.view.semanticContentAttribute = ZSAISemantic();
    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.searchBar.placeholder = ZSAILoc(@"بحث في المشاريع", @"Search projects");
    self.navigationItem.searchController = search;
    self.definesPresentationContext = YES;
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSString *query = ZSAITrim(searchController.searchBar.text);
    if (!query.length) {
        self.visible = self.projects;
    } else {
        NSPredicate *predicate = [NSPredicate predicateWithBlock:
            ^BOOL(NSDictionary *item, NSDictionary *bindings) {
                return [item[@"name"] rangeOfString:query
                                            options:NSCaseInsensitiveSearch].location != NSNotFound ||
                       [ZSAIProjectKindLabel(item[@"kind"]) rangeOfString:query
                                            options:NSCaseInsensitiveSearch].location != NSNotFound;
            }];
        self.visible = [self.projects filteredArrayUsingPredicate:predicate];
    }
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 1 : (NSInteger)self.visible.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? nil : (self.visible.count ? ZSAILoc(@"المشاريع", @"Projects")
                                                    : ZSAILoc(@"لا توجد مشاريع مطابقة", @"No matching projects"));
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"project"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"project"];
    }
    cell.backgroundColor = ZSAIGlassCellColor();
    if (indexPath.section == 0) {
        cell.textLabel.text = ZSAILoc(@"محادثة عامة", @"General chat");
        cell.detailTextLabel.text = ZSAILoc(@"بلا مشروع — شرح وأسئلة عامة", @"No project — explanations and general questions");
        cell.imageView.image = [UIImage systemImageNamed:@"bubble.left.and.bubble.right.fill"];
        [ZSTheme styleIconView:cell.imageView color:[ZSTheme colorForKey:@"ai-general"]];
    } else {
        NSDictionary *project = self.visible[indexPath.row];
        BOOL isIPA = [project[@"kind"] isEqual:@"ipa"];
        cell.textLabel.text = project[@"name"];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ • %@",
                                     ZSAIProjectKindLabel(project[@"kind"]),
                                     [project[@"path"] lastPathComponent]];
        cell.imageView.image = [UIImage systemImageNamed:isIPA ? @"shippingbox.fill"
                                                                : @"puzzlepiece.extension.fill"];
        [ZSTheme styleIconView:cell.imageView
                         color:isIPA ? ZSAIAccent() : [ZSTheme colorForKey:project[@"name"]]];
    }
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (!self.onPick) return;
    if (indexPath.section == 0) self.onPick(nil, nil);
    else {
        NSDictionary *project = self.visible[indexPath.row];
        self.onPick(project[@"path"], project[@"name"]);
    }
}

@end

#pragma mark - Project file picker

@interface ZSAIProjectFilePickerViewController : UITableViewController <UISearchResultsUpdating>
@property (nonatomic, copy) NSString *projectPath;
@property (nonatomic, copy) ZSAIFileBlock onPick;
@property (nonatomic, strong) NSArray<NSString *> *files;
@property (nonatomic, strong) NSArray<NSString *> *visible;
@end

@implementation ZSAIProjectFilePickerViewController

- (instancetype)initWithProjectPath:(NSString *)projectPath {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = ZSAILoc(@"ملف من المشروع", @"Project File");
        self.projectPath = projectPath;
        self.files = ZSAIProjectTextFiles(projectPath, 1000);
        self.visible = self.files;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [ZSTheme applyToViewController:self];
    ZSAIApplyGlassNavBar(self);
    ZSAIApplyTableGlass(self);
    self.view.semanticContentAttribute = ZSAISemantic();
    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.searchBar.placeholder = ZSAILoc(@"بحث في الملفات", @"Search files");
    self.navigationItem.searchController = search;
    self.definesPresentationContext = YES;
    if (!self.files.count) {
        UILabel *empty = ZSAILabel(ZSAILoc(@"لا توجد ملفات نصية في هذا المشروع.", @"There are no text files in this project."), 15, NO, UIColor.secondaryLabelColor);
        empty.textAlignment = NSTextAlignmentCenter;
        self.tableView.backgroundView = empty;
    }
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSString *query = ZSAITrim(searchController.searchBar.text);
    if (!query.length) self.visible = self.files;
    else {
        NSPredicate *predicate = [NSPredicate predicateWithBlock:
            ^BOOL(NSString *item, NSDictionary *bindings) {
                return [item rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound;
            }];
        self.visible = [self.files filteredArrayUsingPredicate:predicate];
    }
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.visible.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"file"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"file"];
    }
    NSString *relative = self.visible[indexPath.row];
    cell.backgroundColor = ZSAIGlassCellColor();
    cell.textLabel.text = relative.lastPathComponent;
    cell.detailTextLabel.text = relative;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.textLabel.textAlignment = NSTextAlignmentLeft;
    cell.detailTextLabel.textAlignment = NSTextAlignmentLeft;
    cell.imageView.image = [UIImage systemImageNamed:
                            [ZSTheme symbolForFileName:relative isDirectory:NO]];
    [ZSTheme styleIconView:cell.imageView
                     color:[ZSTheme colorForFileExtension:relative.pathExtension]
                      size:[ZSTheme fileIconTileSize]];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.onPick) self.onPick(self.visible[indexPath.row]);
}

@end

#pragma mark - Root (chats grouped per project)

@interface ZSAIRootViewController : UITableViewController
@property (nonatomic, strong) NSArray<NSMutableDictionary *> *groups;
@end

@implementation ZSAIRootViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) self.title = ZSAILoc(@"الذكاء الاصطناعي", @"AI");
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [ZSTheme applyToViewController:self];
    ZSAIApplyGlassNavBar(self);
    ZSAIApplyTableGlass(self);
    self.view.semanticContentAttribute = ZSAISemantic();
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"square.and.pencil"]
                style:UIBarButtonItemStylePlain target:self action:@selector(newChatTapped)];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"gearshape.fill"]
                style:UIBarButtonItemStylePlain target:self action:@selector(settingsTapped)];
    self.navigationItem.rightBarButtonItem.accessibilityLabel = ZSAILoc(@"محادثة جديدة", @"New chat");
    self.navigationItem.rightBarButtonItem.tintColor = ZSAIAccent();
    self.navigationItem.leftBarButtonItem.accessibilityLabel = ZSAILoc(@"إعدادات الذكاء الاصطناعي", @"AI Settings");
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.tableView.backgroundColor = UIColor.clearColor;
    self.groups = ZSAILoadAllGroups();
    [self.tableView reloadData];
}

- (void)settingsTapped {
    [self.navigationController pushViewController:[ZSAISettingsViewController new] animated:YES];
}

- (void)newChatTapped {
    ZSAIProjectPickerViewController *picker = [ZSAIProjectPickerViewController new];
    __weak typeof(self) weakSelf = self;
    picker.onPick = ^(NSString *path, NSString *name) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        ZSAIChatViewController *chat = [[ZSAIChatViewController alloc]
            initWithProjectPath:path projectName:name chatId:nil createNew:YES];
        [self.navigationController pushViewController:chat animated:YES];
    };
    [self.navigationController pushViewController:picker animated:YES];
}

- (NSArray *)chatsInGroup:(NSDictionary *)group {
    NSArray *chats = [group[@"chats"] isKindOfClass:NSArray.class] ? group[@"chats"] : @[];
    return [chats sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double ta = [a[@"updated"] doubleValue], tb = [b[@"updated"] doubleValue];
        return ta > tb ? NSOrderedAscending : (ta < tb ? NSOrderedDescending : NSOrderedSame);
    }];
}

// Section 0 = actions; sections 1... = one per project group.
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1 + (NSInteger)self.groups.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 2;
    return (NSInteger)[self chatsInGroup:self.groups[section - 1]].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return nil;
    NSDictionary *group = self.groups[section - 1];
    NSString *name = [group[@"projectName"] isKindOfClass:NSString.class] ? group[@"projectName"] : nil;
    return ZSAIDisplayGroupName(name);
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section != 0) return nil;
    ZSAIProvider provider = ZSAICurrentProvider();
    if (ZSAIAPIKey(provider).length) {
        return [NSString stringWithFormat:ZSAILoc(@"المزود الحالي: %@ — النموذج: %@",
                                                  @"Current provider: %@ — Model: %@"),
                ZSAIProviderTitle(provider), ZSAIModelForProvider(provider)];
    }
    return ZSAILoc(@"لا يوجد مفتاح API بعد. افتح الإعدادات وأضف مفتاحك الخاص؛ تحتاج أيضاً اتصالاً بالإنترنت.",
                   @"No API key yet. Open Settings and add your own key; you also need an internet connection.");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"root"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"root"];
    }
    cell.backgroundColor = ZSAIGlassCellColor();
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    if (indexPath.section == 0 && indexPath.row == 0) {
        cell.textLabel.text = ZSAILoc(@"محادثة جديدة", @"New chat");
        cell.detailTextLabel.text = ZSAILoc(@"اختر مشروعاً أو محادثة عامة",
                                            @"Choose a project or a general chat");
        cell.imageView.image = [UIImage systemImageNamed:@"sparkles"];
        [ZSTheme styleIconView:cell.imageView color:ZSAIAccent()];
    } else if (indexPath.section == 0) {
        cell.textLabel.text = ZSAILoc(@"إعدادات الذكاء الاصطناعي", @"AI Settings");
        cell.detailTextLabel.text = ZSAILoc(@"المزود والنموذج ومفتاح API",
                                            @"Provider, model, and API key");
        cell.imageView.image = [UIImage systemImageNamed:@"gearshape.fill"];
        [ZSTheme styleIconView:cell.imageView color:[ZSTheme colorForKey:@"ai-settings"]];
    } else {
        NSDictionary *group = self.groups[indexPath.section - 1];
        NSDictionary *chat = [self chatsInGroup:group][indexPath.row];
        NSString *chatTitle = [chat[@"title"] isKindOfClass:NSString.class] ? chat[@"title"] : nil;
        if ([chatTitle isEqual:@"محادثة جديدة"] || [chatTitle isEqual:@"New chat"]) {
            chatTitle = ZSAILoc(@"محادثة جديدة", @"New chat");
        }
        cell.textLabel.text = chatTitle.length ? chatTitle : ZSAILoc(@"محادثة", @"Chat");
        NSUInteger count = [chat[@"messages"] isKindOfClass:NSArray.class] ? [chat[@"messages"] count] : 0;
        NSDate *date = [NSDate dateWithTimeIntervalSince1970:[chat[@"updated"] doubleValue]];
        NSDateFormatter *formatter = [NSDateFormatter new];
        formatter.dateStyle = NSDateFormatterMediumStyle;
        formatter.timeStyle = NSDateFormatterShortStyle;
        formatter.locale = [NSLocale localeWithLocaleIdentifier:ZSAIIsEnglish() ? @"en" : @"ar"];
        cell.detailTextLabel.text = [NSString stringWithFormat:ZSAILoc(@"%@ — %lu رسالة",
                                                                      @"%@ — %lu messages"),
                                     [formatter stringFromDate:date], (unsigned long)count];
        BOOL general = ![group[@"projectPath"] isKindOfClass:NSString.class] ||
                       ![group[@"projectPath"] length];
        cell.imageView.image = [UIImage systemImageNamed:general ? @"bubble.left.and.bubble.right.fill"
                                                                  : @"folder.fill"];
        NSString *name = [group[@"projectName"] isKindOfClass:NSString.class] ? group[@"projectName"] : ZSAILoc(@"عام", @"General");
        [ZSTheme styleIconView:cell.imageView color:[ZSTheme colorForKey:name]];
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) {
        if (indexPath.row == 0) [self newChatTapped];
        else [self settingsTapped];
        return;
    }
    NSDictionary *group = self.groups[indexPath.section - 1];
    NSDictionary *chat = [self chatsInGroup:group][indexPath.row];
    NSString *path = [group[@"projectPath"] isKindOfClass:NSString.class] && [group[@"projectPath"] length]
        ? group[@"projectPath"] : nil;
    NSString *name = [group[@"projectName"] isKindOfClass:NSString.class] ? group[@"projectName"] : nil;
    ZSAIChatViewController *controller = [[ZSAIChatViewController alloc]
        initWithProjectPath:path projectName:name chatId:chat[@"id"] createNew:NO];
    [self.navigationController pushViewController:controller animated:YES];
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section > 0;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) return nil;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *delete = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive title:ZSAILoc(@"حذف", @"Delete")
                          handler:^(UIContextualAction *action, UIView *sourceView,
                                    void (^completion)(BOOL)) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { completion(NO); return; }
        NSMutableDictionary *group = self.groups[indexPath.section - 1];
        NSDictionary *chat = [self chatsInGroup:group][indexPath.row];
        NSMutableArray *chats = group[@"chats"];
        for (NSUInteger i = 0; i < chats.count; i++) {
            if ([chats[i][@"id"] isEqual:chat[@"id"]]) { [chats removeObjectAtIndex:i]; break; }
        }
        ZSAISaveGroup(group);
        self.groups = ZSAILoadAllGroups();
        [self.tableView reloadData];
        completion(YES);
    }];
    delete.image = [UIImage systemImageNamed:@"trash"];
    return [UISwipeActionsConfiguration configurationWithActions:@[delete]];
}

@end


#pragma mark - Code blocks (fenced ```lang ... ``` rendered isolated)

/// Splits message text into prose / code segments:
/// [{kind: prose|code, text:…, language:…}]. An unterminated fence (a
/// reply still streaming in) treats the rest as code, so the block never
/// flashes as raw backticks.
static NSArray<NSDictionary *> *ZSAIParseCodeSegments(NSString *text) {
    NSMutableArray<NSDictionary *> *segments = [NSMutableArray array];
    if (!text.length) return segments;
    NSMutableArray<NSString *> *prose = [NSMutableArray array];
    NSMutableArray<NSString *> *code = nil;
    NSString *language = @"";
    void (^flushProse)(void) = ^{
        NSString *joined = ZSAITrim([prose componentsJoinedByString:@"\n"]);
        if (joined.length) [segments addObject:@{@"kind": @"prose", @"text": joined}];
        [prose removeAllObjects];
    };
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSString *trimmed = ZSAITrim(line);
        BOOL fence = [trimmed hasPrefix:@"```"] || [trimmed hasPrefix:@"~~~"];
        if (code) {
            if (fence) {
                [segments addObject:@{@"kind": @"code",
                                      @"text": [code componentsJoinedByString:@"\n"],
                                      @"language": language ?: @""}];
                code = nil;
                language = @"";
            } else {
                [code addObject:line];
            }
        } else if (fence) {
            flushProse();
            NSString *rest = ZSAITrim([trimmed substringFromIndex:3]);
            // Language is the first word after the fence, if any.
            language = rest.length ? [rest componentsSeparatedByCharactersInSet:
                                      NSCharacterSet.whitespaceCharacterSet].firstObject : @"";
            code = [NSMutableArray array];
        } else {
            [prose addObject:line];
        }
    }
    if (code) {
        [segments addObject:@{@"kind": @"code",
                              @"text": [code componentsJoinedByString:@"\n"],
                              @"language": language ?: @""}];
    } else {
        flushProse();
    }
    return segments;
}

/// Prose with `inline code` styled monospaced on a purple wash. The
/// backticks themselves are removed; unbalanced backticks stay literal.
static NSAttributedString *ZSAIProseAttributed(NSString *text, UIColor *color) {
    UIFont *font = [UIFont systemFontOfSize:16];
    NSDictionary *plain = @{NSFontAttributeName: font,
                            NSForegroundColorAttributeName: color};
    NSDictionary *inlineCode = @{
        NSFontAttributeName: [UIFont monospacedSystemFontOfSize:14.5 weight:UIFontWeightMedium],
        NSForegroundColorAttributeName: color,
        NSBackgroundColorAttributeName: [ZSAIAccent() colorWithAlphaComponent:0.18],
    };
    NSMutableAttributedString *result = [NSMutableAttributedString new];
    NSUInteger index = 0;
    while (index < text.length) {
        NSRange open = [text rangeOfString:@"`" options:0
                                     range:NSMakeRange(index, text.length - index)];
        if (open.location == NSNotFound) break;
        NSRange close = [text rangeOfString:@"`" options:0
                                      range:NSMakeRange(open.location + 1,
                                                        text.length - open.location - 1)];
        if (close.location == NSNotFound) break;
        NSString *inside = [text substringWithRange:
                            NSMakeRange(open.location + 1, close.location - open.location - 1)];
        if (!inside.length || [inside containsString:@"\n"]) {
            // Not inline code: emit through the opening backtick literally.
            [result appendAttributedString:[[NSAttributedString alloc]
                initWithString:[text substringWithRange:
                                NSMakeRange(index, open.location + 1 - index)]
                    attributes:plain]];
            index = open.location + 1;
            continue;
        }
        if (open.location > index) {
            [result appendAttributedString:[[NSAttributedString alloc]
                initWithString:[text substringWithRange:
                                NSMakeRange(index, open.location - index)]
                    attributes:plain]];
        }
        [result appendAttributedString:[[NSAttributedString alloc]
            initWithString:inside attributes:inlineCode]];
        index = close.location + 1;
    }
    if (index < text.length) {
        [result appendAttributedString:[[NSAttributedString alloc]
            initWithString:[text substringFromIndex:index] attributes:plain]];
    }
    return result;
}

@interface ZSAICodeCopyButton : UIButton
@property (nonatomic, copy) NSString *codeText;
@end

@implementation ZSAICodeCopyButton
@end

/// One isolated dark code block: language label + copy button (copies ONLY
/// this block's code) over LTR monospaced code that wraps safely, so long
/// lines never push the bubble off screen.
static UIView *ZSAICodeBlockView(NSString *code, NSString *language) {
    UIView *block = [UIView new];
    block.backgroundColor = [UIColor colorWithRed:0.07 green:0.07 blue:0.11 alpha:0.96];
    block.layer.cornerRadius = 14;
    block.layer.cornerCurve = kCACornerCurveContinuous;
    block.layer.borderWidth = 1;
    block.layer.borderColor = [ZSAIAccent() colorWithAlphaComponent:0.35].CGColor;
    block.clipsToBounds = YES;
    block.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;

    UILabel *languageLabel = ZSAILabel(language.length ? language : ZSAILoc(@"كود", @"Code"),
                                       12, YES, [UIColor.whiteColor colorWithAlphaComponent:0.75]);
    languageLabel.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    languageLabel.textAlignment = NSTextAlignmentLeft;

    ZSAICodeCopyButton *copyButton = [ZSAICodeCopyButton buttonWithType:UIButtonTypeSystem];
    copyButton.codeText = code ?: @"";
    UIButtonConfiguration *config = [UIButtonConfiguration plainButtonConfiguration];
    config.image = [UIImage systemImageNamed:@"doc.on.doc"];
    config.title = ZSAILoc(@"نسخ", @"Copy");
    config.imagePadding = 4;
    config.baseForegroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.9];
    config.contentInsets = NSDirectionalEdgeInsetsMake(4, 8, 4, 8);
    copyButton.configuration = config;
    copyButton.accessibilityLabel = ZSAILoc(@"نسخ الكود", @"Copy code");
    __weak ZSAICodeCopyButton *weakButton = copyButton;
    [copyButton addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        UIPasteboard.generalPasteboard.string = weakButton.codeText ?: @"";
        UIButtonConfiguration *done = weakButton.configuration;
        done.image = [UIImage systemImageNamed:@"checkmark"];
        done.title = ZSAILoc(@"تم النسخ", @"Copied");
        weakButton.configuration = done;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIButtonConfiguration *restore = weakButton.configuration;
            restore.image = [UIImage systemImageNamed:@"doc.on.doc"];
            restore.title = ZSAILoc(@"نسخ", @"Copy");
            weakButton.configuration = restore;
        });
    }] forControlEvents:UIControlEventTouchUpInside];

    UILabel *codeLabel = [UILabel new];
    codeLabel.text = code.length ? code : @" ";
    codeLabel.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    codeLabel.textColor = UIColor.whiteColor;
    codeLabel.numberOfLines = 0;
    codeLabel.lineBreakMode = NSLineBreakByCharWrapping;
    codeLabel.textAlignment = NSTextAlignmentLeft;
    codeLabel.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    [codeLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                               forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *header = [UIStackView new];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.spacing = 8;
    header.alignment = UIStackViewAlignmentCenter;
    header.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    [header addArrangedSubview:languageLabel];
    [header addArrangedSubview:copyButton];

    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 6;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [stack addArrangedSubview:header];
    [stack addArrangedSubview:codeLabel];
    [block addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:block.topAnchor constant:8],
        [stack.leadingAnchor constraintEqualToAnchor:block.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:block.trailingAnchor constant:-12],
        [stack.bottomAnchor constraintEqualToAnchor:block.bottomAnchor constant:-10],
    ]];
    return block;
}

#pragma mark - Message cells

@interface ZSAIMessageCell : UITableViewCell
@property (nonatomic, strong) UIView *bubble;
@property (nonatomic, strong) UILabel *roleLabel;
@property (nonatomic, strong) UIStackView *contentStack;
@property (nonatomic, strong) UILabel *attachmentLabel;
@property (nonatomic, strong) UIView *editCard;
@property (nonatomic, strong) UILabel *editTitleLabel;
@property (nonatomic, strong) UILabel *editSummaryLabel;
@property (nonatomic, strong) UILabel *editDiagLabel;
@property (nonatomic, strong) UIButton *undoButton;
@property (nonatomic, strong) NSLayoutConstraint *alignLeading;
@property (nonatomic, strong) NSLayoutConstraint *alignTrailing;
- (void)configureWithMessage:(NSDictionary *)message overrideText:(NSString *)overrideText;
@end

@implementation ZSAIMessageCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    self.backgroundColor = UIColor.clearColor;
    self.contentView.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;

    self.bubble = [UIView new];
    self.bubble.translatesAutoresizingMaskIntoConstraints = NO;
    ZSAIApplyGlass(self.bubble, 22);
    ZSAIApplySoftShadow(self.bubble);
    self.bubble.layer.shadowOpacity = 0.08;
    self.bubble.layer.shadowRadius = 12;
    [self.contentView addSubview:self.bubble];

    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 6;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.bubble addSubview:stack];

    self.roleLabel = ZSAILabel(@"", 12, YES, UIColor.secondaryLabelColor);
    self.contentStack = [UIStackView new];
    self.contentStack.axis = UILayoutConstraintAxisVertical;
    self.contentStack.spacing = 8;
    self.contentStack.alignment = UIStackViewAlignmentFill;
    self.attachmentLabel = ZSAILabel(@"", 13, NO, UIColor.secondaryLabelColor);
    [stack addArrangedSubview:self.roleLabel];
    [stack addArrangedSubview:self.contentStack];
    [stack addArrangedSubview:self.attachmentLabel];

    self.editCard = [UIView new];
    ZSAIApplyGlass(self.editCard, 18);
    UIStackView *editStack = [UIStackView new];
    editStack.axis = UILayoutConstraintAxisVertical;
    editStack.spacing = 6;
    editStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.editCard addSubview:editStack];
    [NSLayoutConstraint activateConstraints:@[
        [editStack.topAnchor constraintEqualToAnchor:self.editCard.topAnchor constant:12],
        [editStack.leadingAnchor constraintEqualToAnchor:self.editCard.leadingAnchor constant:12],
        [editStack.trailingAnchor constraintEqualToAnchor:self.editCard.trailingAnchor constant:-12],
        [editStack.bottomAnchor constraintEqualToAnchor:self.editCard.bottomAnchor constant:-12],
    ]];
    self.editTitleLabel = ZSAILabel(@"", 15, YES, nil);
    UIStackView *editHeader = [UIStackView new];
    editHeader.axis = UILayoutConstraintAxisHorizontal;
    editHeader.spacing = 8;
    editHeader.alignment = UIStackViewAlignmentCenter;
    UIImageView *editIcon = [[UIImageView alloc]
        initWithImage:[UIImage systemImageNamed:@"checkmark.seal.fill"]];
    editIcon.tintColor = ZSAIAccent();
    editIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [editIcon.widthAnchor constraintEqualToConstant:22].active = YES;
    [editIcon.heightAnchor constraintEqualToConstant:22].active = YES;
    [editHeader addArrangedSubview:editIcon];
    [editHeader addArrangedSubview:self.editTitleLabel];
    self.editSummaryLabel = ZSAILabel(@"", 14, NO, nil);
    self.editDiagLabel = ZSAILabel(@"", 13, NO, UIColor.secondaryLabelColor);
    self.undoButton = ZSAIButton(ZSAILoc(@"تراجع عن التعديل", @"Undo edit"),
                                 @"arrow.uturn.backward", NO, nil, nil);
    [editStack addArrangedSubview:editHeader];
    [editStack addArrangedSubview:self.editSummaryLabel];
    [editStack addArrangedSubview:self.editDiagLabel];
    [editStack addArrangedSubview:self.undoButton];
    [stack addArrangedSubview:self.editCard];

    self.alignLeading = [self.bubble.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor
                                                                   constant:12];
    self.alignTrailing = [self.bubble.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor
                                                                     constant:-12];
    [NSLayoutConstraint activateConstraints:@[
        [self.bubble.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:5],
        [self.bubble.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-5],
        [self.bubble.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.contentView.leadingAnchor constant:12],
        [self.bubble.trailingAnchor constraintLessThanOrEqualToAnchor:self.contentView.trailingAnchor constant:-12],
        [self.bubble.widthAnchor constraintLessThanOrEqualToAnchor:self.contentView.widthAnchor multiplier:0.84],
        [stack.topAnchor constraintEqualToAnchor:self.bubble.topAnchor constant:11],
        [stack.leadingAnchor constraintEqualToAnchor:self.bubble.leadingAnchor constant:14],
        [stack.trailingAnchor constraintEqualToAnchor:self.bubble.trailingAnchor constant:-14],
        [stack.bottomAnchor constraintEqualToAnchor:self.bubble.bottomAnchor constant:-11],
    ]];
    return self;
}

- (void)configureWithMessage:(NSDictionary *)message overrideText:(NSString *)overrideText {
    BOOL isUser = [message[@"role"] isEqual:@"user"];
    BOOL isEdit = [message[@"kind"] isEqual:@"edit"];
    BOOL isError = [message[@"kind"] isEqual:@"error"];
    self.roleLabel.text = isUser ? ZSAILoc(@"أنت", @"You")
                                 : (isEdit ? ZSAILoc(@"تم التعديل", @"Edited")
                                           : ZSAILoc(@"الذكاء الاصطناعي", @"AI"));
    self.roleLabel.textColor = isUser ? [UIColor.whiteColor colorWithAlphaComponent:0.85]
                                      : ZSAIAccent();
    NSString *bodyText = overrideText ?: ([message[@"text"] isKindOfClass:NSString.class]
                                          ? message[@"text"] : @"");
    UIColor *bodyColor = isUser ? UIColor.whiteColor
                                : (isError ? UIColor.systemRedColor : UIColor.labelColor);
    // Rebuild prose/code segments: fenced code gets its own dark block
    // with a copy button; everything else stays prose in the bubble.
    for (UIView *old in [self.contentStack.arrangedSubviews copy]) {
        [self.contentStack removeArrangedSubview:old];
        [old removeFromSuperview];
    }
    NSArray<NSDictionary *> *segments = ZSAIParseCodeSegments(bodyText);
    for (NSDictionary *segment in segments) {
        if ([segment[@"kind"] isEqual:@"code"]) {
            [self.contentStack addArrangedSubview:
                ZSAICodeBlockView(segment[@"text"], segment[@"language"])];
        } else {
            UILabel *prose = ZSAILabel(@"", 16, NO, bodyColor);
            prose.attributedText = ZSAIProseAttributed(segment[@"text"], bodyColor);
            prose.textAlignment = NSTextAlignmentNatural;
            [prose setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                   forAxis:UILayoutConstraintAxisHorizontal];
            [self.contentStack addArrangedSubview:prose];
        }
    }
    self.contentStack.hidden = !segments.count;
    NSString *attachment = [message[@"attachmentName"] isKindOfClass:NSString.class]
        ? message[@"attachmentName"] : nil;
    self.attachmentLabel.hidden = !attachment.length;
    self.attachmentLabel.text = attachment.length
        ? [ZSAILoc(@"مرفق: ", @"Attachment: ") stringByAppendingString:attachment] : @"";
    self.attachmentLabel.textColor = isUser ? [UIColor.whiteColor colorWithAlphaComponent:0.85]
                                            : UIColor.secondaryLabelColor;
    // User = solid vivid purple; assistant/error/edit = transparent glass.
    UIView *bubbleGlass = [self.bubble viewWithTag:ZSAIGlassTag];
    bubbleGlass.hidden = isUser;
    self.bubble.backgroundColor = isUser ? ZSAIAccent() : UIColor.clearColor;
    self.alignLeading.active = !isUser;
    self.alignTrailing.active = isUser;

    self.editCard.hidden = !isEdit;
    if (isEdit) {
        self.editTitleLabel.text = [NSString stringWithFormat:ZSAILoc(@"ملف: %@", @"File: %@"),
                                    message[@"file"] ?: @""];
        self.editSummaryLabel.text = [message[@"summary"] isKindOfClass:NSString.class]
            ? message[@"summary"] : @"";
        self.editSummaryLabel.hidden = !self.editSummaryLabel.text.length;
        NSInteger diag = [message[@"diagCount"] integerValue];
        NSString *diagText = [message[@"diagText"] isKindOfClass:NSString.class] ? message[@"diagText"] : @"";
        self.editDiagLabel.text = diag == 0
            ? ZSAILoc(@"فحص ما قبل البناء: لا أخطاء بنيوية.",
                      @"Pre-build check: no structural errors.")
            : [NSString stringWithFormat:ZSAILoc(@"فحص ما قبل البناء: %ld ملاحظة.%@",
                                                 @"Pre-build check: %ld notes.%@"),
               (long)diag, diagText.length ? [@"\n" stringByAppendingString:diagText] : @""];
        BOOL reverted = [message[@"reverted"] boolValue];
        self.undoButton.hidden = reverted;
        if (reverted) {
            self.editDiagLabel.text = [self.editDiagLabel.text
                stringByAppendingString:ZSAILoc(@"\nتم التراجع واستُعيدت النسخة السابقة.",
                                                @"\nUndone — the previous version was restored.")];
        }
    }
}

@end

@interface ZSAITypingCell : UITableViewCell
@property (nonatomic, strong) NSArray<UIView *> *dots;
- (void)startAnimatingDots;
@end

@implementation ZSAITypingCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    self.backgroundColor = UIColor.clearColor;
    UIView *bubble = [UIView new];
    bubble.translatesAutoresizingMaskIntoConstraints = NO;
    ZSAIApplyGlass(bubble, 22);
    ZSAIApplySoftShadow(bubble);
    bubble.layer.shadowOpacity = 0.08;
    bubble.layer.shadowRadius = 12;
    [self.contentView addSubview:bubble];
    UIStackView *row = [UIStackView new];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 6;
    row.alignment = UIStackViewAlignmentCenter;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [bubble addSubview:row];
    UILabel *label = ZSAILabel(ZSAILoc(@"يفكر", @"Thinking"), 14, NO, UIColor.secondaryLabelColor);
    [row addArrangedSubview:label];
    NSMutableArray *dots = [NSMutableArray array];
    for (int i = 0; i < 3; i++) {
        UIView *dot = [UIView new];
        dot.backgroundColor = ZSAIAccent();
        dot.layer.cornerRadius = 4;
        [dot.widthAnchor constraintEqualToConstant:8].active = YES;
        [dot.heightAnchor constraintEqualToConstant:8].active = YES;
        [row addArrangedSubview:dot];
        [dots addObject:dot];
    }
    self.dots = dots;
    [NSLayoutConstraint activateConstraints:@[
        [bubble.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12],
        [bubble.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:5],
        [bubble.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-5],
        [row.topAnchor constraintEqualToAnchor:bubble.topAnchor constant:12],
        [row.leadingAnchor constraintEqualToAnchor:bubble.leadingAnchor constant:14],
        [row.trailingAnchor constraintEqualToAnchor:bubble.trailingAnchor constant:-14],
        [row.bottomAnchor constraintEqualToAnchor:bubble.bottomAnchor constant:-12],
    ]];
    return self;
}

- (void)startAnimatingDots {
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    [self.dots enumerateObjectsUsingBlock:^(UIView *dot, NSUInteger index, BOOL *stop) {
        [dot.layer removeAllAnimations];
        CABasicAnimation *bounce = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
        bounce.fromValue = @0;
        bounce.toValue = @-5;
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        pulse.fromValue = @0.75;
        pulse.toValue = @1.15;
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @0.45;
        fade.toValue = @1.0;
        CAAnimationGroup *group = [CAAnimationGroup animation];
        group.animations = @[bounce, pulse, fade];
        group.duration = 0.42;
        group.autoreverses = YES;
        group.repeatCount = HUGE_VALF;
        group.beginTime = CACurrentMediaTime() + index * 0.14;
        group.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [dot.layer addAnimation:group forKey:@"typing"];
    }];
}

- (void)prepareForReuse {
    [super prepareForReuse];
    for (UIView *dot in self.dots) [dot.layer removeAllAnimations];
}

@end

#pragma mark - Chat

@implementation ZSAIChatViewController

- (instancetype)initWithProjectPath:(NSString *)projectPath projectName:(NSString *)projectName
                             chatId:(NSString *)chatId createNew:(BOOL)createNew {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    self.projectPath = projectPath.length ? projectPath.stringByStandardizingPath : nil;
    self.projectName = projectName.length ? projectName
        : (self.projectPath ? ZSAIProjectDisplayName(self.projectPath)
                            : ZSAILoc(@"محادثة عامة", @"General chat"));
    self.group = ZSAILoadGroup(self.projectPath, self.projectName);
    self.animateRow = -1;
    NSMutableArray *chats = self.group[@"chats"];
    if (!createNew && chatId.length) {
        for (NSMutableDictionary *candidate in chats) {
            if ([candidate[@"id"] isEqual:chatId]) { self.chat = candidate; break; }
        }
    }
    if (!createNew && !self.chat && chats.count) {
        NSArray *sorted = [chats sortedArrayUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                double ta = [a[@"updated"] doubleValue], tb = [b[@"updated"] doubleValue];
                return ta > tb ? NSOrderedAscending : NSOrderedSame;
            }];
        self.chat = sorted.firstObject;
    }
    if (self.chat) {
        self.chatInserted = YES;
        if (![self.chat[@"messages"] isKindOfClass:NSMutableArray.class]) {
            id existing = self.chat[@"messages"];
            self.chat[@"messages"] = [existing isKindOfClass:NSArray.class]
                ? [existing mutableCopy] : [NSMutableArray array];
        }
    } else {
        self.chat = ZSAINewChat();
        self.chatInserted = NO;
    }
    self.title = self.projectPath ? self.projectName : ZSAIDisplayGroupName(self.projectName);
    return self;
}

- (NSMutableArray *)messages {
    NSMutableArray *messages = self.chat[@"messages"];
    if (![messages isKindOfClass:NSMutableArray.class]) {
        messages = [NSMutableArray array];
        self.chat[@"messages"] = messages;
    }
    return messages;
}

- (void)persist {
    if (!self.chatInserted) {
        if (![self messages].count) return; // don't litter the list with empty chats
        [self.group[@"chats"] insertObject:self.chat atIndex:0];
        self.chatInserted = YES;
    }
    self.chat[@"updated"] = @(NSDate.date.timeIntervalSince1970);
    ZSAISaveGroup(self.group);
}

/// Explicit back: leave the chat and return to the app WITHOUT deleting
/// anything. The chat (and any mid-reveal reply) is saved first; an empty
/// never-used chat simply is not stored, as before.
- (void)exitChat {
    [self finishStreaming];
    [self persist];
    [self.view endEditing:YES];
    UINavigationController *nav = self.navigationController;
    if (nav && nav.viewControllers.count > 1) {
        [nav popViewControllerAnimated:YES];
    } else if (self.presentingViewController) {
        [self dismissViewControllerAnimated:YES completion:nil];
    } else if (nav.presentingViewController) {
        [nav dismissViewControllerAnimated:YES completion:nil];
    } else if (self.tabBarController) {
        // Chat somehow is a tab root: still give a way back into the app.
        self.tabBarController.selectedIndex = 0;
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [ZSTheme applyToViewController:self];
    ZSAIApplyGlassNavBar(self);
    self.view.backgroundColor = ZSTheme.backgroundColor;
    self.view.clipsToBounds = YES;
    ZSAIAddAmbientGlow(self.view);
    self.view.semanticContentAttribute = ZSAISemantic();

    // Build 99 bug: a lone leftBarButtonItem (gear) replaced the system
    // back button, trapping the user in the chat. Back is now explicit
    // and always visible, with settings beside it.
    self.navigationItem.hidesBackButton = NO;
    UIButton *backButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *backConfig = [UIButtonConfiguration plainButtonConfiguration];
    backConfig.image = [UIImage systemImageNamed:@"chevron.backward"];
    backConfig.title = ZSAILoc(@"رجوع", @"Back");
    backConfig.imagePadding = 2;
    backConfig.baseForegroundColor = ZSAIAccent();
    backButton.configuration = backConfig;
    backButton.accessibilityLabel = ZSAILoc(@"رجوع", @"Back");
    [backButton addTarget:self action:@selector(exitChat)
         forControlEvents:UIControlEventTouchUpInside];
    UIBarButtonItem *backItem = [[UIBarButtonItem alloc] initWithCustomView:backButton];
    UIBarButtonItem *settingsItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"gearshape.fill"]
                style:UIBarButtonItemStylePlain target:self action:@selector(settingsTapped)];
    settingsItem.accessibilityLabel = ZSAILoc(@"إعدادات الذكاء الاصطناعي", @"AI Settings");
    self.navigationItem.leftBarButtonItems = @[backItem, settingsItem];
    UIMenu *menu = [UIMenu menuWithChildren:@[
        [UIAction actionWithTitle:ZSAILoc(@"محادثة جديدة", @"New chat") image:[UIImage systemImageNamed:@"square.and.pencil"]
                       identifier:nil handler:^(__kindof UIAction *action) { [self newChatSameProject]; }],
        [UIAction actionWithTitle:ZSAILoc(@"إصلاح أخطاء البناء", @"Fix build errors") image:[UIImage systemImageNamed:@"hammer.fill"]
                       identifier:nil handler:^(__kindof UIAction *action) { [self fixBuildErrors]; }],
        [UIAction actionWithTitle:ZSAILoc(@"حذف المحادثة", @"Delete chat") image:[UIImage systemImageNamed:@"trash"]
                       identifier:nil handler:^(__kindof UIAction *action) { [self deleteChat]; }],
    ]];
    // Destructive styling for the delete action.
    ((UIAction *)menu.children.lastObject).attributes = UIMenuElementAttributesDestructive;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"] menu:menu];
    self.navigationItem.rightBarButtonItem.accessibilityLabel =
        ZSAILoc(@"خيارات المحادثة", @"Chat options");

    // Top bar: project chip + mode + fix-errors.
    UIView *topBar = [UIView new];
    self.topBar = topBar;
    topBar.translatesAutoresizingMaskIntoConstraints = NO;
    ZSAIApplyGlass(topBar, 22);
    ZSAIApplySoftShadow(topBar);
    [self.view addSubview:topBar];

    self.projectChip = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *chipConfig = [UIButtonConfiguration tintedButtonConfiguration];
    chipConfig.image = [UIImage systemImageNamed:self.projectPath ? @"folder.fill"
                                                                    : @"bubble.left.and.bubble.right.fill"];
    chipConfig.title = self.projectPath ? self.projectName
                                        : ZSAILoc(@"محادثة عامة", @"General chat");
    chipConfig.imagePadding = 6;
    chipConfig.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    chipConfig.baseBackgroundColor = [ZSAIAccent() colorWithAlphaComponent:0.14];
    chipConfig.baseForegroundColor = ZSAIAccent();
    self.projectChip.configuration = chipConfig;
    [self.projectChip addTarget:self action:@selector(projectChipTapped)
               forControlEvents:UIControlEventTouchUpInside];

    self.modeControl = [[UISegmentedControl alloc]
        initWithItems:@[ZSAILoc(@"نفّذ", @"Execute"), ZSAILoc(@"اشرح بس", @"Explain only")]];
    self.modeControl.selectedSegmentTintColor = ZSAIAccent();
    [self.modeControl setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.whiteColor}
                                    forState:UIControlStateSelected];
    self.modeControl.backgroundColor =
        [UIColor.secondarySystemGroupedBackgroundColor colorWithAlphaComponent:0.45];
    self.modeControl.selectedSegmentIndex = self.projectPath ? 0 : 1;
    [self.modeControl addTarget:self action:@selector(modeChanged)
               forControlEvents:UIControlEventValueChanged];

    UIButton *fixButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *fixConfig = [UIButtonConfiguration tintedButtonConfiguration];
    fixConfig.image = [UIImage systemImageNamed:@"hammer.fill"];
    fixConfig.title = ZSAILoc(@"إصلاح أخطاء البناء", @"Fix build errors");
    fixConfig.imagePadding = 6;
    fixConfig.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    fixConfig.baseBackgroundColor = [ZSAIAccent() colorWithAlphaComponent:0.12];
    fixConfig.baseForegroundColor = ZSAIAccent();
    fixButton.configuration = fixConfig;
    [fixButton addTarget:self action:@selector(fixBuildErrors)
        forControlEvents:UIControlEventTouchUpInside];

    UIStackView *topStack = [UIStackView new];
    topStack.axis = UILayoutConstraintAxisHorizontal;
    topStack.spacing = 8;
    topStack.alignment = UIStackViewAlignmentCenter;
    topStack.translatesAutoresizingMaskIntoConstraints = NO;
    [topStack addArrangedSubview:self.projectChip];
    [topStack addArrangedSubview:self.modeControl];
    [topBar addSubview:topStack];
    UIStackView *topColumn = [UIStackView new];
    topColumn.axis = UILayoutConstraintAxisVertical;
    topColumn.spacing = 8;
    topColumn.translatesAutoresizingMaskIntoConstraints = NO;
    [topBar addSubview:topColumn];
    [topColumn addArrangedSubview:topStack];
    [topColumn addArrangedSubview:fixButton];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.backgroundColor = UIColor.clearColor;
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 80;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.tableView.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    [self.tableView registerClass:ZSAIMessageCell.class forCellReuseIdentifier:@"message"];
    [self.tableView registerClass:ZSAITypingCell.class forCellReuseIdentifier:@"typing"];
    [self.view addSubview:self.tableView];

    // Attachment bar (hidden until something is attached).
    self.attachmentBar = [UIView new];
    self.attachmentBar.translatesAutoresizingMaskIntoConstraints = NO;
    ZSAIApplyGlass(self.attachmentBar, 18);
    ZSAIApplySoftShadow(self.attachmentBar);
    self.attachmentBar.hidden = YES;
    [self.view addSubview:self.attachmentBar];
    UIImageView *clipIcon = ZSAIIconView(@"paperclip", ZSAIAccent());
    self.attachmentLabel = ZSAILabel(@"", 14, NO, nil);
    UIButton *removeAttachment = [UIButton buttonWithType:UIButtonTypeSystem];
    [removeAttachment setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
                      forState:UIControlStateNormal];
    removeAttachment.tintColor = UIColor.secondaryLabelColor;
    [removeAttachment addTarget:self action:@selector(clearAttachment)
               forControlEvents:UIControlEventTouchUpInside];
    removeAttachment.accessibilityLabel = ZSAILoc(@"إزالة المرفق", @"Remove attachment");
    UIStackView *attachmentRow = [UIStackView new];
    attachmentRow.axis = UILayoutConstraintAxisHorizontal;
    attachmentRow.spacing = 10;
    attachmentRow.alignment = UIStackViewAlignmentCenter;
    attachmentRow.translatesAutoresizingMaskIntoConstraints = NO;
    [attachmentRow addArrangedSubview:clipIcon];
    [attachmentRow addArrangedSubview:self.attachmentLabel];
    [attachmentRow addArrangedSubview:removeAttachment];
    [self.attachmentBar addSubview:attachmentRow];

    // Input bar.
    UIView *inputBar = [UIView new];
    self.inputBar = inputBar;
    inputBar.translatesAutoresizingMaskIntoConstraints = NO;
    ZSAIApplyGlass(inputBar, 28);
    ZSAIApplySoftShadow(inputBar);
    [self.view addSubview:inputBar];

    UIButton *attachButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *attachConfig = [UIButtonConfiguration tintedButtonConfiguration];
    attachConfig.image = [UIImage systemImageNamed:@"plus"];
    attachConfig.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    attachConfig.baseBackgroundColor = [ZSAIAccent() colorWithAlphaComponent:0.14];
    attachConfig.baseForegroundColor = ZSAIAccent();
    attachConfig.contentInsets = NSDirectionalEdgeInsetsMake(10, 10, 10, 10);
    attachButton.configuration = attachConfig;
    [attachButton addTarget:self action:@selector(attachTapped) forControlEvents:UIControlEventTouchUpInside];
    attachButton.accessibilityLabel = ZSAILoc(@"إرفاق", @"Attach");

    UIView *inputWrap = [UIView new];
    self.inputWrap = inputWrap;
    ZSAIApplyGlass(inputWrap, 22);
    self.inputView = [UITextView new];
    self.inputView.translatesAutoresizingMaskIntoConstraints = NO;
    self.inputView.font = [UIFont systemFontOfSize:16];
    self.inputView.backgroundColor = UIColor.clearColor;
    self.inputView.delegate = self;
    self.inputView.textContainerInset = UIEdgeInsetsMake(9, 10, 9, 10);
    [inputWrap addSubview:self.inputView];
    self.placeholderLabel = ZSAILabel(ZSAILoc(@"اكتب رسالتك…", @"Message…"), 16, NO, UIColor.placeholderTextColor);
    self.placeholderLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [inputWrap addSubview:self.placeholderLabel];

    self.sendButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *sendConfig = [UIButtonConfiguration filledButtonConfiguration];
    sendConfig.image = [UIImage systemImageNamed:@"arrow.up"];
    sendConfig.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    sendConfig.baseBackgroundColor = ZSAIAccent();
    sendConfig.baseForegroundColor = UIColor.whiteColor;
    sendConfig.contentInsets = NSDirectionalEdgeInsetsMake(10, 12, 10, 12);
    self.sendButton.configuration = sendConfig;
    [self.sendButton addTarget:self action:@selector(sendTapped) forControlEvents:UIControlEventTouchUpInside];
    self.sendButton.accessibilityLabel = ZSAILoc(@"إرسال", @"Send");

    UIStackView *inputRow = [UIStackView new];
    inputRow.axis = UILayoutConstraintAxisHorizontal;
    inputRow.spacing = 8;
    inputRow.alignment = UIStackViewAlignmentBottom;
    inputRow.translatesAutoresizingMaskIntoConstraints = NO;
    [inputRow addArrangedSubview:attachButton];
    [inputRow addArrangedSubview:inputWrap];
    [inputRow addArrangedSubview:self.sendButton];
    [inputBar addSubview:inputRow];

    self.inputHeight = [self.inputView.heightAnchor constraintEqualToConstant:40];
    self.tableBottomToAttachment = [self.tableView.bottomAnchor
        constraintEqualToAnchor:self.attachmentBar.topAnchor constant:-4];
    self.tableBottomToInput = [self.tableView.bottomAnchor
        constraintEqualToAnchor:inputBar.topAnchor constant:-4];
    self.tableBottomToInput.active = YES;
    [NSLayoutConstraint activateConstraints:@[
        [topBar.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [topBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
        [topBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12],
        [topColumn.topAnchor constraintEqualToAnchor:topBar.topAnchor constant:10],
        [topColumn.leadingAnchor constraintEqualToAnchor:topBar.leadingAnchor constant:12],
        [topColumn.trailingAnchor constraintEqualToAnchor:topBar.trailingAnchor constant:-12],
        [topColumn.bottomAnchor constraintEqualToAnchor:topBar.bottomAnchor constant:-10],
        [self.modeControl.widthAnchor constraintEqualToConstant:150],
        [self.tableView.topAnchor constraintEqualToAnchor:topBar.bottomAnchor constant:6],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.attachmentBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
        [self.attachmentBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12],
        [self.attachmentBar.bottomAnchor constraintEqualToAnchor:inputBar.topAnchor constant:-8],
        [attachmentRow.topAnchor constraintEqualToAnchor:self.attachmentBar.topAnchor constant:8],
        [attachmentRow.leadingAnchor constraintEqualToAnchor:self.attachmentBar.leadingAnchor constant:10],
        [attachmentRow.trailingAnchor constraintEqualToAnchor:self.attachmentBar.trailingAnchor constant:-10],
        [attachmentRow.bottomAnchor constraintEqualToAnchor:self.attachmentBar.bottomAnchor constant:-8],
        [inputBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
        [inputBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12],
        [inputBar.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-8],
        [inputRow.topAnchor constraintEqualToAnchor:inputBar.topAnchor constant:8],
        [inputRow.leadingAnchor constraintEqualToAnchor:inputBar.leadingAnchor constant:10],
        [inputRow.trailingAnchor constraintEqualToAnchor:inputBar.trailingAnchor constant:-10],
        [inputRow.bottomAnchor constraintEqualToAnchor:inputBar.bottomAnchor constant:-8],
        [attachButton.widthAnchor constraintEqualToConstant:40],
        [attachButton.heightAnchor constraintEqualToConstant:40],
        [self.inputView.topAnchor constraintEqualToAnchor:inputWrap.topAnchor],
        [self.inputView.leadingAnchor constraintEqualToAnchor:inputWrap.leadingAnchor],
        [self.inputView.trailingAnchor constraintEqualToAnchor:inputWrap.trailingAnchor],
        [self.inputView.bottomAnchor constraintEqualToAnchor:inputWrap.bottomAnchor],
        [self.placeholderLabel.leadingAnchor constraintEqualToAnchor:inputWrap.leadingAnchor constant:16],
        [self.placeholderLabel.centerYAnchor constraintEqualToAnchor:inputWrap.centerYAnchor],
        self.inputHeight,
    ]];

    [self buildEmptyView];
    [self refreshEmptyView];
    [self updateSendButton];
    // The composer (and attachment bar) must ALWAYS stay above the empty
    // card: build 101 added the empty view last, so its card covered the
    // composer once the keyboard lifted it, and typing was impossible.
    [self.view bringSubviewToFront:self.attachmentBar];
    [self.view bringSubviewToFront:self.inputBar];

    // Tap any empty area to dismiss the keyboard. cancelsTouchesInView=NO
    // plus the delegate filter below keep buttons, scrolling, text
    // selection and copy fully working.
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(dismissKeyboardTapped:)];
    tap.cancelsTouchesInView = NO;
    tap.delegate = self;
    [self.view addGestureRecognizer:tap];

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(keyboardWillShow:)
                   name:UIKeyboardWillShowNotification object:nil];
    [center addObserver:self selector:@selector(keyboardWillHide:)
                   name:UIKeyboardWillHideNotification object:nil];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)dismissKeyboardTapped:(UITapGestureRecognizer *)recognizer {
    [self.view endEditing:YES];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    // Never steal taps from controls (send/attach/suggestions/copy/undo),
    // the composer, the top bar, or the attachment bar.
    for (UIView *view = touch.view; view && view != self.view; view = view.superview) {
        if ([view isKindOfClass:UIControl.class]) return NO;
        if (view == self.inputBar || view == self.topBar ||
            view == self.attachmentBar) return NO;
    }
    return YES;
}

- (void)keyboardWillShow:(NSNotification *)note {
    self.keyboardVisible = YES;
    [self setEmptyCardCompact:YES];
}

- (void)keyboardWillHide:(NSNotification *)note {
    self.keyboardVisible = NO;
    [self setEmptyCardCompact:NO];
}

/// With the keyboard up, the empty card shrinks to icon + title so it can
/// never reach the composer; the hint and suggestion buttons return when
/// the keyboard goes away.
- (void)setEmptyCardCompact:(BOOL)compact {
    if (self.emptyView.hidden) return;
    void (^apply)(void) = ^{
        self.emptyHint.hidden = compact;
        for (UIButton *button in self.emptySuggestions) button.hidden = compact;
        [self.view layoutIfNeeded];
    };
    if (UIAccessibilityIsReduceMotionEnabled()) { apply(); return; }
    [UIView animateWithDuration:0.3 delay:0 usingSpringWithDamping:0.9
          initialSpringVelocity:0.4 options:UIViewAnimationOptionCurveEaseInOut
                     animations:apply completion:nil];
}

- (void)buildEmptyView {
    self.emptyView = [UIView new];
    self.emptyView.translatesAutoresizingMaskIntoConstraints = NO;
    // Clipped to the table area (which ends above the composer), so the
    // card can never paint over — or intercept touches meant for — the
    // composer, even while the keyboard is moving it.
    self.emptyView.clipsToBounds = YES;
    [self.view addSubview:self.emptyView];
    UIStackView *stack = [UIStackView new];
    self.emptyStack = stack;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *emptyCard = [UIView new];
    self.emptyCard = emptyCard;
    emptyCard.translatesAutoresizingMaskIntoConstraints = NO;
    ZSAIApplyGlass(emptyCard, 28);
    ZSAIApplySoftShadow(emptyCard);
    [self.emptyView addSubview:emptyCard];
    [emptyCard addSubview:stack];
    NSLayoutConstraint *cardCenter = [emptyCard.centerYAnchor
        constraintEqualToAnchor:self.emptyView.centerYAnchor];
    cardCenter.priority = UILayoutPriorityDefaultHigh - 1;
    NSLayoutConstraint *cardTop = [emptyCard.topAnchor
        constraintGreaterThanOrEqualToAnchor:self.emptyView.topAnchor constant:8];
    NSLayoutConstraint *cardBottom = [emptyCard.bottomAnchor
        constraintLessThanOrEqualToAnchor:self.emptyView.bottomAnchor constant:-8];
    cardTop.priority = UILayoutPriorityRequired - 1;
    cardBottom.priority = UILayoutPriorityRequired - 1;
    [NSLayoutConstraint activateConstraints:@[
        cardCenter,
        // Bounds: the card stays inside the empty area, which ends above
        // the composer (and is clipped there regardless). Center is only
        // a preference; bounds yield before the card's own stack pins.
        cardTop,
        cardBottom,
        [emptyCard.leadingAnchor constraintEqualToAnchor:self.emptyView.leadingAnchor],
        [emptyCard.trailingAnchor constraintEqualToAnchor:self.emptyView.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:emptyCard.topAnchor constant:24],
        [stack.leadingAnchor constraintEqualToAnchor:emptyCard.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:emptyCard.trailingAnchor constant:-20],
        [stack.bottomAnchor constraintEqualToAnchor:emptyCard.bottomAnchor constant:-24],
    ]];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"sparkles"]];
    [ZSTheme styleIconView:icon color:ZSAIAccent() size:56];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    [stack addArrangedSubview:icon];
    UILabel *title = ZSAILabel(self.projectPath
        ? [NSString stringWithFormat:ZSAILoc(@"اسأل عن مشروع «%@» أو اطلب تعديل ملف",
                                             @"Ask about “%@” or request a file edit"),
           self.projectName]
        : ZSAILoc(@"اسأل أي سؤال برمجي", @"Ask any programming question"), 17, YES, nil);
    title.textAlignment = NSTextAlignmentCenter;
    title.translatesAutoresizingMaskIntoConstraints = NO;
    // Add to the hierarchy BEFORE activating any constraint between the
    // label and the stack: activating first crashed on device with
    // "no common ancestor" (mutuallyExclusiveConstraints) because the
    // label had no superview yet when the constraint went active.
    [stack addArrangedSubview:title];
    [title.widthAnchor constraintLessThanOrEqualToAnchor:stack.widthAnchor].active = YES;
    UILabel *hint = ZSAILabel(ZSAILoc(
        @"وضع «نفّذ» يعدّل ملفات المشروع فعلياً مع نسخة احتياطية وزر تراجع. وضع «اشرح بس» يرد نصاً دون أي تعديل. تحتاج مفتاح API خاصاً بك وإنترنت.",
        @"Execute mode really edits project files, with a backup and an undo button. Explain only replies in text without changing anything. You need your own API key and internet."),
        14, NO, UIColor.secondaryLabelColor);
    hint.textAlignment = NSTextAlignmentCenter;
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    self.emptyHint = hint;
    [stack addArrangedSubview:hint]; // hierarchy first, then constrain (see title above)
    [hint.widthAnchor constraintLessThanOrEqualToAnchor:stack.widthAnchor].active = YES;
    NSArray *suggestions = self.projectPath
        ? @[ZSAILoc(@"اشرح بنية هذا المشروع", @"Explain this project's structure"),
            ZSAILoc(@"أصلح أخطاء البناء", @"Fix build errors"),
            ZSAILoc(@"أنشئ ملفاً جديداً يضيف ميزة مفيدة", @"Create a new file that adds a useful feature")]
        : @[ZSAILoc(@"اشرح لي مفهوماً برمجياً", @"Explain a programming concept"),
            ZSAILoc(@"اكتب مثال كود بسيط", @"Write a simple code example"),
            ZSAILoc(@"ساعدني في إصلاح خطأ", @"Help me fix an error")];
    NSMutableArray<UIButton *> *suggestionButtons = [NSMutableArray array];
    for (NSString *suggestion in suggestions) {
        UIButton *button = ZSAIButton(suggestion, nil, NO, self, @selector(suggestionTapped:));
        [stack addArrangedSubview:button];
        [suggestionButtons addObject:button];
    }
    self.emptySuggestions = suggestionButtons;
    [NSLayoutConstraint activateConstraints:@[
        [self.emptyView.topAnchor constraintEqualToAnchor:self.tableView.topAnchor],
        [self.emptyView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:24],
        [self.emptyView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-24],
        [self.emptyView.bottomAnchor constraintEqualToAnchor:self.tableView.bottomAnchor],
    ]];
}

- (void)refreshEmptyView {
    self.emptyView.hidden = [self messages].count > 0 || self.waiting || self.streamFullText.length > 0;
}

- (void)suggestionTapped:(UIButton *)sender {
    NSString *text = sender.configuration.title;
    if ([text isEqual:ZSAILoc(@"أصلح أخطاء البناء", @"Fix build errors")]) { [self fixBuildErrors]; return; }
    self.inputView.text = text;
    [self textViewDidChange:self.inputView];
    [self.inputView becomeFirstResponder];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.view.backgroundColor = ZSTheme.backgroundColor;
    self.tableView.backgroundColor = UIColor.clearColor;
    [self.tableView reloadData];
    [self scrollToBottomAnimated:NO];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.emptyAnimated || self.emptyView.hidden ||
        UIAccessibilityIsReduceMotionEnabled()) return;
    self.emptyAnimated = YES;
    [self.emptyStack.arrangedSubviews enumerateObjectsUsingBlock:
        ^(UIView *view, NSUInteger index, BOOL *stop) {
        view.alpha = 0;
        view.transform = CGAffineTransformMakeTranslation(0, 18);
        [UIView animateWithDuration:0.55 delay:index * 0.07
              usingSpringWithDamping:0.82 initialSpringVelocity:0.55
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
                             view.alpha = 1;
                             view.transform = CGAffineTransformIdentity;
                         } completion:nil];
    }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self finishStreaming]; // never lose a reply that was mid-reveal
}

- (void)settingsTapped {
    [self.navigationController pushViewController:[ZSAISettingsViewController new] animated:YES];
}

- (void)modeChanged {
    UISelectionFeedbackGenerator *feedback = [UISelectionFeedbackGenerator new];
    [feedback selectionChanged];
    if (self.modeControl.selectedSegmentIndex == 0 && !self.projectPath) {
        ZSAIAlert(self, ZSAILoc(@"وضع التنفيذ", @"Execute mode"),
                  ZSAILoc(@"لا يوجد مشروع محدد، لذا لن يُعدَّل أي ملف. اختر مشروعاً من الشريحة في الأعلى لتفعيل التعديل الفعلي.",
                          @"No project is selected, so no file will be edited. Choose a project from the chip above to enable real edits."));
    }
}

- (void)projectChipTapped {
    ZSAIProjectPickerViewController *picker = [ZSAIProjectPickerViewController new];
    __weak typeof(self) weakSelf = self;
    picker.onPick = ^(NSString *path, NSString *name) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        BOOL same = (path == nil && self.projectPath == nil) ||
                    [path isEqual:self.projectPath];
        if (same) {
            [self.navigationController popViewControllerAnimated:YES];
            return;
        }
        // Chats are stored per project, so switching starts that project's chat.
        ZSAIChatViewController *chat = [[ZSAIChatViewController alloc]
            initWithProjectPath:path projectName:name chatId:nil createNew:YES];
        NSMutableArray *stack = [self.navigationController.viewControllers mutableCopy];
        [stack removeLastObject]; // the picker
        [stack addObject:chat];
        [self.navigationController setViewControllers:stack animated:YES];
    };
    [self.navigationController pushViewController:picker animated:YES];
}

- (void)newChatSameProject {
    ZSAIChatViewController *chat = [[ZSAIChatViewController alloc]
        initWithProjectPath:self.projectPath projectName:self.projectName chatId:nil createNew:YES];
    [self.navigationController pushViewController:chat animated:YES];
}

- (void)deleteChat {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:ZSAILoc(@"حذف المحادثة", @"Delete chat")
                         message:ZSAILoc(@"ستُحذف هذه المحادثة نهائياً. ملفات المشروع لا تتأثر.",
                                         @"This chat will be permanently deleted. Project files are not affected.")
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"إلغاء", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"حذف", @"Delete") style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        NSMutableArray *chats = self.group[@"chats"];
        for (NSUInteger i = 0; i < chats.count; i++) {
            if ([chats[i][@"id"] isEqual:self.chat[@"id"]]) { [chats removeObjectAtIndex:i]; break; }
        }
        ZSAISaveGroup(self.group);
        [self.navigationController popViewControllerAnimated:YES];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark Attachments

- (void)showAttachmentBar {
    self.attachmentLabel.text = self.pendingAttachmentName ?: @"";
    BOOL show = self.pendingAttachmentName.length > 0;
    self.tableBottomToAttachment.active = show;
    self.tableBottomToInput.active = !show;
    if (self.attachmentBar.hidden == !show) return;
    self.attachmentBar.alpha = show ? 0 : 1;
    self.attachmentBar.transform = show && !UIAccessibilityIsReduceMotionEnabled()
        ? CGAffineTransformMakeTranslation(0, 10) : CGAffineTransformIdentity;
    self.attachmentBar.hidden = NO;
    [UIView animateWithDuration:0.38 delay:0 usingSpringWithDamping:0.82
          initialSpringVelocity:0.5 options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
                         self.attachmentBar.alpha = show ? 1 : 0;
                         self.attachmentBar.transform = CGAffineTransformIdentity;
                     }
                     completion:^(BOOL finished) { self.attachmentBar.hidden = !show; }];
}

- (void)clearAttachment {
    self.pendingAttachmentName = nil;
    self.pendingAttachmentText = nil;
    self.pendingImageJPEG = nil;
    [self showAttachmentBar];
}

- (void)attachTapped {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:ZSAILoc(@"إرفاق", @"Attach")
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"صورة", @"Photo") style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
        config.selectionLimit = 1;
        config.filter = [PHPickerFilter imagesFilter];
        PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"ملف", @"File") style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[UTTypeItem] asCopy:YES];
        picker.delegate = self;
        picker.allowsMultipleSelection = NO;
        [self presentViewController:picker animated:YES completion:nil];
    }]];
    if (self.projectPath) {
        [sheet addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"ملف من المشروع", @"Project file") style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            ZSAIProjectFilePickerViewController *picker = [[ZSAIProjectFilePickerViewController alloc]
                initWithProjectPath:self.projectPath];
            picker.onPick = ^(NSString *relativePath) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf.navigationController popViewControllerAnimated:YES];
                [strongSelf attachProjectFile:relativePath];
            };
            [self.navigationController pushViewController:picker animated:YES];
        }]];
    }
    if (self.pendingAttachmentName.length) {
        [sheet addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"إزالة المرفق الحالي", @"Remove current attachment")
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
            [weakSelf clearAttachment];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"إلغاء", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),
                                                                CGRectGetMaxY(self.view.bounds) - 60, 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)attachProjectFile:(NSString *)relativePath {
    NSString *path = [self.projectPath stringByAppendingPathComponent:relativePath];
    BOOL truncated = NO;
    NSString *text = ZSAIReadTextFile(path, 200 * 1024, &truncated);
    if (!text) {
        ZSAIAlert(self, ZSAILoc(@"تعذر الإرفاق", @"Could not attach"),
                  ZSAILoc(@"هذا الملف ليس نصياً أو تعذرت قراءته.", @"This file is not text, or it could not be read."));
        return;
    }
    self.pendingImageJPEG = nil;
    self.pendingAttachmentName = relativePath;
    self.pendingAttachmentText = truncated
        ? [text stringByAppendingString:ZSAILoc(@"\n[اقتُطع الملف عند 200KB]", @"\n[File truncated at 200KB]")] : text;
    [self showAttachmentBar];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    PHPickerResult *result = results.firstObject;
    if (!result) return;
    if (![result.itemProvider canLoadObjectOfClass:UIImage.class]) {
        ZSAIAlert(self, ZSAILoc(@"تعذر الإرفاق", @"Could not attach"),
                          ZSAILoc(@"تعذر تحميل هذه الصورة.", @"This photo could not be loaded."));
        return;
    }
    __weak typeof(self) weakSelf = self;
    [result.itemProvider loadObjectOfClass:UIImage.class
                         completionHandler:^(__kindof id<NSItemProviderReading> object, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            UIImage *image = [object isKindOfClass:UIImage.class] ? object : nil;
            NSData *jpeg = ZSAIDownscaledJPEG(image);
            if (!jpeg) {
                ZSAIAlert(self, ZSAILoc(@"تعذر الإرفاق", @"Could not attach"),
                          ZSAILoc(@"تعذر تجهيز الصورة (الحد الأقصى 1MB بعد التصغير).", @"The photo could not be prepared (1MB maximum after resizing)."));
                return;
            }
            self.pendingAttachmentText = nil;
            self.pendingImageJPEG = jpeg;
            self.pendingAttachmentName = ZSAILoc(@"صورة", @"Photo");
            [self showAttachmentBar];
        });
    }];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL accessing = [url startAccessingSecurityScopedResource];
    BOOL truncated = NO;
    NSString *text = ZSAIReadTextFile(url.path, 200 * 1024, &truncated);
    NSData *imageData = nil;
    if (!text) {
        UIImage *image = [UIImage imageWithContentsOfFile:url.path];
        imageData = ZSAIDownscaledJPEG(image);
    }
    if (accessing) [url stopAccessingSecurityScopedResource];
    if (text) {
        self.pendingImageJPEG = nil;
        self.pendingAttachmentName = url.lastPathComponent;
        self.pendingAttachmentText = truncated
            ? [text stringByAppendingString:ZSAILoc(@"\n[اقتُطع الملف عند 200KB]", @"\n[File truncated at 200KB]")] : text;
        [self showAttachmentBar];
    } else if (imageData) {
        self.pendingAttachmentText = nil;
        self.pendingImageJPEG = imageData;
        self.pendingAttachmentName = url.lastPathComponent;
        [self showAttachmentBar];
    } else {
        ZSAIAlert(self, ZSAILoc(@"تعذر الإرفاق", @"Could not attach"),
                  ZSAILoc(@"هذا الملف ليس نصاً ولا صورة قابلة للقراءة.", @"This file is neither readable text nor a readable image."));
    }
}

#pragma mark Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSInteger rows = (NSInteger)[self messages].count;
    if (self.waiting || self.streamFullText.length) rows += 1;
    return rows;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSInteger messageCount = (NSInteger)[self messages].count;
    if (indexPath.row >= messageCount) {
        if (self.waiting) {
            ZSAITypingCell *cell = [tableView dequeueReusableCellWithIdentifier:@"typing"
                                                                    forIndexPath:indexPath];
            [cell startAnimatingDots];
            return cell;
        }
        ZSAIMessageCell *cell = [tableView dequeueReusableCellWithIdentifier:@"message"
                                                                 forIndexPath:indexPath];
        NSString *partial = [self.streamFullText substringToIndex:
                             MIN(self.streamShown, self.streamFullText.length)];
        // Live reveal with a typing cursor, ChatGPT-style.
        NSString *shown = [partial stringByAppendingString:@" ▍"];
        [cell configureWithMessage:@{@"role": @"assistant", @"text": shown} overrideText:shown];
        return cell;
    }
    NSDictionary *message = [self messages][indexPath.row];
    ZSAIMessageCell *cell = [tableView dequeueReusableCellWithIdentifier:@"message"
                                                             forIndexPath:indexPath];
    [cell configureWithMessage:message overrideText:nil];
    [cell.undoButton removeTarget:nil action:NULL forControlEvents:UIControlEventAllEvents];
    cell.undoButton.tag = indexPath.row;
    [cell.undoButton addTarget:self action:@selector(undoTapped:)
              forControlEvents:UIControlEventTouchUpInside];
    return cell;
}

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([cell isKindOfClass:ZSAITypingCell.class]) {
        [(ZSAITypingCell *)cell startAnimatingDots];
        return;
    }
    if (indexPath.row != self.animateRow) return;
    self.animateRow = -1;
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    cell.alpha = 0;
    cell.transform = CGAffineTransformConcat(CGAffineTransformMakeTranslation(0, 18),
                                             CGAffineTransformMakeScale(0.97, 0.97));
    [UIView animateWithDuration:0.5 delay:0 usingSpringWithDamping:0.82
          initialSpringVelocity:0.6 options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
                         cell.alpha = 1;
                         cell.transform = CGAffineTransformIdentity;
                     } completion:nil];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point {
    if (indexPath.row >= (NSInteger)[self messages].count) return nil;
    NSDictionary *message = [self messages][indexPath.row];
    NSString *text = [message[@"text"] isKindOfClass:NSString.class] ? message[@"text"] : @"";
    if (!text.length) text = [message[@"summary"] isKindOfClass:NSString.class] ? message[@"summary"] : @"";
    if (!text.length) return nil;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
                                                   previewProvider:nil
                                                    actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
        UIAction *copy = [UIAction actionWithTitle:ZSAILoc(@"نسخ", @"Copy") image:[UIImage systemImageNamed:@"doc.on.doc"]
                                        identifier:nil handler:^(__kindof UIAction *action) {
            UIPasteboard.generalPasteboard.string = text;
        }];
        return [UIMenu menuWithChildren:@[copy]];
    }];
}

- (void)scrollToBottomAnimated:(BOOL)animated {
    NSInteger rows = [self tableView:self.tableView numberOfRowsInSection:0];
    if (rows <= 0) return;
    [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:rows - 1 inSection:0]
                          atScrollPosition:UITableViewScrollPositionBottom animated:animated];
}

- (void)reloadAndScroll {
    [self refreshEmptyView];
    [self.tableView reloadData];
    [self.tableView layoutIfNeeded];
    [self scrollToBottomAnimated:YES];
}

#pragma mark Input

- (void)updateSendButton {
    BOOL hasText = ZSAITrim(self.inputView.text).length > 0 || self.pendingAttachmentName.length > 0;
    self.sendButton.enabled = hasText && !self.waiting && !self.streamFullText.length;
    self.sendButton.alpha = self.sendButton.enabled ? 1 : 0.45;
    self.placeholderLabel.hidden = self.inputView.text.length > 0;
    if (self.sendButton.enabled && !self.sendWasEnabled &&
        !UIAccessibilityIsReduceMotionEnabled()) {
        self.sendButton.transform = CGAffineTransformMakeScale(0.8, 0.8);
        [UIView animateWithDuration:0.4 delay:0 usingSpringWithDamping:0.55
              initialSpringVelocity:0.9 options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{ self.sendButton.transform = CGAffineTransformIdentity; }
                         completion:nil];
    }
    self.sendWasEnabled = self.sendButton.enabled;
}

- (void)textViewDidBeginEditing:(UITextView *)textView {
    UIView *glass = [self.inputWrap viewWithTag:ZSAIGlassTag];
    glass.layer.borderColor = [ZSAIAccent() colorWithAlphaComponent:0.65].CGColor;
    glass.layer.borderWidth = 1.5;
}

- (void)textViewDidEndEditing:(UITextView *)textView {
    UIView *glass = [self.inputWrap viewWithTag:ZSAIGlassTag];
    glass.layer.borderColor = [UIColor.separatorColor colorWithAlphaComponent:0.55].CGColor;
    glass.layer.borderWidth = 1;
}

- (void)textViewDidChange:(UITextView *)textView {
    CGSize size = [textView sizeThatFits:CGSizeMake(textView.bounds.size.width, CGFLOAT_MAX)];
    self.inputHeight.constant = MIN(MAX(size.height, 40), 120);
    [self updateSendButton];
}

#pragma mark Sending

- (void)sendTapped {
    if (self.waiting || self.streamFullText.length) return;
    NSString *text = ZSAITrim(self.inputView.text);
    if (!text.length && !self.pendingAttachmentName.length) return;
    if (!text.length) text = self.pendingImageJPEG
            ? ZSAILoc(@"صِف هذه الصورة وحلّلها.", @"Describe and analyze this image.")
            : ZSAILoc(@"راجع المرفق.", @"Review the attachment.");
    NSString *name = self.pendingAttachmentName;
    NSString *attachmentText = self.pendingAttachmentText;
    NSData *image = self.pendingImageJPEG;
    self.inputView.text = @"";
    [self textViewDidChange:self.inputView];
    [self clearAttachment];
    [self sendText:text attachmentName:name attachmentText:attachmentText imageJPEG:image];
}

// If the user named an existing project file, include it automatically.
- (NSString *)autoIncludedFileForText:(NSString *)text content:(NSString **)content {
    if (!self.projectPath || !text.length) return nil;
    NSString *best = nil;
    for (NSString *relative in ZSAIProjectTextFiles(self.projectPath, 1000)) {
        NSString *base = relative.lastPathComponent;
        if (base.length < 3) continue;
        if ([text rangeOfString:base options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
        if (!best || base.length > best.lastPathComponent.length ||
            (base.length == best.lastPathComponent.length && relative.length < best.length)) {
            best = relative;
        }
    }
    if (!best) return nil;
    BOOL truncated = NO;
    NSString *fileText = ZSAIReadTextFile([self.projectPath stringByAppendingPathComponent:best],
                                          200 * 1024, &truncated);
    if (!fileText) return nil;
    if (content) {
        *content = truncated ? [fileText stringByAppendingString:ZSAILoc(@"\n[اقتُطع الملف عند 200KB]", @"\n[File truncated at 200KB]")] : fileText;
    }
    return best;
}

- (NSString *)systemPromptForExecute:(BOOL)execute {
    BOOL english = ZSAIIsEnglish();
    NSMutableString *prompt = [NSMutableString stringWithString:english
        ? @"You are a programming assistant inside the Demo Studio app on iPhone. "
          @"Answer in clear English, be accurate and concise, and never claim "
          @"you did something you did not do."
        : @"أنت مساعد برمجي داخل تطبيق Demo Studio على آيفون. أجب بالعربية الفصحى الواضحة، "
          @"وكن دقيقاً ومختصراً، ولا تدّعِ أنك نفذت شيئاً لم تنفذه."];
    if (self.projectPath) {
        [prompt appendFormat:english ? @" Current project: %@." : @" المشروع الحالي: %@.",
         self.projectName];
        NSArray *files = ZSAIProjectTextFiles(self.projectPath, 200);
        if (files.count) {
            NSString *list = [files componentsJoinedByString:@"\n"];
            [prompt appendFormat:english ? @"\nProject files (relative paths):\n%@"
                                         : @"\nملفات المشروع (مسارات نسبية):\n%@",
             ZSAITruncate(list, 8000)];
        }
    }
    if (execute && self.projectPath) {
        [prompt appendString:english
         ? @"\nExecute mode is on. If the user asks to edit or create a file or fix "
           @"an error in a file, your reply must be JSON only, with no text before "
           @"or after and no code fences, in exactly this shape: "
           @"{\"action\":\"edit\",\"file\":\"relative/path\",\"content\":\"the complete new file content\","
           @"\"summary\":\"a short English summary of what changed\"}. "
           @"The content must be the whole file, not part of it, and the path is "
           @"relative inside the project. Edit one file per reply. "
           @"If the request is not an edit (a question or explanation), reply with "
           @"JSON only in this shape: "
           @"{\"action\":\"none\",\"reply\":\"your text reply in English\"}."
         : @"\nوضع التنفيذ مفعّل. إذا طلب المستخدم تعديل ملف أو إنشاءه أو إصلاح خطأ في ملف، "
           @"فردّك يجب أن يكون JSON فقط دون أي نص قبله أو بعده ودون أسوار كود، بهذا الشكل بالضبط: "
           @"{\"action\":\"edit\",\"file\":\"relative/path\",\"content\":\"المحتوى الكامل الجديد للملف\","
           @"\"summary\":\"ملخص قصير بالعربية لما تغيّر\"}. "
           @"المحتوى يجب أن يكون الملف كاملاً لا جزءاً منه، والمسار نسبي داخل المشروع. "
           @"عدّل ملفاً واحداً في كل رد. "
           @"إذا لم يكن الطلب تعديلاً (سؤال أو شرح)، فردّ JSON فقط بهذا الشكل: "
           @"{\"action\":\"none\",\"reply\":\"ردك النصي بالعربية\"}."];
    } else {
        [prompt appendString:english
         ? @"\nExplain-only mode is on: reply in plain text only, do not edit any "
           @"file and do not claim you edited one. You may show code examples."
         : @"\nوضع الشرح مفعّل: رد نصاً عادياً فقط، ولا تعدّل أي ملف ولا تدّعِ أنك عدّلت. "
           @"يمكنك عرض أمثلة كود داخل الرد."];
    }
    return prompt;
}

- (void)sendText:(NSString *)text attachmentName:(NSString *)attachmentName
    attachmentText:(NSString *)attachmentText imageJPEG:(NSData *)imageJPEG {
    if (self.waiting || self.streamFullText.length) return;
    ZSAIProvider provider = ZSAICurrentProvider();
    NSString *apiKey = ZSAIAPIKey(provider);
    if (!apiKey.length) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:ZSAILoc(@"لا يوجد مفتاح API", @"No API key")
                             message:[NSString stringWithFormat:
                                      ZSAILoc(@"أضف مفتاح %@ الخاص بك من الإعدادات أولاً. لا يوجد مفتاح مدمج، وتحتاج اتصالاً بالإنترنت.",
                                              @"Add your own %@ key in Settings first. There is no built-in key, and you need an internet connection."),
                                      ZSAIProviderTitle(provider)]
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"إلغاء", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"فتح الإعدادات", @"Open Settings") style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [weakSelf settingsTapped];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    BOOL execute = self.modeControl.selectedSegmentIndex == 0;
    NSMutableDictionary *userMessage = [@{@"role": @"user", @"text": text,
                                          @"date": @(NSDate.date.timeIntervalSince1970)} mutableCopy];
    if (attachmentName.length) userMessage[@"attachmentName"] = attachmentName;
    [[self messages] addObject:userMessage];
    if ([[self messages] count] == 1 || [self.chat[@"title"] isEqual:@"محادثة جديدة"] ||
            [self.chat[@"title"] isEqual:@"New chat"]) {
        self.chat[@"title"] = ZSAITruncate([text stringByReplacingOccurrencesOfString:@"\n" withString:@" "], 48);
    }
    [self persist];
    self.animateRow = (NSInteger)[self messages].count - 1;
    self.waiting = YES;
    [self updateSendButton];
    [self reloadAndScroll];

    // Context: attached text, or a project file the user named explicitly.
    NSMutableString *promptText = [NSMutableString stringWithString:text];
    NSString *contextName = attachmentName;
    NSString *contextText = attachmentText;
    if (!contextText.length && !imageJPEG.length) {
        NSString *autoContent = nil;
        NSString *autoFile = [self autoIncludedFileForText:text content:&autoContent];
        if (autoFile) {
            contextName = autoFile;
            contextText = autoContent;
        }
    } else if (attachmentText.length && self.projectPath) {
        // e.g. a build log: also pull in the source file it names.
        NSString *autoContent = nil;
        NSString *autoFile = [self autoIncludedFileForText:attachmentText content:&autoContent];
        if (autoFile && ![autoFile isEqual:attachmentName]) {
            [promptText appendFormat:ZSAILoc(@"\n\nمحتوى الملف المرتبط (%@):\n```\n%@\n```",
                                             @"\n\nRelated file content (%@):\n```\n%@\n```"),
             autoFile, autoContent ?: @""];
        }
    }
    if (contextText.length) {
        [promptText appendFormat:ZSAILoc(@"\n\nمحتوى المرفق (%@):\n```\n%@\n```",
                                             @"\n\nAttachment content (%@):\n```\n%@\n```"),
         contextName ?: ZSAILoc(@"ملف", @"file"), contextText];
    }

    // History: last 20 messages before the one just added.
    NSMutableArray *history = [NSMutableArray array];
    NSArray *all = [self messages];
    NSInteger start = MAX(0, (NSInteger)all.count - 1 - 20);
    for (NSInteger i = start; i < (NSInteger)all.count - 1; i++) {
        NSDictionary *message = all[i];
        NSString *body = [message[@"text"] isKindOfClass:NSString.class] ? message[@"text"] : @"";
        if (!body.length && [message[@"summary"] isKindOfClass:NSString.class]) body = message[@"summary"];
        if (!body.length) continue;
        [history addObject:@{@"role": [message[@"role"] isEqual:@"assistant"] ? @"assistant" : @"user",
                             @"text": ZSAITruncate(body, 20000)}];
    }

    // Strong capture on purpose: the reply/edit must land even if the user
    // navigates away while waiting (released when the request finishes).
    ZSAISendRequest(provider, ZSAIModelForProvider(provider), ZSAIBaseURL(), apiKey,
                    [self systemPromptForExecute:execute], history, promptText, imageJPEG,
                    ^(NSString *reply, NSString *errorText) {
        self.waiting = NO;
        [self updateSendButton];
        if (!reply.length) {
            NSMutableDictionary *errorMessage = [@{@"role": @"assistant", @"kind": @"error",
                @"text": errorText ?: ZSAILoc(@"فشل الطلب دون رد من المزود. تحقق من الإنترنت والمفتاح واسم النموذج ثم حاول مجدداً.", @"The request failed with no reply from the provider. Check your internet, key, and model name, then try again."),
                @"date": @(NSDate.date.timeIntervalSince1970)} mutableCopy];
            [[self messages] addObject:errorMessage];
            [self persist];
            self.animateRow = (NSInteger)[self messages].count - 1;
            [self reloadAndScroll];
            return;
        }
        [self handleReply:reply execute:execute];
    });
}

#pragma mark Reply handling / auto-edit

- (NSDictionary *)parseActionJSON:(NSString *)reply {
    NSString *text = ZSAITrim(reply);
    if ([text hasPrefix:@"```"]) {
        NSRange firstNewline = [text rangeOfString:@"\n"];
        if (firstNewline.location != NSNotFound) text = [text substringFromIndex:firstNewline.location + 1];
        if ([text hasSuffix:@"```"]) text = [text substringToIndex:text.length - 3];
        text = ZSAITrim(text);
    }
    NSRange open = [text rangeOfString:@"{"];
    NSRange close = [text rangeOfString:@"}" options:NSBackwardsSearch];
    if (open.location == NSNotFound || close.location == NSNotFound || close.location <= open.location) {
        return nil;
    }
    NSString *candidate = [text substringWithRange:NSMakeRange(open.location,
                                                               close.location - open.location + 1)];
    id json = [NSJSONSerialization JSONObjectWithData:[candidate dataUsingEncoding:NSUTF8StringEncoding]
                                              options:0 error:nil];
    return [json isKindOfClass:NSDictionary.class] ? json : nil;
}

- (void)appendAssistantText:(NSString *)text {
    NSMutableDictionary *message = [@{@"role": @"assistant", @"text": text ?: @"",
                                      @"date": @(NSDate.date.timeIntervalSince1970)} mutableCopy];
    [[self messages] addObject:message];
    [self persist];
    self.animateRow = (NSInteger)[self messages].count - 1;
    [self reloadAndScroll];
}

- (void)startStreamingText:(NSString *)text {
    if (!text.length) { [self reloadAndScroll]; return; }
    self.streamFullText = text;
    self.streamShown = 0;
    [self updateSendButton];
    [self reloadAndScroll];
    [self.streamTimer invalidate];
    self.streamTimer = [NSTimer scheduledTimerWithTimeInterval:0.02 target:self
                                                       selector:@selector(streamTick)
                                                       userInfo:nil repeats:YES];
}

- (void)streamTick {
    NSUInteger step = MAX(2, self.streamFullText.length / 90);
    NSUInteger next = MIN(self.streamFullText.length, self.streamShown + step);
    // Never split a composed character (Arabic marks, emoji) mid-reveal:
    // if the cut lands inside one, reveal that whole character at once.
    if (next > self.streamShown && next < self.streamFullText.length) {
        NSRange composed = [self.streamFullText
            rangeOfComposedCharacterSequenceAtIndex:next - 1];
        if (NSMaxRange(composed) > next) next = NSMaxRange(composed);
    }
    self.streamShown = MIN(self.streamFullText.length, MAX(next, self.streamShown + 1));
    NSInteger row = (NSInteger)[self messages].count;
    NSIndexPath *path = [NSIndexPath indexPathForRow:row inSection:0];
    if (row < [self.tableView numberOfRowsInSection:0]) {
        [self.tableView reloadRowsAtIndexPaths:@[path] withRowAnimation:UITableViewRowAnimationNone];
        [self scrollToBottomAnimated:NO];
    }
    if (self.streamShown >= self.streamFullText.length) [self finishStreaming];
}

- (void)finishStreaming {
    if (!self.streamFullText.length) return;
    [self.streamTimer invalidate];
    self.streamTimer = nil;
    NSString *full = self.streamFullText;
    self.streamFullText = nil;
    self.streamShown = 0;
    [self appendAssistantText:full];
    [self updateSendButton];
}

- (void)handleReply:(NSString *)reply execute:(BOOL)execute {
    if (!(execute && self.projectPath)) {
        [self startStreamingText:reply];
        return;
    }
    NSDictionary *action = [self parseActionJSON:reply];
    if (!action) {
        // Model ignored the JSON contract: show its words, change nothing.
        [self startStreamingText:[reply stringByAppendingString:
            ZSAILoc(@"\n\n(لم يُعدَّل أي ملف: الرد لم يكن بصيغة التعديل المتفق عليها.)",
                    @"\n\n(No file was edited: the reply was not in the agreed edit format.)")]];
        return;
    }
    NSString *kind = [action[@"action"] isKindOfClass:NSString.class] ? action[@"action"] : @"";
    if ([kind isEqual:@"none"]) {
        NSString *text = [action[@"reply"] isKindOfClass:NSString.class] ? action[@"reply"] : @"";
        [self startStreamingText:text.length ? text : ZSAILoc(@"لا يوجد رد.", @"No reply.")];
        return;
    }
    if (![kind isEqual:@"edit"]) {
        [self startStreamingText:ZSAILoc(@"وصل رد غير مفهوم من النموذج، ولم يُعدَّل أي ملف.", @"The model sent an unreadable reply, and no file was edited.")];
        return;
    }
    NSString *file = [action[@"file"] isKindOfClass:NSString.class] ? action[@"file"] : @"";
    NSString *content = [action[@"content"] isKindOfClass:NSString.class] ? action[@"content"] : @"";
    NSString *summary = [action[@"summary"] isKindOfClass:NSString.class] ? action[@"summary"] : @"";
    NSString *errorText = nil;
    NSDictionary *card = [self applyEditFile:file content:content summary:summary error:&errorText];
    if (!card) {
        [self appendAssistantText:[NSString stringWithFormat:
            ZSAILoc(@"رُفض التعديل ولم يتغيّر أي ملف: %@",
                    @"The edit was rejected and no file changed: %@"),
            errorText ?: ZSAILoc(@"تعديل غير صالح.", @"Invalid edit.")]];
        return;
    }
    NSMutableDictionary *message = [card mutableCopy];
    [[self messages] addObject:message];
    [self persist];
    self.animateRow = (NSInteger)[self messages].count - 1;
    [self reloadAndScroll];
    [ZSTheme playCompletionFeedback];
}

// Validates, backs up, writes atomically, runs pre-build diagnostics.
// Returns the edit-card message, or nil with an Arabic reason. Never
// overwrites a file with empty content.
- (NSDictionary *)applyEditFile:(NSString *)relative content:(NSString *)content
                        summary:(NSString *)summary error:(NSString **)errorText {
    relative = ZSAITrim(relative);
    if (!relative.length || relative.isAbsolutePath ||
        [relative.pathComponents containsObject:@".."] ||
        [relative containsString:@"\\"]) {
        if (errorText) *errorText = ZSAILoc(@"مسار الملف غير صالح أو خارج المشروع.", @"The file path is invalid or outside the project.");
        return nil;
    }
    if (!ZSAIIsEditableRelativePath(relative)) {
        if (errorText) *errorText = ZSAILoc(@"نوع هذا الملف غير قابل للتعديل النصي.", @"This file type cannot be edited as text.");
        return nil;
    }
    NSData *contentData = [content dataUsingEncoding:NSUTF8StringEncoding];
    if (!contentData.length) {
        if (errorText) *errorText = ZSAILoc(@"المحتوى فارغ، ولن يُكتب فوق ملف بمحتوى فارغ.", @"The content is empty, and a file is never overwritten with empty content.");
        return nil;
    }
    if (contentData.length > 1024 * 1024) {
        if (errorText) *errorText = ZSAILoc(@"المحتوى أكبر من 1MB.", @"The content is larger than 1MB.");
        return nil;
    }
    NSString *projectRoot = self.projectPath.stringByStandardizingPath;
    NSString *destination = [[projectRoot stringByAppendingPathComponent:relative]
                             stringByStandardizingPath];
    if (![destination hasPrefix:[projectRoot stringByAppendingString:@"/"]]) {
        if (errorText) *errorText = ZSAILoc(@"مسار الملف خارج المشروع.", @"The file path is outside the project.");
        return nil;
    }
    // Symlink confinement: the real parent directory must stay in the project.
    NSString *parent = destination.stringByDeletingLastPathComponent;
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *realParent = parent.stringByResolvingSymlinksInPath;
    NSString *realRoot = projectRoot.stringByResolvingSymlinksInPath;
    if (![realParent isEqual:realRoot] &&
        ![realParent hasPrefix:[realRoot stringByAppendingString:@"/"]]) {
        if (errorText) *errorText = ZSAILoc(@"مسار الملف خارج المشروع.", @"The file path is outside the project.");
        return nil;
    }

    BOOL existed = [fm fileExistsAtPath:destination];
    NSString *backupPath = nil;
    if (existed) {
        NSDateFormatter *formatter = [NSDateFormatter new];
        formatter.dateFormat = @"yyyyMMdd-HHmmss";
        NSString *stamp = [NSString stringWithFormat:@"%@-%@",
                           [formatter stringFromDate:NSDate.date],
                           [NSUUID.UUID.UUIDString substringToIndex:8]];
        backupPath = [[ZSAIAppSupportSubdir(@"AIBackups") stringByAppendingPathComponent:stamp]
                      stringByAppendingPathComponent:relative];
        [fm createDirectoryAtPath:backupPath.stringByDeletingLastPathComponent
      withIntermediateDirectories:YES attributes:nil error:nil];
        NSError *copyError = nil;
        if (![fm copyItemAtPath:destination toPath:backupPath error:&copyError]) {
            if (errorText) *errorText = ZSAILoc(@"تعذر إنشاء نسخة احتياطية، فأُلغي التعديل.", @"A backup could not be created, so the edit was cancelled.");
            return nil;
        }
    }
    NSError *writeError = nil;
    if (![content writeToFile:destination atomically:YES
                     encoding:NSUTF8StringEncoding error:&writeError]) {
        if (errorText) *errorText = [NSString stringWithFormat:ZSAILoc(
            @"تعذرت كتابة الملف: %@", @"The file could not be written: %@"),
            writeError.localizedDescription ?: ZSAILoc(@"خطأ غير معروف", @"unknown error")];
        return nil;
    }

    NSArray *diagnostics = TMCPreBuildDiagnostics(projectRoot) ?: @[];
    NSMutableArray *lines = [NSMutableArray array];
    for (NSDictionary *item in diagnostics) {
        if (lines.count >= 3) break;
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *file = [item[@"file"] isKindOfClass:NSString.class] ? item[@"file"] : @"";
        NSString *message = [item[@"message"] isKindOfClass:NSString.class] ? item[@"message"] : @"";
        NSInteger line = [item[@"line"] integerValue];
        [lines addObject:[NSString stringWithFormat:@"%@%@: %@",
                          file.lastPathComponent,
                          line > 0 ? [NSString stringWithFormat:@":%ld", (long)line] : @"",
                          message]];
    }
    return @{@"role": @"assistant",
             @"kind": @"edit",
             @"text": summary.length ? summary : ZSAILoc(@"تم تعديل الملف.", @"File edited."),
             @"file": relative,
             @"summary": summary ?: @"",
             @"backupPath": backupPath ?: @"",
             @"existed": @(existed),
             @"diagCount": @(diagnostics.count),
             @"diagText": [lines componentsJoinedByString:@"\n"],
             @"reverted": @NO,
             @"date": @(NSDate.date.timeIntervalSince1970)};
}

- (void)undoTapped:(UIButton *)sender {
    NSInteger row = sender.tag;
    if (row < 0 || row >= (NSInteger)[self messages].count) return;
    NSMutableDictionary *message = [self messages][row];
    if (![message[@"kind"] isEqual:@"edit"] || [message[@"reverted"] boolValue]) return;
    NSString *relative = message[@"file"];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:ZSAILoc(@"تراجع عن التعديل", @"Undo edit")
                         message:[NSString stringWithFormat:
                                  ZSAILoc(@"ستُستعاد النسخة السابقة من %@.",
                                          @"The previous version of %@ will be restored."),
                                  relative ?: ZSAILoc(@"الملف", @"the file")]
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"إلغاء", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"تراجع", @"Undo") style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.projectPath) return;
        NSString *destination = [[self.projectPath stringByAppendingPathComponent:relative]
                                 stringByStandardizingPath];
        NSString *root = self.projectPath.stringByStandardizingPath;
        if (![destination hasPrefix:[root stringByAppendingString:@"/"]]) {
            ZSAIAlert(self, ZSAILoc(@"تعذر التراجع", @"Could not undo"),
                          ZSAILoc(@"مسار الملف خارج المشروع.", @"The file path is outside the project."));
            return;
        }
        NSFileManager *fm = NSFileManager.defaultManager;
        BOOL ok = NO;
        if ([message[@"existed"] boolValue]) {
            NSString *backup = message[@"backupPath"];
            NSData *data = [backup isKindOfClass:NSString.class] && backup.length
                ? [NSData dataWithContentsOfFile:backup] : nil;
            if (data) {
                [fm createDirectoryAtPath:destination.stringByDeletingLastPathComponent
              withIntermediateDirectories:YES attributes:nil error:nil];
                ok = [data writeToFile:destination options:NSDataWritingAtomic error:nil];
            }
        } else {
            ok = [fm removeItemAtPath:destination error:nil] ||
                 ![fm fileExistsAtPath:destination];
        }
        if (!ok) {
            ZSAIAlert(self, ZSAILoc(@"تعذر التراجع", @"Could not undo"),
                          ZSAILoc(@"لم تُستعد النسخة السابقة. النسخة الاحتياطية ما تزال محفوظة.", @"The previous version was not restored. The backup is still saved."));
            return;
        }
        message[@"reverted"] = @YES;
        [self persist];
        [self reloadAndScroll];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark Fix build errors

- (NSString *)findBuildLogPath {
    if (!self.projectPath) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *best = nil;
    NSDate *bestDate = nil;
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:self.projectPath];
    for (NSString *relative in enumerator) {
        NSString *name = relative.lastPathComponent;
        if ([name hasPrefix:@"."]) { [enumerator skipDescendants]; continue; }
        NSDictionary *attrs = enumerator.fileAttributes;
        if ([attrs[NSFileType] isEqual:NSFileTypeDirectory]) continue;
        NSString *lower = name.lowercaseString;
        BOOL isLog = [lower isEqual:@"build.log"] ||
                     [lower hasPrefix:@"ipabuildlog"] ||
                     ([lower hasSuffix:@".log"] && [lower containsString:@"build"]);
        if (!isLog) continue;
        NSDate *date = attrs[NSFileModificationDate];
        if (!best || (date && [date compare:bestDate] == NSOrderedDescending)) {
            best = [self.projectPath stringByAppendingPathComponent:relative];
            bestDate = date;
        }
    }
    return best;
}

- (void)fixBuildErrors {
    if (!self.projectPath) {
        ZSAIAlert(self, ZSAILoc(@"إصلاح أخطاء البناء", @"Fix build errors"),
                  ZSAILoc(@"اختر مشروعاً أولاً من الشريحة في الأعلى، حتى أقرأ سجل بنائه وأعدّل ملفاته.",
                          @"Choose a project first from the chip above, so I can read its build log and edit its files."));
        return;
    }
    NSString *logPath = [self findBuildLogPath];
    if (!logPath) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:ZSAILoc(@"لا يوجد سجل بناء", @"No build log")
                             message:ZSAILoc(@"لم أجد build.log أو IPABuildLog داخل المشروع. ابنِ المشروع أولاً، أو أرفق سجل البناء كملف ثم اطلب الإصلاح.", @"No build.log or IPABuildLog was found in the project. Build the project first, or attach the build log as a file and ask for the fix.")
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"إلغاء", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:ZSAILoc(@"إرفاق ملف", @"Attach file") style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
                initForOpeningContentTypes:@[UTTypeItem] asCopy:YES];
            picker.delegate = self;
            picker.allowsMultipleSelection = NO;
            [self presentViewController:picker animated:YES completion:nil];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    // Tail of the log is where the actual error lives.
    NSData *data = [NSData dataWithContentsOfFile:logPath];
    NSUInteger cap = 100 * 1024;
    if (data.length > cap) data = [data subdataWithRange:NSMakeRange(data.length - cap, cap)];
    NSString *log = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
        ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding] ?: @"";
    self.modeControl.selectedSegmentIndex = 0; // نفّذ
    [self sendText:ZSAILoc(@"أصلح أخطاء البناء الظاهرة في سجل البناء المرفق. عدّل الملف المسؤول عن الخطأ فقط.", @"Fix the build errors shown in the attached build log. Edit only the file responsible for the error.")
        attachmentName:logPath.lastPathComponent
        attachmentText:log
             imageJPEG:nil];
}

@end

#pragma mark - Public entry points

UIViewController *ZSAIRootController(void) {
    return [ZSAIRootViewController new];
}

UIViewController *ZSAIChatController(NSString *projectPath, NSString *projectName) {
    return [[ZSAIChatViewController alloc] initWithProjectPath:projectPath
                                                   projectName:projectName
                                                        chatId:nil
                                                     createNew:NO];
}

void ZSAISendPrompt(NSString *prompt, NSString *systemPrompt, ZSAICompletion completion) {
    ZSAISendPromptWithImage(prompt, systemPrompt, nil, completion);
}

void ZSAISendPromptWithImage(NSString *prompt, NSString *systemPrompt,
                             NSData *imageJPEG, ZSAICompletion completion) {
    if (!completion) return;
    ZSAIProvider provider = ZSAICurrentProvider();
    // Reuses the exact configured provider/model/base URL and the Keychain
    // key; the key itself never leaves this file. Completion is delivered
    // on the main queue by ZSAISendRequest.
    ZSAISendRequest(provider, ZSAIModelForProvider(provider), ZSAIBaseURL(),
                    ZSAIAPIKey(provider), systemPrompt, @[], prompt ?: @"",
                    imageJPEG,
                    ^(NSString *reply, NSString *errorText) {
        completion(reply, errorText);
    });
}

BOOL ZSAIHasAPIKey(void) {
    return ZSAIAPIKey(ZSAICurrentProvider()).length > 0;
}

NSString *ZSAICurrentProviderName(void) {
    return ZSAIProviderTitle(ZSAICurrentProvider());
}

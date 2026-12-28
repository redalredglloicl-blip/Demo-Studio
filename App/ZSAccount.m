#import "ZSAccount.h"
#import "ZSTheme.h"
#import <AuthenticationServices/AuthenticationServices.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import "../Vendor/libarchive-headers/archive.h"
#import "../Vendor/libarchive-headers/archive_entry.h"

// Google account + project backup to Drive appDataFolder.
// Requires a Google Cloud iOS OAuth client for bundle com.demo.studio:
// set ZSGoogleOAuthClientID in Info.plist (scripts/build.py) and add the
// reversed client ID as a URL scheme. Without it sign-in explains setup
// instead of pretending to work. See docs/GOOGLE_ACCOUNT.md.
static BOOL ZSAccountEnglish(void) {
    return [[NSUserDefaults.standardUserDefaults stringForKey:@"StudioLanguage"] isEqualToString:@"en"];
}
static NSString *ZSAccountLoc(NSString *arabic, NSString *english) {
    return ZSAccountEnglish() ? english : arabic;
}
static BOOL ZSGuestMode(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:@"StudioGuestMode"];
}
static void ZSSetGuestMode(BOOL guest) {
    [NSUserDefaults.standardUserDefaults setBool:guest forKey:@"StudioGuestMode"];
}
static NSString *ZSClientID(void) {
    NSString *v = [NSBundle.mainBundle objectForInfoDictionaryKey:@"ZSGoogleOAuthClientID"];
    return [v isKindOfClass:NSString.class] ? v : @"";
}
static NSString *ZSRedirectScheme(void) {
    NSString *cid = ZSClientID();
    NSString *prefix = [cid componentsSeparatedByString:@"."].firstObject;
    return prefix.length ? [@"com.googleusercontent.apps." stringByAppendingString:prefix] : @"";
}
static void ZSKeychainSet(NSString *key, NSString *value) {
    NSDictionary *q = @{(__bridge id)kSecClass:(__bridge id)kSecClassGenericPassword,
                        (__bridge id)kSecAttrService:@"com.demo.studio.google",
                        (__bridge id)kSecAttrAccount:key};
    SecItemDelete((__bridge CFDictionaryRef)q);
    if (!value) return;
    NSMutableDictionary *add = [q mutableCopy];
    add[(__bridge id)kSecValueData] = [value dataUsingEncoding:NSUTF8StringEncoding];
    add[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlock;
    SecItemAdd((__bridge CFDictionaryRef)add, NULL);
}
static NSString *ZSKeychainGet(NSString *key) {
    NSDictionary *q = @{(__bridge id)kSecClass:(__bridge id)kSecClassGenericPassword,
                        (__bridge id)kSecAttrService:@"com.demo.studio.google",
                        (__bridge id)kSecAttrAccount:key,
                        (__bridge id)kSecReturnData:@YES};
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) return nil;
    NSData *d = CFBridgingRelease(out);
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}
static NSString *ZSBase64URL(NSData *d) {
    // RFC 7636 base64url WITHOUT padding. Keeping the trailing "=" made
    // Google reject sign-in: "Code Challenge must be base64 encoded"
    // (invalid_request 400) — the raw "=" also corrupts query/form parsing
    // of code_challenge and code_verifier.
    NSString *s = [[[d base64EncodedStringWithOptions:0]
        stringByReplacingOccurrencesOfString:@"+" withString:@"-"]
        stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    while ([s hasSuffix:@"="]) s = [s substringToIndex:s.length - 1];
    return s;
}
static NSString *ZSPercentEncode(NSString *s) {
    // Strict RFC 3986 unreserved set only, so values containing : / = &
    // (redirect_uri, scope, verifier) survive query and form encoding.
    static NSCharacterSet *allowed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    });
    return [s stringByAddingPercentEncodingWithAllowedCharacters:allowed];
}
static NSString *ZSRandomString(void) {
    uint8_t bytes[32]; SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes);
    return ZSBase64URL([NSData dataWithBytes:bytes length:sizeof(bytes)]);
}
static void ZSFormPOST(NSString *url, NSDictionary *params, void (^done)(NSDictionary *json, NSError *err)) {
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSString *k in params)
        [pairs addObject:[NSString stringWithFormat:@"%@=%@", k, ZSPercentEncode(params[k])]];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    r.HTTPMethod = @"POST";
    r.HTTPBody = [[pairs componentsJoinedByString:@"&"] dataUsingEncoding:NSUTF8StringEncoding];
    [r setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    [[NSURLSession.sharedSession dataTaskWithRequest:r completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
        id json = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ done([json isKindOfClass:NSDictionary.class] ? json : nil, e); });
    }] resume];
}
static void ZSAPI(NSString *method, NSString *url, NSData *body, NSString *ctype,
                  void (^done)(NSData *d, NSInteger status, NSError *e)) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    r.HTTPMethod = method; r.HTTPBody = body;
    [r setValue:[@"Bearer " stringByAppendingString:ZSKeychainGet(@"access") ?: @""]
        forHTTPHeaderField:@"Authorization"];
    if (ctype) [r setValue:ctype forHTTPHeaderField:@"Content-Type"];
    [[NSURLSession.sharedSession dataTaskWithRequest:r completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
        dispatch_async(dispatch_get_main_queue(), ^{
            done(d, [(NSHTTPURLResponse *)resp statusCode], e); });
    }] resume];
}
static NSArray<NSString *> *ZSProjectRoots(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return @[[docs stringByAppendingPathComponent:@"المشاريع"],
             [docs stringByAppendingPathComponent:@"IPAProjects"]];
}
static NSData *ZSBackupZip(void) {
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"demo-backup.zip"];
    struct archive *a = archive_write_new();
    archive_write_set_format_zip(a);
    if (archive_write_open_filename(a, tmp.UTF8String) != ARCHIVE_OK) { archive_write_free(a); return nil; }
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *root in ZSProjectRoots()) {
        NSDirectoryEnumerator *en = [fm enumeratorAtPath:root];
        for (NSString *rel in en) {
            NSString *full = [root stringByAppendingPathComponent:rel];
            BOOL dir = NO; [fm fileExistsAtPath:full isDirectory:&dir];
            if (dir) continue;
            NSData *data = [NSData dataWithContentsOfFile:full];
            if (!data) continue;
            struct archive_entry *e = archive_entry_new();
            NSString *arc = [NSString stringWithFormat:@"%@/%@", root.lastPathComponent, rel];
            archive_entry_set_pathname(e, arc.UTF8String);
            archive_entry_set_size(e, data.length);
            archive_entry_set_filetype(e, AE_IFREG);
            archive_entry_set_perm(e, 0644);
            archive_write_header(a, e);
            archive_write_data(a, data.bytes, data.length);
            archive_entry_free(e);
        }
    }
    archive_write_close(a); archive_write_free(a);
    return [NSData dataWithContentsOfFile:tmp];
}
static BOOL ZSRestoreZip(NSData *zip) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    struct archive *a = archive_read_new();
    archive_read_support_format_zip(a);
    if (archive_read_open_memory(a, zip.bytes, zip.length) != ARCHIVE_OK) { archive_read_free(a); return NO; }
    struct archive_entry *e; BOOL any = NO;
    while (archive_read_next_header(a, &e) == ARCHIVE_OK) {
        NSString *path = [NSString stringWithUTF8String:archive_entry_pathname(e) ?: ""];
        if (!path.length || [path containsString:@".."]) continue;
        NSString *dest = [docs stringByAppendingPathComponent:path];
        [NSFileManager.defaultManager createDirectoryAtPath:dest.stringByDeletingLastPathComponent
            withIntermediateDirectories:YES attributes:nil error:nil];
        NSMutableData *data = [NSMutableData data];
        char buf[65536]; la_ssize_t n;
        while ((n = archive_read_data(a, buf, sizeof(buf))) > 0) [data appendBytes:buf length:n];
        if ([data writeToFile:dest atomically:YES]) any = YES;
    }
    archive_read_close(a); archive_read_free(a);
    return any;
}

@interface ZSAccountViewController : UITableViewController <ASWebAuthenticationPresentationContextProviding>
@property (nonatomic, strong) ASWebAuthenticationSession *session;
@property (nonatomic, copy) NSString *verifier;
@property (nonatomic, copy) void (^signInCompletion)(void);
@end
@implementation ZSAccountViewController
- (void)viewDidLoad {
    [super viewDidLoad]; self.title = ZSAccountLoc(@"حسابي", @"My Account");
    self.tableView.backgroundColor = [ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
}
- (BOOL)signedIn { return ZSKeychainGet(@"refresh").length > 0; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)t { return 1; }
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return [self signedIn] ? 6 : 3;
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    NSArray *rows = [self signedIn]
        ? @[@[@"person.crop.circle.fill", ZSKeychainGet(@"email") ?: ZSAccountLoc(@"حساب Google", @"Google Account"), ZSAccountLoc(@"مسجل الدخول", @"Signed in")],
            @[@"icloud.and.arrow.up.fill", ZSAccountLoc(@"نسخ المشاريع احتياطياً", @"Back Up Projects"), ZSAccountLoc(@"إلى Google Drive", @"To Google Drive")],
            @[@"icloud.and.arrow.down.fill", ZSAccountLoc(@"استرجاع المشاريع", @"Restore Projects"), ZSAccountLoc(@"من Google Drive", @"From Google Drive")],
            @[@"arrow.triangle.2.circlepath", ZSAccountLoc(@"تغيير الحساب", @"Switch Account"), @""],
            @[@"rectangle.portrait.and.arrow.right", ZSAccountLoc(@"تسجيل الخروج", @"Sign Out"), @""],
            @[@"trash.fill", ZSAccountLoc(@"حذف الحساب نهائياً", @"Delete Account Permanently"), ZSAccountLoc(@"يحذف النسخة الاحتياطية والحساب من التطبيق", @"Deletes the backup and account from the app")]]
        : @[@[@"person.crop.circle.fill", ZSGuestMode() ? ZSAccountLoc(@"ضيف", @"Guest") : ZSAccountLoc(@"غير مسجل الدخول", @"Not Signed In"),
             ZSGuestMode() ? ZSAccountLoc(@"المشاريع محفوظة على هذا الجهاز فقط", @"Projects are saved on this device only") : @""],
            @[@"person.crop.circle.badge.plus", ZSAccountLoc(@"تسجيل الدخول بحساب Google", @"Sign In with Google"),
             ZSAccountLoc(@"النسخ الاحتياطي والاسترجاع عبر Google Drive", @"Backup and restore through Google Drive")],
            @[@"rectangle.portrait.and.arrow.right", ZSGuestMode() ? ZSAccountLoc(@"الخروج من وضع الضيف", @"Exit Guest Mode") : ZSAccountLoc(@"الدخول كضيف", @"Continue as Guest"), @""]];
    NSArray *r = rows[i.row];
    c.textLabel.text = r[1]; c.detailTextLabel.text = r[2];
    c.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    c.imageView.image = [UIImage systemImageNamed:r[0]];
    [ZSTheme styleIconView:c.imageView color:[ZSTheme colorForKey:r[1]]];
    if ([self signedIn] && i.row == 5) c.textLabel.textColor = UIColor.systemRedColor;
    return c;
}
- (void)alert:(NSString *)title message:(NSString *)message {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:ZSAccountLoc(@"حسناً", @"OK") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i {
    [t deselectRowAtIndexPath:i animated:YES];
    if (![self signedIn]) {
        if (i.row == 1) [self signIn];
        else if (i.row == 2) {
            if (ZSGuestMode()) {
                ZSSetGuestMode(NO);
                [self.tableView reloadData];
                [self presentGate];
            } else {
                ZSSetGuestMode(YES);
                [self.tableView reloadData];
            }
        }
        return;
    }
    switch (i.row) {
        case 1: [self backup]; break;
        case 2: [self restore]; break;
        case 3: [self signOut]; [self signIn]; break;
        case 4: [self signOut]; [self.tableView reloadData]; [self presentGate]; break;
        case 5: [self confirmDelete]; break;
    }
}
- (void)presentGate {
    __weak typeof(self) weak = self;
    UIViewController *gate = ZSAccountGateController(^{
        [weak dismissViewControllerAnimated:YES completion:nil];
        [weak.tableView reloadData];
    });
    [self presentViewController:gate animated:YES completion:nil];
}
- (ASPresentationAnchor)presentationAnchorForWebAuthenticationSession:(ASWebAuthenticationSession *)s {
    return self.view.window;
}
- (void)signIn {
    if (!ZSClientID().length) {
        [self alert:ZSAccountLoc(@"يحتاج إعداداً مرة واحدة", @"One-Time Setup Required")
            message:ZSAccountLoc(@"حتى يشتغل تسجيل Google لازم تنشئ OAuth Client من نوع iOS لحزمة com.demo.studio في Google Cloud وتفعّل Drive API، وبعدها ينحط Client ID بالتطبيق. التفاصيل بملف docs/GOOGLE_ACCOUNT.md بالمستودع.", @"Google sign-in needs an iOS OAuth client for com.demo.studio in Google Cloud with the Drive API enabled. See docs/GOOGLE_ACCOUNT.md in the repository.")];
        return;
    }
    self.verifier = ZSRandomString();
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    NSData *v = [self.verifier dataUsingEncoding:NSUTF8StringEncoding];
    CC_SHA256(v.bytes, (CC_LONG)v.length, hash);
    NSString *challenge = ZSBase64URL([NSData dataWithBytes:hash length:sizeof(hash)]);
    NSString *redirect = [ZSRedirectScheme() stringByAppendingString:@":/oauth2redirect"];
    NSString *url = [NSString stringWithFormat:
        @"https://accounts.google.com/o/oauth2/v2/auth?client_id=%@&redirect_uri=%@&response_type=code"
         "&scope=%@&code_challenge=%@&code_challenge_method=S256&access_type=offline&prompt=consent",
        ZSPercentEncode(ZSClientID()), ZSPercentEncode(redirect),
        ZSPercentEncode(@"openid email profile https://www.googleapis.com/auth/drive.appdata"),
        ZSPercentEncode(challenge)];
    __weak typeof(self) weak = self;
    self.session = [[ASWebAuthenticationSession alloc]
        initWithURL:[NSURL URLWithString:url] callbackURLScheme:ZSRedirectScheme()
        completionHandler:^(NSURL *callback, NSError *error) {
            if (!callback) return;
            NSURLComponents *c = [NSURLComponents componentsWithURL:callback resolvingAgainstBaseURL:NO];
            NSString *code = nil;
            for (NSURLQueryItem *q in c.queryItems) if ([q.name isEqual:@"code"]) code = q.value;
            if (!code) return;
            ZSFormPOST(@"https://oauth2.googleapis.com/token",
                @{@"code":code, @"client_id":ZSClientID(), @"redirect_uri":redirect,
                  @"grant_type":@"authorization_code", @"code_verifier":weak.verifier},
                ^(NSDictionary *json, NSError *e) {
                    if (!json[@"access_token"]) { [weak alert:ZSAccountLoc(@"فشل تسجيل الدخول", @"Sign-In Failed") message:e.localizedDescription ?: @""]; return; }
                    ZSKeychainSet(@"access", json[@"access_token"]);
                    if (json[@"refresh_token"]) ZSKeychainSet(@"refresh", json[@"refresh_token"]);
                    ZSAPI(@"GET", @"https://www.googleapis.com/oauth2/v3/userinfo", nil, nil,
                        ^(NSData *d, NSInteger st, NSError *e2) {
                            id info = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
                            if ([info isKindOfClass:NSDictionary.class]) ZSKeychainSet(@"email", info[@"email"]);
                            ZSSetGuestMode(NO);
                            [weak.tableView reloadData];
                            if (weak.signInCompletion) { void (^done)(void)=weak.signInCompletion; weak.signInCompletion=nil; done(); }
                            else [weak alert:ZSAccountLoc(@"تم تسجيل الدخول", @"Signed In") message:ZSAccountLoc(@"مشاريعك تننسخ احتياطياً من هذا القسم، وترجع بتسجيل الدخول بعد إعادة التثبيت.", @"Back up your projects from this section and restore them after reinstalling.")];
                        });
                });
        }];
    self.session.presentationContextProvider = self;
    [self.session start];
}
- (void)refreshToken:(void (^)(BOOL ok))done {
    NSString *refresh = ZSKeychainGet(@"refresh");
    if (!refresh) { done(NO); return; }
    ZSFormPOST(@"https://oauth2.googleapis.com/token",
        @{@"client_id":ZSClientID(), @"refresh_token":refresh, @"grant_type":@"refresh_token"},
        ^(NSDictionary *json, NSError *e) {
            if (json[@"access_token"]) ZSKeychainSet(@"access", json[@"access_token"]);
            done(json[@"access_token"] != nil);
        });
}
- (void)findBackup:(void (^)(NSString *fileID))done {
    NSString *q = [@"name='demo-studio-backup.zip' and 'appDataFolder' in parents"
        stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
    ZSAPI(@"GET", [@"https://www.googleapis.com/drive/v3/files?spaces=appDataFolder&q=" stringByAppendingString:q],
        nil, nil, ^(NSData *d, NSInteger st, NSError *e) {
            id json = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
            NSArray *files = [json isKindOfClass:NSDictionary.class] ? json[@"files"] : nil;
            done(files.firstObject[@"id"]);
        });
}
- (void)backup {
    [self refreshToken:^(BOOL ok) {
        if (!ok) { [self alert:ZSAccountLoc(@"انتهت الجلسة", @"Session Expired") message:ZSAccountLoc(@"سجل الدخول من جديد.", @"Sign in again.")]; return; }
        NSData *zip = ZSBackupZip();
        if (!zip) { [self alert:ZSAccountLoc(@"فشل النسخ", @"Backup Failed") message:ZSAccountLoc(@"تعذر تجهيز ملف المشاريع.", @"Could not prepare the projects file.")]; return; }
        [self findBackup:^(NSString *fileID) {
            NSString *meta = @"{\"name\":\"demo-studio-backup.zip\",\"parents\":[\"appDataFolder\"]}";
            NSString *boundary = @"demo-boundary";
            NSMutableData *body = [NSMutableData data];
            [body appendData:[[NSString stringWithFormat:
                @"--%@\r\nContent-Type: application/json\r\n\r\n%@\r\n--%@\r\nContent-Type: application/zip\r\n\r\n",
                boundary, meta, boundary] dataUsingEncoding:NSUTF8StringEncoding]];
            [body appendData:zip];
            [body appendData:[[NSString stringWithFormat:@"\r\n--%@--", boundary]
                dataUsingEncoding:NSUTF8StringEncoding]];
            NSString *url = fileID
                ? [NSString stringWithFormat:@"https://www.googleapis.com/upload/drive/v3/files/%@?uploadType=multipart", fileID]
                : @"https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart";
            ZSAPI(fileID ? @"PATCH" : @"POST", url, body,
                [@"multipart/related; boundary=" stringByAppendingString:boundary],
                ^(NSData *d, NSInteger st, NSError *e) {
                    [self alert:st < 300 ? ZSAccountLoc(@"تم النسخ الاحتياطي", @"Backup Complete") : ZSAccountLoc(@"فشل النسخ", @"Backup Failed")
                        message:st < 300 ? ZSAccountLoc(@"مشاريعك محفوظة بحسابك.", @"Your projects are saved in your account.") : (e.localizedDescription ?: @"")];
                });
        }];
    }];
}
- (void)restore {
    [self refreshToken:^(BOOL ok) {
        if (!ok) { [self alert:ZSAccountLoc(@"انتهت الجلسة", @"Session Expired") message:ZSAccountLoc(@"سجل الدخول من جديد.", @"Sign in again.")]; return; }
        [self findBackup:^(NSString *fileID) {
            if (!fileID) { [self alert:ZSAccountLoc(@"لا توجد نسخة", @"No Backup") message:ZSAccountLoc(@"ما لكيت نسخة احتياطية بحسابك.", @"No backup was found in your account.")]; return; }
            ZSAPI(@"GET", [NSString stringWithFormat:
                @"https://www.googleapis.com/drive/v3/files/%@?alt=media", fileID], nil, nil,
                ^(NSData *d, NSInteger st, NSError *e) {
                    BOOL restored = st < 300 && d && ZSRestoreZip(d);
                    [self alert:restored ? ZSAccountLoc(@"تم الاسترجاع", @"Restore Complete") : ZSAccountLoc(@"فشل الاسترجاع", @"Restore Failed")
                        message:restored ? ZSAccountLoc(@"مشاريعك رجعت. أعد فتح التطبيق حتى تظهر كلها.", @"Your projects are back. Reopen the app to see them all.") : @""];
                });
        }];
    }];
}
- (void)signOut {
    ZSKeychainSet(@"access", nil); ZSKeychainSet(@"refresh", nil); ZSKeychainSet(@"email", nil);
    ZSSetGuestMode(NO);
}
- (void)confirmDelete {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:ZSAccountLoc(@"حذف الحساب نهائياً؟", @"Delete Account Permanently?")
        message:ZSAccountLoc(@"تنحذف النسخة الاحتياطية من Drive ويتلغي ربط حسابك بالتطبيق. مشاريعك على الجهاز تبقى.", @"The Drive backup will be deleted and your account unlinked. Projects on this device remain.")
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:ZSAccountLoc(@"إلغاء", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weak = self;
    [a addAction:[UIAlertAction actionWithTitle:ZSAccountLoc(@"حذف نهائي", @"Delete Permanently") style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            [weak refreshToken:^(BOOL ok) {
                [weak findBackup:^(NSString *fileID) {
                    void (^finish)(void) = ^{
                        NSString *token = ZSKeychainGet(@"refresh");
                        if (token) ZSFormPOST(@"https://oauth2.googleapis.com/revoke",
                            @{@"token":token}, ^(NSDictionary *j, NSError *e) {});
                        [weak signOut]; [weak.tableView reloadData]; [weak presentGate];
                    };
                    if (!fileID) { finish(); return; }
                    NSString *deleteURL = [@"https://www.googleapis.com/drive/v3/files/" stringByAppendingString:fileID];
                    ZSAPI(@"DELETE", deleteURL, nil, nil,
                        ^(NSData *d, NSInteger st, NSError *e) { finish(); });
                }];
            }];
        }]];
    [self presentViewController:a animated:YES completion:nil];
}
@end

// MARK: - First-launch account gate
// Shown while neither a Google session nor guest mode is stored.
// Google persists in Keychain; guest persists in NSUserDefaults and
// keeps projects local only. Signing out / exiting guest returns here.
@interface ZSAccountGateViewController : UIViewController
@property (nonatomic, copy) void (^completion)(void);
@property (nonatomic, strong) ZSAccountViewController *auth;
@property (nonatomic, strong) UIButton *googleButton;
@property (nonatomic, strong) UIButton *guestButton;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@end
@implementation ZSAccountGateViewController
- (UILabel *)label:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color {
    UILabel *l=[UILabel new]; l.text=text; l.numberOfLines=0; l.textAlignment=NSTextAlignmentCenter;
    l.font=[UIFont systemFontOfSize:size weight:weight]; l.textColor=color; return l;
}
- (UIView *)featureRow:(NSString *)symbol color:(UIColor *)color title:(NSString *)title subtitle:(NSString *)subtitle {
    UIView *row=[UIView new];
    UIImageView *icon=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol]];
    [ZSTheme styleIconView:icon color:color size:44];
    UILabel *t=[self label:title size:16 weight:UIFontWeightSemibold color:UIColor.labelColor];
    t.textAlignment=NSTextAlignmentNatural;
    UILabel *d=[self label:subtitle size:13 weight:UIFontWeightRegular color:UIColor.secondaryLabelColor];
    d.textAlignment=NSTextAlignmentNatural;
    UIStackView *texts=[[UIStackView alloc] initWithArrangedSubviews:@[t,d]];
    texts.axis=UILayoutConstraintAxisVertical; texts.spacing=2;
    UIStackView *stack=[[UIStackView alloc] initWithArrangedSubviews:@[icon,texts]];
    stack.axis=UILayoutConstraintAxisHorizontal; stack.spacing=14; stack.alignment=UIStackViewAlignmentCenter;
    stack.translatesAutoresizingMaskIntoConstraints=NO; [row addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:row.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:row.bottomAnchor]]];
    return row;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor=[ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
    self.modalPresentationStyle=UIModalPresentationFullScreen;
    // Solid accent disc behind the logo (no gradients anywhere).
    UIView *disc=[UIView new]; disc.backgroundColor=[[ZSTheme accentColor] colorWithAlphaComponent:0.14];
    disc.layer.cornerRadius=64; disc.translatesAutoresizingMaskIntoConstraints=NO;
    UIImageView *logo=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"hammer.fill"]];
    [ZSTheme styleIconView:logo color:[ZSTheme accentColor] size:88];
    logo.translatesAutoresizingMaskIntoConstraints=NO;
    [disc addSubview:logo];
    UILabel *title=[self label:@"Demo Studio" size:32 weight:UIFontWeightBold color:UIColor.labelColor];
    UILabel *subtitle=[self label:ZSAccountLoc(@"اختر طريقة الدخول إلى Demo Studio.", @"Choose how to enter Demo Studio.")
        size:16 weight:UIFontWeightRegular color:UIColor.secondaryLabelColor];
    UIView *card=[UIView new]; card.backgroundColor=[ZSTheme cardColor];
    card.layer.cornerRadius=24; card.layer.borderWidth=0.5;
    card.layer.borderColor=UIColor.separatorColor.CGColor;
    UIStackView *features=[[UIStackView alloc] initWithArrangedSubviews:@[
        [self featureRow:@"icloud.and.arrow.up.fill" color:UIColor.systemBlueColor
            title:ZSAccountLoc(@"نسخ احتياطي لمشاريعك", @"Back Up Your Projects") subtitle:ZSAccountLoc(@"بحساب Google في Google Drive", @"With Google in Google Drive")],
        [self featureRow:@"arrow.counterclockwise.circle.fill" color:UIColor.systemGreenColor
            title:ZSAccountLoc(@"استرجاع بعد إعادة التثبيت", @"Restore After Reinstalling") subtitle:ZSAccountLoc(@"بتسجيل الدخول بحساب Google", @"By signing in with Google")],
        [self featureRow:@"iphone" color:UIColor.systemPurpleColor
            title:ZSAccountLoc(@"الدخول كضيف", @"Continue as Guest") subtitle:ZSAccountLoc(@"المشاريع محفوظة على هذا الجهاز فقط", @"Projects are saved on this device only")]]];
    features.axis=UILayoutConstraintAxisVertical; features.spacing=20;
    features.translatesAutoresizingMaskIntoConstraints=NO; [card addSubview:features];
    [NSLayoutConstraint activateConstraints:@[
        [features.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [features.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [features.topAnchor constraintEqualToAnchor:card.topAnchor constant:20],
        [features.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20]]];
    UIButton *button=[UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *cfg=[UIButtonConfiguration filledButtonConfiguration];
    cfg.title=ZSAccountLoc(@"المتابعة بحساب Google", @"Continue with Google");
    cfg.image=[UIImage systemImageNamed:@"person.crop.circle.fill"];
    cfg.imagePadding=10; cfg.cornerStyle=UIButtonConfigurationCornerStyleLarge;
    cfg.baseBackgroundColor=[ZSTheme accentColor]; cfg.baseForegroundColor=UIColor.whiteColor;
    cfg.titleTextAttributesTransformer=^NSDictionary *(NSDictionary *attrs){
        NSMutableDictionary *m=[attrs mutableCopy];
        m[NSFontAttributeName]=[UIFont systemFontOfSize:18 weight:UIFontWeightSemibold]; return m; };
    button.configuration=cfg;
    [button addTarget:self action:@selector(signInTapped) forControlEvents:UIControlEventTouchUpInside];
    self.googleButton=button;
    UIButton *guestButton=[UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *guestCfg=[UIButtonConfiguration grayButtonConfiguration];
    guestCfg.title=ZSAccountLoc(@"الدخول كضيف", @"Continue as Guest");
    guestCfg.image=[UIImage systemImageNamed:@"person.crop.circle"];
    guestCfg.imagePadding=10; guestCfg.cornerStyle=UIButtonConfigurationCornerStyleLarge;
    guestCfg.baseBackgroundColor=[ZSTheme cardColor];
    guestCfg.baseForegroundColor=UIColor.labelColor;
    guestCfg.titleTextAttributesTransformer=^NSDictionary *(NSDictionary *attrs){
        NSMutableDictionary *m=[attrs mutableCopy];
        m[NSFontAttributeName]=[UIFont systemFontOfSize:18 weight:UIFontWeightSemibold]; return m; };
    guestButton.configuration=guestCfg;
    guestButton.layer.borderWidth=1;
    guestButton.layer.borderColor=UIColor.separatorColor.CGColor;
    guestButton.layer.cornerRadius=16;
    [guestButton addTarget:self action:@selector(guestTapped) forControlEvents:UIControlEventTouchUpInside];
    self.guestButton=guestButton;
    self.spinner=[[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.hidesWhenStopped=YES;
    UILabel *note=[self label:ZSAccountLoc(@"لن يظهر هذا مرة أخرى بعد اختيار طريقة الدخول.", @"This will not appear again after you choose.")
        size:13 weight:UIFontWeightRegular color:UIColor.secondaryLabelColor];
    UIStackView *stack=[[UIStackView alloc] initWithArrangedSubviews:@[disc,title,subtitle,card,button,guestButton,note]];
    stack.axis=UILayoutConstraintAxisVertical; stack.spacing=18; stack.alignment=UIStackViewAlignmentFill;
    stack.translatesAutoresizingMaskIntoConstraints=NO; [self.view addSubview:stack];
    [self.view addSubview:self.spinner]; self.spinner.translatesAutoresizingMaskIntoConstraints=NO;
    UILayoutGuide *safe=self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [disc.widthAnchor constraintEqualToConstant:128],
        [disc.heightAnchor constraintEqualToConstant:128],
        [logo.centerXAnchor constraintEqualToAnchor:disc.centerXAnchor],
        [logo.centerYAnchor constraintEqualToAnchor:disc.centerYAnchor],
        [button.heightAnchor constraintEqualToConstant:56],
        [guestButton.heightAnchor constraintEqualToConstant:56],
        [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:28],
        [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-28],
        [stack.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        [self.spinner.centerXAnchor constraintEqualToAnchor:button.centerXAnchor],
        [self.spinner.centerYAnchor constraintEqualToAnchor:button.centerYAnchor]]];
    // Center the disc inside the fill-aligned stack.
    disc.translatesAutoresizingMaskIntoConstraints=NO;
    [disc.centerXAnchor constraintEqualToAnchor:stack.centerXAnchor].active=YES;
}
- (void)guestTapped {
    ZSSetGuestMode(YES);
    if (self.completion) self.completion();
}
- (void)signInTapped {
    self.googleButton.enabled=NO; self.guestButton.enabled=NO; [self.spinner startAnimating];
    self.auth=[[ZSAccountViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    __weak typeof(self) weak=self;
    self.auth.signInCompletion=^{
        [weak.spinner stopAnimating];
        if (weak.completion) weak.completion();
    };
    // Present auth invisibly as context for the web session, then run it.
    [self addChildViewController:self.auth];
    self.auth.view.frame=self.view.bounds; self.auth.view.hidden=YES;
    [self.view addSubview:self.auth.view];
    [self.auth didMoveToParentViewController:self];
    [self.auth signIn];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (!ZSAccountIsSignedIn()) { weak.googleButton.enabled=YES; weak.guestButton.enabled=YES; [weak.spinner stopAnimating]; }
    });
}
@end
BOOL ZSAccountIsSignedIn(void) { return ZSKeychainGet(@"refresh").length > 0; }
BOOL ZSAccountIsGuest(void) { return !ZSAccountIsSignedIn() && ZSGuestMode(); }
BOOL ZSAccountHasAccess(void) { return ZSAccountIsSignedIn() || ZSGuestMode(); }
UIViewController *ZSAccountGateController(void (^completion)(void)) {
    ZSAccountGateViewController *gate=[ZSAccountGateViewController new];
    gate.completion=completion;
    gate.modalPresentationStyle=UIModalPresentationFullScreen;
    return gate;
}

NSString *ZSAccountSubtitle(void) {
    NSString *email = ZSKeychainGet(@"email");
    if (ZSKeychainGet(@"refresh").length && email.length) return email;
    if (ZSGuestMode()) return ZSAccountLoc(@"ضيف · المشاريع على هذا الجهاز فقط", @"Guest · Projects on this device only");
    return ZSAccountLoc(@"تسجيل الدخول بحساب Google", @"Sign In with Google");
}
UIViewController *ZSAccountController(void) {
    return [[ZSAccountViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
}

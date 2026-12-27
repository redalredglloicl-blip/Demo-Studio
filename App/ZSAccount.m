#import "ZSAccount.h"
#import "ZSTheme.h"
#import <AuthenticationServices/AuthenticationServices.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import "../Vendor/libarchive-headers/archive.h"
#import "../Vendor/libarchive-headers/archive_entry.h"

// Google account + project backup to Drive appDataFolder.
// Requires a Google Cloud iOS OAuth client for bundle com.zenith.studio:
// set ZSGoogleOAuthClientID in Info.plist (scripts/build.py) and add the
// reversed client ID as a URL scheme. Without it sign-in explains setup
// instead of pretending to work. See docs/GOOGLE_ACCOUNT.md.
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
                        (__bridge id)kSecAttrService:@"com.zenith.studio.google",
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
                        (__bridge id)kSecAttrService:@"com.zenith.studio.google",
                        (__bridge id)kSecAttrAccount:key,
                        (__bridge id)kSecReturnData:@YES};
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) return nil;
    NSData *d = CFBridgingRelease(out);
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}
static NSString *ZSBase64URL(NSData *d) {
    return [[[d base64EncodedStringWithOptions:0] stringByReplacingOccurrencesOfString:@"+" withString:@"-"]
            stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
}
static NSString *ZSRandomString(void) {
    uint8_t bytes[32]; SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes);
    return ZSBase64URL([NSData dataWithBytes:bytes length:sizeof(bytes)]);
}
static void ZSFormPOST(NSString *url, NSDictionary *params, void (^done)(NSDictionary *json, NSError *err)) {
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSString *k in params)
        [pairs addObject:[NSString stringWithFormat:@"%@=%@", k,
            [params[k] stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet]]];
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
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"zenith-backup.zip"];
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
@end
@implementation ZSAccountViewController
- (void)viewDidLoad {
    [super viewDidLoad]; self.title = @"حسابي";
    self.tableView.backgroundColor = [ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
}
- (BOOL)signedIn { return ZSKeychainGet(@"refresh").length > 0; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)t { return 1; }
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return [self signedIn] ? 6 : 1;
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    NSArray *rows = [self signedIn]
        ? @[@[@"person.crop.circle.fill", ZSKeychainGet(@"email") ?: @"حساب Google", @"مسجل الدخول"],
            @[@"icloud.and.arrow.up.fill", @"نسخ المشاريع احتياطياً", @"إلى Google Drive"],
            @[@"icloud.and.arrow.down.fill", @"استرجاع المشاريع", @"من Google Drive"],
            @[@"arrow.triangle.2.circlepath", @"تغيير الحساب", @""],
            @[@"rectangle.portrait.and.arrow.right", @"تسجيل الخروج", @""],
            @[@"trash.fill", @"حذف الحساب نهائياً", @"يحذف النسخة الاحتياطية والحساب من التطبيق"]]
        : @[@[@"person.crop.circle.badge.plus", @"تسجيل الدخول بحساب Google",
             @"مشاريعك تنحفظ وترجع بعد حذف التطبيق وإعادة تثبيته"]];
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
    [a addAction:[UIAlertAction actionWithTitle:@"حسناً" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i {
    [t deselectRowAtIndexPath:i animated:YES];
    if (![self signedIn]) { [self signIn]; return; }
    switch (i.row) {
        case 1: [self backup]; break;
        case 2: [self restore]; break;
        case 3: [self signOut]; [self signIn]; break;
        case 4: [self signOut]; [self.tableView reloadData]; break;
        case 5: [self confirmDelete]; break;
    }
}
- (ASPresentationAnchor)presentationAnchorForWebAuthenticationSession:(ASWebAuthenticationSession *)s {
    return self.view.window;
}
- (void)signIn {
    if (!ZSClientID().length) {
        [self alert:@"يحتاج إعداداً مرة واحدة"
            message:@"حتى يشتغل تسجيل Google لازم تنشئ OAuth Client من نوع iOS لحزمة com.zenith.studio في Google Cloud وتفعّل Drive API، وبعدها ينحط Client ID بالتطبيق. التفاصيل بملف docs/GOOGLE_ACCOUNT.md بالمستودع."];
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
        ZSClientID(), redirect,
        [@"openid email profile https://www.googleapis.com/auth/drive.appdata"
            stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet],
        challenge];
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
                    if (!json[@"access_token"]) { [weak alert:@"فشل تسجيل الدخول" message:e.localizedDescription ?: @""]; return; }
                    ZSKeychainSet(@"access", json[@"access_token"]);
                    if (json[@"refresh_token"]) ZSKeychainSet(@"refresh", json[@"refresh_token"]);
                    ZSAPI(@"GET", @"https://www.googleapis.com/oauth2/v3/userinfo", nil, nil,
                        ^(NSData *d, NSInteger st, NSError *e2) {
                            id info = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
                            if ([info isKindOfClass:NSDictionary.class]) ZSKeychainSet(@"email", info[@"email"]);
                            [weak.tableView reloadData];
                            [weak alert:@"تم تسجيل الدخول" message:@"مشاريعك تننسخ احتياطياً من هذا القسم، وترجع بتسجيل الدخول بعد إعادة التثبيت."];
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
    NSString *q = [@"name='zenith-studio-backup.zip' and 'appDataFolder' in parents"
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
        if (!ok) { [self alert:@"انتهت الجلسة" message:@"سجل الدخول من جديد."]; return; }
        NSData *zip = ZSBackupZip();
        if (!zip) { [self alert:@"فشل النسخ" message:@"تعذر تجهيز ملف المشاريع."]; return; }
        [self findBackup:^(NSString *fileID) {
            NSString *meta = @"{\"name\":\"zenith-studio-backup.zip\",\"parents\":[\"appDataFolder\"]}";
            NSString *boundary = @"zenith-boundary";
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
                    [self alert:st < 300 ? @"تم النسخ الاحتياطي" : @"فشل النسخ"
                        message:st < 300 ? @"مشاريعك محفوظة بحسابك." : (e.localizedDescription ?: @"")];
                });
        }];
    }];
}
- (void)restore {
    [self refreshToken:^(BOOL ok) {
        if (!ok) { [self alert:@"انتهت الجلسة" message:@"سجل الدخول من جديد."]; return; }
        [self findBackup:^(NSString *fileID) {
            if (!fileID) { [self alert:@"لا توجد نسخة" message:@"ما لكيت نسخة احتياطية بحسابك."]; return; }
            ZSAPI(@"GET", [NSString stringWithFormat:
                @"https://www.googleapis.com/drive/v3/files/%@?alt=media", fileID], nil, nil,
                ^(NSData *d, NSInteger st, NSError *e) {
                    BOOL restored = st < 300 && d && ZSRestoreZip(d);
                    [self alert:restored ? @"تم الاسترجاع" : @"فشل الاسترجاع"
                        message:restored ? @"مشاريعك رجعت. أعد فتح التطبيق حتى تظهر كلها." : @""];
                });
        }];
    }];
}
- (void)signOut {
    ZSKeychainSet(@"access", nil); ZSKeychainSet(@"refresh", nil); ZSKeychainSet(@"email", nil);
}
- (void)confirmDelete {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"حذف الحساب نهائياً؟"
        message:@"تنحذف النسخة الاحتياطية من Drive ويتلغي ربط حسابك بالتطبيق. مشاريعك على الجهاز تبقى."
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"إلغاء" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weak = self;
    [a addAction:[UIAlertAction actionWithTitle:@"حذف نهائي" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            [weak refreshToken:^(BOOL ok) {
                [weak findBackup:^(NSString *fileID) {
                    void (^finish)(void) = ^{
                        NSString *token = ZSKeychainGet(@"refresh");
                        if (token) ZSFormPOST(@"https://oauth2.googleapis.com/revoke",
                            @{@"token":token}, ^(NSDictionary *j, NSError *e) {});
                        [weak signOut]; [weak.tableView reloadData];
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
NSString *ZSAccountSubtitle(void) {
    NSString *email = ZSKeychainGet(@"email");
    if (ZSKeychainGet(@"refresh").length && email.length) return email;
    return @"تسجيل الدخول بحساب Google";
}
UIViewController *ZSAccountController(void) {
    return [[ZSAccountViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
}

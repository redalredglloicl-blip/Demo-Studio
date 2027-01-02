#import "ZSFirebase.h"
#import "ZSAccount.h"
#import "ZSTheme.h"
#import <Security/Security.h>
#import <sys/utsname.h>

// Firebase REST client. No SDK, no Storage, no billing surface.
// See docs/FIREBASE.md for console setup and honest limits.

static NSString *const kFBKeychainService = @"com.demo.studio.firebase";
static NSString *gFBIDToken = nil;          // memory only, never persisted
static NSDate *gFBIDTokenExpiry = nil;
static NSDate *gFBLastPresenceTouch = nil;
static NSDate *gFBLastConfigFetch = nil;
static NSDictionary *gFBLastSettingsSnapshot = nil;
static BOOL gFBApplyingRemoteSettings = NO;

BOOL ZSFBEnabled(void) {
    for (NSString *key in @[@"ZSFirebaseAPIKey", @"ZSFirebaseProjectID", @"ZSFirebaseAppID"]) {
        id v = [NSBundle.mainBundle objectForInfoDictionaryKey:key];
        if (![v isKindOfClass:NSString.class] || ![v length]) return NO;
    }
    return YES;
}
static NSString *ZSFBInfoValue(NSString *key) {
    id v = [NSBundle.mainBundle objectForInfoDictionaryKey:key];
    return [v isKindOfClass:NSString.class] ? v : @"";
}
NSString *ZSFBLocalized(NSString *arabic, NSString *english) {
    BOOL en = [[NSUserDefaults.standardUserDefaults stringForKey:@"StudioLanguage"]
               isEqualToString:@"en"];
    return en ? english : arabic;
}
NSInteger ZSFBCurrentBuild(void) {
    return [[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] integerValue];
}
NSString *ZSFBCurrentVersion(void) {
    return [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"";
}
static NSString *ZSFBDeviceModel(void) {
    struct utsname u; uname(&u);
    return [NSString stringWithUTF8String:u.machine] ?: UIDevice.currentDevice.model;
}

// MARK: - Keychain (Firebase refresh token + uid only)
static void ZSFBKeychainSet(NSString *key, NSString *value) {
    NSDictionary *q = @{(__bridge id)kSecClass:(__bridge id)kSecClassGenericPassword,
                        (__bridge id)kSecAttrService:kFBKeychainService,
                        (__bridge id)kSecAttrAccount:key};
    SecItemDelete((__bridge CFDictionaryRef)q);
    if (!value) return;
    NSMutableDictionary *add = [q mutableCopy];
    add[(__bridge id)kSecValueData] = [value dataUsingEncoding:NSUTF8StringEncoding];
    add[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlock;
    SecItemAdd((__bridge CFDictionaryRef)add, NULL);
}
static NSString *ZSFBKeychainGet(NSString *key) {
    NSDictionary *q = @{(__bridge id)kSecClass:(__bridge id)kSecClassGenericPassword,
                        (__bridge id)kSecAttrService:kFBKeychainService,
                        (__bridge id)kSecAttrAccount:key,
                        (__bridge id)kSecReturnData:@YES};
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) return nil;
    NSData *d = CFBridgingRelease(out);
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}
BOOL ZSFBHasSession(void) {
    return ZSFBEnabled() && ZSFBKeychainGet(@"refresh").length > 0 &&
           ZSFBKeychainGet(@"uid").length > 0;
}
NSString *ZSFBUserID(void) { return ZSFBKeychainGet(@"uid"); }
NSString *ZSFBProvider(void) { return ZSFBKeychainGet(@"provider"); }
BOOL ZSFBIsAdminCached(void) {
    if (!ZSFBHasSession()) return NO;
    NSString *uid = [NSUserDefaults.standardUserDefaults stringForKey:@"ZSFBAdminUID"];
    return [uid isEqualToString:ZSFBUserID()] &&
           [NSUserDefaults.standardUserDefaults boolForKey:@"ZSFBIsAdmin"];
}
static void ZSFBSetAdminCached(BOOL admin) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setBool:admin forKey:@"ZSFBIsAdmin"];
    if (ZSFBUserID()) [d setObject:ZSFBUserID() forKey:@"ZSFBAdminUID"];
}
void ZSFBClearSession(void) {
    // Sign-out clears the session/admin verdict only. The config and
    // forced-update caches deliberately survive: signing out, switching
    // accounts, or continuing as guest must not bypass a forced update.
    for (NSString *k in @[@"refresh", @"uid", @"provider", @"email"]) ZSFBKeychainSet(k, nil);
    gFBIDToken = nil; gFBIDTokenExpiry = nil; gFBLastPresenceTouch = nil;
    ZSFBSetAdminCached(NO);
}

// MARK: - Encoding helpers
static NSString *ZSFBPercentEncode(NSString *s) {
    static NSCharacterSet *allowed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    });
    return [s stringByAddingPercentEncodingWithAllowedCharacters:allowed];
}
static NSString *ZSFBEncodePath(NSString *path) {
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *seg in [path componentsSeparatedByString:@"/"])
        if (seg.length) [parts addObject:ZSFBPercentEncode(seg)];
    return [parts componentsJoinedByString:@"/"];
}
static NSString *ZSFBISO8601(NSDate *date) {
    static NSISO8601DateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [NSISO8601DateFormatter new];
        fmt.formatOptions = NSISO8601DateFormatWithInternetDateTime |
                            NSISO8601DateFormatWithFractionalSeconds;
    });
    return [fmt stringFromDate:date];
}
static NSDate *ZSFBParseISO8601(NSString *s) {
    static NSISO8601DateFormatter *frac, *plain;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        frac = [NSISO8601DateFormatter new];
        frac.formatOptions = NSISO8601DateFormatWithInternetDateTime |
                             NSISO8601DateFormatWithFractionalSeconds;
        plain = [NSISO8601DateFormatter new];
        plain.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    });
    return [frac dateFromString:s] ?: [plain dateFromString:s];
}

// MARK: - Firestore Value encode/decode (pure, unit-tested)
NSDictionary *ZSFBEncodeValue(id value) {
    if (!value || value == NSNull.null) return @{@"nullValue": NSNull.null};
    if ([value isKindOfClass:NSString.class]) return @{@"stringValue": value};
    if ([value isKindOfClass:NSDate.class])
        return @{@"timestampValue": ZSFBISO8601(value)};
    if ([value isKindOfClass:NSData.class])
        return @{@"bytesValue": [value base64EncodedStringWithOptions:0]};
    if ([value isKindOfClass:NSNumber.class]) {
        if (CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID())
            return @{@"booleanValue": @([value boolValue])};
        const char *t = [value objCType];
        if (t && (strcmp(t, @encode(double)) == 0 || strcmp(t, @encode(float)) == 0))
            return @{@"doubleValue": @([value doubleValue])};
        return @{@"integerValue": [NSString stringWithFormat:@"%lld",
                                    [value longLongValue]]};
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *items = [NSMutableArray array];
        for (id item in value) [items addObject:ZSFBEncodeValue(item)];
        return @{@"arrayValue": @{@"values": items}};
    }
    if ([value isKindOfClass:NSDictionary.class])
        return @{@"mapValue": @{@"fields": ZSFBEncodeFields(value)}};
    return @{@"stringValue": [value description]};
}
id ZSFBDecodeValue(NSDictionary *value) {
    if (![value isKindOfClass:NSDictionary.class]) return NSNull.null;
    if (value[@"stringValue"]) return value[@"stringValue"];
    if (value[@"booleanValue"]) return @([value[@"booleanValue"] boolValue]);
    if (value[@"integerValue"])
        return @([value[@"integerValue"] longLongValue]);
    if (value[@"doubleValue"]) {
        id d = value[@"doubleValue"];
        if ([d isKindOfClass:NSString.class]) {
            if ([d isEqualToString:@"NaN"]) return @(NAN);
            if ([d isEqualToString:@"Infinity"]) return @(INFINITY);
            if ([d isEqualToString:@"-Infinity"]) return @(-INFINITY);
            return @([d doubleValue]);
        }
        return @([d doubleValue]);
    }
    if (value[@"timestampValue"]) {
        NSDate *d = ZSFBParseISO8601(value[@"timestampValue"]);
        return d ?: NSNull.null;
    }
    if (value[@"bytesValue"]) {
        NSData *d = [[NSData alloc] initWithBase64EncodedString:value[@"bytesValue"]
                                                         options:0];
        return d ?: NSNull.null;
    }
    if (value[@"arrayValue"]) {
        NSMutableArray *items = [NSMutableArray array];
        for (NSDictionary *item in value[@"arrayValue"][@"values"] ?: @[])
            [items addObject:ZSFBDecodeValue(item)];
        return items;
    }
    if (value[@"mapValue"])
        return ZSFBDecodeFields(value[@"mapValue"][@"fields"] ?: @{});
    if (value[@"referenceValue"]) return value[@"referenceValue"];
    if (value[@"geoPointValue"]) return value[@"geoPointValue"];
    return NSNull.null; // nullValue and anything unknown
}
NSDictionary *ZSFBEncodeFields(NSDictionary *fields) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *k in fields) out[k] = ZSFBEncodeValue(fields[k]);
    return out;
}
NSDictionary *ZSFBDecodeFields(NSDictionary *fields) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *k in fields) out[k] = ZSFBDecodeValue(fields[k]);
    return out;
}
NSDictionary *ZSFBDecodeJWTPayload(NSString *jwt) {
    NSArray *parts = [jwt componentsSeparatedByString:@"."];
    if (parts.count != 3) return nil;
    NSString *b64 = [[parts[1] stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                     stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    while (b64.length % 4) b64 = [b64 stringByAppendingString:@"="];
    NSData *d = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    id json = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    return [json isKindOfClass:NSDictionary.class] ? json : nil;
}

// MARK: - HTTP
typedef void (^ZSFBHTTPDone)(NSDictionary *_Nullable json, NSInteger status,
                             NSString *_Nullable message);
static NSString *ZSFBErrorMessage(NSDictionary *json, NSInteger status, NSError *e) {
    id err = json[@"error"];
    if ([err isKindOfClass:NSDictionary.class]) {
        NSString *m = err[@"message"];
        if (m.length) return m;
    }
    if (e) return e.localizedDescription;
    return [NSString stringWithFormat:@"HTTP %ld", (long)status];
}
static void ZSFBHTTP(NSString *method, NSString *url, NSData *body,
                     NSString *contentType, NSString *bearer, ZSFBHTTPDone done) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    r.HTTPMethod = method; r.HTTPBody = body; r.timeoutInterval = 20;
    if (contentType) [r setValue:contentType forHTTPHeaderField:@"Content-Type"];
    if (bearer.length)
        [r setValue:[@"Bearer " stringByAppendingString:bearer]
            forHTTPHeaderField:@"Authorization"];
    // Lets the owner later restrict the API key to this bundle ID.
    NSString *bundle = NSBundle.mainBundle.bundleIdentifier;
    if (bundle.length) [r setValue:bundle forHTTPHeaderField:@"X-Ios-Bundle-Identifier"];
    [[NSURLSession.sharedSession dataTaskWithRequest:r
        completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
            NSInteger status = [(NSHTTPURLResponse *)resp statusCode];
            id json = d.length ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([json isKindOfClass:NSDictionary.class])
                    done(json, status, status < 300 ? nil : ZSFBErrorMessage(json, status, e));
                else if ([json isKindOfClass:NSArray.class])
                    done(@{@"_array": json}, status,
                         status < 300 ? nil : ZSFBErrorMessage(nil, status, e));
                else
                    done(nil, status, status < 300 && !e ? nil
                         : ZSFBErrorMessage(nil, status, e));
            });
        }] resume];
}
static void ZSFBJSONRequest(NSString *method, NSString *url, NSDictionary *body,
                            NSString *bearer, ZSFBHTTPDone done) {
    NSData *data = body ? [NSJSONSerialization dataWithJSONObject:body options:0 error:nil] : nil;
    ZSFBHTTP(method, url, data, @"application/json", bearer, done);
}
static NSString *ZSFBDocumentsBase(void) {
    return [NSString stringWithFormat:
        @"https://firestore.googleapis.com/v1/projects/%@/databases/(default)/documents",
        ZSFBPercentEncode(ZSFBInfoValue(@"ZSFirebaseProjectID"))];
}
static NSString *ZSFBDocumentName(NSString *path) {
    return [NSString stringWithFormat:@"projects/%@/databases/(default)/documents/%@",
            ZSFBInfoValue(@"ZSFirebaseProjectID"), path];
}

// MARK: - Auth (Identity Toolkit REST)
static void ZSFBStoreAuthResponse(NSDictionary *json, NSString *provider,
                                  NSString *email) {
    if (json[@"refreshToken"]) ZSFBKeychainSet(@"refresh", json[@"refreshToken"]);
    if (json[@"localId"]) ZSFBKeychainSet(@"uid", json[@"localId"]);
    if (provider) ZSFBKeychainSet(@"provider", provider);
    NSString *mail = json[@"email"] ?: email;
    if (mail) ZSFBKeychainSet(@"email", mail);
    gFBIDToken = json[@"idToken"];
    NSInteger expires = [json[@"expiresIn"] integerValue];
    gFBIDTokenExpiry = expires > 0
        ? [NSDate dateWithTimeIntervalSinceNow:expires] : nil;
}
void ZSFBRefreshSession(ZSFBCompletion done) {
    if (!ZSFBEnabled() || !ZSFBKeychainGet(@"refresh").length) {
        if (done) done(NO, nil); return;
    }
    NSString *body = [NSString stringWithFormat:@"grant_type=refresh_token&refresh_token=%@",
                      ZSFBPercentEncode(ZSFBKeychainGet(@"refresh"))];
    NSString *url = [NSString stringWithFormat:
        @"https://securetoken.googleapis.com/v1/token?key=%@",
        ZSFBPercentEncode(ZSFBInfoValue(@"ZSFirebaseAPIKey"))];
    ZSFBHTTP(@"POST", url, [body dataUsingEncoding:NSUTF8StringEncoding],
             @"application/x-www-form-urlencoded", nil,
             ^(NSDictionary *json, NSInteger status, NSString *message) {
        if (status < 300 && json[@"id_token"]) {
            // securetoken uses snake_case and user_id instead of localId.
            NSMutableDictionary *m = [NSMutableDictionary dictionary];
            m[@"idToken"] = json[@"id_token"];
            m[@"refreshToken"] = json[@"refresh_token"];
            m[@"localId"] = json[@"user_id"];
            m[@"expiresIn"] = json[@"expires_in"];
            ZSFBStoreAuthResponse(m, nil, nil);
            if (done) done(YES, nil);
        } else {
            // A revoked/expired refresh token must not loop forever.
            if ([message containsString:@"TOKEN_EXPIRED"] ||
                [message containsString:@"USER_NOT_FOUND"] ||
                [message containsString:@"INVALID_REFRESH_TOKEN"])
                ZSFBClearSession();
            if (done) done(NO, message);
        }
    });
}
void ZSFBWithIDToken(void (^done)(NSString *idToken)) {
    if (gFBIDToken.length && gFBIDTokenExpiry &&
        [gFBIDTokenExpiry timeIntervalSinceNow] > 60) { done(gFBIDToken); return; }
    if (!ZSFBHasSession()) { done(nil); return; }
    ZSFBRefreshSession(^(BOOL ok, NSString *message) { done(ok ? gFBIDToken : nil); });
}
static void ZSFBSignInWithIdpCredential(NSString *credentialKey, NSString *credential,
                                        NSString *linkIDToken, NSString *email,
                                        ZSFBCompletion done);
static void ZSFBSignInWithIdp(NSString *googleIDToken, NSString *googleAccessToken,
                              NSString *linkIDToken, NSString *email,
                              ZSFBCompletion done) {
    // The manual OAuth flow's id_token audience is the iOS client, while
    // Firebase Google sign-in normally expects the Web client audience.
    // Try the id_token first; if Firebase rejects it, fall back to the
    // Google access_token credential form documented for signInWithIdp.
    // Either way Google/Drive sign-in itself is unaffected.
    if (!googleIDToken.length) {
        ZSFBSignInWithIdpCredential(@"access_token", googleAccessToken,
                                    linkIDToken, email, done);
        return;
    }
    ZSFBSignInWithIdpCredential(@"id_token", googleIDToken, linkIDToken, email,
        ^(BOOL ok, NSString *message) {
            if (ok || !googleAccessToken.length) { if (done) done(ok, message); return; }
            ZSFBSignInWithIdpCredential(@"access_token", googleAccessToken,
                                        linkIDToken, email, done);
        });
}
static void ZSFBSignInWithIdpCredential(NSString *credentialKey, NSString *credential,
                                        NSString *linkIDToken, NSString *email,
                                        ZSFBCompletion done) {
    NSMutableDictionary *body = [NSMutableDictionary dictionary];
    body[@"postBody"] = [NSString stringWithFormat:@"%@=%@&providerId=google.com",
                         credentialKey, ZSFBPercentEncode(credential)];
    body[@"requestUri"] = @"http://localhost";
    body[@"returnSecureToken"] = @YES;
    if (linkIDToken.length) body[@"idToken"] = linkIDToken; // anonymous -> Google link
    NSString *url = [NSString stringWithFormat:
        @"https://identitytoolkit.googleapis.com/v1/accounts:signInWithIdp?key=%@",
        ZSFBPercentEncode(ZSFBInfoValue(@"ZSFirebaseAPIKey"))];
    ZSFBJSONRequest(@"POST", url, body, nil,
        ^(NSDictionary *json, NSInteger status, NSString *message) {
        if (status < 300 && json[@"localId"]) {
            ZSFBStoreAuthResponse(json, @"google", email);
            ZSFBOnAuthenticated(json[@"email"] ?: email, json[@"displayName"]);
            if (done) done(YES, nil);
            return;
        }
        // Google account already owns a Firebase user: linking is impossible,
        // sign in plainly. Anonymous data stays under the old uid.
        if (linkIDToken.length &&
            ([message containsString:@"FEDERATED_USER_ID_ALREADY_LINKED"] ||
             [message containsString:@"EMAIL_EXISTS"])) {
            ZSFBSignInWithIdpCredential(credentialKey, credential, nil, email, done);
            return;
        }
        if (done) done(NO, message);
    });
}
void ZSFBExchangeGoogleCredential(NSString *idToken, NSString *accessToken,
                                  NSString *email, ZSFBCompletion done) {
    // Google credentials are used here and immediately dropped; the
    // id_token is never written to Keychain, defaults, or disk.
    if (!ZSFBEnabled() || (!idToken.length && !accessToken.length)) {
        if (done) done(NO, nil); return;
    }
    if ([ZSFBProvider() isEqualToString:@"anonymous"] && ZSFBHasSession()) {
        ZSFBWithIDToken(^(NSString *anonToken) {
            ZSFBSignInWithIdp(idToken, accessToken, anonToken, email, done);
        });
    } else {
        ZSFBSignInWithIdp(idToken, accessToken, nil, email, done);
    }
}
void ZSFBExchangeGoogleIDToken(NSString *idToken, NSString *email, ZSFBCompletion done) {
    ZSFBExchangeGoogleCredential(idToken, nil, email, done);
}
void ZSFBEnsureAnonymous(ZSFBCompletion done) {
    if (!ZSFBEnabled()) { if (done) done(NO, nil); return; }
    if (ZSFBHasSession()) {
        ZSFBWithIDToken(^(NSString *token) {
            if (token) ZSFBOnAuthenticated(ZSFBKeychainGet(@"email"), nil);
            if (done) done(token != nil, nil);
        });
        return;
    }
    NSString *url = [NSString stringWithFormat:
        @"https://identitytoolkit.googleapis.com/v1/accounts:signUp?key=%@",
        ZSFBPercentEncode(ZSFBInfoValue(@"ZSFirebaseAPIKey"))];
    ZSFBJSONRequest(@"POST", url, @{@"returnSecureToken": @YES}, nil,
        ^(NSDictionary *json, NSInteger status, NSString *message) {
        if (status < 300 && json[@"localId"]) {
            ZSFBStoreAuthResponse(json, @"anonymous", nil);
            ZSFBOnAuthenticated(nil, nil);
            if (done) done(YES, nil);
        } else if (done) done(NO, message);
    });
}

// MARK: - Firestore primitives
// Authenticated request with one refresh-and-retry on 401.
static void ZSFBFirestore(NSString *method, NSString *url, NSDictionary *body,
                          BOOL authenticated, ZSFBHTTPDone done) {
    if (!authenticated) { ZSFBJSONRequest(method, url, body, nil, done); return; }
    ZSFBWithIDToken(^(NSString *token) {
        ZSFBJSONRequest(method, url, body, token,
            ^(NSDictionary *json, NSInteger status, NSString *message) {
            if (status == 401 && ZSFBHasSession()) {
                gFBIDToken = nil; gFBIDTokenExpiry = nil;
                ZSFBRefreshSession(^(BOOL ok, NSString *m) {
                    if (!ok) { done(json, status, message); return; }
                    ZSFBJSONRequest(method, url, body, gFBIDToken, done);
                });
            } else done(json, status, message);
        });
    });
}
void ZSFBGetDocument(NSString *path, BOOL authenticated,
                     void (^done)(NSDictionary *fields, BOOL exists, NSString *message)) {
    if (!ZSFBEnabled()) { done(nil, NO, nil); return; }
    NSString *url = [NSString stringWithFormat:@"%@/%@",
                     ZSFBDocumentsBase(), ZSFBEncodePath(path)];
    ZSFBFirestore(@"GET", url, nil, authenticated,
        ^(NSDictionary *json, NSInteger status, NSString *message) {
        if (status == 404) { done(nil, NO, nil); return; }
        if (status < 300 && json)
            done(ZSFBDecodeFields(json[@"fields"] ?: @{}), YES, nil);
        else done(nil, NO, message);
    });
}
void ZSFBWriteDocument(NSString *path, NSDictionary *fields,
                       NSArray<NSString *> *serverTimeFields,
                       NSNumber *mustExist, ZSFBCompletion done) {
    if (!ZSFBEnabled()) { if (done) done(NO, nil); return; }
    NSMutableDictionary *write = [NSMutableDictionary dictionary];
    write[@"update"] = @{@"name": ZSFBDocumentName(path),
                         @"fields": ZSFBEncodeFields(fields ?: @{})};
    NSMutableArray *mask = [NSMutableArray array];
    for (NSString *k in fields ?: @{}) [mask addObject:k];
    // Transform fields are set by the server and stay out of the mask;
    // Rules then see them equal to request.time.
    if (mask.count) write[@"updateMask"] = @{@"fieldPaths": mask};
    if (serverTimeFields.count) {
        NSMutableArray *transforms = [NSMutableArray array];
        for (NSString *f in serverTimeFields)
            [transforms addObject:@{@"fieldPath": f,
                                    @"setToServerValue": @"REQUEST_TIME"}];
        write[@"updateTransforms"] = transforms;
    }
    if (mustExist) write[@"currentDocument"] = @{@"exists": mustExist};
    NSString *url = [ZSFBDocumentsBase() stringByAppendingString:@":commit"];
    ZSFBFirestore(@"POST", url, @{@"writes": @[write]}, YES,
        ^(NSDictionary *json, NSInteger status, NSString *message) {
        if (done) done(status < 300, status < 300 ? nil : message);
    });
}
void ZSFBDeleteDocument(NSString *path, ZSFBCompletion done) {
    if (!ZSFBEnabled()) { if (done) done(NO, nil); return; }
    NSString *url = [NSString stringWithFormat:@"%@/%@",
                     ZSFBDocumentsBase(), ZSFBEncodePath(path)];
    ZSFBFirestore(@"DELETE", url, nil, YES,
        ^(NSDictionary *json, NSInteger status, NSString *message) {
        if (done) done(status < 300 || status == 404,
                       status < 300 || status == 404 ? nil : message);
    });
}
static NSDictionary *ZSFBWhereClause(NSString *field, NSString *op, id value) {
    if (!field.length || !op.length || !value) return nil;
    return @{@"fieldFilter": @{@"field": @{@"fieldPath": field},
                               @"op": op, @"value": ZSFBEncodeValue(value)}};
}
void ZSFBQueryCollection(NSString *collection, NSString *whereField,
                         NSString *whereOp, id whereValue,
                         NSString *orderByField, BOOL descending,
                         NSInteger limit, ZSFBDataCompletion done) {
    if (!ZSFBEnabled()) { done(nil, nil); return; }
    NSMutableDictionary *query = [NSMutableDictionary dictionary];
    query[@"from"] = @[@{@"collectionId": collection}];
    NSDictionary *where = ZSFBWhereClause(whereField, whereOp, whereValue);
    if (where) query[@"where"] = where;
    if (orderByField.length)
        query[@"orderBy"] = @[@{@"field": @{@"fieldPath": orderByField},
                                @"direction": descending ? @"DESCENDING" : @"ASCENDING"}];
    if (limit > 0) query[@"limit"] = @(limit);
    NSString *url = [ZSFBDocumentsBase() stringByAppendingString:@":runQuery"];
    // Authenticated when a session exists; public collections (active
    // announcements) also work signed-out under the rules.
    ZSFBFirestore(@"POST", url, @{@"structuredQuery": query}, ZSFBHasSession(),
        ^(NSDictionary *json, NSInteger status, NSString *message) {
        if (status >= 300) { done(nil, message); return; }
        NSMutableArray *rows = [NSMutableArray array];
        for (NSDictionary *entry in json[@"_array"] ?: @[]) {
            NSDictionary *doc = entry[@"document"];
            if (![doc isKindOfClass:NSDictionary.class]) continue;
            NSMutableDictionary *row =
                [ZSFBDecodeFields(doc[@"fields"] ?: @{}) mutableCopy];
            row[@"_id"] = [doc[@"name"] lastPathComponent] ?: @"";
            NSString *base = [NSString stringWithFormat:
                @"projects/%@/databases/(default)/documents/",
                ZSFBInfoValue(@"ZSFirebaseProjectID")];
            if ([doc[@"name"] hasPrefix:base])
                row[@"_path"] = [doc[@"name"] substringFromIndex:base.length];
            [rows addObject:row];
        }
        done(rows, nil);
    });
}
void ZSFBCountCollection(NSString *collection, NSString *whereField,
                         NSString *whereOp, id whereValue,
                         void (^done)(NSInteger count, NSString *message)) {
    if (!ZSFBEnabled()) { done(0, nil); return; }
    NSMutableDictionary *query = [NSMutableDictionary dictionary];
    query[@"from"] = @[@{@"collectionId": collection}];
    NSDictionary *where = ZSFBWhereClause(whereField, whereOp, whereValue);
    if (where) query[@"where"] = where;
    NSDictionary *body = @{@"structuredAggregationQuery": @{
        @"structuredQuery": query,
        @"aggregations": @[@{@"alias": @"count", @"count": @{}}]}};
    NSString *url = [ZSFBDocumentsBase()
                     stringByAppendingString:@":runAggregationQuery"];
    ZSFBFirestore(@"POST", url, body, YES,
        ^(NSDictionary *json, NSInteger status, NSString *message) {
        if (status >= 300) { done(0, message); return; }
        NSDictionary *first = [json[@"_array"] firstObject];
        id value = first[@"result"][@"aggregateFields"][@"count"];
        done([ZSFBDecodeValue(value) integerValue], nil);
    });
}
static void ZSFBListSubcollection(NSString *path,
                                  void (^done)(NSArray<NSString *> *docPaths)) {
    NSString *url = [NSString stringWithFormat:@"%@/%@?pageSize=100",
                     ZSFBDocumentsBase(), ZSFBEncodePath(path)];
    ZSFBFirestore(@"GET", url, nil, YES,
        ^(NSDictionary *json, NSInteger status, NSString *message) {
        NSMutableArray *paths = [NSMutableArray array];
        for (NSDictionary *doc in json[@"documents"] ?: @[]) {
            NSString *name = doc[@"name"];
            NSString *base = [NSString stringWithFormat:
                @"projects/%@/databases/(default)/documents/",
                ZSFBInfoValue(@"ZSFirebaseProjectID")];
            if ([name hasPrefix:base])
                [paths addObject:[name substringFromIndex:base.length]];
        }
        done(paths);
    });
}


void ZSFBListDocuments(NSString *collectionPath, ZSFBDataCompletion done) {
    if (!ZSFBEnabled()) { done(nil, nil); return; }
    ZSFBListSubcollection(collectionPath, ^(NSArray<NSString *> *paths) {
        if (!paths.count) { done(@[], nil); return; }
        NSMutableArray *rows = [NSMutableArray array];
        __block NSInteger pending = paths.count;
        for (NSString *path in paths) {
            ZSFBGetDocument(path, YES,
                ^(NSDictionary *fields, BOOL exists, NSString *message) {
                if (exists && fields) {
                    NSMutableDictionary *row = [fields mutableCopy];
                    row[@"_id"] = path.lastPathComponent;
                    row[@"_path"] = path;
                    [rows addObject:row];
                }
                if (--pending == 0) done(rows, nil);
            });
        }
    });
}

// MARK: - Remote config (fail-open)
static NSDictionary *ZSFBDefaultConfig(void) {
    return @{@"maintenance": @NO, @"minBuild": @0, @"latestBuild": @0,
             @"latestVersion": @"", @"updateUrl": @"", @"flags": @{}};
}
static id ZSFBPlistSafe(id value) {
    if ([value isKindOfClass:NSDate.class])
        return @([value timeIntervalSince1970]);
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        for (NSString *k in value) out[k] = ZSFBPlistSafe(value[k]);
        return out;
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *out = [NSMutableArray array];
        for (id item in value) [out addObject:ZSFBPlistSafe(item)];
        return out;
    }
    if ([value isKindOfClass:NSString.class] ||
        [value isKindOfClass:NSNumber.class]) return value;
    return NSNull.null;
}
// Explicit forced-update cache (build 100), separate from the whole
// config cache: once a forced update is known on this device it must
// survive Wi-Fi off, app reopen, sign-out and account switching, and
// only a successful config fetch/save that clears it (or updating past
// the minimum) removes it. It stores exactly what the forced screen
// needs, so the screen is complete offline.
static NSString *const kFBForcedUpdateCacheKey = @"ZSFBForcedUpdateCache";
static NSDictionary *ZSFBForcedUpdateCache(void) {
    NSDictionary *cached = [NSUserDefaults.standardUserDefaults
        dictionaryForKey:kFBForcedUpdateCacheKey];
    return cached.count ? cached : nil;
}
NSDictionary *ZSFBConfig(void) {
    NSDictionary *cached =
        [NSUserDefaults.standardUserDefaults dictionaryForKey:@"ZSFBConfigCache"];
    NSMutableDictionary *merged = [ZSFBDefaultConfig() mutableCopy];
    if (cached.count) [merged addEntriesFromDictionary:cached];
    // Overlay the explicit forced cache: if the config cache was lost
    // but a forced update was known, the gate and its screen still
    // reconstruct. A successful fetch/save keeps both in sync, so this
    // never resurrects a cleared forced update.
    NSDictionary *forced = ZSFBForcedUpdateCache();
    if (forced) {
        if ([forced[@"minBuild"] integerValue] >
            [merged[@"minBuild"] integerValue])
            merged[@"minBuild"] = forced[@"minBuild"];
        NSMutableDictionary *flags =
            [merged[@"flags"] isKindOfClass:NSDictionary.class]
                ? [merged[@"flags"] mutableCopy]
                : [NSMutableDictionary dictionary];
        NSDictionary *forcedFlags = forced[@"flags"];
        if ([forcedFlags isKindOfClass:NSDictionary.class])
            for (NSString *k in forcedFlags)
                if (!flags[k]) flags[k] = forcedFlags[k];
        merged[@"flags"] = flags;
        for (NSString *k in @[@"updateMessageAr", @"updateMessageEn",
                              @"updateUrl"])
            if (![merged[k] isKindOfClass:NSString.class] ||
                ![merged[k] length])
                if ([forced[k] isKindOfClass:NSString.class])
                    merged[k] = forced[k];
    }
    return merged;
}
BOOL ZSFBVersionIsBelow(NSString *version, NSString *minimumVersion) {
    if (![version isKindOfClass:NSString.class] || !version.length ||
        ![minimumVersion isKindOfClass:NSString.class] ||
        !minimumVersion.length)
        return NO;
    NSArray<NSString *> *a = [version componentsSeparatedByString:@"."];
    NSArray<NSString *> *b =
        [minimumVersion componentsSeparatedByString:@"."];
    NSUInteger count = MAX(a.count, b.count);
    for (NSUInteger i = 0; i < count; i++) {
        NSInteger av = i < a.count ? a[i].integerValue : 0;
        NSInteger bv = i < b.count ? b[i].integerValue : 0;
        if (av != bv) return av < bv;
    }
    return NO;
}
// Whether this config forces an update for the running build/version,
// ignoring who is signed in. Admin exemption and the after-login rule
// are applied by the decision/presentation layer, not here, so the
// device cache is written even on an admin device (a normal account
// signing in later on the same device is still gated).
static BOOL ZSFBConfigForcesUpdate(NSDictionary *config,
                                   NSInteger currentBuild,
                                   NSString *currentVersion) {
    if (!config) return NO;
    NSDictionary *flags = [config[@"flags"] isKindOfClass:NSDictionary.class]
        ? config[@"flags"] : @{};
    id enabled = flags[@"forcedUpdateEnabled"];
    // Explicit clear wins over any stale minimum left in the document.
    if ([enabled isKindOfClass:NSNumber.class] && ![enabled boolValue])
        return NO;
    NSInteger minBuild = [config[@"minBuild"] integerValue];
    if (minBuild > currentBuild) return YES;
    NSString *minVersion = flags[@"forcedUpdateMinVersion"];
    if ([minVersion isKindOfClass:NSString.class] && minVersion.length)
        return ZSFBVersionIsBelow(currentVersion, minVersion);
    // Explicit enable with no minimum at all: disable this version.
    if ([enabled isKindOfClass:NSNumber.class] && [enabled boolValue] &&
        minBuild <= 0)
        return YES;
    return NO;
}
ZSFBGateDecision ZSFBDecisionForConfigVersion(NSDictionary *config,
                                              NSInteger currentBuild,
                                              NSString *currentVersion,
                                              BOOL isAdmin) {
    if (!config) return ZSFBGateDecisionNone; // fail-open
    // Normal users only: admin/management is exempt from maintenance
    // and from forced update/disable-version alike.
    if (isAdmin) return ZSFBGateDecisionNone;
    if ([config[@"maintenance"] boolValue])
        return ZSFBGateDecisionMaintenance;
    if (ZSFBConfigForcesUpdate(config, currentBuild, currentVersion))
        return ZSFBGateDecisionForcedUpdate;
    return ZSFBGateDecisionNone;
}
ZSFBGateDecision ZSFBDecisionForConfig(NSDictionary *config,
                                       NSInteger currentBuild, BOOL isAdmin) {
    return ZSFBDecisionForConfigVersion(config, currentBuild,
                                        ZSFBCurrentVersion(), isAdmin);
}
static ZSFBGateDecision ZSFBCurrentGateDecision(void) {
    return ZSFBDecisionForConfigVersion(ZSFBConfig(), ZSFBCurrentBuild(),
                                        ZSFBCurrentVersion(),
                                        ZSFBIsAdminCached());
}
NSString *ZSFBDeveloperUsername(void) {
    NSString *remote = ZSFBFlagString(@"developerUsername");
    NSString *cached = [NSUserDefaults.standardUserDefaults
        stringForKey:@"ZSDeveloperUsernameCache"];
    NSString *value = remote.length ? remote
                      : (cached.length ? cached : @"@nopiae");
    value = [value stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!value.length) value = @"@nopiae";
    return [value hasPrefix:@"@"] ? value
                                  : [@"@" stringByAppendingString:value];
}
void ZSFBNoteConfigSaved(NSDictionary *config) {
    if (![config isKindOfClass:NSDictionary.class]) return;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setObject:ZSFBPlistSafe(config) forKey:@"ZSFBConfigCache"];
    NSDictionary *flags = [config[@"flags"] isKindOfClass:NSDictionary.class]
        ? config[@"flags"] : @{};
    NSString *developer = flags[@"developerUsername"];
    // A saved/fetched config is complete, so a missing username is a
    // clear: reset the cache to the fallback instead of leaving the
    // previous username showing in Settings / on the forced screen.
    [d setObject:[developer isKindOfClass:NSString.class] &&
                  developer.length
              ? ([developer hasPrefix:@"@"] ? developer
                   : [@"@" stringByAppendingString:developer])
              : @"@nopiae"
          forKey:@"ZSDeveloperUsernameCache"];
    if (ZSFBConfigForcesUpdate(config, ZSFBCurrentBuild(),
                               ZSFBCurrentVersion())) {
        NSMutableDictionary *forced = [NSMutableDictionary dictionary];
        forced[@"minBuild"] = @([config[@"minBuild"] integerValue]);
        NSMutableDictionary *forcedFlags = [NSMutableDictionary dictionary];
        for (NSString *k in @[@"forcedUpdateEnabled",
                              @"forcedUpdateMinVersion",
                              @"developerUsername"])
            if (flags[k]) forcedFlags[k] = flags[k];
        forced[@"flags"] = forcedFlags;
        for (NSString *k in @[@"updateMessageAr", @"updateMessageEn",
                              @"updateUrl"])
            forced[k] = [config[k] isKindOfClass:NSString.class]
                ? config[k] : @"";
        [d setObject:ZSFBPlistSafe(forced)
              forKey:kFBForcedUpdateCacheKey];
    } else {
        // A known-good config that no longer forces this build/version
        // is the only thing that clears the cached forced state.
        [d removeObjectForKey:kFBForcedUpdateCacheKey];
    }
}
BOOL ZSFBFlagBool(NSString *key, BOOL fallback) {
    id v = ZSFBConfig()[@"flags"][key];
    return [v isKindOfClass:NSNumber.class] ? [v boolValue] : fallback;
}
NSString *ZSFBFlagString(NSString *key) {
    id v = ZSFBConfig()[@"flags"][key];
    return [v isKindOfClass:NSString.class] ? v : nil;
}
static void ZSFBFetchConfig(BOOL force, void (^done)(void)) {
    if (!ZSFBEnabled()) { if (done) done(); return; }
    if (!force && gFBLastConfigFetch &&
        [gFBLastConfigFetch timeIntervalSinceNow] > -300) {
        if (done) done(); return;
    }
    gFBLastConfigFetch = NSDate.date;
    // Public read, no auth: the gate must work before sign-in, and an
    // expired token must never turn a public read into a lockout.
    ZSFBGetDocument(@"config/app", NO,
        ^(NSDictionary *fields, BOOL exists, NSString *message) {
        if (exists && fields) ZSFBNoteConfigSaved(fields);
        // Missing doc or network failure: keep every cache, including
        // a known forced update (Wi-Fi off is not a bypass). Only a
        // never-configured device with no cache fails open.
        if (done) done();
    });
}
static UIViewController *ZSFBTopmost(UIViewController *vc) {
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}
static BOOL ZSFBValidUpdateURL(NSString *url) {
    NSURL *u = [NSURL URLWithString:url ?: @""];
    return u && ([u.scheme isEqualToString:@"https"] ||
                 [u.scheme isEqualToString:@"http"]) && u.host.length > 0;
}

@interface ZSFBGateViewController : UIViewController
@property (nonatomic) ZSFBGateDecision decision;
@property (nonatomic, copy) void (^proceed)(void);
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *messageLabel;
@property (nonatomic, strong) UIButton *updateButton;
@property (nonatomic, strong) UIButton *developerButton;
@property (nonatomic, strong) UIButton *signInButton;
@end
@implementation ZSFBGateViewController
- (UILabel *)label:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)w
             color:(UIColor *)color {
    UILabel *l = [UILabel new]; l.text = text; l.numberOfLines = 0;
    l.textAlignment = NSTextAlignmentCenter;
    l.font = [UIFont systemFontOfSize:size weight:w]; l.textColor = color;
    return l;
}
- (UIButton *)button:(NSString *)title symbol:(NSString *)symbol
               color:(UIColor *)color action:(SEL)action filled:(BOOL)filled {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *cfg = filled
        ? [UIButtonConfiguration filledButtonConfiguration]
        : [UIButtonConfiguration grayButtonConfiguration];
    cfg.title = title; cfg.image = [UIImage systemImageNamed:symbol];
    cfg.imagePadding = 10;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    cfg.baseBackgroundColor = filled ? color : [ZSTheme cardColor];
    cfg.baseForegroundColor = filled ? UIColor.whiteColor : UIColor.labelColor;
    cfg.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attrs) {
        NSMutableDictionary *m = [attrs mutableCopy];
        m[NSFontAttributeName] =
            [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        return m;
    };
    b.configuration = cfg;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [b.heightAnchor constraintEqualToConstant:54].active = YES;
    return b;
}
- (NSString *)configMessage {
    NSDictionary *c = ZSFBConfig();
    BOOL en = [[NSUserDefaults.standardUserDefaults stringForKey:@"StudioLanguage"]
               isEqualToString:@"en"];
    NSString *key = self.decision == ZSFBGateDecisionMaintenance
        ? (en ? @"maintenanceMessageEn" : @"maintenanceMessageAr")
        : (en ? @"updateMessageEn" : @"updateMessageAr");
    NSString *other = self.decision == ZSFBGateDecisionMaintenance
        ? (en ? @"maintenanceMessageAr" : @"maintenanceMessageEn")
        : (en ? @"updateMessageAr" : @"updateMessageEn");
    NSString *m = [c[key] isKindOfClass:NSString.class] && [c[key] length]
        ? c[key] : c[other];
    if ([m isKindOfClass:NSString.class] && m.length) return m;
    return self.decision == ZSFBGateDecisionMaintenance
        ? ZSFBLocalized(@"Demo Studio تحت الصيانة حالياً. مشاريعك على جهازك محفوظة، وحاول بعد قليل.",
                        @"Demo Studio is under maintenance. Your projects on this device are safe; please try again shortly.")
        : ZSFBLocalized(@"هذه النسخة لم تعد مدعومة. حدّث Demo Studio للمتابعة، ومشاريعك على جهازك محفوظة.",
                        @"This version is no longer supported. Update Demo Studio to continue; your projects on this device are safe.");
}
- (void)refreshContent {
    BOOL maintenance = self.decision == ZSFBGateDecisionMaintenance;
    self.titleLabel.text = maintenance
        ? ZSFBLocalized(@"صيانة", @"Maintenance")
        : ZSFBLocalized(@"يلزم التحديث", @"Update Required");
    self.iconView.image = [UIImage systemImageNamed:
        maintenance ? @"wrench.and.screwdriver.fill"
                    : @"arrow.down.circle.fill"];
    [ZSTheme styleIconView:self.iconView
                     color:maintenance ? UIColor.systemOrangeColor
                                       : UIColor.systemBlueColor
                      size:96];
    self.messageLabel.text = [self configMessage];
    NSString *url = ZSFBConfig()[@"updateUrl"];
    self.updateButton.hidden = !(self.decision == ZSFBGateDecisionForcedUpdate &&
                                 ZSFBValidUpdateURL(url));
    // Developer Telegram username, linked to the admin username-change
    // (flags.developerUsername, fallback @nopiae) — the same value
    // Settings shows, refreshed here whenever config is re-fetched.
    UIButtonConfiguration *developerCfg = self.developerButton.configuration;
    developerCfg.title = [NSString stringWithFormat:@"%@ %@",
        ZSFBLocalized(@"المطور على تيليغرام:", @"Developer on Telegram:"),
        ZSFBDeveloperUsername()];
    self.developerButton.configuration = developerCfg;
    self.developerButton.hidden =
        self.decision != ZSFBGateDecisionForcedUpdate;
    // Sign-in stays available on the forced screen too: it is the
    // admin/management exemption path (verify, then pass), never a
    // bypass for a normal account.
    self.signInButton.hidden = NO;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.modalPresentationStyle = UIModalPresentationFullScreen;
    self.view.backgroundColor = [ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
    BOOL maintenance = self.decision == ZSFBGateDecisionMaintenance;
    UIImageView *icon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:maintenance ? @"wrench.and.screwdriver.fill"
                                              : @"arrow.down.circle.fill"]];
    self.iconView = icon;
    // Fixed color, standard 52 tile (scaled up only as the gate emblem).
    [ZSTheme styleIconView:icon
                     color:maintenance ? UIColor.systemOrangeColor
                                       : UIColor.systemBlueColor
                      size:96];
    UILabel *title = [self label:maintenance
                        ? ZSFBLocalized(@"صيانة", @"Maintenance")
                        : ZSFBLocalized(@"يلزم التحديث", @"Update Required")
                            size:30 weight:UIFontWeightBold color:UIColor.labelColor];
    self.titleLabel = title;
    self.messageLabel = [self label:[self configMessage] size:16
                             weight:UIFontWeightRegular
                              color:UIColor.secondaryLabelColor];
    self.updateButton = [self button:ZSFBLocalized(@"تحديث الآن", @"Update Now")
                              symbol:@"arrow.down.circle.fill"
                               color:UIColor.systemBlueColor
                              action:@selector(updateTapped) filled:YES];
    self.developerButton = [self button:@""
                                 symbol:@"paperplane.fill"
                                  color:UIColor.systemBlueColor
                                 action:@selector(developerTapped) filled:NO];
    self.signInButton = [self button:ZSFBLocalized(@"تسجيل الدخول", @"Sign In")
                              symbol:@"person.crop.circle.fill"
                               color:UIColor.systemBlueColor
                              action:@selector(signInTapped) filled:YES];
    UIButton *retry = [self button:ZSFBLocalized(@"إعادة المحاولة", @"Retry")
                            symbol:@"arrow.clockwise"
                             color:UIColor.systemBlueColor
                            action:@selector(retryTapped) filled:NO];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:
        @[icon, title, self.messageLabel, self.updateButton,
          self.developerButton, self.signInButton, retry]];
    stack.axis = UILayoutConstraintAxisVertical; stack.spacing = 18;
    stack.alignment = UIStackViewAlignmentFill;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:28],
        [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-28],
        [stack.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor]]];
    [icon.centerXAnchor constraintEqualToAnchor:stack.centerXAnchor].active = YES;
    [self refreshContent];
}
- (void)updateTapped {
    NSString *url = ZSFBConfig()[@"updateUrl"];
    if (ZSFBValidUpdateURL(url))
        [UIApplication.sharedApplication openURL:[NSURL URLWithString:url]
                                         options:@{} completionHandler:nil];
}
- (void)developerTapped {
    NSString *username = [ZSFBDeveloperUsername()
        stringByReplacingOccurrencesOfString:@"@" withString:@""];
    // Only a plain Telegram username may reach the URL.
    NSCharacterSet *allowed = [NSCharacterSet
        characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_"];
    if (!username.length ||
        [username rangeOfCharacterFromSet:allowed.invertedSet].location
            != NSNotFound)
        username = @"nopiae";
    [UIApplication.sharedApplication
        openURL:[NSURL URLWithString:
                    [@"https://t.me/" stringByAppendingString:username]]
        options:@{} completionHandler:nil];
}
- (void)dismissAndProceed {
    void (^proceed)(void) = self.proceed; self.proceed = nil;
    [self dismissViewControllerAnimated:YES completion:^{ if (proceed) proceed(); }];
}
- (void)retryTapped {
    // Re-verify the account and re-fetch config: the gate only lifts
    // for a verified admin, a cleared forced update/maintenance, or
    // an updated build. A failed fetch keeps the cached forced state.
    __weak typeof(self) weak = self;
    ZSFBVerifyAdmin(^(BOOL isAdmin) {
        ZSFBFetchConfig(YES, ^{
            ZSFBGateDecision d = ZSFBCurrentGateDecision();
            if (d == ZSFBGateDecisionNone ||
                (d == ZSFBGateDecisionForcedUpdate &&
                 !ZSAccountHasAccess()))
                [weak dismissAndProceed];
            else { weak.decision = d; [weak refreshContent]; }
        });
    });
}
- (void)signInTapped {
    // Admin/management exemption path: sign in (account gate above
    // this gate), bootstrap Firebase, verify admins/{uid}; only a
    // verified admin passes. A normal account stays gated, and a
    // signed-in normal account is offered the account gate once so
    // the admin can switch accounts without leaving this screen.
    __weak typeof(self) weak = self;
    __block BOOL offeredSwitch = NO;
    __block void (^checkAdmin)(void) = nil;
    checkAdmin = ^{
        ZSAccountFirebaseBootstrap(^(BOOL ok) {
            ZSFBVerifyAdmin(^(BOOL isAdmin) {
                if (isAdmin) { [weak dismissAndProceed]; return; }
                if (ZSAccountIsSignedIn() && !offeredSwitch) {
                    offeredSwitch = YES;
                    UIViewController *gate = ZSAccountGateController(^{
                        [weak dismissViewControllerAnimated:YES
                                                 completion:checkAdmin];
                    });
                    [weak presentViewController:gate animated:YES
                                     completion:nil];
                    return;
                }
                UIAlertController *a = [UIAlertController
                    alertControllerWithTitle:
                        weak.decision == ZSFBGateDecisionMaintenance
                            ? ZSFBLocalized(@"الصيانة مستمرة",
                                            @"Maintenance Continues")
                            : ZSFBLocalized(@"يلزم التحديث",
                                            @"Update Required")
                    message:ZSFBLocalized(
                        @"هذا الحساب ليس حساب إدارة، فلا يمكن تجاوزه. حدّث التطبيق أو سجل دخول بحساب الإدارة.",
                        @"This is not an admin account, so it cannot bypass this. Update the app or sign in with the admin account.")
                    preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction
                    actionWithTitle:ZSFBLocalized(@"حسناً", @"OK")
                    style:UIAlertActionStyleDefault handler:nil]];
                [weak presentViewController:a animated:YES completion:nil];
            });
        });
    };
    if (ZSAccountIsSignedIn()) { checkAdmin(); return; }
    UIViewController *gate = ZSAccountGateController(^{
        [weak dismissViewControllerAnimated:YES completion:checkAdmin];
    });
    [self presentViewController:gate animated:YES completion:nil];
}
@end

static __weak ZSFBGateViewController *gFBGate = nil;
static void ZSFBTouchPresenceIfNeeded(void);
static void ZSFBPresentGateIfNeeded(UIViewController *presenter,
                                    void (^proceed)(void)) {
    ZSFBGateDecision d = ZSFBCurrentGateDecision();
    if (d == ZSFBGateDecisionNone) {
        if (gFBGate) {
            if (proceed) gFBGate.proceed = proceed;
            [gFBGate dismissAndProceed];
        } else if (proceed) proceed();
        return;
    }
    if (gFBGate) {
        gFBGate.decision = d;
        if (proceed) gFBGate.proceed = proceed;
        [gFBGate refreshContent];
        return;
    }
    // Forced update activates only after login + account
    // verification: before that, proceed to the account gate; the
    // after-verification check presents it for a normal user. The
    // cached forced state is untouched by this deferral.
    if (d == ZSFBGateDecisionForcedUpdate && !ZSAccountHasAccess()) {
        if (proceed) proceed();
        return;
    }
    if (!presenter) { if (proceed) proceed(); return; }
    ZSFBGateViewController *gate = [ZSFBGateViewController new];
    gate.decision = d; gate.proceed = proceed;
    gate.modalPresentationStyle = UIModalPresentationFullScreen;
    gFBGate = gate;
    [ZSFBTopmost(presenter) presentViewController:gate animated:NO completion:nil];
}
void ZSFBHandleLaunchGates(UIViewController *presenter, void (^proceed)(void)) {
    if (!ZSFBEnabled()) { if (proceed) proceed(); return; }
    // Cached blocking config gates immediately (maintenance before
    // login; forced update once an account/guest session exists, so
    // Wi-Fi off + reopen still shows it); a fresh fetch can clear it
    // only by actually succeeding with a non-forcing config.
    ZSFBGateDecision cached = ZSFBCurrentGateDecision();
    if (cached != ZSFBGateDecisionNone) {
        ZSFBPresentGateIfNeeded(presenter, proceed);
        ZSFBFetchConfig(YES, ^{
            if (ZSFBCurrentGateDecision() == ZSFBGateDecisionNone)
                [gFBGate dismissAndProceed];
            else if (gFBGate) {
                gFBGate.decision = ZSFBCurrentGateDecision();
                [gFBGate refreshContent];
            }
        });
        return;
    }
    ZSFBFetchConfig(NO, ^{ ZSFBPresentGateIfNeeded(presenter, proceed); });
}
void ZSFBCheckGatesAfterAccountVerification(UIViewController *presenter,
                                            void (^proceed)(void)) {
    if (!ZSFBEnabled()) { if (proceed) proceed(); return; }
    // Login has happened (Google or guest). Bootstrap + verify the
    // account first, then force-fetch config, then gate normal users.
    // Offline, bootstrap/verify fall back to the cached session and
    // cached admin verdict, and the cached forced state still gates.
    ZSAccountFirebaseBootstrap(^(BOOL ok) {
        ZSFBVerifyAdmin(^(BOOL isAdmin) {
            ZSFBFetchConfig(YES, ^{
                ZSFBPresentGateIfNeeded(presenter, proceed);
            });
        });
    });
}
void ZSFBRefreshGates(UIViewController *root) {
    if (!ZSFBEnabled() || !root) return;
    // Foreground: keep device identity/last-seen fresh (throttled)
    // and re-check the gate. A cached forced update re-presents
    // immediately for a signed-in/guest normal user even if the
    // config fetch then fails offline.
    ZSFBTouchPresenceIfNeeded();
    if (ZSFBCurrentGateDecision() != ZSFBGateDecisionNone)
        ZSFBPresentGateIfNeeded(root, nil);
    ZSFBFetchConfig(NO, ^{ ZSFBPresentGateIfNeeded(root, nil); });
}

// MARK: - Announcements + dismissible update notice
void ZSFBPresentAnnouncementsAndUpdateNotice(UIViewController *presenter) {
    if (!ZSFBEnabled() || !presenter || gFBGate) return;
    // No orderBy here: where+orderBy would need a composite index.
    ZSFBQueryCollection(@"announcements", @"active", @"EQUAL", @YES,
                        nil, NO, 20,
                        ^(NSArray *unsorted, NSString *message) {
        NSArray *rows = [unsorted sortedArrayUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [b[@"priority"] compare:a[@"priority"] ?: @0];
            }];
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        NSMutableArray *seen = [[d arrayForKey:@"ZSFBSeenAnnouncements"] mutableCopy]
            ?: [NSMutableArray array];
        NSDictionary *pick = nil;
        for (NSDictionary *row in rows ?: @[]) {
            if ([seen containsObject:row[@"_id"]]) continue;
            NSDate *starts = row[@"startsAt"], *ends = row[@"endsAt"];
            if ([starts isKindOfClass:NSDate.class] &&
                [starts timeIntervalSinceNow] > 0) continue;
            if ([ends isKindOfClass:NSDate.class] &&
                [ends timeIntervalSinceNow] < 0) continue;
            pick = row; break; // highest priority first
        }
        UIViewController *top = ZSFBTopmost(presenter);
        if (top.presentedViewController) return;
        BOOL en = [[d stringForKey:@"StudioLanguage"] isEqualToString:@"en"];
        if (pick) {
            NSString *title = en && [pick[@"titleEn"] length]
                ? pick[@"titleEn"] : pick[@"titleAr"];
            NSString *body = en && [pick[@"bodyEn"] length]
                ? pick[@"bodyEn"] : pick[@"bodyAr"];
            UIAlertController *a = [UIAlertController
                alertControllerWithTitle:title ?: @"Demo Studio"
                message:body ?: @"" preferredStyle:UIAlertControllerStyleAlert];
            NSString *pickID = pick[@"_id"];
            [a addAction:[UIAlertAction
                actionWithTitle:ZSFBLocalized(@"حسناً", @"OK")
                style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                    if (pickID && ![seen containsObject:pickID]) {
                        [seen addObject:pickID];
                        while (seen.count > 100) [seen removeObjectAtIndex:0];
                        [d setObject:seen forKey:@"ZSFBSeenAnnouncements"];
                    }
                }]];
            [top presentViewController:a animated:YES completion:nil];
            return;
        }
        NSDictionary *config = ZSFBConfig();
        NSInteger latest = [config[@"latestBuild"] integerValue];
        if (latest <= ZSFBCurrentBuild()) return;
        if ([d integerForKey:@"ZSFBSeenUpdateBuild"] >= latest) return;
        NSString *msg = en && [config[@"updateMessageEn"] length]
            ? config[@"updateMessageEn"] : config[@"updateMessageAr"];
        if (![msg isKindOfClass:NSString.class] || !msg.length)
            msg = ZSFBLocalized(@"يتوفر تحديث جديد لـDemo Studio.",
                                @"A new Demo Studio update is available.");
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:ZSFBLocalized(@"تحديث متوفر", @"Update Available")
            message:msg preferredStyle:UIAlertControllerStyleAlert];
        NSString *url = config[@"updateUrl"];
        if (ZSFBValidUpdateURL(url)) {
            [a addAction:[UIAlertAction
                actionWithTitle:ZSFBLocalized(@"تحديث", @"Update")
                style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                    [d setInteger:latest forKey:@"ZSFBSeenUpdateBuild"];
                    [UIApplication.sharedApplication
                        openURL:[NSURL URLWithString:url] options:@{}
                        completionHandler:nil];
                }]];
        }
        [a addAction:[UIAlertAction
            actionWithTitle:ZSFBLocalized(@"لاحقاً", @"Later")
            style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
                [d setInteger:latest forKey:@"ZSFBSeenUpdateBuild"];
            }]];
        [top presentViewController:a animated:YES completion:nil];
    });
}

// MARK: - Profile / device / admin verification
void ZSFBVerifyAdmin(void (^done)(BOOL isAdmin)) {
    if (!ZSFBHasSession()) { if (done) done(NO); return; }
    NSDictionary *claims = gFBIDToken ? ZSFBDecodeJWTPayload(gFBIDToken) : nil;
    if ([claims[@"admin"] boolValue]) {
        ZSFBSetAdminCached(YES); if (done) done(YES); return;
    }
    NSString *path = [@"admins/" stringByAppendingString:ZSFBUserID()];
    ZSFBGetDocument(path, YES,
        ^(NSDictionary *fields, BOOL exists, NSString *message) {
        // Network failure keeps the previous cached verdict; a definite
        // 404 clears it. Rules re-check every admin request regardless.
        if (exists || !message) ZSFBSetAdminCached(exists);
        if (done) done(exists || (message && ZSFBIsAdminCached()));
    });
}
static void ZSFBTouchProfile(NSString *email, NSString *displayName) {
    NSString *uid = ZSFBUserID(); if (!uid) return;
    NSString *path = [@"users/" stringByAppendingString:uid];
    ZSFBGetDocument(path, YES,
        ^(NSDictionary *fields, BOOL exists, NSString *message) {
        NSMutableDictionary *f = [NSMutableDictionary dictionary];
        if (email.length) f[@"email"] = email;
        if (displayName.length) f[@"displayName"] = displayName;
        f[@"lastBuild"] = @(ZSFBCurrentBuild());
        f[@"lastVersion"] = ZSFBCurrentVersion();
        if (exists) {
            ZSFBWriteDocument(path, f, @[@"lastSeenAt"], @YES, nil);
        } else if (!message) {
            f[@"uid"] = uid;
            f[@"provider"] = ZSFBProvider() ?: @"anonymous";
            f[@"banned"] = @NO;
            f[@"platform"] = @"ios";
            ZSFBWriteDocument(path, f, @[@"createdAt", @"lastSeenAt"], @NO,
                ^(BOOL ok, NSString *m) {
                if (!ok) { // lost a create race: fall back to update
                    NSMutableDictionary *u = [f mutableCopy];
                    for (NSString *k in @[@"uid", @"provider", @"banned", @"platform"])
                        [u removeObjectForKey:k];
                    ZSFBWriteDocument(path, u, @[@"lastSeenAt"], @YES, nil);
                }
            });
        }
    });
}
// Device identity for the admin Users section: model (machine
// identifier, e.g. iPhone12,1), iOS version, app version + build, and
// server-time lastSeenAt (firstSeenAt on create). This is exactly the
// users/{uid}/devices/{deviceId} shape the Firestore rules allow.
static void ZSFBTouchDevice(void) {
    NSString *uid = ZSFBUserID(); if (!uid) return;
    NSString *deviceID = ZSFBKeychainGet(@"deviceId");
    if (!deviceID.length) {
        deviceID = UIDevice.currentDevice.identifierForVendor.UUIDString
            ?: NSUUID.UUID.UUIDString;
        ZSFBKeychainSet(@"deviceId", deviceID);
    }
    NSString *path = [NSString stringWithFormat:@"users/%@/devices/%@",
                      uid, deviceID];
    ZSFBGetDocument(path, YES,
        ^(NSDictionary *fields, BOOL exists, NSString *message) {
        if (message && !exists) return;
        NSDictionary *f = @{@"model": ZSFBDeviceModel(),
                            @"iosVersion": UIDevice.currentDevice.systemVersion ?: @"",
                            @"appBuild": @(ZSFBCurrentBuild()),
                            @"appVersion": ZSFBCurrentVersion()};
        NSArray *times = exists ? @[@"lastSeenAt"]
                                : @[@"firstSeenAt", @"lastSeenAt"];
        ZSFBWriteDocument(path, f, times, exists ? @YES : @NO, nil);
    });
}

// MARK: - Settings sync (whitelist only, never secrets)
static NSArray<NSString *> *ZSFBSettingsKeys(void) {
    return @[@"StudioLanguage", 
             @"ZSAccentColorRGBA", @"StudioFont", @"StudioSDKVersion",
             @"StudioDeploymentTarget", @"StudioCxxStandard",
             @"StudioOptimization", @"StudioSymbolPolicy",
             @"StudioExportDylib", @"StudioPackageEnabled"];
}
static NSDictionary *ZSFBSettingsSnapshot(void) {
    NSMutableDictionary *snap = [NSMutableDictionary dictionary];
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    for (NSString *k in ZSFBSettingsKeys()) {
        id v = [d objectForKey:k];
        if ([v isKindOfClass:NSString.class] ||
            [v isKindOfClass:NSNumber.class] ||
            [v isKindOfClass:NSArray.class]) snap[k] = v;
    }
    return snap;
}
static void ZSFBPushSettings(ZSFBCompletion done) {
    NSString *uid = ZSFBUserID();
    if (!uid) { if (done) done(NO, nil); return; }
    NSDictionary *snap = ZSFBSettingsSnapshot();
    NSString *path = [NSString stringWithFormat:@"users/%@/private/settings", uid];
    ZSFBWriteDocument(path,
        @{@"values": snap, @"updatedByBuild": @(ZSFBCurrentBuild())},
        @[@"updatedAt"], nil, ^(BOOL ok, NSString *message) {
        if (ok) {
            gFBLastSettingsSnapshot = snap;
            [NSUserDefaults.standardUserDefaults
                setDouble:NSDate.date.timeIntervalSince1970
                forKey:@"ZSFBSettingsSyncedAt"];
        }
        if (done) done(ok, message);
    });
}
void ZSFBSyncSettings(ZSFBCompletion done) {
    NSString *uid = ZSFBUserID();
    if (!ZSFBEnabled() || !uid) { if (done) done(NO, nil); return; }
    NSString *path = [NSString stringWithFormat:@"users/%@/private/settings", uid];
    ZSFBGetDocument(path, YES,
        ^(NSDictionary *fields, BOOL exists, NSString *message) {
        if (message) { if (done) done(NO, message); return; }
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        double localAt = [d doubleForKey:@"ZSFBSettingsSyncedAt"];
        NSDate *remoteAt = fields[@"updatedAt"];
        double remoteEpoch = [remoteAt isKindOfClass:NSDate.class]
            ? remoteAt.timeIntervalSince1970 : 0;
        if (exists && remoteEpoch > localAt + 1) {
            // Last-write-wins pull; only whitelisted keys are applied.
            NSDictionary *values = fields[@"values"];
            gFBApplyingRemoteSettings = YES;
            if ([values isKindOfClass:NSDictionary.class]) {
                for (NSString *k in ZSFBSettingsKeys()) {
                    id v = values[k];
                    if ([v isKindOfClass:NSString.class] ||
                        [v isKindOfClass:NSNumber.class] ||
                        [v isKindOfClass:NSArray.class])
                        [d setObject:v forKey:k];
                }
            }
            gFBApplyingRemoteSettings = NO;
            [d setDouble:remoteEpoch forKey:@"ZSFBSettingsSyncedAt"];
            gFBLastSettingsSnapshot = ZSFBSettingsSnapshot();
            [ZSTheme applyGlobally];
            [NSNotificationCenter.defaultCenter
                postNotificationName:ZSThemeChangedNotification object:nil];
            if (done) done(YES, nil);
        } else {
            ZSFBPushSettings(done);
        }
    });
}
static void ZSFBObserveSettingsChanges(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSNotificationCenter.defaultCenter
            addObserverForName:NSUserDefaultsDidChangeNotification
            object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(NSNotification *note) {
            if (!ZSFBHasSession() || gFBApplyingRemoteSettings) return;
            NSDictionary *snap = ZSFBSettingsSnapshot();
            if ([snap isEqualToDictionary:gFBLastSettingsSnapshot ?: @{}]) return;
            static NSTimer *timer = nil;
            [timer invalidate];
            timer = [NSTimer scheduledTimerWithTimeInterval:3 repeats:NO
                block:^(NSTimer *t) { ZSFBPushSettings(nil); }];
        }];
    });
}
static void ZSFBTouchPresenceIfNeeded(void) {
    if (!ZSFBHasSession()) return;
    // Throttled presence: first touch per launch, then at most every
    // 15 minutes (foreground refresh calls this), so last-seen and
    // device identity stay current and a touch lost to a network
    // failure is retried instead of being suppressed for the launch.
    if (gFBLastPresenceTouch &&
        [gFBLastPresenceTouch timeIntervalSinceNow] > -900)
        return;
    gFBLastPresenceTouch = NSDate.date;
    ZSFBTouchProfile(ZSFBKeychainGet(@"email"), nil);
    ZSFBTouchDevice();
}
void ZSFBOnAuthenticated(NSString *email, NSString *displayName) {
    if (!ZSFBHasSession()) return;
    ZSFBObserveSettingsChanges();
    ZSFBVerifyAdmin(nil);
    // Authenticated identity (email/display name) is written on every
    // auth event; the throttled presence touch keeps last-seen and
    // the device row fresh between auth events.
    ZSFBTouchProfile(email ?: ZSFBKeychainGet(@"email"), displayName);
    ZSFBTouchDevice();
    gFBLastPresenceTouch = NSDate.date;
    ZSFBSyncSettings(nil);
}
NSString *ZSFBSyncStatusSubtitle(void) {
    if (!ZSFBEnabled()) return @"";
    if (!ZSFBHasSession())
        return ZSFBLocalized(@"غير متصلة بعد، اضغط للمحاولة",
                             @"Not connected yet, tap to retry");
    return [ZSFBProvider() isEqualToString:@"google"]
        ? ZSFBLocalized(@"متصلة بحساب Google", @"Connected with Google")
        : ZSFBLocalized(@"متصلة كضيف", @"Connected as guest");
}

// MARK: - Project metadata + versioned backup index
// Metadata only in Firestore; project bytes are inside the Drive backup
// zip named by driveFileId/driveName. No Cloud Storage (Blaze) anywhere.
void ZSFBSyncProjectMetadata(NSArray<NSDictionary *> *projects,
                             ZSFBCompletion done) {
    NSString *uid = ZSFBUserID();
    if (!ZSFBEnabled() || !uid) { if (done) done(NO, nil); return; }
    NSString *collection = [NSString stringWithFormat:@"users/%@/projects", uid];
    // Existing rows first: revision bumps only when content changed, and
    // vanished local projects become tombstones (deleted=true).
    ZSFBListSubcollection(collection, ^(NSArray<NSString *> *paths) {
        __block NSInteger pending = 0;
        __block BOOL allOK = YES;
        __block NSString *firstError = nil;
        NSMutableSet *localIDs = [NSMutableSet set];
        void (^finishOne)(BOOL, NSString *) = ^(BOOL ok, NSString *m) {
            if (!ok) { allOK = NO; if (!firstError) firstError = m; }
            if (--pending == 0 && done) done(allOK, firstError);
        };
        for (NSDictionary *p in projects) {
            NSString *pid = p[@"projectId"];
            if (!pid.length) continue;
            [localIDs addObject:pid];
            pending++;
            NSString *path = [NSString stringWithFormat:@"%@/%@", collection, pid];
            ZSFBGetDocument(path, YES,
                ^(NSDictionary *fields, BOOL exists, NSString *message) {
                BOOL changed = !exists ||
                    ![fields[@"sha256"] isEqualToString:p[@"sha256"]] ||
                    [fields[@"deleted"] boolValue];
                NSMutableDictionary *f = [NSMutableDictionary dictionary];
                f[@"name"] = p[@"name"] ?: @"";
                if (p[@"bundleId"]) f[@"bundleId"] = p[@"bundleId"];
                if (p[@"language"]) f[@"language"] = p[@"language"];
                f[@"sizeBytes"] = p[@"sizeBytes"] ?: @0;
                f[@"fileCount"] = p[@"fileCount"] ?: @0;
                f[@"revision"] = @([fields[@"revision"] integerValue] +
                                   (changed ? 1 : 0));
                if ([f[@"revision"] integerValue] < 1) f[@"revision"] = @1;
                f[@"sha256"] = p[@"sha256"] ?: @"";
                if (p[@"driveFileId"]) f[@"driveFileId"] = p[@"driveFileId"];
                if (p[@"driveName"]) f[@"driveName"] = p[@"driveName"];
                f[@"deleted"] = @NO;
                f[@"updatedByBuild"] = @(ZSFBCurrentBuild());
                ZSFBWriteDocument(path, f, @[@"updatedAt"], nil, finishOne);
            });
        }
        for (NSString *path in paths) {
            NSString *pid = path.lastPathComponent;
            if ([localIDs containsObject:pid]) continue;
            pending++;
            ZSFBGetDocument(path, YES,
                ^(NSDictionary *fields, BOOL exists, NSString *message) {
                if (!exists || [fields[@"deleted"] boolValue]) {
                    finishOne(YES, nil); return;
                }
                NSMutableDictionary *f = [NSMutableDictionary dictionary];
                f[@"name"] = fields[@"name"] ?: @"";
                f[@"sizeBytes"] = fields[@"sizeBytes"] ?: @0;
                f[@"fileCount"] = fields[@"fileCount"] ?: @0;
                f[@"revision"] = @([fields[@"revision"] integerValue] + 1);
                f[@"sha256"] = fields[@"sha256"] ?: @"";
                f[@"deleted"] = @YES;
                f[@"updatedByBuild"] = @(ZSFBCurrentBuild());
                ZSFBWriteDocument(path, f, @[@"updatedAt"], nil, finishOne);
            });
        }
        if (pending == 0 && done) done(YES, nil);
    });
}
void ZSFBRecordBackup(NSDictionary *backup, ZSFBCompletion done) {
    NSString *uid = ZSFBUserID();
    if (!ZSFBEnabled() || !uid) { if (done) done(NO, nil); return; }
    NSString *backupID = backup[@"backupId"] ?: NSUUID.UUID.UUIDString;
    NSMutableDictionary *f = [NSMutableDictionary dictionary];
    f[@"kind"] = backup[@"kind"] ?: @"full";
    if (backup[@"projectId"]) f[@"projectId"] = backup[@"projectId"];
    f[@"driveFileId"] = backup[@"driveFileId"] ?: @"";
    f[@"driveName"] = backup[@"driveName"] ?: @"";
    f[@"sizeBytes"] = backup[@"sizeBytes"] ?: @0;
    f[@"sha256"] = backup[@"sha256"] ?: @"";
    if (backup[@"projectCount"]) f[@"projectCount"] = backup[@"projectCount"];
    f[@"appBuild"] = @(ZSFBCurrentBuild());
    NSString *path = [NSString stringWithFormat:@"users/%@/backups/%@",
                      uid, backupID];
    ZSFBWriteDocument(path, f, @[@"createdAt"], @NO, done);
}
void ZSFBListBackups(ZSFBDataCompletion done) {
    NSString *uid = ZSFBUserID();
    if (!ZSFBEnabled() || !uid) { done(nil, nil); return; }
    // Subcollection query needs the parent path; list + read is quota-fine
    // at backup scale (retention keeps <= 5 indexed versions).
    NSString *collection = [NSString stringWithFormat:@"users/%@/backups", uid];
    ZSFBListSubcollection(collection, ^(NSArray<NSString *> *paths) {
        if (!paths.count) { done(@[], nil); return; }
        NSMutableArray *rows = [NSMutableArray array];
        __block NSInteger pending = paths.count;
        for (NSString *path in paths) {
            ZSFBGetDocument(path, YES,
                ^(NSDictionary *fields, BOOL exists, NSString *message) {
                if (exists && fields) {
                    NSMutableDictionary *row = [fields mutableCopy];
                    row[@"_id"] = path.lastPathComponent;
                    [rows addObject:row];
                }
                if (--pending == 0) {
                    [rows sortUsingComparator:^NSComparisonResult(
                        NSDictionary *a, NSDictionary *b) {
                        NSDate *da = a[@"createdAt"], *db = b[@"createdAt"];
                        if (![da isKindOfClass:NSDate.class]) return NSOrderedDescending;
                        if (![db isKindOfClass:NSDate.class]) return NSOrderedAscending;
                        return [db compare:da];
                    }];
                    done(rows, nil);
                }
            });
        }
    });
}
void ZSFBDeleteBackupRecord(NSString *backupID, ZSFBCompletion done) {
    NSString *uid = ZSFBUserID();
    if (!uid || !backupID.length) { if (done) done(NO, nil); return; }
    ZSFBDeleteDocument([NSString stringWithFormat:@"users/%@/backups/%@",
                        uid, backupID], done);
}

// MARK: - Delete own Firebase data + account
void ZSFBDeleteAccountData(ZSFBCompletion done) {
    NSString *uid = ZSFBUserID();
    if (!ZSFBEnabled() || !uid) { if (done) done(YES, nil); return; }
    NSMutableArray *collections = [NSMutableArray array];
    for (NSString *sub in @[@"private", @"devices", @"projects", @"backups"])
        [collections addObject:[NSString stringWithFormat:@"users/%@/%@", uid, sub]];
    __block NSInteger pending = collections.count + 1; // + own reports
    __block BOOL allOK = YES;
    void (^finishPhase)(void) = ^{
        if (--pending != 0) return;
        ZSFBDeleteDocument([@"users/" stringByAppendingString:uid],
            ^(BOOL ok, NSString *m) {
            ZSFBWithIDToken(^(NSString *token) {
                void (^clear)(void) = ^{
                    ZSFBClearSession();
                    if (done) done(allOK && ok, nil);
                };
                if (!token) { clear(); return; }
                NSString *url = [NSString stringWithFormat:
                    @"https://identitytoolkit.googleapis.com/v1/accounts:delete?key=%@",
                    ZSFBPercentEncode(ZSFBInfoValue(@"ZSFirebaseAPIKey"))];
                ZSFBJSONRequest(@"POST", url, @{@"idToken": token}, nil,
                    ^(NSDictionary *json, NSInteger status, NSString *message) {
                    if (status >= 300) allOK = NO;
                    clear();
                });
            });
        });
    };
    for (NSString *collection in collections) {
        ZSFBListSubcollection(collection, ^(NSArray<NSString *> *paths) {
            if (!paths.count) { finishPhase(); return; }
            __block NSInteger inner = paths.count;
            for (NSString *path in paths)
                ZSFBDeleteDocument(path, ^(BOOL ok, NSString *m) {
                    if (!ok) allOK = NO;
                    if (--inner == 0) finishPhase();
                });
        });
    }
    ZSFBQueryCollection(@"reports", @"uid", @"EQUAL", uid, nil, NO, 100,
        ^(NSArray *rows, NSString *message) {
        if (!rows.count) { finishPhase(); return; }
        __block NSInteger inner = rows.count;
        for (NSDictionary *row in rows)
            ZSFBDeleteDocument([@"reports/" stringByAppendingString:row[@"_id"]],
                ^(BOOL ok, NSString *m) {
                if (!ok) allOK = NO;
                if (--inner == 0) finishPhase();
            });
    });
    // admins/{uid} cannot be deleted from the client (rules); if the owner
    // deletes their account, that doc is removed in the console. See docs.
}

// MARK: - Reports UI
static UITableViewCell *ZSFBRowCell(NSString *symbol, UIColor *color,
                                    NSString *title, NSString *subtitle) {
    UITableViewCell *c = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    c.textLabel.text = title;
    c.detailTextLabel.text = subtitle;
    c.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    c.detailTextLabel.numberOfLines = 0;
    c.imageView.image = [UIImage systemImageNamed:symbol];
    [ZSTheme styleIconView:c.imageView color:color]; // fixed color, 52 tile
    return c;
}
static NSString *ZSFBCategoryTitle(NSString *category) {
    NSDictionary *titles = @{
        @"bug": ZSFBLocalized(@"عطل", @"Bug"),
        @"build": ZSFBLocalized(@"مشكلة بناء", @"Build Problem"),
        @"account": ZSFBLocalized(@"مشكلة حساب", @"Account Problem"),
        @"sync": ZSFBLocalized(@"مشكلة مزامنة", @"Sync Problem"),
        @"other": ZSFBLocalized(@"أخرى", @"Other")};
    return titles[category] ?: category;
}
static NSString *ZSFBStatusTitle(NSString *status) {
    NSDictionary *titles = @{
        @"new": ZSFBLocalized(@"جديد", @"New"),
        @"read": ZSFBLocalized(@"تمت قراءته", @"Read"),
        @"resolved": ZSFBLocalized(@"تم الحل", @"Resolved"),
        @"rejected": ZSFBLocalized(@"مرفوض", @"Rejected")};
    return titles[status] ?: status;
}
static NSString *ZSFBDateText(NSDate *date) {
    if (![date isKindOfClass:NSDate.class]) return @"";
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateStyle = NSDateFormatterMediumStyle;
    f.timeStyle = NSDateFormatterShortStyle;
    return [f stringFromDate:date];
}

@interface ZSFBReportViewController : UITableViewController <UITextViewDelegate>
@property (nonatomic, copy) NSString *category;
@property (nonatomic, strong) UITextField *titleField;
@property (nonatomic, strong) UITextView *bodyView;
@property (nonatomic) BOOL sending;
@end
@implementation ZSFBReportViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZSFBLocalized(@"بلاغ مشكلة", @"Report a Problem");
    self.category = @"bug";
    self.tableView.backgroundColor = [ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:ZSFBLocalized(@"إرسال", @"Send")
        style:UIBarButtonItemStyleDone target:self action:@selector(sendTapped)];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)t { return 3; }
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return s == 0 ? 2 : 1;
}
- (NSString *)tableView:(UITableView *)t titleForHeaderInSection:(NSInteger)s {
    return @[ZSFBLocalized(@"المشكلة", @"Problem"),
             ZSFBLocalized(@"التفاصيل", @"Details"), @""][s];
}
- (CGFloat)tableView:(UITableView *)t heightForRowAtIndexPath:(NSIndexPath *)i {
    return i.section == 1 ? 160 : 64;
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    if (i.section == 0 && i.row == 0) {
        UITableViewCell *c = ZSFBRowCell(@"tag.fill", UIColor.systemOrangeColor,
            ZSFBLocalized(@"التصنيف", @"Category"), ZSFBCategoryTitle(self.category));
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return c;
    }
    if (i.section == 0 && i.row == 1) {
        UITableViewCell *c = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        c.selectionStyle = UITableViewCellSelectionStyleNone;
        if (!self.titleField) {
            self.titleField = [UITextField new];
            self.titleField.placeholder =
                ZSFBLocalized(@"عنوان قصير للمشكلة", @"Short problem title");
            self.titleField.font = [UIFont systemFontOfSize:16];
        }
        self.titleField.frame = CGRectInset(c.contentView.bounds, 16, 8);
        self.titleField.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [c.contentView addSubview:self.titleField];
        return c;
    }
    if (i.section == 1) {
        UITableViewCell *c = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        c.selectionStyle = UITableViewCellSelectionStyleNone;
        if (!self.bodyView) {
            self.bodyView = [UITextView new];
            self.bodyView.font = [UIFont systemFontOfSize:16];
            self.bodyView.backgroundColor = UIColor.clearColor;
        }
        self.bodyView.frame = CGRectInset(c.contentView.bounds, 12, 8);
        self.bodyView.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [c.contentView addSubview:self.bodyView];
        return c;
    }
    UITableViewCell *c = ZSFBRowCell(@"paperplane.fill", UIColor.systemBlueColor,
        self.sending ? ZSFBLocalized(@"جارٍ الإرسال…", @"Sending…")
                     : ZSFBLocalized(@"إرسال البلاغ", @"Send Report"), @"");
    c.textLabel.textAlignment = NSTextAlignmentCenter;
    return c;
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i {
    [t deselectRowAtIndexPath:i animated:YES];
    if (i.section == 0 && i.row == 0) {
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:ZSFBLocalized(@"التصنيف", @"Category")
            message:nil preferredStyle:UIAlertControllerStyleActionSheet];
        for (NSString *cat in @[@"bug", @"build", @"account", @"sync", @"other"]) {
            [a addAction:[UIAlertAction actionWithTitle:ZSFBCategoryTitle(cat)
                style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                    self.category = cat;
                    [self.tableView reloadData];
                }]];
        }
        [a addAction:[UIAlertAction
            actionWithTitle:ZSFBLocalized(@"إلغاء", @"Cancel")
            style:UIAlertActionStyleCancel handler:nil]];
        a.popoverPresentationController.sourceView =
            [t cellForRowAtIndexPath:i];
        [self presentViewController:a animated:YES completion:nil];
    } else if (i.section == 2) {
        [self sendTapped];
    }
}
- (void)alert:(NSString *)title message:(NSString *)message {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:ZSFBLocalized(@"حسناً", @"OK")
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)sendTapped {
    if (self.sending) return;
    NSString *title = [self.titleField.text
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *body = [self.bodyView.text
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!title.length || !body.length) {
        [self alert:ZSFBLocalized(@"أكمل البلاغ", @"Complete the Report")
            message:ZSFBLocalized(@"اكتب عنواناً وتفاصيل للمشكلة.",
                                  @"Write a title and details for the problem.")];
        return;
    }
    if (!ZSFBHasSession()) {
        [self alert:ZSFBLocalized(@"غير متصل", @"Not Connected")
            message:ZSFBLocalized(@"تعذر الاتصال بالخدمة. تحقق من الإنترنت وحاول من جديد.",
                                  @"Could not connect to the service. Check your connection and try again.")];
        return;
    }
    self.sending = YES;
    [self.tableView reloadData];
    NSMutableDictionary *f = [NSMutableDictionary dictionary];
    f[@"uid"] = ZSFBUserID();
    NSString *email = ZSFBKeychainGet(@"email");
    if (email.length) f[@"email"] = email;
    f[@"category"] = self.category;
    f[@"title"] = title.length > 200 ? [title substringToIndex:200] : title;
    f[@"body"] = body.length > 5000 ? [body substringToIndex:5000] : body;
    f[@"appBuild"] = @(ZSFBCurrentBuild());
    f[@"appVersion"] = ZSFBCurrentVersion();
    f[@"iosVersion"] = UIDevice.currentDevice.systemVersion ?: @"";
    f[@"deviceModel"] = ZSFBDeviceModel();
    f[@"status"] = @"new";
    NSString *path = [@"reports/" stringByAppendingString:NSUUID.UUID.UUIDString];
    __weak typeof(self) weak = self;
    ZSFBWriteDocument(path, f, @[@"createdAt"], @NO, ^(BOOL ok, NSString *m) {
        weak.sending = NO;
        [weak.tableView reloadData];
        if (ok) {
            [weak.navigationController popViewControllerAnimated:YES];
        } else {
            [weak alert:ZSFBLocalized(@"فشل إرسال البلاغ", @"Report Failed")
                message:m ?: ZSFBLocalized(@"حاول من جديد.", @"Please try again.")];
        }
    });
}
@end

@interface ZSFBMyReportsViewController : UITableViewController
@property (nonatomic, strong) NSArray<NSDictionary *> *reports;
@property (nonatomic) BOOL loaded;
@end
@implementation ZSFBMyReportsViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZSFBLocalized(@"بلاغاتي", @"My Reports");
    self.tableView.backgroundColor = [ZSTheme backgroundColor];
    [ZSTheme applyToViewController:self];
    __weak typeof(self) weak = self;
    ZSFBQueryCollection(@"reports", @"uid", @"EQUAL", ZSFBUserID() ?: @"",
                        nil, NO, 50,
                        ^(NSArray *rows, NSString *message) {
        weak.reports = [rows sortedArrayUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                NSDate *da = a[@"createdAt"], *db = b[@"createdAt"];
                if (![da isKindOfClass:NSDate.class]) return NSOrderedDescending;
                if (![db isKindOfClass:NSDate.class]) return NSOrderedAscending;
                return [db compare:da];
            }] ?: @[];
        weak.loaded = YES;
        [weak.tableView reloadData];
    });
}
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return self.reports.count ?: 1;
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)i {
    if (!self.reports.count) {
        return ZSFBRowCell(@"tray.fill", UIColor.systemGrayColor,
            self.loaded ? ZSFBLocalized(@"لا توجد بلاغات", @"No Reports")
                        : ZSFBLocalized(@"جارٍ التحميل…", @"Loading…"), @"");
    }
    NSDictionary *r = self.reports[i.row];
    NSString *subtitle = [NSString stringWithFormat:@"%@ · %@",
        ZSFBStatusTitle(r[@"status"] ?: @"new"), ZSFBDateText(r[@"createdAt"])];
    if ([r[@"adminNote"] length])
        subtitle = [subtitle stringByAppendingFormat:@"\n%@", r[@"adminNote"]];
    return ZSFBRowCell(@"exclamationmark.bubble.fill", UIColor.systemOrangeColor,
                       r[@"title"] ?: @"", subtitle);
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)i {
    [t deselectRowAtIndexPath:i animated:YES];
    if (!self.reports.count) return;
    NSDictionary *r = self.reports[i.row];
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:r[@"title"] ?: @""
        message:r[@"body"] ?: @"" preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:ZSFBLocalized(@"حسناً", @"OK")
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
@end

UIViewController *ZSFBReportController(void) {
    return [[ZSFBReportViewController alloc]
        initWithStyle:UITableViewStyleInsetGrouped];
}
UIViewController *ZSFBMyReportsController(void) {
    return [[ZSFBMyReportsViewController alloc]
        initWithStyle:UITableViewStyleInsetGrouped];
}

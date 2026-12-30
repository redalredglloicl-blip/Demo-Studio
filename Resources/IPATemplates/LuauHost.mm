// Demo Studio Luau game host (MIT Luau runtime vendored separately).
// Used both for the in-Studio live preview and inside generated Luau IPAs.
#import <UIKit/UIKit.h>
#import <SceneKit/SceneKit.h>
#import <SceneKit/ModelIO.h>
#import <ModelIO/ModelIO.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <UserNotifications/UserNotifications.h>
#import <CoreMotion/CoreMotion.h>
#import <CoreLocation/CoreLocation.h>
#import <Contacts/Contacts.h>
#import <EventKit/EventKit.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <MapKit/MapKit.h>
// WebKit is loaded dynamically: SDK 16.4 in Studio has no WebKit headers.
#import <LocalAuthentication/LocalAuthentication.h>
#import <CoreImage/CoreImage.h>
#import <Network/Network.h>
#import <CommonCrypto/CommonDigest.h>
#import <simd/simd.h>
#include "lua.h"
#include "lualib.h"
#include "luacode.h"
// Foundation's NS_DURING/NS_HANDLER macros expand to @try/@catch and must
// never leak into Luau/C++ exception code; this file uses neither.
#undef NS_DURING
#undef NS_HANDLER
#undef NS_ENDHANDLER
// lua_pushcfunction is a function-like macro: commas inside a lambda body
// (e.g. in an Objective-C message send) split its arguments and break the
// build. Replace it with a real inline function of the same name/signature.
#undef lua_pushcfunction
#undef lua_pushcclosure
static inline void lua_pushcfunction(lua_State *L, lua_CFunction fn, const char *debugname) {
    lua_pushcclosurek(L, fn, debugname, 0, NULL);
}
[[maybe_unused]] static inline void lua_pushcclosure(lua_State *L, lua_CFunction fn, const char *debugname, int nup) {
    lua_pushcclosurek(L, fn, debugname, nup, NULL);
}
#include <cstring>
#include <cstdlib>

@interface LuauGameViewController : UIViewController <SCNPhysicsContactDelegate, UITextFieldDelegate, CLLocationManagerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate, CBCentralManagerDelegate, AVCaptureMetadataOutputObjectsDelegate, MKMapViewDelegate>
@property (nonatomic, copy) NSString *projectPath;
@property (nonatomic, copy) void (^logHandler)(NSString *line);
@property (nonatomic, readonly) double currentFPS;
// When YES (set before the view loads, e.g. by the Studio live preview),
// viewDidLoad does NOT start the game: no script runs and no sound plays
// until startGame is called. Default NO = generated apps start as before.
@property (nonatomic) BOOL deferStart;
@property (nonatomic) BOOL previewMode;
@property (nonatomic) NSInteger targetFPS;
- (void)reloadGame;
- (void)startGame;
- (void)setPaused:(BOOL)paused;
@end

static __weak LuauGameViewController *gHost = nil;
@interface LGWeakLinkTarget : NSObject
@property (nonatomic, weak) LuauGameViewController *host;
- (void)tick:(CADisplayLink *)link;
@end
// Lua userdata memory is not ARC-managed: store only an unsafe-unretained
// pointer there. The host retains every pushed node in luaNodes (below),
// so the pointer stays valid until reload/dealloc/destroy clears it.
typedef __unsafe_unretained SCNNode *LGNodeRef;
static LGNodeRef LGNodeFromLua(lua_State *L, int idx) {
    return *(LGNodeRef *)luaL_checkudata(L, idx, "DemoNode");
}


// Stable yaw/pitch orientation with world up = +Y and zero roll.
// SCNNode lookAt: can roll/flip when the target passes near the vertical
// axis during drags; composing yaw(Y) * pitch(X) as a quaternion cannot.
static void LGSetYawPitch(SCNNode *node, double yaw, double pitch) {
    if (!node || !isfinite(yaw) || !isfinite(pitch)) return;
    const double maxPitch = 1.45; // ~83 degrees, never crosses vertical
    pitch = fmax(-maxPitch, fmin(maxPitch, pitch));
    simd_quatf qYaw = simd_quaternion((float)yaw, simd_make_float3(0, 1, 0));
    simd_quatf qPitch = simd_quaternion((float)pitch, simd_make_float3(1, 0, 0));
    node.simdOrientation = simd_mul(qYaw, qPitch); // roll (Z) is identically 0
}
static void LGLookAtWorldUp(SCNNode *node, SCNVector3 target) {
    if (!node) return;
    SCNVector3 p = node.presentationNode.worldPosition;
    double dx = target.x - p.x, dy = target.y - p.y, dz = target.z - p.z;
    double len = sqrt(dx*dx + dy*dy + dz*dz);
    if (!isfinite(len) || len < 1e-6) return;
    double yaw = atan2(-dx, -dz);              // camera forward is -Z
    double pitch = asin(fmax(-1.0, fmin(1.0, dy / len)));
    LGSetYawPitch(node, yaw, pitch);
}

static UIColor *LGColor(lua_State *L, int idx) {
    if (lua_isstring(L, idx)) {
        NSString *hex = [NSString stringWithUTF8String:lua_tostring(L, idx)];
        if ([hex hasPrefix:@"#"]) hex = [hex substringFromIndex:1];
        unsigned v = 0; [[NSScanner scannerWithString:hex] scanHexInt:&v];
        return [UIColor colorWithRed:((v >> 16) & 255) / 255.0 green:((v >> 8) & 255) / 255.0 blue:(v & 255) / 255.0 alpha:1];
    }
    if (lua_istable(L, idx)) {
        lua_getfield(L, idx, "r"); double r = lua_tonumber(L, -1); lua_pop(L, 1);
        lua_getfield(L, idx, "g"); double g = lua_tonumber(L, -1); lua_pop(L, 1);
        lua_getfield(L, idx, "b"); double b = lua_tonumber(L, -1); lua_pop(L, 1);
        return [UIColor colorWithRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:1];
    }
    return UIColor.whiteColor;
}
static SCNMaterial *LGMaterial(UIColor *color) {
    SCNMaterial *m = [SCNMaterial material];
    m.lightingModelName = SCNLightingModelPhysicallyBased;
    m.diffuse.contents = color; m.roughness.contents = @0.55; m.metalness.contents = @0.05;
    return m;
}


// ---- JSON <-> Luau conversion (depth-limited, cycle-safe by depth) ----
static id LGObjectFromLua(lua_State *L, int idx, int depth) {
    if (depth > 12) return NSNull.null;
    idx = lua_absindex(L, idx);
    int t = lua_type(L, idx);
    if (t == LUA_TBOOLEAN) return @(lua_toboolean(L, idx));
    if (t == LUA_TNUMBER) return @(lua_tonumber(L, idx));
    if (t == LUA_TSTRING) return [NSString stringWithUTF8String:lua_tostring(L, idx) ?: ""];
    if (t == LUA_TTABLE) {
        int len = (int)lua_objlen(L, idx);
        BOOL isArray = len > 0;
        if (isArray) { // verify sequential
            lua_pushnil(L);
            while (lua_next(L, idx)) { if (!lua_isnumber(L, -2)) isArray = NO; lua_pop(L, 1); }
        }
        if (isArray) {
            NSMutableArray *a = [NSMutableArray array];
            for (int i = 1; i <= len; i++) { lua_rawgeti(L, idx, i); [a addObject:LGObjectFromLua(L, -1, depth + 1)]; lua_pop(L, 1); }
            return a;
        }
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        lua_pushnil(L);
        while (lua_next(L, idx)) {
            NSString *k = lua_type(L, -2) == LUA_TSTRING
                ? [NSString stringWithUTF8String:lua_tostring(L, -2) ?: ""]
                : [NSString stringWithFormat:@"%g", lua_tonumber(L, -2)];
            d[k] = LGObjectFromLua(L, -1, depth + 1);
            lua_pop(L, 1);
        }
        return d;
    }
    return NSNull.null;
}
static void LGPushObject(lua_State *L, id obj, int depth) {
    if (depth > 12 || !obj || obj == NSNull.null) { lua_pushnil(L); return; }
    if ([obj isKindOfClass:NSString.class]) { lua_pushstring(L, [obj UTF8String]); return; }
    if ([obj isKindOfClass:NSNumber.class]) {
        if (strcmp([obj objCType], @encode(BOOL)) == 0) lua_pushboolean(L, [obj boolValue]);
        else lua_pushnumber(L, [obj doubleValue]);
        return;
    }
    if ([obj isKindOfClass:NSArray.class]) {
        lua_newtable(L);
        int i = 1;
        for (id v in obj) { LGPushObject(L, v, depth + 1); lua_rawseti(L, -2, i++); }
        return;
    }
    if ([obj isKindOfClass:NSDictionary.class]) {
        lua_newtable(L);
        for (NSString *k in obj) { LGPushObject(L, obj[k], depth + 1); lua_setfield(L, -2, [k UTF8String]); }
        return;
    }
    lua_pushnil(L);
}
static NSString *LGDocumentsDir(void) {
    NSString *dir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                     stringByAppendingPathComponent:@"LuauGame"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}
// Resolve a user relative path inside a base dir; rejects escaping via ..
static NSString *LGSafePath(NSString *base, NSString *rel) {
    if (!rel.length || [rel hasPrefix:@"/"]) return nil;
    NSString *full = [[base stringByAppendingPathComponent:rel] stringByStandardizingPath];
    NSString *root = [base stringByStandardizingPath];
    return [full hasPrefix:root] ? full : nil;
}

// ---- 3D model assets: resolve relative texture/material files ----
// Model files (OBJ/MTL, DAE, USDZ...) reference textures by relative name;
// those files live next to the model or elsewhere in the project. Search,
// in order: the referenced relative path under the model folder, then under
// the project root, then the bare file name in model folder / project root /
// their textures/ subfolders (case-insensitive fallback for the bare name).
static BOOL LGPathIsInside(NSString *path, NSString *root) {
    if (!path.length || !root.length) return NO;
    NSString *full = [path stringByStandardizingPath];
    NSString *base = [root stringByStandardizingPath];
    return [full isEqual:base] || [full hasPrefix:[base stringByAppendingString:@"/"]];
}
static NSString *LGResolveModelAsset(NSString *name, NSString *modelDir, NSString *projectDir) {
    if (!name.length) return nil;
    NSString *rel = [name stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    rel = [rel stringByRemovingPercentEncoding] ?: rel;
    if ([rel hasPrefix:@"file://"]) {
        NSURL *u = [NSURL URLWithString:rel];
        if (u.path.length) rel = u.path;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if ([rel hasPrefix:@"/"]) {
        // Absolute references are only honoured inside the project/model dir.
        if (LGPathIsInside(rel, projectDir) || LGPathIsInside(rel, modelDir)) [candidates addObject:rel];
    } else {
        if (modelDir.length) [candidates addObject:[modelDir stringByAppendingPathComponent:rel]];
        if (projectDir.length) [candidates addObject:[projectDir stringByAppendingPathComponent:rel]];
    }
    NSString *base = rel.lastPathComponent;
    if (base.length) {
        for (NSString *dir in @[modelDir ?: @"", projectDir ?: @""]) {
            if (!dir.length) continue;
            [candidates addObject:[dir stringByAppendingPathComponent:base]];
            [candidates addObject:[[dir stringByAppendingPathComponent:@"textures"] stringByAppendingPathComponent:base]];
            [candidates addObject:[[dir stringByAppendingPathComponent:@"Textures"] stringByAppendingPathComponent:base]];
        }
    }
    for (NSString *candidate in candidates) {
        NSString *full = [candidate stringByStandardizingPath];
        BOOL isDir = NO;
        if ((LGPathIsInside(full, projectDir) || LGPathIsInside(full, modelDir)) &&
            [fm fileExistsAtPath:full isDirectory:&isDir] && !isDir) return full;
    }
    // Case-insensitive bare-name match in the model folder / project root.
    if (base.length) {
        for (NSString *dir in @[modelDir ?: @"", projectDir ?: @""]) {
            if (!dir.length) continue;
            for (NSString *entry in [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[]) {
                if ([entry caseInsensitiveCompare:base] == NSOrderedSame) {
                    NSString *full = [dir stringByAppendingPathComponent:entry];
                    BOOL isDir = NO;
                    if ([fm fileExistsAtPath:full isDirectory:&isDir] && !isDir) return full;
                }
            }
        }
    }
    return nil;
}
// MDLAssetResolver used by the ModelIO fallback: ModelIO has no
// MDLPathTextureResolver class; MDLPathAssetResolver only prepends one
// folder, so this resolver searches the model folder AND the project.
@interface LGModelAssetResolver : NSObject <MDLAssetResolver>
@property (nonatomic, copy) NSString *modelDirectory;
@property (nonatomic, copy) NSString *projectDirectory;
@end
@implementation LGModelAssetResolver
- (BOOL)canResolveAssetNamed:(NSString *)name {
    return LGResolveModelAsset(name, self.modelDirectory, self.projectDirectory) != nil;
}
- (NSURL *)resolveAssetNamed:(NSString *)name {
    NSString *path = LGResolveModelAsset(name, self.modelDirectory, self.projectDirectory);
    if (path) return [NSURL fileURLWithPath:path];
    // Protocol return is nonnull: hand back the would-be path so ModelIO
    // fails that one texture instead of the whole asset.
    NSString *fallback = self.modelDirectory.length
        ? [self.modelDirectory stringByAppendingPathComponent:name.lastPathComponent ?: @""]
        : (name ?: @"");
    return [NSURL fileURLWithPath:fallback];
}
@end
// After import: force physically-based lighting and turn any material
// contents still pointing at a relative file (string/URL) into the actual
// image resolved from the model folder / project.
static void LGFixModelMaterials(SCNNode *node, NSString *modelDir, NSString *projectDir) {
    if (!node) return;
    for (SCNMaterial *material in node.geometry.materials ?: @[]) {
        material.lightingModelName = SCNLightingModelPhysicallyBased;
        NSArray<SCNMaterialProperty *> *props = @[
            material.diffuse, material.normal, material.roughness, material.metalness,
            material.emission, material.ambientOcclusion, material.selfIllumination,
            material.specular, material.transparent, material.multiply,
            material.displacement, material.clearCoat, material.clearCoatNormal];
        for (SCNMaterialProperty *prop in props) {
            id contents = prop.contents;
            NSString *ref = nil;
            if ([contents isKindOfClass:NSString.class]) ref = contents;
            else if ([contents isKindOfClass:NSURL.class]) ref = [(NSURL *)contents path] ?: [(NSURL *)contents absoluteString];
            if (!ref.length) continue;
            NSString *path = LGResolveModelAsset(ref, modelDir, projectDir);
            UIImage *img = path ? [UIImage imageWithContentsOfFile:path] : nil;
            if (img) {
                prop.contents = img;
                prop.wrapS = SCNWrapModeRepeat;
                prop.wrapT = SCNWrapModeRepeat;
            }
        }
    }
    for (SCNNode *child in node.childNodes) LGFixModelMaterials(child, modelDir, projectDir);
}

@interface LuauGameViewController ()
- (void)frame:(CADisplayLink *)link;
@property (nonatomic, strong) SCNView *sceneView;
@property (nonatomic, strong) SCNScene *scene;
@property (nonatomic, strong) SCNNode *cameraNode;
@property (nonatomic, strong) UILabel *hudLabel;
@property (nonatomic, strong) UIView *joystickBase;
@property (nonatomic, strong) UIView *joystickKnob;
@property (nonatomic) CGPoint joystickValue;
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic) CFTimeInterval lastTime;
@property (nonatomic) double fps;
@property (nonatomic) BOOL pausedGame;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *buttonRefs;
@property (nonatomic, strong) NSMutableSet<SCNNode *> *luaNodes;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *moduleRefs;
@property (nonatomic, strong) NSMutableSet<NSString *> *loadingModules;
@property (nonatomic, strong) LGWeakLinkTarget *linkTarget;
@property (nonatomic, strong) SCNNode *sunNode;
@property (nonatomic, strong) SCNNode *ambientNode;
@property (nonatomic, strong) SCNNode *followNode;
@property (nonatomic) double followDistance;
@property (nonatomic) double followHeight;
@property (nonatomic, strong) NSMutableDictionary<NSString *, AVAudioPlayer *> *players;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSTimer *> *timers;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *timerRefs;
@property (nonatomic) int nextTimerID;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UILabel *> *uiLabels;
@property (nonatomic, strong) NSMutableArray<UIView *> *uiViews;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *listRefs;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIView *> *uiElements;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *uiRefs;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *tweens;
@property (nonatomic) int generation;
@property (nonatomic) double shakeIntensity;
@property (nonatomic) CFTimeInterval shakeUntil;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *deviceRefs;
@property (nonatomic, strong) CMMotionManager *motionManager;
@property (nonatomic, strong) CLLocationManager *locationManager;
@property (nonatomic, strong) CLLocation *lastLocation;
@property (nonatomic) double lastHeading;
@property (nonatomic, strong) CBCentralManager *bluetoothManager;
@property (nonatomic, strong) AVAudioRecorder *audioRecorder;
@property (nonatomic, strong) AVSpeechSynthesizer *speechSynth;
@property (nonatomic, strong) AVCaptureSession *qrSession;
@property (nonatomic, strong) UIView *qrOverlay;
@property (nonatomic, copy) NSString *networkStatus;
@property (nonatomic, strong) nw_path_monitor_t networkMonitor;
@property (nonatomic) BOOL gameStarted;
@property (nonatomic) BOOL startRequested;
@property (nonatomic) double timeScale;
@property (nonatomic) double elapsed;
@property (nonatomic) long long frameCount;
@property (nonatomic) BOOL physicsPausedFlag;
@property (nonatomic) double physicsSpeedBeforePause;
@property (nonatomic, strong) NSMutableSet<SCNNode *> *retiredNodes;
@property (nonatomic, strong) AVAudioEngine *toneEngine;
@property (nonatomic, strong) AVAudioPlayerNode *tonePlayer;
@property (nonatomic) double joystickSize; @property (nonatomic) double joystickDeadzone;
@property (nonatomic) double joystickSensitivity; @property (nonatomic) BOOL joystickCustomPosition;
@property (nonatomic, strong) UIColor *buttonColor; @property (nonatomic) double buttonAlpha;
@property (nonatomic) double buttonRadius; @property (nonatomic) CGSize buttonSize;
@property (nonatomic) BOOL buttonCustomPosition; @property (nonatomic) CGPoint buttonPosition;
@property (nonatomic, strong) UIImage *buttonImage; @property (nonatomic, strong) UIColor *buttonTextColor;
@property (nonatomic) double buttonFontSize;
@property (nonatomic) NSInteger qualityLevel; @property (nonatomic) BOOL adaptiveQuality;
@property (nonatomic) double particleScale; @property (nonatomic) double followSmoothing;
@property (nonatomic) double perfAccumulator; @property (nonatomic) CGSize lastLayoutSize;
@property (nonatomic, strong) NSMutableDictionary<NSString *, SCNNode *> *nodeCache;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id> *preloadCache;
@property (nonatomic) BOOL mutedAll;
@end

@implementation LuauGameViewController {
    lua_State *_L;
    int _updateRef, _touchRef, _collisionRef, _collisionEndRef, _tapRef, _longPressRef, _pinchRef, _touchBeginRef, _touchMoveRef, _touchEndRef;
}
- (double)currentFPS { return _fps; }
- (void)log:(NSString *)line {
    if (self.logHandler) self.logHandler(line);
    NSLog(@"[Luau] %@", line);
}
- (void)viewDidLoad {
    [super viewDidLoad];
    gHost = self;
    self.view.backgroundColor = UIColor.blackColor;
    _sceneView = [[SCNView alloc] initWithFrame:self.view.bounds];
    _sceneView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _sceneView.antialiasingMode = SCNAntialiasingModeMultisampling4X;
    _sceneView.preferredFramesPerSecond = 60;
    [self.view addSubview:_sceneView];
    _hudLabel = [UILabel new];
    _hudLabel.textColor = UIColor.whiteColor;
    _hudLabel.font = [UIFont boldSystemFontOfSize:20];
    _hudLabel.shadowColor = UIColor.blackColor; _hudLabel.shadowOffset = CGSizeMake(1, 1);
    _hudLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_hudLabel];
    [NSLayoutConstraint activateConstraints:@[
        [_hudLabel.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:10],
        [_hudLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:14]]];
    // Joystick (bottom-left)
    _joystickBase = [[UIView alloc] initWithFrame:CGRectMake(24, 0, 120, 120)];
    _joystickBase.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.16];
    _joystickBase.layer.cornerRadius = 60;
    _joystickKnob = [[UIView alloc] initWithFrame:CGRectMake(35, 35, 50, 50)];
    _joystickKnob.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.55];
    _joystickKnob.layer.cornerRadius = 25;
    [_joystickBase addSubview:_joystickKnob];
    [self.view addSubview:_joystickBase];
    UIPanGestureRecognizer *joy = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(joystickPan:)];
    [_joystickBase addGestureRecognizer:joy];
    UIPanGestureRecognizer *look = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(lookPan:)];
    [_sceneView addGestureRecognizer:look];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapGesture:)];
    [_sceneView addGestureRecognizer:tap];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longPressGesture:)];
    [_sceneView addGestureRecognizer:lp];
    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(pinchGesture:)];
    [_sceneView addGestureRecognizer:pinch];
    UIDevice.currentDevice.batteryMonitoringEnabled = YES;
    _networkStatus = @"unknown";
    nw_path_monitor_t monitor = nw_path_monitor_create();
    _networkMonitor = monitor;
    __weak LuauGameViewController *weakSelf = self;
    nw_path_monitor_set_update_handler(monitor, ^(nw_path_t path) {
        NSString *st = nw_path_get_status(path) == nw_path_status_satisfied ? @"online" : @"offline";
        dispatch_async(dispatch_get_main_queue(), ^{
            LuauGameViewController *strong = weakSelf; if (!strong) return;
            strong.networkStatus = st;
            [strong callDeviceRef:@"network" push:^(lua_State *L){ lua_pushstring(L, [st UTF8String]); } count:1];
        });
    });
    nw_path_monitor_set_queue(monitor, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    nw_path_monitor_start(monitor);
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(keyboardShown:) name:UIKeyboardWillShowNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(keyboardHidden:) name:UIKeyboardWillHideNotification object:nil];
    [UIDevice.currentDevice beginGeneratingDeviceOrientationNotifications];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(orientationChanged:) name:UIDeviceOrientationDidChangeNotification object:nil];
    _timeScale = 1; _physicsSpeedBeforePause = 1; _joystickSize = 120; _joystickDeadzone = 0.08; _joystickSensitivity = 1; _buttonAlpha = 0.85; _buttonRadius = 14; _buttonSize = CGSizeZero; _buttonFontSize = 17; _qualityLevel = 2; _adaptiveQuality = YES; _particleScale = 1; _followSmoothing = 0.12; _nodeCache = [NSMutableDictionary dictionary]; _preloadCache = [NSMutableDictionary dictionary];
    // Deferred start (Studio preview): build the empty stage only; the
    // script (and any sound it plays) runs when startGame is called.
    if (!_deferStart || _startRequested) [self reloadGame];
    _linkTarget = [LGWeakLinkTarget new]; _linkTarget.host = self;
    _displayLink = [CADisplayLink displayLinkWithTarget:_linkTarget selector:@selector(tick:)];
    [_displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    if (_targetFPS > 0) self.targetFPS = _targetFPS;
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    if (CGSizeEqualToSize(b.size, _lastLayoutSize)) return; // no per-frame layout work
    _lastLayoutSize = b.size;
    if (!_joystickCustomPosition)
        _joystickBase.frame = CGRectMake(24, b.size.height - _joystickSize - 30, _joystickSize, _joystickSize);
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_displayLink invalidate];
    if (_L) { lua_close(_L); _L = nullptr; }
    [_luaNodes removeAllObjects]; [_nodeCache removeAllObjects];
    if (gHost == self) gHost = nil;
}
- (void)setPaused:(BOOL)paused { _pausedGame = paused; _displayLink.paused = paused; }
- (void)startGame {
    if (_gameStarted) return; // reloads exactly once
    if (!self.isViewLoaded) { _startRequested = YES; return; }
    _gameStarted = YES;
    // Warm asset caches off the main thread while the script starts.
    NSString *proj = self.projectPath;
    NSMutableDictionary *cache = _preloadCache;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSDirectoryEnumerator *en = [fm enumeratorAtPath:proj];
        NSString *rel; NSInteger warmed = 0;
        while ((rel = [en nextObject]) && warmed < 80) {
            NSString *ext = rel.pathExtension.lowercaseString;
            NSString *full = [proj stringByAppendingPathComponent:rel];
            if ([@[@"png",@"jpg",@"jpeg"] containsObject:ext]) {
                UIImage *img = [UIImage imageWithContentsOfFile:full];
                if (img) { @synchronized(cache) { cache[rel] = img; } warmed++; }
            } else if ([@[@"mp3",@"wav",@"m4a",@"caf"] containsObject:ext]) {
                AVAudioPlayer *p = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:full] error:nil];
                if (p) { [p prepareToPlay]; @synchronized(cache) { cache[rel] = p; } warmed++; }
            }
        }
    });
    [self reloadGame];
}
- (void)joystickPan:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:_joystickBase];
    CGFloat max = MAX(10, _joystickSize / 2 - 18);
    CGFloat len = hypot(t.x, t.y);
    if (len > max) { t.x *= max / len; t.y *= max / len; len = max; }
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) t = CGPointZero;
    CGFloat c = _joystickSize / 2;
    _joystickKnob.center = CGPointMake(c + t.x, c + t.y);
    double vx = t.x / max * _joystickSensitivity, vy = t.y / max * _joystickSensitivity;
    if (hypot(vx, vy) < _joystickDeadzone) { vx = 0; vy = 0; }
    _joystickValue = CGPointMake(MAX(-1, MIN(1, vx)), MAX(-1, MIN(1, vy)));
}
- (void)lookPan:(UIPanGestureRecognizer *)g {
    if (!_L || _touchRef == LUA_NOREF) return;
    CGPoint t = [g translationInView:_sceneView];
    [g setTranslation:CGPointZero inView:_sceneView];
    lua_rawgeti(_L, LUA_REGISTRYINDEX, _touchRef);
    lua_pushnumber(_L, t.x); lua_pushnumber(_L, t.y);
    if (lua_pcall(_L, 2, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(_L, -1) ?: "error"]]; lua_pop(_L, 1); }
}

- (void)callRef:(int)ref args:(NSArray<NSNumber *> *)args {
    if (!_L || ref == LUA_NOREF) return;
    lua_rawgeti(_L, LUA_REGISTRYINDEX, ref);
    for (NSNumber *a in args) lua_pushnumber(_L, a.doubleValue);
    if (lua_pcall(_L, (int)args.count, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(_L, -1) ?: "error"]]; lua_pop(_L, 1); }
}

- (void)callBoolRef:(int)ref value:(BOOL)value {
    if (!_L || ref == LUA_NOREF) return;
    lua_rawgeti(_L, LUA_REGISTRYINDEX, ref);
    lua_pushboolean(_L, value);
    if (lua_pcall(_L, 1, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(_L, -1) ?: "error"]]; lua_pop(_L, 1); }
}
- (void)setDeviceRef:(NSString *)key lua:(lua_State *)L index:(int)idx {
    if (!_deviceRefs) _deviceRefs = [NSMutableDictionary dictionary];
    lua_pushvalue(L, idx); _deviceRefs[key] = @(lua_ref(L, -1)); lua_pop(L, 1);
}
- (void)callDeviceRef:(NSString *)key push:(void (^)(lua_State *L))pushBlock count:(int)count {
    NSNumber *ref = _deviceRefs[key];
    if (!_L || !ref) return;
    lua_rawgeti(_L, LUA_REGISTRYINDEX, ref.intValue);
    if (pushBlock) pushBlock(_L);
    if (lua_pcall(_L, count, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(_L, -1) ?: "error"]]; lua_pop(_L, 1); }
}
- (void)keyboardShown:(NSNotification *)n {
    double h = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue].size.height;
    [self callDeviceRef:@"keyboardShow" push:^(lua_State *L){ lua_pushnumber(L, h); } count:1];
}
- (void)keyboardHidden:(NSNotification *)n { [self callDeviceRef:@"keyboardHide" push:nil count:0]; }
- (void)orientationChanged:(NSNotification *)n {
    NSString *o = UIDeviceOrientationIsLandscape(UIDevice.currentDevice.orientation) ? @"landscape" : @"portrait";
    [self callDeviceRef:@"orientation" push:^(lua_State *L){ lua_pushstring(L, [o UTF8String]); } count:1];
}
- (void)tapGesture:(UITapGestureRecognizer *)g { CGPoint p = [g locationInView:_sceneView]; [self callRef:_tapRef args:@[@(p.x), @(p.y)]]; }
- (void)longPressGesture:(UILongPressGestureRecognizer *)g { if (g.state == UIGestureRecognizerStateBegan) { CGPoint p = [g locationInView:_sceneView]; [self callRef:_longPressRef args:@[@(p.x), @(p.y)]]; } }
- (void)pinchGesture:(UIPinchGestureRecognizer *)g { [self callRef:_pinchRef args:@[@(g.scale), @(g.velocity)]]; }
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { CGPoint p = [touches.anyObject locationInView:self.view]; [self callRef:_touchBeginRef args:@[@(p.x), @(p.y)]]; }
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { CGPoint p = [touches.anyObject locationInView:self.view]; [self callRef:_touchMoveRef args:@[@(p.x), @(p.y)]]; }
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { CGPoint p = [touches.anyObject locationInView:self.view]; [self callRef:_touchEndRef args:@[@(p.x), @(p.y)]]; }
- (void)frame:(CADisplayLink *)link {
    CFTimeInterval now = link.timestamp;
    double rawDt = _lastTime ? now - _lastTime : 1.0 / 60;
    _lastTime = now;
    double dt = rawDt > 0.25 ? 1.0 / 60 : MIN(MAX(rawDt, 0), 1.0 / 20); // cap: no spiral after hitches
    _perfAccumulator += rawDt;
    if (_adaptiveQuality && _perfAccumulator >= 1.0) {
        _perfAccumulator = 0;
        NSProcessInfoThermalState thermal = NSProcessInfo.processInfo.thermalState;
        if ((thermal >= NSProcessInfoThermalStateSerious || _fps < 42) && _qualityLevel > 0)
            [self applyQuality:_qualityLevel - 1];
        else if (thermal == NSProcessInfoThermalStateNominal && _fps > 57 && _qualityLevel < 2)
            [self applyQuality:_qualityLevel + 1];
    }
    if (dt > 0) _fps = _fps * 0.92 + (1.0 / dt) * 0.08;
    double scaledDt = dt * (_timeScale > 0 ? _timeScale : 1);
    if (_L && !_pausedGame) { _elapsed += scaledDt; _frameCount++; }
    if (_followNode && _cameraNode) {
        SCNVector3 t = _followNode.presentationNode.position;
        SCNVector3 want = SCNVector3Make(t.x, t.y + _followHeight, t.z + _followDistance);
        SCNVector3 cur = _cameraNode.position;
        double sm = MAX(0.01, MIN(1, _followSmoothing)); _cameraNode.position = SCNVector3Make(cur.x + (want.x - cur.x) * sm, cur.y + (want.y - cur.y) * sm, cur.z + (want.z - cur.z) * sm);
        LGLookAtWorldUp(_cameraNode, SCNVector3Make(t.x, t.y + 1, t.z));
    }
    if (_shakeIntensity > 0 && now < _shakeUntil && _cameraNode) {
        double k = _shakeIntensity * 0.06;
        _cameraNode.position = SCNVector3Make(_cameraNode.position.x + (arc4random_uniform(1000) / 1000.0 - 0.5) * k,
                                              _cameraNode.position.y + (arc4random_uniform(1000) / 1000.0 - 0.5) * k,
                                              _cameraNode.position.z);
    }
    if (_L && !_pausedGame && _tweens.count) {
        for (NSInteger twi = (NSInteger)_tweens.count - 1; twi >= 0; twi--) { NSMutableDictionary *tw = _tweens[twi];
            double start = [tw[@"start"] doubleValue], dur = MAX([tw[@"dur"] doubleValue], 0.001);
            double t = MIN(1.0, (now - start) / dur);
            double e = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2; // easeInOut
            [self callRef:[tw[@"ref"] intValue] args:@[@(e)]];
            if (t >= 1.0) {
                [_tweens removeObject:tw];
                if (tw[@"done"]) [self callRef:[tw[@"done"] intValue] args:@[]];
            }
        }
    }
    if (!_L || _updateRef == LUA_NOREF || _pausedGame) return;
    lua_rawgeti(_L, LUA_REGISTRYINDEX, _updateRef);
    lua_pushnumber(_L, MIN(scaledDt, 1.0 / 20));
    if (lua_pcall(_L, 1, 0, 0) != 0) {
        [self log:[NSString stringWithUTF8String:lua_tostring(_L, -1) ?: "error"]];
        lua_pop(_L, 1); _updateRef = LUA_NOREF;
    }
}
- (SCNNode *)addNode:(SCNGeometry *)geometry color:(UIColor *)color x:(double)x y:(double)y z:(double)z {
    geometry.materials = @[LGMaterial(color)];
    SCNNode *node = [SCNNode nodeWithGeometry:geometry];
    node.position = SCNVector3Make(x, y, z);
    node.castsShadow = YES;
    [_scene.rootNode addChildNode:node];
    return node;
}
- (void)pushNode:(lua_State *)L node:(SCNNode *)node {
    if (!_luaNodes) _luaNodes = [NSMutableSet set];
    [_luaNodes addObject:node];
    LGNodeRef *ud = (LGNodeRef *)lua_newuserdata(L, sizeof(LGNodeRef));
    *ud = node;
    luaL_getmetatable(L, "DemoNode"); lua_setmetatable(L, -2);
}
- (BOOL)runScriptAtPath:(NSString *)path chunkName:(NSString *)name {
    NSString *source = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!source) { [self log:[NSString stringWithFormat:@"ملف غير موجود: %@", name]]; return NO; }
    size_t size = 0;
    char *bytecode = luau_compile(source.UTF8String, strlen(source.UTF8String), nullptr, &size);
    int status = luau_load(_L, name.UTF8String, bytecode, size, 0);
    free(bytecode);
    if (status != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(_L, -1) ?: "compile error"]]; lua_pop(_L, 1); return NO; }
    if (lua_pcall(_L, 0, 1, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(_L, -1) ?: "runtime error"]]; lua_pop(_L, 1); return NO; }
    return YES;
}
- (void)setTargetFPS:(NSInteger)fps {
    _targetFPS = fps;
    if (fps > 0) {
        _sceneView.preferredFramesPerSecond = fps;
        if (@available(iOS 15.0, *))
            _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(MIN(fps, 30), fps, fps);
        else _displayLink.preferredFramesPerSecond = fps;
    }
}
- (void)applyQuality:(NSInteger)level {
    _qualityLevel = MAX(0, MIN(2, level));
    _sceneView.antialiasingMode = _qualityLevel == 2 ? SCNAntialiasingModeMultisampling4X
        : _qualityLevel == 1 ? SCNAntialiasingModeMultisampling2X : SCNAntialiasingModeNone;
    _sceneView.preferredFramesPerSecond = _targetFPS > 0 ? _targetFPS : (_qualityLevel == 0 ? 30 : 60);
    _particleScale = _qualityLevel == 2 ? 1 : _qualityLevel == 1 ? 0.6 : 0.3;
    if (_sunNode.light) {
        _sunNode.light.castsShadow = _qualityLevel > 0;
        _sunNode.light.shadowMapSize = _qualityLevel == 2 ? CGSizeMake(2048, 2048) : CGSizeMake(1024, 1024);
        _sunNode.light.shadowRadius = _qualityLevel == 2 ? 4 : 2;
    }
    CGFloat scale = _qualityLevel == 2 ? UIScreen.mainScreen.nativeScale
        : _qualityLevel == 1 ? MIN(UIScreen.mainScreen.nativeScale, 2.0) : 1.5;
    _sceneView.contentScaleFactor = scale;
}
- (void)reloadGame {
    _gameStarted = YES; _startRequested = NO;
    // Keep the previous scene on screen until the new script succeeds:
    // a failed restart must never leave an empty blue screen.
    SCNScene *oldScene = _scene; SCNNode *oldCamera = _cameraNode;
    SCNNode *oldSun = _sunNode; SCNNode *oldAmbient = _ambientNode;
    NSString *oldHud = _hudLabel.text;
    BOOL wasPaused = _displayLink.paused; _displayLink.paused = YES;
    _timeScale = 1; _elapsed = 0; _frameCount = 0;
    _physicsPausedFlag = NO; _physicsSpeedBeforePause = 1;
    [_tonePlayer stop]; [_toneEngine stop];
    if (_L) { lua_close(_L); _L = nullptr; }
    [_luaNodes removeAllObjects];
    [_retiredNodes removeAllObjects];
    _updateRef = LUA_NOREF; _touchRef = LUA_NOREF; _collisionRef = LUA_NOREF; _collisionEndRef = LUA_NOREF;
    _tapRef = LUA_NOREF; _longPressRef = LUA_NOREF; _pinchRef = LUA_NOREF;
    _touchBeginRef = LUA_NOREF; _touchMoveRef = LUA_NOREF; _touchEndRef = LUA_NOREF;
    _generation++; _tweens = [NSMutableArray array]; _shakeIntensity = 0;
    _deviceRefs = [NSMutableDictionary dictionary];
    [_motionManager stopGyroUpdates]; [_motionManager stopAccelerometerUpdates]; [_motionManager stopDeviceMotionUpdates];
    [_locationManager stopUpdatingLocation]; [_locationManager stopUpdatingHeading];
    [_bluetoothManager stopScan];
    [_qrSession stopRunning]; _qrSession = nil; [_qrOverlay removeFromSuperview]; _qrOverlay = nil;
    [_speechSynth stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    _uiElements = [NSMutableDictionary dictionary]; _uiRefs = [NSMutableDictionary dictionary];
    for (NSTimer *t in _timers.allValues) [t invalidate];
    _timers = [NSMutableDictionary dictionary]; _timerRefs = [NSMutableDictionary dictionary]; _nextTimerID = 1;
    for (AVAudioPlayer *pl in _players.allValues) [pl stop];
    _players = [NSMutableDictionary dictionary];
    for (UIView *v in _uiViews) [v removeFromSuperview];
    for (UILabel *v in _uiLabels.allValues) [v removeFromSuperview];
    for (UIView *v in _uiElements.allValues) [v removeFromSuperview];
    _uiViews = [NSMutableArray array]; _uiLabels = [NSMutableDictionary dictionary]; _listRefs = [NSMutableDictionary dictionary];
    _followNode = nil;
    _buttonRefs = [NSMutableDictionary dictionary];
    _moduleRefs = [NSMutableDictionary dictionary];
    _loadingModules = [NSMutableSet set];
    for (UIView *v in [self.view.subviews copy])
        if ([v isKindOfClass:UIButton.class]) [v removeFromSuperview];
    _hudLabel.text = @"";
    _scene = [SCNScene scene];
    _scene.background.contents = [UIColor colorWithRed:0.45 green:0.68 blue:0.92 alpha:1];
    _scene.fogColor = [UIColor colorWithRed:0.62 green:0.76 blue:0.92 alpha:1];
    _scene.fogStartDistance = 40; _scene.fogEndDistance = 160;
    _cameraNode = [SCNNode node];
    _cameraNode.camera = [SCNCamera camera];
    _cameraNode.camera.fieldOfView = 62;
    _cameraNode.camera.zFar = 400;
    _cameraNode.position = SCNVector3Make(0, 6, 14);
    LGLookAtWorldUp(_cameraNode, SCNVector3Make(0, 1, 0));
    [_scene.rootNode addChildNode:_cameraNode];
    SCNNode *sun = [SCNNode node]; _sunNode = sun;
    sun.light = [SCNLight light]; sun.light.type = SCNLightTypeDirectional;
    sun.light.intensity = 1100; sun.light.castsShadow = YES;
    sun.light.shadowMode = SCNShadowModeDeferred; sun.light.shadowRadius = 4;
    sun.eulerAngles = SCNVector3Make(-0.9, 0.6, 0);
    [_scene.rootNode addChildNode:sun];
    SCNNode *ambient = [SCNNode node]; _ambientNode = ambient;
    ambient.light = [SCNLight light]; ambient.light.type = SCNLightTypeAmbient;
    ambient.light.intensity = 420;
    [_scene.rootNode addChildNode:ambient];
    _scene.physicsWorld.contactDelegate = self;
    _scene.physicsWorld.gravity = SCNVector3Make(0, -9.8, 0);
    // Not assigned to the view yet: only after the script runs OK.

    _L = luaL_newstate();
    luaL_openlibs(_L);
    lua_State *L = _L;
    // Node metatable
    luaL_newmetatable(L, "DemoNode");
    lua_newtable(L);
    lua_pushcfunction(L, [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        n.position = SCNVector3Make(lua_tonumber(L, 2), lua_tonumber(L, 3), lua_tonumber(L, 4)); return 0;
    }, "setPosition"); lua_setfield(L, -2, "setPosition");
    lua_pushcfunction(L, [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        SCNVector3 p = n.position;
        n.position = SCNVector3Make(p.x + lua_tonumber(L, 2), p.y + lua_tonumber(L, 3), p.z + lua_tonumber(L, 4)); return 0;
    }, "move"); lua_setfield(L, -2, "move");
    lua_pushcfunction(L, [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        n.eulerAngles = SCNVector3Make(lua_tonumber(L, 2), lua_tonumber(L, 3), lua_tonumber(L, 4)); return 0;
    }, "setRotation"); lua_setfield(L, -2, "setRotation");
    lua_pushcfunction(L, [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        CGFloat s = lua_tonumber(L, 2); n.scale = SCNVector3Make(s, s, s); return 0;
    }, "setScale"); lua_setfield(L, -2, "setScale");
    lua_pushcfunction(L, [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        if (n.geometry) n.geometry.materials = @[LGMaterial(LGColor(L, 2))]; return 0;
    }, "setColor"); lua_setfield(L, -2, "setColor");
    lua_pushcfunction(L, [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        lua_pushnumber(L, n.position.x); lua_pushnumber(L, n.position.y); lua_pushnumber(L, n.position.z); return 3;
    }, "getPosition"); lua_setfield(L, -2, "getPosition");

    lua_pushcfunction(L, [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        n.name = [NSString stringWithUTF8String:luaL_checkstring(L, 2)]; return 0;
    }, "setName"); lua_setfield(L, -2, "setName");
    lua_pushcfunction(L, [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        SCNVector3 e = n.eulerAngles;
        n.eulerAngles = SCNVector3Make(e.x + lua_tonumber(L, 2), e.y + lua_tonumber(L, 3), e.z + lua_tonumber(L, 4)); return 0;
    }, "rotate"); lua_setfield(L, -2, "rotate");
    lua_pushcfunction(L, [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        NSString *kind = [NSString stringWithUTF8String:luaL_optstring(L, 2, "dynamic")];
        SCNPhysicsShape *shape = n.geometry ? [SCNPhysicsShape shapeWithGeometry:n.geometry options:nil] : nil;
        if ([kind isEqual:@"static"]) n.physicsBody = [SCNPhysicsBody staticBody];
        else if ([kind isEqual:@"kinematic"]) n.physicsBody = [SCNPhysicsBody kinematicBody];
        else n.physicsBody = [SCNPhysicsBody dynamicBody];
        if (shape) n.physicsBody.physicsShape = shape;
        n.physicsBody.mass = luaL_optnumber(L, 3, 1);
        n.physicsBody.restitution = luaL_optnumber(L, 4, 0.2);
        n.physicsBody.friction = luaL_optnumber(L, 5, 0.6);
        n.physicsBody.contactTestBitMask = 0xFFFFFFFF;
        return 0;
    }, "setPhysics"); lua_setfield(L, -2, "setPhysics");
    lua_pushcfunction(L, [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        if (n.physicsBody) [n.physicsBody applyForce:SCNVector3Make(lua_tonumber(L, 2), lua_tonumber(L, 3), lua_tonumber(L, 4)) impulse:lua_toboolean(L, 5)];
        return 0;
    }, "applyForce"); lua_setfield(L, -2, "applyForce");
    lua_pushcfunction(L, [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        if (n.physicsBody) n.physicsBody.velocity = SCNVector3Make(lua_tonumber(L, 2), lua_tonumber(L, 3), lua_tonumber(L, 4));
        return 0;
    }, "setVelocity"); lua_setfield(L, -2, "setVelocity");
    lua_pushcfunction(L, [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        SCNVector3 v = n.physicsBody ? n.physicsBody.velocity : SCNVector3Zero;
        lua_pushnumber(L, v.x); lua_pushnumber(L, v.y); lua_pushnumber(L, v.z); return 3;
    }, "getVelocity"); lua_setfield(L, -2, "getVelocity");
    lua_pushcfunction(L, [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        double power = luaL_optnumber(L, 2, 6);
        if (n.physicsBody) {
            SCNVector3 v = n.physicsBody.velocity;
            if (fabs(v.y) < 0.6) n.physicsBody.velocity = SCNVector3Make(v.x, power, v.z);
        }
        return 0;
    }, "jump"); lua_setfield(L, -2, "jump");

    // ---- extended node methods ----
    auto nodeFn = [&](const char *name, lua_CFunction fn) {
        lua_pushcfunction(L, fn, name); lua_setfield(L, -2, name);
    };
    nodeFn("getRotation", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); lua_pushnumber(L, n.eulerAngles.x); lua_pushnumber(L, n.eulerAngles.y); lua_pushnumber(L, n.eulerAngles.z); return 3; });
    nodeFn("setScaleXYZ", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); n.scale = SCNVector3Make(lua_tonumber(L, 2), lua_tonumber(L, 3), lua_tonumber(L, 4)); return 0; });
    nodeFn("getScale", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); lua_pushnumber(L, n.scale.x); lua_pushnumber(L, n.scale.y); lua_pushnumber(L, n.scale.z); return 3; });
    nodeFn("setVisible", [](lua_State *L) -> int { LGNodeFromLua(L, 1).hidden = !lua_toboolean(L, 2); return 0; });
    nodeFn("isVisible", [](lua_State *L) -> int { lua_pushboolean(L, !LGNodeFromLua(L, 1).hidden); return 1; });
    nodeFn("setOpacity", [](lua_State *L) -> int { LGNodeFromLua(L, 1).opacity = lua_tonumber(L, 2); return 0; });
    nodeFn("getName", [](lua_State *L) -> int { lua_pushstring(L, [LGNodeFromLua(L, 1).name UTF8String] ?: ""); return 1; });
    nodeFn("lookAt", [](lua_State *L) -> int { LGLookAtWorldUp(LGNodeFromLua(L, 1), SCNVector3Make(lua_tonumber(L, 2), lua_tonumber(L, 3), lua_tonumber(L, 4))); return 0; });
    nodeFn("distanceTo", [](lua_State *L) -> int {
        SCNVector3 a = LGNodeFromLua(L, 1).presentationNode.worldPosition, b = LGNodeFromLua(L, 2).presentationNode.worldPosition;
        lua_pushnumber(L, sqrt(pow(a.x-b.x,2) + pow(a.y-b.y,2) + pow(a.z-b.z,2))); return 1;
    });
    nodeFn("setShadow", [](lua_State *L) -> int { LGNodeFromLua(L, 1).castsShadow = lua_toboolean(L, 2); return 0; });
    nodeFn("addChild", [](lua_State *L) -> int { [LGNodeFromLua(L, 1) addChildNode:LGNodeFromLua(L, 2)]; return 0; });
    nodeFn("removeFromParent", [](lua_State *L) -> int { [LGNodeFromLua(L, 1) removeFromParentNode]; return 0; });
    nodeFn("clone", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        SCNNode *c = [LGNodeFromLua(L, 1) clone];
        [host.scene.rootNode addChildNode:c];
        [host pushNode:L node:c]; return 1;
    });
    nodeFn("setTexture", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost; SCNNode *n = LGNodeFromLua(L, 1);
        NSString *path = LGSafePath(host.projectPath, [NSString stringWithUTF8String:luaL_checkstring(L, 2)]);
        UIImage *img = path ? [UIImage imageWithContentsOfFile:path] : nil;
        if (img && n.geometry) { if (!n.geometry.firstMaterial) n.geometry.materials = @[LGMaterial(UIColor.whiteColor)]; n.geometry.firstMaterial.diffuse.contents = img; }
        else [host log:@"تعذر تحميل الخامة"];
        return 0;
    });
    nodeFn("setNormalMap", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost; SCNNode *n = LGNodeFromLua(L, 1);
        NSString *path = LGSafePath(host.projectPath, [NSString stringWithUTF8String:luaL_checkstring(L, 2)]);
        UIImage *img = path ? [UIImage imageWithContentsOfFile:path] : nil;
        if (img && n.geometry.firstMaterial) n.geometry.firstMaterial.normal.contents = img;
        return 0;
    });
    nodeFn("setMaterial", [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1); if (!n.geometry) return 0;
        SCNMaterial *m = LGMaterial(LGColor(L, 2));
        m.roughness.contents = @(luaL_optnumber(L, 3, 0.55));
        m.metalness.contents = @(luaL_optnumber(L, 4, 0.05));
        if (lua_isstring(L, 5) || lua_istable(L, 5)) m.emission.contents = LGColor(L, 5);
        n.geometry.materials = @[m]; return 0;
    });
    nodeFn("setEmission", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.geometry.firstMaterial) n.geometry.firstMaterial.emission.contents = LGColor(L, 2); return 0; });
    nodeFn("setRoughness", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.geometry.firstMaterial) n.geometry.firstMaterial.roughness.contents = @(lua_tonumber(L, 2)); return 0; });
    nodeFn("setMetalness", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.geometry.firstMaterial) n.geometry.firstMaterial.metalness.contents = @(lua_tonumber(L, 2)); return 0; });
    nodeFn("setWireframe", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.geometry.firstMaterial) n.geometry.firstMaterial.fillMode = lua_toboolean(L, 2) ? SCNFillModeLines : SCNFillModeFill; return 0; });
    nodeFn("moveTo", [](lua_State *L) -> int { [LGNodeFromLua(L, 1) runAction:[SCNAction moveTo:SCNVector3Make(lua_tonumber(L, 2), lua_tonumber(L, 3), lua_tonumber(L, 4)) duration:luaL_optnumber(L, 5, 1)]]; return 0; });
    nodeFn("rotateTo", [](lua_State *L) -> int { [LGNodeFromLua(L, 1) runAction:[SCNAction rotateToX:lua_tonumber(L, 2) y:lua_tonumber(L, 3) z:lua_tonumber(L, 4) duration:luaL_optnumber(L, 5, 1)]]; return 0; });
    nodeFn("scaleTo", [](lua_State *L) -> int { [LGNodeFromLua(L, 1) runAction:[SCNAction scaleTo:lua_tonumber(L, 2) duration:luaL_optnumber(L, 3, 1)]]; return 0; });
    nodeFn("fadeTo", [](lua_State *L) -> int { [LGNodeFromLua(L, 1) runAction:[SCNAction fadeOpacityTo:lua_tonumber(L, 2) duration:luaL_optnumber(L, 3, 1)]]; return 0; });
    nodeFn("spin", [](lua_State *L) -> int {
        double speed = luaL_optnumber(L, 2, 1);
        [LGNodeFromLua(L, 1) runAction:[SCNAction repeatActionForever:[SCNAction rotateByX:0 y:M_PI * 2 * speed z:0 duration:1]] forKey:@"spin"];
        return 0;
    });
    nodeFn("stopAnimations", [](lua_State *L) -> int { [LGNodeFromLua(L, 1) removeAllActions]; return 0; });
    nodeFn("stopParticles", [](lua_State *L) -> int { [LGNodeFromLua(L, 1) removeAllParticleSystems]; return 0; });
    nodeFn("setGravityAffected", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.physicsBody) n.physicsBody.affectedByGravity = lua_toboolean(L, 2); return 0; });
    nodeFn("setAngularVelocity", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.physicsBody) n.physicsBody.angularVelocity = SCNVector4Make(lua_tonumber(L, 2), lua_tonumber(L, 3), lua_tonumber(L, 4), luaL_optnumber(L, 5, 1)); return 0; });
    nodeFn("applyTorque", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.physicsBody) [n.physicsBody applyTorque:SCNVector4Make(lua_tonumber(L, 2), lua_tonumber(L, 3), lua_tonumber(L, 4), luaL_optnumber(L, 5, 1)) impulse:lua_toboolean(L, 6)]; return 0; });
    nodeFn("clearForces", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.physicsBody) [n.physicsBody clearAllForces]; return 0; });
    nodeFn("setCollisionMask", [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1); if (!n.physicsBody) return 0;
        n.physicsBody.categoryBitMask = (NSUInteger)luaL_optnumber(L, 2, 1);
        n.physicsBody.contactTestBitMask = (NSUInteger)luaL_optnumber(L, 3, 0xFFFFFFFF);
        n.physicsBody.collisionBitMask = (NSUInteger)luaL_optnumber(L, 4, 0xFFFFFFFF);
        return 0;
    });
    nodeFn("setDamping", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.physicsBody) { n.physicsBody.damping = lua_tonumber(L, 2); n.physicsBody.angularDamping = luaL_optnumber(L, 3, lua_tonumber(L, 2)); } return 0; });

    // ---- node tools: world transform, bounds, hierarchy, render, physics ----
    nodeFn("getWorldPosition", [](lua_State *L) -> int { SCNVector3 p = LGNodeFromLua(L, 1).presentationNode.worldPosition; lua_pushnumber(L, p.x); lua_pushnumber(L, p.y); lua_pushnumber(L, p.z); return 3; });
    nodeFn("setWorldPosition", [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        SCNVector3 world = SCNVector3Make(lua_tonumber(L, 2), lua_tonumber(L, 3), lua_tonumber(L, 4));
        n.position = n.parentNode ? [n.parentNode convertPosition:world fromNode:nil] : world;
        return 0; });
    nodeFn("getBounds", [](lua_State *L) -> int {
        SCNVector3 mn = SCNVector3Zero, mx = SCNVector3Zero;
        [LGNodeFromLua(L, 1) getBoundingBoxMin:&mn max:&mx];
        lua_pushnumber(L, mn.x); lua_pushnumber(L, mn.y); lua_pushnumber(L, mn.z);
        lua_pushnumber(L, mx.x); lua_pushnumber(L, mx.y); lua_pushnumber(L, mx.z); return 6; });
    nodeFn("getWorldBounds", [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        SCNVector3 mn = SCNVector3Zero, mx = SCNVector3Zero;
        if (![n getBoundingBoxMin:&mn max:&mx]) {
            SCNVector3 p = n.presentationNode.worldPosition;
            lua_pushnumber(L, p.x); lua_pushnumber(L, p.y); lua_pushnumber(L, p.z);
            lua_pushnumber(L, p.x); lua_pushnumber(L, p.y); lua_pushnumber(L, p.z); return 6;
        }
        double lo[3] = {1e30, 1e30, 1e30}, hi[3] = {-1e30, -1e30, -1e30};
        for (int i = 0; i < 8; i++) {
            SCNVector3 corner = SCNVector3Make((i & 1) ? mx.x : mn.x, (i & 2) ? mx.y : mn.y, (i & 4) ? mx.z : mn.z);
            SCNVector3 w = [n convertPosition:corner toNode:nil];
            double v[3] = {w.x, w.y, w.z};
            for (int a = 0; a < 3; a++) { lo[a] = MIN(lo[a], v[a]); hi[a] = MAX(hi[a], v[a]); }
        }
        lua_pushnumber(L, lo[0]); lua_pushnumber(L, lo[1]); lua_pushnumber(L, lo[2]);
        lua_pushnumber(L, hi[0]); lua_pushnumber(L, hi[1]); lua_pushnumber(L, hi[2]); return 6; });
    nodeFn("childCount", [](lua_State *L) -> int { lua_pushnumber(L, LGNodeFromLua(L, 1).childNodes.count); return 1; });
    nodeFn("getChildren", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        lua_newtable(L);
        int i = 1;
        for (SCNNode *child in LGNodeFromLua(L, 1).childNodes) { [host pushNode:L node:child]; lua_rawseti(L, -2, i++); }
        return 1; });
    nodeFn("getParent", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        SCNNode *parent = LGNodeFromLua(L, 1).parentNode;
        if (!parent) { lua_pushnil(L); return 1; }
        [host pushNode:L node:parent]; return 1; });
    nodeFn("findChild", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        NSString *name = [NSString stringWithUTF8String:luaL_checkstring(L, 2)];
        SCNNode *found = [LGNodeFromLua(L, 1) childNodeWithName:name recursively:lua_toboolean(L, 3)];
        if (!found) { lua_pushnil(L); return 1; }
        [host pushNode:L node:found]; return 1; });
    nodeFn("setRenderOrder", [](lua_State *L) -> int { LGNodeFromLua(L, 1).renderingOrder = (NSInteger)lua_tonumber(L, 2); return 0; });
    nodeFn("getRenderOrder", [](lua_State *L) -> int { lua_pushnumber(L, LGNodeFromLua(L, 1).renderingOrder); return 1; });
    nodeFn("setDoubleSided", [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        for (SCNMaterial *m in n.geometry.materials ?: @[]) m.doubleSided = lua_toboolean(L, 2);
        for (SCNNode *child in n.childNodes)
            for (SCNMaterial *m in child.geometry.materials ?: @[]) m.doubleSided = lua_toboolean(L, 2);
        return 0; });
    nodeFn("getDoubleSided", [](lua_State *L) -> int {
        SCNMaterial *m = LGNodeFromLua(L, 1).geometry.firstMaterial;
        lua_pushboolean(L, m ? m.isDoubleSided : NO); return 1; });
    nodeFn("setCategoryMask", [](lua_State *L) -> int { LGNodeFromLua(L, 1).categoryBitMask = (NSUInteger)lua_tonumber(L, 2); return 0; });
    nodeFn("getCategoryMask", [](lua_State *L) -> int { lua_pushnumber(L, LGNodeFromLua(L, 1).categoryBitMask); return 1; });
    nodeFn("getOpacity", [](lua_State *L) -> int { lua_pushnumber(L, LGNodeFromLua(L, 1).opacity); return 1; });
    nodeFn("setMass", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.physicsBody) n.physicsBody.mass = MAX(0.001, lua_tonumber(L, 2)); return 0; });
    nodeFn("getMass", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); lua_pushnumber(L, n.physicsBody ? n.physicsBody.mass : 0); return 1; });
    nodeFn("setRestitution", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.physicsBody) n.physicsBody.restitution = MAX(0, MIN(1, lua_tonumber(L, 2))); return 0; });
    nodeFn("getRestitution", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); lua_pushnumber(L, n.physicsBody ? n.physicsBody.restitution : 0); return 1; });
    nodeFn("setFriction", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.physicsBody) n.physicsBody.friction = MAX(0, lua_tonumber(L, 2)); return 0; });
    nodeFn("getFriction", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); lua_pushnumber(L, n.physicsBody ? n.physicsBody.friction : 0); return 1; });
    nodeFn("setRollingFriction", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.physicsBody) n.physicsBody.rollingFriction = MAX(0, lua_tonumber(L, 2)); return 0; });
    nodeFn("setAllowsResting", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.physicsBody) n.physicsBody.allowsResting = lua_toboolean(L, 2); return 0; });
    nodeFn("isResting", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); lua_pushboolean(L, n.physicsBody ? n.physicsBody.isResting : NO); return 1; });
    nodeFn("wakeUp", [](lua_State *L) -> int { SCNNode *n = LGNodeFromLua(L, 1); if (n.physicsBody) [n.physicsBody setResting:NO]; return 0; });
    nodeFn("getPhysicsType", [](lua_State *L) -> int {
        SCNNode *n = LGNodeFromLua(L, 1);
        const char *kind = "none";
        if (n.physicsBody) kind = n.physicsBody.type == SCNPhysicsBodyTypeStatic ? "static"
            : n.physicsBody.type == SCNPhysicsBodyTypeKinematic ? "kinematic" : "dynamic";
        lua_pushstring(L, kind); return 1; });
    nodeFn("animateMoveBy", [](lua_State *L) -> int { [LGNodeFromLua(L, 1) runAction:[SCNAction moveByX:lua_tonumber(L, 2) y:lua_tonumber(L, 3) z:lua_tonumber(L, 4) duration:luaL_optnumber(L, 5, 1)]]; return 0; });
    nodeFn("animateRotateBy", [](lua_State *L) -> int { [LGNodeFromLua(L, 1) runAction:[SCNAction rotateByX:lua_tonumber(L, 2) y:lua_tonumber(L, 3) z:lua_tonumber(L, 4) duration:luaL_optnumber(L, 5, 1)]]; return 0; });
    nodeFn("animateScaleBy", [](lua_State *L) -> int { [LGNodeFromLua(L, 1) runAction:[SCNAction scaleBy:lua_tonumber(L, 2) duration:luaL_optnumber(L, 3, 1)]]; return 0; });
    nodeFn("stopAction", [](lua_State *L) -> int { [LGNodeFromLua(L, 1) removeActionForKey:[NSString stringWithUTF8String:luaL_checkstring(L, 2)]]; return 0; });
    lua_pushcfunction(L, [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        LGNodeRef *ud = (LGNodeRef *)luaL_checkudata(L, 1, "DemoNode");
        SCNNode *n = *ud;
        if (n) { [n removeFromParentNode]; [host.luaNodes removeObject:n]; }
        *ud = nil; return 0;
    }, "destroy"); lua_setfield(L, -2, "destroy");
    lua_setfield(L, -2, "__index"); lua_pop(L, 1);

    // print -> log
    lua_pushcfunction(L, [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        NSMutableString *s = [NSMutableString string];
        for (int i = 1; i <= lua_gettop(L); i++) {
            const char *t = luaL_tolstring(L, i, nullptr);
            if (i > 1) [s appendString:@"\t"];
            [s appendString:[NSString stringWithUTF8String:t ?: "nil"]]; lua_pop(L, 1);
        }
        [host log:s]; return 0;
    }, "print"); lua_setglobal(L, "print");
    // require("Game.Player") -> Game/Player.luau
    lua_pushcfunction(L, [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        NSString *name = [NSString stringWithUTF8String:luaL_checkstring(L, 1)];
        NSString *rel = [[name stringByReplacingOccurrencesOfString:@"." withString:@"/"] stringByAppendingPathExtension:@"luau"];
        NSNumber *cached = host.moduleRefs[rel];
        if (cached) { lua_rawgeti(L, LUA_REGISTRYINDEX, cached.intValue); return 1; }
        if ([host.loadingModules containsObject:rel]) { [host log:[NSString stringWithFormat:@"require دائري: %@", rel]]; lua_pushnil(L); return 1; }
        [host.loadingModules addObject:rel];
        NSString *path = [host.projectPath stringByAppendingPathComponent:rel];
        BOOL ok = [host runScriptAtPath:path chunkName:rel];
        [host.loadingModules removeObject:rel];
        if (!ok) { lua_pushnil(L); return 1; }
        host.moduleRefs[rel] = @(lua_ref(L, -1));
        return 1;
    }, "require"); lua_setglobal(L, "require");

    lua_newtable(L); // Game
    auto addFn = [&](const char *name, lua_CFunction fn) {
        lua_pushcfunction(L, fn, name); lua_setfield(L, -2, name);
    };
    addFn("box", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        SCNBox *g = [SCNBox boxWithWidth:luaL_optnumber(L, 4, 1) height:luaL_optnumber(L, 5, 1) length:luaL_optnumber(L, 6, 1) chamferRadius:0.02];
        SCNNode *n = [host addNode:g color:LGColor(L, 7) x:lua_tonumber(L, 1) y:lua_tonumber(L, 2) z:lua_tonumber(L, 3)];
        [host pushNode:L node:n]; return 1;
    });
    addFn("sphere", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        SCNSphere *g = [SCNSphere sphereWithRadius:luaL_optnumber(L, 4, 0.5)]; g.segmentCount = host.qualityLevel == 2 ? 48 : host.qualityLevel == 1 ? 28 : 16;
        SCNNode *n = [host addNode:g color:LGColor(L, 5) x:lua_tonumber(L, 1) y:lua_tonumber(L, 2) z:lua_tonumber(L, 3)];
        [host pushNode:L node:n]; return 1;
    });
    addFn("ground", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        SCNPlane *g = [SCNPlane planeWithWidth:luaL_optnumber(L, 1, 100) height:luaL_optnumber(L, 2, 100)];
        SCNNode *n = [host addNode:g color:LGColor(L, 3) x:0 y:0 z:0];
        n.eulerAngles = SCNVector3Make(-M_PI_2, 0, 0); n.castsShadow = NO;
        [host pushNode:L node:n]; return 1;
    });
    // Game.model(path, x, y, z, scale?) -> node, ok
    // Safe project-relative path; SceneKit import first (usdz/scn/dae),
    // ModelIO fallback with a resolver that finds relative textures in the
    // model folder or the project root (obj/stl/ply...). Materials are
    // switched to physically-based lighting either way.
    addFn("model", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_checkstring(L, 1)];
        double scale = luaL_optnumber(L, 5, 1);
        if (!(scale > 0) || !isfinite(scale)) scale = 1;
        SCNNode *n = [SCNNode node];
        n.name = rel.lastPathComponent.stringByDeletingPathExtension;
        n.position = SCNVector3Make(lua_tonumber(L, 2), lua_tonumber(L, 3), lua_tonumber(L, 4));
        n.scale = SCNVector3Make(scale, scale, scale);
        BOOL ok = NO;
        NSString *failReason = nil;
        NSString *path = LGSafePath(host.projectPath, rel);
        if (!path) {
            failReason = @"المسار خارج مجلد المشروع أو غير آمن";
        } else if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
            failReason = @"الملف غير موجود داخل المشروع";
        } else {
            NSString *modelDir = path.stringByDeletingLastPathComponent;
            NSURL *url = [NSURL fileURLWithPath:path];
            NSError *err = nil;
            NSDictionary<SCNSceneSourceLoadingOption, id> *options = @{
                SCNSceneSourceAssetDirectoryURLsKey: @[[NSURL fileURLWithPath:modelDir isDirectory:YES],
                                                       [NSURL fileURLWithPath:host.projectPath isDirectory:YES]],
                SCNSceneSourceConvertToYUpKey: @YES,
                SCNSceneSourceCreateNormalsIfAbsentKey: @YES,
            };
            SCNScene *modelScene = [SCNScene sceneWithURL:url options:options error:&err];
            if (!modelScene || !modelScene.rootNode.childNodes.count) {
                MDLAsset *asset = [[MDLAsset alloc] initWithURL:url];
                if (asset) {
                    LGModelAssetResolver *resolver = [LGModelAssetResolver new];
                    resolver.modelDirectory = modelDir;
                    resolver.projectDirectory = host.projectPath;
                    asset.resolver = resolver;
                    [asset loadTextures];
                    modelScene = [SCNScene sceneWithMDLAsset:asset];
                }
                if ((!modelScene || !modelScene.rootNode.childNodes.count) && err)
                    failReason = err.localizedDescription;
            }
            if (modelScene && modelScene.rootNode.childNodes.count) {
                for (SCNNode *child in [modelScene.rootNode.childNodes copy]) [n addChildNode:child];
                LGFixModelMaterials(n, modelDir, host.projectPath);
                ok = YES;
            }
        }
        if (!ok) [host log:[NSString stringWithFormat:@"تعذر تحميل المجسم '%@': %@ — تأكد أن الملف داخل المشروع وبصيغة مدعومة (usdz/scn/dae/obj/stl/ply) وأن ملفات الخامات بجانب المجسم أو في مجلد المشروع", rel, failReason ?: @"صيغة غير مدعومة أو ملف تالف"]];
        [host.scene.rootNode addChildNode:n];
        [host pushNode:L node:n];
        lua_pushboolean(L, ok);
        return 2;
    });
    addFn("camera", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        host.cameraNode.position = SCNVector3Make(lua_tonumber(L, 1), lua_tonumber(L, 2), lua_tonumber(L, 3));
        LGLookAtWorldUp(host.cameraNode, SCNVector3Make(luaL_optnumber(L, 4, 0), luaL_optnumber(L, 5, 1), luaL_optnumber(L, 6, 0)));
        return 0;
    });
    addFn("sky", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        host.scene.background.contents = LGColor(L, 1);
        host.scene.fogColor = LGColor(L, 1); return 0;
    });
    addFn("label", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        if (!host.previewMode) host.hudLabel.text = [NSString stringWithUTF8String:luaL_checkstring(L, 1)];
        else host.hudLabel.text = @"";
        return 0;
    });
    addFn("button", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        NSString *title = [NSString stringWithUTF8String:luaL_checkstring(L, 1)];
        lua_pushvalue(L, 2); int ref = lua_ref(L, -1); lua_pop(L, 1);
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:title forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:host.buttonFontSize];
        b.backgroundColor = [(host.buttonColor ?: UIColor.systemGreenColor) colorWithAlphaComponent:host.buttonAlpha];
        [b setTitleColor:host.buttonTextColor ?: UIColor.whiteColor forState:UIControlStateNormal];
        if (host.buttonImage) [b setBackgroundImage:host.buttonImage forState:UIControlStateNormal];
        b.layer.cornerRadius = host.buttonRadius; b.clipsToBounds = YES;
        CGFloat w = host.buttonSize.width > 0 ? host.buttonSize.width : MAX(84, title.length * 13.0);
        CGFloat h = host.buttonSize.height > 0 ? host.buttonSize.height : 52;
        CGFloat y = host.view.bounds.size.height - 96 - host.buttonRefs.count * 62;
        b.frame = host.buttonCustomPosition ? CGRectMake(host.buttonPosition.x, host.buttonPosition.y, w, h)
            : CGRectMake(host.view.bounds.size.width - w - 20, y, w, h);
        b.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
        b.tag = ref;
        [b addTarget:host action:@selector(gameButton:) forControlEvents:UIControlEventTouchUpInside];
        [host.view addSubview:b];
        host.buttonRefs[@(ref)] = @YES;
        return 0;
    });
    addFn("joystick", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        lua_pushnumber(L, host.joystickValue.x); lua_pushnumber(L, host.joystickValue.y); return 2;
    });
    addFn("onUpdate", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        lua_pushvalue(L, 1); host->_updateRef = lua_ref(L, -1); lua_pop(L, 1); return 0;
    });
    addFn("onTouch", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        lua_pushvalue(L, 1); host->_touchRef = lua_ref(L, -1); lua_pop(L, 1); return 0;
    });

    addFn("gravity", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        host.scene.physicsWorld.gravity = SCNVector3Make(lua_tonumber(L, 1), lua_tonumber(L, 2), lua_tonumber(L, 3)); return 0;
    });
    addFn("onCollision", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        lua_pushvalue(L, 1); host->_collisionRef = lua_ref(L, -1); lua_pop(L, 1); return 0;
    });
    addFn("cameraFollow", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        host.followNode = LGNodeFromLua(L, 1);
        host.followDistance = luaL_optnumber(L, 2, 12);
        host.followHeight = luaL_optnumber(L, 3, 6); return 0;
    });
    addFn("sun", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        host.sunNode.light.intensity = luaL_optnumber(L, 1, 1100);
        if (lua_isstring(L, 2) || lua_istable(L, 2)) host.sunNode.light.color = LGColor(L, 2);
        if (lua_isnumber(L, 3)) host.sunNode.eulerAngles = SCNVector3Make(lua_tonumber(L, 3), luaL_optnumber(L, 4, 0.6), 0);
        return 0;
    });
    addFn("ambient", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        host.ambientNode.light.intensity = luaL_optnumber(L, 1, 420);
        if (lua_isstring(L, 2) || lua_istable(L, 2)) host.ambientNode.light.color = LGColor(L, 2);
        return 0;
    });
    addFn("fog", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        host.scene.fogColor = LGColor(L, 1);
        host.scene.fogStartDistance = luaL_optnumber(L, 2, 40);
        host.scene.fogEndDistance = luaL_optnumber(L, 3, 160); return 0;
    });
    addFn("particles", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        SCNParticleSystem *ps = [SCNParticleSystem particleSystem];
        ps.birthRate = luaL_optnumber(L, 5, 60) * host.particleScale;
        ps.particleLifeSpan = 1.2; ps.particleVelocity = 3; ps.particleVelocityVariation = 1.5;
        ps.spreadingAngle = 180; ps.particleSize = 0.12; ps.particleColor = LGColor(L, 4);
        ps.emitterShape = [SCNSphere sphereWithRadius:0.2];
        SCNNode *n = [SCNNode node];
        n.position = SCNVector3Make(lua_tonumber(L, 1), lua_tonumber(L, 2), lua_tonumber(L, 3));
        [n addParticleSystem:ps];
        [host.scene.rootNode addChildNode:n];
        [host pushNode:L node:n]; return 1;
    });
    addFn("sound", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_checkstring(L, 1)];
        NSString *path = [host.projectPath stringByAppendingPathComponent:rel];
        NSError *err = nil;
        AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] error:&err];
        if (!player) { [host log:[NSString stringWithFormat:@"تعذر تشغيل الصوت %@: %@", rel, err.localizedDescription ?: @""]]; lua_pushboolean(L, 0); return 1; }
        player.volume = luaL_optnumber(L, 2, 1);
        player.numberOfLoops = lua_toboolean(L, 3) ? -1 : 0;
        host.players[rel] = player;
        [player play];
        lua_pushboolean(L, 1); return 1;
    });
    addFn("stopSound", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_checkstring(L, 1)];
        [host.players[rel] stop]; [host.players removeObjectForKey:rel]; return 0;
    });
    addFn("save", [](lua_State *L) -> int {
        NSString *key = [@"luau." stringByAppendingString:[NSString stringWithUTF8String:luaL_checkstring(L, 1)]];
        if (lua_isboolean(L, 2)) [NSUserDefaults.standardUserDefaults setBool:lua_toboolean(L, 2) forKey:key];
        else if (lua_isnumber(L, 2)) [NSUserDefaults.standardUserDefaults setDouble:lua_tonumber(L, 2) forKey:key];
        else [NSUserDefaults.standardUserDefaults setObject:[NSString stringWithUTF8String:luaL_checkstring(L, 2)] forKey:key];
        return 0;
    });
    addFn("load", [](lua_State *L) -> int {
        NSString *key = [@"luau." stringByAppendingString:[NSString stringWithUTF8String:luaL_checkstring(L, 1)]];
        id v = [NSUserDefaults.standardUserDefaults objectForKey:key];
        if (!v) { lua_pushvalue(L, 2); return 1; }
        if ([v isKindOfClass:NSString.class]) lua_pushstring(L, [v UTF8String]);
        else lua_pushnumber(L, [v doubleValue]);
        return 1;
    });
    addFn("after", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        double delay = luaL_checknumber(L, 1);
        lua_pushvalue(L, 2); int ref = lua_ref(L, -1); lua_pop(L, 1);
        int tid = host.nextTimerID++;
        host.timerRefs[@(tid)] = @(ref);
        host.timers[@(tid)] = [NSTimer scheduledTimerWithTimeInterval:MAX(delay, 0.01) target:host selector:@selector(timerFired:) userInfo:@(tid) repeats:NO];
        lua_pushnumber(L, tid); return 1;
    });
    addFn("every", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        double delay = luaL_checknumber(L, 1);
        lua_pushvalue(L, 2); int ref = lua_ref(L, -1); lua_pop(L, 1);
        int tid = host.nextTimerID++;
        host.timerRefs[@(tid)] = @(ref);
        host.timers[@(tid)] = [NSTimer scheduledTimerWithTimeInterval:MAX(delay, 0.05) target:host selector:@selector(timerFired:) userInfo:@(tid) repeats:YES];
        lua_pushnumber(L, tid); return 1;
    });
    addFn("stopTimer", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        NSNumber *tid = @((int)luaL_checknumber(L, 1));
        [host.timers[tid] invalidate];
        [host.timers removeObjectForKey:tid]; [host.timerRefs removeObjectForKey:tid]; return 0;
    });
    addFn("uiLabel", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L, 1)];
        UILabel *label = host.uiLabels[key];
        if (!label) {
            label = [UILabel new];
            label.textColor = UIColor.whiteColor;
            label.shadowColor = UIColor.blackColor; label.shadowOffset = CGSizeMake(1, 1);
            host.uiLabels[key] = label; [host.uiViews addObject:label]; [host.view addSubview:label];
        }
        label.text = [NSString stringWithUTF8String:luaL_checkstring(L, 2)];
        label.font = [UIFont boldSystemFontOfSize:luaL_optnumber(L, 5, 18)];
        if (lua_isstring(L, 6) || lua_istable(L, 6)) label.textColor = LGColor(L, 6);
        label.frame = CGRectMake(luaL_optnumber(L, 3, 14), luaL_optnumber(L, 4, 60), 320, 34);
        return 0;
    });
    addFn("textInput", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        UITextField *field = [UITextField new];
        field.placeholder = [NSString stringWithUTF8String:luaL_checkstring(L, 1)];
        field.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.92];
        field.textColor = UIColor.blackColor;
        field.layer.cornerRadius = 10;
        field.frame = CGRectMake(20, 110, MIN(320.0, host.view.bounds.size.width - 40), 44);
        field.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        field.returnKeyType = UIReturnKeyDone;
        field.delegate = host;
        lua_pushvalue(L, 2); int ref = lua_ref(L, -1); lua_pop(L, 1);
        field.tag = ref;
        host.listRefs[@(ref)] = @YES;
        [host.uiViews addObject:field]; [host.view addSubview:field];
        return 0;
    });
    addFn("list", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        luaL_checktype(L, 1, LUA_TTABLE);
        lua_pushvalue(L, 2); int ref = lua_ref(L, -1); lua_pop(L, 1);
        UIScrollView *scroll = [UIScrollView new];
        scroll.frame = CGRectMake(20, 170, MIN(320.0, host.view.bounds.size.width - 40), 260);
        scroll.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.35];
        scroll.layer.cornerRadius = 12;
        int count = (int)lua_objlen(L, 1);
        for (int i = 1; i <= count; i++) {
            lua_rawgeti(L, 1, i);
            NSString *title = [NSString stringWithUTF8String:lua_tostring(L, -1) ?: ""];
            lua_pop(L, 1);
            UIButton *row = [UIButton buttonWithType:UIButtonTypeSystem];
            [row setTitle:title forState:UIControlStateNormal];
            [row setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
            row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
            row.frame = CGRectMake(12, (i - 1) * 48, scroll.bounds.size.width - 24, 46);
            row.tag = ref * 10000 + i;
            [row addTarget:host action:@selector(listRow:) forControlEvents:UIControlEventTouchUpInside];
            [scroll addSubview:row];
        }
        scroll.contentSize = CGSizeMake(scroll.bounds.size.width, count * 48);
        host.listRefs[@(ref)] = @YES;
        [host.uiViews addObject:scroll]; [host.view addSubview:scroll];
        return 0;
    });

    // ---- extended Game tools ----
    addFn("cylinder", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNNode *n = [host addNode:[SCNCylinder cylinderWithRadius:luaL_optnumber(L,4,0.5) height:luaL_optnumber(L,5,1)] color:LGColor(L,6) x:lua_tonumber(L,1) y:lua_tonumber(L,2) z:lua_tonumber(L,3)];
        [host pushNode:L node:n]; return 1; });
    addFn("cone", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNNode *n = [host addNode:[SCNCone coneWithTopRadius:0 bottomRadius:luaL_optnumber(L,4,0.5) height:luaL_optnumber(L,5,1)] color:LGColor(L,6) x:lua_tonumber(L,1) y:lua_tonumber(L,2) z:lua_tonumber(L,3)];
        [host pushNode:L node:n]; return 1; });
    addFn("capsule", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNNode *n = [host addNode:[SCNCapsule capsuleWithCapRadius:luaL_optnumber(L,4,0.4) height:luaL_optnumber(L,5,1.6)] color:LGColor(L,6) x:lua_tonumber(L,1) y:lua_tonumber(L,2) z:lua_tonumber(L,3)];
        [host pushNode:L node:n]; return 1; });
    addFn("torus", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNNode *n = [host addNode:[SCNTorus torusWithRingRadius:luaL_optnumber(L,4,0.8) pipeRadius:luaL_optnumber(L,5,0.25)] color:LGColor(L,6) x:lua_tonumber(L,1) y:lua_tonumber(L,2) z:lua_tonumber(L,3)];
        [host pushNode:L node:n]; return 1; });
    addFn("pyramid", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNNode *n = [host addNode:[SCNPyramid pyramidWithWidth:luaL_optnumber(L,4,1) height:luaL_optnumber(L,5,1) length:luaL_optnumber(L,6,1)] color:LGColor(L,7) x:lua_tonumber(L,1) y:lua_tonumber(L,2) z:lua_tonumber(L,3)];
        [host pushNode:L node:n]; return 1; });
    addFn("tube", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNNode *n = [host addNode:[SCNTube tubeWithInnerRadius:luaL_optnumber(L,4,0.3) outerRadius:luaL_optnumber(L,5,0.5) height:luaL_optnumber(L,6,1)] color:LGColor(L,7) x:lua_tonumber(L,1) y:lua_tonumber(L,2) z:lua_tonumber(L,3)];
        [host pushNode:L node:n]; return 1; });
    addFn("plane", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNNode *n = [host addNode:[SCNPlane planeWithWidth:luaL_optnumber(L,4,2) height:luaL_optnumber(L,5,2)] color:LGColor(L,6) x:lua_tonumber(L,1) y:lua_tonumber(L,2) z:lua_tonumber(L,3)];
        [host pushNode:L node:n]; return 1; });
    addFn("text3d", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNText *g = [SCNText textWithString:[NSString stringWithUTF8String:luaL_checkstring(L,1)] extrusionDepth:0.15];
        g.font = [UIFont boldSystemFontOfSize:1]; g.flatness = 0.1;
        SCNNode *n = [host addNode:g color:LGColor(L,5) x:lua_tonumber(L,2) y:lua_tonumber(L,3) z:lua_tonumber(L,4)];
        [host pushNode:L node:n]; return 1; });
    addFn("group", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNNode *n = [SCNNode node];
        n.position = SCNVector3Make(lua_tonumber(L,1), lua_tonumber(L,2), lua_tonumber(L,3));
        [host.scene.rootNode addChildNode:n];
        [host pushNode:L node:n]; return 1; });
    addFn("findNode", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *name = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        SCNNode *cached = host.nodeCache[name];
        if (cached && cached.parentNode) { [host pushNode:L node:cached]; return 1; }
        for (SCNNode *n in host.luaNodes) if ([n.name isEqual:name]) { host.nodeCache[name] = n; [host pushNode:L node:n]; return 1; }
        lua_pushnil(L); return 1; });
    addFn("nodeCount", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushnumber(L, host.luaNodes.count); return 1; });
    addFn("raycast", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSArray<SCNHitTestResult *> *hits = [host.sceneView hitTest:CGPointMake(lua_tonumber(L,1), lua_tonumber(L,2)) options:nil];
        if (!hits.count) { lua_pushnil(L); return 1; }
        SCNHitTestResult *h = hits.firstObject;
        lua_pushstring(L, [h.node.name UTF8String] ?: "");
        lua_pushnumber(L, h.worldCoordinates.x); lua_pushnumber(L, h.worldCoordinates.y); lua_pushnumber(L, h.worldCoordinates.z);
        return 4; });
    // camera
    addFn("cameraFOV", [](lua_State *L) -> int { LuauGameViewController *host = gHost; host.cameraNode.camera.fieldOfView = lua_tonumber(L,1); return 0; });
    addFn("cameraRotation", [](lua_State *L) -> int { LuauGameViewController *host = gHost; LGSetYawPitch(host.cameraNode, lua_tonumber(L,1), lua_tonumber(L,2)); return 0; });
    addFn("cameraStopFollow", [](lua_State *L) -> int { LuauGameViewController *host = gHost; host.followNode = nil; return 0; });
    addFn("cameraShake", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        host.shakeIntensity = luaL_optnumber(L,1,1);
        host.shakeUntil = CACurrentMediaTime() + luaL_optnumber(L,2,0.4); return 0; });
    addFn("cameraPosition", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNVector3 p = host.cameraNode.position;
        lua_pushnumber(L,p.x); lua_pushnumber(L,p.y); lua_pushnumber(L,p.z); return 3; });
    // lights
    addFn("pointLight", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNNode *n = [SCNNode node]; n.light = [SCNLight light]; n.light.type = SCNLightTypeOmni;
        n.light.intensity = luaL_optnumber(L,5,800);
        if (lua_isstring(L,4) || lua_istable(L,4)) n.light.color = LGColor(L,4);
        n.position = SCNVector3Make(lua_tonumber(L,1), lua_tonumber(L,2), lua_tonumber(L,3));
        [host.scene.rootNode addChildNode:n];
        [host pushNode:L node:n]; return 1; });
    addFn("spotLight", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNNode *n = [SCNNode node]; n.light = [SCNLight light]; n.light.type = SCNLightTypeSpot;
        n.light.intensity = luaL_optnumber(L,5,1000); n.light.spotOuterAngle = 45; n.light.castsShadow = YES;
        if (lua_isstring(L,4) || lua_istable(L,4)) n.light.color = LGColor(L,4);
        n.position = SCNVector3Make(lua_tonumber(L,1), lua_tonumber(L,2), lua_tonumber(L,3));
        LGLookAtWorldUp(n, SCNVector3Make(lua_tonumber(L,1), 0, lua_tonumber(L,3)));
        [host.scene.rootNode addChildNode:n];
        [host pushNode:L node:n]; return 1; });
    addFn("shadows", [](lua_State *L) -> int { LuauGameViewController *host = gHost; host.sunNode.light.castsShadow = lua_toboolean(L,1); return 0; });
    addFn("skyTexture", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *path = LGSafePath(host.projectPath, [NSString stringWithUTF8String:luaL_checkstring(L,1)]);
        UIImage *img = path ? [UIImage imageWithContentsOfFile:path] : nil;
        if (img) host.scene.background.contents = img; else [host log:@"تعذر تحميل صورة السماء"];
        return 0; });
    addFn("burst", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNParticleSystem *ps = [SCNParticleSystem particleSystem];
        ps.birthRate = luaL_optnumber(L,5,80) * host.particleScale; ps.particleLifeSpan = 0.9; ps.particleVelocity = 5; ps.particleVelocityVariation = 2.5;
        ps.spreadingAngle = 180; ps.particleSize = 0.14; ps.particleColor = LGColor(L,4);
        ps.loops = NO; ps.emissionDuration = 0.1;
        SCNNode *n = [SCNNode node];
        n.position = SCNVector3Make(lua_tonumber(L,1), lua_tonumber(L,2), lua_tonumber(L,3));
        [n addParticleSystem:ps];
        [host.scene.rootNode addChildNode:n];
        [host pushNode:L node:n]; return 1; });
    // input
    addFn("onTap", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushvalue(L,1); host->_tapRef = lua_ref(L,-1); lua_pop(L,1); return 0; });
    addFn("onLongPress", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushvalue(L,1); host->_longPressRef = lua_ref(L,-1); lua_pop(L,1); return 0; });
    addFn("onPinch", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushvalue(L,1); host->_pinchRef = lua_ref(L,-1); lua_pop(L,1); return 0; });
    addFn("onTouchBegin", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushvalue(L,1); host->_touchBeginRef = lua_ref(L,-1); lua_pop(L,1); return 0; });
    addFn("onTouchMove", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushvalue(L,1); host->_touchMoveRef = lua_ref(L,-1); lua_pop(L,1); return 0; });
    addFn("onTouchEnd", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushvalue(L,1); host->_touchEndRef = lua_ref(L,-1); lua_pop(L,1); return 0; });
    addFn("onCollisionEnd", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushvalue(L,1); host->_collisionEndRef = lua_ref(L,-1); lua_pop(L,1); return 0; });
    addFn("joystickVisible", [](lua_State *L) -> int { LuauGameViewController *host = gHost; host.joystickBase.hidden = !lua_toboolean(L,1); return 0; });
    addFn("physicsSpeed", [](lua_State *L) -> int { LuauGameViewController *host = gHost; host.scene.physicsWorld.speed = lua_tonumber(L,1); return 0; });
    // tween
    addFn("tween", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        double dur = luaL_checknumber(L,1);
        lua_pushvalue(L,2); int ref = lua_ref(L,-1); lua_pop(L,1);
        NSMutableDictionary *tw = [@{@"start": @(CACurrentMediaTime()), @"dur": @(dur), @"ref": @(ref)} mutableCopy];
        if (lua_isfunction(L,3)) { lua_pushvalue(L,3); tw[@"done"] = @(lua_ref(L,-1)); lua_pop(L,1); }
        [host.tweens addObject:tw]; return 0; });
    // sound extras
    addFn("music", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *path = LGSafePath(host.projectPath, rel);
        AVAudioPlayer *player = path ? [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] error:nil] : nil;
        if (!player) { [host log:@"تعذر تشغيل الموسيقى"]; lua_pushboolean(L,0); return 1; }
        player.volume = luaL_optnumber(L,2,0.8); player.numberOfLoops = -1;
        host.players[rel] = player; [player play];
        lua_pushboolean(L,1); return 1; });
    addFn("pauseSound", [](lua_State *L) -> int { LuauGameViewController *host = gHost; [host.players[[NSString stringWithUTF8String:luaL_checkstring(L,1)]] pause]; return 0; });
    addFn("resumeSound", [](lua_State *L) -> int { LuauGameViewController *host = gHost; [host.players[[NSString stringWithUTF8String:luaL_checkstring(L,1)]] play]; return 0; });
    addFn("setVolume", [](lua_State *L) -> int { LuauGameViewController *host = gHost; host.players[[NSString stringWithUTF8String:luaL_checkstring(L,1)]].volume = lua_tonumber(L,2); return 0; });
    addFn("stopAllSounds", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        for (AVAudioPlayer *pl in host.players.allValues) [pl stop];
        [host.players removeAllObjects]; return 0; });

    // ---- UI controls ----
    addFn("uiButton", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        [host.uiElements[key] removeFromSuperview];
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:[NSString stringWithUTF8String:luaL_checkstring(L,2)] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:16];
        b.backgroundColor = [UIColor.systemBlueColor colorWithAlphaComponent:0.88];
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        b.layer.cornerRadius = 12;
        b.frame = CGRectMake(luaL_optnumber(L,3,20), luaL_optnumber(L,4,200), luaL_optnumber(L,5,140), luaL_optnumber(L,6,48));
        lua_pushvalue(L,7); int ref = lua_ref(L,-1); lua_pop(L,1);
        b.tag = ref; host.uiRefs[key] = @(ref);
        [b addTarget:host action:@selector(uiButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
        host.uiElements[key] = b; [host.uiViews addObject:b]; [host.view addSubview:b];
        return 0; });
    addFn("uiImage", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        [host.uiElements[key] removeFromSuperview];
        NSString *path = LGSafePath(host.projectPath, [NSString stringWithUTF8String:luaL_checkstring(L,2)]);
        UIImageView *iv = [[UIImageView alloc] initWithImage:path ? [UIImage imageWithContentsOfFile:path] : nil];
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.frame = CGRectMake(luaL_optnumber(L,3,20), luaL_optnumber(L,4,200), luaL_optnumber(L,5,120), luaL_optnumber(L,6,120));
        host.uiElements[key] = iv; [host.uiViews addObject:iv]; [host.view addSubview:iv];
        return 0; });
    addFn("uiPanel", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        [host.uiElements[key] removeFromSuperview];
        UIView *v = [UIView new];
        UIColor *panelColor = (lua_isstring(L,6) || lua_istable(L,6)) ? LGColor(L,6) : UIColor.blackColor;
        v.backgroundColor = [panelColor colorWithAlphaComponent:0.55];
        v.layer.cornerRadius = 14;
        v.frame = CGRectMake(luaL_optnumber(L,2,20), luaL_optnumber(L,3,200), luaL_optnumber(L,4,260), luaL_optnumber(L,5,160));
        host.uiElements[key] = v; [host.uiViews addObject:v]; [host.view addSubview:v];
        return 0; });
    addFn("uiProgress", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        UIProgressView *pv = (UIProgressView *)host.uiElements[key];
        if (![pv isKindOfClass:UIProgressView.class]) {
            [host.uiElements[key] removeFromSuperview];
            pv = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
            host.uiElements[key] = pv; [host.uiViews addObject:pv]; [host.view addSubview:pv];
        }
        pv.frame = CGRectMake(luaL_optnumber(L,2,20), luaL_optnumber(L,3,240), luaL_optnumber(L,4,220), 8);
        pv.progress = MAX(0, MIN(1, luaL_optnumber(L,5,0)));
        return 0; });
    addFn("uiSwitch", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        [host.uiElements[key] removeFromSuperview];
        UISwitch *sw = [UISwitch new];
        sw.on = lua_toboolean(L,4);
        sw.frame = CGRectMake(luaL_optnumber(L,2,20), luaL_optnumber(L,3,280), 56, 32);
        lua_pushvalue(L,5); int ref = lua_ref(L,-1); lua_pop(L,1);
        sw.tag = ref; host.uiRefs[key] = @(ref);
        [sw addTarget:host action:@selector(uiSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        host.uiElements[key] = sw; [host.uiViews addObject:sw]; [host.view addSubview:sw];
        return 0; });
    addFn("uiSlider", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        [host.uiElements[key] removeFromSuperview];
        UISlider *sl = [UISlider new];
        sl.minimumValue = luaL_optnumber(L,5,0); sl.maximumValue = luaL_optnumber(L,6,1);
        sl.value = luaL_optnumber(L,4,0.5);
        sl.frame = CGRectMake(luaL_optnumber(L,2,20), luaL_optnumber(L,3,320), 220, 32);
        lua_pushvalue(L,7); int ref = lua_ref(L,-1); lua_pop(L,1);
        sl.tag = ref; host.uiRefs[key] = @(ref);
        [sl addTarget:host action:@selector(uiSliderChanged:) forControlEvents:UIControlEventValueChanged];
        host.uiElements[key] = sl; [host.uiViews addObject:sl]; [host.view addSubview:sl];
        return 0; });
    addFn("removeUI", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        [host.uiElements[key] removeFromSuperview];
        [host.uiElements removeObjectForKey:key]; [host.uiRefs removeObjectForKey:key];
        return 0; });
    addFn("clearUI", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        for (UIView *v in host.uiViews) [v removeFromSuperview];
        [host.uiViews removeAllObjects]; [host.uiElements removeAllObjects]; [host.uiRefs removeAllObjects];
        [host.uiLabels removeAllObjects];
        return 0; });
    addFn("alert", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:[NSString stringWithUTF8String:luaL_checkstring(L,1)]
            message:[NSString stringWithUTF8String:luaL_optstring(L,2,"")] preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"حسناً" style:UIAlertActionStyleDefault handler:nil]];
        [host presentViewController:ac animated:YES completion:nil];
        return 0; });
    addFn("toast", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        UILabel *t = [UILabel new];
        t.text = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        t.textColor = UIColor.whiteColor; t.textAlignment = NSTextAlignmentCenter;
        t.font = [UIFont boldSystemFontOfSize:15];
        t.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.72];
        t.layer.cornerRadius = 12; t.clipsToBounds = YES;
        CGFloat w = MIN(host.view.bounds.size.width - 48, MAX(160.0, t.text.length * 11.0));
        t.frame = CGRectMake((host.view.bounds.size.width - w) / 2, host.view.bounds.size.height - 190, w, 42);
        [host.view addSubview:t];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.35 animations:^{ t.alpha = 0; } completion:^(BOOL f) { [t removeFromSuperview]; }];
        });
        return 0; });
    addFn("screenSize", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        lua_pushnumber(L, host.view.bounds.size.width); lua_pushnumber(L, host.view.bounds.size.height); return 2; });
    // ---- files / save ----
    addFn("writeFile", [](lua_State *L) -> int {
        NSString *path = LGSafePath(LGDocumentsDir(), [NSString stringWithUTF8String:luaL_checkstring(L,1)]);
        if (!path) { lua_pushboolean(L,0); return 1; }
        [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        BOOL ok = [[NSString stringWithUTF8String:luaL_checkstring(L,2)] writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        lua_pushboolean(L, ok); return 1; });
    addFn("readFile", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *docs = LGSafePath(LGDocumentsDir(), rel);
        NSString *proj = LGSafePath(host.projectPath, rel);
        NSString *text = docs ? [NSString stringWithContentsOfFile:docs encoding:NSUTF8StringEncoding error:nil] : nil;
        if (!text && proj) text = [NSString stringWithContentsOfFile:proj encoding:NSUTF8StringEncoding error:nil];
        if (text) lua_pushstring(L, [text UTF8String]); else lua_pushnil(L);
        return 1; });
    addFn("appendFile", [](lua_State *L) -> int {
        NSString *path = LGSafePath(LGDocumentsDir(), [NSString stringWithUTF8String:luaL_checkstring(L,1)]);
        if (!path) { lua_pushboolean(L,0); return 1; }
        NSString *old = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] ?: @"";
        BOOL ok = [[old stringByAppendingString:[NSString stringWithUTF8String:luaL_checkstring(L,2)]] writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        lua_pushboolean(L, ok); return 1; });
    addFn("fileExists", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *docs = LGSafePath(LGDocumentsDir(), rel), *proj = LGSafePath(host.projectPath, rel);
        lua_pushboolean(L, (docs && [NSFileManager.defaultManager fileExistsAtPath:docs]) || (proj && [NSFileManager.defaultManager fileExistsAtPath:proj]));
        return 1; });
    addFn("deleteFile", [](lua_State *L) -> int {
        NSString *path = LGSafePath(LGDocumentsDir(), [NSString stringWithUTF8String:luaL_checkstring(L,1)]);
        lua_pushboolean(L, path && [NSFileManager.defaultManager removeItemAtPath:path error:nil]);
        return 1; });
    addFn("listFiles", [](lua_State *L) -> int {
        NSString *dir = LGSafePath(LGDocumentsDir(), [NSString stringWithUTF8String:luaL_optstring(L,1,".")]) ?: LGDocumentsDir();
        NSArray<NSString *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil] ?: @[];
        lua_newtable(L);
        int i = 1; for (NSString *f in files) { lua_pushstring(L, [f UTF8String]); lua_rawseti(L, -2, i++); }
        return 1; });
    addFn("saveJSON", [](lua_State *L) -> int {
        NSString *key = [@"luau.json." stringByAppendingString:[NSString stringWithUTF8String:luaL_checkstring(L,1)]];
        id obj = LGObjectFromLua(L, 2, 0);
        NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
        if (data) [NSUserDefaults.standardUserDefaults setObject:[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] forKey:key];
        lua_pushboolean(L, data != nil); return 1; });
    addFn("loadJSON", [](lua_State *L) -> int {
        NSString *key = [@"luau.json." stringByAppendingString:[NSString stringWithUTF8String:luaL_checkstring(L,1)]];
        NSString *text = [NSUserDefaults.standardUserDefaults stringForKey:key];
        id obj = text ? [NSJSONSerialization JSONObjectWithData:[text dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] : nil;
        if (obj) LGPushObject(L, obj, 0); else lua_pushvalue(L, 2);
        return 1; });
    addFn("jsonEncode", [](lua_State *L) -> int {
        id obj = LGObjectFromLua(L, 1, 0);
        NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
        if (data) lua_pushstring(L, [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] UTF8String]);
        else lua_pushnil(L);
        return 1; });
    addFn("jsonDecode", [](lua_State *L) -> int {
        NSString *text = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        id obj = [NSJSONSerialization JSONObjectWithData:[text dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if (obj) LGPushObject(L, obj, 0); else lua_pushnil(L);
        return 1; });
    // ---- network ----
    addFn("httpGet", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *urlText = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        lua_pushvalue(L,2); int ref = lua_ref(L,-1); lua_pop(L,1);
        int gen = host.generation;
        __weak LuauGameViewController *weakHost = host;
        NSURL *url = [NSURL URLWithString:urlText];
        if (!url) { [host callRef:ref args:@[@0]]; return 0; }
        [[NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                LuauGameViewController *strong = weakHost;
                if (!strong || !strong->_L || strong.generation != gen) return;
                lua_State *L2 = strong->_L;
                lua_rawgeti(L2, LUA_REGISTRYINDEX, ref);
                lua_pushboolean(L2, err == nil && data != nil);
                NSString *body = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
                lua_pushstring(L2, [body UTF8String] ?: "");
                lua_pushnumber(L2, [(NSHTTPURLResponse *)resp statusCode]);
                if (lua_pcall(L2, 3, 0, 0) != 0) { [strong log:[NSString stringWithUTF8String:lua_tostring(L2,-1) ?: "error"]]; lua_pop(L2,1); }
            });
        }] resume];
        return 0; });
    addFn("httpPost", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *urlText = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *bodyText = [NSString stringWithUTF8String:luaL_optstring(L,2,"")];
        lua_pushvalue(L,3); int ref = lua_ref(L,-1); lua_pop(L,1);
        int gen = host.generation;
        __weak LuauGameViewController *weakHost = host;
        NSURL *url = [NSURL URLWithString:urlText];
        if (!url) return 0;
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        req.HTTPMethod = @"POST";
        req.HTTPBody = [bodyText dataUsingEncoding:NSUTF8StringEncoding];
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                LuauGameViewController *strong = weakHost;
                if (!strong || !strong->_L || strong.generation != gen) return;
                lua_State *L2 = strong->_L;
                lua_rawgeti(L2, LUA_REGISTRYINDEX, ref);
                lua_pushboolean(L2, err == nil && data != nil);
                NSString *body = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
                lua_pushstring(L2, [body UTF8String] ?: "");
                lua_pushnumber(L2, [(NSHTTPURLResponse *)resp statusCode]);
                if (lua_pcall(L2, 3, 0, 0) != 0) { [strong log:[NSString stringWithUTF8String:lua_tostring(L2,-1) ?: "error"]]; lua_pop(L2,1); }
            });
        }] resume];
        return 0; });
    // ---- device / system ----
    addFn("haptic", [](lua_State *L) -> int {
        NSString *kind = [NSString stringWithUTF8String:luaL_optstring(L,1,"medium")];
        if ([kind isEqual:@"success"] || [kind isEqual:@"warning"] || [kind isEqual:@"error"]) {
            UINotificationFeedbackGenerator *g = [UINotificationFeedbackGenerator new]; [g prepare];
            [g notificationOccurred:[kind isEqual:@"success"] ? UINotificationFeedbackTypeSuccess : [kind isEqual:@"warning"] ? UINotificationFeedbackTypeWarning : UINotificationFeedbackTypeError];
        } else if ([kind isEqual:@"selection"]) {
            UISelectionFeedbackGenerator *g = [UISelectionFeedbackGenerator new]; [g prepare]; [g selectionChanged];
        } else {
            UIImpactFeedbackStyle style = [kind isEqual:@"light"] ? UIImpactFeedbackStyleLight : [kind isEqual:@"heavy"] ? UIImpactFeedbackStyleHeavy : UIImpactFeedbackStyleMedium;
            UIImpactFeedbackGenerator *g = [[UIImpactFeedbackGenerator alloc] initWithStyle:style]; [g prepare]; [g impactOccurred];
        }
        return 0; });
    addFn("notify", [](lua_State *L) -> int {
        NSString *title = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *body = [NSString stringWithUTF8String:luaL_optstring(L,2,"")];
        double seconds = MAX(1, luaL_optnumber(L,3,5));
        UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
        [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound completionHandler:^(BOOL granted, NSError *err) {
            if (!granted) return;
            UNMutableNotificationContent *content = [UNMutableNotificationContent new];
            content.title = title; content.body = body; content.sound = UNNotificationSound.defaultSound;
            UNTimeIntervalNotificationTrigger *trigger = [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:seconds repeats:NO];
            UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:NSUUID.UUID.UUIDString content:content trigger:trigger];
            [center addNotificationRequest:req withCompletionHandler:nil];
        }];
        return 0; });
    addFn("cancelNotifications", [](lua_State *L) -> int {
        [UNUserNotificationCenter.currentNotificationCenter removeAllPendingNotificationRequests];
        return 0; });
    addFn("deviceInfo", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        UIDevice *d = UIDevice.currentDevice;
        d.batteryMonitoringEnabled = YES;
        lua_newtable(L);
        lua_pushstring(L, [d.model UTF8String]); lua_setfield(L,-2,"model");
        lua_pushstring(L, [d.systemName UTF8String]); lua_setfield(L,-2,"system");
        lua_pushstring(L, [d.systemVersion UTF8String]); lua_setfield(L,-2,"version");
        lua_pushnumber(L, host.view.bounds.size.width); lua_setfield(L,-2,"screenWidth");
        lua_pushnumber(L, host.view.bounds.size.height); lua_setfield(L,-2,"screenHeight");
        lua_pushnumber(L, UIScreen.mainScreen.scale); lua_setfield(L,-2,"scale");
        lua_pushnumber(L, d.batteryLevel); lua_setfield(L,-2,"battery");
        lua_pushstring(L, [NSLocale.currentLocale.localeIdentifier UTF8String]); lua_setfield(L,-2,"locale");
        return 1; });
    addFn("fps", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushnumber(L, host.currentFPS); return 1; });
    addFn("time", [](lua_State *L) -> int { lua_pushnumber(L, NSDate.date.timeIntervalSince1970); return 1; });
    addFn("date", [](lua_State *L) -> int {
        NSDateComponents *c = [NSCalendar.currentCalendar components:NSCalendarUnitYear|NSCalendarUnitMonth|NSCalendarUnitDay|NSCalendarUnitHour|NSCalendarUnitMinute|NSCalendarUnitSecond fromDate:NSDate.date];
        lua_newtable(L);
        lua_pushnumber(L,c.year); lua_setfield(L,-2,"year");
        lua_pushnumber(L,c.month); lua_setfield(L,-2,"month");
        lua_pushnumber(L,c.day); lua_setfield(L,-2,"day");
        lua_pushnumber(L,c.hour); lua_setfield(L,-2,"hour");
        lua_pushnumber(L,c.minute); lua_setfield(L,-2,"minute");
        lua_pushnumber(L,c.second); lua_setfield(L,-2,"second");
        return 1; });
    addFn("randomInt", [](lua_State *L) -> int {
        int lo = (int)luaL_optnumber(L,1,1), hi = (int)luaL_optnumber(L,2,100);
        if (hi < lo) { int t = lo; lo = hi; hi = t; }
        lua_pushnumber(L, lo + (int)arc4random_uniform((uint32_t)(hi - lo + 1)));
        return 1; });
    addFn("randomFloat", [](lua_State *L) -> int {
        double lo = luaL_optnumber(L,1,0), hi = luaL_optnumber(L,2,1);
        lua_pushnumber(L, lo + (hi - lo) * (arc4random_uniform(1000000) / 1000000.0));
        return 1; });
    addFn("openURL", [](lua_State *L) -> int {
        NSURL *url = [NSURL URLWithString:[NSString stringWithUTF8String:luaL_checkstring(L,1)]];
        if (url) [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
        return 0; });
    addFn("share", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *text = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        UIActivityViewController *ac = [[UIActivityViewController alloc] initWithActivityItems:@[text] applicationActivities:nil];
        ac.popoverPresentationController.sourceView = host.view;
        [host presentViewController:ac animated:YES completion:nil];
        return 0; });
    addFn("clipboard", [](lua_State *L) -> int {
        if (lua_isstring(L,1)) { UIPasteboard.generalPasteboard.string = [NSString stringWithUTF8String:lua_tostring(L,1)]; return 0; }
        lua_pushstring(L, [UIPasteboard.generalPasteboard.string UTF8String] ?: "");
        return 1; });

    // ---- device tools: sensors, location, camera, mic, speech, contacts,
    // calendar, bluetooth, QR, maps, webview, biometrics, battery/network ----
    addFn("onGyro", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        [host setDeviceRef:@"gyro" lua:L index:1];
        if (!host.motionManager) host.motionManager = [CMMotionManager new];
        if (!host.motionManager.gyroAvailable) { [host log:@"الجيروسكوب غير متوفر"]; lua_pushboolean(L,0); return 1; }
        host.motionManager.gyroUpdateInterval = 1.0/30;
        int gen = host.generation; __weak LuauGameViewController *weakHost = host;
        [host.motionManager startGyroUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMGyroData *d, NSError *e){
            LuauGameViewController *strong = weakHost; if (!strong || strong.generation != gen || !d) return;
            [strong callDeviceRef:@"gyro" push:^(lua_State *L2){ lua_pushnumber(L2,d.rotationRate.x); lua_pushnumber(L2,d.rotationRate.y); lua_pushnumber(L2,d.rotationRate.z); } count:3];
        }];
        lua_pushboolean(L,1); return 1; });
    addFn("onAccelerometer", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        [host setDeviceRef:@"accel" lua:L index:1];
        if (!host.motionManager) host.motionManager = [CMMotionManager new];
        if (!host.motionManager.accelerometerAvailable) { lua_pushboolean(L,0); return 1; }
        host.motionManager.accelerometerUpdateInterval = 1.0/30;
        int gen = host.generation; __weak LuauGameViewController *weakHost = host;
        [host.motionManager startAccelerometerUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMAccelerometerData *d, NSError *e){
            LuauGameViewController *strong = weakHost; if (!strong || strong.generation != gen || !d) return;
            [strong callDeviceRef:@"accel" push:^(lua_State *L2){ lua_pushnumber(L2,d.acceleration.x); lua_pushnumber(L2,d.acceleration.y); lua_pushnumber(L2,d.acceleration.z); } count:3];
        }];
        lua_pushboolean(L,1); return 1; });
    addFn("onDeviceMotion", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        [host setDeviceRef:@"motion" lua:L index:1];
        if (!host.motionManager) host.motionManager = [CMMotionManager new];
        if (!host.motionManager.deviceMotionAvailable) { lua_pushboolean(L,0); return 1; }
        host.motionManager.deviceMotionUpdateInterval = 1.0/30;
        int gen = host.generation; __weak LuauGameViewController *weakHost = host;
        [host.motionManager startDeviceMotionUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMDeviceMotion *d, NSError *e){
            LuauGameViewController *strong = weakHost; if (!strong || strong.generation != gen || !d) return;
            [strong callDeviceRef:@"motion" push:^(lua_State *L2){
                lua_newtable(L2);
                lua_pushnumber(L2,d.attitude.pitch); lua_setfield(L2,-2,"pitch");
                lua_pushnumber(L2,d.attitude.roll); lua_setfield(L2,-2,"roll");
                lua_pushnumber(L2,d.attitude.yaw); lua_setfield(L2,-2,"yaw");
                lua_pushnumber(L2,d.gravity.x); lua_setfield(L2,-2,"gravityX");
                lua_pushnumber(L2,d.gravity.y); lua_setfield(L2,-2,"gravityY");
                lua_pushnumber(L2,d.gravity.z); lua_setfield(L2,-2,"gravityZ");
            } count:1];
        }];
        lua_pushboolean(L,1); return 1; });
    addFn("stopSensors", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        [host.motionManager stopGyroUpdates]; [host.motionManager stopAccelerometerUpdates]; [host.motionManager stopDeviceMotionUpdates];
        [host.locationManager stopUpdatingHeading]; return 0; });
    addFn("requestLocation", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        if (lua_isfunction(L,1)) [host setDeviceRef:@"location" lua:L index:1];
        if (!host.locationManager) { host.locationManager = [CLLocationManager new]; host.locationManager.delegate = host; }
        [host.locationManager requestWhenInUseAuthorization];
        [host.locationManager startUpdatingLocation];
        return 0; });
    addFn("getLocation", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        if (!host.lastLocation) { lua_pushnil(L); return 1; }
        lua_newtable(L);
        lua_pushnumber(L,host.lastLocation.coordinate.latitude); lua_setfield(L,-2,"latitude");
        lua_pushnumber(L,host.lastLocation.coordinate.longitude); lua_setfield(L,-2,"longitude");
        lua_pushnumber(L,host.lastLocation.altitude); lua_setfield(L,-2,"altitude");
        lua_pushnumber(L,host.lastLocation.horizontalAccuracy); lua_setfield(L,-2,"accuracy");
        lua_pushnumber(L,host.lastLocation.speed); lua_setfield(L,-2,"speed");
        return 1; });
    addFn("onCompass", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        [host setDeviceRef:@"compass" lua:L index:1];
        if (!host.locationManager) { host.locationManager = [CLLocationManager new]; host.locationManager.delegate = host; }
        [host.locationManager requestWhenInUseAuthorization];
        if ([CLLocationManager headingAvailable]) [host.locationManager startUpdatingHeading];
        else [host log:@"البوصلة غير متوفرة"];
        return 0; });
    addFn("compassHeading", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushnumber(L, host.lastHeading); return 1; });
    addFn("pickPhoto", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *source = [NSString stringWithUTF8String:luaL_optstring(L,1,"library")];
        if (lua_isfunction(L,2)) [host setDeviceRef:@"photo" lua:L index:2];
        UIImagePickerController *picker = [UIImagePickerController new];
        picker.delegate = host;
        picker.sourceType = [source isEqual:@"camera"] && [UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeCamera]
            ? UIImagePickerControllerSourceTypeCamera : UIImagePickerControllerSourceTypePhotoLibrary;
        [host presentViewController:picker animated:YES completion:nil];
        return 0; });
    addFn("recordStart", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_optstring(L,1,"recording.m4a")];
        NSString *path = LGSafePath(LGDocumentsDir(), rel);
        if (!path) { lua_pushboolean(L,0); return 1; }
        AVAudioSession *session = AVAudioSession.sharedInstance;
        [session setCategory:AVAudioSessionCategoryPlayAndRecord error:nil];
        [session setActive:YES error:nil];
        int gen = host.generation; __weak LuauGameViewController *weakHost = host;
        [session requestRecordPermission:^(BOOL granted){
            dispatch_async(dispatch_get_main_queue(), ^{
                LuauGameViewController *strong = weakHost; if (!strong || strong.generation != gen) return;
                if (!granted) { [strong log:@"إذن الميكروفون مرفوض"]; return; }
                NSDictionary *settings = @{AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @44100, AVNumberOfChannelsKey: @1, AVEncoderAudioQualityKey: @(AVAudioQualityHigh)};
                strong.audioRecorder = [[AVAudioRecorder alloc] initWithURL:[NSURL fileURLWithPath:path] settings:settings error:nil];
                [strong.audioRecorder record];
            });
        }];
        lua_pushstring(L, [rel UTF8String]); return 1; });
    addFn("recordStop", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *path = host.audioRecorder.url.path ?: @"";
        [host.audioRecorder stop]; host.audioRecorder = nil;
        lua_pushstring(L, [path.lastPathComponent UTF8String] ?: ""); return 1; });
    addFn("playRecording", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_optstring(L,1,"recording.m4a")];
        NSString *path = LGSafePath(LGDocumentsDir(), rel);
        AVAudioPlayer *player = path ? [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] error:nil] : nil;
        if (!player) { lua_pushboolean(L,0); return 1; }
        [AVAudioSession.sharedInstance setCategory:AVAudioSessionCategoryPlayback error:nil];
        host.players[rel] = player; [player play];
        lua_pushboolean(L,1); return 1; });
    addFn("speak", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *text = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        if (!host.speechSynth) host.speechSynth = [AVSpeechSynthesizer new];
        AVSpeechUtterance *u = [AVSpeechUtterance speechUtteranceWithString:text];
        u.voice = [AVSpeechSynthesisVoice voiceWithLanguage:[NSString stringWithUTF8String:luaL_optstring(L,2,"ar-SA")]];
        u.rate = luaL_optnumber(L,3,AVSpeechUtteranceDefaultSpeechRate);
        [host.speechSynth speakUtterance:u];
        return 0; });
    addFn("stopSpeak", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        [host.speechSynth stopSpeakingAtBoundary:AVSpeechBoundaryImmediate]; return 0; });
    addFn("contacts", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        if (lua_isfunction(L,1)) [host setDeviceRef:@"contacts" lua:L index:1];
        int gen = host.generation; __weak LuauGameViewController *weakHost = host;
        CNContactStore *store = [CNContactStore new];
        [store requestAccessForEntityType:CNEntityTypeContacts completionHandler:^(BOOL granted, NSError *err){
            dispatch_async(dispatch_get_main_queue(), ^{
                LuauGameViewController *strong = weakHost; if (!strong || strong.generation != gen) return;
                if (!granted) { [strong callDeviceRef:@"contacts" push:^(lua_State *L2){ lua_pushboolean(L2,0); lua_newtable(L2); } count:2]; return; }
                NSArray *keys = @[CNContactGivenNameKey, CNContactFamilyNameKey, CNContactPhoneNumbersKey];
                CNContactFetchRequest *req = [[CNContactFetchRequest alloc] initWithKeysToFetch:keys];
                NSMutableArray *out = [NSMutableArray array];
                [store enumerateContactsWithFetchRequest:req error:nil usingBlock:^(CNContact *c, BOOL *stop){
                    NSString *phone = c.phoneNumbers.firstObject.value.stringValue ?: @"";
                    [out addObject:@{@"name": [NSString stringWithFormat:@"%@ %@", c.givenName ?: @"", c.familyName ?: @""], @"phone": phone}];
                    if (out.count >= 200) *stop = YES;
                }];
                [strong callDeviceRef:@"contacts" push:^(lua_State *L2){ lua_pushboolean(L2,1); LGPushObject(L2, out, 0); } count:2];
            });
        }];
        return 0; });
    addFn("calendarEvents", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        if (lua_isfunction(L,1)) [host setDeviceRef:@"calendar" lua:L index:1];
        int gen = host.generation; __weak LuauGameViewController *weakHost = host;
        EKEventStore *store = [EKEventStore new];
        void (^fetch)(BOOL) = ^(BOOL granted){
            dispatch_async(dispatch_get_main_queue(), ^{
                LuauGameViewController *strong = weakHost; if (!strong || strong.generation != gen) return;
                if (!granted) { [strong callDeviceRef:@"calendar" push:^(lua_State *L2){ lua_pushboolean(L2,0); lua_newtable(L2); } count:2]; return; }
                NSPredicate *pred = [store predicateForEventsWithStartDate:NSDate.date endDate:[NSDate dateWithTimeIntervalSinceNow:30*24*3600] calendars:nil];
                NSMutableArray *out = [NSMutableArray array];
                for (EKEvent *e in [store eventsMatchingPredicate:pred])
                    [out addObject:@{@"title": e.title ?: @"", @"start": @(e.startDate.timeIntervalSince1970), @"end": @(e.endDate.timeIntervalSince1970)}];
                [strong callDeviceRef:@"calendar" push:^(lua_State *L2){ lua_pushboolean(L2,1); LGPushObject(L2, out, 0); } count:2];
            });
        };
        [store requestAccessToEntityType:EKEntityTypeEvent completion:^(BOOL g, NSError *e){ fetch(g); }];
        return 0; });
    addFn("addCalendarEvent", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *title = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        double start = luaL_optnumber(L,2,NSDate.date.timeIntervalSince1970 + 3600);
        double dur = luaL_optnumber(L,3,3600);
        if (lua_isfunction(L,4)) [host setDeviceRef:@"calendarAdd" lua:L index:4];
        int gen = host.generation; __weak LuauGameViewController *weakHost = host;
        EKEventStore *store = [EKEventStore new];
        void (^add)(BOOL) = ^(BOOL granted){
            dispatch_async(dispatch_get_main_queue(), ^{
                LuauGameViewController *strong = weakHost; if (!strong || strong.generation != gen) return;
                BOOL ok = NO;
                if (granted) {
                    EKEvent *e = [EKEvent eventWithEventStore:store];
                    e.title = title; e.startDate = [NSDate dateWithTimeIntervalSince1970:start];
                    e.endDate = [NSDate dateWithTimeIntervalSince1970:start + dur];
                    e.calendar = store.defaultCalendarForNewEvents;
                    ok = [store saveEvent:e span:EKSpanThisEvent error:nil];
                }
                [strong callDeviceRef:@"calendarAdd" push:^(lua_State *L2){ lua_pushboolean(L2,ok); } count:1];
            });
        };
        [store requestAccessToEntityType:EKEntityTypeEvent completion:^(BOOL g, NSError *e){ add(g); }];
        return 0; });
    addFn("bluetoothScan", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        if (lua_isfunction(L,1)) [host setDeviceRef:@"bluetooth" lua:L index:1];
        if (!host.bluetoothManager) host.bluetoothManager = [[CBCentralManager alloc] initWithDelegate:host queue:dispatch_get_main_queue()];
        else if (host.bluetoothManager.state == CBManagerStatePoweredOn) [host.bluetoothManager scanForPeripheralsWithServices:nil options:@{CBCentralManagerScanOptionAllowDuplicatesKey: @NO}];
        return 0; });
    addFn("bluetoothStop", [](lua_State *L) -> int { LuauGameViewController *host = gHost; [host.bluetoothManager stopScan]; return 0; });
    addFn("nfcAvailable", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        [host log:@"NFC يحتاج استحقاق خاص من Apple وغير مفعّل في التطبيقات المولّدة"];
        lua_pushboolean(L,0); lua_pushstring(L,"NFC requires a special Apple entitlement"); return 2; });
    addFn("qrGenerate", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *text = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *key = [NSString stringWithUTF8String:luaL_optstring(L,2,"qr")];
        CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
        [filter setValue:[text dataUsingEncoding:NSUTF8StringEncoding] forKey:@"inputMessage"];
        [filter setValue:@"M" forKey:@"inputCorrectionLevel"];
        CIImage *ci = filter.outputImage;
        if (!ci) { lua_pushboolean(L,0); return 1; }
        CIImage *scaled = [ci imageByApplyingTransform:CGAffineTransformMakeScale(10,10)];
        CGImageRef cg = [[CIContext context] createCGImage:scaled fromRect:scaled.extent];
        UIImage *img = [UIImage imageWithCGImage:cg]; CGImageRelease(cg);
        [host.uiElements[key] removeFromSuperview];
        UIImageView *iv = [[UIImageView alloc] initWithImage:img];
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.backgroundColor = UIColor.whiteColor;
        iv.frame = CGRectMake(luaL_optnumber(L,3,60), luaL_optnumber(L,4,160), luaL_optnumber(L,5,220), luaL_optnumber(L,5,220));
        host.uiElements[key] = iv; [host.uiViews addObject:iv]; [host.view addSubview:iv];
        NSString *path = [LGDocumentsDir() stringByAppendingPathComponent:@"qr.png"];
        [UIImagePNGRepresentation(img) writeToFile:path atomically:YES];
        lua_pushboolean(L,1); return 1; });
    addFn("qrScan", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        if (lua_isfunction(L,1)) [host setDeviceRef:@"qr" lua:L index:1];
        AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
        NSError *err = nil;
        AVCaptureDeviceInput *input = device ? [AVCaptureDeviceInput deviceInputWithDevice:device error:&err] : nil;
        if (!input) { [host log:@"الكاميرا غير متوفرة لمسح QR"]; lua_pushboolean(L,0); return 1; }
        host.qrSession = [AVCaptureSession new];
        [host.qrSession addInput:input];
        AVCaptureMetadataOutput *output = [AVCaptureMetadataOutput new];
        [host.qrSession addOutput:output];
        [output setMetadataObjectsDelegate:host queue:dispatch_get_main_queue()];
        output.metadataObjectTypes = @[AVMetadataObjectTypeQRCode];
        AVCaptureVideoPreviewLayer *layer = [AVCaptureVideoPreviewLayer layerWithSession:host.qrSession];
        layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
        host.qrOverlay = [[UIView alloc] initWithFrame:host.view.bounds];
        layer.frame = host.qrOverlay.bounds;
        [host.qrOverlay.layer addSublayer:layer];
        UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
        [close setTitle:@"إغلاق" forState:UIControlStateNormal];
        close.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.6];
        [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        close.layer.cornerRadius = 12;
        close.frame = CGRectMake(host.view.bounds.size.width - 110, 60, 90, 44);
        [close addTarget:host action:@selector(closeQR) forControlEvents:UIControlEventTouchUpInside];
        [host.qrOverlay addSubview:close];
        [host.view addSubview:host.qrOverlay];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{ [host.qrSession startRunning]; });
        lua_pushboolean(L,1); return 1; });
    addFn("map", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_optstring(L,5,"map")];
        [host.uiElements[key] removeFromSuperview];
        MKMapView *map = [MKMapView new];
        map.delegate = host; map.showsUserLocation = YES;
        double lat = luaL_optnumber(L,1,31.99), lon = luaL_optnumber(L,2,44.33), span = luaL_optnumber(L,3,0.05);
        [map setRegion:MKCoordinateRegionMake(CLLocationCoordinate2DMake(lat,lon), MKCoordinateSpanMake(span,span)) animated:NO];
        if (lua_isstring(L,4)) {
            MKPointAnnotation *pin = [MKPointAnnotation new];
            pin.coordinate = CLLocationCoordinate2DMake(lat,lon);
            pin.title = [NSString stringWithUTF8String:lua_tostring(L,4)];
            [map addAnnotation:pin];
        }
        map.frame = CGRectMake(16, 120, host.view.bounds.size.width - 32, 320);
        map.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        map.layer.cornerRadius = 14; map.clipsToBounds = YES;
        host.uiElements[key] = map; [host.uiViews addObject:map]; [host.view addSubview:map];
        return 0; });
    addFn("webview", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *urlText = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *key = [NSString stringWithUTF8String:luaL_optstring(L,2,"web")];
        [host.uiElements[key] removeFromSuperview];
        Class webClass = NSClassFromString(@"WKWebView");
        if (!webClass) { [host log:@"WebKit غير متاح على هذا الجهاز"]; return 0; }
        UIView *web = [[webClass alloc] initWithFrame:CGRectMake(0, 80, host.view.bounds.size.width, host.view.bounds.size.height - 80)];
        web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        NSURL *url = [NSURL URLWithString:urlText];
        if (url) [web performSelector:@selector(loadRequest:) withObject:[NSURLRequest requestWithURL:url]];
        else [web performSelector:@selector(loadHTMLString:baseURL:) withObject:urlText withObject:nil];
        host.uiElements[key] = web; [host.uiViews addObject:web]; [host.view addSubview:web];
        return 0; });
    addFn("biometrics", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *reason = [NSString stringWithUTF8String:luaL_optstring(L,1,"تحقق من هويتك")];
        if (lua_isfunction(L,2)) [host setDeviceRef:@"biometrics" lua:L index:2];
        int gen = host.generation; __weak LuauGameViewController *weakHost = host;
        LAContext *ctx = [LAContext new];
        NSError *err = nil;
        if (![ctx canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics error:&err]) {
            [host callDeviceRef:@"biometrics" push:^(lua_State *L2){ lua_pushboolean(L2,0); lua_pushstring(L2,"unavailable"); } count:2];
            return 0;
        }
        [ctx evaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics localizedReason:reason reply:^(BOOL success, NSError *e){
            dispatch_async(dispatch_get_main_queue(), ^{
                LuauGameViewController *strong = weakHost; if (!strong || strong.generation != gen) return;
                NSString *kind = ctx.biometryType == LABiometryTypeFaceID ? @"faceid" : ctx.biometryType == LABiometryTypeTouchID ? @"touchid" : @"none";
                [strong callDeviceRef:@"biometrics" push:^(lua_State *L2){ lua_pushboolean(L2,success); lua_pushstring(L2,[kind UTF8String]); } count:2];
            });
        }];
        return 0; });
    addFn("battery", [](lua_State *L) -> int {
        UIDevice *d = UIDevice.currentDevice; d.batteryMonitoringEnabled = YES;
        lua_newtable(L);
        lua_pushnumber(L, d.batteryLevel); lua_setfield(L,-2,"level");
        lua_pushboolean(L, d.batteryState == UIDeviceBatteryStateCharging || d.batteryState == UIDeviceBatteryStateFull); lua_setfield(L,-2,"charging");
        return 1; });
    addFn("networkStatus", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        lua_pushstring(L, [host.networkStatus UTF8String] ?: "unknown"); return 1; });
    addFn("onNetworkChange", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        [host setDeviceRef:@"network" lua:L index:1]; return 0; });
    addFn("orientation", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        BOOL landscape = host.view.bounds.size.width > host.view.bounds.size.height;
        lua_pushstring(L, landscape ? "landscape" : "portrait"); return 1; });
    addFn("onOrientationChange", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        [host setDeviceRef:@"orientation" lua:L index:1]; return 0; });
    addFn("safeArea", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        UIEdgeInsets i = host.view.safeAreaInsets;
        lua_newtable(L);
        lua_pushnumber(L,i.top); lua_setfield(L,-2,"top");
        lua_pushnumber(L,i.bottom); lua_setfield(L,-2,"bottom");
        lua_pushnumber(L,i.left); lua_setfield(L,-2,"left");
        lua_pushnumber(L,i.right); lua_setfield(L,-2,"right");
        return 1; });
    addFn("onKeyboardShow", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        [host setDeviceRef:@"keyboardShow" lua:L index:1]; return 0; });
    addFn("onKeyboardHide", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        [host setDeviceRef:@"keyboardHide" lua:L index:1]; return 0; });
    addFn("shareFile", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *path = LGSafePath(LGDocumentsDir(), rel) ?: LGSafePath(host.projectPath, rel);
        if (!path || ![NSFileManager.defaultManager fileExistsAtPath:path]) { lua_pushboolean(L,0); return 1; }
        UIActivityViewController *ac = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
        ac.popoverPresentationController.sourceView = host.view;
        [host presentViewController:ac animated:YES completion:nil];
        lua_pushboolean(L,1); return 1; });

    // ---- clock / time scale ----
    addFn("setTimeScale", [](lua_State *L) -> int { LuauGameViewController *host = gHost; host.timeScale = MAX(0, MIN(10, lua_tonumber(L,1))); return 0; });
    addFn("getTimeScale", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushnumber(L, host.timeScale); return 1; });
    addFn("elapsedTime", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushnumber(L, host.elapsed); return 1; });
    addFn("frameCount", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushnumber(L, (double)host.frameCount); return 1; });
    addFn("resetClock", [](lua_State *L) -> int { LuauGameViewController *host = gHost; host.elapsed = 0; host.frameCount = 0; return 0; });
    addFn("pauseGame", [](lua_State *L) -> int { LuauGameViewController *host = gHost; [host setPaused:YES]; return 0; });
    addFn("resumeGame", [](lua_State *L) -> int { LuauGameViewController *host = gHost; [host setPaused:NO]; return 0; });
    addFn("isPaused", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushboolean(L, host.pausedGame); return 1; });
    // ---- camera extras ----
    addFn("cameraGetRotation", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNVector3 e = host.cameraNode.eulerAngles;
        lua_pushnumber(L, e.y); lua_pushnumber(L, e.x); return 2; });
    addFn("cameraMove", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNVector3 p = host.cameraNode.position;
        host.cameraNode.position = SCNVector3Make(p.x + lua_tonumber(L,1), p.y + lua_tonumber(L,2), p.z + lua_tonumber(L,3));
        return 0; });
    addFn("cameraLookAt", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        LGLookAtWorldUp(host.cameraNode, SCNVector3Make(lua_tonumber(L,1), lua_tonumber(L,2), lua_tonumber(L,3)));
        return 0; });
    addFn("cameraNearFar", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        host.cameraNode.camera.zNear = MAX(0.001, lua_tonumber(L,1));
        host.cameraNode.camera.zFar = MAX(host.cameraNode.camera.zNear + 0.1, lua_tonumber(L,2));
        return 0; });
    addFn("cameraClip", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        lua_pushnumber(L, host.cameraNode.camera.zNear); lua_pushnumber(L, host.cameraNode.camera.zFar); return 2; });
    addFn("cameraForward", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNMatrix4 m = host.cameraNode.presentationNode.worldTransform;
        lua_pushnumber(L, -m.m31); lua_pushnumber(L, -m.m32); lua_pushnumber(L, -m.m33); return 3; });
    addFn("worldToScreen", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNVector3 p = [host.sceneView projectPoint:SCNVector3Make(lua_tonumber(L,1), lua_tonumber(L,2), lua_tonumber(L,3))];
        lua_pushnumber(L, p.x); lua_pushnumber(L, p.y); lua_pushnumber(L, p.z); return 3; });
    addFn("screenToWorld", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        SCNVector3 p = [host.sceneView unprojectPoint:SCNVector3Make(lua_tonumber(L,1), lua_tonumber(L,2), luaL_optnumber(L,3,0.5))];
        lua_pushnumber(L, p.x); lua_pushnumber(L, p.y); lua_pushnumber(L, p.z); return 3; });
    addFn("screenshot", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_optstring(L,1,"screenshot.png")];
        NSString *path = LGSafePath(LGDocumentsDir(), rel);
        UIImage *img = [host.sceneView snapshot];
        BOOL ok = path && img && [UIImagePNGRepresentation(img) writeToFile:path atomically:YES];
        if (!ok) [host log:@"تعذر حفظ لقطة الشاشة"];
        lua_pushboolean(L, ok); lua_pushstring(L, ok ? [rel UTF8String] : ""); return 2; });
    // ---- scene management ----
    addFn("clearScene", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        if (!host.retiredNodes) host.retiredNodes = [NSMutableSet set];
        for (SCNNode *n in host.luaNodes) { [n removeFromParentNode]; [host.retiredNodes addObject:n]; }
        [host.luaNodes removeAllObjects];
        host.followNode = nil;
        return 0; });
    addFn("destroyAll", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        if (!host.retiredNodes) host.retiredNodes = [NSMutableSet set];
        for (SCNNode *n in host.luaNodes) { [n removeAllActions]; [n removeAllParticleSystems]; [n removeFromParentNode]; [host.retiredNodes addObject:n]; }
        [host.luaNodes removeAllObjects];
        host.followNode = nil;
        for (UIView *v in host.uiViews) [v removeFromSuperview];
        [host.uiViews removeAllObjects]; [host.uiElements removeAllObjects]; [host.uiRefs removeAllObjects]; [host.uiLabels removeAllObjects];
        for (AVAudioPlayer *pl in host.players.allValues) [pl stop];
        [host.players removeAllObjects];
        [host.tonePlayer stop];
        return 0; });
    addFn("listNodes", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        lua_newtable(L);
        int i = 1;
        for (SCNNode *n in host.luaNodes) { lua_pushstring(L, [n.name UTF8String] ?: ""); lua_rawseti(L, -2, i++); }
        return 1; });
    addFn("getAllNodes", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        lua_newtable(L);
        int i = 1;
        for (SCNNode *n in [host.luaNodes copy]) { [host pushNode:L node:n]; lua_rawseti(L, -2, i++); }
        return 1; });
    addFn("physicsPause", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        BOOL pause = lua_toboolean(L,1);
        if (pause && !host.physicsPausedFlag) {
            host.physicsSpeedBeforePause = host.scene.physicsWorld.speed;
            host.scene.physicsWorld.speed = 0;
        } else if (!pause && host.physicsPausedFlag) {
            host.scene.physicsWorld.speed = host.physicsSpeedBeforePause;
        }
        host.physicsPausedFlag = pause;
        return 0; });
    addFn("physicsPaused", [](lua_State *L) -> int { LuauGameViewController *host = gHost; lua_pushboolean(L, host.physicsPausedFlag); return 1; });
    // ---- files extras (Documents/LuauGame, safe paths) ----
    addFn("copyFile", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *srcRel = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *src = LGSafePath(LGDocumentsDir(), srcRel) ?: LGSafePath(host.projectPath, srcRel);
        NSString *dst = LGSafePath(LGDocumentsDir(), [NSString stringWithUTF8String:luaL_checkstring(L,2)]);
        if (!src || !dst) { lua_pushboolean(L,0); return 1; }
        [NSFileManager.defaultManager createDirectoryAtPath:dst.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        [NSFileManager.defaultManager removeItemAtPath:dst error:nil];
        lua_pushboolean(L, [NSFileManager.defaultManager copyItemAtPath:src toPath:dst error:nil]);
        return 1; });
    addFn("moveFile", [](lua_State *L) -> int {
        NSString *src = LGSafePath(LGDocumentsDir(), [NSString stringWithUTF8String:luaL_checkstring(L,1)]);
        NSString *dst = LGSafePath(LGDocumentsDir(), [NSString stringWithUTF8String:luaL_checkstring(L,2)]);
        if (!src || !dst) { lua_pushboolean(L,0); return 1; }
        [NSFileManager.defaultManager createDirectoryAtPath:dst.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        [NSFileManager.defaultManager removeItemAtPath:dst error:nil];
        lua_pushboolean(L, [NSFileManager.defaultManager moveItemAtPath:src toPath:dst error:nil]);
        return 1; });
    addFn("createFolder", [](lua_State *L) -> int {
        NSString *path = LGSafePath(LGDocumentsDir(), [NSString stringWithUTF8String:luaL_checkstring(L,1)]);
        lua_pushboolean(L, path && [NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil]);
        return 1; });
    addFn("fileSize", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *path = LGSafePath(LGDocumentsDir(), rel) ?: LGSafePath(host.projectPath, rel);
        NSDictionary *attrs = path ? [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil] : nil;
        lua_pushnumber(L, attrs ? (double)[attrs fileSize] : -1);
        return 1; });
    addFn("folderExists", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *path = LGSafePath(LGDocumentsDir(), rel) ?: LGSafePath(host.projectPath, rel);
        BOOL isDir = NO;
        lua_pushboolean(L, path && [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] && isDir);
        return 1; });
    // ---- save extras ----
    addFn("removeSave", [](lua_State *L) -> int {
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        [NSUserDefaults.standardUserDefaults removeObjectForKey:[@"luau." stringByAppendingString:key]];
        [NSUserDefaults.standardUserDefaults removeObjectForKey:[@"luau.json." stringByAppendingString:key]];
        return 0; });
    addFn("clearSaves", [](lua_State *L) -> int {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        for (NSString *key in defaults.dictionaryRepresentation.allKeys)
            if ([key hasPrefix:@"luau."]) [defaults removeObjectForKey:key];
        return 0; });
    addFn("hasSave", [](lua_State *L) -> int {
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        lua_pushboolean(L, [NSUserDefaults.standardUserDefaults objectForKey:[@"luau." stringByAppendingString:key]] != nil ||
                           [NSUserDefaults.standardUserDefaults objectForKey:[@"luau.json." stringByAppendingString:key]] != nil);
        return 1; });
    // ---- text / encoding / ids ----
    addFn("base64Encode", [](lua_State *L) -> int {
        NSString *text = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        lua_pushstring(L, [[[text dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0] UTF8String] ?: "");
        return 1; });
    addFn("base64Decode", [](lua_State *L) -> int {
        NSString *text = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSData *data = [[NSData alloc] initWithBase64EncodedString:text options:NSDataBase64DecodingIgnoreUnknownCharacters];
        NSString *out = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (out) lua_pushstring(L, [out UTF8String]); else lua_pushnil(L);
        return 1; });
    addFn("urlEncode", [](lua_State *L) -> int {
        NSString *text = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        lua_pushstring(L, [[text stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet] UTF8String] ?: "");
        return 1; });
    addFn("urlDecode", [](lua_State *L) -> int {
        NSString *text = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        lua_pushstring(L, [[text stringByRemovingPercentEncoding] UTF8String] ?: "");
        return 1; });
    addFn("hashSHA256", [](lua_State *L) -> int {
        NSString *text = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
        NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
        for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
        lua_pushstring(L, [hex UTF8String]);
        return 1; });
    addFn("uuid", [](lua_State *L) -> int { lua_pushstring(L, [NSUUID.UUID.UUIDString UTF8String]); return 1; });
    addFn("timestamp", [](lua_State *L) -> int { lua_pushnumber(L, floor(NSDate.date.timeIntervalSince1970 * 1000)); return 1; });
    addFn("stringSplit", [](lua_State *L) -> int {
        NSString *text = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *sep = [NSString stringWithUTF8String:luaL_optstring(L,2,",")];
        NSArray<NSString *> *parts = sep.length ? [text componentsSeparatedByString:sep] : @[text];
        lua_newtable(L);
        int i = 1;
        for (NSString *part in parts) { lua_pushstring(L, [part UTF8String]); lua_rawseti(L, -2, i++); }
        return 1; });
    // ---- device extras ----
    addFn("setBrightness", [](lua_State *L) -> int { UIScreen.mainScreen.brightness = MAX(0, MIN(1, lua_tonumber(L,1))); return 0; });
    addFn("getBrightness", [](lua_State *L) -> int { lua_pushnumber(L, UIScreen.mainScreen.brightness); return 1; });
    addFn("flashlight", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        BOOL on = lua_toboolean(L,1);
        AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
        if (!device || !device.hasTorch || !device.isTorchAvailable) {
            [host log:@"الفلاش غير متوفر على هذا الجهاز"];
            lua_pushboolean(L,0); return 1;
        }
        NSError *err = nil;
        if (![device lockForConfiguration:&err]) { lua_pushboolean(L,0); return 1; }
        BOOL ok = YES;
        if (on) ok = [device setTorchModeOnWithLevel:MAX(0.01, MIN(1, luaL_optnumber(L,2,1))) error:&err];
        else device.torchMode = AVCaptureTorchModeOff;
        [device unlockForConfiguration];
        lua_pushboolean(L, ok); return 1; });
    addFn("keepScreenOn", [](lua_State *L) -> int { UIApplication.sharedApplication.idleTimerDisabled = lua_toboolean(L,1); return 0; });
    addFn("deviceModel", [](lua_State *L) -> int { lua_pushstring(L, [UIDevice.currentDevice.model UTF8String] ?: ""); return 1; });
    addFn("systemVersion", [](lua_State *L) -> int { lua_pushstring(L, [UIDevice.currentDevice.systemVersion UTF8String] ?: ""); return 1; });
    addFn("batteryLevel", [](lua_State *L) -> int {
        UIDevice.currentDevice.batteryMonitoringEnabled = YES;
        lua_pushnumber(L, UIDevice.currentDevice.batteryLevel); return 1; });
    addFn("isCharging", [](lua_State *L) -> int {
        UIDevice.currentDevice.batteryMonitoringEnabled = YES;
        UIDeviceBatteryState state = UIDevice.currentDevice.batteryState;
        lua_pushboolean(L, state == UIDeviceBatteryStateCharging || state == UIDeviceBatteryStateFull); return 1; });
    addFn("hapticImpact", [](lua_State *L) -> int {
        UIImpactFeedbackGenerator *g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
        [g prepare];
        [g impactOccurredWithIntensity:MAX(0, MIN(1, luaL_optnumber(L,1,0.7)))];
        return 0; });
    // ---- tone (synthesised, no file needed) ----
    addFn("playTone", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        double freq = MAX(20, MIN(20000, luaL_optnumber(L,1,440)));
        double dur = MAX(0.01, MIN(10, luaL_optnumber(L,2,0.5)));
        double vol = MAX(0, MIN(1, luaL_optnumber(L,3,0.5)));
        if (!host.toneEngine) {
            host.toneEngine = [AVAudioEngine new];
            host.tonePlayer = [AVAudioPlayerNode new];
            [host.toneEngine attachNode:host.tonePlayer];
            [host.toneEngine connect:host.tonePlayer to:host.toneEngine.mainMixerNode format:nil];
        }
        [AVAudioSession.sharedInstance setCategory:AVAudioSessionCategoryPlayback error:nil];
        [AVAudioSession.sharedInstance setActive:YES error:nil];
        AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100 channels:1];
        AVAudioFrameCount frames = (AVAudioFrameCount)(44100 * dur);
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
        if (!buffer) { lua_pushboolean(L,0); return 1; }
        buffer.frameLength = frames;
        float *channel = buffer.floatChannelData[0];
        for (AVAudioFrameCount i = 0; i < frames; i++) {
            double t = i / 44100.0;
            double env = MIN(1, MIN(t, dur - t) / 0.005); // 5ms fade, no click
            channel[i] = (float)(vol * env * sin(2 * M_PI * freq * t));
        }
        NSError *err = nil;
        if (!host.toneEngine.isRunning && ![host.toneEngine startAndReturnError:&err]) {
            [host log:[NSString stringWithFormat:@"تعذر تشغيل النغمة: %@", err.localizedDescription ?: @""]];
            lua_pushboolean(L,0); return 1;
        }
        [host.tonePlayer stop];
        [host.tonePlayer scheduleBuffer:buffer atTime:nil options:AVAudioPlayerNodeBufferInterrupts completionHandler:nil];
        [host.tonePlayer play];
        lua_pushboolean(L,1); return 1; });
    addFn("stopTone", [](lua_State *L) -> int { LuauGameViewController *host = gHost; [host.tonePlayer stop]; return 0; });
    addFn("musicSeek", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        AVAudioPlayer *player = host.players[[NSString stringWithUTF8String:luaL_checkstring(L,1)]];
        if (!player) { lua_pushboolean(L,0); return 1; }
        player.currentTime = MAX(0, MIN(player.duration, lua_tonumber(L,2)));
        lua_pushboolean(L,1); return 1; });
    addFn("musicPosition", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        AVAudioPlayer *player = host.players[[NSString stringWithUTF8String:luaL_checkstring(L,1)]];
        lua_pushnumber(L, player ? player.currentTime : 0);
        lua_pushnumber(L, player ? player.duration : 0);
        return 2; });
    // ---- UI extras ----
    addFn("uiSetText", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *text = [NSString stringWithUTF8String:luaL_checkstring(L,2)];
        UIView *v = host.uiElements[key];
        if ([v isKindOfClass:UILabel.class]) ((UILabel *)v).text = text;
        else if ([v isKindOfClass:UIButton.class]) [(UIButton *)v setTitle:text forState:UIControlStateNormal];
        else if ([v isKindOfClass:UITextField.class]) ((UITextField *)v).text = text;
        else if (host.uiLabels[key]) host.uiLabels[key].text = text;
        else { lua_pushboolean(L,0); return 1; }
        lua_pushboolean(L,1); return 1; });
    addFn("uiSetVisible", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        UIView *v = host.uiElements[key] ?: host.uiLabels[key];
        if (!v) { lua_pushboolean(L,0); return 1; }
        v.hidden = !lua_toboolean(L,2);
        lua_pushboolean(L,1); return 1; });
    addFn("uiSetAlpha", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        UIView *v = host.uiElements[key] ?: host.uiLabels[key];
        if (!v) { lua_pushboolean(L,0); return 1; }
        v.alpha = MAX(0, MIN(1, lua_tonumber(L,2)));
        lua_pushboolean(L,1); return 1; });
    addFn("uiMove", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        UIView *v = host.uiElements[key] ?: host.uiLabels[key];
        if (!v) { lua_pushboolean(L,0); return 1; }
        CGRect f = v.frame;
        f.origin = CGPointMake(lua_tonumber(L,2), lua_tonumber(L,3));
        v.frame = f;
        lua_pushboolean(L,1); return 1; });
    addFn("uiSpinner", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        UIActivityIndicatorView *spinner = (UIActivityIndicatorView *)host.uiElements[key];
        if (![spinner isKindOfClass:UIActivityIndicatorView.class]) {
            [host.uiElements[key] removeFromSuperview];
            spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
            spinner.color = UIColor.whiteColor;
            spinner.hidesWhenStopped = YES;
            host.uiElements[key] = spinner; [host.uiViews addObject:spinner]; [host.view addSubview:spinner];
        }
        spinner.center = CGPointMake(luaL_optnumber(L,2,host.view.bounds.size.width / 2), luaL_optnumber(L,3,host.view.bounds.size.height / 2));
        if (lua_isnoneornil(L,4) || lua_toboolean(L,4)) [spinner startAnimating]; else [spinner stopAnimating];
        return 0; });
    addFn("uiSegmented", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        luaL_checktype(L,2,LUA_TTABLE);
        NSMutableArray<NSString *> *items = [NSMutableArray array];
        int count = (int)lua_objlen(L,2);
        for (int i = 1; i <= count; i++) {
            lua_rawgeti(L,2,i);
            [items addObject:[NSString stringWithUTF8String:lua_tostring(L,-1) ?: ""]];
            lua_pop(L,1);
        }
        [host.uiElements[key] removeFromSuperview];
        UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:items];
        seg.selectedSegmentIndex = items.count ? 0 : UISegmentedControlNoSegment;
        seg.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.45];
        seg.frame = CGRectMake(luaL_optnumber(L,3,20), luaL_optnumber(L,4,360), MAX(180.0, items.count * 84.0), 36);
        lua_pushvalue(L,5); int ref = lua_ref(L,-1); lua_pop(L,1);
        seg.tag = ref; host.uiRefs[key] = @(ref);
        [seg addTarget:host action:@selector(uiSegmentedChanged:) forControlEvents:UIControlEventValueChanged];
        host.uiElements[key] = seg; [host.uiViews addObject:seg]; [host.view addSubview:seg];
        return 0; });
    addFn("uiStepper", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *key = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        [host.uiElements[key] removeFromSuperview];
        UIStepper *stepper = [UIStepper new];
        stepper.minimumValue = luaL_optnumber(L,4,0);
        stepper.maximumValue = MAX(stepper.minimumValue + 1, luaL_optnumber(L,5,100));
        stepper.stepValue = MAX(0.001, luaL_optnumber(L,6,1));
        stepper.value = stepper.minimumValue;
        stepper.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.85];
        stepper.layer.cornerRadius = 8;
        stepper.frame = CGRectMake(luaL_optnumber(L,2,20), luaL_optnumber(L,3,410), 94, 32);
        lua_pushvalue(L,7); int ref = lua_ref(L,-1); lua_pop(L,1);
        stepper.tag = ref; host.uiRefs[key] = @(ref);
        [stepper addTarget:host action:@selector(uiStepperChanged:) forControlEvents:UIControlEventValueChanged];
        host.uiElements[key] = stepper; [host.uiViews addObject:stepper]; [host.view addSubview:stepper];
        return 0; });
    addFn("uiGetValue", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        UIView *v = host.uiElements[[NSString stringWithUTF8String:luaL_checkstring(L,1)]];
        if ([v isKindOfClass:UISlider.class]) lua_pushnumber(L, ((UISlider *)v).value);
        else if ([v isKindOfClass:UISwitch.class]) lua_pushboolean(L, ((UISwitch *)v).isOn);
        else if ([v isKindOfClass:UIStepper.class]) lua_pushnumber(L, ((UIStepper *)v).value);
        else if ([v isKindOfClass:UISegmentedControl.class]) lua_pushnumber(L, ((UISegmentedControl *)v).selectedSegmentIndex + 1);
        else if ([v isKindOfClass:UIProgressView.class]) lua_pushnumber(L, ((UIProgressView *)v).progress);
        else if ([v isKindOfClass:UITextField.class]) lua_pushstring(L, [((UITextField *)v).text UTF8String] ?: "");
        else lua_pushnil(L);
        return 1; });
    addFn("confirmAlert", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *title = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *message = [NSString stringWithUTF8String:luaL_optstring(L,2,"")];
        lua_pushvalue(L,3); int ref = lua_ref(L,-1); lua_pop(L,1);
        int gen = host.generation;
        __weak LuauGameViewController *weakHost = host;
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"نعم" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){
            LuauGameViewController *strong = weakHost;
            if (strong && strong.generation == gen) [strong callBoolRef:ref value:YES];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:@"إلغاء" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action){
            LuauGameViewController *strong = weakHost;
            if (strong && strong.generation == gen) [strong callBoolRef:ref value:NO];
        }]];
        [host presentViewController:ac animated:YES completion:nil];
        return 0; });
    addFn("keyboardDismiss", [](lua_State *L) -> int { LuauGameViewController *host = gHost; [host.view endEditing:YES]; return 0; });
    addFn("hudVisible", [](lua_State *L) -> int { LuauGameViewController *host = gHost; host.hudLabel.hidden = !lua_toboolean(L,1); return 0; });
    addFn("joystickReset", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        host.joystickValue = CGPointZero;
        host.joystickKnob.center = CGPointMake(host.joystickSize / 2, host.joystickSize / 2);
        return 0; });

    // ---- Build 94: joystick/button customization + performance (50 tools) ----
    addFn("joystickStyle", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        host.joystickBase.backgroundColor = [LGColor(L,1) colorWithAlphaComponent:luaL_optnumber(L,2,0.16)]; return 0; });
    addFn("joystickSize", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        host.joystickSize = MAX(60, MIN(220, lua_tonumber(L,1)));
        CGRect f = host.joystickBase.frame; f.size = CGSizeMake(host.joystickSize, host.joystickSize);
        host.joystickBase.frame = f; host.joystickBase.layer.cornerRadius = host.joystickSize / 2;
        CGFloat k = host.joystickSize * 0.42;
        host.joystickKnob.frame = CGRectMake(0, 0, k, k); host.joystickKnob.layer.cornerRadius = k / 2;
        host.joystickKnob.center = CGPointMake(host.joystickSize / 2, host.joystickSize / 2); return 0; });
    addFn("joystickPosition", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        host.joystickCustomPosition = YES;
        CGRect f = host.joystickBase.frame; f.origin = CGPointMake(lua_tonumber(L,1), lua_tonumber(L,2));
        host.joystickBase.frame = f; return 0; });
    addFn("joystickDeadzone", [](lua_State *L) -> int { gHost.joystickDeadzone = MAX(0, MIN(0.9, lua_tonumber(L,1))); return 0; });
    addFn("joystickSensitivity", [](lua_State *L) -> int { gHost.joystickSensitivity = MAX(0.1, MIN(4, lua_tonumber(L,1))); return 0; });
    addFn("joystickKnobStyle", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        host.joystickKnob.backgroundColor = [LGColor(L,1) colorWithAlphaComponent:luaL_optnumber(L,2,0.55)]; return 0; });
    addFn("joystickImage", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *path = LGSafePath(host.projectPath, [NSString stringWithUTF8String:luaL_checkstring(L,1)]);
        UIImage *img = path ? [UIImage imageWithContentsOfFile:path] : nil;
        if (img) { host.joystickBase.layer.contents = (id)img.CGImage; host.joystickBase.clipsToBounds = YES; }
        lua_pushboolean(L, img != nil); return 1; });
    addFn("buttonStyle", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        host.buttonColor = LGColor(L,1); host.buttonAlpha = MAX(0, MIN(1, luaL_optnumber(L,2,0.85)));
        host.buttonRadius = MAX(0, luaL_optnumber(L,3,14)); return 0; });
    addFn("buttonSize", [](lua_State *L) -> int { gHost.buttonSize = CGSizeMake(MAX(30,lua_tonumber(L,1)), MAX(24,lua_tonumber(L,2))); return 0; });
    addFn("buttonPosition", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        host.buttonCustomPosition = YES; host.buttonPosition = CGPointMake(lua_tonumber(L,1), lua_tonumber(L,2)); return 0; });
    addFn("buttonImage", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *path = LGSafePath(host.projectPath, [NSString stringWithUTF8String:luaL_checkstring(L,1)]);
        host.buttonImage = path ? [UIImage imageWithContentsOfFile:path] : nil;
        lua_pushboolean(L, host.buttonImage != nil); return 1; });
    addFn("buttonTextStyle", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        host.buttonTextColor = LGColor(L,1); host.buttonFontSize = MAX(9, MIN(40, luaL_optnumber(L,2,17))); return 0; });
    addFn("setQuality", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *q = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        [host applyQuality:[q isEqual:@"low"] ? 0 : [q isEqual:@"medium"] ? 1 : 2]; return 0; });
    addFn("getQuality", [](lua_State *L) -> int { lua_pushstring(L, gHost.qualityLevel == 0 ? "low" : gHost.qualityLevel == 1 ? "medium" : "high"); return 1; });
    addFn("adaptiveQuality", [](lua_State *L) -> int { gHost.adaptiveQuality = lua_toboolean(L,1); return 0; });
    addFn("setTargetFPS", [](lua_State *L) -> int { gHost.targetFPS = MAX(15, MIN(120, (NSInteger)lua_tonumber(L,1))); return 0; });
    addFn("setRenderScale", [](lua_State *L) -> int { gHost.sceneView.contentScaleFactor = MAX(0.5, MIN(4, lua_tonumber(L,1))); return 0; });
    addFn("setShadowQuality", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *q = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        if ([q isEqual:@"off"]) host.sunNode.light.castsShadow = NO;
        else { host.sunNode.light.castsShadow = YES;
            host.sunNode.light.shadowMapSize = [q isEqual:@"low"] ? CGSizeMake(512,512) : [q isEqual:@"medium"] ? CGSizeMake(1024,1024) : CGSizeMake(2048,2048); }
        return 0; });
    addFn("setParticleScale", [](lua_State *L) -> int { gHost.particleScale = MAX(0, MIN(2, lua_tonumber(L,1))); return 0; });
    addFn("thermalState", [](lua_State *L) -> int {
        NSProcessInfoThermalState t = NSProcessInfo.processInfo.thermalState;
        lua_pushstring(L, t == NSProcessInfoThermalStateNominal ? "nominal" : t == NSProcessInfoThermalStateFair ? "fair" : t == NSProcessInfoThermalStateSerious ? "serious" : "critical"); return 1; });
    addFn("performanceStats", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        lua_newtable(L);
        lua_pushnumber(L, host.fps); lua_setfield(L, -2, "fps");
        lua_pushnumber(L, host.luaNodes.count); lua_setfield(L, -2, "nodes");
        lua_pushnumber(L, host.qualityLevel); lua_setfield(L, -2, "quality");
        lua_pushnumber(L, (double)host.frameCount); lua_setfield(L, -2, "frames");
        return 1; });
    addFn("clearNodeCache", [](lua_State *L) -> int { [gHost.nodeCache removeAllObjects]; return 0; });
    addFn("preloadModel", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *path = LGSafePath(host.projectPath, rel);
        SCNScene *s = path ? [SCNScene sceneWithURL:[NSURL fileURLWithPath:path] options:nil error:nil] : nil;
        if (s) host.preloadCache[rel] = s;
        lua_pushboolean(L, s != nil); return 1; });
    addFn("preloadTexture", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *path = LGSafePath(host.projectPath, rel);
        UIImage *img = path ? [UIImage imageWithContentsOfFile:path] : nil;
        if (img) host.preloadCache[rel] = img;
        lua_pushboolean(L, img != nil); return 1; });
    addFn("preloadSound", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        NSString *path = LGSafePath(host.projectPath, rel);
        AVAudioPlayer *p = path ? [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] error:nil] : nil;
        if (p) { [p prepareToPlay]; host.preloadCache[rel] = p; }
        lua_pushboolean(L, p != nil); return 1; });
    addFn("cameraSetSmoothing", [](lua_State *L) -> int { gHost.followSmoothing = MAX(0.01, MIN(1, lua_tonumber(L,1))); return 0; });
    addFn("setAntialiasing", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSInteger n = (NSInteger)lua_tonumber(L,1);
        host.sceneView.antialiasingMode = n >= 4 ? SCNAntialiasingModeMultisampling4X : n >= 2 ? SCNAntialiasingModeMultisampling2X : SCNAntialiasingModeNone; return 0; });
    addFn("setPhysicsSteps", [](lua_State *L) -> int { gHost.scene.physicsWorld.speed = MAX(0.1, MIN(4, lua_tonumber(L,1))); return 0; });
    addFn("pauseParticles", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        [host.scene.rootNode enumerateChildNodesUsingBlock:^(SCNNode *n, BOOL *stop) {
            for (SCNParticleSystem *ps in n.particleSystems) ps.birthRate = 0; }]; return 0; });
    addFn("uiSetCornerRadius", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        UIView *v = host.uiElements[[NSString stringWithUTF8String:luaL_checkstring(L,1)]];
        v.layer.cornerRadius = MAX(0, lua_tonumber(L,2)); v.clipsToBounds = YES; return 0; });
    addFn("uiSetBorder", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        UIView *v = host.uiElements[[NSString stringWithUTF8String:luaL_checkstring(L,1)]];
        v.layer.borderWidth = MAX(0, lua_tonumber(L,2)); v.layer.borderColor = LGColor(L,3).CGColor; return 0; });
    addFn("uiSetShadow", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        UIView *v = host.uiElements[[NSString stringWithUTF8String:luaL_checkstring(L,1)]];
        v.layer.shadowOpacity = MAX(0, MIN(1, luaL_optnumber(L,2,0.3)));
        v.layer.shadowRadius = MAX(0, luaL_optnumber(L,3,8));
        v.layer.shadowOffset = CGSizeMake(0, 3); v.layer.shadowColor = UIColor.blackColor.CGColor; return 0; });
    addFn("uiBringToFront", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        UIView *v = host.uiElements[[NSString stringWithUTF8String:luaL_checkstring(L,1)]];
        if (v) [host.view bringSubviewToFront:v]; return 0; });
    addFn("uiSendToBack", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        UIView *v = host.uiElements[[NSString stringWithUTF8String:luaL_checkstring(L,1)]];
        if (v) [host.view sendSubviewToBack:v]; return 0; });
    addFn("countNodesByName", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *name = [NSString stringWithUTF8String:luaL_checkstring(L,1)]; NSInteger c = 0;
        for (SCNNode *n in host.luaNodes) if ([n.name isEqual:name]) c++;
        lua_pushnumber(L, c); return 1; });
    addFn("vibratePattern", [](lua_State *L) -> int {
        NSInteger count = MAX(1, MIN(10, (NSInteger)luaL_optnumber(L,1,3)));
        for (NSInteger i = 0; i < count; i++)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred]; });
        return 0; });
    addFn("setVolumeAll", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        for (AVAudioPlayer *p in host.players.allValues) p.volume = MAX(0, MIN(1, lua_tonumber(L,1))); return 0; });
    addFn("muteAll", [](lua_State *L) -> int { LuauGameViewController *host = gHost; host.mutedAll = YES;
        for (AVAudioPlayer *p in host.players.allValues) p.volume = 0; return 0; });
    addFn("unmuteAll", [](lua_State *L) -> int { LuauGameViewController *host = gHost; host.mutedAll = NO;
        for (AVAudioPlayer *p in host.players.allValues) p.volume = 0.8; return 0; });
    addFn("isMuted", [](lua_State *L) -> int { lua_pushboolean(L, gHost.mutedAll); return 1; });
    addFn("stopMusic", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        for (NSString *k in [host.players.allKeys copy]) if ([k hasPrefix:@"music"] || host.players[k].numberOfLoops == -1) [host.players[k] stop];
        return 0; });
    addFn("restartGame", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        dispatch_async(dispatch_get_main_queue(), ^{ [host reloadGame]; }); return 0; });
    addFn("getSaveKeys", [](lua_State *L) -> int {
        lua_newtable(L); NSInteger i = 1;
        for (NSString *k in NSUserDefaults.standardUserDefaults.dictionaryRepresentation.allKeys)
            if ([k hasPrefix:@"LuauSave:"]) { lua_pushstring(L, [[k substringFromIndex:9] UTF8String]); lua_rawseti(L, -2, i++); }
        return 1; });
    addFn("setStatusBarHidden", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        host.hudLabel.hidden = lua_toboolean(L,1); [host setNeedsStatusBarAppearanceUpdate]; return 0; });
    addFn("lockOrientation", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *o = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        if (@available(iOS 16.0, *)) {
            UIWindowScene *scene = host.view.window.windowScene;
            if (scene) [scene requestGeometryUpdateWithPreferences:
                [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:
                    [o isEqual:@"landscape"] ? UIInterfaceOrientationMaskLandscape : UIInterfaceOrientationMaskPortrait]
                errorHandler:nil];
        }
        return 0; });
    addFn("getJoystickValue", [](lua_State *L) -> int { lua_pushnumber(L, gHost.joystickValue.x); lua_pushnumber(L, gHost.joystickValue.y); return 2; });
    addFn("setJoystickVisible", [](lua_State *L) -> int { gHost.joystickBase.hidden = !lua_toboolean(L,1); return 0; });
    addFn("clearPreloadCache", [](lua_State *L) -> int { [gHost.preloadCache removeAllObjects]; return 0; });
    addFn("memoryWarningSimulate", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        [host.preloadCache removeAllObjects]; [host.nodeCache removeAllObjects]; return 0; });
    addFn("setFogQuality", [](lua_State *L) -> int { LuauGameViewController *host = gHost;
        NSString *q = [NSString stringWithUTF8String:luaL_checkstring(L,1)];
        host.scene.fogEndDistance = [q isEqual:@"low"] ? 80 : [q isEqual:@"medium"] ? 140 : 220; return 0; });
    lua_setglobal(L, "Game");


    // Built-in Luau helpers (from scratch, no ready-made content)
    {
        const char *prelude = R"lua(
Vector3 = {}
Vector3.__index = Vector3
function Vector3.new(x, y, z) return setmetatable({x = x or 0, y = y or 0, z = z or 0}, Vector3) end
function Vector3.zero() return Vector3.new(0, 0, 0) end
function Vector3.__add(a, b) return Vector3.new(a.x + b.x, a.y + b.y, a.z + b.z) end
function Vector3.__sub(a, b) return Vector3.new(a.x - b.x, a.y - b.y, a.z - b.z) end
function Vector3.__mul(a, b) if type(b) == "number" then return Vector3.new(a.x*b, a.y*b, a.z*b) end return Vector3.new(a.x*b.x, a.y*b.y, a.z*b.z) end
function Vector3.__div(a, b) return Vector3.new(a.x/b, a.y/b, a.z/b) end
function Vector3.__unm(a) return Vector3.new(-a.x, -a.y, -a.z) end
function Vector3:dot(b) return self.x*b.x + self.y*b.y + self.z*b.z end
function Vector3:cross(b) return Vector3.new(self.y*b.z - self.z*b.y, self.z*b.x - self.x*b.z, self.x*b.y - self.y*b.x) end
function Vector3:length() return math.sqrt(self:dot(self)) end
function Vector3:normalized() local l = self:length() if l == 0 then return Vector3.zero() end return self / l end
function Vector3:distance(b) return (self - b):length() end
function Vector3:lerp(b, t) return self + (b - self) * t end
function Vector3:unpack() return self.x, self.y, self.z end
Color = {}
function Color.rgb(r, g, b) return string.format("#%02x%02x%02x", r, g, b) end
function Color.hsv(h, s, v)
  local c = v * s local x = c * (1 - math.abs((h / 60) % 2 - 1)) local m = v - c
  local r, g, b = 0, 0, 0
  if h < 60 then r, g, b = c, x, 0 elseif h < 120 then r, g, b = x, c, 0
  elseif h < 180 then r, g, b = 0, c, x elseif h < 240 then r, g, b = 0, x, c
  elseif h < 300 then r, g, b = x, 0, c else r, g, b = c, 0, x end
  return Color.rgb(math.floor((r+m)*255), math.floor((g+m)*255), math.floor((b+m)*255))
end
function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
function lerp(a, b, t) return a + (b - a) * t end
function map(v, a, b, c, d) return c + (v - a) * (d - c) / (b - a) end
function sign(v) if v > 0 then return 1 elseif v < 0 then return -1 end return 0 end
function round(v) return math.floor(v + 0.5) end
Signal = {}
Signal.__index = Signal
function Signal.new() return setmetatable({handlers = {}}, Signal) end
function Signal:connect(fn) table.insert(self.handlers, fn) return fn end
function Signal:fire(...) for _, fn in ipairs(self.handlers) do fn(...) end end
function Signal:clear() self.handlers = {} end
function clamp01(v) return clamp(v, 0, 1) end
function deg2rad(d) return d * math.pi / 180 end
function rad2deg(r) return r * 180 / math.pi end
function distance2d(x1, y1, x2, y2) local dx, dy = x2 - x1, y2 - y1 return math.sqrt(dx*dx + dy*dy) end
function randomChoice(t) if #t == 0 then return nil end return t[math.random(1, #t)] end
function tableContains(t, v) for _, x in ipairs(t) do if x == v then return true end end return false end
function startsWith(s, prefix) return string.sub(s, 1, #prefix) == prefix end
function endsWith(s, suffix) return suffix == "" or string.sub(s, -#suffix) == suffix end
-- Demo Studio Roblox-style Luau compatibility layer (original implementation).
-- Local/single-player semantics: no Roblox servers, assets, or online replication.
local _compatStart = os.clock()
function tick() return os.time() end
function wait(t) local s=os.clock() while os.clock()-s < (t or 0.03) do end return os.clock()-s end
function delay(t, fn) Game.after(t or 0, fn) end
function spawn(fn) Game.after(0.01, fn) end
task = {wait=function(t) return wait(t) end, delay=function(t,fn) Game.after(t,fn) end, spawn=function(fn,...) local a={...} Game.after(0.01,function() fn(table.unpack(a)) end) end, defer=function(fn,...) local a={...} Game.after(0.02,function() fn(table.unpack(a)) end) end, cancel=function() end}
typeof = function(v) if type(v)=="table" and v._rbxType then return v._rbxType end return type(v) end

-- Signals with Roblox-style names
function Signal:Connect(fn) table.insert(self.handlers, fn) local c={Connected=true} function c:Disconnect() c.Connected=false for i,h in ipairs(self.handlers) do if h==fn then table.remove(self.handlers,i) break end end end return c end
function Signal:Fire(...) for _,fn in ipairs(table.clone(self.handlers)) do task.spawn(fn,...) end end
Signal.connect=Signal.Connect Signal.fire=Signal.Fire
function Signal:Wait() local done=false local args Game.after(0.01,function() end) return nil end
function Signal:Once(fn) local c c=self:Connect(function(...) c:Disconnect() fn(...) end) return c end

Vector2={} Vector2.__index=Vector2
function Vector2.new(x,y) return setmetatable({_rbxType="Vector2",x=x or 0,y=y or 0,X=x or 0,Y=y or 0},Vector2) end
Vector2.zero=Vector2.new(0,0) Vector2.one=Vector2.new(1,1)
function Vector2.__add(a,b) return Vector2.new(a.x+b.x,a.y+b.y) end
function Vector2.__sub(a,b) return Vector2.new(a.x-b.x,a.y-b.y) end
function Vector2.__mul(a,b) if type(b)=="number" then return Vector2.new(a.x*b,a.y*b) end return Vector2.new(a.x*b.x,a.y*b.y) end
function Vector2.__div(a,b) return Vector2.new(a.x/b,a.y/b) end
function Vector2.__unm(a) return Vector2.new(-a.x,-a.y) end
function Vector2:Dot(b) return self.x*b.x+self.y*b.y end
function Vector2:Lerp(b,t) return self+(b-self)*t end
Vector2.__index=function(s,k) if k=="Magnitude" then return math.sqrt(s.x*s.x+s.y*s.y) elseif k=="Unit" then local m=math.sqrt(s.x*s.x+s.y*s.y) return m==0 and Vector2.zero or s/m end return Vector2[k] end

-- Extend Vector3
Vector3.one=Vector3.new(1,1,1) Vector3.xAxis=Vector3.new(1,0,0) Vector3.yAxis=Vector3.new(0,1,0) Vector3.zAxis=Vector3.new(0,0,1)
local _v3index=Vector3.__index
Vector3.__index=function(s,k)
 if k=="Magnitude" then return s:length() elseif k=="Unit" then return s:normalized()
 elseif k=="X" then return s.x elseif k=="Y" then return s.y elseif k=="Z" then return s.z
 elseif k=="Dot" then return s.dot elseif k=="Cross" then return s.cross elseif k=="Lerp" then return s.lerp end
 return _v3index[k] end
function Vector3:Abs() return Vector3.new(math.abs(self.x),math.abs(self.y),math.abs(self.z)) end
function Vector3:FuzzyEq(b,e) e=e or 0.0001 return math.abs(self.x-b.x)<=e and math.abs(self.y-b.y)<=e and math.abs(self.z-b.z)<=e end
function Vector3:Angle(b) local d=self:dot(b)/(self:length()*b:length()) return math.acos(clamp(d,-1,1)) end
function Vector3:Max(b) return Vector3.new(math.max(self.x,b.x),math.max(self.y,b.y),math.max(self.z,b.z)) end
function Vector3:Min(b) return Vector3.new(math.min(self.x,b.x),math.min(self.y,b.y),math.min(self.z,b.z)) end
function Vector3:Ceil() return Vector3.new(math.ceil(self.x),math.ceil(self.y),math.ceil(self.z)) end
function Vector3:Floor() return Vector3.new(math.floor(self.x),math.floor(self.y),math.floor(self.z)) end

CFrame={} CFrame.__index=CFrame
function CFrame.new(x,y,z,rx,ry,rz)
 if typeof(x)=="Vector3" then return setmetatable({_rbxType="CFrame",Position=x,rx=y or 0,ry=z or 0,rz=rx or 0},CFrame) end
 return setmetatable({_rbxType="CFrame",Position=Vector3.new(x or 0,y or 0,z or 0),rx=rx or 0,ry=ry or 0,rz=rz or 0},CFrame) end
CFrame.identity=CFrame.new()
function CFrame.Angles(rx,ry,rz) return CFrame.new(0,0,0,rx,ry,rz) end
function CFrame.lookAt(eye,target) local d=target-eye local yaw=math.atan2(-d.x,-d.z) local pitch=math.atan2(d.y,math.sqrt(d.x*d.x+d.z*d.z)) return CFrame.new(eye.x,eye.y,eye.z,pitch,yaw,0) end
function CFrame.__add(a,b) return CFrame.new(a.Position+b,a.rx,a.ry,a.rz) end
function CFrame.__sub(a,b) if typeof(b)=="Vector3" then return CFrame.new(a.Position-b,a.rx,a.ry,a.rz) end return a.Position-b.Position end
function CFrame.__mul(a,b) if typeof(b)=="CFrame" then return CFrame.new(a.Position+b.Position,a.rx+b.rx,a.ry+b.ry,a.rz+b.rz) end return a.Position+b end
function CFrame:Lerp(b,t) return CFrame.new(self.Position:lerp(b.Position,t),lerp(self.rx,b.rx,t),lerp(self.ry,b.ry,t),lerp(self.rz,b.rz,t)) end
function CFrame:Inverse() return CFrame.new(-self.Position.x,-self.Position.y,-self.Position.z,-self.rx,-self.ry,-self.rz) end
function CFrame:ToWorldSpace(b) return self*b end
function CFrame:ToObjectSpace(b) return self:Inverse()*b end
function CFrame:PointToWorldSpace(v) return self.Position+v end
function CFrame:PointToObjectSpace(v) return v-self.Position end
function CFrame:GetComponents() return self.Position.x,self.Position.y,self.Position.z,self.rx,self.ry,self.rz end
CFrame.__index=function(s,k) if k=="LookVector" then return Vector3.new(-math.sin(s.ry)*math.cos(s.rx),math.sin(s.rx),-math.cos(s.ry)*math.cos(s.rx)) elseif k=="RightVector" then return Vector3.new(math.cos(s.ry),0,-math.sin(s.ry)) elseif k=="UpVector" then return Vector3.new(0,1,0) elseif k=="X" then return s.Position.x elseif k=="Y" then return s.Position.y elseif k=="Z" then return s.Position.z end return CFrame[k] end

Color3={} Color3.__index=Color3
function Color3.new(r,g,b) return setmetatable({_rbxType="Color3",R=r or 1,G=g or 1,B=b or 1},Color3) end
function Color3.fromRGB(r,g,b) return Color3.new((r or 255)/255,(g or 255)/255,(b or 255)/255) end
function Color3.fromHSV(h,s,v) local hex=Color.hsv(h*360,s,v) local r,g,b=hex:match("#(%x%x)(%x%x)(%x%x)") return Color3.fromRGB(tonumber(r,16),tonumber(g,16),tonumber(b,16)) end
function Color3.fromHex(hex) hex=tostring(hex):gsub("#","") return Color3.fromRGB(tonumber(hex:sub(1,2),16) or 255,tonumber(hex:sub(3,4),16) or 255,tonumber(hex:sub(5,6),16) or 255) end
function Color3:ToHex() return string.format("#%02x%02x%02x",math.floor(self.R*255),math.floor(self.G*255),math.floor(self.B*255)) end
function Color3:Lerp(b,t) return Color3.new(lerp(self.R,b.R,t),lerp(self.G,b.G,t),lerp(self.B,b.B,t)) end
Color3.__tostring=function(s) return s:ToHex() end

UDim={} UDim.__index=UDim function UDim.new(s,o) return setmetatable({_rbxType="UDim",Scale=s or 0,Offset=o or 0},UDim) end
UDim2={} UDim2.__index=UDim2
function UDim2.new(xs,xo,ys,yo) if typeof(xs)=="UDim" then return setmetatable({_rbxType="UDim2",X=xs,Y=xo},UDim2) end return setmetatable({_rbxType="UDim2",X=UDim.new(xs,xo),Y=UDim.new(ys,yo)},UDim2) end
function UDim2.fromScale(x,y) return UDim2.new(x,0,y,0) end
function UDim2.fromOffset(x,y) return UDim2.new(0,x,0,y) end
function UDim2:Lerp(b,t) return UDim2.new(lerp(self.X.Scale,b.X.Scale,t),lerp(self.X.Offset,b.X.Offset,t),lerp(self.Y.Scale,b.Y.Scale,t),lerp(self.Y.Offset,b.Y.Offset,t)) end

local function enumTable(names) local t={} for i,n in ipairs(names) do t[n]={Name=n,Value=i,_rbxType="EnumItem"} end return t end
Enum={
 Material=enumTable({"Plastic","SmoothPlastic","Wood","WoodPlanks","Marble","Basalt","Slate","CrackedLava","Concrete","Limestone","Granite","Pavement","Brick","Pebble","Cobblestone","Rock","Sandstone","CorrodedMetal","DiamondPlate","Foil","Metal","Grass","LeafyGrass","Sand","Fabric","Snow","Mud","Ground","Asphalt","Salt","Ice","Glacier","Glass","ForceField","Air","Water","Neon","Cardboard","Carpet","CeramicTiles","ClayRoofTiles","RoofShingles","Leather","Plaster","Rubber"}),
 PartType=enumTable({"Ball","Block","Cylinder","Wedge","CornerWedge"}),
 SurfaceType=enumTable({"Smooth","Glue","Weld","Studs","Inlet","Universal","Hinge","Motor","SteppingMotor","SmoothNoOutlines"}),
 EasingStyle=enumTable({"Linear","Sine","Back","Quad","Quart","Quint","Bounce","Elastic","Exponential","Circular","Cubic"}),
 EasingDirection=enumTable({"In","Out","InOut"}),
 Font=enumTable({"Legacy","Arial","ArialBold","SourceSans","SourceSansBold","Gotham","GothamBold","Code","Montserrat","Roboto","Ubuntu","FredokaOne","LuckiestGuy","Bangers","Creepster","DenkOne","Fondamento","GrenzeGotisch","IndieFlower","JosefinSans","Jura","Kalam","Merriweather","Michroma","Nunito","Oswald","PatrickHand","PermanentMarker","RobotoCondensed","Sarpanch","SpecialElite","TitilliumWeb","Zekton"}),
 TextXAlignment=enumTable({"Left","Center","Right"}), TextYAlignment=enumTable({"Top","Center","Bottom"}),
 KeyCode=enumTable({"Unknown","Space","Return","Escape","Tab","Backspace","LeftShift","RightShift","LeftControl","RightControl","LeftAlt","RightAlt","W","A","S","D","Q","E","R","F","G","H","J","K","L","Z","X","C","V","B","N","M","One","Two","Three","Four","Five","Six","Seven","Eight","Nine","Zero","Up","Down","Left","Right","F1","F2","F3","F4","F5","F6","F7","F8","F9","F10","F11","F12"}),
 UserInputType=enumTable({"MouseButton1","MouseButton2","MouseButton3","MouseWheel","MouseMovement","Touch","Keyboard","Focus","Accelerometer","Gyro","Gamepad1","TextInput","InputMethod"}),
 HumanoidStateType=enumTable({"FallingDown","Running","RunningNoPhysics","Climbing","StrafingNoPhysics","Ragdoll","GettingUp","Jumping","Landed","Flying","Freefall","Seated","PlatformStanding","Dead","Swimming","Physics","None"}),
 CameraType=enumTable({"Fixed","Attach","Watch","Track","Follow","Custom","Scriptable","Orbital"}),
 PlaybackState=enumTable({"Begin","Delayed","Playing","Paused","Completed","Cancelled"}),
 SortOrder=enumTable({"Name","Custom","LayoutOrder"}), FillDirection=enumTable({"Horizontal","Vertical"}),
 HorizontalAlignment=enumTable({"Center","Left","Right"}), VerticalAlignment=enumTable({"Center","Top","Bottom"}),
 ApplyStrokeMode=enumTable({"Contextual","Border"}), LineJoinMode=enumTable({"Round","Bevel","Miter"}),
}
BrickColor={} function BrickColor.new(name) local map={["Bright red"]=Color3.fromRGB(196,40,28),["Bright blue"]=Color3.fromRGB(13,105,172),["Bright green"]=Color3.fromRGB(75,151,75),["Bright yellow"]=Color3.fromRGB(245,205,48),White=Color3.new(1,1,1),Black=Color3.new(0,0,0),["Medium stone grey"]=Color3.fromRGB(163,162,165),["Dark stone grey"]=Color3.fromRGB(99,95,98),["Reddish brown"]=Color3.fromRGB(105,64,40)} return {_rbxType="BrickColor",Name=name,Color=map[name] or Color3.new(1,1,1)} end
NumberRange={} function NumberRange.new(a,b) return {_rbxType="NumberRange",Min=a or 0,Max=b or a or 0} end
NumberSequence={} function NumberSequence.new(v) return {_rbxType="NumberSequence",Keypoints={{Time=0,Value=v or 0},{Time=1,Value=v or 0}}} end
ColorSequence={} function ColorSequence.new(c) return {_rbxType="ColorSequence",Keypoints={{Time=0,Value=c or Color3.new(1,1,1)},{Time=1,Value=c or Color3.new(1,1,1)}}} end
TweenInfo={} function TweenInfo.new(time,style,dir,repeatCount,reverses,delay) return {_rbxType="TweenInfo",Time=time or 1,EasingStyle=style or Enum.EasingStyle.Quad,EasingDirection=dir or Enum.EasingDirection.Out,RepeatCount=repeatCount or 0,Reverses=reverses or false,DelayTime=delay or 0} end
Random={} Random.__index=Random function Random.new(seed) return setmetatable({_rbxType="Random",seed=seed or os.time()},Random) end
function Random:NextNumber(a,b) if a then return a+math.random()*(b-a) end return math.random() end
function Random:NextInteger(a,b) return math.random(a,b) end
function Random:NextUnitVector() return Vector3.new(math.random()*2-1,math.random()*2-1,math.random()*2-1):normalized() end
DateTime={} function DateTime.now() return {_rbxType="DateTime",UnixTimestamp=os.time()} end
function DateTime.fromUnixTimestamp(t) return {_rbxType="DateTime",UnixTimestamp=t} end

-- Instance system
local _nextId=0 local _byNodeName={} local _instances={}
local function hexOf(c) if typeof(c)=="Color3" then return c:ToHex() elseif type(c)=="string" then return c end return "#ffffff" end
local function isDescendant(inst,ancestor) local p=inst while p do if p==ancestor then return true end p=p._props.Parent end return false end
local InstanceMT={}
local Methods={}
local function applyPart(inst)
 local p=inst._props if not p._node then return end
 local pos=p.Position or Vector3.zero local size=p.Size or Vector3.new(4,1,2)
 p._node:setPosition(pos.x,pos.y,pos.z)
 local cf=p.CFrame if cf then p._node:setRotation(cf.rx,cf.ry,cf.rz) end
 p._node:setColor(hexOf(p.Color))
 p._node:setOpacity(1-(p.Transparency or 0))
 p._node:setVisible(p.Transparency~=1)
 if p.Anchored then p._node:setPhysics("static",1,0.2,0.6) elseif p.CanCollide~=false then p._node:setPhysics("dynamic",p.Mass or 1,0.2,0.6) end
end
local function createNode(inst)
 local p=inst._props if p._node then return end
 local pos=p.Position or Vector3.zero local size=p.Size or Vector3.new(4,1,2)
 if inst.ClassName=="Part" or inst.ClassName=="SpawnLocation" or inst.ClassName=="WedgePart" or inst.ClassName=="CornerWedgePart" or inst.ClassName=="TrussPart" then
  local shape=p.Shape and p.Shape.Name or "Block"
  if shape=="Ball" then p._node=Game.sphere(pos.x,pos.y,pos.z,math.max(size.x,size.y,size.z)/2,hexOf(p.Color))
  elseif shape=="Cylinder" then p._node=Game.cylinder(pos.x,pos.y,pos.z,size.x/2,size.y,hexOf(p.Color))
  else p._node=Game.box(pos.x,pos.y,pos.z,size.x,size.y,size.z,hexOf(p.Color)) end
 elseif inst.ClassName=="MeshPart" then p._node=Game.model(p.MeshId or p.TextureID or "",pos.x,pos.y,pos.z,p.Scale or 1)
 elseif inst.ClassName=="Model" or inst.ClassName=="Folder" or inst.ClassName=="Tool" or inst.ClassName=="Accessory" then p._node=Game.group(pos.x,pos.y,pos.z)
 elseif inst.ClassName=="PointLight" then p._node=Game.pointLight(pos.x,pos.y,pos.z,hexOf(p.Color),p.Brightness and p.Brightness*400 or 800)
 elseif inst.ClassName=="SpotLight" or inst.ClassName=="SurfaceLight" then p._node=Game.spotLight(pos.x,pos.y,pos.z,hexOf(p.Color),p.Brightness and p.Brightness*400 or 1000)
 elseif inst.ClassName=="ParticleEmitter" or inst.ClassName=="Fire" or inst.ClassName=="Smoke" or inst.ClassName=="Sparkles" then p._node=Game.particles(pos.x,pos.y,pos.z,hexOf(p.Color),p.Rate or 40)
 end
 if p._node then p._node:setName(inst._nodeName) _byNodeName[inst._nodeName]=inst applyPart(inst) end
end
local function refreshGUI(inst)
 local p=inst._props local cls=inst.ClassName
 if cls=="ScreenGui" or cls=="BillboardGui" or cls=="SurfaceGui" then for _,c in ipairs(inst:GetChildren()) do refreshGUI(c) end return end
 if not (cls=="Frame" or cls=="TextLabel" or cls=="TextButton" or cls=="ImageLabel" or cls=="ImageButton" or cls=="TextBox" or cls=="ScrollingFrame") then return end
 local sw,sh=Game.screenSize() local pos=p.Position or UDim2.new(0,0,0,0) local size=p.Size or UDim2.new(0,200,0,50)
 local x=pos.X.Scale*sw+pos.X.Offset local y=pos.Y.Scale*sh+pos.Y.Offset
 local w=size.X.Scale*sw+size.X.Offset local h=size.Y.Scale*sh+size.Y.Offset
 local key=inst._nodeName
 if cls=="TextLabel" then Game.uiLabel(key,p.Text or "",x,y,p.TextSize or 18,hexOf(p.TextColor3))
 elseif cls=="TextButton" then Game.uiButton(key,p.Text or "Button",x,y,w,h,function() if p.MouseButton1Click then p.MouseButton1Click:Fire() end if p.Activated then p.Activated:Fire() end end)
 elseif cls=="ImageLabel" or cls=="ImageButton" then Game.uiImage(key,p.Image or "",x,y,w,h)
 elseif cls=="TextBox" then Game.textInput(p.PlaceholderText or "",function(t) p.Text=t if p.FocusLost then p.FocusLost:Fire(true) end end)
 else Game.uiPanel(key,x,y,w,h,hexOf(p.BackgroundColor3)) end
 Game.uiSetVisible(key,p.Visible~=false)
 Game.uiSetAlpha(key,1-(p.BackgroundTransparency or 0))
end
local function onParentChanged(inst)
 local parent=inst._props.Parent
 if parent and (isDescendant(parent,workspace) or parent.ClassName=="Model" or parent.ClassName=="Tool") then createNode(inst) end
 if parent and (isDescendant(parent,game:GetService("StarterGui")) or parent.ClassName=="ScreenGui" or parent.ClassName=="PlayerGui") then refreshGUI(inst) end
 for _,c in ipairs(inst._children) do onParentChanged(c) end
end
local defaults={
 Part={Size=Vector3.new(4,1,2),Position=Vector3.zero,CFrame=CFrame.new(),Color=Color3.fromRGB(163,162,165),Anchored=false,CanCollide=true,CanTouch=true,CanQuery=true,Transparency=0,Material=Enum.Material.Plastic,Shape=Enum.PartType.Block,Mass=1},
 SpawnLocation={Size=Vector3.new(6,1,6),Position=Vector3.zero,CFrame=CFrame.new(),Color=Color3.fromRGB(120,120,120),Anchored=true,CanCollide=true,Transparency=0,Neutral=true,Duration=10},
 Model={PrimaryPart=nil}, Humanoid={Health=100,MaxHealth=100,WalkSpeed=16,JumpPower=50,JumpHeight=7.2,AutoRotate=true,DisplayName=""},
 Sound={SoundId="",Volume=0.5,PlaybackSpeed=1,Looped=false,Playing=false,TimePosition=0},
 ScreenGui={Enabled=true,ResetOnSpawn=true,IgnoreGuiInset=false}, Frame={Size=UDim2.new(0,200,0,100),Position=UDim2.new(),BackgroundColor3=Color3.new(1,1,1),BackgroundTransparency=0,Visible=true,BorderSizePixel=1},
 TextLabel={Size=UDim2.new(0,200,0,50),Position=UDim2.new(),Text="Label",TextColor3=Color3.new(0,0,0),TextSize=14,BackgroundTransparency=1,Visible=true},
 TextButton={Size=UDim2.new(0,200,0,50),Position=UDim2.new(),Text="Button",TextColor3=Color3.new(0,0,0),TextSize=14,BackgroundColor3=Color3.new(1,1,1),Visible=true,AutoButtonColor=true},
 ImageLabel={Size=UDim2.new(0,100,0,100),Position=UDim2.new(),Image="",BackgroundTransparency=1,Visible=true},
 ImageButton={Size=UDim2.new(0,100,0,100),Position=UDim2.new(),Image="",BackgroundTransparency=1,Visible=true},
 TextBox={Size=UDim2.new(0,200,0,50),Position=UDim2.new(),Text="",PlaceholderText="",TextColor3=Color3.new(0,0,0),Visible=true},
 PointLight={Brightness=1,Range=16,Color=Color3.new(1,1,1),Enabled=true,Shadows=false},
 SpotLight={Brightness=1,Range=16,Angle=45,Color=Color3.new(1,1,1),Enabled=true,Shadows=false},
 ParticleEmitter={Rate=20,Lifetime=NumberRange.new(1),Speed=NumberRange.new(5),Color=ColorSequence.new(),Enabled=true},
 Camera={FieldOfView=70,CameraType=Enum.CameraType.Custom,CFrame=CFrame.new(0,5,10)},
}
local signalProps={"Touched","TouchEnded","MouseButton1Click","MouseButton1Down","MouseButton1Up","Activated","Died","HealthChanged","Changed","ChildAdded","ChildRemoved","DescendantAdded","AncestryChanged","OnServerEvent","OnClientEvent","Event","FocusLost","Focused","Jumping","Running","StateChanged","MoveToFinished","PlayerAdded","PlayerRemoving","CharacterAdded","CharacterRemoving","InputBegan","InputEnded","InputChanged","RenderStepped","Heartbeat","Stepped","Completed","Ended","Played","Paused","Stopped","Loaded"}
local function newInstance(className,parent)
 _nextId+=1
 local inst={_rbxType="Instance",ClassName=className,_children={},_props={},_attributes={},_tags={},_nodeName="rbx".._nextId}
 local d=defaults[className] if d then for k,v in pairs(d) do inst._props[k]=v end end
 inst._props.Name=className inst._props.Parent=nil inst._props.Archivable=true
 for _,s in ipairs(signalProps) do inst._props[s]=Signal.new() end
 if className:match("Value$") then inst._props.Value=if className=="StringValue" then "" elseif className=="BoolValue" then false elseif className=="Color3Value" then Color3.new(1,1,1) elseif className=="Vector3Value" then Vector3.zero elseif className=="CFrameValue" then CFrame.new() else 0 end
 setmetatable(inst,InstanceMT) table.insert(_instances,inst)
 if parent then inst.Parent=parent end
 return inst
end
Instance={new=function(className,parent) return newInstance(className,parent) end}
function Methods:IsA(className) local hierarchy={Part="BasePart",SpawnLocation="BasePart",WedgePart="BasePart",MeshPart="BasePart",TextButton="GuiButton",ImageButton="GuiButton",TextLabel="GuiObject",Frame="GuiObject",ImageLabel="GuiObject",TextBox="GuiObject",ScreenGui="LayerCollector"} return self.ClassName==className or hierarchy[self.ClassName]==className or className=="Instance" end
function Methods:GetChildren() return table.clone(self._children) end
function Methods:GetDescendants() local out={} local function walk(i) for _,c in ipairs(i._children) do table.insert(out,c) walk(c) end end walk(self) return out end
function Methods:FindFirstChild(name,recursive) for _,c in ipairs(self._children) do if c.Name==name then return c end if recursive then local f=c:FindFirstChild(name,true) if f then return f end end end return nil end
function Methods:FindFirstChildOfClass(className) for _,c in ipairs(self._children) do if c.ClassName==className then return c end end return nil end
function Methods:FindFirstChildWhichIsA(className,recursive) for _,c in ipairs(self._children) do if c:IsA(className) then return c end if recursive then local f=c:FindFirstChildWhichIsA(className,true) if f then return f end end end return nil end
function Methods:WaitForChild(name,timeout) return self:FindFirstChild(name) end
function Methods:IsDescendantOf(a) return isDescendant(self,a) and self~=a end
function Methods:IsAncestorOf(d) return isDescendant(d,self) and d~=self end
function Methods:Destroy() local p=self._props.Parent if p then for i,c in ipairs(p._children) do if c==self then table.remove(p._children,i) break end end end if self._props._node then self._props._node:destroy() end Game.removeUI(self._nodeName) self._props.Parent=nil end
function Methods:Clone() local c=newInstance(self.ClassName) for k,v in pairs(self._props) do if k~="Parent" and k~="_node" and typeof(v)~="RBXScriptSignal" then c._props[k]=v end end for _,ch in ipairs(self._children) do local cc=ch:Clone() cc.Parent=c end return c end
function Methods:ClearAllChildren() for _,c in ipairs(table.clone(self._children)) do c:Destroy() end end
function Methods:SetAttribute(k,v) self._attributes[k]=v end
function Methods:GetAttribute(k) return self._attributes[k] end
function Methods:GetAttributes() return table.clone(self._attributes) end
function Methods:AddTag(t) self._tags[t]=true end
function Methods:RemoveTag(t) self._tags[t]=nil end
function Methods:HasTag(t) return self._tags[t]==true end
function Methods:GetTags() local o={} for t in pairs(self._tags) do table.insert(o,t) end return o end
function Methods:GetPropertyChangedSignal(prop) if not self._propSignals then self._propSignals={} end if not self._propSignals[prop] then self._propSignals[prop]=Signal.new() end return self._propSignals[prop] end
function Methods:TakeDamage(amount) if self.ClassName=="Humanoid" then self.Health=math.max(0,self.Health-amount) end end
function Methods:MoveTo(pos) if self.ClassName=="Humanoid" then self._moveTarget=pos elseif self.ClassName=="Model" and self.PrimaryPart then self.PrimaryPart.Position=pos end end
function Methods:PivotTo(cf) if self.ClassName=="Model" and self.PrimaryPart then self.PrimaryPart.CFrame=cf elseif self:IsA("BasePart") then self.CFrame=cf end end
function Methods:GetPivot() if self.PrimaryPart then return self.PrimaryPart.CFrame end return self._props.CFrame or CFrame.new() end
function Methods:Play() if self.ClassName=="Sound" then local id=self._props.SoundId if id and id~="" and not id:match("^rbxassetid://") then Game.sound(id,self._props.Volume,self._props.Looped) self._props.Playing=true self._props.Played:Fire() end end end
function Methods:Stop() if self.ClassName=="Sound" then Game.stopSound(self._props.SoundId) self._props.Playing=false self._props.Stopped:Fire() end end
function Methods:Pause() if self.ClassName=="Sound" then Game.pauseSound(self._props.SoundId) self._props.Playing=false end end
function Methods:Resume() if self.ClassName=="Sound" then Game.resumeSound(self._props.SoundId) self._props.Playing=true end end
function Methods:FireServer(...) self._props.OnServerEvent:Fire(game:GetService("Players").LocalPlayer,...) end
function Methods:FireClient(player,...) self._props.OnClientEvent:Fire(...) end
function Methods:FireAllClients(...) self._props.OnClientEvent:Fire(...) end
function Methods:InvokeServer(...) if self._props.OnServerInvoke then return self._props.OnServerInvoke(game:GetService("Players").LocalPlayer,...) end end
function Methods:InvokeClient(player,...) if self._props.OnClientInvoke then return self._props.OnClientInvoke(...) end end
function Methods:Fire(...) self._props.Event:Fire(...) end
function Methods:EquipTool(tool) tool.Parent=self.Character end
function Methods:LoadCharacter() local p=self if p.Character then p.Character:Destroy() end local char=makeCharacter(p) p.Character=char char.Parent=workspace p.CharacterAdded:Fire(char) end
InstanceMT.__index=function(inst,k)
 if Methods[k] then return Methods[k] end
 local v=inst._props[k] if v~=nil then return v end
 for _,c in ipairs(inst._children) do if c.Name==k then return c end end
 return nil
end
InstanceMT.__newindex=function(inst,k,v)
 local old=inst._props[k]
 if k=="Parent" then
  if old then for i,c in ipairs(old._children) do if c==inst then table.remove(old._children,i) break end end old.ChildRemoved:Fire(inst) end
  inst._props.Parent=v
  if v then table.insert(v._children,inst) v.ChildAdded:Fire(inst) end
  inst.AncestryChanged:Fire(inst,v) onParentChanged(inst)
 else
  inst._props[k]=v
  if k=="Position" and typeof(v)=="Vector3" then inst._props.CFrame=CFrame.new(v,inst._props.CFrame and inst._props.CFrame.rx or 0,inst._props.CFrame and inst._props.CFrame.ry or 0,inst._props.CFrame and inst._props.CFrame.rz or 0) end
  if k=="CFrame" and typeof(v)=="CFrame" then inst._props.Position=v.Position end
  if k=="Size" and inst._props._node then inst._props._node:destroy() inst._props._node=nil createNode(inst) end
  if k=="Health" and inst.ClassName=="Humanoid" then inst.HealthChanged:Fire(v) if v<=0 and old and old>0 then inst.Died:Fire() end end
  if k=="Value" then inst.Changed:Fire(v) end
  applyPart(inst) refreshGUI(inst)
 end
 if inst._propSignals and inst._propSignals[k] then inst._propSignals[k]:Fire() end
end
InstanceMT.__tostring=function(inst) return inst._props.Name or inst.ClassName end

-- Services / game
local services={}
local function service(name) if not services[name] then services[name]=newInstance(name) services[name].Name=name end return services[name] end
workspace=service("Workspace") workspace.Name="Workspace" workspace.Gravity=196.2 workspace.CurrentCamera=newInstance("Camera",workspace)
local players=service("Players") local lighting=service("Lighting")
lighting.ClockTime=14 lighting.Brightness=2 lighting.Ambient=Color3.fromRGB(120,120,120) lighting.OutdoorAmbient=Color3.fromRGB(140,140,140) lighting.FogColor=Color3.fromRGB(192,192,192) lighting.FogStart=0 lighting.FogEnd=100000
function makeCharacter(player)
 local char=newInstance("Model") char.Name=player.Name
 local root=newInstance("Part",char) root.Name="HumanoidRootPart" root.Size=Vector3.new(2,2,1) root.Position=Vector3.new(0,5,0) root.Transparency=1 root.Anchored=false
 local head=newInstance("Part",char) head.Name="Head" head.Size=Vector3.new(1.2,1.2,1.2) head.Position=Vector3.new(0,6.5,0) head.Color=Color3.fromRGB(245,205,48)
 local torso=newInstance("Part",char) torso.Name="Torso" torso.Size=Vector3.new(2,2,1) torso.Position=Vector3.new(0,5,0) torso.Color=Color3.fromRGB(13,105,172)
 local hum=newInstance("Humanoid",char) hum.DisplayName=player.Name
 char.PrimaryPart=root return char
end
local localPlayer=newInstance("Player",players) localPlayer.Name="Player" localPlayer.DisplayName="Player" localPlayer.UserId=1 localPlayer.Team=nil
localPlayer.PlayerGui=newInstance("PlayerGui",localPlayer) localPlayer.Backpack=newInstance("Backpack",localPlayer) localPlayer.leaderstats=nil
localPlayer.Character=makeCharacter(localPlayer) localPlayer.Character.Parent=workspace
players.LocalPlayer=localPlayer
function players:GetPlayers() return {localPlayer} end
function players:GetPlayerFromCharacter(char) if char==localPlayer.Character then return localPlayer end return nil end
function players:FindFirstChild(name) if name==localPlayer.Name then return localPlayer end return nil end

local runService=service("RunService") runService.IsClient=function() return true end runService.IsServer=function() return true end runService.IsStudio=function() return false end runService.IsRunning=function() return true end
local uis=service("UserInputService") uis.TouchEnabled=true uis.KeyboardEnabled=false uis.MouseEnabled=false uis.GamepadEnabled=false
local tweenService=service("TweenService")
function tweenService:Create(inst,info,goals)
 local tween={Instance=inst,Info=info,Goals=goals,PlaybackState=Enum.PlaybackState.Begin,Completed=Signal.new()}
 function tween:Play()
  self.PlaybackState=Enum.PlaybackState.Playing
  local starts={} for k in pairs(goals) do starts[k]=inst[k] end
  Game.tween(info.Time,function(t)
   local e=t if info.EasingStyle==Enum.EasingStyle.Sine then e=math.sin(t*math.pi/2) elseif info.EasingStyle==Enum.EasingStyle.Quad then e=t*t elseif info.EasingStyle==Enum.EasingStyle.Cubic then e=t*t*t end
   for k,goal in pairs(goals) do local s=starts[k]
    if type(goal)=="number" then inst[k]=lerp(s,goal,e)
    elseif typeof(goal)=="Vector3" then inst[k]=s:lerp(goal,e)
    elseif typeof(goal)=="CFrame" then inst[k]=s:Lerp(goal,e)
    elseif typeof(goal)=="Color3" then inst[k]=s:Lerp(goal,e)
    elseif typeof(goal)=="UDim2" then inst[k]=s:Lerp(goal,e) end
   end
  end,function() self.PlaybackState=Enum.PlaybackState.Completed self.Completed:Fire(Enum.PlaybackState.Completed) end)
 end
 function tween:Cancel() self.PlaybackState=Enum.PlaybackState.Cancelled end
 function tween:Pause() self.PlaybackState=Enum.PlaybackState.Paused end
 return tween
end
local dataStoreService=service("DataStoreService")
function dataStoreService:GetDataStore(name)
 local ds={Name=name}
 function ds:GetAsync(key) return Game.loadJSON("ds:"..name..":"..tostring(key),nil) end
 function ds:SetAsync(key,value) Game.saveJSON("ds:"..name..":"..tostring(key),value) return value end
 function ds:UpdateAsync(key,fn) local old=self:GetAsync(key) local new=fn(old) self:SetAsync(key,new) return new end
 function ds:IncrementAsync(key,delta) local v=(self:GetAsync(key) or 0)+(delta or 1) self:SetAsync(key,v) return v end
 function ds:RemoveAsync(key) local v=self:GetAsync(key) Game.removeSave("ds:"..name..":"..tostring(key)) return v end
 return ds
end
function dataStoreService:GetOrderedDataStore(name) return self:GetDataStore(name) end
local httpService=service("HttpService")
function httpService:JSONEncode(v) return Game.jsonEncode(v) end
function httpService:JSONDecode(s) return Game.jsonDecode(s) end
function httpService:GenerateGUID() return Game.uuid() end
function httpService:GetAsync(url) local result Game.httpGet(url,function(ok,body) result=body end) return result end
local collectionService=service("CollectionService")
function collectionService:GetTagged(tag) local o={} for _,i in ipairs(_instances) do if i:HasTag(tag) then table.insert(o,i) end end return o end
function collectionService:AddTag(inst,tag) inst:AddTag(tag) end
function collectionService:RemoveTag(inst,tag) inst:RemoveTag(tag) end
function collectionService:HasTag(inst,tag) return inst:HasTag(tag) end
local debris=service("Debris") function debris:AddItem(inst,lifetime) Game.after(lifetime or 10,function() inst:Destroy() end) end
local contextAction=service("ContextActionService")
function contextAction:BindAction(name,fn,createTouchButton,...) Game.button(name,function() fn(name,Enum.UserInputState.Begin,nil) end) end
function contextAction:UnbindAction(name) end
local starterGui=service("StarterGui")
function starterGui:SetCore(name,value) if name=="SendNotification" and type(value)=="table" then Game.toast(value.Text or value.Title or "") end end
service("ReplicatedStorage") service("ServerStorage") service("ServerScriptService") service("StarterPlayer") service("StarterPack") service("SoundService") service("Teams") service("Chat") service("MarketplaceService") service("TeleportService") service("BadgeService") service("PointsService") service("MessagingService") service("MemoryStoreService") service("AssetService") service("InsertService") service("GroupService") service("SocialService") service("LocalizationService") service("TestService") service("LogService") service("Stats") service("GuiService") service("HapticService") service("VRService") service("ContentProvider") service("PhysicsService") service("PathfindingService") service("ProximityPromptService") service("TextService") service("TweenService") service("UserInputService")
local pathfinding=service("PathfindingService")
function pathfinding:CreatePath(params) local path={Status=Enum.PathStatus.Success,Waypoints={}} function path:ComputeAsync(a,b) self.Waypoints={{Position=a},{Position=b}} end function path:GetWaypoints() return self.Waypoints end return path end
Enum.PathStatus=enumTable({"Success","ClosestNoPath","ClosestOutOfRange","FailStartNotEmpty","FailFinishNotEmpty","NoPath"})
Enum.UserInputState=enumTable({"Begin","Change","End","Cancel","None"})

game={_rbxType="DataModel",Name="DemoGame",PlaceId=0,JobId=Game.uuid(),CreatorId=0}
function game:GetService(name) return service(name) end
function game:GetDescendants() local o={} for _,s in pairs(services) do table.insert(o,s) for _,d in ipairs(s:GetDescendants()) do table.insert(o,d) end end return o end
function game:BindToClose(fn) end
script=newInstance("LocalScript") script.Name="LocalScript"
shared={} _G.shared=shared

-- Input / collision / update bridges
Game.onCollision(function(a,b) local ia=_byNodeName[a] local ib=_byNodeName[b] if ia and ib then ia.Touched:Fire(ib) ib.Touched:Fire(ia) end end)
Game.onCollisionEnd(function(a,b) local ia=_byNodeName[a] local ib=_byNodeName[b] if ia and ib then ia.TouchEnded:Fire(ib) ib.TouchEnded:Fire(ia) end end)
Game.onTouchBegin(function(x,y) uis.InputBegan:Fire({UserInputType=Enum.UserInputType.Touch,Position=Vector3.new(x,y,0)},false) end)
Game.onTouchMove(function(x,y) uis.InputChanged:Fire({UserInputType=Enum.UserInputType.Touch,Position=Vector3.new(x,y,0)},false) end)
Game.onTouchEnd(function(x,y) uis.InputEnded:Fire({UserInputType=Enum.UserInputType.Touch,Position=Vector3.new(x,y,0)},false) end)
local _lastClock=os.clock()
Game.onUpdate(function(dt)
 runService.RenderStepped:Fire(dt) runService.Heartbeat:Fire(dt) runService.Stepped:Fire(os.clock()-_compatStart,dt)
 local char=localPlayer.Character local hum=char and char:FindFirstChildOfClass("Humanoid") local root=char and char.PrimaryPart
 if hum and root and hum.Health>0 then
  local jx,jy=Game.joystick()
  if hum._moveTarget then local d=hum._moveTarget-root.Position if d:length()<1 then hum._moveTarget=nil hum.MoveToFinished:Fire(true) else local step=d:normalized()*hum.WalkSpeed*dt root.Position=root.Position+Vector3.new(step.x,0,step.z) end
  elseif math.abs(jx)>0.05 or math.abs(jy)>0.05 then root.Position=root.Position+Vector3.new(jx*hum.WalkSpeed*dt,0,jy*hum.WalkSpeed*dt) end
  local head=char:FindFirstChild("Head") local torso=char:FindFirstChild("Torso")
  if torso then torso.Position=root.Position end if head then head.Position=root.Position+Vector3.new(0,1.5,0) end
 end
end)
print("[DemoCompat] Roblox-style Luau layer ready (local single-player)")

)lua";
        static NSData *cachedPrelude = nil;
        if (!cachedPrelude) {
            size_t psz = 0;
            char *pcode = luau_compile(prelude, strlen(prelude), nullptr, &psz);
            if (pcode) { cachedPrelude = [NSData dataWithBytes:pcode length:psz]; free(pcode); }
        }
        if (cachedPrelude && luau_load(L, "prelude", (const char *)cachedPrelude.bytes, cachedPrelude.length, 0) == 0) {
            if (lua_pcall(L, 0, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(L,-1) ?: "prelude error"]]; lua_pop(L, 1); }
        } else lua_pop(L, 1);
    }
    NSString *entry = [self.projectPath stringByAppendingPathComponent:@"main.luau"];
    BOOL scriptOK = [self runScriptAtPath:entry chunkName:@"main.luau"];
    if (scriptOK) {
        lua_pop(L, 1);
        _sceneView.scene = _scene;
        _sceneView.pointOfView = _cameraNode;
        [self applyQuality:_qualityLevel];
    } else if (oldScene) {
        [self log:@"فشلت إعادة التشغيل، بقي المشهد السابق كما هو"];
        _scene = oldScene; _cameraNode = oldCamera; _sunNode = oldSun; _ambientNode = oldAmbient;
        _hudLabel.text = oldHud;
        _sceneView.scene = _scene;
        _sceneView.pointOfView = _cameraNode;
    } else {
        _sceneView.scene = _scene;
        _sceneView.pointOfView = _cameraNode;
    }
    _displayLink.paused = wasPaused;
}


- (void)uiButtonTapped:(UIButton *)sender { [self callRef:(int)sender.tag args:@[]]; }
- (void)uiSwitchChanged:(UISwitch *)sender {
    if (!_L) return;
    lua_rawgeti(_L, LUA_REGISTRYINDEX, (int)sender.tag);
    lua_pushboolean(_L, sender.on);
    if (lua_pcall(_L, 1, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(_L,-1) ?: "error"]]; lua_pop(_L,1); }
}
- (void)uiSliderChanged:(UISlider *)sender { [self callRef:(int)sender.tag args:@[@(sender.value)]]; }
- (void)uiSegmentedChanged:(UISegmentedControl *)sender {
    NSString *title = sender.selectedSegmentIndex >= 0 ? [sender titleForSegmentAtIndex:sender.selectedSegmentIndex] ?: @"" : @"";
    if (!_L) return;
    lua_rawgeti(_L, LUA_REGISTRYINDEX, (int)sender.tag);
    lua_pushnumber(_L, sender.selectedSegmentIndex + 1);
    lua_pushstring(_L, [title UTF8String]);
    if (lua_pcall(_L, 2, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(_L,-1) ?: "error"]]; lua_pop(_L,1); }
}
- (void)uiStepperChanged:(UIStepper *)sender { [self callRef:(int)sender.tag args:@[@(sender.value)]]; }
- (void)physicsWorld:(SCNPhysicsWorld *)world didEndContact:(SCNPhysicsContact *)contact {
    if (!_L || _collisionEndRef == LUA_NOREF) return;
    NSString *a = contact.nodeA.name ?: @"", *b = contact.nodeB.name ?: @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_L || self->_collisionEndRef == LUA_NOREF) return;
        lua_rawgeti(self->_L, LUA_REGISTRYINDEX, self->_collisionEndRef);
        lua_pushstring(self->_L, [a UTF8String]); lua_pushstring(self->_L, [b UTF8String]);
        if (lua_pcall(self->_L, 2, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(self->_L,-1) ?: "error"]]; lua_pop(self->_L,1); }
    });
}
- (void)timerFired:(NSTimer *)timer {
    if (!_L || _pausedGame) return;
    NSNumber *ref = _timerRefs[timer.userInfo];
    if (!ref) return;
    lua_rawgeti(_L, LUA_REGISTRYINDEX, ref.intValue);
    if (lua_pcall(_L, 0, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(_L, -1) ?: "error"]]; lua_pop(_L, 1); }
    if (!timer.isValid) { [_timers removeObjectForKey:timer.userInfo]; }
}
- (void)listRow:(UIButton *)sender {
    if (!_L) return;
    int ref = (int)sender.tag / 10000;
    int index = (int)sender.tag % 10000;
    lua_rawgeti(_L, LUA_REGISTRYINDEX, ref);
    lua_pushnumber(_L, index);
    lua_pushstring(_L, [sender.currentTitle UTF8String] ?: "");
    if (lua_pcall(_L, 2, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(_L, -1) ?: "error"]]; lua_pop(_L, 1); }
}
- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    if (_L) {
        lua_rawgeti(_L, LUA_REGISTRYINDEX, (int)textField.tag);
        lua_pushstring(_L, [textField.text UTF8String] ?: "");
        if (lua_pcall(_L, 1, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(_L, -1) ?: "error"]]; lua_pop(_L, 1); }
    }
    return YES;
}
- (void)physicsWorld:(SCNPhysicsWorld *)world didBeginContact:(SCNPhysicsContact *)contact {
    if (!_L || _collisionRef == LUA_NOREF) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_L || self->_collisionRef == LUA_NOREF) return;
        lua_rawgeti(self->_L, LUA_REGISTRYINDEX, self->_collisionRef);
        lua_pushstring(self->_L, [contact.nodeA.name UTF8String] ?: "");
        lua_pushstring(self->_L, [contact.nodeB.name UTF8String] ?: "");
        if (lua_pcall(self->_L, 2, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(self->_L, -1) ?: "error"]]; lua_pop(self->_L, 1); }
    });
}

- (void)closeQR { [_qrSession stopRunning]; _qrSession = nil; [_qrOverlay removeFromSuperview]; _qrOverlay = nil; }
- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray<CLLocation *> *)locations {
    _lastLocation = locations.lastObject;
    CLLocation *loc = _lastLocation;
    [self callDeviceRef:@"location" push:^(lua_State *L){
        lua_newtable(L);
        lua_pushnumber(L,loc.coordinate.latitude); lua_setfield(L,-2,"latitude");
        lua_pushnumber(L,loc.coordinate.longitude); lua_setfield(L,-2,"longitude");
        lua_pushnumber(L,loc.altitude); lua_setfield(L,-2,"altitude");
        lua_pushnumber(L,loc.horizontalAccuracy); lua_setfield(L,-2,"accuracy");
        lua_pushnumber(L,loc.speed); lua_setfield(L,-2,"speed");
    } count:1];
}
- (void)locationManager:(CLLocationManager *)manager didUpdateHeading:(CLHeading *)newHeading {
    _lastHeading = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading;
    double h = _lastHeading;
    [self callDeviceRef:@"compass" push:^(lua_State *L){ lua_pushnumber(L, h); } count:1];
}
- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error { [self log:[NSString stringWithFormat:@"الموقع: %@", error.localizedDescription]]; }
- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey,id> *)info {
    UIImage *img = info[UIImagePickerControllerOriginalImage];
    [picker dismissViewControllerAnimated:YES completion:nil];
    NSString *path = [LGDocumentsDir() stringByAppendingPathComponent:@"photo.jpg"];
    BOOL ok = img && [UIImageJPEGRepresentation(img, 0.9) writeToFile:path atomically:YES];
    [self callDeviceRef:@"photo" push:^(lua_State *L){ lua_pushboolean(L, ok); lua_pushstring(L, ok ? "photo.jpg" : ""); } count:2];
}
- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
    [self callDeviceRef:@"photo" push:^(lua_State *L){ lua_pushboolean(L, 0); lua_pushstring(L, ""); } count:2];
}
- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    if (central.state == CBManagerStatePoweredOn) [central scanForPeripheralsWithServices:nil options:@{CBCentralManagerScanOptionAllowDuplicatesKey: @NO}];
    else [self log:@"البلوتوث غير مفعّل"];
}
- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral advertisementData:(NSDictionary<NSString *,id> *)advertisementData RSSI:(NSNumber *)RSSI {
    NSString *name = peripheral.name ?: advertisementData[CBAdvertisementDataLocalNameKey] ?: @"";
    NSString *ident = peripheral.identifier.UUIDString ?: @"";
    double rssi = RSSI.doubleValue;
    [self callDeviceRef:@"bluetooth" push:^(lua_State *L){
        lua_newtable(L);
        lua_pushstring(L,[name UTF8String]); lua_setfield(L,-2,"name");
        lua_pushstring(L,[ident UTF8String]); lua_setfield(L,-2,"id");
        lua_pushnumber(L,rssi); lua_setfield(L,-2,"rssi");
    } count:1];
}
- (void)captureOutput:(AVCaptureOutput *)output didOutputMetadataObjects:(NSArray<__kindof AVMetadataObject *> *)metadataObjects fromConnection:(AVCaptureConnection *)connection {
    for (AVMetadataObject *obj in metadataObjects) {
        if ([obj isKindOfClass:AVMetadataMachineReadableCodeObject.class]) {
            NSString *value = [(AVMetadataMachineReadableCodeObject *)obj stringValue] ?: @"";
            [self closeQR];
            [self callDeviceRef:@"qr" push:^(lua_State *L){ lua_pushstring(L, [value UTF8String]); } count:1];
            return;
        }
    }
}
- (void)gameButton:(UIButton *)sender {
    if (!_L) return;
    lua_rawgeti(_L, LUA_REGISTRYINDEX, (int)sender.tag);
    if (lua_pcall(_L, 0, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(_L, -1) ?: "error"]]; lua_pop(_L, 1); }
}
@end

@implementation LGWeakLinkTarget
- (void)tick:(CADisplayLink *)link { [self.host frame:link]; }
@end

#ifdef LUAU_STANDALONE_MAIN
@interface LuauAppDelegate : UIResponder <UIApplicationDelegate> @end
@implementation LuauAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options { return YES; }
- (UISceneConfiguration *)application:(UIApplication *)application configurationForConnectingSceneSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:@"Default Configuration" sessionRole:session.role];
    c.delegateClass = NSClassFromString(@"LuauSceneDelegate"); return c;
}
@end
@interface LuauSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end
@implementation LuauSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    LuauGameViewController *vc = [LuauGameViewController new];
    vc.projectPath = NSBundle.mainBundle.bundlePath;
    self.window.rootViewController = vc;
    [self.window makeKeyAndVisible];
}
@end
int main(int argc, char *argv[]) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(LuauAppDelegate.class)); }
}
#endif

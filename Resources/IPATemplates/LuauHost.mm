// Demo Studio Luau game host (MIT Luau runtime vendored separately).
// Used both for the in-Studio live preview and inside generated Luau IPAs.
#import <UIKit/UIKit.h>
#import <SceneKit/SceneKit.h>
#import <SceneKit/ModelIO.h>
#import <ModelIO/ModelIO.h>
#import <QuartzCore/QuartzCore.h>
#include "lua.h"
#include "lualib.h"
#include "luacode.h"
#include <cstring>
#include <cstdlib>

@interface LuauGameViewController : UIViewController
@property (nonatomic, copy) NSString *projectPath;
@property (nonatomic, copy) void (^logHandler)(NSString *line);
@property (nonatomic, readonly) double currentFPS;
- (void)reloadGame;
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
@end

@implementation LuauGameViewController {
    lua_State *_L;
    int _updateRef, _touchRef;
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
    [self reloadGame];
    _linkTarget = [LGWeakLinkTarget new]; _linkTarget.host = self;
    _displayLink = [CADisplayLink displayLinkWithTarget:_linkTarget selector:@selector(tick:)];
    [_displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    _joystickBase.frame = CGRectMake(24, b.size.height - 150, 120, 120);
}
- (void)dealloc {
    [_displayLink invalidate];
    if (_L) { lua_close(_L); _L = nullptr; }
    [_luaNodes removeAllObjects];
    if (gHost == self) gHost = nil;
}
- (void)setPaused:(BOOL)paused { _pausedGame = paused; _displayLink.paused = paused; }
- (void)joystickPan:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:_joystickBase];
    CGFloat len = hypot(t.x, t.y), max = 42;
    if (len > max) { t.x *= max / len; t.y *= max / len; }
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) t = CGPointZero;
    _joystickKnob.center = CGPointMake(60 + t.x, 60 + t.y);
    _joystickValue = CGPointMake(t.x / max, t.y / max);
}
- (void)lookPan:(UIPanGestureRecognizer *)g {
    if (!_L || _touchRef == LUA_NOREF) return;
    CGPoint t = [g translationInView:_sceneView];
    [g setTranslation:CGPointZero inView:_sceneView];
    lua_rawgeti(_L, LUA_REGISTRYINDEX, _touchRef);
    lua_pushnumber(_L, t.x); lua_pushnumber(_L, t.y);
    if (lua_pcall(_L, 2, 0, 0) != 0) { [self log:[NSString stringWithUTF8String:lua_tostring(_L, -1) ?: "error"]]; lua_pop(_L, 1); }
}
- (void)frame:(CADisplayLink *)link {
    CFTimeInterval now = link.timestamp;
    double dt = _lastTime ? now - _lastTime : 1.0 / 60;
    _lastTime = now;
    if (dt > 0) _fps = _fps * 0.92 + (1.0 / dt) * 0.08;
    if (!_L || _updateRef == LUA_NOREF || _pausedGame) return;
    lua_rawgeti(_L, LUA_REGISTRYINDEX, _updateRef);
    lua_pushnumber(_L, MIN(dt, 0.05));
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
- (void)reloadGame {
    if (_L) { lua_close(_L); _L = nullptr; }
    [_luaNodes removeAllObjects];
    _updateRef = LUA_NOREF; _touchRef = LUA_NOREF;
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
    [_cameraNode lookAt:SCNVector3Make(0, 1, 0)];
    [_scene.rootNode addChildNode:_cameraNode];
    SCNNode *sun = [SCNNode node];
    sun.light = [SCNLight light]; sun.light.type = SCNLightTypeDirectional;
    sun.light.intensity = 1100; sun.light.castsShadow = YES;
    sun.light.shadowMode = SCNShadowModeDeferred; sun.light.shadowRadius = 4;
    sun.eulerAngles = SCNVector3Make(-0.9, 0.6, 0);
    [_scene.rootNode addChildNode:sun];
    SCNNode *ambient = [SCNNode node];
    ambient.light = [SCNLight light]; ambient.light.type = SCNLightTypeAmbient;
    ambient.light.intensity = 420;
    [_scene.rootNode addChildNode:ambient];
    _sceneView.scene = _scene;
    _sceneView.pointOfView = _cameraNode;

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
        SCNSphere *g = [SCNSphere sphereWithRadius:luaL_optnumber(L, 4, 0.5)]; g.segmentCount = 48;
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
    addFn("model", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        NSString *rel = [NSString stringWithUTF8String:luaL_checkstring(L, 1)];
        NSString *path = [host.projectPath stringByAppendingPathComponent:rel];
        MDLAsset *asset = [[MDLAsset alloc] initWithURL:[NSURL fileURLWithPath:path]];
        SCNScene *modelScene = asset ? [SCNScene sceneWithMDLAsset:asset] : nil;
        SCNNode *n = [SCNNode node];
        if (modelScene) for (SCNNode *child in [modelScene.rootNode.childNodes copy]) [n addChildNode:child];
        else [host log:[NSString stringWithFormat:@"تعذر تحميل المجسم: %@", rel]];
        n.position = SCNVector3Make(lua_tonumber(L, 2), lua_tonumber(L, 3), lua_tonumber(L, 4));
        [host.scene.rootNode addChildNode:n];
        [host pushNode:L node:n]; return 1;
    });
    addFn("camera", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        host.cameraNode.position = SCNVector3Make(lua_tonumber(L, 1), lua_tonumber(L, 2), lua_tonumber(L, 3));
        [host.cameraNode lookAt:SCNVector3Make(luaL_optnumber(L, 4, 0), luaL_optnumber(L, 5, 1), luaL_optnumber(L, 6, 0))];
        return 0;
    });
    addFn("sky", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        host.scene.background.contents = LGColor(L, 1);
        host.scene.fogColor = LGColor(L, 1); return 0;
    });
    addFn("label", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        host.hudLabel.text = [NSString stringWithUTF8String:luaL_checkstring(L, 1)]; return 0;
    });
    addFn("button", [](lua_State *L) -> int {
        LuauGameViewController *host = gHost;
        NSString *title = [NSString stringWithUTF8String:luaL_checkstring(L, 1)];
        lua_pushvalue(L, 2); int ref = lua_ref(L, -1); lua_pop(L, 1);
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:title forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:17];
        b.backgroundColor = [UIColor.systemGreenColor colorWithAlphaComponent:0.85];
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        b.layer.cornerRadius = 14;
        CGFloat w = MAX(84, title.length * 13.0);
        CGFloat y = host.view.bounds.size.height - 96 - host.buttonRefs.count * 62;
        b.frame = CGRectMake(host.view.bounds.size.width - w - 20, y, w, 52);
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
    lua_setglobal(L, "Game");

    NSString *entry = [self.projectPath stringByAppendingPathComponent:@"main.luau"];
    if ([self runScriptAtPath:entry chunkName:@"main.luau"]) lua_pop(L, 1);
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

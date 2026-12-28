#!/usr/bin/env python3
"""Assemble DemoStudio-SelfBuild.zip: Demo Studio as a Studio project.

Run in CI after scripts/build.py has produced
build/device/DemoStudio.app. The zip is a normal Demo Studio IPA
project (IPAProject.json + Sources/ + Extensions/ + Frameworks/ +
Libraries/ + Resources/) that build 79 can open and build on device:

- Host: the exact Objective-C sources build.py compiles (parsed from
  build.py so the list cannot drift), the two Live Activity Swift
  files (mixed host Swift, module DemoStudioLiveActivity), and
  MBProgressHUD. Headers for libgit2/iSH/libarchive ride in include/.
- Extensions/Share: Objective-C share extension, app-group
  entitlements, no embedded linking.
- Extensions/Activity: Swift WidgetKit/Live Activity extension,
  minimumIOS 16.1, no embedded linking.
- Frameworks/: only the two frameworks the host actually links
  (ios_system, plus libLLVM via -needed_framework), copied from the
  built app (LLVM 14 already symbol-isolated by build.py) and
  pinned by checksums.json. The dlopen-only frameworks (clang, lld,
  perl, ToolchainKit) ride in Resources/Frameworks/ instead: the
  resource copy lands them in app/Frameworks/ for the existing
  privateFrameworksPath dlopen paths, but the builder never links
  them, so lld does not parse their generated stubs (ToolchainKit
  alone is ~132k symbols). This mirrors scripts/build.py, which
  links only ios_system + needed libLLVM.
- Libraries/: libgit2.a, libtweakforge_classdump.a and the iSH static
  libraries from the build manifest, pinned by checksums.json.
- Resources/: the built app's payload resources verbatim (SDK.zip,
  ClangInclude, iSH rootfs, templates, Assets.car, ...), excluding
  the executable, PlugIns, Frameworks and Info.plist.

Nothing here proves the on-device build; it only packages the inputs
honestly and fails loudly when a piece is missing. Signing stays
outside Studio, with three App IDs (host + share + activity) and the
shared app group.
"""
import argparse
import hashlib
import json
import pathlib
import re
import shutil
import sys
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[1]

parser = argparse.ArgumentParser()
parser.add_argument('--app', type=pathlib.Path,
                    default=ROOT / 'build/device/DemoStudio.app',
                    help='Built DemoStudio.app from scripts/build.py')
parser.add_argument('--output', type=pathlib.Path,
                    default=ROOT / 'build/DemoStudio-SelfBuild.zip')
parser.add_argument('--staging', type=pathlib.Path,
                    default=ROOT / 'build/selfbuild-staging')
args = parser.parse_args()

APP = args.app
PROJECT = args.staging / 'DemoStudio-SelfBuild'


def die(message):
    raise SystemExit('make_selfbuild_project: ' + message)


def require(path, what):
    if not path.exists():
        die('missing %s: %s (run scripts/build.py first)' % (what, path))
    return path


def sha256(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def copy_file(source, destination):
    require(source, 'source file')
    destination.parent.mkdir(parents=True, exist_ok=True)
    # copy2 follows symlinks: the project must contain real files only.
    shutil.copy2(source, destination)


def copy_tree(source, destination):
    require(source, 'source tree')
    # symlinks=False dereferences links; a dangling link raises here
    # instead of shipping a broken project.
    shutil.copytree(source, destination, dirs_exist_ok=True,
                    symlinks=False)


# --- Version: single source of truth is scripts/build.py. ---
build_py = (ROOT / 'scripts/build.py').read_text(encoding='utf-8')
version_match = re.search(r"'CFBundleShortVersionString':\s*'([^']+)'",
                          build_py)
build_match = re.search(r"'CFBundleVersion':\s*'([^']+)'", build_py)
google_client_match = re.search(
    r"GOOGLE_OAUTH_CLIENT_ID\s*=\s*'([^']+)'", build_py)
google_reversed_match = re.search(
    r"GOOGLE_OAUTH_REVERSED_ID\s*=\s*'([^']+)'", build_py)
if not google_client_match or not google_reversed_match:
    die('could not parse Google OAuth client from scripts/build.py')
GOOGLE_CLIENT_ID = google_client_match.group(1)
GOOGLE_REVERSED_ID = google_reversed_match.group(1)
if not version_match or not build_match:
    die('could not parse version/build from scripts/build.py')
VERSION = version_match.group(1)
BUILD = build_match.group(1)
print('Self-build project for Demo Studio %s (%s)' % (VERSION, BUILD),
      flush=True)

require(APP, 'built app')
require(APP / 'DemoStudio', 'host executable')
require(APP / 'Frameworks/ToolchainKit.framework/ToolchainKit',
        'ToolchainKit framework')
require(APP / 'SDK.zip', 'embedded SDK archive')
require(APP / 'Assets.car', 'precompiled Assets.car')

if args.staging.exists():
    shutil.rmtree(args.staging)
PROJECT.mkdir(parents=True)

# --- Host sources: exactly what build.py compiles into the host. ---
# App/DemoEditor.m is compiled by build.py as a separate injected
# dylib, never linked into the host: excluding it here stops the
# self-build from compiling the MRC editor (with its constructor
# and clock interpose) into Demo Studio itself. The ready-made
# DemoEditor.dylib still ships via the payload resources below.
host_sources = sorted(set(re.findall(r"'(App/[^']+\.m)'", build_py))
                      - {'App/DemoEditor.m'})
if len(host_sources) < 40:
    die('parsed only %d host sources from build.py; refusing to guess'
        % len(host_sources))
for relative in host_sources:
    copy_file(ROOT / relative, PROJECT / 'Sources' / relative)
# App/Incoming/*.m is globbed by build.py, not listed literally.
for source in sorted((ROOT / 'App/Incoming').glob('*.m')):
    copy_file(source, PROJECT / 'Sources/App/Incoming' / source.name)
# Every App header (and .inc) so imports resolve like the CI build.
for pattern in ('*.h', '*.inc'):
    for header in sorted((ROOT / 'App').rglob(pattern)):
        copy_file(header,
                  PROJECT / 'Sources' / header.relative_to(ROOT))
copy_file(ROOT / 'Vendor/MBProgressHUD/MBProgressHUD.m',
          PROJECT / 'Sources/Vendor/MBProgressHUD/MBProgressHUD.m')
for header in sorted((ROOT / 'Vendor/MBProgressHUD').glob('*.h')):
    copy_file(header, PROJECT / 'Sources/Vendor/MBProgressHUD' / header.name)
# Mixed host Swift: Live Activity manager + attributes. The module
# name must match the Activity extension's module (see IPAProject.json
# swiftModule and Extensions/Activity displayName below).
for name in ('ZSBuildActivityAttributes.swift',
             'ZSBuildActivityManager.swift'):
    copy_file(ROOT / 'LiveActivity' / name,
              PROJECT / 'Sources/LiveActivity' / name)

# --- Headers for the prebuilt static libraries. ---
copy_tree(ROOT / 'Vendor/libgit2/include', PROJECT / 'include/libgit2')
for header in sorted((ROOT / 'Vendor/iSH').rglob('*.h')):
    copy_file(header,
              PROJECT / 'include/ish' / header.relative_to(ROOT / 'Vendor/iSH'))
meson_headers = ROOT / 'build/ish/device/meson'
require(meson_headers, 'iSH meson generated headers')
for header in sorted(meson_headers.rglob('*.h')):
    copy_file(header,
              PROJECT / 'include/ish-meson' / header.relative_to(meson_headers))
for header in sorted((ROOT / 'Vendor/libarchive-headers').glob('*.h')):
    copy_file(header, PROJECT / 'include/libarchive' / header.name)
    # Host sources import these by relative path
    # (../Vendor/libarchive-headers/archive.h from Sources/App), so
    # the tree must also exist at Sources/Vendor/ exactly as in repo.
    copy_file(header,
              PROJECT / 'Sources/Vendor/libarchive-headers' / header.name)
# App/GitUI.m and App/Studio.m include ../tests/*.inc by relative
# path; mirror them at Sources/tests/.
for include in sorted((ROOT / 'tests').glob('*.inc')):
    copy_file(include, PROJECT / 'Sources/tests' / include.name)


# --- Minimal declaration headers for frameworks absent from SDK 16.4. ---
# The enhanced SDK 16.4 inside Studio has no WebKit, JavaScriptCore or
# AuthenticationServices framework at all (no headers, no .tbd in the
# tracked SDK), yet Studio's sources import all three (attempt 2 on
# device died at GitDiffView.m: 'WebKit/WebKit.h' file not found).
# Linking already resolves them from the downloaded SDK fallback
# search path (mixed Swift host) and the system at run time, so the
# package only needs declarations covering the API surface the
# sources actually use. They ride in include/, an existing -I path,
# so no Studio builder change is needed.
STUB_HEADERS = {
    'WebKit/WebKit.h': "#pragma once\n// Minimal WebKit declarations for the self-build package.\n//\n// The enhanced SDK 16.4 shipped inside Demo Studio has no WebKit\n// framework at all (no headers, no .tbd), yet Studio's own sources\n// import <WebKit/WebKit.h>. The real framework is linked at build\n// time from the downloaded SDK fallback search path (mixed Swift\n// host) and resolved from the system at run time; only the\n// declarations below, covering exactly the API surface Studio's\n// sources use, are needed to compile against SDK 16.4.\n#import <Foundation/Foundation.h>\n#import <UIKit/UIKit.h>\n\nNS_ASSUME_NONNULL_BEGIN\n\n@class WKWebView, WKWebViewConfiguration, WKWebsiteDataStore;\n@class WKUserContentController, WKNavigation, WKNavigationAction;\n@class WKNavigationResponse, WKFrameInfo, WKWindowFeatures;\n@class WKScriptMessage, WKContentWorld, WKHTTPCookieStore;\n@class WKSnapshotConfiguration;\n\ntypedef NS_ENUM(NSInteger, WKNavigationActionPolicy) {\n    WKNavigationActionPolicyCancel = 0,\n    WKNavigationActionPolicyAllow = 1,\n};\ntypedef NS_ENUM(NSInteger, WKNavigationResponsePolicy) {\n    WKNavigationResponsePolicyCancel = 0,\n    WKNavigationResponsePolicyAllow = 1,\n};\n\n@protocol WKNavigationDelegate <NSObject>\n@optional\n- (void)webView:(WKWebView *)webView\n    decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction\n                    decisionHandler:\n                        (void (^)(WKNavigationActionPolicy))decisionHandler;\n- (void)webView:(WKWebView *)webView\n    decidePolicyForNavigationResponse:(WKNavigationResponse *)navigationResponse\n                      decisionHandler:\n                          (void (^)(WKNavigationResponsePolicy))decisionHandler;\n- (void)webView:(WKWebView *)webView\n    didFinishNavigation:(nullable WKNavigation *)navigation;\n- (void)webView:(WKWebView *)webView\n    didFailNavigation:(nullable WKNavigation *)navigation\n            withError:(NSError *)error;\n- (void)webView:(WKWebView *)webView\n    didFailProvisionalNavigation:(nullable WKNavigation *)navigation\n                       withError:(NSError *)error;\n- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView;\n@end\n\n@protocol WKUIDelegate <NSObject>\n@optional\n- (nullable WKWebView *)webView:(WKWebView *)webView\n    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration\n               forNavigationAction:(WKNavigationAction *)navigationAction\n                    windowFeatures:(WKWindowFeatures *)windowFeatures;\n@end\n\n@protocol WKScriptMessageHandler <NSObject>\n- (void)userContentController:(WKUserContentController *)userContentController\n      didReceiveScriptMessage:(WKScriptMessage *)message;\n@end\n\n@protocol WKHTTPCookieStoreObserver <NSObject>\n- (void)cookiesDidChangeInCookieStore:(WKHTTPCookieStore *)cookieStore;\n@end\n\n@interface WKFrameInfo : NSObject\n@property (nonatomic, readonly, getter=isMainFrame) BOOL mainFrame;\n@property (nonatomic, readonly, copy) NSURLRequest *request;\n@end\n\n@interface WKNavigationAction : NSObject\n@property (nonatomic, readonly, copy) NSURLRequest *request;\n@property (nonatomic, readonly, nullable) WKFrameInfo *targetFrame;\n@property (nonatomic, readonly) BOOL shouldPerformDownload;\n@end\n\n@interface WKNavigationResponse : NSObject\n@property (nonatomic, readonly, copy) NSURLResponse *response;\n@end\n\n@interface WKNavigation : NSObject\n@end\n\n@interface WKWindowFeatures : NSObject\n@end\n\n@interface WKScriptMessage : NSObject\n@property (nonatomic, readonly, copy) id body;\n@property (nonatomic, readonly, copy) NSString *name;\n@property (nonatomic, readonly) WKFrameInfo *frameInfo;\n@end\n\n@interface WKContentWorld : NSObject\n@property (class, nonatomic, readonly) WKContentWorld *defaultClientWorld;\n@end\n\n@interface WKHTTPCookieStore : NSObject\n- (void)addObserver:(id<WKHTTPCookieStoreObserver>)observer;\n- (void)removeObserver:(id<WKHTTPCookieStoreObserver>)observer;\n- (void)getAllCookies:\n    (void (^)(NSArray<NSHTTPCookie *> *))completionHandler;\n@end\n\n@interface WKWebsiteDataStore : NSObject\n@property (class, nonatomic, readonly)\n    WKWebsiteDataStore *nonPersistentDataStore;\n@property (nonatomic, readonly) WKHTTPCookieStore *httpCookieStore;\n@end\n\n@interface WKUserContentController : NSObject\n- (void)addScriptMessageHandler:(id<WKScriptMessageHandler>)scriptMessageHandler\n                           name:(NSString *)name;\n- (void)removeScriptMessageHandlerForName:(NSString *)name;\n@end\n\n@interface WKWebViewConfiguration : NSObject\n@property (nonatomic, strong) WKWebsiteDataStore *websiteDataStore;\n@property (nonatomic, readonly, strong)\n    WKUserContentController *userContentController;\n@end\n\n@interface WKSnapshotConfiguration : NSObject\n@end\n\n@interface WKWebView : UIView\n- (instancetype)initWithFrame:(CGRect)frame\n                configuration:(WKWebViewConfiguration *)configuration;\n@property (nonatomic, readonly, copy) WKWebViewConfiguration *configuration;\n@property (nonatomic, weak, nullable) id<WKNavigationDelegate> navigationDelegate;\n@property (nonatomic, weak, nullable) id<WKUIDelegate> UIDelegate;\n@property (nonatomic, readonly, nullable, copy) NSURL *URL;\n@property (nonatomic, readonly) UIScrollView *scrollView;\n@property (nonatomic, readonly, getter=isLoading) BOOL loading;\n@property (nonatomic, readonly) double estimatedProgress;\n@property (nonatomic, readonly) BOOL canGoBack;\n@property (nonatomic, readonly) BOOL canGoForward;\n@property (nonatomic, readonly, nullable, copy) NSString *title;\n- (nullable WKNavigation *)goBack;\n- (nullable WKNavigation *)goForward;\n- (nullable WKNavigation *)reload;\n- (nullable WKNavigation *)loadRequest:(NSURLRequest *)request;\n- (nullable WKNavigation *)loadFileURL:(NSURL *)URL\n              allowingReadAccessToURL:(NSURL *)readAccessURL;\n- (void)stopLoading;\n- (void)evaluateJavaScript:(NSString *)javaScriptString\n         completionHandler:\n             (void (^ _Nullable)(id _Nullable, NSError * _Nullable))completionHandler;\n- (void)evaluateJavaScript:(NSString *)javaScriptString\n                   inFrame:(nullable WKFrameInfo *)frame\n            inContentWorld:(WKContentWorld *)contentWorld\n         completionHandler:\n             (void (^)(id _Nullable, NSError * _Nullable))completionHandler;\n- (void)takeSnapshotWithConfiguration:\n            (nullable WKSnapshotConfiguration *)snapshotConfiguration\n                    completionHandler:\n                        (void (^)(UIImage * _Nullable, NSError * _Nullable))completionHandler;\n@end\n\nNS_ASSUME_NONNULL_END\n",
    'JavaScriptCore/JavaScriptCore.h': "#pragma once\n// Minimal JavaScriptCore declarations for the self-build package;\n// see WebKit/WebKit.h in this package for why these exist. Covers\n// exactly the API surface Studio's sources use (OAuth response\n// parsing in IPAStudio.m). The real framework is linked from the\n// downloaded SDK fallback and resolved from the system at run time.\n#import <Foundation/Foundation.h>\n\nNS_ASSUME_NONNULL_BEGIN\n\n@class JSContext, JSValue;\n\n@interface JSValue : NSObject\n- (nullable JSValue *)callWithArguments:(NSArray *)arguments;\n- (nullable NSDictionary *)toDictionary;\n@property (nonatomic, readonly, copy) NSString *toString;\n@end\n\n@interface JSContext : NSObject\n@property (nonatomic, copy, nullable)\n    void (^exceptionHandler)(JSContext *context, JSValue *exception);\n- (JSValue *)evaluateScript:(NSString *)script;\n- (JSValue *)evaluateScript:(NSString *)script\n              withSourceURL:(nullable NSURL *)sourceURL;\n- (JSValue *)objectForKeyedSubscript:(id)key;\n@end\n\nNS_ASSUME_NONNULL_END\n",
    'AuthenticationServices/AuthenticationServices.h': "#pragma once\n// Minimal AuthenticationServices declarations for the self-build\n// package; see WebKit/WebKit.h in this package for why these exist.\n// Covers exactly the API surface Studio's sources use (GitHub\n// ASWebAuthenticationSession sign-in in IPAStudio.m). The real\n// framework is linked from the downloaded SDK fallback and resolved\n// from the system at run time.\n#import <Foundation/Foundation.h>\n#import <UIKit/UIKit.h>\n\nNS_ASSUME_NONNULL_BEGIN\n\n@class ASWebAuthenticationSession;\n\ntypedef UIWindow *ASPresentationAnchor;\n\ntypedef NS_ENUM(NSInteger, ASWebAuthenticationSessionErrorCode) {\n    ASWebAuthenticationSessionErrorCodeCanceledLogin = 1,\n};\n\n@protocol ASWebAuthenticationPresentationContextProviding <NSObject>\n- (ASPresentationAnchor)presentationAnchorForWebAuthenticationSession:\n    (ASWebAuthenticationSession *)session;\n@end\n\n@interface ASWebAuthenticationSession : NSObject\n- (instancetype)initWithURL:(NSURL *)URL\n          callbackURLScheme:(nullable NSString *)callbackURLScheme\n          completionHandler:(void (^)(NSURL * _Nullable callbackURL,\n                                      NSError * _Nullable error))completionHandler;\n@property (nonatomic, weak, nullable)\n    id<ASWebAuthenticationPresentationContextProviding>\n        presentationContextProvider;\n@property (nonatomic) BOOL prefersEphemeralWebBrowserSession;\n- (BOOL)start;\n- (void)cancel;\n@end\n\nNS_ASSUME_NONNULL_END\n",
}
for relative, content in sorted(STUB_HEADERS.items()):
    destination = PROJECT / 'include' / relative
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(content, encoding='utf-8')

# Include paths: every Sources directory that carries a header, plus
# the library header roots. Relative, as build 79 requires.
include_paths = ['include', 'include/libgit2', 'include/ish',
                 'include/ish-meson', 'include/libarchive']
sources_root = PROJECT / 'Sources'
header_dirs = sorted({
    str(path.parent.relative_to(PROJECT))
    for path in sources_root.rglob('*.h')})
include_paths = ['Sources'] + header_dirs + include_paths

# --- Extensions. ---
share_dir = PROJECT / 'Extensions/Share'
# Keep the repo-relative layout inside the extension so quoted
# imports resolve: ShareExtension/*.m import ../App/Incoming/*.h and
# ../Vendor/libarchive-headers/*.h. Every directory directly under
# Extensions/ is built as an extension, so the mirrored trees must
# live inside Extensions/Share/, not beside it.
for source in sorted((ROOT / 'ShareExtension').iterdir()):
    if source.is_file():
        copy_file(source, share_dir / 'ShareExtension' / source.name)
for name in ('TFShareTransfer.m', 'TFShareTransfer.h',
             'TFShareGroups.m', 'TFShareGroups.h', 'TFIncoming.h'):
    copy_file(ROOT / 'App/Incoming' / name,
              share_dir / 'App/Incoming' / name)
for header in sorted((ROOT / 'Vendor/libarchive-headers').glob('*.h')):
    copy_file(header,
              share_dir / 'Vendor/libarchive-headers' / header.name)
(share_dir / 'Extension.json').write_text(json.dumps({
    'displayName': 'DemoStudioShare',
    'bundleIDSuffix': 'share',
    'principalClass': 'ShareViewController',
    'extensionPoint': 'com.apple.share-services',
    'minimumIOS': '15.0',
    'frameworks': 'UniformTypeIdentifiers',
    'libraries': 'archive',
    'linkEmbedded': False,
    'embeddedFrameworks': '',
    'entitlements': {
        'com.apple.security.application-groups':
            ['group.com.demo.studio.share'],
    },
    'infoPlist': {
        'NSExtension': {
            'NSExtensionPointIdentifier': 'com.apple.share-services',
            'NSExtensionPrincipalClass': 'ShareViewController',
            'NSExtensionAttributes': {
                'NSExtensionActivationRule': {
                    'NSExtensionActivationSupportsFileWithMaxCount': 20,
                },
            },
        },
    },
}, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')

activity_dir = PROJECT / 'Extensions/Activity'
for name in ('ZSBuildActivityAttributes.swift',
             'ZSBuildLiveActivityWidget.swift'):
    copy_file(ROOT / 'LiveActivity' / name, activity_dir / name)
(activity_dir / 'Extension.json').write_text(json.dumps({
    # displayName sets the appex/executable name and therefore the
    # Swift module, which must equal the host swiftModule below.
    'displayName': 'DemoStudioLiveActivity',
    'bundleIDSuffix': 'activity',
    'extensionPoint': 'com.apple.widgetkit-extension',
    'minimumIOS': '16.1',
    'frameworks': 'WidgetKit,ActivityKit,SwiftUI',
    'linkEmbedded': False,
    'embeddedFrameworks': '',
}, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')

# --- Embedded frameworks from the built app (already isolated). ---
# Only ios_system + libLLVM go in Frameworks/ (host-linked, pinned
# by checksums.json). clang/lld/perl/ToolchainKit are dlopen-only
# (main.m / ZSSwiftSDK.m resolve them under privateFrameworksPath,
# i.e. app/Frameworks/); keeping them in Resources/Frameworks/
# copies them verbatim to exactly that place without the builder
# linking them into the host. Their framework Info.plist files are
# skipped by the resource copy, which dlopen by binary path does
# not need.
linked_framework_names = ['ios_system', 'libLLVM']
dlopen_framework_names = ['clang', 'lld', 'perl', 'ToolchainKit']
framework_checksums = {}
for name in linked_framework_names:
    bundle = APP / 'Frameworks' / (name + '.framework')
    require(bundle / name, name + ' framework binary')
    copy_tree(bundle, PROJECT / 'Frameworks' / (name + '.framework'))
    framework_checksums[name + '.framework/' + name] = sha256(
        PROJECT / 'Frameworks' / (name + '.framework') / name)
(PROJECT / 'Frameworks/checksums.json').write_text(
    json.dumps(framework_checksums, indent=2, sort_keys=True) + '\n',
    encoding='utf-8')
for name in dlopen_framework_names:
    bundle = APP / 'Frameworks' / (name + '.framework')
    require(bundle / name, name + ' framework binary')
    copy_tree(bundle,
              PROJECT / 'Resources/Frameworks' / (name + '.framework'))

# --- Prebuilt static libraries. ---
library_sources = [
    ROOT / 'build/git-device/libgit2.a',
    ROOT / 'build/classdump-device/libtweakforge_classdump.a',
]
ish_manifest_path = ROOT / 'build/ish/device/manifest.json'
require(ish_manifest_path, 'iSH build manifest')
ish_manifest = json.loads(ish_manifest_path.read_text(encoding='utf-8'))
ish_libraries = ish_manifest.get('libraries') or {}
if not ish_libraries:
    die('iSH manifest lists no libraries: ' + str(ish_manifest_path))
for name, digest in sorted(ish_libraries.items()):
    library = ROOT / 'build/ish/device' / name
    require(library, 'iSH library ' + name)
    if sha256(library) != digest:
        die('iSH library digest mismatch: ' + name)
    library_sources.append(library)
library_checksums = {}
for library in library_sources:
    require(library, 'static library')
    destination = PROJECT / 'Libraries' / library.name
    if destination.exists():
        die('duplicate static library name: ' + library.name)
    copy_file(library, destination)
    library_checksums[library.name] = sha256(destination)
(PROJECT / 'Libraries/checksums.json').write_text(
    json.dumps(library_checksums, indent=2, sort_keys=True) + '\n',
    encoding='utf-8')

# --- Payload resources from the built app, verbatim. ---
skip_entries = {'DemoStudio', 'PlugIns', 'Frameworks', 'Info.plist',
                'PkgInfo', 'embedded.mobileprovision', '_CodeSignature'}
resources_dir = PROJECT / 'Resources'
resources_dir.mkdir(parents=True, exist_ok=True)
for entry in sorted(APP.iterdir()):
    if entry.name in skip_entries:
        continue
    if entry.is_dir():
        copy_tree(entry, resources_dir / entry.name)
    elif entry.is_file():
        copy_file(entry, resources_dir / entry.name)
for required in ('SDK.zip', 'SDKResource.plist', 'ClangInclude',
                 'Assets.car', 'commands.plist', 'LICENSE.txt',
                 'DownloadResources.json', 'FLEXPlugin', 'iSH'):
    require(resources_dir / required, 'payload resource ' + required)

# --- Project settings, matching the build.py host command. ---
config = {
    'displayName': 'Demo Studio',
    'bundleID': 'com.demo.studio',
    'version': VERSION,
    'build': BUILD,
    'minimumIOS': '15.0',
    'sdkVersion': '16.4',
    'projectType': 'objc',
    'swiftModule': 'DemoStudioLiveActivity',
    'iconName': 'AppIcon',
    'frameworks': ','.join([
        'Network', 'CoreImage', 'AVFoundation', 'UserNotifications',
        'AuthenticationServices', 'Security', 'CoreFoundation',
        'UIKit', 'CoreGraphics', 'QuartzCore', 'Foundation',
        'UniformTypeIdentifiers', 'WebKit', 'JavaScriptCore',
        'PhotosUI', 'ImageIO',
    ]),
    'weakFrameworks': 'BackgroundTasks,ActivityKit,WidgetKit',
    'libraries': 'iconv,compression,archive,sqlite3,resolv',
    'defines': ['DYLIX_HAS_ISH=1'],
    'includePaths': include_paths,
    'compilerFlags': [],
    'linkerFlags': ['-Wl,-needed_framework,libLLVM',
                    '-Wl,-rpath,/usr/lib/swift'],
    # Host links only ios_system from Frameworks/; libLLVM loads via
    # -needed_framework above, and the dlopen-only frameworks are not
    # in Frameworks/ at all (see Resources/Frameworks layout).
    'linkEmbedded': True,
    'embeddedFrameworks': 'ios_system',
    'entitlements': {
        'com.apple.developer.kernel.increased-memory-limit': True,
        'com.apple.security.application-groups':
            ['group.com.demo.studio.share'],
    },
    # Mirrors the info dict in scripts/build.py (DT* stamps are left
    # to the builder: a self-built app honestly stamps SDK 16.4).
    'infoPlist': {
        'CFBundleName': 'Demo Studio',
        'CFBundleDisplayName': 'Demo Studio',
        'CFBundleDevelopmentRegion': 'ar',
        'CFBundleLocalizations': ['ar', 'en'],
        'CFBundleDocumentTypes': [{
            'CFBundleTypeName': 'Demo Studio Files',
            'CFBundleTypeRole': 'Editor',
            'LSHandlerRank': 'Alternate',
            'LSItemContentTypes': ['public.data', 'public.archive',
                                   'public.source-code'],
        }],
        'CFBundleURLTypes': [{
            'CFBundleURLName': 'Demo Studio Incoming',
            'CFBundleURLSchemes': ['demostudio', GOOGLE_REVERSED_ID],
        }],
        'ZSGoogleOAuthClientID': GOOGLE_CLIENT_ID,
        'UIApplicationSceneManifest': {
            'UIApplicationSupportsMultipleScenes': False,
            'UISceneConfigurations': {
                'UIWindowSceneSessionRoleApplication': [{
                    'UISceneConfigurationName': 'Demo Studio',
                    'UISceneClassName': 'UIWindowScene',
                    'UISceneDelegateClassName':
                        'DemoStudioSceneDelegate',
                }],
            },
        },
        'UIDeviceFamily': [1, 2],
        'NSAppTransportSecurity': {'NSAllowsArbitraryLoads': True},
        'UILaunchScreen': {},
        'NSSupportsLiveActivities': True,
        'NSSupportsLiveActivitiesFrequentUpdates': True,
        'UIFileSharingEnabled': True,
        'LSSupportsOpeningDocumentsInPlace': True,
        'UISupportedInterfaceOrientations': [
            'UIInterfaceOrientationPortrait',
            'UIInterfaceOrientationLandscapeLeft',
            'UIInterfaceOrientationLandscapeRight',
        ],
    },
}
(PROJECT / 'IPAProject.json').write_text(
    json.dumps(config, ensure_ascii=False, indent=2) + '\n',
    encoding='utf-8')

(PROJECT / 'README.md').write_text('''# بناء Demo Studio داخل Demo Studio

هذا المشروع هو Demo Studio نفسه بصيغة مشروع IPA داخل الستوديو
(نسخة 79 فأحدث). لم يُثبت بناؤه على الجهاز بعد؛ هذه أول محاولة.

## الخطوات

1. ثبّت نسخة 79 من الستوديو ووقّعها كالعادة خارج الستوديو.
2. من الإعدادات ← البناء ← Swift SDK نزّل SDK بحساب Apple الخاص بك
   (مرة واحدة؛ المضيف فيه ملفات Swift وامتداد Live Activity Swift).
3. أعد تشغيل الستوديو قبل البناء (رابط Swift الداخلي يعمل مرة
   واحدة في كل جلسة، والامتداد يحتاجه).
4. استورد هذا الملف المضغوط مشروعاً جديداً، وتأكد من الاسم
   Demo Studio والحزمة com.demo.studio والإصدار في سجل البناء.
5. ابنِ. الحمولة كبيرة (~460 MB موارد + إطارات جاهزة)؛ البناء
   والنسخ والتغليف قد يأخذ وقتاً طويلاً ومساحة كبيرة.
6. وقّع الناتج خارج الستوديو بشهادتك: يحتاج ثلاثة معرّفات تطبيق
   (المضيف و.share و.activity) ومجموعة التطبيق
   group.com.demo.studio.share في ملفي المضيف وامتداد المشاركة.

## ملاحظات صادقة

- Objective-C يُجمَّع بـ SDK Demo المطوّر 16.4 وSwift بـ SDK
  المنزَّل؛ ختم SDK في الناتج 16.4.
- الإطارات والمكتبات جاهزة ومثبّتة بالبصمة (checksums.json)؛
  لا CMake ولا Meson ولا actool على الجهاز، وAssets.car جاهز.
- أي فشل: أرسل سجل البناء كاملاً، ولا تعيد البناء قبل تشخيصه.
''', encoding='utf-8')

# --- Guard-aware import extraction for both audits. ---
# Vendored headers (libarchive) include <windows.h> under #ifdef
# _WIN32; that branch never compiles on iOS, so flagging it is a
# false positive. Track preprocessor conditionals and skip imports
# inside branches guarded by a foreign-platform macro. Everything
# else stays strict.
FOREIGN_PLATFORM_MACROS = (
    '_WIN32', '_WIN64', 'WIN32', 'WIN64', '_MSC_VER', '__MINGW32__',
    '__MINGW64__', '__CYGWIN__', '__ANDROID__', '__linux__',
    '__FreeBSD__', '__OpenBSD__', '__NetBSD__', '__sun', '_AIX',
)


def _foreign_guard(condition):
    """True if condition requires a foreign platform; False if it
    requires its absence; None if unrelated."""
    for macro in FOREIGN_PLATFORM_MACROS:
        if re.search(r'!\s*(?:defined\s*\(?\s*)?' + macro + r'\b',
                     condition):
            return False
        if re.search(r'\b' + macro + r'\b', condition):
            return True
    return None


def unguarded_imports(text, pattern):
    """Imports matching pattern outside foreign-platform branches."""
    found = []
    stack = []  # per level: True while current branch is foreign-only
    for line in text.splitlines():
        directive = re.match(r'\s*#\s*(ifdef|ifndef|if|elif|else|endif)\b'
                             r'\s*(.*)', line)
        if directive:
            kind, rest = directive.groups()
            if kind in ('ifdef', 'ifndef', 'if'):
                foreign = _foreign_guard(rest)
                if kind == 'ifndef' and foreign is not None:
                    foreign = not foreign
                stack.append(foreign is True)
            elif kind == 'elif' and stack:
                stack[-1] = _foreign_guard(rest) is True
            elif kind == 'else' and stack:
                # #else may compile on iOS; keep the audit strict.
                stack[-1] = False
            elif kind == 'endif' and stack:
                stack.pop()
            continue
        if any(stack):
            continue
        found += re.findall(pattern, line)
    return found


# --- Audit quoted imports: every relative path must resolve. ---
# Attempt 1 on device failed on ../Vendor/libarchive-headers because
# headers were only in include/. Fail here instead of on device.
missing_imports = []
for area in ('Sources', 'Extensions'):
    for source in sorted((PROJECT / area).rglob('*')):
        if source.suffix not in ('.m', '.mm', '.c', '.cpp', '.h', '.inc'):
            continue
        text = source.read_text(encoding='utf-8', errors='ignore')
        for imported in unguarded_imports(
                text, r'#(?:import|include)\s*"([^"]+)"'):
            if '/' not in imported:
                continue  # bare name: same dir / header_dirs -I paths
            candidates = [source.parent / imported]
            candidates += [PROJECT / base / imported
                           for base in include_paths]
            if not any(c.resolve().exists() if '..' in imported
                       else c.exists() for c in candidates):
                missing_imports.append('%s -> %s' % (
                    source.relative_to(PROJECT), imported))
if missing_imports:
    die('unresolved quoted imports:\n  ' + '\n  '.join(missing_imports))
print('Quoted-import audit: all relative paths resolve', flush=True)


# --- Audit angle-bracket imports against SDK 16.4 + package paths. ---
# Attempt 2 died on <WebKit/WebKit.h>: the tracked enhanced SDK has
# no such framework. Resolve every <...> import the way the device
# compile does (SDK frameworks/usr/include, ClangInclude, project
# include paths, embedded Frameworks/) and fail here, in CI, instead
# of one file at a time on device.
sdk_root = ROOT / 'Resources/SDK'
missing_angle = []
for area in ('Sources', 'Extensions'):
    for source in sorted((PROJECT / area).rglob('*')):
        if source.suffix not in ('.m', '.mm', '.c', '.cpp', '.h', '.inc'):
            continue
        text = source.read_text(encoding='utf-8', errors='ignore')
        for imported in unguarded_imports(
                text, r'#(?:import|include)\s*<([A-Za-z0-9_./+-]+)>'):
            candidates = [PROJECT / base / imported
                          for base in include_paths]
            candidates += [
                sdk_root / 'usr/include' / imported,
                sdk_root / 'usr/include/c++/v1' / imported,
                ROOT / 'Resources/ClangInclude' / imported,
            ]
            if '/' in imported:
                framework, rest = imported.split('/', 1)
                candidates += [
                    sdk_root / 'System/Library/Frameworks' /
                    (framework + '.framework') / 'Headers' / rest,
                    PROJECT / 'Frameworks' /
                    (framework + '.framework') / 'Headers' / rest,
                ]
            if not any(c.exists() for c in candidates):
                missing_angle.append('%s -> <%s>' % (
                    source.relative_to(PROJECT), imported))
if missing_angle:
    die('unresolved angle-bracket imports:\n  ' +
        '\n  '.join(sorted(set(missing_angle))))
print('Angle-import audit: all imports resolve against SDK 16.4 '
      'and package headers', flush=True)

# --- Verify staging, then stream the zip. ---
file_count = 0
total_bytes = 0
for path in PROJECT.rglob('*'):
    if path.is_symlink():
        die('symlink in staging project: ' + str(path))
    if path.is_file():
        file_count += 1
        total_bytes += path.stat().st_size
print('Staging: %d files, %d bytes raw' % (file_count, total_bytes),
      flush=True)

args.output.parent.mkdir(parents=True, exist_ok=True)
temporary = args.output.with_suffix(args.output.suffix + '.tmp')
with zipfile.ZipFile(temporary, 'w', zipfile.ZIP_DEFLATED,
                     compresslevel=6) as archive:
    for path in sorted(PROJECT.rglob('*')):
        if path.is_file():
            archive.write(path, path.relative_to(args.staging))
temporary.replace(args.output)
print('Wrote %s' % args.output)
print('Size: %d bytes' % args.output.stat().st_size)
print('SHA-256: %s' % sha256(args.output))

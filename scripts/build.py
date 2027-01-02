#!/usr/bin/env python3
"""Build a simulator app or unsigned device IPA with the embedded iOS toolchain."""
import argparse
import os
import pathlib
import plistlib
import shutil
import subprocess
import sys
import zipfile
import hashlib
import json
import base64
import re
import struct
import zlib
from build_sdk import select_sdk
from signing_profiles import load_profile, signing_plan

ROOT = pathlib.Path(__file__).resolve().parents[1]
# Google iOS OAuth client for bundle com.demo.studio. Swap both values
# together when the new client is created in Google Cloud.
GOOGLE_OAUTH_CLIENT_ID = '763030917538-viqnitgcdjpklsj6ouqfupbecoomt24v.apps.googleusercontent.com'
GOOGLE_OAUTH_REVERSED_ID = 'com.googleusercontent.apps.763030917538-viqnitgcdjpklsj6ouqfupbecoomt24v'
# Firebase (Build 91, REST only, no SDK). Fill all three from the Firebase
# console iOS app registration (GoogleService-Info.plist: API_KEY,
# PROJECT_ID, GOOGLE_APP_ID) after the console steps in docs/FIREBASE.md.
# Empty = Firebase off: rows hidden, app behaves as build 90. Never invent
# values here; a partial set also leaves Firebase off.
FIREBASE_API_KEY = 'AIzaSyD8LrEcCuAvJ4LFtxHoIfjvAAZ4_n3068M'
FIREBASE_PROJECT_ID = 'zenith-studio-519006'
FIREBASE_APP_ID = '1:763030917538:ios:88729c8506613a36a722fb'
parser = argparse.ArgumentParser()
parser.add_argument('--simulator', action='store_true')
parser.add_argument('--sdk-root', type=pathlib.Path, help='Real platform SDK used for compilation and linking (not the embedded tweak SDK)')
parser.add_argument('--identity', default='-')
parser.add_argument('--profile', type=pathlib.Path)
parser.add_argument('--share-profile', type=pathlib.Path, help='Provisioning profile for the Share Extension')
parser.add_argument('--bundle-id', default='com.demo.studio')
args = parser.parse_args()
profile_rights = None
if not args.simulator and args.identity != '-':
    if not all([args.profile, args.share_profile]):
        parser.error('证书签名必须提供 --profile 和 --share-profile；主应用和分享扩展需要分别匹配的描述文件。')
    try:
        profile_rights = signing_plan(args.bundle_id, *[load_profile(p) for p in [args.profile, args.share_profile]])
    except (ValueError, subprocess.CalledProcessError, plistlib.InvalidFileException) as error:
        parser.error(str(error))
elif any([args.profile, args.share_profile]):
    parser.error('描述文件仅用于真实证书签名，请同时设置 --identity；模拟器/待重签名包不嵌入描述文件。')
platform = 'simulator' if args.simulator else 'device'
sdk = 'iphonesimulator' if args.simulator else 'iphoneos'
arch = 'x86_64' if args.simulator else 'arm64'
installed_sdk = pathlib.Path(subprocess.check_output(['xcrun', '--sdk', sdk, '--show-sdk-path'], text=True).strip())
bundled_sdk = pathlib.Path(os.environ.get('DYLIX_SDK_26_0', str(ROOT.parent / 'SDKDownloads/iOS-SDKs-26/iPhoneOS26.0.sdk')))
try:
    actual_sdk, sdk_settings = select_sdk(sdk, installed_sdk, bundled_sdk, args.sdk_root)
except ValueError as error:
    parser.error(str(error))
if actual_sdk != installed_sdk.resolve():
    args.sdk_root = actual_sdk
sysroot = str(actual_sdk)

app = ROOT / 'build' / platform / 'DemoStudio.app'
if app.exists():
    shutil.rmtree(app)
app.mkdir(parents=True, exist_ok=True)
shutil.copyfile(ROOT / 'LICENSE', app / 'LICENSE.txt')
frameworks = app / 'Frameworks'
frameworks.mkdir(exist_ok=True)
names = ['ios_system', 'libLLVM', 'clang', 'lld'] + ([] if args.simulator else ['perl', 'ToolchainKit'])
if args.simulator:
    print('WARNING: simulator build has no ToolchainKit; Swift builds are device-only in build 69.', flush=True)
for name in names:
    bundle = pathlib.Path(os.environ.get('DEMO_TOOLCHAIN_ROOT', str(ROOT))) / 'Vendor' / (name + '.xcframework')
    info = plistlib.loads((bundle / 'Info.plist').read_bytes())
    match = next(x for x in info['AvailableLibraries']
                 if x['SupportedPlatform'] == 'ios' and arch in x['SupportedArchitectures']
                 and x.get('SupportedPlatformVariant', '') == ('simulator' if args.simulator else ''))
    source = bundle / match['LibraryIdentifier'] / match['LibraryPath']
    dest = frameworks / source.name
    shutil.copytree(source, dest, dirs_exist_ok=True)
if not args.simulator:
    lock = json.loads((ROOT / 'dependencies.lock.json').read_text())
    toolchain_assets = lock.get('toolchainKit', {}).get('assets', [])
    if len(toolchain_assets) != 2 or any(
            not a.get('url', '').startswith('https://')
            or len(a.get('sha256', '')) != 64
            or any(c not in '0123456789abcdef' for c in a['sha256'])
            for a in toolchain_assets):
        raise SystemExit('ToolchainKit assets are not pinned '
                         '(dependencies.lock.json toolchainKit.assets needs two '
                         'https URLs with SHA-256 pins). Fetch them with '
                         'scripts/fetch_toolchain.py. Refusing to ship without Swift.')
    toolchain_kit = frameworks / 'ToolchainKit.framework'
    if not (toolchain_kit / 'ToolchainKit').is_file():
        raise SystemExit('ToolchainKit.framework missing; run scripts/fetch_toolchain.py. '
                         'Refusing to ship without Swift.')
    if not (toolchain_kit / 'ResourceDir').is_dir():
        raise SystemExit('ToolchainKit.framework/ResourceDir missing; the Swift frontend '
                         'needs the bundled resource dir. Refusing to ship without Swift.')
    for path in toolchain_kit.rglob('*'):
        lowered = path.name.lower()
        if (lowered.startswith('libclang_rt') or 'plugin' in lowered
                or lowered.endswith('.sdk')
                or 'macro' in [part.lower() for part in path.relative_to(toolchain_kit).parts]):
            raise SystemExit('ToolchainKit must not ship libclang_rt, macro plugins or an '
                             'Apple SDK: ' + str(path))
commands = {name: [f'{framework}.framework/{framework}', 'main', '', 'no']
            for name, framework in [('clang', 'clang'), ('ld64.lld', 'lld')]}
(app / 'commands.plist').write_bytes(plistlib.dumps(commands))
(app / 'commandDictionary.plist').write_bytes(plistlib.dumps({}))
(app / 'extraCommandsDictionary.plist').write_bytes(plistlib.dumps(commands))
# SDK archives are inert linker inputs, not code to sign. ldid mistakes a fat
# static archive for a fat executable and aborts with "Unknown header magic".
# Keep the complete SDK losslessly compressed, and materialize it in app caches.
for sdk_version, sdk_root, sdk_stem in [
    ('16.4', ROOT / 'Resources/SDK', 'SDK'),
]:
    metadata = plistlib.loads((sdk_root / 'SDKSettings.plist').read_bytes())
    if metadata.get('Version') != sdk_version:
        raise SystemExit('Embedded SDK metadata mismatch: ' + str(sdk_root))
    sdk_cache = ROOT / 'build' / ('embedded-' + sdk_stem + '.zip')
    if not sdk_cache.exists() or sdk_cache.stat().st_mtime < max(p.stat().st_mtime for p in sdk_root.rglob('*') if p.is_file()):
        sdk_temp = sdk_cache.with_name(sdk_cache.name + '.' + str(os.getpid()) + '.tmp')
        with zipfile.ZipFile(sdk_temp, 'w', zipfile.ZIP_DEFLATED) as archive:
            for path in sorted(sdk_root.rglob('*')):
                if path.is_file() and not any(part == '.DS_Store' or part == '__MACOSX' or part.startswith('._') for part in path.relative_to(sdk_root).parts):
                    archive.write(path, path.relative_to(sdk_root))
        sdk_temp.replace(sdk_cache)
    if sdk_version == '16.4':
        shutil.copyfile(sdk_cache, app / (sdk_stem + '.zip'))
    (app / (sdk_stem + 'Resource.plist')).write_bytes(plistlib.dumps({
        'version': sdk_version,
        'sha256': hashlib.sha256(sdk_cache.read_bytes()).hexdigest(),
    }))
resource_headers = ROOT / 'Resources/ClangInclude'
shutil.copytree(resource_headers, app / 'ClangInclude', dirs_exist_ok=True)
perl_config = (ROOT / 'Resources/Perl/Config.pm').read_text()
assert '$^V eq 5.34.0' in perl_config and "dlsrc => 'dl_none.xs'" in perl_config, 'Expected iOS Perl 5.34.0 modules'
resources = ['CompatibilityRules', 'ThirdPartyNotices', 'Editor', 'IPATemplates', 'GitDiff', 'logos', 'Include', 'Perl', 'SampleProject', 'SampleObjectiveC', 'SampleMultiProject', 'FLEXProject', 'VendorFrameworks', 'Terminal', 'SwiftSDK', 'LuauRuntime']
if args.simulator:
    resources.append('SampleLogosGenerated')
    resources.append('SampleMultiObjectiveC')
for resource in resources:
    shutil.copytree(ROOT / 'Resources' / resource, app / resource, dirs_exist_ok=True,
                    ignore=shutil.ignore_patterns('.git', '*.bundle', '*.dylib', '*.a', '*.o'))
# Alpine userspace and signed offline developer kit used by the embedded runtime.
ish_rootfs = ROOT / 'Resources' / 'iSH'
if ish_rootfs.exists():
    for stem, helper in [('developer-tools','fetch_ish_packages.py'),('reverse-tools','fetch_reverse_tools.py')]:
        kit=ish_rootfs/(stem+'.tar');index=ish_rootfs/(stem+'.json')
        # Optional tool archives are downloaded after installation; validate local copies when present.
        if kit.is_file():
            manifest=json.loads(index.read_text())
            if manifest.get('architecture')!='aarch64' or hashlib.sha256(kit.read_bytes()).hexdigest()!=manifest.get('sha256'):
                raise SystemExit('Offline '+stem+' manifest/hash mismatch')
    shutil.copytree(ish_rootfs, app / 'iSH', dirs_exist_ok=True,
                    ignore=shutil.ignore_patterns('developer-tools.tar', 'reverse-tools.tar', 'GuestTools'))
from prepare_download_resources import prepare as prepare_optional_resources
(app / 'DownloadResources.json').write_text(json.dumps(prepare_optional_resources(), ensure_ascii=False, indent=2))
flex_source = ROOT / 'Resources/FLEXPlugin'
flex_manifest = json.loads((flex_source / 'manifest.json').read_text(encoding='utf-8'))
flex_dest = app / 'FLEXPlugin'
flex_dest.mkdir(exist_ok=True)
for entry in flex_manifest['files'].values():
    source = flex_source / entry['name']
    if source.name != entry['name'] or hashlib.sha256(source.read_bytes()).hexdigest() != entry['sha256']:
        raise SystemExit('Bundled FLEX package is missing or does not match manifest: ' + str(source))
    shutil.copy2(source, flex_dest / source.name)
shutil.copy2(flex_source / 'manifest.json', flex_dest / 'manifest.json')
if args.profile:
    shutil.copy2(args.profile, app / 'embedded.mobileprovision')
info = {
    'CFBundleExecutable': 'DemoStudio', 'CFBundleIdentifier': args.bundle_id,
    'CFBundleName': 'Demo Studio', 'CFBundleDisplayName': 'Demo Studio',
    'CFBundleDevelopmentRegion': 'ar', 'CFBundleLocalizations': ['ar', 'en'],
    'CFBundlePackageType': 'APPL', 'CFBundleShortVersionString': '1.3.7', 'CFBundleVersion': '319',
    'CFBundleDocumentTypes': [{'CFBundleTypeName':'Demo Studio Files','CFBundleTypeRole':'Editor','LSHandlerRank':'Alternate','LSItemContentTypes':['public.data','public.archive','public.source-code']}],
    'CFBundleURLTypes': [{'CFBundleURLName':'Demo Studio Incoming','CFBundleURLSchemes':['demostudio',GOOGLE_OAUTH_REVERSED_ID]}],
    'ZSGoogleOAuthClientID': GOOGLE_OAUTH_CLIENT_ID,
    'ZSFirebaseAPIKey': FIREBASE_API_KEY,
    'ZSFirebaseProjectID': FIREBASE_PROJECT_ID,
    'ZSFirebaseAppID': FIREBASE_APP_ID,
    'UIApplicationSceneManifest': {
        'UIApplicationSupportsMultipleScenes': False,
        'UISceneConfigurations': {
            'UIWindowSceneSessionRoleApplication': [{
                'UISceneConfigurationName': 'Demo Studio',
                'UISceneClassName': 'UIWindowScene',
                'UISceneDelegateClassName': 'DemoStudioSceneDelegate',
            }],
        },
    },
    'MinimumOSVersion': '15.0', 'UIDeviceFamily': [1, 2],
    'NSMicrophoneUsageDescription': 'Demo Studio uses the microphone only when you tap voice dictation in smart search, to turn your speech into a search request.',
    'NSSpeechRecognitionUsageDescription': 'Demo Studio uses speech recognition only when you tap voice dictation in smart search, to turn your speech into a search request.',
    'NSAppTransportSecurity': {'NSAllowsArbitraryLoads': True},
    'UILaunchScreen': {}, 'NSSupportsLiveActivities': True,
    'NSSupportsLiveActivitiesFrequentUpdates': True, 'UIFileSharingEnabled': True, 'LSSupportsOpeningDocumentsInPlace': True,
    'UISupportedInterfaceOrientations': ['UIInterfaceOrientationPortrait', 'UIInterfaceOrientationLandscapeLeft', 'UIInterfaceOrientationLandscapeRight'],
    'CFBundleSupportedPlatforms': ['iPhoneSimulator' if args.simulator else 'iPhoneOS'],
}

def _png_pixels(data):
    """Decode an 8-bit RGB/RGBA PNG to (w, h, RGBA bytes) with stdlib only."""
    assert data[:8] == b'\x89PNG\r\n\x1a\n'
    pos, idat, w, h, depth, ctype = 8, b'', 0, 0, 0, 0
    while pos < len(data):
        ln = struct.unpack('>I', data[pos:pos+4])[0]
        kind = data[pos+4:pos+8]; chunk = data[pos+8:pos+8+ln]
        if kind == b'IHDR':
            w, h, depth, ctype = struct.unpack('>IIBB', chunk[:10])
        elif kind == b'IDAT':
            idat += chunk
        pos += 12 + ln
    assert depth == 8 and ctype in (2, 6), (depth, ctype)
    ch = 4 if ctype == 6 else 3
    raw = zlib.decompress(idat); stride = w * ch
    out = bytearray(w * h * 4); prev = bytearray(stride); i = 0
    for y in range(h):
        f = raw[i]; i += 1
        line = bytearray(raw[i:i+stride]); i += stride
        for x in range(stride):
            a = line[x-ch] if x >= ch else 0
            b = prev[x]
            c = prev[x-ch] if x >= ch else 0
            if f == 1: line[x] = (line[x] + a) & 255
            elif f == 2: line[x] = (line[x] + b) & 255
            elif f == 3: line[x] = (line[x] + (a + b) // 2) & 255
            elif f == 4:
                pp = a + b - c
                pa, pb, pc = abs(pp-a), abs(pp-b), abs(pp-c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                line[x] = (line[x] + pr) & 255
        prev = line
        for x in range(w):
            src = x * ch; dst = (y * w + x) * 4
            out[dst:dst+3] = line[src:src+3]
            out[dst+3] = line[src+3] if ch == 4 else 255
    return w, h, bytes(out)

def _png_encode(w, h, rgba):
    raw = b''.join(b'\x00' + rgba[y*w*4:(y+1)*w*4] for y in range(h))
    def chunk(kind, payload):
        c = kind + payload
        return struct.pack('>I', len(payload)) + c + struct.pack('>I', zlib.crc32(c) & 0xffffffff)
    return (b'\x89PNG\r\n\x1a\n'
            + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 6, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(raw, 6)) + chunk(b'IEND', b''))

def _icon_png(size):
    """Chosen Demo icon (base64 in App/AppIcon2027.h) flattened on
    black and bilinearly resized; app icons must not carry alpha."""
    header = (ROOT / 'App/AppIcon2027.h').read_text()
    b64 = ''.join(re.findall(r'"([A-Za-z0-9+/=]+)"', header))
    sw, sh, px = _png_pixels(base64.b64decode(b64))
    out = bytearray(size * size * 4)
    for y in range(size):
        fy = (y + 0.5) * sh / size - 0.5
        y0 = max(0, min(sh - 1, int(fy // 1))); y1 = min(sh - 1, y0 + 1)
        wy = max(0.0, min(1.0, fy - y0))
        for x in range(size):
            fx = (x + 0.5) * sw / size - 0.5
            x0 = max(0, min(sw - 1, int(fx // 1))); x1 = min(sw - 1, x0 + 1)
            wx = max(0.0, min(1.0, fx - x0))
            dst = (y * size + x) * 4
            for ch in range(3):
                def comp(xx, yy):
                    i = (yy * sw + xx) * 4
                    a = px[i+3] / 255.0
                    return px[i+ch] * a  # composite over black
                v = (comp(x0,y0)*(1-wx)*(1-wy) + comp(x1,y0)*wx*(1-wy)
                     + comp(x0,y1)*(1-wx)*wy + comp(x1,y1)*wx*wy)
                out[dst+ch] = max(0, min(255, round(v)))
            out[dst+3] = 255
    return _png_encode(size, size, bytes(out))

def _demo_icon_catalog():
    """Copy the asset catalog and regenerate every AppIcon size from
    the chosen Demo icon so no old icon can remain primary."""
    dest = ROOT / 'build' / platform / 'DemoAssets.xcassets'
    if dest.exists(): shutil.rmtree(dest)
    shutil.copytree(ROOT / 'Resources/Assets.xcassets', dest)
    iconset = dest / 'AppIcon.appiconset'
    contents = json.loads((iconset / 'Contents.json').read_text())
    cache = {}
    for image in contents['images']:
        pts = float(image['size'].split('x')[0])
        scale = int(image['scale'].rstrip('x'))
        px = int(round(pts * scale))
        if px not in cache: cache[px] = _icon_png(px)
        (iconset / image['filename']).write_bytes(cache[px])
    return dest

icon_info = ROOT / 'build' / platform / 'icons-info.plist'
asset_result = subprocess.run(['xcrun', 'actool', '--compile', str(app), '--platform', sdk,
                '--minimum-deployment-target', '15.0', '--app-icon', 'AppIcon',
                '--target-device', 'iphone', '--target-device', 'ipad',
                '--output-partial-info-plist', str(icon_info),
                str(_demo_icon_catalog())])
if asset_result.returncode:
    previous_ipa = ROOT / 'build' / f"Demo-Studio-previous-unsigned.ipa"
    catalog = ROOT / 'Resources/Assets.xcassets'
    newest_asset = max((p.stat().st_mtime for p in catalog.rglob('*') if p.is_file()), default=0)
    if not previous_ipa.exists() or previous_ipa.stat().st_mtime < newest_asset or not icon_info.exists():
        raise SystemExit('Asset catalog compilation failed and no current packaged assets are available')
    with zipfile.ZipFile(previous_ipa) as previous:
        (app / 'Assets.car').write_bytes(previous.read('Payload/DemoStudio.app/Assets.car'))
    print('actool failed; reused unchanged Assets.car from the previous IPA', flush=True)
info.update(plistlib.loads(icon_info.read_bytes()))
(app / 'Info.plist').write_bytes(plistlib.dumps(info))
sdk_version = sdk_settings['Version']
if args.sdk_root and sdk not in sdk_settings.get('SupportedTargets', {}):
    parser.error('SDK platform does not match build target: ' + sdk)
info['DTSDKName'] = sdk + sdk_version
info['DTPlatformVersion'] = sdk_version
(app / 'Info.plist').write_bytes(plistlib.dumps(info))
print('Build SDK: ' + sysroot + ' (' + sdk_version + ')', flush=True)
gitlib = ROOT / 'build' / ('git-' + platform) / 'libgit2.a'
if not gitlib.exists():
    subprocess.run(['python3', str(ROOT / 'scripts/build_git.py'), '--platform', platform], check=True)
classdumplib = ROOT / 'build' / ('classdump-' + platform) / 'libtweakforge_classdump.a'
subprocess.run(['python3', str(ROOT / 'scripts/build_classdump.py'), '--platform', platform], check=True)
# Live Activity manager (Swift) linked into the app; ActivityKit is weak-linked
# because the app still supports iOS 15 while Live Activities need iOS 16.1+.
swift_target = ('x86_64-apple-ios15.0-simulator' if args.simulator else 'arm64-apple-ios15.0')
activity_object = ROOT / 'build' / platform / 'ZSBuildActivityManager.o'
subprocess.run(['xcrun', '--sdk', sdk, 'swiftc', '-parse-as-library', '-emit-object', '-whole-module-optimization',
                '-target', swift_target, '-sdk', sysroot, '-module-name', 'DemoStudioLiveActivity',
                str(ROOT / 'LiveActivity/ZSBuildActivityAttributes.swift'),
                str(ROOT / 'LiveActivity/ZSBuildActivityManager.swift'),
                '-o', str(activity_object)], check=True)
if not activity_object.is_file():
    raise SystemExit('Swift Live Activity object was not produced: ' + str(activity_object))
# Query target info for the actual Swift target. Without -target/-sdk, swiftc
# reports the host (macOS zippered) runtime paths, and the linker then pulls
# macosx libswiftCompatibility*.a archives into the iOS binary.
swift_info = json.loads(subprocess.check_output(
    ['xcrun', '--sdk', sdk, 'swiftc', '-target', swift_target, '-sdk', sysroot,
     '-print-target-info'], text=True))
swift_platform = 'iphonesimulator' if args.simulator else 'iphoneos'
swift_lib_paths = []
for swift_lib_path in swift_info.get('paths', {}).get('runtimeLibraryPaths', []):
    parts = pathlib.PurePath(swift_lib_path).parts
    if any(part in ('macosx', 'maccatalyst') or 'zippered' in part for part in parts):
        raise SystemExit('Swift runtime path is not for ' + swift_platform + ': ' + swift_lib_path)
    if swift_platform in parts or pathlib.Path(swift_lib_path).is_relative_to(pathlib.Path(sysroot)):
        swift_lib_paths.append(swift_lib_path)
if not any(swift_platform in pathlib.PurePath(path).parts for path in swift_lib_paths):
    raise SystemExit('No ' + swift_platform + ' Swift runtime library path in target info: '
                     + repr(swift_info.get('paths', {}).get('runtimeLibraryPaths', [])))
print('Swift runtime library paths: ' + ', '.join(swift_lib_paths), flush=True)
cmd = ['xcrun', '--sdk', sdk, 'clang', '-arch', arch, '-isysroot', sysroot,
       '-mios-simulator-version-min=15.0' if args.simulator else '-miphoneos-version-min=15.0',
       '-fobjc-arc', '-fmodules', '-framework', 'Network', '-framework', 'CoreImage', '-I' + str(ROOT / 'Vendor/libgit2/include'), '-weak_framework', 'BackgroundTasks', '-weak_framework', 'ActivityKit', '-weak_framework', 'WidgetKit', '-framework', 'AVFoundation', '-framework', 'UserNotifications', '-framework', 'CoreMotion', '-framework', 'CoreLocation', '-framework', 'Contacts', '-framework', 'EventKit', '-framework', 'CoreBluetooth', '-framework', 'MapKit', '-framework', 'WebKit', '-framework', 'LocalAuthentication', '-framework', 'CoreImage', '-framework', 'Network', '-framework', 'AuthenticationServices', '-framework', 'Security', '-framework', 'CoreFoundation', '-liconv', '-framework', 'UIKit', '-framework', 'CoreGraphics', '-framework', 'QuartzCore', '-framework', 'Foundation', '-framework', 'UniformTypeIdentifiers', '-framework', 'WebKit', '-framework', 'JavaScriptCore', '-framework', 'SceneKit', '-framework', 'ModelIO', '-lc++', '-I' + str(ROOT / 'Resources/LuauRuntime/VM/include'), '-I' + str(ROOT / 'Resources/LuauRuntime/Compiler/include'), '-I' + str(ROOT / 'Resources/LuauRuntime/Ast/include'), '-I' + str(ROOT / 'Resources/LuauRuntime/Common/include'), '-I' + str(ROOT / 'Resources/LuauRuntime/Bytecode/include'), '-lcompression', '-larchive',
       '-F' + str(frameworks), '-framework', 'ios_system',
       '-Wl,-needed_framework,libLLVM',
       # /usr/lib/swift: the Swift manager object links @rpath/libswift*.dylib;
       # without this rpath dyld kills the app before main() on launch.
       '-Wl,-rpath,@executable_path/Frameworks', '-Wl,-rpath,/usr/lib/swift', str(ROOT / 'App/main.m'), str(ROOT / 'App/Build/TMCBuildCheckpoint.m'), str(ROOT / 'App/Build/TFScreenAwake.m'), str(ROOT / 'App/Build/ZSBuildBackground.m'), str(ROOT / 'App/RuntimeDiagnostics.m'), str(ROOT / 'App/ArchiveImport.m'), str(ROOT / 'App/TheosMakefile.m'), str(ROOT / 'App/DebPackage.m'), str(ROOT / 'App/OutputNaming.m'), str(ROOT / 'App/CompatibilityRepair.m'), str(ROOT / 'App/ZSTheme.m'), str(ROOT / 'App/ZSAccount.m'), str(ROOT / 'App/ZSFirebase.m'), str(ROOT / 'App/ZSAdmin.m'), str(ROOT / 'App/ZSAI.m'), str(ROOT / 'App/Studio.m'), str(ROOT / 'App/StudioLanguage.m'), str(ROOT / 'App/IPAStudio.m'), str(ROOT / 'App/ZSSwiftSDK.m'), str(ROOT / 'App/IPATools.m'), str(ROOT / 'App/IPAProEditor.m'), str(ROOT / 'App/ProjectSafety.m'), str(ROOT / 'App/ProjectTrash.m'), str(ROOT / 'App/GlassSupport.m'), str(ROOT / 'App/GitService.m'), str(ROOT / 'App/GitUI.m'), str(ROOT / 'App/GitHubRepositories.m'), str(ROOT / 'App/GitPATGuide.m'), str(ROOT / 'App/LinkSupport.m'), str(ROOT / 'App/GitAutomation.m'), str(ROOT / 'App/GitDiffView.m'), str(gitlib), str(ROOT / 'Vendor/MBProgressHUD/MBProgressHUD.m'), str(activity_object), '-o', str(app / 'DemoStudio')]
for swift_lib_path in swift_lib_paths:
    # Search path only: these are build-machine toolchain/SDK directories.
    # The Swift runtime itself ships in /usr/lib/swift on device, so no
    # build-machine rpath may be embedded in the app binary.
    cmd.append('-L' + swift_lib_path)
cmd.extend(['-lswiftCore', '-lswiftFoundation', '-lswiftDispatch', '-lswiftObjectiveC', '-lswiftUIKit', '-lswift_Concurrency'])
# iSH host objects are ARM64 only; never link macOS or device archives into a simulator.
ish_enabled = arch == 'arm64'
if ish_enabled:
    ish_dir = ROOT / 'build/ish' / platform
    manifest_path = ish_dir / 'manifest.json'
    from build_ish import source_digest
    cached = json.loads(manifest_path.read_text()) if manifest_path.exists() else {}
    if cached.get('sourceDigest') != source_digest():
        subprocess.run(['python3', str(ROOT / 'scripts/build_ish.py'), '--platform', platform], check=True)
    manifest = json.loads(manifest_path.read_text())
    if manifest.get('platform') != sdk or manifest.get('architecture') != arch or manifest.get('jit') is not False:
        raise SystemExit('iSH platform/architecture manifest does not match app target')
    for name, digest in manifest['libraries'].items():
        library = ish_dir / name
        if hashlib.sha256(library.read_bytes()).hexdigest() != digest:
            raise SystemExit('iSH library digest mismatch: ' + name)
        cmd.append(str(library))
    cmd.extend(['-DDYLIX_HAS_ISH=1', '-I' + str(ROOT / 'Vendor/iSH'), '-I' + str(ish_dir / 'meson'), '-lsqlite3', '-lresolv'])
    shutil.copy2(ROOT / 'Vendor/iSH/LICENSE.md', app / 'iSH-LICENSE.md')
    shutil.copy2(ROOT / 'Vendor/iSH/LICENSE.IOS', app / 'iSH-LICENSE.IOS')
    shutil.copy2(ROOT / 'Vendor/iSH/DYLIX-NOTICE.md', app / 'iSH-NOTICE.md')
    shutil.copy2(manifest_path, app / 'iSH/runtime-manifest.json')
else:
    cmd.append('-DDYLIX_HAS_ISH=0')
application_sources = [
    'App/Terminal/Analysis/Binary/ZSTerminalBinary.m',
    'App/Terminal/Analysis/ClassDump/ZSTerminalClassDump.m',
    'App/Terminal/Analysis/ClassDump/ZSTerminalClassDumpExecution.m',
    'App/Terminal/ZSTerminalHelpers.m',
        'App/Terminal/DXResourceStore.m',
    'App/Terminal/Sandbox/DXLinuxToolBatch.m',
    'App/Terminal/Sandbox/ZSTerminalISHEnvironment.m',
    'App/Terminal/Sandbox/ZSTerminalISHEnvironmentUI.m',
    'App/Terminal/Sandbox/ZSTerminalISHExports.m',
    'App/Terminal/Sandbox/ZSTerminalISHFiles.m',
    'App/Terminal/Sandbox/ZSTerminalISHHub.m',
    'App/Terminal/Sandbox/ZSTerminalISHMirrors.m',
    'App/Terminal/Sandbox/ZSTerminalISHPreview.m',
    'App/Terminal/Sandbox/ZSTerminalISHRootCatalog.m',
    'App/Terminal/Sandbox/ZSTerminalISHRootCatalogUI.m',
    'App/Terminal/Sandbox/ZSTerminalISHRuntime.m',
    'App/Terminal/Sandbox/ZSTerminalISHTerminal.m',
    'App/Terminal/ZSTerminalDirectoryAccess.m',
    'App/Terminal/ZSTerminalArtifactInspection.m',
    'App/Terminal/ZSTerminalDirectoryPickerDiagnostics.m',
    'App/Terminal/ZSTerminalDirectoryRegistry.m',
    'App/Terminal/ZSTerminalDirectoryRegistryUI.m',
]
missing_sources = [source for source in application_sources if not (ROOT / source).is_file()]
if missing_sources:
    raise SystemExit('Missing application source(s): ' + ', '.join(missing_sources))
cmd.extend(str(ROOT / source) for source in application_sources)
cmd.append(str(ROOT / 'App/SDKResources.m'))
# Luau (MIT) + game host: compile C++17 separately so -std does not
# break the Objective-C sources in the main command.
_luau_obj_dir = ROOT / 'build/luau-objects'
_luau_obj_dir.mkdir(parents=True, exist_ok=True)
_luau_includes = []
for _part in ('VM','Compiler','Ast','Common','Bytecode'):
    _luau_includes.append('-I' + str(ROOT / 'Resources/LuauRuntime' / _part / 'include'))
_luau_sources = [ROOT / 'Resources/IPATemplates/LuauHost.mm']
for _part in ('VM','Compiler','Ast','Common','Bytecode'):
    _luau_sources.extend(sorted((ROOT / 'Resources/LuauRuntime' / _part / 'src').glob('*.cpp')))
for _src in _luau_sources:
    _obj = _luau_obj_dir / (_src.parent.parent.name + '-' + _src.stem + '.o')
    subprocess.run(['xcrun', '--sdk', sdk, 'clang++', '-arch', arch, '-isysroot', sysroot,
                    '-mios-simulator-version-min=15.0' if args.simulator else '-miphoneos-version-min=15.0',
                    '-std=gnu++17', '-O2', '-fobjc-arc', '-fcxx-exceptions', '-fexceptions', '-fno-modules' if args.sdk_root else '-fmodules'] + _luau_includes +
                   ['-c', str(_src), '-o', str(_obj)], check=True)
    cmd.append(str(_obj))
cmd.extend(str(p) for p in sorted((ROOT / 'App/Incoming').glob('*.m')))
cmd.extend([str(classdumplib), '-framework', 'PhotosUI', '-framework', 'AuthenticationServices', '-framework', 'ImageIO', '-framework', 'Speech'])
if args.sdk_root:
    # Xcode 16's module loader predates DarwinFoundation's SDK 26 module map.
    # Textual public headers work with this Objective-C app without SDK edits.
    cmd[cmd.index('-fmodules')] = '-fno-modules'
    subframeworks = pathlib.Path(sysroot) / 'System/Library/SubFrameworks'
    if subframeworks.exists():
        cmd.extend(['-F' + str(subframeworks)])
if args.simulator:
    # Simulator Security reads simulated iOS entitlements from this Mach-O section.
    # Keep the host macOS ad-hoc code signature free of restricted entitlements.
    simulated = ROOT / 'build' / 'simulator' / 'simulated-entitlements.plist'
    simulated.write_bytes(plistlib.dumps({
        'application-identifier': 'TMCLOCAL01.' + args.bundle_id,
        'keychain-access-groups': ['TMCLOCAL01.' + args.bundle_id],
    }))
    cmd.extend(['-Xlinker', '-sectcreate', '-Xlinker', '__TEXT', '-Xlinker', '__entitlements', '-Xlinker', str(simulated)])
compile_result = subprocess.run(cmd, capture_output=True, text=True)
if compile_result.stdout:
    print(compile_result.stdout, end='')
if compile_result.stderr:
    print(compile_result.stderr, end='', file=sys.stderr)
if compile_result.returncode:
    for line in (compile_result.stdout + compile_result.stderr).splitlines():
        if 'error:' in line or 'Undefined symbols' in line or line.startswith('ld:'):
            print('::error::' + line.replace('%', '%25').replace('\r', '%0D').replace('\n', '%0A'), flush=True)
    raise SystemExit(compile_result.returncode)
# Demo Editor: compile the complete extracted value-editor source into
# a standalone dylib bundled at the app root. IPA Tools injects this
# exact file into a selected app; it is not linked into Studio itself.
# The original source is manual-reference-counted, so no -fobjc-arc.
demo_editor = app / 'DemoEditor.dylib'
demo_cmd = ['xcrun', '--sdk', sdk, 'clang', '-dynamiclib', '-arch', arch,
            '-isysroot', sysroot,
            '-mios-simulator-version-min=15.0' if args.simulator else '-miphoneos-version-min=15.0',
            '-framework', 'Foundation', '-framework', 'UIKit',
            '-framework', 'CoreGraphics',
            '-Wl,-install_name,@executable_path/Frameworks/DemoEditor.dylib',
            str(ROOT / 'App/DemoEditor.m'), '-o', str(demo_editor)]
subprocess.run(demo_cmd, check=True)
if not demo_editor.is_file() or demo_editor.stat().st_size < 100000:
    raise SystemExit('DemoEditor.dylib was not produced correctly: ' + str(demo_editor))
subprocess.run(['codesign', '--force', '--sign', args.identity, str(demo_editor)], check=True)
print('DemoEditor.dylib: ' + str(demo_editor.stat().st_size) + ' bytes', flush=True)
# Build 71: isolate the embedded LLVM 14 frameworks from ToolchainKit.
# Their identically named weak definitions coalesce process-wide in
# dyld (first loaded wins; libLLVM is a needed framework), which made
# the Swift frontend crash at compile start on device in builds 69/70.
# Rename their symbol namespace before signing; see the script header.
if not args.simulator:
    subprocess.run([sys.executable, str(ROOT / 'scripts/isolate_old_llvm.py')] +
                   [str(frameworks / (name + '.framework') / name)
                    for name in ('libLLVM', 'clang', 'lld')], check=True)
for name in names:
    subprocess.run(['codesign', '--force', '--sign', args.identity, str(frameworks / (name + '.framework'))], check=True)
# Share Extension passes copied files through an explicitly entitled App Group.
# Re-signing must preserve matching group rights in both provisioning profiles.
share = app / 'PlugIns/DemoStudioShare.appex'
share.mkdir(parents=True, exist_ok=True)
share_info = {
 'CFBundleExecutable':'DemoStudioShare','CFBundleIdentifier':args.bundle_id + '.share',
 'CFBundleName':'Demo Studio','CFBundleDisplayName':'Demo Studio','CFBundlePackageType':'XPC!',
 'CFBundleShortVersionString':'1.3.7','CFBundleVersion':info['CFBundleVersion'],
 'MinimumOSVersion':'15.0','UIDeviceFamily':[1,2],
 'CFBundleSupportedPlatforms':info['CFBundleSupportedPlatforms'],
 'DTSDKName':info['DTSDKName'],'DTPlatformVersion':info['DTPlatformVersion'],
 'NSExtension':{'NSExtensionPointIdentifier':'com.apple.share-services',
 'NSExtensionPrincipalClass':'ShareViewController',
 'NSExtensionAttributes':{'NSExtensionActivationRule':{'NSExtensionActivationSupportsFileWithMaxCount':20}}},
}
(share / 'Info.plist').write_bytes(plistlib.dumps(share_info))
share_cmd=['xcrun','--sdk',sdk,'clang','-arch',arch,'-isysroot',sysroot,
 '-mios-simulator-version-min=15.0' if args.simulator else '-miphoneos-version-min=15.0',
 '-fobjc-arc','-fapplication-extension','-framework','UIKit','-framework','Foundation','-framework','UniformTypeIdentifiers',
 '-Wl,-e,_NSExtensionMain',str(ROOT / 'ShareExtension/ShareViewController.m'),str(ROOT / 'ShareExtension/TFShareLauncher.m'),str(ROOT / 'ShareExtension/TFShareFileProvider.m'),str(ROOT / 'ShareExtension/TFShareFolderArchive.m'),'-larchive',str(ROOT / 'App/Incoming/TFShareTransfer.m'),str(ROOT / 'App/Incoming/TFShareGroups.m'),'-o',str(share / 'DemoStudioShare')]
if args.sdk_root:
    share_cmd.append('-F' + str(pathlib.Path(sysroot) / 'System/Library/SubFrameworks'))
if args.share_profile:
    shutil.copy2(args.share_profile, share / 'embedded.mobileprovision')
subprocess.run(share_cmd,check=True)
share_entitlements=ROOT / 'build' / platform / 'share-entitlements.plist'
share_entitlements.write_bytes(plistlib.dumps(profile_rights[1] if profile_rights else {'com.apple.security.application-groups':['group.com.demo.studio.share']}))
sign_flags=[] if args.simulator else ['--entitlements',str(share_entitlements)]
subprocess.run(['codesign','--force','--sign',args.identity,*sign_flags,str(share)],check=True)
# Live Activity / Dynamic Island widget extension (iOS 16.1+).
activity_ext = app / 'PlugIns/DemoStudioLiveActivity.appex'
activity_ext.mkdir(parents=True, exist_ok=True)
activity_info = {
 'CFBundleExecutable':'DemoStudioLiveActivity','CFBundleIdentifier':args.bundle_id + '.activity',
 'CFBundleName':'Demo Studio','CFBundleDisplayName':'Demo Studio','CFBundlePackageType':'XPC!',
 'CFBundleShortVersionString':'1.3.7','CFBundleVersion':info['CFBundleVersion'],
 'MinimumOSVersion':'16.1','UIDeviceFamily':[1,2],
 'CFBundleSupportedPlatforms':info['CFBundleSupportedPlatforms'],
 'DTSDKName':info['DTSDKName'],'DTPlatformVersion':info['DTPlatformVersion'],
 'NSExtension':{'NSExtensionPointIdentifier':'com.apple.widgetkit-extension'},
}
(activity_ext / 'Info.plist').write_bytes(plistlib.dumps(activity_info))
activity_target = ('x86_64-apple-ios16.1-simulator' if args.simulator else 'arm64-apple-ios16.1')
# Extensions must enter through Foundation's _NSExtensionMain (as the Share
# Extension above does); starting at the Swift @main directly traps in
# ExtensionFoundation _EXRunningExtension.shared before any widget code runs.
# -u _main keeps the @main WidgetBundle from being dead-stripped.
subprocess.run(['xcrun', '--sdk', sdk, 'swiftc', '-parse-as-library', '-application-extension',
                '-Xlinker', '-e', '-Xlinker', '_NSExtensionMain',
                '-Xlinker', '-u', '-Xlinker', '_main',
                '-target', activity_target, '-sdk', sysroot, '-module-name', 'DemoStudioLiveActivity',
                str(ROOT / 'LiveActivity/ZSBuildActivityAttributes.swift'),
                str(ROOT / 'LiveActivity/ZSBuildLiveActivityWidget.swift'),
                '-framework', 'WidgetKit', '-framework', 'SwiftUI', '-framework', 'ActivityKit',
                '-o', str(activity_ext / 'DemoStudioLiveActivity')], check=True)
subprocess.run(['codesign','--force','--sign',args.identity,str(activity_ext)],check=True)
main_entitlements={'com.apple.developer.kernel.increased-memory-limit':True,
 'com.apple.security.application-groups':['group.com.demo.studio.share']}
main_ent_path=ROOT / 'build' / platform / 'main-entitlements.plist'
main_ent_path.write_bytes(plistlib.dumps(main_entitlements))
main_sign_flags=['--entitlements',str(main_ent_path)] if not args.simulator else sign_flags
if profile_rights:
    main_rights=ROOT / 'build' / platform / 'main-entitlements.plist'
    main_rights.write_bytes(plistlib.dumps(profile_rights[0]))
    main_sign_flags=['--entitlements',str(main_rights)]
subprocess.run(['codesign','--force','--sign',args.identity,*main_sign_flags,str(app)],check=True)
if not args.simulator:
    package_kind = 'signed' if profile_rights else 'unsigned'
    ipa = ROOT / 'build' / f"Demo-Studio-{info['CFBundleShortVersionString']}-build{info['CFBundleVersion']}-opensource-{package_kind}.ipa"
    with zipfile.ZipFile(ipa, 'w', zipfile.ZIP_DEFLATED) as out:
        for path in app.rglob('*'):
            if path.is_file(): out.write(path, pathlib.Path('Payload') / app.name / path.relative_to(app))
    print(ipa)
else:
    print(app)

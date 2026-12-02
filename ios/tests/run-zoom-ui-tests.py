"""Build a simulator harness around the production zoom view and exercise real touches."""
from pathlib import Path
import os
import struct
import subprocess
import tempfile
import zlib

ios = Path(__file__).resolve().parents[1]
source = (ios / 'PhotosMove/PhotoZoomView.swift').read_text()
zoom = source[source.index('enum PhotoZoomGeometry {'):source.index('private struct SharedPhoto:')]
scroll = source[source.index('private final class PhotoZoomScrollView:'):]
harness = '''
@main struct GestureHarness: App {
    var body: some Scene { WindowGroup { HarnessRoot() } }
}
struct HarnessRoot: View {
    @State private var showing = false
    private let image = UIGraphicsImageRenderer(size: CGSize(width: 1600, height: 900)).image { context in
        UIColor.systemBlue.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 1600, height: 900))
    }
    var body: some View {
        Button("Open") { showing = true }
            .fullScreenCover(isPresented: $showing) {
                ZStack {
                    Color.black.ignoresSafeArea()
                    ZoomablePhoto(image: image, onTap: {}, onDismiss: { showing = false }).ignoresSafeArea()
                }
                .overlay(alignment: .top) { Text("Viewer").foregroundStyle(.white).allowsHitTesting(false) }
            }
    }
}
'''
tests = '''
import XCTest
final class ZoomUITests: XCTestCase {
    var app: XCUIApplication!
    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
        let permission = app.alerts.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Allow Full' OR label CONTAINS[c] 'Allow Access to All'")).firstMatch
        if permission.waitForExistence(timeout: 1) { permission.tap() }
        XCTAssertTrue(app.buttons["Open"].waitForExistence(timeout: 5))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: app.buttons["Open"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed, app.debugDescription)
        app.buttons["Open"].tap()
        XCTAssertTrue(app.staticTexts["Viewer"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.scrollViews.firstMatch.waitForExistence(timeout: 5))
    }
    func leftSwipe(y: CGFloat = 0.5) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: y))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: y)))
    }
    func testLeftSwipeReturns() {
        leftSwipe()
        XCTAssertTrue(app.staticTexts["Viewer"].waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Open"].isHittable)
    }
    func testShortLeftSwipeReturns() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)))
        XCTAssertTrue(app.staticTexts["Viewer"].waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Open"].isHittable)
    }
    func testLeftSwipeFromLetterboxReturns() {
        leftSwipe(y: 0.25)
        XCTAssertTrue(app.staticTexts["Viewer"].waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Open"].isHittable)
    }
    func testZoomedLeftSwipePans() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        leftSwipe()
        XCTAssertFalse(app.staticTexts["Viewer"].waitForNonExistence(timeout: 2))
        XCTAssertTrue(app.staticTexts["Viewer"].exists)
    }
    func testDownwardSwipeReturns() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
        XCTAssertTrue(app.staticTexts["Viewer"].waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Open"].isHittable)
    }
}
'''
project = '''// !$*UTF8*$!
{ archiveVersion=1; classes={}; objectVersion=56; objects={
A10000000000000000000001={isa=PBXFileReference;lastKnownFileType=sourcecode.swift;path=Harness.swift;sourceTree="<group>";};
A10000000000000000000002={isa=PBXFileReference;lastKnownFileType=sourcecode.swift;path=ZoomUITests.swift;sourceTree="<group>";};
A10000000000000000000003={isa=PBXFileReference;explicitFileType=wrapper.application;path=GestureHarness.app;sourceTree=BUILT_PRODUCTS_DIR;};
A10000000000000000000004={isa=PBXFileReference;explicitFileType=wrapper.cfbundle;path=ZoomUITests.xctest;sourceTree=BUILT_PRODUCTS_DIR;};
A10000000000000000000010={isa=PBXGroup;children=(A10000000000000000000001,A10000000000000000000002,A10000000000000000000012);sourceTree="<group>";};
A10000000000000000000012={isa=PBXGroup;children=(A10000000000000000000003,A10000000000000000000004);name=Products;sourceTree="<group>";};
A10000000000000000000021={isa=PBXSourcesBuildPhase;buildActionMask=2147483647;files=(A10000000000000000000031);runOnlyForDeploymentPostprocessing=0;};
A10000000000000000000022={isa=PBXSourcesBuildPhase;buildActionMask=2147483647;files=(A10000000000000000000032);runOnlyForDeploymentPostprocessing=0;};
A10000000000000000000031={isa=PBXBuildFile;fileRef=A10000000000000000000001;};
A10000000000000000000032={isa=PBXBuildFile;fileRef=A10000000000000000000002;};
A10000000000000000000040={isa=PBXNativeTarget;buildConfigurationList=A10000000000000000000060;buildPhases=(A10000000000000000000021);dependencies=();name=GestureHarness;productName=GestureHarness;productReference=A10000000000000000000003;productType="com.apple.product-type.application";};
A10000000000000000000041={isa=PBXNativeTarget;buildConfigurationList=A10000000000000000000061;buildPhases=(A10000000000000000000022);dependencies=(A10000000000000000000080);name=ZoomUITests;productName=ZoomUITests;productReference=A10000000000000000000004;productType="com.apple.product-type.bundle.ui-testing";};
A10000000000000000000050={isa=PBXProject;attributes={LastUpgradeCheck=1500;TargetAttributes={A10000000000000000000041={TestTargetID=A10000000000000000000040;};};};buildConfigurationList=A10000000000000000000062;compatibilityVersion="Xcode 14.0";developmentRegion=en;knownRegions=(en,Base);mainGroup=A10000000000000000000010;productRefGroup=A10000000000000000000012;projectDirPath="";projectRoot="";targets=(A10000000000000000000040,A10000000000000000000041);};
A10000000000000000000060={isa=XCConfigurationList;buildConfigurations=(A10000000000000000000070);defaultConfigurationIsVisible=0;defaultConfigurationName=Debug;};
A10000000000000000000061={isa=XCConfigurationList;buildConfigurations=(A10000000000000000000071);defaultConfigurationIsVisible=0;defaultConfigurationName=Debug;};
A10000000000000000000062={isa=XCConfigurationList;buildConfigurations=(A10000000000000000000072);defaultConfigurationIsVisible=0;defaultConfigurationName=Debug;};
A10000000000000000000070={isa=XCBuildConfiguration;name=Debug;buildSettings={GENERATE_INFOPLIST_FILE=YES;INFOPLIST_KEY_UILaunchScreen_Generation=YES;INFOPLIST_KEY_NSPhotoLibraryUsageDescription="Photo viewer regression test";PRODUCT_NAME="$(TARGET_NAME)";PRODUCT_BUNDLE_IDENTIFIER=com.ccc.tidysync.gestureharness;TARGETED_DEVICE_FAMILY=1;};};
A10000000000000000000071={isa=XCBuildConfiguration;name=Debug;buildSettings={GENERATE_INFOPLIST_FILE=YES;PRODUCT_NAME="$(TARGET_NAME)";PRODUCT_BUNDLE_IDENTIFIER=com.ccc.tidysync.zoomuitests;TEST_TARGET_NAME=GestureHarness;TARGETED_DEVICE_FAMILY=1;};};
A10000000000000000000072={isa=XCBuildConfiguration;name=Debug;buildSettings={SDKROOT=iphoneos;SWIFT_VERSION=5.0;IPHONEOS_DEPLOYMENT_TARGET=18.0;CODE_SIGNING_ALLOWED=NO;};};
A10000000000000000000080={isa=PBXTargetDependency;target=A10000000000000000000040;targetProxy=A10000000000000000000081;};
A10000000000000000000081={isa=PBXContainerItemProxy;containerPortal=A10000000000000000000050;proxyType=1;remoteGlobalIDString=A10000000000000000000040;remoteInfo=GestureHarness;};
};rootObject=A10000000000000000000050;}
'''
scheme = '''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1500" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="NO"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A10000000000000000000041" BuildableName="ZoomUITests.xctest" BlueprintName="ZoomUITests" ReferencedContainer="container:GestureHarness.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction>
<TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES"><Testables><TestableReference skipped="NO"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A10000000000000000000041" BuildableName="ZoomUITests.xctest" BlueprintName="ZoomUITests" ReferencedContainer="container:GestureHarness.xcodeproj"/></TestableReference></Testables></TestAction>
</Scheme>'''
with tempfile.TemporaryDirectory(prefix='tidysync-zoom-ui-') as directory:
    root = Path(directory)
    xcode = root / 'GestureHarness.xcodeproj'
    schemes = xcode / 'xcshareddata/xcschemes'
    schemes.mkdir(parents=True)
    full_page = os.environ.get('ZOOM_TEST_FULL_PAGE') == '1'
    if full_page:
        review = (ios / 'PhotosMove/ReviewView.swift').read_text()
        cache = review[review.index('enum ReviewLayout {'):review.index('struct AssetPage:')]
        style = review[review.index('struct SoftPressStyle:'):review.index('private struct PhotoColorBackdrop:')]
        share = review[review.index('final class PhotoShareItem:'):review.index('struct PlayerLayer:')]
        library = (ios / 'PhotosMove/PhotoLibrary.swift').read_text()
        membership = (ios / 'PhotosMove/MembershipStore.swift').read_text()
        localization = membership[membership.index('enum AppLocalization {'):membership.index('enum TidyStyle {')]
        image_state = os.environ.get('ZOOM_TEST_IMAGE_STATE', 'loaded')
        # Isolate the image provider; exercise the unchanged production viewer and gestures.
        load_start = source.index('    private func loadImage(viewportPixels: CGSize) {')
        depth = 0
        for load_end in range(source.index('{', load_start), len(source)):
            depth += (source[load_end] == '{') - (source[load_end] == '}')
            if depth == 0:
                break
        if image_state == 'loaded':
            load_body = '''
    private func loadImage(viewportPixels: CGSize) {
        image = UIGraphicsImageRenderer(size: CGSize(width: 1600, height: 900)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1600, height: 900))
        }
    }
'''
        elif image_state == 'failed':
            load_body = '    private func loadImage(viewportPixels: CGSize) { loadFailed = true }'
        else:
            load_body = '    private func loadImage(viewportPixels: CGSize) {}'
        viewer_source = source[:load_start] + load_body + source[load_end + 1:]
        full_harness = '''
@main struct GestureHarness: App {
    var body: some Scene { WindowGroup { HarnessRoot() } }
}
struct HarnessRoot: View {
    @State private var showing = false
    @State private var favorite = false
    var body: some View {
        Button("Open") { showing = true }
            .fullScreenCover(isPresented: $showing) {
                PhotoZoomView(asset: PHAsset(), isFavorite: $favorite, canRestore: false, onRestore: {}, shareFile: { nil })
                    .overlay(alignment: .top) { Text("Viewer").foregroundStyle(.white).allowsHitTesting(false) }
            }
    }
}
'''
        (root / 'Harness.swift').write_text('import SwiftUI\nimport UIKit\nimport Photos\nimport AVFoundation\nimport LinkPresentation\n' + localization + viewer_source + library + cache + style + share + full_harness)
        if image_state != 'loaded':
            tests = tests.replace('XCTAssertTrue(app.scrollViews.firstMatch.waitForExistence(timeout: 5))', '')
    else:
        (root / 'Harness.swift').write_text('import SwiftUI\nimport UIKit\n' + zoom + scroll + harness)
    (root / 'ZoomUITests.swift').write_text(tests)
    (xcode / 'project.pbxproj').write_text(project)
    (schemes / 'GestureHarness.xcscheme').write_text(scheme)
    log = ios.parent / ('build/zoom-ui-full-tests.log' if full_page else 'build/zoom-ui-tests.log')
    log.parent.mkdir(exist_ok=True)
    destination = os.environ.get('ZOOM_TEST_DESTINATION', 'platform=iOS Simulator,id=63678962-D3F3-4C74-92CC-D1FD6F46CFB9')
    args = ['-project', str(xcode), '-scheme', 'GestureHarness', '-destination', destination, '-parallel-testing-enabled', 'NO', '-derivedDataPath', str(root / 'DerivedData'), 'CODE_SIGNING_ALLOWED=NO', 'ONLY_ACTIVE_ARCH=YES', 'DEBUG_INFORMATION_FORMAT=dwarf', 'COMPILER_INDEX_STORE_ENABLE=NO']
    if os.environ.get('ZOOM_TEST_ONLY'):
        args.append('-only-testing:ZoomUITests/ZoomUITests/' + os.environ['ZOOM_TEST_ONLY'])
    with log.open('w') as output:
        if full_page:
            built = subprocess.run(['xcodebuild', 'build-for-testing'] + args, stdout=output, stderr=subprocess.STDOUT)
            if built.returncode == 0:
                device = destination.split('id=')[1].split(',')[0]
                subprocess.run(['xcrun', 'simctl', 'install', device, str(root / 'DerivedData/Build/Products/Debug-iphonesimulator/GestureHarness.app')], check=True)
                result = subprocess.run(['xcodebuild', 'test-without-building'] + args, stdout=output, stderr=subprocess.STDOUT, timeout=180)
            else:
                result = built
        else:
            result = subprocess.run(['xcodebuild', 'test'] + args, stdout=output, stderr=subprocess.STDOUT)
    lines = log.read_text().splitlines()
    for line in lines:
        if any(term in line for term in ['error:', 'Test Case', 'Executed ', '** TEST']):
            print(line)
    if result.returncode:
        print('\n'.join(lines[-18:]))
    raise SystemExit(result.returncode)

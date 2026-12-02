"""Use production views and real simulator PhotoKit assets to verify home hit areas."""
import ast
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import hashlib
import struct
import zlib

ios = Path(__file__).resolve().parents[1]
tree = ast.parse((ios / 'tests/run-zoom-ui-tests.py').read_text())
templates = {}
for node in tree.body:
    if isinstance(node, ast.Assign):
        for name in node.targets:
            if isinstance(name, ast.Name) and name.id in ('project', 'scheme'):
                templates[name.id] = ast.literal_eval(node.value)

harness = '''
@main struct GestureHarness: App {
    init() {
        UserDefaults.standard.set(true, forKey: "photosmove.swipeHintSeen")
        if ProcessInfo.processInfo.arguments.contains("reset-tip") {
            UserDefaults.standard.set(false, forKey: "tidysync.reviewSwipeTipCompleted")
        }
    }
    var body: some Scene { WindowGroup { HomeHarness() } }
}
struct HomeHarness: View {
    @StateObject var review = ReviewStore()
    @StateObject var stats = StatsStore()
    @StateObject var membership = MembershipStore()
    @StateObject var model = AppModel()
    @State var assets: [PHAsset] = []
    @State var covered = false
    @State var deletionRequests = 0
    @State var deletionCount = 0
    @State var deletionCompleted = false
    @State var resourceResult = "Export waiting"
    var body: some View {
        ReviewView(assets: assets, store: review, stats: stats, membership: membership,
            onConfirm: { ids in
                deletionRequests += 1
                deletionCount = ids.count
                if ProcessInfo.processInfo.arguments.contains("system-delete") {
                    Task { await model.confirmDelete(ids); deletionCompleted = true }
                }
            }, onUpgrade: {}, isCovered: covered)
            .preferredColorScheme(.dark)
            .overlay(alignment: .topTrailing) { Button("Cover") { covered = true } }
            .sheet(isPresented: $covered) {
                Button("Close cover") { covered = false }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .overlay(alignment: .top) {
                if !assets.isEmpty { Text("PhotoKit ready").font(.caption2).allowsHitTesting(false) }
            }
            .overlay(alignment: .bottomLeading) {
                VStack {
                    Text("Deletion requests " + String(deletionRequests))
                    Text("Deletion count " + String(deletionCount))
                    Text(model.deleteError.isEmpty ? "No deletion error" : "Deletion error " + model.deleteError)
                    Text(deletionCompleted ? "Deletion completed" : "Deletion waiting")
                    Text("Deleted photos " + String(model.stats.stats.deletedPhotos))
                    Text(resourceResult)
                }.font(.caption2).allowsHitTesting(false)
            }
            .task {
                guard await PhotoLibrary.requestAccess() == .authorized else { return }
                let loaded = PhotoLibrary.reviewAssets()
                review.clearMarks(loaded.map(\.localIdentifier))
                if ProcessInfo.processInfo.arguments.contains("pending"), let first = loaded.first {
                    review.mark(id: first.localIdentifier, .pendingDelete)
                }
                assets = loaded
                if ProcessInfo.processInfo.arguments.contains("sync-export") {
                    do {
                        guard let asset = loaded.first(where: {
                            PHAssetResource.assetResources(for: $0).contains { $0.originalFilename == "tidysync-large.png" }
                        }) else { resourceResult = "Export fixture missing"; return }
                        let exported = try await PhotoLibrary.exportCurrentResources(for: asset)
                        defer { for item in exported { try? FileManager.default.removeItem(at: item.url) } }
                        guard exported.count == 1, exported[0].size > 1048576,
                              exported[0].sha256 == "EXPECTED_RESOURCE_SHA256" else { resourceResult = "Export bytes mismatch"; return }
                        resourceResult = "Export verified"
                    } catch { resourceResult = "Export error " + String(describing: error) }
                }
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
        app.launchArguments = ["reset-tip"]
        if name.contains("Deletion") { app.launchArguments.append("pending") }
        if name.contains("SystemCancellation") { app.launchArguments.append("system-delete") }
        if name.contains("ResourceExport") { app.launchArguments.append("sync-export") }
        app.launch()
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 2) {
            let allow = alert.buttons.matching(NSPredicate(format: "label CONTAINS '完全' OR label CONTAINS '所有' OR label CONTAINS[c] 'Allow Full'")).firstMatch
            if allow.exists { allow.tap() }
        }
        XCTAssertTrue(app.staticTexts["PhotoKit ready"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["start-cleaning"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.images.firstMatch.waitForExistence(timeout: 10))
    }
    func testTapHintStartsCleaning() {
        app.staticTexts["轻触开始清理"].tap()
        XCTAssertTrue(app.buttons["start-cleaning"].waitForNonExistence(timeout: 5), app.debugDescription)
    }
    func testResourceExportPreservesFullBytes() {
        XCTAssertTrue(app.staticTexts["Export verified"].waitForExistence(timeout: 20), app.debugDescription)
    }
    func testTapBlankAreaStartsCleaning() {
        app.buttons["start-cleaning"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)).tap()
        XCTAssertTrue(app.buttons["start-cleaning"].waitForNonExistence(timeout: 5), app.debugDescription)
    }
    func testPhotoSwipesAndReturnToHome() {
        app.staticTexts["轻触开始清理"].tap()
        XCTAssertTrue(app.buttons["review-back"].waitForExistence(timeout: 5))
        for _ in 0..<3 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)))
        }
        XCTAssertTrue(app.buttons["review-back"].exists)
        app.buttons["review-back"].tap()
        XCTAssertTrue(app.buttons["start-cleaning"].waitForExistence(timeout: 5))
        app.staticTexts["轻触开始清理"].tap()
        XCTAssertTrue(app.buttons["review-back"].waitForExistence(timeout: 5))
    }
    func testSwipeTipAppearsOnceAndDisappears() {
        app.staticTexts["轻触开始清理"].tap()
        let tip = app.descendants(matching: .any)["review-swipe-tip"].firstMatch
        XCTAssertTrue(tip.waitForExistence(timeout: 2))
        XCTAssertTrue(tip.waitForNonExistence(timeout: 6))
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(app.staticTexts["PhotoKit ready"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["start-cleaning"].waitForExistence(timeout: 10))
        app.staticTexts["轻触开始清理"].tap()
        XCTAssertFalse(tip.waitForExistence(timeout: 2))
    }
    func testCoveredTipIsShownAfterDismissal() {
        app.staticTexts["轻触开始清理"].tap()
        let tip = app.descendants(matching: .any)["review-swipe-tip"].firstMatch
        XCTAssertTrue(tip.waitForExistence(timeout: 2))
        app.buttons["Cover"].tap()
        XCTAssertTrue(app.buttons["Close cover"].waitForExistence(timeout: 3))
        let pause = XCTNSPredicateExpectation(predicate: NSPredicate(value: false), object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [pause], timeout: 4), .timedOut)
        app.buttons["Close cover"].tap()
        XCTAssertTrue(tip.waitForExistence(timeout: 2), app.debugDescription)
        XCTAssertTrue(tip.waitForNonExistence(timeout: 6))
    }
    func testSharePreviewHidesTemporaryFilename() throws {
        app.staticTexts["轻触开始清理"].tap()
        XCTAssertTrue(app.buttons["start-cleaning"].waitForNonExistence(timeout: 5))
        app.buttons["分享"].tap()
        let share = app.otherElements["ActivityListView"]
        XCTAssertTrue(share.waitForExistence(timeout: 10), app.debugDescription)
        let filenames = share.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'photo-' OR label CONTAINS[c] '.jpg'"))
        XCTAssertEqual(filenames.count, 0, app.debugDescription)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("share-preview.png")
        try app.screenshot().pngRepresentation.write(to: url)
        print("SHARE_SCREENSHOT_PATH=" + url.path)
    }
    func testDeletionPreviewCancelDoesNotDelete() {
        app.descendants(matching: .any)["pending-deletion"].firstMatch.tap()
        XCTAssertTrue(app.buttons["confirm-reviewed-deletion"].waitForExistence(timeout: 5))
        app.buttons["取消"].tap()
        XCTAssertTrue(app.buttons["confirm-reviewed-deletion"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Deletion requests 0"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["pending-deletion"].firstMatch.exists)
    }
    func testDeletionPreviewConfirmSubmitsOnce() {
        app.descendants(matching: .any)["pending-deletion"].firstMatch.tap()
        XCTAssertTrue(app.buttons["confirm-reviewed-deletion"].waitForExistence(timeout: 5))
        app.buttons["confirm-reviewed-deletion"].tap()
        XCTAssertTrue(app.staticTexts["Deletion requests 1"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Deletion count 1"].exists)
        XCTAssertFalse(app.buttons["确认删除"].exists)
    }
    func testDeletionSystemCancellationIsSilent() {
        app.descendants(matching: .any)["pending-deletion"].firstMatch.tap()
        XCTAssertTrue(app.buttons["confirm-reviewed-deletion"].waitForExistence(timeout: 5))
        app.buttons["confirm-reviewed-deletion"].tap()
        var alert = app.alerts.firstMatch
        if !alert.waitForExistence(timeout: 5) { alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch }
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        let cancel = alert.buttons.matching(NSPredicate(format: "label == '取消' OR label == '不允许' OR label == 'Cancel' OR label == 'Don’t Allow'")).firstMatch
        XCTAssertTrue(cancel.exists, alert.debugDescription)
        cancel.tap()
        XCTAssertTrue(app.staticTexts["Deletion completed"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["No deletion error"].exists, app.debugDescription)
        XCTAssertTrue(app.staticTexts["Deleted photos 0"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["pending-deletion"].firstMatch.exists)
    }
}
'''
with tempfile.TemporaryDirectory(prefix='tidysync-home-ui-') as directory:
    root = Path(directory)
    xcode = root / 'GestureHarness.xcodeproj'
    schemes = xcode / 'xcshareddata/xcschemes'
    schemes.mkdir(parents=True)
    references = []
    build_files = []
    for index, path in enumerate(sorted((ios / 'PhotosMove').glob('*.swift'))):
        source = path.read_text(encoding='utf-8-sig')
        if path.name == 'PhotosMoveApp.swift':
            source = source[:source.index('@main')] + source[source.index('@MainActor'):]
        filename = 'Source' + str(index) + '.swift'
        (root / filename).write_text(source)
        ref, build = f'B{index:023X}', f'C{index:023X}'
        references.append(f'{ref}={{isa=PBXFileReference;lastKnownFileType=sourcecode.swift;path={filename};sourceTree="<group>";}};')
        references.append(f'{build}={{isa=PBXBuildFile;fileRef={ref};}};')
        build_files.append(build)
    expected_hash = ''
    device = '63678962-D3F3-4C74-92CC-D1FD6F46CFB9'
    if 'ResourceExport' in os.environ.get('HOME_TEST_ONLY', ''):
        raw = b''.join(b'\x00' + os.urandom(1600 * 3) for _ in range(1200))
        def chunk(kind, data):
            return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data) & 0xffffffff)
        png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', 1600, 1200, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b'')
        fixture = root / 'tidysync-large.png'
        fixture.write_bytes(png)
        expected_hash = hashlib.sha256(png).hexdigest()
        subprocess.run(['xcrun', 'simctl', 'addmedia', device, str(fixture)], check=True)
    (root / 'Harness.swift').write_text('import SwiftUI\nimport Photos\n' + harness.replace('EXPECTED_RESOURCE_SHA256', expected_hash))
    (root / 'ZoomUITests.swift').write_text(tests)
    shutil.copy(ios / 'PhotosMove/zh-Hans.lproj/Localizable.strings', root / 'Localizable.strings')
    project = templates['project'].replace('com.ccc.tidysync.gestureharness', 'com.ccc.tidysync.homeharness')
    project = project.replace('objects={', 'objects={\n' + '\n'.join(references))
    project = project.replace('files=(A10000000000000000000031)', 'files=(A10000000000000000000031,' + ','.join(build_files) + ')')
    project = project.replace('buildPhases=(A10000000000000000000021)', 'buildPhases=(A10000000000000000000021,A10000000000000000000023)')
    project = project.replace('objects={', '''objects={
A10000000000000000000005={isa=PBXFileReference;lastKnownFileType=text.plist.strings;path=Localizable.strings;sourceTree="<group>";};
A10000000000000000000033={isa=PBXBuildFile;fileRef=A10000000000000000000005;};
A10000000000000000000023={isa=PBXResourcesBuildPhase;buildActionMask=2147483647;files=(A10000000000000000000033);runOnlyForDeploymentPostprocessing=0;};
''')
    (xcode / 'project.pbxproj').write_text(project)
    (schemes / 'GestureHarness.xcscheme').write_text(templates['scheme'])
    device = '63678962-D3F3-4C74-92CC-D1FD6F46CFB9'
    # Seed only the simulator; never access or mutate the paired phone library.
    subprocess.run(['xcrun', 'simctl', 'addmedia', device, str(ios.parent / 'build/tidysync-pro-review.png')], check=True)
    args = ['-project', str(xcode), '-scheme', 'GestureHarness', '-destination', 'platform=iOS Simulator,id=' + device, '-parallel-testing-enabled', 'NO', '-derivedDataPath', str(root / 'DerivedData'), 'CODE_SIGNING_ALLOWED=NO', 'ONLY_ACTIVE_ARCH=YES', 'SWIFT_OPTIMIZATION_LEVEL=-Onone', 'DEBUG_INFORMATION_FORMAT=dwarf', 'COMPILER_INDEX_STORE_ENABLE=NO']
    if os.environ.get('HOME_TEST_ONLY'):
        args.extend('-only-testing:ZoomUITests/ZoomUITests/' + name for name in os.environ['HOME_TEST_ONLY'].split(','))
    log = ios.parent / 'build/home-ui-tests.log'
    with log.open('w') as output:
        result = subprocess.run(['xcodebuild', 'build-for-testing'] + args, stdout=output, stderr=subprocess.STDOUT)
        if result.returncode == 0:
            subprocess.run(['xcrun', 'simctl', 'install', device, str(root / 'DerivedData/Build/Products/Debug-iphonesimulator/GestureHarness.app')], check=True)
            subprocess.run(['xcrun', 'simctl', 'privacy', device, 'grant', 'photos', 'com.ccc.tidysync.homeharness'], check=True)
            result = subprocess.run(['xcodebuild', 'test-without-building'] + args, stdout=output, stderr=subprocess.STDOUT, timeout=180)
    lines = log.read_text().splitlines()
    for line in lines:
        if 'SHARE_SCREENSHOT_PATH=' in line:
            shutil.copy(line.split('SHARE_SCREENSHOT_PATH=', 1)[1].strip(), log.parent / 'share-preview.png')
    for line in lines:
        if any(term in line for term in ['error:', 'Test Case', 'Executed ', '** TEST']):
            print(line)
    if result.returncode:
        print('\n'.join(lines[-25:]))
    raise SystemExit(result.returncode)

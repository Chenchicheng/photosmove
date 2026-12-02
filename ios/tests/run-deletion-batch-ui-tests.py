"""Production random/journal previews with synthetic simulator photos only."""
import ast
import os
from pathlib import Path
import struct
import zlib

ios = Path(__file__).resolve().parents[1]
path = ios / 'tests/run-home-ui-tests.py'
device = os.environ.get('BATCH_SIMULATOR', '6DEACC6D-CBA6-4362-8D58-8247F7F8726A')
tree = ast.parse(path.read_text().replace('63678962-D3F3-4C74-92CC-D1FD6F46CFB9', device))
build = ios.parent / 'build'
build.mkdir(exist_ok=True)
def chunk(kind, data):
    return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data) & 0xffffffff)
raw = (b'\0' + bytes([90, 130, 160]) * 32) * 32
(build / 'tidysync-pro-review.png').write_bytes(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', 32, 32, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b''))
for node in tree.body:
    if not isinstance(node, ast.Assign):
        continue
    names = [n.id for n in node.targets if isinstance(n, ast.Name)]
    if 'harness' in names:
        harness = ast.literal_eval(node.value)
        harness = harness.replace('init() {', '''init() {
            UserDefaults.standard.set("zh-Hans", forKey: AppLocalization.preferenceKey)
            UserDefaults.standard.removeObject(forKey: "tidysync.dailyReviewAllowance")
            if !ProcessInfo.processInfo.arguments.contains("keep-batch-setting") {
                UserDefaults.standard.removeObject(forKey: DeletionBatchPolicy.preferenceKey)
            }
        ''')
        harness = harness.replace('let loaded = PhotoLibrary.reviewAssets()', r'''
                var fixtureIDs: [String] = []
                let image = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 100)).image { context in
                    UIColor.systemTeal.setFill(); context.fill(CGRect(x: 0, y: 0, width: 120, height: 100))
                }
                try? await PHPhotoLibrary.shared().performChanges {
                    for _ in 0..<16 {
                        let request = PHAssetChangeRequest.creationRequestForAsset(from: image)
                        request.creationDate = ISO8601DateFormatter().date(from: "2024-01-02T12:00:00Z")
                        if let id = request.placeholderForCreatedAsset?.localIdentifier { fixtureIDs.append(id) }
                    }
                }
                var loaded: [PHAsset] = []
                PHAsset.fetchAssets(withLocalIdentifiers: fixtureIDs, options: nil).enumerateObjects { asset, _, _ in loaded.append(asset) }
        ''')
        harness = harness.replace('assets = loaded', r'''if ProcessInfo.processInfo.arguments.contains("batch-pending-9") {
                    review.markPending(ids: Array(loaded.prefix(9)).map(\.localIdentifier))
                } else if ProcessInfo.processInfo.arguments.contains("batch-pending-12") {
                    review.markPending(ids: Array(loaded.prefix(12)).map(\.localIdentifier))
                }
                assets = loaded''')
        harness = harness.replace('review.clearMarks(loaded.map(\\.localIdentifier))', 'review.clearMarks(review.state.pendingOrder + loaded.map(\\.localIdentifier))')
        harness = harness.replace('.preferredColorScheme(.dark)', '.modifier(DeletionSuccessFeedback(model: model))\n            .preferredColorScheme(.dark)', 1)
        node.value = ast.Constant(harness)
    if 'tests' in names:
        node.value = ast.Constant(r'''
import XCTest
final class ZoomUITests: XCTestCase {
    var app: XCUIApplication!
    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = name.contains("JournalDetail") ? ["batch-pending-9"] : []
        if name.contains("OneBatch") { app.launchArguments = ["batch-pending-12"] }
        if name.contains("SystemDeletion") { app.launchArguments = ["pending", "system-delete"] }
        app.launch()
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 2) {
            let allow = alert.buttons.matching(NSPredicate(format: "label CONTAINS '完全' OR label CONTAINS '所有' OR label CONTAINS[c] 'Allow Full'")).firstMatch
            if allow.exists { allow.tap() }
        }
        XCTAssertTrue(app.staticTexts["PhotoKit ready"].waitForExistence(timeout: 20), app.debugDescription)
    }
    private func completeRandomRoundWithPendingItem() {
        app.buttons["start-cleaning"].tap()
        let progress = app.descendants(matching: .any)["review-round-progress"].firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCTAssertEqual(progress.value as? String, "0/10")
        XCTAssertFalse(app.buttons["deletion-batch-size"].exists)
        let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.53))
        let left = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.53))
        let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.53))
        center.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.19)))
        XCTAssertEqual(progress.value as? String, "1/10")
        for _ in 0..<8 {
            right.press(forDuration: 0.05, thenDragTo: left)
        }
        XCTAssertEqual(progress.value as? String, "9/10")
        let complete = app.staticTexts["review-round-complete"]
        XCTAssertFalse(complete.exists)
        right.press(forDuration: 0.05, thenDragTo: left)
        XCTAssertTrue(complete.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Deletion requests 0"].exists)
    }
    func testRandomReviewProgressAndAnotherRound() {
        completeRandomRoundWithPendingItem()
        app.buttons["review-round-next"].tap()
        XCTAssertTrue(app.staticTexts["review-round-complete"].waitForNonExistence(timeout: 5))
        let progress = app.descendants(matching: .any)["review-round-progress"].firstMatch
        XCTAssertEqual(progress.value as? String, "0/10")
        XCTAssertEqual(app.buttons["pending-deletion"].value as? String, "1")
    }
    func testRandomReviewPendingButtonOpensPreview() {
        completeRandomRoundWithPendingItem()
        let pending = app.buttons["review-round-pending"]
        let next = app.buttons["review-round-next"]
        XCTAssertTrue(pending.isHittable)
        XCTAssertTrue(pending.label.contains("查看待删除"))
        XCTAssertTrue(pending.label.contains("1"))
        XCTAssertGreaterThanOrEqual(pending.frame.width, next.frame.width - 1)
        XCTAssertGreaterThanOrEqual(pending.frame.height, 50)
        XCTAssertLessThan(pending.frame.maxY, next.frame.minY)
        pending.tap()
        XCTAssertTrue(app.buttons["confirm-reviewed-deletion"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Deletion requests 0"].exists)
        app.buttons["pending-tray-cancel"].tap()
        let queue = app.buttons["pending-deletion"]
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        XCTAssertEqual(queue.value as? String, "1")
    }
    func testAutomaticJournalDetailPreview() {
        app.buttons["review-mode"].tap(); app.buttons["journal-mode"].tap()
        let year = app.buttons["journal-year-2024"]
        XCTAssertTrue(year.waitForExistence(timeout: 8)); year.tap()
        app.buttons["journal-month-2024-1"].tap()
        let unmarked = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'journal-asset-' AND value == '未选择'"))
        for _ in 0..<6 { if unmarked.firstMatch.exists && unmarked.firstMatch.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(unmarked.firstMatch.exists, app.debugDescription)
        unmarked.firstMatch.tap()
        let mark = app.buttons["journal-toggle-pending"]
        XCTAssertTrue(mark.waitForExistence(timeout: 8)); mark.tap()
        let confirm = app.buttons["confirm-reviewed-deletion"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Deletion requests 0"].exists)
        app.buttons["pending-tray-cancel"].tap()
        XCTAssertTrue(app.buttons["journal-back"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["pending-deletion"].tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(app.staticTexts["Deletion requests 1"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Deletion count 10"].exists, app.debugDescription)
    }
    func testBatchSettingPersists() {
        let picker = app.buttons["deletion-batch-size"]
        XCTAssertFalse(picker.exists)
        app.buttons["review-more"].tap()
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertTrue(picker.isHittable, app.debugDescription)
        XCTAssertTrue(picker.label.contains("10") || (picker.value as? String ?? "").contains("10"))
        picker.tap(); app.buttons["5 项"].tap()
        app.terminate(); app.launchArguments = ["keep-batch-setting"]; app.launch()
        XCTAssertTrue(app.staticTexts["PhotoKit ready"].waitForExistence(timeout: 20))
        app.buttons["review-more"].tap()
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertTrue(picker.isHittable)
        XCTAssertTrue(picker.label.contains("5") || (picker.value as? String ?? "").contains("5"), app.debugDescription)
    }
    func testOneBatchLeavesRemainder() {
        app.buttons["pending-deletion"].tap()
        XCTAssertTrue(app.staticTexts["还有 2 项待删除"].waitForExistence(timeout: 5))
        app.buttons["confirm-reviewed-deletion"].tap()
        XCTAssertTrue(app.staticTexts["Deletion requests 1"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Deletion count 10"].exists)
    }
    func testSystemDeletionFeedbackOnlyAfterSuccess() {
        app.buttons["pending-deletion"].tap()
        app.buttons["confirm-reviewed-deletion"].tap()
        let success = app.descendants(matching: .any)["deletion-success"].firstMatch
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        let prompt = app.alerts.firstMatch.waitForExistence(timeout: 2) ? app.alerts.firstMatch : alert
        XCTAssertTrue(prompt.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(success.exists)
        let cancel = prompt.buttons.matching(NSPredicate(format: "label IN %@", ["取消", "不允许", "Cancel", "Don’t Allow"])).firstMatch
        XCTAssertTrue(cancel.exists, prompt.debugDescription)
        cancel.tap()
        XCTAssertTrue(app.staticTexts["Deletion completed"].waitForExistence(timeout: 5))
        XCTAssertFalse(success.exists)
        app.buttons["pending-deletion"].tap()
        app.buttons["confirm-reviewed-deletion"].tap()
        let second = app.alerts.firstMatch.waitForExistence(timeout: 2) ? app.alerts.firstMatch : alert
        XCTAssertTrue(second.waitForExistence(timeout: 8))
        let delete = second.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Delete' OR label CONTAINS '删除'")).firstMatch
        XCTAssertTrue(delete.exists, second.debugDescription)
        delete.tap()
        XCTAssertTrue(success.waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertTrue(app.staticTexts["已删除 1 项"].exists)
        XCTAssertTrue(success.waitForNonExistence(timeout: 6))
    }
}
''')
os.environ['HOME_TEST_ONLY'] = os.environ.get('BATCH_TEST_ONLY', 'testRandomReviewProgressAndAnotherRound,testRandomReviewPendingButtonOpensPreview,testAutomaticJournalDetailPreview,testBatchSettingPersists,testOneBatchLeavesRemainder,testSystemDeletionFeedbackOnlyAfterSuccess')
ast.fix_missing_locations(tree)
exec(compile(tree, str(path), 'exec'), {'__file__': str(path), '__name__': '__main__'})

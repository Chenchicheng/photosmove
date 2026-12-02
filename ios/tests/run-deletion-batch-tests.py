"""Exercise the production batch policy without Photos or UI dependencies."""
from pathlib import Path
import subprocess
import tempfile

ios = Path(__file__).resolve().parents[1]
source = (ios / 'PhotosMove/ReviewView.swift').read_text(encoding='utf-8-sig')
assert 'struct DeletionBatchPolicy' in source, 'Missing pending-deletion batch policy'
policy = source[source.index('struct DeletionBatchPolicy'):source.index('final class ReviewStore:')]
fixture = r'''
var policy = DeletionBatchPolicy()
let ids = (0..<10).map { "item-\($0)" }
for n in 1..<10 {
    assert(!policy.update(pendingIDs: Array(ids.prefix(n)), batchSize: 10))
}
assert(policy.update(pendingIDs: ids, batchSize: 10))
assert(!policy.update(pendingIDs: ids, batchSize: 10))
print("PASS: default boundary and duplicate marks")
assert(!policy.update(pendingIDs: ids + ["extra"], batchSize: 10))
let next = (0..<9).map { "next-\($0)" }
assert(policy.update(pendingIDs: ids + ["extra"] + next, batchSize: 10))
print("PASS: cancelled preview does not immediately prompt again")
policy.acknowledge(pendingIDs: ids)
assert(!policy.update(pendingIDs: Array(ids.dropLast()), batchSize: 1, allowPrompt: false))
assert(policy.update(pendingIDs: ids, batchSize: 1))
print("PASS: restored and re-added item counts again")
policy = DeletionBatchPolicy()
assert(!policy.update(pendingIDs: ids, batchSize: 0))
assert(policy.update(pendingIDs: ids + next, batchSize: 5))
assert(!policy.update(pendingIDs: ids + next, batchSize: 5))
print("PASS: disabled and bulk journal selection")
policy = DeletionBatchPolicy()
assert(!policy.update(pendingIDs: ids, batchSize: 10, allowPrompt: false))
policy.acknowledge(pendingIDs: ids)
assert(!policy.update(pendingIDs: ids + ["new"], batchSize: 10))
print("PASS: manual preview acknowledges pending items")
let queued = ids + next
assert(Array(DeletionBatchPolicy.nextBatch(from: queued, size: 10)) == ids)
assert(Array(DeletionBatchPolicy.nextBatch(from: next, size: 10)) == next)
assert(Array(DeletionBatchPolicy.nextBatch(from: queued, size: 0)) == queued)
print("PASS: a preview is limited to one ordered batch unless set to manual")
var round = ReviewRound()
for id in ids.dropLast() { assert(!round.record(id, limit: 10)) }
assert(!round.record(ids[0], limit: 10) && round.count == 9)
assert(round.record(ids[9], limit: 10) && round.count == 10)
round.startNext()
assert(!round.record(ids[9], limit: 10) && round.count == 0)
assert(!round.record(next[0], limit: 10) && round.count == 1)
assert(!round.record(next[1], limit: 0) && round.count == 1)
print("PASS: reviewing the same item never advances a second group")
'''
with tempfile.TemporaryDirectory(prefix='cleannnn-batches-') as directory:
    root = Path(directory)
    (root / 'main.swift').write_text('import Foundation\n' + policy + fixture)
    subprocess.run(['swiftc', str(root / 'main.swift'), '-o', str(root / 'tests')], check=True)
    subprocess.run([str(root / 'tests')], check=True)
    store = source[source.index('enum ReviewMark:'):source.index('enum VideoDeletionNavigation')]
    integration = r'''
let suite = "cleannnn.batch-tests.\(UUID().uuidString)"
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let legacyURL = url.deletingLastPathComponent().appendingPathComponent("legacy.json")
try! Data(#"{"marks":{"old":"pendingDelete"},"pendingOrder":["old"],"order":[]}"#.utf8).write(to: legacyURL)
let legacy = ReviewStore(storageURL: legacyURL, preferences: defaults)
assert(legacy.state.pendingOrder == ["old"] && legacy.state.marks["old"] == .pendingDelete)
print("PASS: review files without batch state migrate without losing selections")
let store = ReviewStore(storageURL: url, preferences: defaults)
for i in 0..<9 { store.mark(id: "photo-\(i)", .pendingDelete) }
assert(store.deletionBatchRequest == 0)
store.markPending(ids: ["video-9", "video-9"])
assert(store.deletionBatchRequest == 1, "The default should prompt on the tenth pending item")
store.mark(id: "video-9", .pendingDelete)
assert(store.deletionBatchRequest == 1)
store.acknowledgeDeletionBatch()
store.flush()
let reopened = ReviewStore(storageURL: url, preferences: defaults)
reopened.mark(id: "after-relaunch", .pendingDelete)
assert(reopened.deletionBatchRequest == 0, "Cancelled preview must remain acknowledged after relaunch")
reopened.flush()
store.markPending(ids: (0..<9).map { "next-\($0)" })
assert(store.deletionBatchRequest == 1)
store.mark(id: "last", .pendingDelete)
assert(store.deletionBatchRequest == 2)
print("PASS: real store shares photo/video and bulk marking; default is 10")
defaults.set(5, forKey: DeletionBatchPolicy.preferenceKey)
store.acknowledgeDeletionBatch()
for i in 0..<4 { store.mark(id: "custom-\(i)", .pendingDelete) }
assert(store.deletionBatchRequest == 2)
store.mark(id: "custom-4", .pendingDelete)
assert(store.deletionBatchRequest == 3)
defaults.set(0, forKey: DeletionBatchPolicy.preferenceKey)
store.markPending(ids: (0..<100).map { "disabled-\($0)" })
assert(store.deletionBatchRequest == 3)
store.flush()
let reloaded = ReviewStore(storageURL: url, preferences: UserDefaults(suiteName: suite)!)
assert(reloaded.state.pendingOrder == store.state.pendingOrder)
assert(reloaded.deletionBatchRequest == 0)
assert(defaults.integer(forKey: DeletionBatchPolicy.preferenceKey) == 0)
print("PASS: custom size, disabled, and pending/preference persistence")
'''
    (root / 'main.swift').write_text('import Foundation\nimport Combine\nimport Photos\n' + store + integration)
    subprocess.run(['swiftc', str(root / 'main.swift'), '-o', str(root / 'store-tests')], check=True)
    subprocess.run([str(root / 'store-tests'), str(root / 'review.json')], check=True)

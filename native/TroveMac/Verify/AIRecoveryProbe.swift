#if TROVE_VERIFY
import Foundation

@MainActor
func verifyAIRecovery() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AIIndexStore(root)
    try verifyVideoCheckpoint(store: store)
    try verifyIncrementalFaces(under: root)
    let stage = UUID()
    var task = AIIndexReceipt(stage: stage, targets: ["c", "a"], priority: ["b"], mode: .refine)
    task.failures["a"] = "offline"
    try task.save(store)
    let pending = try E2EProbeUtil.unwrap(store.load(), "recovery intent missing")
    let progress = pending.checkpoint(completed: 19, total: 24, failures: pending.failures)
    try progress.save(store)
    try E2EProbeUtil.expect(store.load()?.completed == 19 && store.load()?.total == 24, "lost recovery checkpoint")
    try E2EProbeUtil.expect(pending.targets == ["c", "a"] && pending.failures == task.failures && pending.mode == .refine,
                            "recovery lost scope or failure")
    var jobs = ["a", "b", "c"]
    pending.prioritize(&jobs, id: \.self)
    try E2EProbeUtil.expect(jobs == ["b", "a", "c"], "priority did not preserve order")
    var refused = false
    do { try store.activate(stage) } catch { refused = true }
    try E2EProbeUtil.expect(refused && store.current == root, "missing index replaced live generation")
    let alternate = store.directory(stage)
    try FileManager.default.createDirectory(at: alternate, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: alternate.appendingPathComponent("index.json"))
    try store.activate(stage)
    try E2EProbeUtil.expect(store.current == alternate && store.load() == nil, "published index replayed stale recovery")
    store.discard(task)
    try E2EProbeUtil.expect(FileManager.default.fileExists(atPath: alternate.path), "discard removed active index")

    var day = ShootTimeline.Day()
    day.splits = [3, 7]
    day.names = ["1": "Morning", "3": "Walk"]
    let first = PersonInsights.Shoot(start: 1, end: 2, count: 1, total: 2, cuts: [])
    let second = PersonInsights.Shoot(start: 3, end: 5, count: 2, total: 3, cuts: [5])
    day.join(first, second)
    try E2EProbeUtil.expect(day.splits == [7] && day.names["1"] == "Morning · Walk" && day.names["3"] == nil,
                            "shoot merge lost a label or changed a later boundary")
    let query = PeopleQuery(model: "old", ids: ["x", "y"], match: .except, count: .group, shot: "10..20")
    try E2EProbeUtil.expect(query.rebound(from: "old", to: "new", using: ["x": "a"]) == nil, "missing exclusion rebound")
    let moved = query.rebound(from: "old", to: "new", using: ["x": "a", "y": "b"])
    try E2EProbeUtil.expect(moved?.ids == ["a", "b"] && moved?.match == .except && moved?.shot == "10..20",
                            "rebind changed query semantics")

    let face = FaceRecord(i: "one", b: [0, 0, 20, 20], bn: [0, 0, 0.2, 0.2], q: 1, w: 20,
                          yaw: nil, p: "p", pinned: true, ignored: false, cover: true, fid: "stable")
    let person = FacePersonRecord(id: "p", name: "A", seq: 1, n: 1, row: 1, cover: 0, favorite: nil, hidden: nil)
    let old = FaceIndexMeta(library: root.path, modelId: "test", dim: 2, clusterThreshold: 0.5, minQuality: 0.3,
                            minWidth: 12, items: ["one": FaceItemRecord(m: 1, s: 20, r: [0])], faces: [face],
                            people: [person], assign: [:], dismissedMerges: nil, updatedAt: 1)
    try verifyIndexScope(old: old, store: store)
    var target = old
    target.modelId = "replacement"
    target.people[0].name = "B"
    let conflict = FaceModelTransfer.compare(old: old, current: target)
    try E2EProbeUtil.expect(conflict.candidates.isEmpty && conflict.unresolved.first?.reason == "occupied",
                            "name conflict silently replaced")
    var misread = old
    misread.faces[0].ignored = true
    misread.faces[0].p = ""
    target.people[0].name = ""
    try E2EProbeUtil.expect(FaceModelTransfer.compare(old: misread, current: target).ignored.isEmpty,
                            "manual assignment offered as ignored")
    target.faces[0].pinned = false
    try E2EProbeUtil.expect(FaceModelTransfer.compare(old: misread, current: target).ignored == [0],
                            "unambiguous prior misdetection missing from review")
    try FaceManualArchive(old).save(root)
    let archive = try E2EProbeUtil.unwrap(FaceManualArchive.read(root), "manual anchors missing")
    var fresh = [face]
    fresh[0].p = ""
    fresh[0].pinned = nil
    var people = [FacePersonRecord]()
    let missed = archive.restore(items: old.items, faces: &fresh, people: &people)
    try E2EProbeUtil.expect(missed == 0 && fresh[0].p == "p" && fresh[0].pinned == true && people.first?.name == "A",
                            "manual decisions did not survive rebuild")
    var renamed = old
    renamed.people[0].name = "B"
    renamed.updatedAt = 2
    let rename = FaceEditRecord(kind: .rename, revision: 1, vault: 1)
    _ = try FaceCorrectionLog.record(dir: root, old: old, new: renamed, edit: rename)
    var ignored = renamed
    ignored.faces[0].ignored = true
    ignored.updatedAt = 3
    let ignore = FaceEditRecord(kind: .ignore, revision: 2, vault: 1)
    _ = try FaceCorrectionLog.record(dir: root, old: renamed, new: ignored, edit: ignore)
    let history = FaceCorrectionLog.load(root, stamp: 3)
    try E2EProbeUtil.expect(history.changes.count == 2 && FaceCorrectionLog.load(root, stamp: 4).changes.isEmpty,
                            "undo history was stale or incomplete")
    for step in history.changes.reversed() { step.restore(&ignored) }
    try E2EProbeUtil.expect(ignored.faces == old.faces && ignored.people == old.people, "undo did not restore both edits")
}

private func verifyIndexScope(old: FaceIndexMeta, store: AIIndexStore) throws {
    let ids = ["two", "missing", "one", "two", "private"]
    let rows = SemanticIndexPlan.indices(for: ids, in: ["private", "one", "two"])
    try E2EProbeUtil.expect(rows == [2, 1, 0], "scope used stale row positions, duplicates or catalog order")
    let source = SemanticIndexPlan.Job.Source(original: nil, thumb: nil, ext: "jpg")
    let one = SemanticIndexPlan.Job(index: 1, id: "one", size: 20, mtime: 1, source: source)
    let two = SemanticIndexPlan.Job(index: 2, id: "two", size: 20, mtime: 2, source: source)
    let eligible = SemanticIndexPlan(jobs: [two, one], skipped: 1)
    let request = AIIndexReceipt(targets: ids, priority: ["private", "one"])
    let receipt = request.resolved(in: eligible, keeping: ["one": "offline"])
    try receipt.save(store)
    let restored = try E2EProbeUtil.unwrap(store.load(), "scoped task was not persisted")
    try E2EProbeUtil.expect(restored.targets == ["two", "one"] && restored.priority == ["one"] &&
                            restored.interrupted && restored.failures == ["one": "offline"],
                            "scope retained a private ID or lost recovery state")
    let empty = restored.resolved(in: SemanticIndexPlan(jobs: [], skipped: 2), keeping: [:])
    try E2EProbeUtil.expect(empty.targets == [] && empty.priority.isEmpty, "empty scope widened to the whole library")
    let resumed = try FaceScanPlan(scope: eligible, previous: old, partial: true, failures: restored.failures)
    try E2EProbeUtil.expect(resumed.total == 2 && resumed.todo.isEmpty && resumed.retained.map(\.id) == ["one"]
                            && resumed.failures["one"] == nil && resumed.failures["two"] == AIRecoveryText.t("local"),
                            "resume repeated an unchanged face or attempted cloud inference")

    let local = store.root.appendingPathComponent("sample.jpg")
    try Data([0]).write(to: local)
    let newJob = SemanticIndexPlan.Job(index: 2, id: "two", size: 1, mtime: 2,
                                       source: .init(original: local.path, thumb: nil, ext: "jpg"))
    let selection = SemanticIndexPlan(jobs: [newJob], skipped: 0)
    let scoped = try FaceScanPlan(scope: selection, previous: old, partial: true, failures: [:])
    let full = try FaceScanPlan(scope: selection, previous: old, partial: false, failures: [:])
    try E2EProbeUtil.expect(scoped.total == 1 && scoped.todo.map(\.id) == ["two"] &&
                            scoped.retained.map(\.id) == ["one"] && full.retained.isEmpty,
                            "scope counted, re-encoded or evicted an unrelated face")
    let changed = SemanticIndexPlan.Job(index: 1, id: "one", size: 1, mtime: 2, source: newJob.source)
    let changedPlan = try FaceScanPlan(scope: .init(jobs: [changed], skipped: 0), previous: old, partial: true, failures: [:])
    try E2EProbeUtil.expect(changedPlan.retained.map(\.id) == ["one"] && changedPlan.todo.isEmpty &&
                            changedPlan.failures["one"] != nil, "changed media lost manual corrections without review")
    let changedFull = try FaceScanPlan(scope: .init(jobs: [changed], skipped: 0), previous: old, partial: false, failures: [:])
    try E2EProbeUtil.expect(changedFull.retained.map(\.id) == ["one"] && changedFull.failures["one"] != nil,
                            "full update dropped a corrected face when its source changed")
    var changedFaces = old.faces
    changedFaces[0].p = ""
    var priorPeople = old.people
    let missing = FaceManualArchive(old).restore(
        items: ["one": FaceItemRecord(m: 2, s: 1, r: [0])], faces: &changedFaces, people: &priorPeople
    )
    try E2EProbeUtil.expect(missing == 1 && changedFaces[0].p.isEmpty, "rebuild silently accepted a stale manual assignment")

    let vecDir = store.root.appendingPathComponent("write-failure", isDirectory: true)
    try FileManager.default.createDirectory(at: vecDir, withIntermediateDirectories: true)
    let handle = try E2EProbeUtil.unwrap(TroveVecIndexHandle(indexDir: vecDir.path, dim: 64), "vector probe failed to open")
    handle.close()
    var meta = old
    meta.dim = 64
    let wrote = FaceRecognitionEngine.upsertFullMatrixToVecIndex(
        meta: meta, matrix: [Float](repeating: 1, count: 128), vecIndex: handle, compact: false, retainedFaceCount: 1
    )
    try E2EProbeUtil.expect(!wrote, "closed centroid index reported a successful write")
    var unpinned = old
    unpinned.faces[0].pinned = nil
    let clustered = FaceClustering.clusterAndBuildMeta(
        libraryPath: old.library, modelId: old.modelId, dim: 2, threshold: 0.5,
        minQuality: old.minQuality, minWidth: old.minWidth, items: old.items, faces: unpinned.faces,
        faceEmbs: [1, 0], prevMeta: unpinned, prevEmbs: [],
        cropsDir: store.root, faceCropsDir: store.root, retainedFaceCount: 1
    )
    try E2EProbeUtil.expect(clustered.meta.faces == unpinned.faces && clustered.meta.people.first?.name == "A" &&
                            clustered.meta.people.first?.cover == 0, "scoped scan reassigned, pinned or lost an old cover")
    store.discard(restored)
}

private func verifyVideoCheckpoint(store: AIIndexStore) throws {
    let image = AIIndexReceipt(targets: ["photo"])
    try image.save(store)
    var video = AIIndexReceipt(targets: ["a", "b"], videoFrameCount: 12, videoModel: "video-model")
    video = video.checkpoint(completed: 1, total: 2, failures: ["b": "offline"])
    try video.save(store.video)
    let restored = try E2EProbeUtil.unwrap(store.video.load(), "video recovery receipt missing")
    try E2EProbeUtil.expect(restored.completed == 1 && restored.targets == ["a", "b"] &&
                            restored.videoModel == "video-model" && restored.videoFrameCount == 12 &&
                            restored.failures["b"] == "offline" && store.load()?.targets == ["photo"],
                            "video checkpoint lost its model, progress or the image task")
    store.video.discard(nil)
    try E2EProbeUtil.expect(store.load()?.targets == ["photo"] && store.video.load() == nil, "video discard cleared image progress")
    store.discard(nil)

    let a = VideoKeyframeRecord(itemId: "a", timestampSeconds: 0.4, row: 0, frameIdx: 0)
    let b = VideoKeyframeRecord(itemId: "b", timestampSeconds: 0.8, row: 1, frameIdx: 0)
    let prior = SemanticVideoCheckpoint(frames: [a, b], byItem: ["a": [a], "b": [b]], stamps: ["a": "1:1", "b": "2:2"])
    for (full, finished, failed) in [(false, true, false), (true, false, false), (true, true, true)] {
        var run = prior
        run.prune(active: ["a"], full: full, finished: finished, failed: failed)
        try E2EProbeUtil.expect(run.byItem["b"] == [b] && run.stamps["b"] == "2:2" && run.retired.isEmpty,
                                "partial, cancelled or offline video scan evicted an old vector")
    }
    var refresh = prior
    refresh.prune(active: ["a"], full: true, finished: true, failed: false)
    try E2EProbeUtil.expect(refresh.stamps["b"] == nil && refresh.retired == [b.vecUid],
                            "complete scan did not identify a removed video")

    var patch = prior
    let updated = VideoKeyframeRecord(itemId: "a", timestampSeconds: 0.5, row: 0, frameIdx: 0, storageUid: 9001)
    patch.replace("a", stamp: "3:3", with: [updated])
    let snapshot = try patch.snapshot(model: "video-model", dim: 64)
    try E2EProbeUtil.expect(patch.pending == [9001] && patch.retired == [a.vecUid] && snapshot.byUID[b.vecUid] == b,
                            "new video frame overwrote the old UID before commit")
    let staged = store.root.appendingPathComponent("frames.tmp")
    try AICoreMLSupport.writeAtomicJSON(snapshot.meta, to: staged)
    try SemanticVideoCheckpoint.publish(staged, in: store.root)
    var rejected = false
    do { try SemanticVideoCheckpoint.publish(staged, in: store.root) } catch { rejected = true }
    let data = try Data(contentsOf: store.root.appendingPathComponent("video_keyframes.json"))
    let onDisk = try JSONDecoder().decode(VideoKeyframeIndexMeta.self, from: data)
    try E2EProbeUtil.expect(rejected && onDisk.frames.map(\.vecUid) == [9001, b.vecUid] &&
                            onDisk.indexedVideoStamps["b"] == "2:2", "failed publication lost the prior video manifest")
}
#endif

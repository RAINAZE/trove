#if TROVE_VERIFY
import Foundation

@MainActor
func verifyIncrementalPeopleSearch(_ app: AppState) throws {
    let lib = try E2EProbeUtil.unwrap(app.libHandle, "missing people library")
    let left = try E2EProbeUtil.unwrap(lib.itemId(itemIdx: 0), "no first item")
    let right = try E2EProbeUtil.unwrap(lib.itemId(itemIdx: 1), "no second item")
    lib.replacePeopleMap([left: ["Alice"], right: ["Bob"]])
    try E2EProbeUtil.expect(lib.updatePeopleMap([left: ["Charlie"]]) == 1 &&
        lib.queryMatchCount(q: "person:alice") == 0 && lib.queryMatchCount(q: "person:charlie") == 1 &&
        lib.queryMatchCount(q: "person:bob") == 1, "incremental change lost an unrelated person")
    try E2EProbeUtil.expect(lib.updatePeopleMap([left: []]) == 1 && lib.queryMatchCount(q: "person:charlie") == 0 &&
        lib.queryMatchCount(q: "person:bob") == 1, "removing the last face erased another asset")
    lib.replacePeopleMap([:])
    try E2EProbeUtil.expect(lib.queryMatchCount(q: "person:bob") == 0, "full refresh retained a stale name")
}

/// Exercise the production row planner, Rust vector store and actual crop writes.
func verifyIncrementalFaces(under root: URL) throws {
    let n = CommandLine.arguments.contains("--large-face-fixture") ? 8_241 : 17
    let dir = TrovePaths.ensureDirectory(root.appendingPathComponent("incremental"))
    let crops = TrovePaths.ensureDirectory(dir.appendingPathComponent("face_crops"))
    func file(_ i: Int) -> URL { crops.appendingPathComponent("\(i).jpg") }
    func crop(_ i: Int) -> Data { Data("portrait-\(i)".utf8) }
    func inode(_ url: URL) throws -> UInt64 {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return try E2EProbeUtil.unwrap((attrs[.systemFileNumber] as? NSNumber)?.uint64Value, "no file ID")
    }
    let d = 64
    let a: [Float] = [1, 0] + Array(repeating: 0, count: d - 2)
    let b: [Float] = [0, 1] + Array(repeating: 0, count: d - 2)
    let vecDir = TrovePaths.ensureDirectory(dir.appendingPathComponent("vec"))
    let index = try E2EProbeUtil.unwrap(TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(d)), "no index")
    defer { index.close() }
    var meta = FaceIndexMeta(library: dir.path, modelId: "test", dim: d, clusterThreshold: 0.5,
                             minQuality: 0.3, minWidth: 12, items: [:], faces: [], people: [
        FacePersonRecord(id: "p1", name: "", seq: 1, n: 1, row: n, cover: 0, favorite: false, hidden: false),
        FacePersonRecord(id: "p2", name: "Kept", seq: 2, n: n - 1, row: n + 1, cover: n - 1, favorite: true, hidden: false)
    ], assign: [:], dismissedMerges: nil, updatedAt: 1)
    var matrix = [Float]()
    for i in 0..<n {
        let id = "item-\(i)"
        meta.items[id] = FaceItemRecord(m: 1, s: 100, r: [i])
        meta.faces.append(FaceRecord(i: id, b: [0, 0, 32, 32], bn: nil, q: 1, w: 32, yaw: nil,
                                     p: i == 0 ? "p1" : "p2", pinned: i == n - 1, ignored: false,
                                     cover: i == 0 || i == n - 1, fid: i == n - 1 ? nil : "id-\(i)"))
        matrix += i == 0 ? a : b
        try crop(i).write(to: file(i))
    }
    matrix += a + b
    meta.assign = FaceClustering.buildAssignMap(items: meta.items, faces: meta.faces)
    try E2EProbeUtil.expect(FaceRecognitionEngine.upsertFullMatrixToVecIndex(
        meta: meta, matrix: matrix, vecIndex: index), "seed face vectors")
    let original = try (0..<n).map { try inode(file($0)) }
    var raw = meta.faces[0]
    raw.p = ""
    raw.pinned = nil
    raw.fid = "replacement"
    let tail = meta.faces[n - 1]
    var same = raw
    same.i = tail.i
    let stamp = try E2EProbeUtil.unwrap(FaceIncrementalUpdate.prepare(
        previous: meta, matrix: [], index: index, dir: dir, itemID: tail.i, mtime: 2, size: 100,
        detections: [(same, b, crop(n - 1))], threshold: 0.5), "stamp update")
    try E2EProbeUtil.expect(stamp.stampOnly && stamp.meta.faces == meta.faces && stamp.meta.items[tail.i]?.m == 2,
                            "unchanged crop lost its manual assignment")
    let protected = FaceIncrementalUpdate.prepare(previous: meta, matrix: [], index: index, dir: dir,
        itemID: tail.i, mtime: 2, size: 200, detections: [], threshold: 0.5)
    try E2EProbeUtil.expect(protected == nil, "changed photo overwrote a manual correction")

    let replacement = Data("changed".utf8)
    let update = try E2EProbeUtil.unwrap(FaceIncrementalUpdate.prepare(
        previous: meta, matrix: [], index: index, dir: dir, itemID: raw.i, mtime: 2, size: 100,
        detections: [(raw, a, replacement)], threshold: 0.5), "replacement")
    try E2EProbeUtil.expect(update.writeVectors(to: index), "write replacement")
    try update.finish(in: dir, index: index)
    let changed = try (0..<n).filter { try inode(file($0)) != original[$0] }
    let data = try Data(contentsOf: file(0))
    try E2EProbeUtil.expect(changed == [0] && data == replacement && update.meta.people == meta.people &&
                            update.meta.faces.dropFirst() == meta.faces.dropFirst(), "unrelated crop or identity changed")
    let oldID = meta.faces[0].vecUid(row: 0), newID = raw.vecUid(row: 0), tailID = tail.vecUid(row: n - 1)
    let vectors = index.getVectorsBatch(uids: [oldID, newID, tailID])
    try E2EProbeUtil.expect(vectors[oldID] == nil && vectors[newID] != nil && vectors[tailID] != nil, "bad vector delta")
    print("[face incremental] \(n) files, stamp only 0, replacement \(changed.count), unrelated changes 0")

    let p1 = dir.appendingPathComponent("crops/p1.jpg"), p2 = dir.appendingPathComponent("crops/p2.jpg")
    let originalCover = try inode(p1)
    var regrouped = update.meta
    regrouped.people[1].cover = 1
    try FaceIncrementalUpdate.reclustered(previous: update.meta, current: regrouped).finish(in: dir, index: index)
    let refreshed = try Data(contentsOf: p2), kept = try inode(p1)
    try E2EProbeUtil.expect(kept == originalCover && refreshed == crop(1), "consolidation rewrote an unchanged cover")
    try FaceIncrementalUpdate.reclustered(previous: regrouped, current: update.meta).finish(in: dir, index: index)
    let tailCover = try inode(p2)

    let shrink = try E2EProbeUtil.unwrap(FaceIncrementalUpdate.prepare(
        previous: update.meta, matrix: [], index: index, dir: dir, itemID: raw.i, mtime: 3, size: 200,
        detections: [], threshold: 0.5), "removal")
    try E2EProbeUtil.expect(shrink.writeVectors(to: index), "write removal")
    try shrink.finish(in: dir, index: index)
    let moved = try Data(contentsOf: file(0))
    let afterMove = try inode(p2)
    let centroid = FaceRecognitionEngine.centroidUid(forPersonId: "p1")
    let remaining = index.getVectorsBatch(uids: [newID, centroid, tailID])
    try E2EProbeUtil.expect(shrink.meta.faces.count == n - 1 && shrink.meta.items[tail.i]?.r == [0] &&
                            shrink.meta.faces[0].vecUid(row: 0) == tailID && shrink.meta.faces[0].pinned == true &&
                            shrink.meta.people.first?.cover == 0 && shrink.meta.people.first?.name == "Kept" &&
                            moved == crop(n - 1) && afterMove == tailCover && !FileManager.default.fileExists(atPath: file(n - 1).path) &&
                            remaining[tailID] != nil && remaining[newID] == nil && remaining[centroid] == nil,
                            "tail relocation damaged the crop, centroid or pinned identity")

    var extra = raw
    extra.fid = "extra"
    let append = try E2EProbeUtil.unwrap(FaceIncrementalUpdate.prepare(
        previous: meta, matrix: matrix, index: nil, dir: dir, itemID: raw.i, mtime: 3, size: 200,
        detections: [(raw, a, replacement), (extra, b, crop(n))], threshold: 0.5), "append")
    try E2EProbeUtil.expect(append.meta.items[raw.i]?.r == [0, n] && append.meta.assign[raw.i] == ["p1", "p2"] &&
                            Array(append.matrix[(n * d)..<((n + 1) * d)]) == b, "matrix append changed row order")
}
#endif

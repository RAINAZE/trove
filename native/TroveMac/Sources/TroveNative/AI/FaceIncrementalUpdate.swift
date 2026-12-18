import Accelerate
import Foundation

/// A row is a crop address. Replace the current asset in its own slots. Only a
/// reduction in face count can move another asset, from the tail into a hole.
struct FaceIncrementalUpdate: Sendable {
    var meta: FaceIndexMeta
    var matrix: [Float] = []
    var unmatched = 0
    private(set) var stampOnly = false
    private var vectors: [UInt64: [Float]] = [:]
    private var retired = Set<UInt64>()
    private var moves = [Int: Int]()  // destination -> original tail row
    private var crops = [Int: Data]()
    private var cleared = Set<Int>()
    private var covers = [String: Int]()
    private var removedPeople = Set<String>()

    static func prepare(
        previous: FaceIndexMeta, matrix: [Float], index: TroveVecIndexHandle?,
        dir: URL, itemID: String, mtime: Int64, size: Int64,
        detections: [(FaceRecord, [Float], Data?)], threshold: Float
    ) -> Self? {
        let dim = previous.dim
        let rows = (previous.items[itemID]?.r ?? []).sorted()
        guard dim > 0, detections.allSatisfy({ $0.1.count == dim }),
              rows.allSatisfy({ previous.faces.indices.contains($0) && previous.faces[$0].i == itemID }),
              index != nil || matrix.count >= previous.faces.count * dim else { return nil }

        var change = Self(meta: previous)
        if let item = previous.items[itemID], !rows.isEmpty {
            // PhotoKit can change a modification stamp without changing the
            // detected portraits. Keep the original identities and corrections.
            if item.s == size, rows.count == detections.count, zip(rows, detections).allSatisfy({ row, detection in
                guard previous.faces[row].b == detection.0.b, let jpeg = detection.2 else { return false }
                let crop = dir.appendingPathComponent("face_crops/\(row).jpg")
                return (try? Data(contentsOf: crop)) == jpeg
            }) {
                change.stampOnly = true
                change.meta.items[itemID]?.m = mtime
                change.meta.updatedAt = Date().timeIntervalSince1970
                change.matrix = matrix
                return change
            }
            let named = Set(previous.people.filter(\.isNamed).map(\.id))
            guard !FaceScanPlan.hasCorrections(item, in: previous, named: named) else { return nil }
        }
        let count = previous.faces.count - rows.count + detections.count
        let holes = Set(rows.dropFirst(detections.count))
        var touched = Set<String>()
        for row in rows {
            let face = previous.faces[row]
            change.retired.insert(face.vecUid(row: row))
            if !face.p.isEmpty { touched.insert(face.p) }
        }
        if count < previous.faces.count {
            var tail = previous.faces.count
            for hole in rows.dropFirst(detections.count) where hole < count {
                repeat { tail -= 1 } while holes.contains(tail)
                var moved = previous.faces[tail]
                moved.fid = moved.resolvedFaceId(row: tail)
                change.meta.faces[hole] = moved
                guard let pos = change.meta.items[moved.i]?.r.firstIndex(of: tail) else { return nil }
                change.meta.items[moved.i]?.r[pos] = hole
                change.moves[hole] = tail
            }
            change.meta.faces.removeLast(previous.faces.count - count)
            change.cleared.formUnion(count..<previous.faces.count)
            for i in change.meta.people.indices {
                let old = change.meta.people[i].cover
                if let move = change.moves.first(where: { $0.value == old }) {
                    change.meta.people[i].cover = move.key
                }
            }
        }

        let centroid = FaceRecognitionEngine.centroidUid(forPersonId:)
        let people = detections.isEmpty ? [] : previous.people.filter { $0.hidden != true && $0.n > 0 }
        var centers = index?.getVectorsBatch(uids: people.map { centroid($0.id) }) ?? [:]
        if index == nil {
            for person in people where (person.row + 1) * dim <= matrix.count {
                centers[centroid(person.id)] = Array(matrix[(person.row * dim)..<((person.row + 1) * dim)])
            }
        }
        var nextNumber = (previous.people.compactMap { Int($0.id.dropFirst()) }.max() ?? 0) + 1
        var nextSequence = (previous.people.map(\.seq).max() ?? 0) + 1
        var assigned = [String]()
        var added = [Int]()
        for (offset, detection) in detections.enumerated() {
            var (face, vector, jpeg) = detection
            vector = AICoreMLSupport.l2Normalize(vector)
            let row = offset < rows.count ? rows[offset] : change.meta.faces.count
            var best = threshold
            var personID: String?
            for person in change.meta.people where person.hidden != true {
                guard let center = centers[centroid(person.id)], center.count == dim else { continue }
                var similarity: Float = 0
                vDSP_dotpr(vector, 1, center, 1, &similarity, vDSP_Length(dim))
                if similarity >= best {
                    best = similarity
                    personID = person.id
                }
            }
            // A row address is not an identity. Never pass a pin or ignore flag
            // from a replaced image to a different detection in the same slot.
            if let personID {
                face.p = personID
                face.cover = nil
            } else {
                face.p = "p\(nextNumber)"
                face.cover = true
                centers[centroid(face.p)] = vector
                change.meta.people.append(FacePersonRecord(
                    id: face.p, name: "", seq: nextSequence, n: 1, row: 0, cover: row,
                    favorite: false, hidden: false))
                nextNumber += 1
                nextSequence += 1
                change.unmatched += 1
            }
            if face.fid?.isEmpty != false { face.fid = FaceRecognitionEngine.makeStableFaceId(itemId: itemID) }
            if row == change.meta.faces.count { change.meta.faces.append(face) }
            else { change.meta.faces[row] = face }
            added.append(row)
            if !assigned.contains(face.p) { assigned.append(face.p) }
            touched.insert(face.p)
            change.vectors[face.vecUid(row: row)] = vector
            if let jpeg { change.crops[row] = jpeg } else { change.cleared.insert(row) }
        }
        change.meta.items[itemID] = FaceItemRecord(m: mtime, s: size, r: added)
        change.meta.assign[itemID] = assigned
        change.meta.updatedAt = Date().timeIntervalSince1970

        if let index {
            change.updateCentroids(index, touched: touched)
        } else {
            // Keep the float-backed index in the same order as the compact rows.
            change.matrix.reserveCapacity(count * dim)
            for (row, face) in change.meta.faces.enumerated() {
                if let value = change.vectors[face.vecUid(row: row)] {
                    change.matrix.append(contentsOf: value)
                } else {
                    let source = change.moves[row] ?? row
                    change.matrix.append(contentsOf: matrix[(source * dim)..<((source + 1) * dim)])
                }
            }
            FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &change.meta, embs: &change.matrix)
        }
        change.retired.subtract(change.vectors.keys)
        change.collectCoverChanges(previous: previous)
        return change
    }

    static func reclustered(previous: FaceIndexMeta, current: FaceIndexMeta) -> Self {
        var change = Self(meta: current)
        change.collectCoverChanges(previous: previous)
        return change
    }

    private mutating func collectCoverChanges(previous: FaceIndexMeta) {
        var old = Dictionary(uniqueKeysWithValues: previous.people.map { ($0.id, $0.cover) })
        for person in meta.people {
            let source = moves[person.cover] ?? person.cover
            let previousCover = old.removeValue(forKey: person.id)
            if previousCover != source || crops[person.cover] != nil || cleared.contains(person.cover) {
                covers[person.id] = person.cover
            }
        }
        removedPeople = Set(old.keys)
        retired.formUnion(removedPeople.map(FaceRecognitionEngine.centroidUid(forPersonId:)))
    }

    /// Centroids are keyed by person ID, so moving an unrelated row never
    /// requires writing its face vector or its centroid.
    private mutating func updateCentroids(_ index: TroveVecIndexHandle, touched: Set<String>) {
        var groups: [String: [Int]] = [:]
        for (row, face) in meta.faces.enumerated() where touched.contains(face.p) && face.ignored != true {
            groups[face.p, default: []].append(row)
        }
        let uids = groups.values.joined().map { meta.faces[$0].vecUid(row: $0) }
        var values = index.getVectorsBatch(uids: uids.filter { vectors[$0] == nil })
        values.merge(vectors) { _, new in new }
        meta.people.removeAll { touched.contains($0.id) && groups[$0.id] == nil }
        for i in meta.people.indices {
            meta.people[i].row = meta.faces.count + i
            let person = meta.people[i]
            guard let rows = groups[person.id] else { continue }
            let cover = rows.contains(person.cover) ? person.cover : rows.max {
                FaceClustering.coverScore(for: meta.faces[$0]) < FaceClustering.coverScore(for: meta.faces[$1])
            }!
            meta.people[i].n = rows.count
            meta.people[i].cover = cover
            meta.faces[cover].cover = true
            vectors[FaceRecognitionEngine.centroidUid(forPersonId: person.id)] =
                FaceClustering.weightedCentroid(rows: rows, faces: meta.faces, vectorsByUid: values, dim: meta.dim)
        }
    }

    func writeVectors(to index: TroveVecIndexHandle) -> Bool {
        let ids = Array(vectors.keys)
        return index.upsertBatch(itemUids: ids, vectorsFlat: ids.flatMap { vectors[$0]! }) == ids.count
    }

    /// Called on the serialized persistence queue, in the same order as metadata.
    func finish(in dir: URL, index: TroveVecIndexHandle?) throws {
        let faces = TrovePaths.ensureDirectory(dir.appendingPathComponent("face_crops", isDirectory: true))
        let people = TrovePaths.ensureDirectory(dir.appendingPathComponent("crops", isDirectory: true))
        func faceURL(_ row: Int) -> URL { faces.appendingPathComponent("\(row).jpg") }
        var invalidations = Set<String>()
        defer { PersonAvatarCache.shared.invalidateBatch(paths: invalidations) }
        func replace(_ url: URL, with data: Data?) throws {
            invalidations.insert(url.path)
            if let data { try data.write(to: url, options: .atomic) }
            else if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        func read(_ row: Int) throws -> Data? {
            let url = faceURL(row)
            return FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        }
        for (dst, src) in moves { try replace(faceURL(dst), with: read(src)) }
        for row in cleared { try replace(faceURL(row), with: nil) }
        for (row, data) in crops { try replace(faceURL(row), with: data) }
        for id in removedPeople { try replace(people.appendingPathComponent("\(id).jpg"), with: nil) }
        for (id, row) in covers { try replace(people.appendingPathComponent("\(id).jpg"), with: read(row)) }
        if !retired.isEmpty, let index, index.removeBatch(itemUids: Array(retired)) < 0 {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

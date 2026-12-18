import Accelerate
import Foundation

/// Pure stateless face clustering, centroid recomputation, assignment mapping, and merge suggestion engine.
enum FaceClustering {
    /// Maximum sparse graph neighbors retained per face to break the O(F²) memory wall on 50k+ face libraries.
    static let maxNeighborsPerFace = 48

    /// Frontal-weighted portrait cover score: `q * w * cos(yaw)` (clamped so steep profile views never turn negative).
    static func coverScore(for face: FaceRecord) -> Float {
        let yawAbs = abs(face.yaw ?? 0)
        let frontalWeight = max(0.12, cos(min(yawAbs, Float.pi * 0.49)))
        return max(0.01, face.q) * max(1.0, face.w) * frontalWeight
    }

    static func buildAssignMap(items: [String: FaceItemRecord], faces: [FaceRecord]) -> [String: [String]] {
        var assign: [String: [String]] = [:]
        assign.reserveCapacity(items.count)
        for iid in items.keys { assign[iid] = [] }
        for f in faces where !(f.ignored ?? false) && !f.p.isEmpty {
            var arr = assign[f.i] ?? []
            if !arr.contains(f.p) { arr.append(f.p) }
            assign[f.i] = arr
        }
        return assign
    }

    static func buildLibraryPeopleMap(meta: FaceIndexMeta, itemID: String? = nil) -> [String: [String]] {
        let byId = Dictionary(uniqueKeysWithValues: meta.people.map { ($0.id, $0) })
        let assignments = itemID.map { [$0: meta.assign[$0] ?? []] } ?? meta.assign
        var out: [String: [String]] = [:]
        out.reserveCapacity(assignments.count)
        for (iid, pids) in assignments {
            var names: [String] = []
            for pid in pids {
                if let p = byId[pid] {
                    let lbl = p.displayLabel
                    if !names.contains(lbl) { names.append(lbl) }
                }
            }
            if !names.isEmpty || itemID != nil {
                out[iid] = names
            }
        }
        return out
    }

    static func weightedCentroid(rows: [Int], faces: [FaceRecord], embs: [Float], dim: Int) -> [Float] {
        var acc = [Float](repeating: 0, count: dim)
        for r in rows where r >= 0 && (r + 1) * dim <= embs.count {
            let yawAbs = abs(faces[r].yaw ?? 0)
            let frontal = max(0.25, cos(min(yawAbs, Float.pi * 0.49)))
            let w = max(0.05, faces[r].q * frontal)
            let s = r * dim
            for d in 0..<dim {
                acc[d] += embs[s + d] * w
            }
        }
        return AICoreMLSupport.l2Normalize(acc)
    }

    static func weightedCentroid(
        rows: [Int],
        faces: [FaceRecord],
        vectorsByUid: [UInt64: [Float]],
        dim: Int
    ) -> [Float] {
        var acc = [Float](repeating: 0, count: dim)
        for r in rows where r >= 0 && r < faces.count {
            let uid = faces[r].vecUid(row: r)
            guard let vec = vectorsByUid[uid], vec.count == dim else { continue }
            let yawAbs = abs(faces[r].yaw ?? 0)
            let frontal = max(0.25, cos(min(yawAbs, Float.pi * 0.49)))
            let w = max(0.05, faces[r].q * frontal)
            for d in 0..<dim {
                acc[d] += vec[d] * w
            }
        }
        return AICoreMLSupport.l2Normalize(acc)
    }

    /// Computes cosine similarity of every active face in `pid` to the person's centroid vector
    /// directly from partitioned Rust `mmap VecIndex` (zero full-library RAM).
    static func centroidSimilarities(
        forPersonId pid: String,
        meta: FaceIndexMeta,
        vecIndex: TroveVecIndexHandle
    ) -> [Int: Float] {
        let dim = meta.dim
        guard dim > 0, meta.people.contains(where: { $0.id == pid }) else { return [:] }
        var matchedRows: [Int] = []
        var uids: [UInt64] = []
        let centUid = FaceRecognitionEngine.centroidUid(forPersonId: pid)
        uids.append(centUid)
        for (r, f) in meta.faces.enumerated() where f.p == pid && !(f.ignored ?? false) {
            matchedRows.append(r)
            uids.append(f.vecUid(row: r))
        }
        guard !matchedRows.isEmpty else { return [:] }
        let vecs = vecIndex.getVectorsBatch(uids: uids)
        let centVec: [Float]
        if let stored = vecs[centUid], stored.count == dim {
            centVec = stored
        } else {
            centVec = weightedCentroid(rows: matchedRows, faces: meta.faces, vectorsByUid: vecs, dim: dim)
        }
        guard centVec.count == dim else { return [:] }
        var out: [Int: Float] = [:]
        out.reserveCapacity(matchedRows.count)
        for r in matchedRows {
            guard let fVec = vecs[meta.faces[r].vecUid(row: r)], fVec.count == dim else { continue }
            var dot: Float = 0
            vDSP_dotpr(fVec, 1, centVec, 1, &dot, vDSP_Length(dim))
            out[r] = max(-1.0, min(1.0, dot))
        }
        return out
    }

    /// Computes cosine similarity of every active face in `pid` to the person's centroid vector.
    /// Lower values indicate likely outliers / misclustered faces.
    static func centroidSimilarities(forPersonId pid: String, meta: FaceIndexMeta, embs: [Float]) -> [Int: Float] {
        let dim = meta.dim
        guard dim > 0, let person = meta.people.first(where: { $0.id == pid }) else { return [:] }
        let centOff = person.row * dim
        guard centOff >= 0, centOff + dim <= embs.count else { return [:] }

        var out: [Int: Float] = [:]
        embs.withUnsafeBufferPointer { ep in
            guard let base = ep.baseAddress else { return }
            let centPtr = base.advanced(by: centOff)
            for (r, f) in meta.faces.enumerated() where f.p == pid && !(f.ignored ?? false) {
                let fOff = r * dim
                guard fOff + dim <= embs.count else { continue }
                var dot: Float = 0
                vDSP_dotpr(base.advanced(by: fOff), 1, centPtr, 1, &dot, vDSP_Length(dim))
                out[r] = max(-1.0, min(1.0, dot))
            }
        }
        return out
    }

    static func clusterAndBuildMeta(
        libraryPath: String,
        modelId: String,
        dim: Int,
        threshold: Float,
        minQuality: Float,
        minWidth: Float,
        items: [String: FaceItemRecord],
        faces inputFaces: [FaceRecord],
        faceEmbs: [Float],
        prevMeta: FaceIndexMeta?,
        prevEmbs: [Float],
        cropsDir: URL,
        faceCropsDir: URL,
        retainedFaceCount: Int = 0,
        writeCovers: Bool = true
    ) -> (meta: FaceIndexMeta, matrix: [Float]) {
        var faces = inputFaces
        let F = faces.count
        if F == 0 {
            let emptyMeta = FaceIndexMeta(
                v: 2,
                cropVersion: FaceDetectionAligner.portraitCropVersion,
                library: libraryPath,
                modelId: modelId,
                dim: dim,
                clusterThreshold: threshold,
                minQuality: minQuality,
                minWidth: minWidth,
                items: items,
                faces: [],
                people: [],
                assign: [:],
                dismissedMerges: prevMeta?.dismissedMerges,
                updatedAt: Date().timeIntervalSince1970
            )
            return (emptyMeta, [])
        }

        // Preserve pinned & named people clusters
        let oldPeopleById = Dictionary(uniqueKeysWithValues: (prevMeta?.people ?? []).map { ($0.id, $0) })
        var pinnedByPid: [String: [Int]] = [:]
        var unclusteredRows: [Int] = []
        for i in 0..<F {
            if faces[i].ignored ?? false { continue }
            // Scoped updates retain existing assignments without marking them as manual edits.
            if (i < retainedFaceCount || faces[i].pinned == true) && !faces[i].p.isEmpty, oldPeopleById[faces[i].p] != nil {
                pinnedByPid[faces[i].p, default: []].append(i)
            } else {
                faces[i].p = ""
                unclusteredRows.append(i)
            }
        }

        var pinnedCentroids: [(pid: String, vec: [Float])] = []
        for (pid, rows) in pinnedByPid {
            if let person = oldPeopleById[pid], person.isNamed || !rows.isEmpty {
                let c = weightedCentroid(rows: rows, faces: faces, embs: faceEmbs, dim: dim)
                pinnedCentroids.append((pid, c))
            }
        }

        // Stage A: Match unclustered faces to pinned named centroids first
        var remaining: [Int] = []
        for r in unclusteredRows {
            let s = r * dim
            let vec = Array(faceEmbs[s..<(s + dim)])
            var bestPid: String?
            var bestSim: Float = threshold
            for (pid, cvec) in pinnedCentroids {
                var dot: Float = 0
                vDSP_dotpr(vec, 1, cvec, 1, &dot, vDSP_Length(dim))
                if dot >= bestSim {
                    bestSim = dot
                    bestPid = pid
                }
            }
            if let bestPid {
                faces[r].p = bestPid
            } else {
                remaining.append(r)
            }
        }

        // Stage B: Quality-weighted Chinese Whispers over a Chunked Top-K Sparse Neighbor Graph (O(F * K) memory)
        var subClusters: [[Int]] = []
        if !remaining.isEmpty {
            let uCount = remaining.count
            var uEmbs = [Float](repeating: 0, count: uCount * dim)
            for (ui, origRow) in remaining.enumerated() {
                let srcStart = origRow * dim
                let dstStart = ui * dim
                for d in 0..<dim {
                    uEmbs[dstStart + d] = faceEmbs[srcStart + d]
                }
            }

            let adj = buildChunkedTopKSparseGraph(
                uEmbs: uEmbs,
                remaining: remaining,
                faces: faces,
                uCount: uCount,
                dim: dim,
                threshold: threshold,
                topK: maxNeighborsPerFace
            )

            // Deterministic order by frontal-weighted portrait score descending
            let order = (0..<uCount).sorted {
                coverScore(for: faces[remaining[$0]]) > coverScore(for: faces[remaining[$1]])
            }
            var labels = Array(0..<uCount)

            for _ in 0..<15 {
                var changed = 0
                for u in order {
                    let nbrs = adj[u]
                    if nbrs.isEmpty { continue }
                    var votes: [Int: Float] = [:]
                    for (v, w) in nbrs {
                        votes[labels[v], default: 0] += w
                    }
                    if let best = votes.max(by: {
                        if abs($0.value - $1.value) > 1e-6 { return $0.value < $1.value }
                        return $0.key > $1.key
                    }) {
                        if labels[u] != best.key {
                            labels[u] = best.key
                            changed += 1
                        }
                    }
                }
                if changed == 0 { break }
            }

            var grouped: [Int: [Int]] = [:]
            for (ui, lbl) in labels.enumerated() {
                grouped[lbl, default: []].append(remaining[ui])
            }

            // Anti-chaining compactness check: eject outliers < threshold - 0.06
            let compactMin = threshold - 0.06
            var ejected: [Int] = []
            var cleanGroups: [[Int]] = []
            for (_, members) in grouped {
                if members.count <= 2 {
                    cleanGroups.append(members)
                    continue
                }
                let cent = weightedCentroid(rows: members, faces: faces, embs: faceEmbs, dim: dim)
                var kept: [Int] = []
                for r in members {
                    let s = r * dim
                    var dot: Float = 0
                    faceEmbs.withUnsafeBufferPointer { ep in
                        vDSP_dotpr(ep.baseAddress!.advanced(by: s), 1, cent, 1, &dot, vDSP_Length(dim))
                    }
                    if dot >= compactMin {
                        kept.append(r)
                    } else {
                        ejected.append(r)
                    }
                }
                if !kept.isEmpty { cleanGroups.append(kept) }
            }
            for r in ejected {
                cleanGroups.append([r])
            }
            subClusters = cleanGroups
        }

        // Match unnamed subClusters to previous people centroids when stable
        var oldCentroids: [(person: FacePersonRecord, vec: [Float])] = []
        if let pm = prevMeta, !pm.people.isEmpty {
            let fOld = pm.faces.count
            for p in pm.people where pinnedByPid[p.id] == nil {
                if p.row >= fOld && (p.row + 1) * dim <= prevEmbs.count {
                    let s = p.row * dim
                    oldCentroids.append((p, Array(prevEmbs[s..<(s + dim)])))
                }
            }
        }

        var usedOldIds = Set(pinnedByPid.keys)
        var nextPidNum = 1
        var nextSeqNum = 1
        for p in prevMeta?.people ?? [] {
            if p.id.hasPrefix("p"), let num = Int(p.id.dropFirst()) {
                nextPidNum = max(nextPidNum, num + 1)
            }
            nextSeqNum = max(nextSeqNum, p.seq + 1)
        }

        var finalPeople: [FacePersonRecord] = []
        var centroidMatrix: [Float] = []

        var rowsByPid = [String: [Int]]()
        for row in faces.indices where faces[row].ignored != true && !faces[row].p.isEmpty {
            rowsByPid[faces[row].p, default: []].append(row)
        }
        for (pid, _) in pinnedByPid.sorted(by: { $0.value.count > $1.value.count }) {
            guard let allRowsForPid = rowsByPid[pid], let oldP = oldPeopleById[pid] else { continue }
            let cover = (oldP.cover >= 0 && oldP.cover < F && faces[oldP.cover].p == pid)
                ? oldP.cover
                : (allRowsForPid.max { coverScore(for: faces[$0]) < coverScore(for: faces[$1]) } ?? allRowsForPid[0])
            faces[cover].cover = true
            let cent = weightedCentroid(rows: allRowsForPid, faces: faces, embs: faceEmbs, dim: dim)
            centroidMatrix.append(contentsOf: cent)
            finalPeople.append(FacePersonRecord(
                id: pid,
                name: oldP.name,
                seq: oldP.seq,
                n: allRowsForPid.count,
                row: F + finalPeople.count,
                cover: cover,
                favorite: oldP.favorite,
                hidden: oldP.hidden
            ))
        }

        let sortedSubs = subClusters.sorted { $0.count > $1.count }
        for rows in sortedSubs where !rows.isEmpty {
            let cent = weightedCentroid(rows: rows, faces: faces, embs: faceEmbs, dim: dim)
            var matchedOld: FacePersonRecord?
            var bestSim: Float = max(0.45, threshold)
            for (oldP, oldVec) in oldCentroids where !usedOldIds.contains(oldP.id) {
                var dot: Float = 0
                vDSP_dotpr(cent, 1, oldVec, 1, &dot, vDSP_Length(dim))
                if dot >= bestSim {
                    bestSim = dot
                    matchedOld = oldP
                }
            }

            let pid: String
            let seq: Int
            let name: String
            let fav: Bool?
            let hid: Bool?
            if let matchedOld {
                usedOldIds.insert(matchedOld.id)
                pid = matchedOld.id
                seq = matchedOld.seq
                name = matchedOld.name
                fav = matchedOld.favorite
                hid = matchedOld.hidden
            } else {
                pid = "p\(nextPidNum)"
                seq = nextSeqNum
                nextPidNum += 1
                nextSeqNum += 1
                name = ""
                fav = false
                hid = false
            }

            for r in rows { faces[r].p = pid }
            let cover = rows.max { coverScore(for: faces[$0]) < coverScore(for: faces[$1]) } ?? rows[0]
            faces[cover].cover = true
            centroidMatrix.append(contentsOf: cent)
            finalPeople.append(FacePersonRecord(
                id: pid,
                name: name,
                seq: seq,
                n: rows.count,
                row: F + finalPeople.count,
                cover: cover,
                favorite: fav,
                hidden: hid
            ))
        }

        // Silent consolidation commits its changed covers after checking the
        // library and catalog revision. Full scans write into their staging area.
        if writeCovers {
            let fm = FileManager.default
            for p in finalPeople {
                let dst = cropsDir.appendingPathComponent("\(p.id).jpg")
                if p.cover < retainedFaceCount && fm.fileExists(atPath: dst.path) { continue }
                let src = faceCropsDir.appendingPathComponent("\(p.cover).jpg")
                if fm.fileExists(atPath: src.path) {
                    try? fm.removeItem(at: dst)
                    try? fm.copyItem(at: src, to: dst)
                }
            }
        }

        let assign = buildAssignMap(items: items, faces: faces)

        var fullMatrix = [Float]()
        fullMatrix.reserveCapacity((F + finalPeople.count) * dim)
        fullMatrix.append(contentsOf: faceEmbs.prefix(F * dim))
        fullMatrix.append(contentsOf: centroidMatrix)

        let outMeta = FaceIndexMeta(
            v: 2,
            cropVersion: prevMeta != nil ? prevMeta?.cropVersion : FaceDetectionAligner.portraitCropVersion,
            library: libraryPath,
            modelId: modelId,
            dim: dim,
            clusterThreshold: threshold,
            minQuality: minQuality,
            minWidth: minWidth,
            items: items,
            faces: faces,
            people: finalPeople,
            assign: assign,
            dismissedMerges: prevMeta?.dismissedMerges,
            updatedAt: Date().timeIntervalSince1970
        )
        return (outMeta, fullMatrix)
    }

    /// Builds a chunked Top-K sparse neighbor graph in tiled row/column blocks so peak RAM
    /// stays strictly bounded at O(F * K) instead of blowing up at O(F²) on large face datasets.
    private static func buildChunkedTopKSparseGraph(
        uEmbs: [Float],
        remaining: [Int],
        faces: [FaceRecord],
        uCount: Int,
        dim: Int,
        threshold: Float,
        topK: Int
    ) -> [[(Int, Float)]] {
        var adj = [[(Int, Float)]](repeating: [], count: uCount)
        guard uCount >= 2 else { return adj }

        let rowBlockSize = 256
        let colBlockSize = 2048
        var colBlockT = [Float](repeating: 0, count: dim * min(colBlockSize, uCount))
        var simBlock = [Float](repeating: 0, count: min(rowBlockSize, uCount) * min(colBlockSize, uCount))
        var rowTopK = [[(node: Int, sim: Float, weight: Float)]](repeating: [], count: uCount)
        for i in 0..<uCount {
            rowTopK[i].reserveCapacity(min(topK, 16))
        }

        var colStart = 0
        while colStart < uCount {
            let cLen = min(colBlockSize, uCount - colStart)
            uEmbs.withUnsafeBufferPointer { src in
                colBlockT.withUnsafeMutableBufferPointer { dst in
                    vDSP_mtrans(
                        src.baseAddress!.advanced(by: colStart * dim),
                        1,
                        dst.baseAddress!,
                        1,
                        vDSP_Length(dim),
                        vDSP_Length(cLen)
                    )
                }
            }

            var rowStart = 0
            while rowStart < uCount {
                let rLen = min(rowBlockSize, uCount - rowStart)
                uEmbs.withUnsafeBufferPointer { aPtr in
                    colBlockT.withUnsafeBufferPointer { bPtr in
                        simBlock.withUnsafeMutableBufferPointer { cPtr in
                            vDSP_mmul(
                                aPtr.baseAddress!.advanced(by: rowStart * dim),
                                1,
                                bPtr.baseAddress!,
                                1,
                                cPtr.baseAddress!,
                                1,
                                vDSP_Length(rLen),
                                vDSP_Length(cLen),
                                vDSP_Length(dim)
                            )
                        }
                    }
                }

                for li in 0..<rLen {
                    let i = rowStart + li
                    let qi = faces[remaining[i]].q
                    let base = li * cLen
                    for lj in 0..<cLen {
                        let j = colStart + lj
                        if i == j { continue }
                        let sim = simBlock[base + lj]
                        if sim < threshold { continue }

                        // Keep only Top-K strongest neighbors per node (bounded O(F * K) graph).
                        var list = rowTopK[i]
                        if list.count == topK, let worst = list.last, sim <= worst.sim {
                            continue
                        }
                        let qj = faces[remaining[j]].q
                        let diff = sim - threshold + 0.01
                        let w = diff * diff * min(qi, qj)
                        var ins = list.count
                        while ins > 0 && list[ins - 1].sim < sim {
                            ins -= 1
                        }
                        if list.count < topK {
                            list.insert((j, sim, w), at: ins)
                        } else {
                            list.removeLast()
                            list.insert((j, sim, w), at: ins)
                        }
                        rowTopK[i] = list
                    }
                }
                rowStart += rLen
            }
            colStart += cLen
        }

        for i in 0..<uCount {
            adj[i] = rowTopK[i].map { ($0.node, $0.weight) }
        }
        return adj
    }

    static func rebuildPeopleAndCentroidsInPlace(meta: inout FaceIndexMeta, embs: inout [Float]) {
        let F = meta.faces.count
        let dim = meta.dim
        guard F > 0 else {
            meta.people = []
            meta.assign = [:]
            embs = []
            return
        }
        let hasValidEmbs = (dim > 0 && embs.count >= F * dim)
        let faceSlice = hasValidEmbs ? Array(embs[0..<(F * dim)]) : []

        var groups: [String: [Int]] = [:]
        for i in 0..<F {
            meta.faces[i].cover = nil
            if !(meta.faces[i].ignored ?? false), !meta.faces[i].p.isEmpty {
                groups[meta.faces[i].p, default: []].append(i)
            }
        }

        let oldById = Dictionary(uniqueKeysWithValues: meta.people.map { ($0.id, $0) })
        var nextPeople: [FacePersonRecord] = []
        var centMatrix: [Float] = []

        for (pid, rows) in groups.sorted(by: { $0.value.count > $1.value.count }) {
            let old = oldById[pid]
            let cover: Int = {
                if let prevCov = old?.cover, rows.contains(prevCov) { return prevCov }
                return rows.max { coverScore(for: meta.faces[$0]) < coverScore(for: meta.faces[$1]) } ?? rows[0]
            }()
            meta.faces[cover].cover = true
            if hasValidEmbs {
                let cent = weightedCentroid(rows: rows, faces: meta.faces, embs: faceSlice, dim: dim)
                centMatrix.append(contentsOf: cent)
            }
            nextPeople.append(FacePersonRecord(
                id: pid,
                name: old?.name ?? "",
                seq: old?.seq ?? (nextPeople.count + 1),
                n: rows.count,
                row: F + nextPeople.count,
                cover: cover,
                favorite: old?.favorite,
                hidden: old?.hidden
            ))
        }

        meta.people = nextPeople
        meta.assign = buildAssignMap(items: meta.items, faces: meta.faces)

        if hasValidEmbs {
            var newEmbs = [Float]()
            newEmbs.reserveCapacity((F + nextPeople.count) * dim)
            newEmbs.append(contentsOf: faceSlice)
            newEmbs.append(contentsOf: centMatrix)
            embs = newEmbs
        } else {
            embs = []
        }
    }

    /// Rebuilds `meta.people` & `meta.assign` and updates ONLY affected person centroids inside
    /// partitioned Rust `mmap VecIndex` (zero full-library float32 RAM allocation).
    static func rebuildPeopleAndCentroidsInPlace(
        meta: inout FaceIndexMeta,
        vecIndex: TroveVecIndexHandle,
        touchedPids: Set<String>? = nil
    ) {
        let F = meta.faces.count
        let dim = meta.dim
        let oldPids = Set(meta.people.map(\.id))
        guard F > 0 else {
            if !oldPids.isEmpty {
                _ = vecIndex.removeBatch(itemUids: oldPids.map(FaceRecognitionEngine.centroidUid(forPersonId:)))
            }
            meta.people = []
            meta.assign = [:]
            return
        }

        var groups: [String: [Int]] = [:]
        for i in 0..<F {
            meta.faces[i].cover = nil
            if !(meta.faces[i].ignored ?? false), !meta.faces[i].p.isEmpty {
                groups[meta.faces[i].p, default: []].append(i)
            }
        }

        let oldById = Dictionary(uniqueKeysWithValues: meta.people.map { ($0.id, $0) })
        var nextPeople: [FacePersonRecord] = []
        var pidsNeedingCentroid: [(pid: String, rows: [Int])] = []

        for (pid, rows) in groups.sorted(by: { $0.value.count > $1.value.count }) {
            let old = oldById[pid]
            let cover: Int = {
                if let prevCov = old?.cover, rows.contains(prevCov) { return prevCov }
                return rows.max { coverScore(for: meta.faces[$0]) < coverScore(for: meta.faces[$1]) } ?? rows[0]
            }()
            meta.faces[cover].cover = true
            let shouldRecompute = (touchedPids == nil) || (touchedPids?.contains(pid) == true) || (old == nil)
            if shouldRecompute {
                pidsNeedingCentroid.append((pid, rows))
            }
            nextPeople.append(FacePersonRecord(
                id: pid,
                name: old?.name ?? "",
                seq: old?.seq ?? (nextPeople.count + 1),
                n: rows.count,
                row: F + nextPeople.count,
                cover: cover,
                favorite: old?.favorite,
                hidden: old?.hidden
            ))
        }

        meta.people = nextPeople
        meta.assign = buildAssignMap(items: meta.items, faces: meta.faces)

        let nextPidSet = Set(nextPeople.map(\.id))
        let removedPids = oldPids.subtracting(nextPidSet)
        if !removedPids.isEmpty {
            _ = vecIndex.removeBatch(itemUids: removedPids.map(FaceRecognitionEngine.centroidUid(forPersonId:)))
        }

        guard dim > 0, !pidsNeedingCentroid.isEmpty else { return }
        var fetchUids: [UInt64] = []
        for (_, rows) in pidsNeedingCentroid {
            for r in rows { fetchUids.append(meta.faces[r].vecUid(row: r)) }
        }
        let faceVecs = vecIndex.getVectorsBatch(uids: fetchUids)
        var upsertUids: [UInt64] = []
        var upsertFlat: [Float] = []
        upsertUids.reserveCapacity(pidsNeedingCentroid.count)
        upsertFlat.reserveCapacity(pidsNeedingCentroid.count * dim)
        for (pid, rows) in pidsNeedingCentroid {
            let cent = weightedCentroid(rows: rows, faces: meta.faces, vectorsByUid: faceVecs, dim: dim)
            if cent.count == dim {
                upsertUids.append(FaceRecognitionEngine.centroidUid(forPersonId: pid))
                upsertFlat.append(contentsOf: cent)
            }
        }
        if !upsertUids.isEmpty {
            _ = vecIndex.upsertBatch(itemUids: upsertUids, vectorsFlat: upsertFlat)
        }
    }

    /// Computes person merge suggestions by loading ONLY active person centroids from Rust `mmap VecIndex`.
    static func computeMergeSuggestions(
        meta: FaceIndexMeta,
        vecIndex: TroveVecIndexHandle
    ) -> [FaceMergeSuggestion] {
        let dim = meta.dim
        let active = meta.people.filter { !($0.hidden ?? false) && $0.n > 0 }
        guard active.count >= 2, dim > 0 else { return [] }

        let centroidUids = active.map { FaceRecognitionEngine.centroidUid(forPersonId: $0.id) }
        let centMap = vecIndex.getVectorsBatch(uids: centroidUids)

        var validPeople: [FacePersonRecord] = []
        var cMat: [Float] = []
        validPeople.reserveCapacity(active.count)
        cMat.reserveCapacity(active.count * dim)
        for (p, uid) in zip(active, centroidUids) {
            if let v = centMap[uid], v.count == dim {
                validPeople.append(p)
                cMat.append(contentsOf: v)
            }
        }
        let pCount = validPeople.count
        guard pCount >= 2 else { return [] }

        let dismissed = Set(meta.dismissedMerges ?? [])
        let lowSim = max(0.36, meta.clusterThreshold - 0.10)
        let highSim = meta.clusterThreshold + 0.05

        var cMatT = [Float](repeating: 0, count: dim * pCount)
        cMat.withUnsafeBufferPointer { src in
            cMatT.withUnsafeMutableBufferPointer { dst in
                vDSP_mtrans(src.baseAddress!, 1, dst.baseAddress!, 1, vDSP_Length(dim), vDSP_Length(pCount))
            }
        }

        var suggestions: [FaceMergeSuggestion] = []
        let blockRows = 256
        var simBlock = [Float](repeating: 0, count: min(blockRows, pCount) * pCount)
        var rowBlock = 0
        while rowBlock < pCount {
            let bLen = min(blockRows, pCount - rowBlock)
            cMat.withUnsafeBufferPointer { aPtr in
                cMatT.withUnsafeBufferPointer { bPtr in
                    simBlock.withUnsafeMutableBufferPointer { cPtr in
                        vDSP_mmul(
                            aPtr.baseAddress!.advanced(by: rowBlock * dim),
                            1,
                            bPtr.baseAddress!,
                            1,
                            cPtr.baseAddress!,
                            1,
                            vDSP_Length(bLen),
                            vDSP_Length(pCount),
                            vDSP_Length(dim)
                        )
                    }
                }
            }
            for li in 0..<bLen {
                let i = rowBlock + li
                let a = validPeople[i]
                let base = li * pCount
                for j in (i + 1)..<pCount {
                    let dot = simBlock[base + j]
                    if dot >= lowSim && dot < highSim {
                        let b = validPeople[j]
                        let pairKey = a.id < b.id ? "\(a.id)|\(b.id)" : "\(b.id)|\(a.id)"
                        if !dismissed.contains(pairKey) {
                            suggestions.append(FaceMergeSuggestion(pidA: a.id, pidB: b.id, similarity: dot))
                        }
                    }
                }
            }
            rowBlock += bLen
        }

        suggestions.sort { $0.similarity > $1.similarity }
        return Array(suggestions.prefix(12))
    }

    static func computeMergeSuggestions(meta: FaceIndexMeta, embs: [Float]) -> [FaceMergeSuggestion] {
        let F = meta.faces.count
        let dim = meta.dim
        let active = meta.people.filter { !($0.hidden ?? false) && $0.n > 0 }
        guard active.count >= 2, dim > 0, embs.count >= (F + meta.people.count) * dim else { return [] }

        let dismissed = Set(meta.dismissedMerges ?? [])
        let lowSim = max(0.36, meta.clusterThreshold - 0.10)
        let highSim = meta.clusterThreshold + 0.05

        // Build compact centroid matrix for BLAS-accelerated pairwise comparison (fast even at 3000+ people).
        let pCount = active.count
        var cMat = [Float](repeating: 0, count: pCount * dim)
        for (idx, p) in active.enumerated() {
            let off = p.row * dim
            guard off >= 0, off + dim <= embs.count else { continue }
            let dst = idx * dim
            for k in 0..<dim { cMat[dst + k] = embs[off + k] }
        }
        var cMatT = [Float](repeating: 0, count: dim * pCount)
        cMat.withUnsafeBufferPointer { src in
            cMatT.withUnsafeMutableBufferPointer { dst in
                vDSP_mtrans(src.baseAddress!, 1, dst.baseAddress!, 1, vDSP_Length(dim), vDSP_Length(pCount))
            }
        }

        var suggestions: [FaceMergeSuggestion] = []
        let blockRows = 256
        var simBlock = [Float](repeating: 0, count: min(blockRows, pCount) * pCount)
        var rowBlock = 0
        while rowBlock < pCount {
            let bLen = min(blockRows, pCount - rowBlock)
            cMat.withUnsafeBufferPointer { aPtr in
                cMatT.withUnsafeBufferPointer { bPtr in
                    simBlock.withUnsafeMutableBufferPointer { cPtr in
                        vDSP_mmul(
                            aPtr.baseAddress!.advanced(by: rowBlock * dim),
                            1,
                            bPtr.baseAddress!,
                            1,
                            cPtr.baseAddress!,
                            1,
                            vDSP_Length(bLen),
                            vDSP_Length(pCount),
                            vDSP_Length(dim)
                        )
                    }
                }
            }
            for li in 0..<bLen {
                let i = rowBlock + li
                let a = active[i]
                let base = li * pCount
                for j in (i + 1)..<pCount {
                    let dot = simBlock[base + j]
                    if dot >= lowSim && dot < highSim {
                        let b = active[j]
                        let pairKey = a.id < b.id ? "\(a.id)|\(b.id)" : "\(b.id)|\(a.id)"
                        if !dismissed.contains(pairKey) {
                            suggestions.append(FaceMergeSuggestion(pidA: a.id, pidB: b.id, similarity: dot))
                        }
                    }
                }
            }
            rowBlock += bLen
        }

        suggestions.sort { $0.similarity > $1.similarity }
        return Array(suggestions.prefix(12))
    }
}

import Foundation

/// Eligibility and source resolution are shared with semantic indexing. Only
/// jobs in the requested scope may read media or contribute to task progress.
struct FaceScanPlan {
    struct Job: Sendable {
        let id: String
        let path: String
        let size: Int64
        let mtime: Int64
    }

    var retained: [Job] = []
    var todo: [Job] = []
    let total: Int
    var failures: [String: String]

    static func hasCorrections(_ item: FaceItemRecord, in previous: FaceIndexMeta, named: Set<String>) -> Bool {
        item.r.contains { row in
            guard previous.faces.indices.contains(row) else { return true }
            let face = previous.faces[row]
            return face.pinned == true || face.ignored == true || (face.cover == true && named.contains(face.p))
        }
    }

    init(scope: SemanticIndexPlan, previous: FaceIndexMeta?, partial: Bool,
         failures: [String: String]) throws {
        total = scope.jobs.count
        self.failures = failures
        var keep = partial ? (previous?.items ?? [:]) : [:]
        let named = Set(previous?.people.filter(\.isNamed).map(\.id) ?? [])
        for job in scope.jobs {
            try Task.checkCancellation()
            let old = previous?.items[job.id]
            if let old, old.s == job.size, old.m == job.mtime {
                self.failures[job.id] = nil
                keep[job.id] = old
                continue
            }
            let source = job.source
            let raw = FaceRecognitionEngine.rawImageExts.contains(AICoreMLSupport.normalizedExtension(source.ext))
            guard let path = AICoreMLSupport.preferredLocalAssetPath(
                primary: raw ? source.thumb : source.original, fallback: raw ? source.original : source.thumb
            ) else {
                self.failures[job.id] = AIRecoveryText.t("local")
                keep[job.id] = old
                continue
            }
            if let old, let previous, Self.hasCorrections(old, in: previous, named: named) {
                // A changed source cannot safely inherit a saved face assignment.
                keep[job.id] = old
                self.failures[job.id] = AIRecoveryText.t("faceChanged")
                continue
            }
            keep[job.id] = nil
            todo.append(Job(id: job.id, path: path, size: job.size, mtime: job.mtime))
        }
        // Preserve crop row order without sorting the library or touching the media.
        retained.reserveCapacity(keep.count)
        if let previous {
            for face in previous.faces {
                if let stamp = keep.removeValue(forKey: face.i) {
                    retained.append(Job(id: face.i, path: "", size: stamp.s, mtime: stamp.m))
                }
            }
        }
        for (id, stamp) in keep {
            retained.append(Job(id: id, path: "", size: stamp.s, mtime: stamp.m))
        }
    }
}

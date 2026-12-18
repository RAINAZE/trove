#if TROVE_VERIFY
import Foundation
import QuartzCore

/// Measures the workspace loader and the first requested detail page. No
/// AppKit view construction, catalog scan or model inference is timed here.
func runWorkRecordScaleProbe(outPath: String?) -> Int32 {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("trove-records-\(UUID().uuidString)")
    let state = root.appendingPathComponent("state")
    let library = root.appendingPathComponent("Test.trovelib")
    let prior = ProcessInfo.processInfo.environment["TROVE_STATE_DIR"]
    setenv("TROVE_STATE_DIR", state.path, 1)
    defer {
        if let prior { setenv("TROVE_STATE_DIR", prior, 1) } else { unsetenv("TROVE_STATE_DIR") }
        try? fm.removeItem(at: root)
    }
    do {
        try fm.createDirectory(at: state, withIntermediateDirectories: true)
        let created = TroveLibraryHandle.createManagedLibrary(path: library.path, name: "Records")
        let raw = try Data(contentsOf: library.appendingPathComponent("manifest.json"))
        let manifest = try JSONSerialization.jsonObject(with: raw) as? [String: Any]
        guard created?["status"] as? String == "success",
              let key = manifest?["library_id"] as? String,
              let handle = TroveLibraryHandle(path: library.path, cacheDir: nil) else {
            throw ProbeFailure("Could not create isolated library")
        }
        let db = WorkRecordDB(library: handle, libraryID: key)
        let directory = state.appendingPathComponent("workspaces").appendingPathComponent(key)
        try db.migrate(from: directory)
        func timed<T>(_ run: () throws -> T) rethrows -> (T, Double) {
            let start = CACurrentMediaTime()
            let value = try run()
            return (value, (CACurrentMediaTime() - start) * 1000)
        }
        let (initial, emptyMS) = try timed { try WorkspaceStorage.load(db, directory: directory) }
        guard initial.receipts.isEmpty, initial.lists.isEmpty, initial.sessions.isEmpty else {
            throw ProbeFailure("Work records leaked into the test")
        }
        let ids = (0..<50_000).map { "synthetic-\($0)" }
        let list = TaskContext(libraryID: key, name: "All", assets: OrderedAssetSet(ids))
        let picks = Dictionary(uniqueKeysWithValues: ids.prefix(1000).map { ($0, TriageFlag.pick) })
        let review = ReviewSession(revision: UUID().uuidString, decisions: picks, libraryID: key, source: .group,
                                   rounds: [ids, Array(ids.prefix(1000))], stage: .survey, focusID: ids[103])
        try db.write([try .init(list, kind: "list", id: list.id),
                      try .init(review, kind: "review", id: review.key)])
        let receipts = 512, entries = 100
        for start in stride(from: 0, to: receipts, by: 32) {
            let batch = try (start..<start + 32).map { i -> WorkRecordDB.Change in
                let rows = (0..<entries).map { j in
                    TaskEntry(assetID: ids[(i * entries + j) % ids.count], status: .success)
                }
                let task = TaskReceipt(id: "batch-\(i)", libraryID: key, kind: .delivery, title: "Delivered", entries: rows)
                return try .init(task, kind: "task", id: task.id)
            }
            try db.write(batch)
        }
        let (loaded, loadMS) = try timed { try WorkspaceStorage.load(db, directory: directory) }
        guard loaded.lists.first?.assets.ids == ids, loaded.sessions.first?.rounds == review.rounds,
              loaded.sessions.first?.focusID == review.focusID, loaded.sessions.first?.decisions == picks,
              loaded.receipts.count == receipts,
              loaded.receipts.allSatisfy({ $0.entryCount == entries && $0.entries.isEmpty }) else {
            throw ProbeFailure("Workspace loaded wrong order, decisions or eagerly decoded successful task details")
        }
        let (page, pageMS) = try timed {
            try db.page(TaskReceipt.self, kind: "task", id: "batch-2", memberOffset: 40, memberLimit: 20)
        }
        guard page.first?.entries.compactMap(\.assetID) == Array(ids[240..<260]) else {
            throw ProbeFailure("Detail page does not match delivered order")
        }
        let report: [String: Any] = [
            "passed": true, "list_members": ids.count, "review_decisions": picks.count,
            "receipts": receipts, "entries": entries * receipts, "empty_ms": emptyMS,
            "load_ms": loadMS, "detail_page_ms": pageMS, "physical_mib": verifyCurrentProcessRssMb()
        ]
        let encoded = try JSONSerialization.data(withJSONObject: report, options: .sortedKeys)
        if let outPath { try encoded.write(to: URL(fileURLWithPath: outPath), options: .atomic) }
        print(String(decoding: encoded, as: UTF8.self))
        return 0
    } catch {
        fputs("Workspace measurement failed \(error)\n", stderr)
        return 1
    }
}
#endif

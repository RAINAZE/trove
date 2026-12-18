import Foundation

@MainActor
func verifyMaintenance(_ st: AppState) async throws {
    let lib = try E2EProbeUtil.unwrap(st.libHandle, "maintenance requires isolated library")
    let item = try E2EProbeUtil.unwrap(lib.itemId(itemIdx: 0), "missing fixture ID")
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("maintenance-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let folders = ["a", "b"]
    for name in folders {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        try Data([0, 1, 2]).write(to: url.appendingPathComponent("frame.png"))
    }
    try Data([0, 1, 2]).write(to: root.appendingPathComponent("unique.png"))
    func entry(_ id: String, _ name: String, _ size: Int64) -> MissingItemEntry {
        MissingItemEntry(id: id, itemIdx: 0, name: name, ext: "png", expectedPath: "/removed/\(name).png", size: size)
    }
    let entries = [entry("1", "frame", 3), entry("2", "frame", 4), entry("3", "gone", 3), entry("4", "unique", 3)]
    let plan = MissingRelinkPlan.scan(root: root, entries: entries)
    try E2EProbeUtil.expect(plan.rows.map(\.status) == [.ambiguous, .mismatch, .none, .ready],
                           "missing-file preview lost multiple matches, mismatches, or no-match reasons")
    try E2EProbeUtil.expect(plan.rows[0].candidates.count == 2 && plan.rows[0].suggested == nil, "ambiguous match was auto-selected")
    let scope = root.appendingPathComponent("isolated.trovelib").path
    defer {
        if let url = DuplicateIgnoreWhitelistStore.fileURL(for: scope) { try? fm.removeItem(at: url) }
    }
    let groups = Set((0..<100).map { DuplicateIgnoreWhitelistStore.signature(for: ["a\($0)", "b\($0)"]) })
    try E2EProbeUtil.expect(DuplicateIgnoreWhitelistStore.save(groups, for: scope), "ignored groups did not save")
    let restored = DuplicateIgnoreWhitelistStore.signature(for: ["b55", "a55"])
    let remaining = DuplicateIgnoreWhitelistStore.load(for: scope).subtracting([restored])
    try E2EProbeUtil.expect(DuplicateIgnoreWhitelistStore.save(remaining, for: scope)
        && DuplicateIgnoreWhitelistStore.load(for: scope) == groups.subtracting([restored]) && remaining.count == 99,
        "restoring a group disturbed other ignored groups")
    let risk = InspectorAssetPreservationSummary.staticFormatAgingRisk(forExt: "not-in-the-format-table")
    try E2EProbeUtil.expect(risk.risk == "unknown" && risk.recommended == nil, "unclassified extension received a rating")
    let psd = InspectorAssetPreservationSummary.staticFormatAgingRisk(forExt: "PSD")
    try E2EProbeUtil.expect(psd.risk == "high" && psd.recommended != nil, "format guidance missing from taxonomy")
    let source = try E2EProbeUtil.unwrap(lib.originalPath(itemIdx: 0), "missing original")
    let before = try Data(contentsOf: URL(fileURLWithPath: source))
    let viewURL = root.appendingPathComponent("preview.png")
    try before.write(to: viewURL)
    let ref = AssetRefRecord(id: "archive-proof-\(UUID().uuidString)", assetId: item, refKind: "archival_copy",
                             targetUri: viewURL.absoluteString, title: "View copy", note: "Synthetic file check")
    let (saved, _, _) = await st.executeOnWriteQueue(lib: lib) { handle, _ in
        let value = handle.upsertAssetRef(ref)
        return (value, value != nil)
    }
    let after = try Data(contentsOf: URL(fileURLWithPath: source))
    try E2EProbeUtil.expect(saved?.note == ref.note && before == after
        && lib.getAssetRefs(assetId: item)?.contains(where: { $0.id == ref.id && $0.targetUri == ref.targetUri }) == true,
        "archival reference did not retain original and check evidence")
    let (deleted, _, _) = await st.executeOnWriteQueue(lib: lib) { handle, _ in
        let removed = handle.deleteAssetRef(id: ref.id)
        return (removed, removed)
    }
    try E2EProbeUtil.expect(deleted, "archival test reference could not be removed")
}

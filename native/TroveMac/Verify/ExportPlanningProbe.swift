import Foundation

/// Exercise the same workflow envelope used by the naming preview, then compare
/// a sparse execution batch with its predicted paths in an isolated directory.
@MainActor
func verifyExportPlanning(_ st: AppState) async throws {
    let lib = try E2EProbeUtil.unwrap(st.libHandle, "export plan fixture missing")
    let first = try E2EProbeUtil.unwrap(lib.itemId(itemIdx: 0), "first source missing")
    let second = try E2EProbeUtil.unwrap(lib.itemId(itemIdx: 1), "second source missing")
    let entries = [ExportPlanEntry(id: second, sequence: 3), ExportPlanEntry(id: first, sequence: 106)]
    let summary = try lib.exportSummary(ids: [second, first], revision: lib.rev, hidden: [])
    try E2EProbeUtil.expect(summary.count == 2 && summary.samples.map { $0.entry.id } == [second, first], "summary order")
    let template = "Test:{seq}_{date}_{camera}_{w}x{h}"
    let plan = try lib.exportPlan(entries: entries, revision: lib.rev, hidden: [], format: .original,
                                  template: template, preserveFolders: false)
    let names = entries.flatMap { plan.rows[$0.id]?.filenames ?? [] }
    try E2EProbeUtil.expect(names.count == 2 && names[0].hasPrefix("Test_003_") && names[1].hasPrefix("Test_106_"),
                           "invalid native export names")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("Trove-plan-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let output = try await Task.detached(priority: .userInitiated) {
        let request = ExportTransformRequest(outDir: root, filenameTemplate: template)
        let raw = lib.exportTransform(ids: entries.map(\.id), request: request, sequence: entries.map(\.sequence))
        return try E2EProbeUtil.unwrap(TroveLibraryHandle.parseExportTransformResult(from: raw), "missing output plan")
    }.value
    try E2EProbeUtil.expect(output.items.map { URL(fileURLWithPath: $0.targetPath).lastPathComponent } == names &&
        output.files.allSatisfy(DeliveryManifest.readable), "preflight and written paths diverged")
    let groups = [[output.files[0]], [output.files[0]], [root.deletingLastPathComponent().appendingPathComponent("outside").path]]
    let issues = try lib.exportConflicts(root: root, overwrite: true, groups: groups)
    try E2EProbeUtil.expect(issues == [.existing, .duplicate, .invalid], "output reservation did not catch collisions")
}

import Foundation

@MainActor
func verifySemanticScope(_ app: AppState) async throws {
    let library = try E2EProbeUtil.unwrap(app.libHandle, "semantic coverage library")
    let query = try E2EProbeUtil.unwrap(app.queryHandle, "semantic coverage query")
    let rows = try SemanticCoverage.measure(library: library, revision: library.rev, query: query, selected: nil,
                                             blocked: app.restrictedAIFolderIds(), entries: [:], failures: [:])
    let a = try E2EProbeUtil.unwrap(rows.missing.first, "missing first semantic candidate")
    let b = try E2EProbeUtil.unwrap(rows.missing.dropFirst().first, "missing second semantic candidate")
    let indexed = SemanticIndexEntry(size: a.size, mtime: a.mtime, row: 0)
    let stale = SemanticIndexEntry(size: b.size, mtime: b.mtime &- 1, row: 1)
    let subset = try SemanticCoverage.measure(library: library, revision: library.rev, query: nil,
        selected: [b.index, a.index], blocked: [], entries: [a.id: indexed, b.id: stale], failures: [b.id: "retry"])
    try E2EProbeUtil.expect(subset.indexed == 1 && subset.missing == [b] && subset.failed == [b],
                            "scope must preserve stale and failed IDs independent of other rows")
    let plan = try SemanticIndexPlan.read(library: library, revision: library.rev, libraryPath: app.libraryPath,
                                         blocked: [], targets: subset.failed, limit: 0)
    try E2EProbeUtil.expect(plan.jobs.map(\.id) == [b.id] && plan.jobs.first?.source.original == library.originalPath(itemIdx: b.index),
                            "single retry must exclude successes and use the same source")
    app.setSelection([a.index, b.index], primary: a.index)
    let active = try await app.semanticCoverage(selectionOnly: true)
    try E2EProbeUtil.expect(active.total == 2, "selected-only coverage")
    _ = app.addItemToVisualRecipe(itemIdx: a.index, positive: true)
    _ = app.addItemToVisualRecipe(itemIdx: b.index, positive: false, defaultWeight: 0.7)
    app.visualRecipe.textOverlay = "studio"
    let preset = VisualRecipePreset(name: "test", app: app)
    _ = try preset.store()
    let saved = try E2EProbeUtil.unwrap(try VisualRecipePreset.load(app.workbench.libraryID).first, "saved recipe")
    app.visualRecipe.clear()
    try E2EProbeUtil.expect(saved.restore(in: app) && app.visualRecipe.entries.map(\.weight) == [1, -0.7]
                            && app.visualRecipe.textOverlay == "studio", "signed recipe replay")
    let leftovers = try saved.store(remove: true)
    try E2EProbeUtil.expect(leftovers.isEmpty, "recipe removal")
    app.searchDSL.matchSources = SearchMatchSources(dense: [a.id], descriptions: [b.id])
    app.semanticScoreById = [a.id: 0.9, b.id: 0.4]
    app.searchMode = .semantic
    app.searchText = "studio"
    try E2EProbeUtil.expect(app.resultEvidence(index: a.index, id: a.id) == ["dense"], "dense-only evidence")
    app.semanticScoreById.removeAll()
    try E2EProbeUtil.expect(app.searchDSL.matchSources.dense.isEmpty, "stale evidence after clear")
}

#if TROVE_VERIFY
import Foundation

@MainActor
func verifyFilingInbox(_ st: AppState) async throws {
    guard let lib = st.libHandle, let source = (0..<lib.itemCount)
        .compactMap({ lib.itemBrief(itemIdx: UInt32($0)) }).first(where: { !$0.folders.isEmpty }),
        let destination = source.folders.first else { throw ProbeFailure("No filed item in inbox fixture") }
    let id = source.id
    let staged = st.updateItems(ids: [id], spec: ["removeFolders": source.folders, "star": 0], triage: TriageFlag.none)
    let ready = await E2EProbeUtil.waitUntil(timeout: 5) {
        guard let index = st.itemIndex(forItemId: id) else { return false }
        return lib.itemBrief(itemIdx: index)?.folders.isEmpty == true
    }
    try E2EProbeUtil.expect(staged && ready, "Could not stage pending item")
    let receipt = TaskReceipt(libraryID: st.workbench.libraryID, kind: .ingest, title: "Inbox fixture",
        entries: [.init(assetID: id, status: .success)])
    st.workbench.record(receipt)
    let plan = try await st.filingPlan(mode: .batch, page: 0)
    guard let group = plan.groups.first(where: { $0.ids.contains(id) }) else {
        throw ProbeFailure("Inbox item missing from import batch")
    }
    try E2EProbeUtil.expect(group.batch == receipt.id && group.folder == destination, "Wrong batch or filing suggestion")
    let similar = try await st.filingPlan(mode: .similar, page: 0)
    try E2EProbeUtil.expect(similar.total == plan.total, "Grouping should not edit or discard pending assets")
    let timeline = try await st.filingPlan(mode: .time, page: 0)
    try E2EProbeUtil.expect(timeline.total == plan.total && timeline.groups.contains {
        $0.ids.contains(id) && $0.batch == nil
    }, "Time grouping changed inbox membership")
    try await st.saveFilingChoice(ids: [id], folder: destination, ignored: true)
    let ignored = try await st.filingPlan(mode: .batch, page: 0)
    try E2EProbeUtil.expect(ignored.total == plan.total && ignored.groups.contains {
        $0.ids.contains(id) && $0.ignored && $0.folder == nil
    }, "Ignoring a suggestion must keep the asset in the inbox")
    try await st.saveFilingChoice(ids: [id], folder: nil)
    let restored = try await st.filingPlan(mode: .batch, page: 0)
    try E2EProbeUtil.expect(restored.groups.contains {
        $0.ids.contains(id) && !$0.ignored && $0.folder == destination
    }, "Restoring a suggestion did not restore the same destination")
    var confirmed: [String]?
    let started = st.addItems(ids: [id], toFolder: destination, addingTags: ["reviewed-inbox"]) { confirmed = $0 }
    let finished = await E2EProbeUtil.waitUntil(timeout: 5) { confirmed != nil }
    let tag = st.itemIndex(forItemId: id).flatMap { lib.itemBrief(itemIdx: $0) }?.tags.contains("reviewed-inbox")
    try E2EProbeUtil.expect(tag == true, "Confirmed inbox tags were not filed")
    try E2EProbeUtil.expect(started && finished && confirmed == [id], "Unexpected confirmed inbox IDs")
    try await st.saveFilingChoice(ids: [id], folder: destination)
    let final = try await st.filingPlan(mode: .batch, page: 0)
    try E2EProbeUtil.expect(final.total == plan.total - 1, "Filing summary disagrees with committed membership")
}
#endif

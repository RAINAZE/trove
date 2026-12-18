import CTroveFFI
import Foundation

struct WorkflowReadFailure: LocalizedError {
    let message: String?
    var errorDescription: String? {
        switch message {
        case "review_conflict": return StudioText.t("reviewConflict")
        case "project_conflict": return StudioText.t("conflictReload")
        case "selection_hidden": return TroveL10n.t("organize.hidden", fallback: "选区包含已锁定的素材，请重新选择。")
        case "selection_changed": return TroveL10n.t("organize.changed", fallback: "素材已变化，请刷新后重试。")
        default: return message ?? TroveL10n.t("organize.read_failed", fallback: "无法读取素材信息。")
        }
    }
}

private struct WorkflowResponse<T: Decodable>: Decodable {
    let status: String
    let data: T?
    let message: String?

    /// Decode the Rust envelope directly, without building and re-encoding a dictionary.
    static func takeData(_ raw: UnsafeMutablePointer<CChar>?) throws -> T {
        guard let raw else { throw WorkflowReadFailure(message: nil) }
        defer { trove_string_free(raw) }
        let result = try JSONDecoder().decode(Self.self, from: Data(bytes: raw, count: strlen(raw)))
        guard result.status == "success", let value = result.data else {
            throw WorkflowReadFailure(message: result.message)
        }
        return value
    }
}

extension TroveLibraryHandle {
    private static func workflowReadJSON(_ library: OpaquePointer?, section: String) -> UnsafeMutablePointer<CChar>? {
        FFIJSON.withOptionalCString(section) { trove_lib_workflow_get_json(library, $0) }
    }

    private func workflowMutationJSON(op: String, payload: [String: Any]) -> UnsafeMutablePointer<CChar>? {
        guard let payloadStr = FFIJSON.encode(payload, context: "workflowMutate.\(op)") else { return nil }
        return op.withCString { oPtr in
            payloadStr.withCString { trove_lib_workflow_mutate_json(ptr, oPtr, $0) }
        }
    }

    /// Library-independent metadata, available before the first window opens.
    static func taxonomyManifest() -> [String: Any]? {
        FFIJSON.decodeDict(workflowReadJSON(nil, section: "taxonomy"))?["data"] as? [String: Any]
    }

    func workflowGet(section: String = "all") -> [String: Any]? {
        FFIJSON.decodeDict(Self.workflowReadJSON(ptr, section: section))
    }

    func workflowMutate(op: String, payload: [String: Any]) -> [String: Any]? {
        FFIJSON.decodeDict(workflowMutationJSON(op: op, payload: payload))
    }

    func readWorkflow<T: Decodable>(_ section: String, payload: some Encodable) throws -> T {
        let json = try JSONEncoder().encode(payload)
        let key = section + ":" + String(decoding: json, as: UTF8.self)
        return try WorkflowResponse<T>.takeData(Self.workflowReadJSON(ptr, section: key))
    }

    func workflowGetCodable<T: Decodable>(section: String, as type: T.Type) -> T? {
        try? WorkflowResponse<T>.takeData(Self.workflowReadJSON(ptr, section: section))
    }

    func workflowMutateCodable<T: Decodable>(op: String, payload: [String: Any], as type: T.Type) -> T? {
        try? WorkflowResponse<T>.takeData(workflowMutationJSON(op: op, payload: payload))
    }
}

import CTroveFFI
import Foundation

// MARK: - Shared C-ABI Codec & Typed Dual-Key JSON Helpers

enum FFIJSON {
    @inline(__always)
    static func withOptionalCString<R>(_ s: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        guard let s, !s.isEmpty else { return body(nil) }
        return s.withCString { body($0) }
    }

    static func encode(_ obj: Any, context: String) -> String? {
        do {
            let data = try JSONSerialization.data(withJSONObject: obj)
            return String(data: data, encoding: .utf8)
        } catch {
            fputs("[TroveBridge] JSON encode failed (\(context)): \(error.localizedDescription)\n", stderr)
            return nil
        }
    }

    @inline(__always)
    static func takeString(_ raw: UnsafeMutablePointer<CChar>?) -> String? {
        guard let raw else { return nil }
        defer { trove_string_free(raw) }
        return String(cString: raw)
    }

    /// A pure query operation, also available to the editor before opening a library.
    static func compileConditions(_ fields: [String: Any], groups: [[String: Any]]? = nil) -> String? {
        if fields.isEmpty {
            guard let groups, !groups.isEmpty else { return nil }
            return encode(groups, context: "scopeConditions")
        }
        var input = fields
        input["groups"] = groups
        guard let json = encode(input, context: "filterFields") else { return nil }
        return compileQueryJSON(operation: "__compile_conditions__", json: json)
    }

    static func smartFolderConditions(_ fields: [String: Any]) -> (groups: [[String: Any]], skipped: [String]) {
        guard !fields.isEmpty, let json = encode(fields, context: "smartFolder"),
              let result = compileQueryJSON(operation: "__smart_folder__", json: json),
              let data = try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any],
              let groups = data["groups"] as? [[String: Any]], let skipped = data["skipped"] as? [String]
        else { return ([], []) }
        return (groups, skipped)
    }

    private static func compileQueryJSON(operation: String, json: String) -> String? {
        let q = operation.withCString { op in
            json.withCString { body in
                trove_query_run_v2(nil, nil, nil, nil, nil, op, nil, body, false, false, false, false, false, 0)
            }
        }
        guard let q else { return nil }
        defer { trove_query_free(q) }
        return trove_query_total(q) > 0 ? takeString(trove_query_facets_json(nil, q)) : nil
    }

    static func decodeDict(_ raw: UnsafeMutablePointer<CChar>?) -> [String: Any]? {
        guard let str = takeString(raw), let data = str.data(using: .utf8) else { return nil }
        do {
            var response = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if committedRefreshFailed(response) {
                response?["message"] = TroveL10n.t(
                    "libio.s2.toast.committed_refresh_failed",
                    fallback: "更改已保存，但资源库未能刷新。请重新载入资源库，无需重复操作。"
                )
            }
            return response
        } catch {
            fputs("[TroveBridge] JSON decode failed: \(error.localizedDescription)\n", stderr)
            return nil
        }
    }

    static func decodeArray(_ raw: UnsafeMutablePointer<CChar>?) -> [[String: Any]]? {
        guard let str = takeString(raw), let data = str.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    }

    /// Iterates slices inside a Rust-owned `TroveIdBlob`, guaranteeing `trove_id_blob_free`.
    static func mapIdBlob<T>(
        _ blobPtr: UnsafeMutablePointer<TroveIdBlob>?,
        emptyFallbackCount: Int = 0,
        emptyValue: () -> T,
        transform: (UnsafeBufferPointer<UInt8>) -> T
    ) -> [T] {
        guard let blobPtr else {
            return emptyFallbackCount > 0 ? (0..<emptyFallbackCount).map { _ in emptyValue() } : []
        }
        defer { trove_id_blob_free(blobPtr) }
        let blob = blobPtr.pointee
        let cnt = Int(blob.count)
        guard cnt > 0, let offs = blob.offsets else {
            return emptyFallbackCount > 0 ? (0..<emptyFallbackCount).map { _ in emptyValue() } : []
        }
        let data = blob.data
        var out: [T] = []
        out.reserveCapacity(cnt)
        for i in 0..<cnt {
            let s = Int(offs[i])
            let e = Int(offs[i + 1])
            if e > s, let data {
                out.append(transform(UnsafeBufferPointer(start: data.advanced(by: s), count: e - s)))
            } else {
                out.append(emptyValue())
            }
        }
        return out
    }

    @inline(__always) static func isSuccess(_ res: [String: Any]?) -> Bool {
        (res?["status"] as? String) == "success"
    }

    static func committedRefreshFailed(_ res: [String: Any]?) -> Bool {
        (res?["committed"] as? Bool) == true && (res?["refreshFailed"] as? Bool) == true
    }

    static func didCommit(_ res: [String: Any]?) -> Bool {
        isSuccess(res) || committedRefreshFailed(res)
    }

    @inline(__always) static func unwrapData(_ dict: [String: Any]) -> [String: Any] {
        (dict["data"] as? [String: Any]) ?? dict
    }

    static func str(_ d: [String: Any], _ keys: String...) -> String? {
        for k in keys {
            if let s = d[k] as? String { return s }
        }
        return nil
    }

    static func nonEmptyStr(_ d: [String: Any], _ keys: String...) -> String? {
        for k in keys {
            if let s = d[k] as? String, !s.isEmpty { return s }
        }
        return nil
    }

    static func trimmedStr(_ d: [String: Any], _ keys: String...) -> String? {
        for k in keys {
            if let s = d[k] as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return nil
    }

    static func bool(_ d: [String: Any], _ keys: String...) -> Bool? {
        for k in keys {
            if let b = d[k] as? Bool { return b }
        }
        return nil
    }

    static func looseBool(_ d: [String: Any], _ keys: String...) -> Bool? {
        for k in keys {
            if let b = d[k] as? Bool { return b }
            if let n = d[k] as? NSNumber { return n.intValue != 0 }
        }
        return nil
    }

    static func looseInt(_ d: [String: Any], _ keys: String...) -> Int? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.intValue }
            if let s = d[k] as? String, let v = Int(s) { return v }
        }
        return nil
    }

    static func looseDouble(_ d: [String: Any], _ keys: String...) -> Double? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.doubleValue }
            if let s = d[k] as? String, let v = Double(s) { return v }
        }
        return nil
    }

    static func num(_ d: [String: Any], _ keys: String...) -> NSNumber? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n }
        }
        return nil
    }

    static func int(_ d: [String: Any], _ keys: String...) -> Int? {
        for k in keys {
            if let i = d[k] as? Int { return i }
            if let n = d[k] as? NSNumber { return n.intValue }
        }
        return nil
    }

    static func int64(_ d: [String: Any], _ keys: String...) -> Int64? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.int64Value }
        }
        return nil
    }

    static func uint64(_ d: [String: Any], _ keys: String...) -> UInt64? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.uint64Value }
        }
        return nil
    }

    static func uint32(_ d: [String: Any], _ keys: String...) -> UInt32? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.uint32Value }
        }
        return nil
    }

    static func uint8(_ d: [String: Any], _ keys: String...) -> UInt8? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.uint8Value }
        }
        return nil
    }

    static func float(_ d: [String: Any], _ keys: String...) -> Float? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.floatValue }
        }
        return nil
    }

    static func double(_ d: [String: Any], _ keys: String...) -> Double? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.doubleValue }
        }
        return nil
    }

    static func strArray(_ d: [String: Any], _ keys: String...) -> [String]? {
        for k in keys {
            if let arr = d[k] as? [String] { return arr }
            if let arr = d[k] as? [Any] { return arr.compactMap { $0 as? String } }
        }
        return nil
    }

    static func dictArray(_ d: [String: Any], _ keys: String...) -> [[String: Any]]? {
        for k in keys {
            if let arr = d[k] as? [[String: Any]] { return arr }
        }
        return nil
    }

    static func dict(_ d: [String: Any], _ keys: String...) -> [String: Any]? {
        for k in keys {
            if let sub = d[k] as? [String: Any] { return sub }
        }
        return nil
    }

    static func numArray(_ d: [String: Any], _ keys: String...) -> [NSNumber]? {
        for k in keys {
            if let arr = d[k] as? [NSNumber] { return arr }
        }
        return nil
    }
}

import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Remote Taxonomy & Schema Presets

enum RemoteTaxonomyPreset: String, CaseIterable, Identifiable, Sendable {
    case jewelryTaxonomy = "preset_jewelry_taxonomy_v1"
    case portraitStyle = "preset_portrait_style_v1"
    case mediaRating = "preset_media_rating_v1"

    var id: String { rawValue }

    var jobType: String {
        switch self {
        case .jewelryTaxonomy:
            return "taxonomy_classify"
        case .portraitStyle, .mediaRating:
            return "vlm_schema_tag"
        }
    }

    var title: String {
        switch self {
        case .jewelryTaxonomy:
            return TroveL10n.t("remote.workbench.preset.jewelry", fallback: "商用珠宝受控词表（19 类）")
        case .portraitStyle:
            return TroveL10n.t("remote.workbench.preset.portrait", fallback: "人物穿搭与视觉属性")
        case .mediaRating:
            return TroveL10n.t("remote.workbench.preset.media", fallback: "剧情向影音多维评分")
        }
    }

    var subtitle: String {
        switch self {
        case .jewelryTaxonomy:
            return TroveL10n.t(
                "remote.workbench.preset.jewelry.desc",
                fallback: "闭集受控枚举 + vLLM guided_json 约束，严防自由发散，低置信度自动标为待复核"
            )
        case .portraitStyle:
            return TroveL10n.t(
                "remote.workbench.preset.portrait.desc",
                fallback: "提取服装风格、主色调、景别构图与佩戴首饰，批量生成结构化属性标签"
            )
        case .mediaRating:
            return TroveL10n.t(
                "remote.workbench.preset.media.desc",
                fallback: "多帧视觉理解并输出剧情张力、画面质感、节奏与题材标签，适合视频/长片分拣"
            )
        }
    }

    var defaultCategories: [String] {
        switch self {
        case .jewelryTaxonomy:
            return [
                "Anel/Inox", "Anel/Luxo", "Anel/Prata",
                "Brinco/Normal", "Brinco/Inox", "Brinco/Luxo", "Brinco/Prata",
                "Colar/18K", "Colar/Banhado", "Colar/Inox", "Colar/Luxo", "Colar/Prata",
                "Pulseira/Banhado", "Pulseira/Inox", "Pulseira/Luxo", "Pulseira/Prata",
                "Ouro", "Relogio", "Bolsa",
            ]
        case .portraitStyle, .mediaRating:
            return []
        }
    }

    var schemaFieldsPayload: [[String: Any]] {
        switch self {
        case .jewelryTaxonomy:
            return []
        case .portraitStyle:
            return [
                [
                    "key": "outfit_style",
                    "type": "multi_select",
                    "description": "服装与造型风格（1-3 个简短中文或英文词）",
                    "options": ["礼服", "职场通勤", "街头休闲", "度假风", "复古优雅", "极简高级", "运动风"],
                ],
                [
                    "key": "color_palette",
                    "type": "single_select",
                    "description": "画面主色调",
                    "options": ["暖金", "黑白极简", "大地色", "低饱和冷调", "高饱和撞色", "柔粉裸色"],
                ],
                [
                    "key": "camera_framing",
                    "type": "single_select",
                    "description": "人像/商品景别",
                    "options": ["特写", "半身", "全身", "平拍静物", "细节微距"],
                ],
                [
                    "key": "jewelry_worn",
                    "type": "multi_select",
                    "description": "画面中显著佩戴或展示的首饰品类",
                    "options": ["戒指", "耳饰", "项链", "手链", "腕表", "包袋", "无"],
                ],
            ]
        case .mediaRating:
            return [
                ["key": "genre", "type": "single_select", "description": "题材类型", "options": ["剧情", "悬疑", "动作", "科幻", "纪录", "时尚短片", "产品展示"]],
                ["key": "visual_craft", "type": "number", "description": "画面质感评分 1-10"],
                ["key": "pacing", "type": "number", "description": "节奏与观感评分 1-10"],
                ["key": "highlight_tags", "type": "multi_select", "description": "2-4 个核心内容标签"],
            ]
        }
    }
}

// MARK: - Models

struct RemoteClassificationTarget: Identifiable, Sendable {
    let id: String
    let itemIdx: UInt32
    let name: String
    let ext: String
    let originalPath: String
    let thumbPath: String?
    let existingTags: [String]
}

struct RemoteClassificationItemResult: Identifiable, Sendable {
    let id: String
    let target: RemoteClassificationTarget
    let ok: Bool
    let predictedCategory: String?
    let extractedTags: [String]
    let structuredSummary: String
    let confidence: Double
    let needsReview: Bool
    let errorMessage: String?
    let providerUsed: String?
    var appliedToLibrary: Bool = false
    var correctedCategory: String? = nil

    var effectiveCategory: String? {
        if let corr = correctedCategory, !corr.isEmpty {
            return corr
        }
        return predictedCategory
    }
}

enum RemoteTaxonomyError: LocalizedError {
    case workerDisabled
    case invalidEndpoint(String)
    case httpStatus(Int, String)
    case malformedResponse(String)
    case jobTimedOut(String)

    var errorDescription: String? {
        switch self {
        case .workerDisabled:
            return TroveL10n.t(
                "remote.workbench.err.disabled",
                fallback: "尚未启用外置独显算力机。请先在「设置 → 智能中心」填写 Colab L4 或局域网 Worker 地址并保存。"
            )
        case .invalidEndpoint(let raw):
            return "Worker 地址格式无效：\(raw)"
        case .httpStatus(let code, let detail):
            return "Worker 返回 HTTP \(code)：\(detail)"
        case .malformedResponse(let detail):
            return "Worker 返回数据解析失败：\(detail)"
        case .jobTimedOut(let jobId):
            return "等待远程推理任务 \(jobId) 超时，请检查 Colab L4 / Worker 是否仍在运行。"
        }
    }
}

// MARK: - Remote Taxonomy Dispatch Client

enum RemoteTaxonomyDispatchService {
    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "avi", "flv", "wmv", "ts", "mts", "m2ts",
    ]

    /// Compress local image (or extract up to 3 video keyframes) to <=768px JPEG base64 strings
    /// so thin macOS clients never upload raw multi-MB originals to Colab L4 / LAN Worker.
    static func encodeVisualKeyframes(
        path: String,
        thumbPath: String?,
        ext: String,
        maxSide: Int = 768,
        quality: CGFloat = 0.82
    ) async -> [String] {
        let lowerExt = ext.lowercased()
        if videoExtensions.contains(lowerExt) {
            let frames = await extractVideoKeyframesBase64(path: path, maxSide: maxSide, quality: quality)
            if !frames.isEmpty {
                return frames
            }
        }
        if let b64 = encodeImageFileBase64(path: path, maxSide: maxSide, quality: quality) {
            return [b64]
        }
        if let thumb = thumbPath, !thumb.isEmpty,
           let b64 = encodeImageFileBase64(path: thumb, maxSide: maxSide, quality: quality) {
            return [b64]
        }
        return []
    }

    private static func encodeImageFileBase64(path: String, maxSide: Int, quality: CGFloat) -> String? {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil)
        else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
        ]
        guard let cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(src, 0, nil)
        else {
            return nil
        }
        return encodeCGImageToJPEGBase64(cgImg, quality: quality)
    }

    private static func extractVideoKeyframesBase64(
        path: String,
        maxSide: Int,
        quality: CGFloat
    ) async -> [String] {
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let durationSec: Double
        do {
            let dur = try await asset.load(.duration)
            durationSec = CMTimeGetSeconds(dur)
        } catch {
            return []
        }
        guard durationSec.isFinite && durationSec > 0 else { return [] }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxSide, height: maxSide)
        let tol = CMTime(seconds: min(0.5, max(0.08, durationSec * 0.04)), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tol
        generator.requestedTimeToleranceAfter = tol

        let fractions: [Double] = durationSec < 2.5 ? [0.25] : [0.15, 0.50, 0.85]
        var encoded: [String] = []
        for frac in fractions {
            let t = CMTime(seconds: max(0.05, durationSec * frac), preferredTimescale: 600)
            if let img = try? await generator.image(at: t).image,
               let b64 = encodeCGImageToJPEGBase64(img, quality: quality) {
                encoded.append(b64)
            }
        }
        return encoded
    }

    private static func encodeCGImageToJPEGBase64(_ cgImage: CGImage, quality: CGFloat) -> String? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (data as Data).base64EncodedString()
    }

    static func resolveEndpoint(settings: RemoteWorkerSettings) throws -> (baseURL: String, token: String) {
        guard settings.mode != .disabled else {
            throw RemoteTaxonomyError.workerDisabled
        }
        let rawURL = settings.mode == .cloudApi ? settings.cloudAPIURL : settings.lanWorkerURL
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty,
              let parsed = URL(string: trimmed),
              parsed.scheme == "http" || parsed.scheme == "https"
        else {
            throw RemoteTaxonomyError.invalidEndpoint(rawURL)
        }
        let token = (settings.mode == .cloudApi ? settings.cloudAPIToken : settings.lanWorkerToken)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed, token)
    }

    /// Submit targets in responsive mini-batches to `/v1/jobs` and poll until completion.
    static func runBatchClassification(
        settings: RemoteWorkerSettings,
        libraryId: String,
        preset: RemoteTaxonomyPreset,
        categories: [String],
        targets: [RemoteClassificationTarget],
        batchSize: Int = 8,
        onProgress: @escaping @Sendable (String, Double) -> Void
    ) async throws -> [RemoteClassificationItemResult] {
        let (baseURL, token) = try resolveEndpoint(settings: settings)
        guard !targets.isEmpty else { return [] }

        let total = targets.count
        var allResults: [RemoteClassificationItemResult] = []
        allResults.reserveCapacity(total)

        let cleanCategories = categories
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let fallbackPolicy = settings.cloudFallbackEnabled ? "cloud_fallback" : "local_only"

        var processed = 0
        for batchStart in stride(from: 0, to: total, by: max(1, batchSize)) {
            try Task.checkCancellation()
            let batchEnd = min(total, batchStart + max(1, batchSize))
            let batchTargets = Array(targets[batchStart..<batchEnd])
            var targetById: [String: RemoteClassificationTarget] = [:]
            var itemsPayload: [[String: Any]] = []

            for (offset, target) in batchTargets.enumerated() {
                try Task.checkCancellation()
                targetById[target.id] = target
                let currentIdx = batchStart + offset + 1
                let encodeFrac = Double(processed) / Double(total) + (Double(offset) / Double(total)) * 0.35
                onProgress(
                    TroveL10n.f(
                        "remote.workbench.progress.compress",
                        fallback: "正在压缩第 %d/%d 项视觉缩略图 (≤768px)…",
                        currentIdx,
                        total
                    ),
                    min(0.95, encodeFrac)
                )
                let keyframes = await encodeVisualKeyframes(
                    path: target.originalPath,
                    thumbPath: target.thumbPath,
                    ext: target.ext
                )
                let srcRef: [String: Any] = [
                    "kind": "keyframe_base64",
                    "uri": "\(target.name).\(target.ext)",
                    "keyframes": keyframes,
                ]
                itemsPayload.append([
                    "assetId": target.id,
                    "sourceRef": srcRef,
                ])
            }

            var schemaPayload: [String: Any] = [
                "schemaId": preset.rawValue,
                "name": preset.title,
            ]
            if preset.jobType == "taxonomy_classify" {
                schemaPayload["taxonomy"] = cleanCategories
            } else {
                schemaPayload["fields"] = preset.schemaFieldsPayload
            }

            let jobBody: [String: Any] = [
                "jobType": preset.jobType,
                "libraryId": libraryId,
                "fallbackPolicy": fallbackPolicy,
                "schema": schemaPayload,
                "items": itemsPayload,
            ]

            onProgress(
                TroveL10n.f(
                    "remote.workbench.progress.submit",
                    fallback: "已提交第 %d–%d / %d 项至外置算力机，等待推理…",
                    batchStart + 1,
                    batchEnd,
                    total
                ),
                min(0.95, (Double(processed) + Double(batchTargets.count) * 0.45) / Double(total))
            )

            let created = try await postJSON(
                urlString: "\(baseURL)/v1/jobs",
                token: token,
                body: jobBody,
                timeoutSec: max(30, Double(settings.timeoutMs) / 1000.0)
            )
            guard let jobId = created["jobId"] as? String, !jobId.isEmpty else {
                throw RemoteTaxonomyError.malformedResponse("响应缺少 jobId")
            }

            let finalJob = try await pollJobUntilDone(
                baseURL: baseURL,
                token: token,
                jobId: jobId,
                maxWaitSec: max(180, Double(batchTargets.count) * 25.0)
            )
            let provider = finalJob["providerUsed"] as? String
            let rawResults = finalJob["results"] as? [[String: Any]] ?? []

            var seenIds = Set<String>()
            for row in rawResults {
                let assetId = (row["assetId"] as? String) ?? ""
                guard let target = targetById[assetId] else { continue }
                seenIds.insert(assetId)
                let parsed = parseResultRow(row, target: target, preset: preset, providerUsed: provider)
                allResults.append(parsed)
            }
            for target in batchTargets where !seenIds.contains(target.id) {
                allResults.append(
                    RemoteClassificationItemResult(
                        id: target.id,
                        target: target,
                        ok: false,
                        predictedCategory: nil,
                        extractedTags: [],
                        structuredSummary: "",
                        confidence: 0,
                        needsReview: true,
                        errorMessage: "Worker 未返回该素材结果",
                        providerUsed: provider
                    )
                )
            }

            processed = batchEnd
            onProgress(
                TroveL10n.f(
                    "remote.workbench.progress.batch_done",
                    fallback: "已完成 %d/%d 项远程推理",
                    processed,
                    total
                ),
                Double(processed) / Double(total)
            )
        }

        return allResults
    }

    /// Submit a human correction or verified reference anchor to `/v1/feedback/correct`.
    static func sendFeedbackCorrection(
        settings: RemoteWorkerSettings,
        libraryId: String,
        schemaId: String,
        assetId: String,
        assetHint: String,
        originalCategory: String?,
        correctedCategory: String
    ) async throws {
        let (baseURL, token) = try resolveEndpoint(settings: settings)
        var body: [String: Any] = [
            "libraryId": libraryId,
            "schemaId": schemaId,
            "assetId": assetId,
            "assetHint": assetHint,
            "correctedValues": ["category": correctedCategory],
        ]
        if let orig = originalCategory, !orig.isEmpty {
            body["originalValues"] = ["category": orig]
        }
        _ = try await postJSON(
            urlString: "\(baseURL)/v1/feedback/correct",
            token: token,
            body: body,
            timeoutSec: 20
        )
    }

    /// Match a taxonomy category like "Colar/18K" or "Ouro" against the library's existing folderTree
    /// by suffix path (case-insensitive), avoiding duplicate folder creation.
    static func matchFolderId(forCategory category: String, in tree: [FolderTreeNode]) -> String? {
        let segments = category
            .split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !segments.isEmpty else { return nil }

        var exactPathMatch: String? = nil
        var leafFallbackMatch: String? = nil

        func walk(_ nodes: [FolderTreeNode], ancestors: [String]) {
            for node in nodes {
                let current = ancestors + [node.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
                if current.count >= segments.count && Array(current.suffix(segments.count)) == segments {
                    exactPathMatch = node.id
                    return
                }
                if segments.count == 1 && node.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == segments[0] {
                    if leafFallbackMatch == nil {
                        leafFallbackMatch = node.id
                    }
                }
                if !node.children.isEmpty {
                    walk(node.children, ancestors: current)
                    if exactPathMatch != nil { return }
                }
            }
        }
        walk(tree, ancestors: [])
        return exactPathMatch ?? leafFallbackMatch
    }

    // MARK: - Private HTTP & Parsing Helpers

    private static func pollJobUntilDone(
        baseURL: String,
        token: String,
        jobId: String,
        maxWaitSec: Double
    ) async throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(maxWaitSec)
        while Date() < deadline {
            try Task.checkCancellation()
            let job = try await getJSON(
                urlString: "\(baseURL)/v1/jobs/\(jobId)",
                token: token,
                timeoutSec: 20
            )
            let status = (job["status"] as? String) ?? ""
            if status == "completed" || status == "partial_failed" || status == "failed" {
                return job
            }
            try await Task.sleep(nanoseconds: 600_000_000)
        }
        throw RemoteTaxonomyError.jobTimedOut(jobId)
    }

    private static func parseResultRow(
        _ row: [String: Any],
        target: RemoteClassificationTarget,
        preset: RemoteTaxonomyPreset,
        providerUsed: String?
    ) -> RemoteClassificationItemResult {
        let ok = (row["ok"] as? Bool) ?? false
        let confidence = (row["confidence"] as? Double) ?? 0.0
        let needsReview = (row["needsReview"] as? Bool) ?? (confidence < 0.80)
        let err = row["error"] as? String
        let meta = row["structuredMeta"] as? [String: Any] ?? [:]

        if preset.jobType == "taxonomy_classify" {
            let cat = (meta["category"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = (meta["reason"] as? String) ?? ""
            let tags = (cat != nil && !(cat ?? "").isEmpty) ? [cat!] : []
            return RemoteClassificationItemResult(
                id: target.id,
                target: target,
                ok: ok,
                predictedCategory: (cat?.isEmpty == false) ? cat : nil,
                extractedTags: tags,
                structuredSummary: reason,
                confidence: confidence,
                needsReview: needsReview,
                errorMessage: err,
                providerUsed: providerUsed
            )
        } else {
            var tags: [String] = []
            var summaryParts: [String] = []
            for key in meta.keys.sorted() where key != "confidence" {
                let val = meta[key]
                if let str = val as? String, !str.isEmpty {
                    if str != "无" { tags.append(str) }
                    summaryParts.append("\(key): \(str)")
                } else if let arr = val as? [String] {
                    let clean = arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && $0 != "无" }
                    tags.append(contentsOf: clean)
                    if !clean.isEmpty {
                        summaryParts.append("\(key): \(clean.joined(separator: ", "))")
                    }
                } else if let num = val as? NSNumber {
                    summaryParts.append("\(key): \(num)")
                }
            }
            var seen = Set<String>()
            let dedupTags = tags.filter { seen.insert($0.lowercased()).inserted }
            return RemoteClassificationItemResult(
                id: target.id,
                target: target,
                ok: ok,
                predictedCategory: nil,
                extractedTags: dedupTags,
                structuredSummary: summaryParts.joined(separator: " · "),
                confidence: confidence,
                needsReview: needsReview,
                errorMessage: err,
                providerUsed: providerUsed
            )
        }
    }

    private static func postJSON(
        urlString: String,
        token: String,
        body: [String: Any],
        timeoutSec: Double
    ) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else {
            throw RemoteTaxonomyError.invalidEndpoint(urlString)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSec
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            let txt = String(data: data, encoding: .utf8) ?? ""
            throw RemoteTaxonomyError.httpStatus(code, String(txt.prefix(240)))
        }
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RemoteTaxonomyError.malformedResponse("返回非 JSON 对象")
        }
        return dict
    }

    private static func getJSON(
        urlString: String,
        token: String,
        timeoutSec: Double
    ) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else {
            throw RemoteTaxonomyError.invalidEndpoint(urlString)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = timeoutSec
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            let txt = String(data: data, encoding: .utf8) ?? ""
            throw RemoteTaxonomyError.httpStatus(code, String(txt.prefix(240)))
        }
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RemoteTaxonomyError.malformedResponse("返回非 JSON 对象")
        }
        return dict
    }
}

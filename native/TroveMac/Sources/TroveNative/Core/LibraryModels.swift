import Foundation

enum MediaKind: UInt8 {
    case image = 0
    case video = 1
    case audio = 2
    case doc = 3
    case font = 4
    case design = 5
    case raw = 6
    case other = 7
    case model3d = 8

    var label: String {
        switch self {
        case .image: return TroveL10n.t("model.media.image", fallback: "图片")
        case .video: return TroveL10n.t("model.media.video", fallback: "视频")
        case .audio: return TroveL10n.t("model.media.audio", fallback: "音频")
        case .doc: return TroveL10n.t("model.media.doc", fallback: "文档")
        case .font: return TroveL10n.t("model.media.font", fallback: "字体")
        case .design: return TroveL10n.t("model.media.design", fallback: "设计")
        case .raw: return "RAW"
        case .other: return TroveL10n.t("model.media.other", fallback: "其他")
        case .model3d: return "3D"
        }
    }

    var sfSymbol: String {
        switch self {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .doc: return "doc.text"
        case .font: return "textformat"
        case .design: return "paintbrush"
        case .raw: return "camera.aperture"
        case .other: return "doc"
        case .model3d: return "cube.transparent"
        }
    }
}

enum SidebarScope: Hashable, Codable {
    case all
    case inbox
    case unfiled
    case untagged
    case missing
    case cloudOnly
    case trash
    case triagePick
    case triageReject
    case stacks
    case people
    case moodboards
    case folder(String)
    case smartFolder(String)
    case tag(String)
    case person(String)
    case format(String)
    case ext(String)
    case domain(AssetDomain)

    /// Scopes that render a dedicated full-stage view (`PeopleView` / `MoodboardCanvasView`)
    /// rather than the Metal / List / Audio asset wall.
    var isNonWallScope: Bool {
        switch self {
        case .people, .moodboards:
            return true
        default:
            return false
        }
    }
}

struct FlatFolderItem: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let depth: Int
    let count: Int
    let own: Int
    let source: String
    let fsRelDir: String?

    init(
        id: String,
        name: String,
        depth: Int,
        count: Int,
        own: Int,
        source: String = "virtual",
        fsRelDir: String? = nil
    ) {
        self.id = id
        self.name = name
        self.depth = depth
        self.count = count
        self.own = own
        self.source = source.isEmpty ? "virtual" : source
        self.fsRelDir = fsRelDir.flatMap { $0.isEmpty ? nil : $0 }
    }

    var isPhysicalFS: Bool { source == "fs" }
    var isVirtual: Bool { source != "fs" }
}

struct FolderTreeNode: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let iconColor: String?
    let count: Int
    let own: Int
    let source: String
    let fsRelDir: String?
    let orderBy: String?
    let sortIncrease: Bool?
    let children: [FolderTreeNode]

    var isPhysicalFS: Bool { source == "fs" }
    var isVirtual: Bool { source != "fs" }

    init(
        id: String,
        name: String,
        iconColor: String? = nil,
        count: Int = 0,
        own: Int = 0,
        source: String = "virtual",
        fsRelDir: String? = nil,
        orderBy: String? = nil,
        sortIncrease: Bool? = nil,
        children: [FolderTreeNode] = []
    ) {
        self.id = id
        self.name = name
        self.iconColor = iconColor
        self.count = count
        self.own = own
        self.source = source
        self.fsRelDir = fsRelDir
        self.orderBy = orderBy
        self.sortIncrease = sortIncrease
        self.children = children
    }

    func withChildren(_ children: [FolderTreeNode]) -> FolderTreeNode {
        FolderTreeNode(
            id: id,
            name: name,
            iconColor: iconColor,
            count: count,
            own: own,
            source: source,
            fsRelDir: fsRelDir,
            orderBy: orderBy,
            sortIncrease: sortIncrease,
            children: children
        )
    }

    init?(dict: [String: Any]) {
        guard let id = FFIJSON.nonEmptyStr(dict, "id"),
              let name = FFIJSON.str(dict, "name") else { return nil }
        self.id = id
        self.name = name
        self.iconColor = FFIJSON.str(dict, "iconColor")
        self.count = FFIJSON.int(dict, "count") ?? 0
        self.own = FFIJSON.int(dict, "own") ?? 0
        let rawSource = FFIJSON.trimmedStr(dict, "source")?.lowercased()
        self.source = (rawSource == "fs") ? "fs" : "virtual"
        self.fsRelDir = FFIJSON.nonEmptyStr(dict, "fsRelDir", "fs_rel_dir")
        self.orderBy = FFIJSON.nonEmptyStr(dict, "orderBy", "order_by")
        self.sortIncrease = FFIJSON.bool(dict, "sortIncrease", "sort_increase")
        self.children = (FFIJSON.dictArray(dict, "children") ?? []).compactMap(FolderTreeNode.init(dict:))
    }
}

struct FolderPrivacyState: Equatable, Hashable, Sendable {
    var aiIndexingAllowed: Bool
    var mcpVisible: Bool
    var cloudAiAllowed: Bool

    init(
        aiIndexingAllowed: Bool = true,
        mcpVisible: Bool = true,
        cloudAiAllowed: Bool = false
    ) {
        self.aiIndexingAllowed = aiIndexingAllowed
        self.mcpVisible = mcpVisible
        self.cloudAiAllowed = cloudAiAllowed
    }

    static let defaultAllowed = FolderPrivacyState(
        aiIndexingAllowed: true,
        mcpVisible: true,
        cloudAiAllowed: false
    )

    var isRestricted: Bool {
        !aiIndexingAllowed || !mcpVisible
    }

    init(dict: [String: Any]) {
        self.aiIndexingAllowed = FFIJSON.looseBool(dict, "aiIndexingAllowed", "ai_indexing_allowed") ?? true
        self.mcpVisible = FFIJSON.looseBool(dict, "mcpVisible", "mcp_visible") ?? true
        self.cloudAiAllowed = FFIJSON.looseBool(dict, "cloudAiAllowed", "cloud_ai_allowed") ?? false
    }
}

struct ItemPrivacyFlags: OptionSet, Equatable, Hashable, Sendable {
    let rawValue: UInt8

    static let noAI = ItemPrivacyFlags(rawValue: 1 << 0)      // 1 = NO_AI_INDEX
    static let noMCP = ItemPrivacyFlags(rawValue: 1 << 1)     // 2 = NO_MCP
    static let noCloudAI = ItemPrivacyFlags(rawValue: 1 << 2) // 4 = NO_CLOUD_AI

    var noAI: Bool { contains(.noAI) }
    var noMCP: Bool { contains(.noMCP) }
    var noCloudAI: Bool { contains(.noCloudAI) }
    var aiIndexingAllowed: Bool { !contains(.noAI) }
    var mcpVisible: Bool { !contains(.noMCP) }
    var cloudAiAllowed: Bool { !contains(.noCloudAI) }
    var isProtected: Bool { contains(.noAI) || contains(.noMCP) }

    static func parse(from any: Any?) -> ItemPrivacyFlags {
        guard let any else { return [] }
        if let u = any as? UInt8 { return ItemPrivacyFlags(rawValue: u) }
        if let i = any as? Int { return ItemPrivacyFlags(rawValue: UInt8(truncatingIfNeeded: max(0, i))) }
        if let n = any as? NSNumber { return ItemPrivacyFlags(rawValue: UInt8(truncatingIfNeeded: max(0, n.intValue))) }
        if let dict = any as? [String: Any] {
            var flags: ItemPrivacyFlags = []
            if let mask = FFIJSON.int(dict, "bits", "mask", "raw") {
                flags.formUnion(ItemPrivacyFlags(rawValue: UInt8(truncatingIfNeeded: max(0, mask))))
            }
            if FFIJSON.looseBool(dict, "noAI", "no_ai", "noAiIndex", "no_ai_index") == true
                || FFIJSON.looseBool(dict, "aiIndexingAllowed", "ai_indexing_allowed") == false
            {
                flags.insert(.noAI)
            }
            if FFIJSON.looseBool(dict, "noMCP", "no_mcp") == true
                || FFIJSON.looseBool(dict, "mcpVisible", "mcp_visible") == false
            {
                flags.insert(.noMCP)
            }
            if FFIJSON.looseBool(dict, "noCloudAI", "no_cloud_ai") == true
                || FFIJSON.looseBool(dict, "cloudAiAllowed", "cloud_ai_allowed") == false
            {
                flags.insert(.noCloudAI)
            }
            return flags
        }
        return []
    }
}

struct ItemExifInfo: Equatable, Hashable, Sendable {
    let camera: String?
    let lens: String?
    let iso: Double?
    let aperture: Double?
    let focalLength: Double?
    let shutterSec: Double?
    let takenAtMs: Int64?
    let orientation: Int?
    let colorSpace: String?
    let gpsLat: Double?
    let gpsLon: Double?

    var isEmpty: Bool {
        camera == nil && lens == nil && iso == nil && aperture == nil
            && focalLength == nil && shutterSec == nil && colorSpace == nil
            && takenAtMs == nil && gpsLat == nil && gpsLon == nil
    }

    var formattedShutter: String? {
        guard let s = shutterSec, s > 0 else { return nil }
        if s >= 1.0 {
            if abs(s.rounded() - s) < 0.05 {
                return "\(Int(s.rounded()))s"
            }
            return String(format: "%.1fs", s)
        }
        let denom = Int((1.0 / s).rounded())
        guard denom > 0 else { return String(format: "%.4fs", s) }
        return "1/\(denom)s"
    }

    var formattedAperture: String? {
        guard let a = aperture, a > 0 else { return nil }
        if abs(a.rounded() - a) < 0.05 {
            return String(format: "f/%.0f", a)
        }
        return String(format: "f/%.1f", a)
    }

    var formattedFocalLength: String? {
        guard let f = focalLength, f > 0 else { return nil }
        if abs(f.rounded() - f) < 0.05 {
            return "\(Int(f.rounded()))mm"
        }
        return String(format: "%.1fmm", f)
    }

    var formattedISO: String? {
        guard let i = iso, i > 0 else { return nil }
        return "ISO \(Int(i.rounded()))"
    }

    init?(dict: [String: Any]) {
        self.camera = FFIJSON.trimmedStr(dict, "camera", "cameraModel", "camera_model")
        self.lens = FFIJSON.trimmedStr(dict, "lens", "lensModel", "lens_model")
        self.iso = FFIJSON.looseDouble(dict, "iso")
        self.aperture = FFIJSON.looseDouble(dict, "aperture", "fNumber", "f_number")
        self.focalLength = FFIJSON.looseDouble(dict, "focalLength", "focal_length")
        self.shutterSec = FFIJSON.looseDouble(dict, "shutterSec", "shutter_sec", "shutter", "exposureTime", "exposure_time")
        self.takenAtMs = FFIJSON.int64(dict, "takenAtMs", "taken_at_ms")
        self.orientation = FFIJSON.int(dict, "orientation")
        self.colorSpace = FFIJSON.trimmedStr(dict, "colorSpace", "color_space")
        self.gpsLat = FFIJSON.looseDouble(dict, "gpsLat", "gps_lat")
        self.gpsLon = FFIJSON.looseDouble(dict, "gpsLon", "gps_lon")
        if self.isEmpty { return nil }
    }
}

struct ItemAIMetaInfo: Equatable, Hashable, Sendable {
    let generator: String?
    let modelName: String?
    let modelHash: String?
    let prompt: String
    let negativePrompt: String
    let sampler: String?
    let scheduler: String?
    let seed: String?
    let steps: Int?
    let cfgScale: Double?
    let loras: [String]
    let workflowJson: String?
    let rawParamsText: String?

    var isEmpty: Bool {
        generator == nil && modelName == nil && modelHash == nil
            && prompt.isEmpty && negativePrompt.isEmpty
            && sampler == nil && scheduler == nil && seed == nil && steps == nil && cfgScale == nil
            && loras.isEmpty && workflowJson == nil && rawParamsText == nil
    }

    init?(dict: [String: Any]) {
        func strOrNum(_ keys: String...) -> String? {
            for k in keys {
                if let s = dict[k] as? String {
                    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { return t }
                }
                if let n = dict[k] as? NSNumber { return n.stringValue }
            }
            return nil
        }
        func cleanStrArray(_ keys: [String]) -> [String] {
            for k in keys {
                if let arr = FFIJSON.strArray(dict, k) {
                    let clean = arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    if !clean.isEmpty { return clean }
                }
                if let rawStr = dict[k] as? String,
                   let data = rawStr.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data) as? [String]
                {
                    let clean = parsed.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    if !clean.isEmpty { return clean }
                }
            }
            return []
        }

        self.generator = strOrNum("generator", "tool", "source")
        self.modelName = strOrNum("modelName", "model_name", "model", "checkpoint")
        self.modelHash = strOrNum("modelHash", "model_hash")
        self.prompt = strOrNum("prompt", "positivePrompt", "positive_prompt") ?? ""
        self.negativePrompt = strOrNum("negativePrompt", "negative_prompt", "negative") ?? ""
        self.sampler = strOrNum("sampler")
        self.scheduler = strOrNum("scheduler")
        self.seed = strOrNum("seed")
        self.steps = FFIJSON.looseInt(dict, "steps")
        self.cfgScale = FFIJSON.looseDouble(dict, "cfgScale", "cfg_scale", "cfg")
        self.loras = cleanStrArray(["loras", "lora", "loraNames", "lora_names"])
        self.workflowJson = strOrNum("workflowJson", "workflow_json")
        self.rawParamsText = strOrNum("rawParamsText", "raw_params_text")
        if self.isEmpty { return nil }
    }
}

struct SidebarTag: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let count: Int
}

typealias TagCount = SidebarTag

struct SidebarExt: Identifiable, Hashable {
    var id: String { ext }
    let ext: String
    let count: Int
}

struct ItemBrief: Decodable {
    let id: String
    let name: String
    let ext: String
    let width: Double?
    let height: Double?
    let size: Int64?
    let tags: [String]
    let folders: [String]
    let btime: Int64?
    let mtime: Int64?
    let star: Int?
    let isDeleted: Bool?
    let url: String?
    let annotation: String?
    let hasThumb: Bool?
    let duration: Double?
    let missing: Bool?
    let path: String?
    let dir: String?
    let privacyFlags: UInt8?
    let domain: String?
    let representation: String?
    let compoundKind: String?
    let memberCount: Int?
    let traitsBits: UInt64?

    private struct PrivacyFlagsObject: Decodable {
        let noAI: Bool?
        let noMCP: Bool?
        let noCloudAI: Bool?
        let bits: UInt8?
    }

    enum CodingKeys: String, CodingKey {
        case id, name, ext, width, height, size, tags, folders, btime, mtime
        case star, isDeleted, url, annotation, hasThumb, duration, missing, path, dir
        case privacyFlags, domain, representation, compoundKind, memberCount, traitsBits
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.ext = try c.decode(String.self, forKey: .ext)
        self.width = try c.decodeIfPresent(Double.self, forKey: .width)
        self.height = try c.decodeIfPresent(Double.self, forKey: .height)
        self.size = try c.decodeIfPresent(Int64.self, forKey: .size)
        self.tags = (try? c.decodeIfPresent([String].self, forKey: .tags)) ?? []
        self.folders = (try? c.decodeIfPresent([String].self, forKey: .folders)) ?? []
        self.btime = try c.decodeIfPresent(Int64.self, forKey: .btime)
        self.mtime = try c.decodeIfPresent(Int64.self, forKey: .mtime)
        self.star = try c.decodeIfPresent(Int.self, forKey: .star)
        self.isDeleted = try c.decodeIfPresent(Bool.self, forKey: .isDeleted)
        self.url = try c.decodeIfPresent(String.self, forKey: .url)
        self.annotation = try c.decodeIfPresent(String.self, forKey: .annotation)
        self.hasThumb = try c.decodeIfPresent(Bool.self, forKey: .hasThumb)
        self.duration = try c.decodeIfPresent(Double.self, forKey: .duration)
        self.missing = try c.decodeIfPresent(Bool.self, forKey: .missing)
        self.path = try c.decodeIfPresent(String.self, forKey: .path)
        self.dir = try c.decodeIfPresent(String.self, forKey: .dir)
        self.domain = try? c.decodeIfPresent(String.self, forKey: .domain)
        self.representation = try? c.decodeIfPresent(String.self, forKey: .representation)
        self.compoundKind = try? c.decodeIfPresent(String.self, forKey: .compoundKind)
        self.memberCount = try? c.decodeIfPresent(Int.self, forKey: .memberCount)
        self.traitsBits = try? c.decodeIfPresent(UInt64.self, forKey: .traitsBits)
        if let rawNum = try? c.decodeIfPresent(UInt8.self, forKey: .privacyFlags) {
            self.privacyFlags = rawNum
        } else if let obj = try? c.decodeIfPresent(PrivacyFlagsObject.self, forKey: .privacyFlags) {
            var bits: UInt8 = obj.bits ?? 0
            if obj.noAI == true { bits |= ItemPrivacyFlags.noAI.rawValue }
            if obj.noMCP == true { bits |= ItemPrivacyFlags.noMCP.rawValue }
            if obj.noCloudAI == true { bits |= ItemPrivacyFlags.noCloudAI.rawValue }
            self.privacyFlags = bits
        } else {
            self.privacyFlags = nil
        }
    }

    var parsedPrivacyFlags: ItemPrivacyFlags {
        ItemPrivacyFlags(rawValue: privacyFlags ?? 0)
    }

    var resolvedDomain: AssetDomain {
        if let domain, let parsed = AssetDomain(wireKey: domain), parsed != .unknown {
            return parsed
        }
        return AssetTaxonomy.domain(forExt: ext)
    }

    var resolvedRepresentation: AssetRepresentation {
        representation.flatMap(AssetRepresentation.init(wireKey:)) ?? .atomic
    }

    var resolvedCompoundKind: CompoundKind {
        compoundKind.flatMap(CompoundKind.init(wireKey:)) ?? .none
    }

    var resolvedTraits: AssetTraits {
        AssetTraits(rawValue: traitsBits ?? 0)
    }
}

struct LibraryHistoryState: Equatable, Sendable {
    let cursor: Int64
    let canUndo: Bool
    let canRedo: Bool
    let undoLabel: String
    let redoLabel: String
}

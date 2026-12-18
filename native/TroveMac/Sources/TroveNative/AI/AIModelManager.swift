import Combine
import CoreML
import Foundation

enum AIModelDomain: String, Codable, Sendable {
    case semantic
    case face
}

/// Extended capability taxonomy (keeps `AIModelDomain` binary-compatible with existing `AppState` callbacks).
/// `.textEmbed`, `.speech`, `.audio`, and `.runtime` reserve Phase 2–4 multimodal models and
/// on-demand sandboxed runtimes (Lottie / Rive WASM in `STATE_DIR/runtimes/`, keeping 0 third-party
/// scripts inside `Trove.app`).
enum AIModelCapability: String, Codable, Sendable {
    case semantic
    case face
    case vlm
    case textEmbed
    case speech
    case audio
    case runtime
}

enum AIModelMirror: String, CaseIterable, Identifiable, Codable {
    case auto
    case hfMirror
    case huggingFace
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto:
            return TroveL10n.t("aimodel.s2.mirror.auto", fallback: "自动选路（HF-Mirror 优先 + HuggingFace 兜底）")
        case .hfMirror:
            return TroveL10n.t("aimodel.s2.mirror.hf_mirror", fallback: "仅国内镜像 (hf-mirror.com)")
        case .huggingFace:
            return TroveL10n.t("aimodel.s2.mirror.huggingface", fallback: "仅官方源 (huggingface.co)")
        case .custom:
            return TroveL10n.t("aimodel.s2.mirror.custom", fallback: "自定义镜像基址")
        }
    }

    var conciseLabel: String {
        switch self {
        case .auto:
            return TroveL10n.t("aimodel.s2.mirror.concise.auto", fallback: "自动选择（镜像优先 + 官方兜底）")
        case .hfMirror:
            return TroveL10n.t("aimodel.s2.mirror.hf_mirror", fallback: "仅国内镜像 (hf-mirror.com)")
        case .huggingFace:
            return TroveL10n.t("aimodel.s2.mirror.huggingface", fallback: "仅官方源 (huggingface.co)")
        case .custom:
            return TroveL10n.t("aimodel.s2.mirror.concise.custom", fallback: "自定义地址")
        }
    }
}

enum AIModelColorOrder: String, Codable, Sendable {
    case rgb
    case bgr
}

enum AIModelInputNorm: String, Codable, Sendable {
    case uint8ZeroTo255
    case minusOneToOne
}

enum AIModelExtractKind: String, Codable, Sendable {
    case directFiles
    case tarGz
    case zip
}

struct AIModelRemoteFile: Sendable {
    let remotePath: String
    let localRelPath: String
    let minBytes: Int64
    let sha256: String?

    init(remotePath: String, localRelPath: String, minBytes: Int64, sha256: String? = nil) {
        self.remotePath = remotePath
        self.localRelPath = localRelPath
        self.minBytes = minBytes
        self.sha256 = sha256
    }
}

struct AIModelPackSpec: Identifiable, Sendable {
    let id: String
    let domain: AIModelDomain
    let capability: AIModelCapability
    let name: String
    private let rawSubtitle: String
    let license: String
    let commercialOK: Bool
    let dim: Int
    let approxSizeMB: Int
    private let rawMetricsSummary: String
    let repoId: String
    let revision: String
    let extractKind: AIModelExtractKind
    let files: [AIModelRemoteFile]
    let compiledTargets: [String: String] // key -> raw relative .mlmodel / .mlpackage path
    let colorOrder: AIModelColorOrder
    let inputNorm: AIModelInputNorm
    let isLocalPrivacyOnly: Bool
    let isExperimentalHidden: Bool
    let minMacOSMajor: Int
    let requiresAppleSilicon: Bool
    let prefersAppleSiliconANE: Bool

    init(
        id: String,
        domain: AIModelDomain,
        capability: AIModelCapability? = nil,
        name: String,
        subtitle: String,
        license: String,
        commercialOK: Bool,
        dim: Int,
        approxSizeMB: Int,
        metricsSummary: String,
        repoId: String,
        revision: String = "main",
        extractKind: AIModelExtractKind,
        files: [AIModelRemoteFile],
        compiledTargets: [String: String],
        colorOrder: AIModelColorOrder,
        inputNorm: AIModelInputNorm,
        isLocalPrivacyOnly: Bool = true,
        isExperimentalHidden: Bool = false,
        minMacOSMajor: Int = 13,
        requiresAppleSilicon: Bool = false,
        prefersAppleSiliconANE: Bool = false
    ) {
        self.id = id
        self.domain = domain
        self.capability = capability ?? (domain == .face ? .face : .semantic)
        self.name = name
        self.rawSubtitle = subtitle
        self.license = license
        self.commercialOK = commercialOK
        self.dim = dim
        self.approxSizeMB = approxSizeMB
        self.rawMetricsSummary = metricsSummary
        self.repoId = repoId
        self.revision = revision
        self.extractKind = extractKind
        self.files = files
        self.compiledTargets = compiledTargets
        self.colorOrder = colorOrder
        self.inputNorm = inputNorm
        self.isLocalPrivacyOnly = isLocalPrivacyOnly
        self.isExperimentalHidden = isExperimentalHidden
        self.minMacOSMajor = minMacOSMajor
        self.requiresAppleSilicon = requiresAppleSilicon
        self.prefersAppleSiliconANE = prefersAppleSiliconANE
    }

    /// True when the current Mac architecture and macOS major version can compile and run this pack.
    var isSupportedOnCurrentHost: Bool {
        let osMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        guard osMajor >= minMacOSMajor else { return false }
        #if arch(x86_64)
        if requiresAppleSilicon { return false }
        #endif
        return true
    }

    /// True when this pack is both supported and hardware-optimal for the current CPU architecture
    /// (e.g., prefers classic `auraface-v1` over ANE INT8 `arcface-r100-int8` on Intel Macs).
    var isOptimalForCurrentHost: Bool {
        guard isSupportedOnCurrentHost else { return false }
        #if arch(x86_64)
        return !prefersAppleSiliconANE
        #else
        return true
        #endif
    }

    /// Optional architecture/OS compatibility advisory shown on unsupported or non-optimal hosts (`nil` on `arm64` macOS 15+).
    var compatibilityNote: String? {
        if !isSupportedOnCurrentHost {
            #if arch(x86_64)
            if requiresAppleSilicon {
                return TroveL10n.t(
                    "aimodel.s2.compat.requires_apple_silicon",
                    fallback: TroveL10n.isEnglish
                        ? "Requires Apple Silicon Mac"
                        : "仅支持 Apple 芯片（Apple Silicon）Mac"
                )
            }
            #endif
            return TroveL10n.f(
                "aimodel.s2.compat.requires_macos",
                fallback: TroveL10n.isEnglish
                    ? "Requires macOS %lld or later"
                    : "需要 macOS %lld 或更高版本",
                minMacOSMajor
            )
        }
        #if arch(x86_64)
        if prefersAppleSiliconANE {
            return TroveL10n.t(
                "aimodel.s2.compat.ane_intel_advisory",
                fallback: TroveL10n.isEnglish
                    ? "Optimized for Apple Silicon ANE INT8; AuraFace-v1 is recommended on Intel Macs"
                    : "针对 Apple 芯片 ANE INT8 优化，Intel Mac 推荐使用 AuraFace-v1"
            )
        }
        #endif
        return nil
    }

    var subtitle: String {
        switch id {
        case AIModelManager.weMM4BId:
            return TroveL10n.t("wemm.4b.desc", fallback: "图文检索 · 适合复杂描述 · 建议 16 GB 内存及以上")
        case AIModelManager.weMM2BId:
            return TroveL10n.t("wemm.2b.desc", fallback: "轻量图文检索 · 更少的内存和磁盘占用")
        case AIModelManager.faceKPRPEId:
            return TroveL10n.t("kprpe.desc", fallback: "五点关键点与人脸联合编码 · WebFace4M · 需单独转换")
        case AIModelManager.semanticSigLIP2Id:
            #if arch(x86_64)
            return TroveL10n.t(
                "aimodel.s2.pack.siglip2.subtitle_intel",
                fallback: TroveL10n.isEnglish
                    ? "Google multilingual vision-text encoder · 109 languages · CoreML local acceleration"
                    : "Google 多语言图文双塔 · 109 种语言（含简繁中文/英文）· CoreML 本地加速"
            )
            #else
            return TroveL10n.t("aimodel.s2.pack.siglip2.subtitle", fallback: "Google 多语言图文双塔 · 109 种语言（含简繁中文/英文）· ANE 硬件加速")
            #endif
        case AIModelManager.faceAuraFaceId:
            return TroveL10n.t("aimodel.s2.pack.auraface.subtitle", fallback: "fal.ai 商用合规 ResNet-100 · ArcFace 5 点对齐 · 512 维向量")
        case AIModelManager.faceArcFaceInt8Id:
            #if arch(x86_64)
            return TroveL10n.t(
                "aimodel.s2.pack.arcface.subtitle_intel",
                fallback: TroveL10n.isEnglish
                    ? "Apple Silicon ANE INT8 optimized · AuraFace-v1 is recommended on Intel Macs"
                    : "针对 Apple 芯片 ANE INT8 优化 · Intel Mac 推荐使用 AuraFace-v1"
            )
            #else
            return TroveL10n.t("aimodel.s2.pack.arcface.subtitle", fallback: "ONNX Model Zoo 轻量高精版 · 48 MB 极小体积 · 跨年龄/侧脸更稳")
            #endif
        case AIModelManager.faceAdaFaceIr18Id:
            return TroveL10n.t("aimodel.s2.pack.adaface.subtitle", fallback: "CVPR 2022 质量自适应边缘损失 · 擅长模糊/抓拍/低分辨率人像")
        default:
            return rawSubtitle
        }
    }

    var metricsSummary: String {
        switch id {
        case AIModelManager.semanticSigLIP2Id:
            #if arch(x86_64)
            return TroveL10n.t(
                "aimodel.s2.pack.siglip2.metrics_intel",
                fallback: TroveL10n.isEnglish
                    ? "ImageNet-1k 76.76% · CoreML CPU/GPU local inference · 262 MB peak RAM"
                    : "ImageNet-1k 76.76% · CoreML CPU/GPU 本地推理 · 峰值内存 262 MB"
            )
            #else
            return TroveL10n.t("aimodel.s2.pack.siglip2.metrics", fallback: "ImageNet-1k 76.76% · M5 ANE 202 张/秒 (4.95 ms) · 峰值内存 262 MB")
            #endif
        case AIModelManager.faceAuraFaceId:
            return TroveL10n.t("aimodel.s2.pack.auraface.metrics", fallback: "LFW 99.65% · AgeDB-30 96.10% · CFP-FP 95.19% · CoreML/ONNX 余弦 0.99996")
        case AIModelManager.faceAdaFaceIr18Id:
            return TroveL10n.t("aimodel.s2.pack.adaface.metrics", fallback: "44.5 MB 轻量快速 · 低画质鲁棒性突出")
        default:
            return rawMetricsSummary
        }
    }

    /// True only when every remote file in this pack ships with a pinned SHA-256 digest.
    var hasPinnedSHA256: Bool {
        !files.isEmpty && files.allSatisfy {
            !($0.sha256?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
    }

    var displayName: String {
        switch id {
        case AIModelManager.semanticSigLIP2Id:
            return TroveL10n.t("aimodel.s2.pack.siglip2.name", fallback: "SigLIP 2 多语言语义模型")
        case AIModelManager.faceAuraFaceId:
            return TroveL10n.t("aimodel.s2.pack.auraface.name", fallback: "AuraFace 人像识别")
        case AIModelManager.faceArcFaceInt8Id:
            #if arch(x86_64)
            return TroveL10n.t(
                "aimodel.s2.pack.arcface.name_intel",
                fallback: TroveL10n.isEnglish
                    ? "ArcFace Compact (ANE INT8 · Apple Silicon Optimized)"
                    : "ArcFace 轻量版（ANE INT8 · 适合 Apple 芯片）"
            )
            #else
            return TroveL10n.t("aimodel.s2.pack.arcface.name", fallback: "ArcFace 轻量版")
            #endif
        case AIModelManager.faceAdaFaceIr18Id:
            return TroveL10n.t("aimodel.s2.pack.adaface.name", fallback: "AdaFace 低画质增强")
        default:
            return name
        }
    }

    var conciseDescription: String {
        switch id {
        case AIModelManager.semanticSigLIP2Id:
            return TroveL10n.t("aimodel.s2.pack.siglip2.desc", fallback: "支持中文与多语言自然描述搜图、以图搜图与智能标签推荐")
        case AIModelManager.faceAuraFaceId:
            return TroveL10n.t("aimodel.s2.pack.auraface.desc", fallback: "精度与速度均衡，适合绝大多数人物相册与图库")
        case AIModelManager.faceArcFaceInt8Id:
            #if arch(x86_64)
            return TroveL10n.t(
                "aimodel.s2.pack.arcface.desc_intel",
                fallback: TroveL10n.isEnglish
                    ? "Optimized for Apple Silicon ANE INT8; AuraFace-v1 is recommended on Intel Macs"
                    : "针对 Apple 芯片 ANE INT8 优化；Intel Mac 推荐使用 AuraFace-v1 以获得更佳性能"
            )
            #else
            return TroveL10n.t("aimodel.s2.pack.arcface.desc", fallback: "体积更小，对侧脸与跨年龄人像识别更稳定")
            #endif
        case AIModelManager.faceAdaFaceIr18Id:
            return TroveL10n.t("aimodel.s2.pack.adaface.desc", fallback: "针对模糊、抓拍或低分辨率人像优化，占用空间小")
        default:
            return subtitle
        }
    }

    var approxSizeText: String {
        TroveL10n.f("aimodel.s2.pack.approx_size", fallback: "约 %lld MB", approxSizeMB)
    }

    var licenseSummary: String {
        commercialOK
            ? TroveL10n.f("aimodel.s2.pack.license.commercial", fallback: "%@（允许商业使用）", license)
            : TroveL10n.f("aimodel.s2.pack.license.non_commercial", fallback: "%@（仅限非商业或研究用途）", license)
    }

    var technicalSpecsSummary: String {
        switch capability {
        case .vlm:
            return TroveL10n.f("aimodel.s2.specs.vlm", fallback: "端侧 CoreML · %@", metricsSummary)
        case .speech:
            return TroveL10n.f("aimodel.s2.specs.speech", fallback: "端侧语音模型 · %@", metricsSummary)
        case .audio:
            return TroveL10n.f("aimodel.s2.specs.audio", fallback: "端侧声学模型 · %@", metricsSummary)
        case .runtime:
            return TroveL10n.f("aimodel.s2.specs.runtime", fallback: "沙箱按需运行时 · %@", metricsSummary)
        case .semantic, .face, .textEmbed:
            return TroveL10n.f("aimodel.s2.specs.vector", fallback: "%lld 维特征 · %@", dim, metricsSummary)
        }
    }
}

enum AIModelDownloadStage: String, Equatable, Sendable {
    case idle
    case preparing
    case downloading
    case resuming
    case verifying
    case compiling
    case importing
    case cleaning
    case ready
    case cancelled
    case failed
}

struct AIModelDownloadProgress: Equatable, Sendable {
    var isActive: Bool = false
    var packId: String? = nil
    var stage: AIModelDownloadStage = .idle
    var phase: String = ""
    var currentFile: String = ""
    var downloadedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var speedMBps: Double = 0
    var resumedFromBytes: Int64 = 0
    var sha256Verified: Bool = false
    var error: String? = nil
    var queuedPackIds: [String] = []
    var queueCurrentIndex: Int = 0
    var queueTotalCount: Int = 0

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(downloadedBytes) / Double(totalBytes)))
    }

    var isOptimizingStage: Bool {
        stage == .compiling || stage == .importing || stage == .cleaning
    }

    var queueStatusText: String? {
        guard queueTotalCount > 1, queueCurrentIndex > 0 else { return nil }
        return "\(queueCurrentIndex)/\(queueTotalCount)"
    }

    var friendlyPhaseTitle: String {
        let packName = packId.flatMap { AIModelManager.spec(for: $0)?.displayName }
        switch stage {
        case .compiling:
            if let packId, AIModelManager.spec(for: packId)?.isWeMM == true { return phase }
            #if arch(x86_64)
            return packName.map {
                TroveL10n.f(
                    "aimodel.s2.phase.optimizing_pack_mac",
                    fallback: TroveL10n.isEnglish ? "Optimizing %@ for this Mac…" : "正在为本机优化 %@…",
                    $0
                )
            } ?? TroveL10n.t(
                "aimodel.s2.phase.optimizing_mac",
                fallback: TroveL10n.isEnglish ? "Optimizing model for this Mac…" : "正在为本机优化模型…"
            )
            #else
            return packName.map {
                TroveL10n.f("aimodel.s2.phase.optimizing_pack", fallback: "正在为 Apple 芯片优化 %@…", $0)
            } ?? TroveL10n.t("aimodel.s2.phase.optimizing", fallback: "正在为 Apple 芯片优化模型…")
            #endif
        case .cleaning:
            return TroveL10n.t("aimodel.s2.phase.cleaning", fallback: "正在清理临时权重缓存…")
        case .importing:
            return packName.map {
                TroveL10n.f("aimodel.s2.phase.importing_pack", fallback: "正在导入 %@…", $0)
            } ?? TroveL10n.t("aimodel.s2.phase.importing", fallback: "正在导入本地模型…")
        case .verifying:
            return sha256Verified
                ? TroveL10n.t("aimodel.s2.phase.verifying_pinned", fallback: "正在比对模型固定 SHA-256 摘要…")
                : TroveL10n.t("aimodel.s2.phase.verifying_integrity", fallback: "正在执行下载完整性与格式校验（计算并记录 SHA-256）…")
        case .preparing:
            return packName.map {
                TroveL10n.f("aimodel.s2.phase.preparing_pack", fallback: "正在准备下载 %@…", $0)
            } ?? TroveL10n.t("aimodel.s2.phase.preparing", fallback: "正在准备下载…")
        case .resuming:
            return packName.map {
                TroveL10n.f("aimodel.s2.phase.resuming_pack", fallback: "正在断点续传 %@", $0)
            } ?? TroveL10n.t("aimodel.s2.phase.resuming", fallback: "正在断点续传模型")
        case .downloading:
            return packName.map {
                TroveL10n.f("aimodel.s2.phase.downloading_pack", fallback: "正在下载 %@", $0)
            } ?? TroveL10n.t("aimodel.s2.phase.downloading", fallback: "正在下载模型")
        case .idle, .ready, .cancelled, .failed:
            return phase.isEmpty ? TroveL10n.t("aimodel.s2.phase.processing", fallback: "正在处理…") : phase
        }
    }
}

private struct AIModelIntegrityManifest: Codable, Sendable {
    var version: Int = 1
    var packId: String
    var installedAt: TimeInterval
    var fileHashes: [String: String]
}

@MainActor
final class AIModelManager: ObservableObject {
    nonisolated static let semanticSigLIP2Id = "siglip2-base-256"
    nonisolated static let faceAuraFaceId = "auraface-v1"
    nonisolated static let faceArcFaceInt8Id = "arcface-r100-int8"
    nonisolated static let faceAdaFaceIr18Id = "adaface-ir18"
    /// Retained strictly for detecting & cleaning up legacy disk directories left by earlier builds.
    nonisolated static let vlmFastVLM05BId = "fastvlm-0.5b-int4"

    /// Metadata files preserved into `compiled/` before deleting `raw/` weights (~50% disk savings).
    nonisolated private static let preservedMetadataFilenames: Set<String> = [
        "config.json",
        "tokenizer_config.json",
        "tokenizer.json",
        "preprocessor_config.json",
        "vocab.json",
        "merges.txt",
        "special_tokens_map.json",
    ]

    nonisolated static let allPacks: [AIModelPackSpec] = [
        weMMPack(large: true),
        weMMPack(large: false),
        AIModelPackSpec(
            id: semanticSigLIP2Id,
            domain: .semantic,
            capability: .semantic,
            name: "SigLIP 2 Base-256 (CoreML FP16)",
            subtitle: "Google multilingual vision-text encoder · 109 languages · ANE accelerated",
            license: "Apache-2.0",
            commercialOK: true,
            dim: 768,
            approxSizeMB: 785,
            metricsSummary: "ImageNet-1k 76.76% · M5 ANE 202 img/s (4.95 ms) · 262 MB peak RAM",
            repoId: "FluidInference/siglip2-base-patch16-256-coreml",
            extractKind: .directFiles,
            files: [
                AIModelRemoteFile(remotePath: "config.json", localRelPath: "config.json", minBytes: 128),
                AIModelRemoteFile(remotePath: "tokenizer_config.json", localRelPath: "tokenizer_config.json", minBytes: 64),
                AIModelRemoteFile(remotePath: "tokenizer.json", localRelPath: "tokenizer.json", minBytes: 1_000_000),
                AIModelRemoteFile(
                    remotePath: "siglip2-base-patch16-256-image-fp16.mlpackage/Manifest.json",
                    localRelPath: "siglip2-base-patch16-256-image-fp16.mlpackage/Manifest.json",
                    minBytes: 64
                ),
                AIModelRemoteFile(
                    remotePath: "siglip2-base-patch16-256-image-fp16.mlpackage/Data/com.apple.CoreML/model.mlmodel",
                    localRelPath: "siglip2-base-patch16-256-image-fp16.mlpackage/Data/com.apple.CoreML/model.mlmodel",
                    minBytes: 10_000
                ),
                AIModelRemoteFile(
                    remotePath: "siglip2-base-patch16-256-image-fp16.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
                    localRelPath: "siglip2-base-patch16-256-image-fp16.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
                    minBytes: 50_000_000
                ),
                AIModelRemoteFile(
                    remotePath: "siglip2-base-patch16-256-text-fp16.mlpackage/Manifest.json",
                    localRelPath: "siglip2-base-patch16-256-text-fp16.mlpackage/Manifest.json",
                    minBytes: 64
                ),
                AIModelRemoteFile(
                    remotePath: "siglip2-base-patch16-256-text-fp16.mlpackage/Data/com.apple.CoreML/model.mlmodel",
                    localRelPath: "siglip2-base-patch16-256-text-fp16.mlpackage/Data/com.apple.CoreML/model.mlmodel",
                    minBytes: 10_000
                ),
                AIModelRemoteFile(
                    remotePath: "siglip2-base-patch16-256-text-fp16.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
                    localRelPath: "siglip2-base-patch16-256-text-fp16.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
                    minBytes: 100_000_000
                ),
            ],
            compiledTargets: [
                "image": "siglip2-base-patch16-256-image-fp16.mlpackage",
                "text": "siglip2-base-patch16-256-text-fp16.mlpackage",
            ],
            colorOrder: .rgb,
            inputNorm: .minusOneToOne,
            minMacOSMajor: 13
        ),
        AIModelPackSpec(
            id: faceAuraFaceId,
            domain: .face,
            capability: .face,
            name: "AuraFace-v1 (CoreML FP16)",
            subtitle: "Commercial-safe fal.ai ResNet-100 · 5-point ArcFace alignment · 512-D",
            license: "Apache-2.0",
            commercialOK: true,
            dim: 512,
            approxSizeMB: 130,
            metricsSummary: "LFW 99.65% · AgeDB-30 96.10% · CFP-FP 95.19% · CoreML/ONNX cos 0.99996",
            repoId: "RuiSumida/AuraFace-v1-CoreML",
            extractKind: .directFiles,
            files: [
                AIModelRemoteFile(
                    remotePath: "FaceEmbedding.mlmodel",
                    localRelPath: "FaceEmbedding.mlmodel",
                    minBytes: 50_000_000
                ),
            ],
            compiledTargets: ["face": "FaceEmbedding.mlmodel"],
            colorOrder: .rgb,
            inputNorm: .uint8ZeroTo255,
            minMacOSMajor: 13
        ),
        kprpePack,
        AIModelPackSpec(
            id: faceArcFaceInt8Id,
            domain: .face,
            capability: .face,
            name: "ArcFace LResNet100E (ANE INT8)",
            subtitle: "Compact ONNX Model Zoo model · 48 MB · Stable across age & side profiles",
            license: "Apache-2.0",
            commercialOK: true,
            dim: 512,
            approxSizeMB: 48,
            metricsSummary: "LFW 99.77% · CFP-FP 98.27% · AgeDB-30 98.28% · 47.7 MB INT8",
            repoId: "RuiSumida/ArcFace-R100-CoreML",
            extractKind: .tarGz,
            files: [
                AIModelRemoteFile(
                    remotePath: "FaceEmbeddingANEInt8.mlpackage.tar.gz",
                    localRelPath: "FaceEmbeddingANEInt8.mlpackage.tar.gz",
                    minBytes: 20_000_000
                ),
            ],
            compiledTargets: ["face": "FaceEmbeddingANEInt8.mlpackage"],
            colorOrder: .rgb,
            inputNorm: .uint8ZeroTo255,
            minMacOSMajor: 13,
            prefersAppleSiliconANE: true
        ),
        AIModelPackSpec(
            id: faceAdaFaceIr18Id,
            domain: .face,
            capability: .face,
            name: "AdaFace IR-18 (CoreML)",
            subtitle: "CVPR 2022 quality-adaptive margin · Built for blurry or low-res faces",
            license: "MIT / WebFace4M",
            commercialOK: false,
            dim: 512,
            approxSizeMB: 45,
            metricsSummary: "44.5 MB lightweight · High robustness on low-quality faces",
            repoId: "mlboydaisuke/coreml-zoo",
            extractKind: .zip,
            files: [
                AIModelRemoteFile(
                    remotePath: "adaface/AdaFace_IR18.mlpackage.zip",
                    localRelPath: "AdaFace_IR18.mlpackage.zip",
                    minBytes: 15_000_000
                ),
            ],
            compiledTargets: ["face": "AdaFace_IR18.mlpackage"],
            colorOrder: .bgr,
            inputNorm: .minusOneToOne,
            minMacOSMajor: 13
        ),
    ]

    @Published var mirror: AIModelMirror {
        didSet { UserDefaults.standard.set(mirror.rawValue, forKey: "trove.ai.mirror") }
    }
    @Published var customMirrorBase: String {
        didSet { UserDefaults.standard.set(customMirrorBase, forKey: "trove.ai.customMirror") }
    }
    @Published var activeSemanticPackId: String {
        didSet {
            UserDefaults.standard.set(activeSemanticPackId, forKey: "trove.ai.semanticPack")
            onPackMutated?(.semantic)
        }
    }
    @Published var activeFacePackId: String {
        didSet {
            UserDefaults.standard.set(activeFacePackId, forKey: "trove.ai.facePack")
            onPackMutated?(.face)
        }
    }
    @Published var activeVLMPackId: String {
        didSet { UserDefaults.standard.set(activeVLMPackId, forKey: "trove.ai.vlmPack") }
    }
    @Published var downloadProgress = AIModelDownloadProgress()
    @Published var readyPackIds: Set<String> = []
    @Published var packDiskBytes: [String: Int64] = [:]
    @Published var partialPackBytes: [String: Int64] = [:]

    var onPackMutated: ((AIModelDomain) -> Void)?
    var onVLMPackMutated: (() -> Void)?
    var onExtendedPackMutated: ((AIModelCapability, String) -> Void)?

    private var downloadTask: Task<Void, Never>?
    private var downloadGeneration: UInt64 = 0
    private var sizeScanTask: Task<Void, Never>?

    init() {
        let ud = UserDefaults.standard
        self.mirror = AIModelMirror(rawValue: ud.string(forKey: "trove.ai.mirror") ?? "") ?? .auto
        self.customMirrorBase = ud.string(forKey: "trove.ai.customMirror") ?? "https://hf-mirror.com"
        self.activeSemanticPackId = Self.selectedSemanticId
        let savedFace = Self.selectedFaceId
        #if arch(x86_64)
        // On Intel Macs, prefer classic NeuralNetwork `auraface-v1` over ANE INT8 `arcface-r100-int8`
        // unless the user already has that pack compiled locally (and it is host-supported).
        if let savedSpec = Self.spec(for: savedFace),
           !savedSpec.isSupportedOnCurrentHost || (!savedSpec.isOptimalForCurrentHost && !Self.isPackReady(savedFace))
        {
            self.activeFacePackId = Self.faceAuraFaceId
        } else {
            self.activeFacePackId = savedFace
        }
        #else
        self.activeFacePackId = savedFace
        #endif
        self.activeVLMPackId = ud.string(forKey: "trove.ai.vlmPack") ?? Self.vlmFastVLM05BId
        refreshStatus()
    }

    nonisolated static var modelsRootDir: URL {
        TrovePaths.modelsDir()
    }

    /// Out-of-library storage root (`<STATE_DIR>/runtimes/`) for on-demand downloaded sandboxed runtimes
    /// (e.g. Phase 2 Lottie / Rive WASM) downloaded via Range resume + SHA-256 verification.
    nonisolated static var runtimesRootDir: URL {
        TrovePaths.ensureDirectory(TrovePaths.stateRoot().appendingPathComponent("runtimes", isDirectory: true))
    }

    nonisolated static func packRootDir(_ packId: String) -> URL {
        if spec(for: packId)?.capability == .runtime {
            return runtimesRootDir.appendingPathComponent(packId, isDirectory: true)
        }
        return modelsRootDir.appendingPathComponent(packId, isDirectory: true)
    }

    nonisolated static func rawDir(_ packId: String) -> URL {
        packRootDir(packId).appendingPathComponent("raw", isDirectory: true)
    }

    nonisolated static func compiledDir(_ packId: String) -> URL {
        packRootDir(packId).appendingPathComponent("compiled", isDirectory: true)
    }

    nonisolated static func spec(for packId: String) -> AIModelPackSpec? {
        allPacks.first { $0.id == packId }
    }

    nonisolated static var supportedPacks: [AIModelPackSpec] {
        allPacks.filter(\.isSupportedOnCurrentHost)
    }

    var activeFaceSpec: AIModelPackSpec {
        if let spec = Self.spec(for: activeFacePackId), spec.isSupportedOnCurrentHost {
            return spec
        }
        return Self.spec(for: Self.faceAuraFaceId)!
    }

    /// Reads cached `@Published readyPackIds` instead of hitting disk on every SwiftUI body render.
    var isSemanticReady: Bool {
        readyPackIds.contains(activeSemanticPackId)
    }

    /// Reads cached `@Published readyPackIds` instead of hitting disk on every SwiftUI body render.
    var isFaceReady: Bool {
        readyPackIds.contains(activeFacePackId)
    }

    /// Disk bytes occupied by any legacy FastVLM directory left on disk by earlier builds.
    nonisolated static func legacyFastVLMDiskBytes() -> Int64 {
        let dir = modelsRootDir.appendingPathComponent(vlmFastVLM05BId, isDirectory: true)
        guard FileManager.default.fileExists(atPath: dir.path) else { return 0 }
        return directorySize(dir)
    }

    /// Removes any legacy FastVLM directory left on disk by earlier builds.
    func removeLegacyFastVLMDirectory() {
        let dir = Self.modelsRootDir.appendingPathComponent(Self.vlmFastVLM05BId, isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.removeItem(at: dir)
        }
        packDiskBytes.removeValue(forKey: Self.vlmFastVLM05BId)
        readyPackIds.remove(Self.vlmFastVLM05BId)
        refreshStatus()
    }

    /// Enforces HTTPS for custom mirror URLs (permitting plain HTTP strictly on local loopback for dev/verify).
    nonisolated static func isAllowedMirrorBaseURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
        guard !trimmed.isEmpty,
              let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased(),
              !host.isEmpty
        else { return false }
        if scheme == "https" {
            return true
        }
        if scheme == "http" {
            return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
        }
        return false
    }

    nonisolated static var allPacksHavePinnedSHA256: Bool {
        !allPacks.isEmpty && allPacks.allSatisfy(\.hasPinnedSHA256)
    }

    var isVLMReady: Bool { false }

    @Published private(set) var recommendedPackIds: [String] = []

    var missingRecommendedPackIds: [String] {
        recommendedPackIds.filter { id in
            Self.spec(for: id)?.domain == .semantic ? !isSemanticReady : !isFaceReady
        }
    }

    var missingRecommendedEstimatedMB: Int {
        missingRecommendedPackIds
            .compactMap { Self.spec(for: $0)?.approxSizeMB }
            .reduce(0, +)
    }

    var queuedPackIds: [String] {
        downloadProgress.queuedPackIds
    }

    var queueCurrentIndex: Int {
        downloadProgress.queueCurrentIndex
    }

    var queueTotalCount: Int {
        downloadProgress.queueTotalCount
    }

    nonisolated static func compiledModelURL(packId: String, key: String) -> URL {
        compiledDir(packId).appendingPathComponent("\(key).mlmodelc", isDirectory: true)
    }

    /// Resolves a deployed asset inside `<STATE_DIR>/runtimes/<packId>/compiled/<relPath>` for `.runtime` packs.
    nonisolated static func runtimeAssetURL(packId: String, relPath: String) -> URL {
        compiledDir(packId).appendingPathComponent(relPath)
    }

    /// Prefers `compiled/tokenizer.json` (survives post-compile `raw/` cleanup) and falls back to legacy `raw/tokenizer.json`.
    nonisolated static func tokenizerJSONURL(packId: String = semanticSigLIP2Id) -> URL {
        let comp = compiledDir(packId).appendingPathComponent("tokenizer.json")
        if FileManager.default.fileExists(atPath: comp.path) {
            return comp
        }
        return rawDir(packId).appendingPathComponent("tokenizer.json")
    }

    /// Prefers `compiled/config.json` (survives post-compile `raw/` cleanup) and falls back to legacy `raw/config.json`.
    nonisolated static func configJSONURL(packId: String = semanticSigLIP2Id) -> URL {
        let comp = compiledDir(packId).appendingPathComponent("config.json")
        if FileManager.default.fileExists(atPath: comp.path) {
            return comp
        }
        return rawDir(packId).appendingPathComponent("config.json")
    }

    nonisolated static func isPackReady(_ packId: String) -> Bool {
        guard let spec = spec(for: packId) else { return false }
        let fm = FileManager.default
        if spec.isWeMM {
            return spec.isSupportedOnCurrentHost && hasWeMMRuntime && spec.files.allSatisfy { file in
                let path = compiledDir(packId).appendingPathComponent(file.localRelPath).path
                let attrs = try? fm.attributesOfItem(atPath: path)
                return attrs?[.type] as? FileAttributeType == .typeRegular && attrs?[.size] as? Int64 == file.minBytes
            }
        }
        if spec.capability == .runtime && spec.compiledTargets.isEmpty {
            let comp = compiledDir(packId)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: comp.path, isDirectory: &isDir), isDir.boolValue else {
                return false
            }
            for fileSpec in spec.files {
                let lower = fileSpec.localRelPath.lowercased()
                if lower.hasSuffix(".zip") || lower.hasSuffix(".tar.gz") { continue }
                let target = comp.appendingPathComponent(fileSpec.localRelPath)
                guard let attrs = try? fm.attributesOfItem(atPath: target.path),
                      let sz = attrs[.size] as? Int64,
                      sz >= fileSpec.minBytes
                else { return false }
            }
            let contents = (try? fm.contentsOfDirectory(atPath: comp.path)) ?? []
            return !contents.isEmpty
        }
        for key in spec.compiledTargets.keys {
            let comp = compiledModelURL(packId: packId, key: key)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: comp.path, isDirectory: &isDir), isDir.boolValue else {
                return false
            }
        }
        if spec.capability == .semantic {
            let tok = tokenizerJSONURL(packId: packId)
            guard let attrs = try? fm.attributesOfItem(atPath: tok.path),
                  let sz = attrs[.size] as? Int64, sz > 1_000_000 else {
                return false
            }
        }
        return true
    }

    func partialDownloadBytes(for packId: String) -> Int64 {
        partialPackBytes[packId] ?? 0
    }

    nonisolated static func scanPartialBytes(for packId: String) -> Int64 {
        let raw = rawDir(packId)
        let fm = FileManager.default
        guard fm.fileExists(atPath: raw.path),
              let en = fm.enumerator(at: raw, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        else { return 0 }
        var total: Int64 = 0
        for case let u as URL in en {
            if let rv = try? u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               rv.isRegularFile == true,
               let sz = rv.fileSize,
               sz > 0,
               u.pathExtension.lowercased() == "part"
            {
                total += Int64(sz)
            }
        }
        return total
    }

    /// Updates ready-state immediately, reclaims any legacy redundant `raw/` weights for already-compiled packs,
    /// and computes directory sizes and `.part` resume caches off the main thread.
    func refreshStatus() {
        recommendedPackIds = [Self.recommendedSemanticId, Self.faceAuraFaceId]
        var ready = Set<String>()
        for p in Self.allPacks where Self.isPackReady(p.id) {
            ready.insert(p.id)
        }
        readyPackIds = ready

        sizeScanTask?.cancel()
        let packIds = Self.allPacks.map(\.id)
        let readySnap = ready
        let isDownloading = downloadProgress.isActive
        sizeScanTask = Task { @MainActor [weak self] in
            let scanned = await Task.detached(priority: .utility) { () -> (disk: [String: Int64], partial: [String: Int64]) in
                var diskOut: [String: Int64] = [:]
                var partialOut: [String: Int64] = [:]
                for pid in packIds {
                    if Task.isCancelled { return ([:], [:]) }
                    if !isDownloading && readySnap.contains(pid) {
                        Self.cleanupRawAfterCompile(packId: pid)
                    }
                    diskOut[pid] = Self.directorySize(Self.packRootDir(pid))
                    if !readySnap.contains(pid) {
                        partialOut[pid] = Self.scanPartialBytes(for: pid)
                    } else {
                        partialOut[pid] = 0
                    }
                }
                return (diskOut, partialOut)
            }.value
            guard !Task.isCancelled, let self, !scanned.disk.isEmpty else { return }
            self.packDiskBytes = scanned.disk
            self.partialPackBytes = scanned.partial
        }
    }

    func startInstall(packId: String) {
        guard !downloadProgress.isActive, let spec = Self.spec(for: packId) else { return }
        guard spec.isSupportedOnCurrentHost else {
            downloadProgress = AIModelDownloadProgress(
                isActive: false,
                packId: spec.id,
                stage: .failed,
                phase: TroveL10n.t("aimodel.s2.phase.failed", fallback: "失败"),
                error: spec.compatibilityNote ?? TroveL10n.t("aimodel.s2.err.host_unsupported", fallback: TroveL10n.isEnglish ? "This model is not supported on this Mac." : "当前 Mac 不支持此模型包。")
            )
            return
        }
        runInstallSequence([spec])
    }

    func startInstallQueue(_ packIds: [String]) {
        guard !downloadProgress.isActive else { return }
        var seen = Set<String>()
        var specs: [AIModelPackSpec] = []
        for pid in packIds {
            guard seen.insert(pid).inserted,
                  !Self.isPackReady(pid),
                  let spec = Self.spec(for: pid),
                  spec.isSupportedOnCurrentHost
            else { continue }
            specs.append(spec)
        }
        guard !specs.isEmpty else {
            refreshStatus()
            return
        }
        runInstallSequence(specs)
    }

    private func runInstallSequence(_ specs: [AIModelPackSpec]) {
        guard !downloadProgress.isActive, let firstSpec = specs.first else { return }
        let curMirror = mirror
        let curCustom = customMirrorBase
        downloadGeneration &+= 1
        let gen = downloadGeneration
        let totalCount = specs.count
        let initialRemaining = Array(specs.dropFirst().map(\.id))

        downloadProgress = AIModelDownloadProgress(
            isActive: true,
            packId: firstSpec.id,
            stage: .preparing,
            phase: TroveL10n.f("aimodel.s2.phase.preparing_pack_short", fallback: "准备下载 %@…", firstSpec.name),
            currentFile: "",
            downloadedBytes: 0,
            totalBytes: Int64(firstSpec.approxSizeMB) * 1_000_000,
            speedMBps: 0,
            error: nil,
            queuedPackIds: initialRemaining,
            queueCurrentIndex: 1,
            queueTotalCount: totalCount
        )

        let taskId = "ai.model.download"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .modelDownload,
            title: TroveL10n.t("aimodel.s2.task.download_title", fallback: "下载本地模型"),
            detail: firstSpec.displayName,
            total: 100
        ) { [weak self] in
            self?.cancelInstall()
        }

        downloadTask = Task { @MainActor [weak self] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            do {
                for (offset, spec) in specs.enumerated() {
                    try Task.checkCancellation()
                    let currentIndex = offset + 1
                    let remainingIds = Array(specs.dropFirst(offset + 1).map(\.id))

                    if let mgr = self, mgr.downloadGeneration == gen {
                        mgr.downloadProgress = AIModelDownloadProgress(
                            isActive: true,
                            packId: spec.id,
                            stage: .preparing,
                            phase: TroveL10n.f("aimodel.s2.phase.preparing_pack_short", fallback: "准备下载 %@…", spec.name),
                            currentFile: "",
                            downloadedBytes: 0,
                            totalBytes: Int64(spec.approxSizeMB) * 1_000_000,
                            speedMBps: 0,
                            error: nil,
                            queuedPackIds: remainingIds,
                            queueCurrentIndex: currentIndex,
                            queueTotalCount: totalCount
                        )
                    } else {
                        return
                    }

                    let applyProgress: @MainActor @Sendable (AIModelDownloadProgress) -> Void = { [weak self] prog in
                        guard let self, self.downloadGeneration == gen, self.downloadProgress.isActive else { return }
                        var enriched = prog
                        enriched.queuedPackIds = remainingIds
                        enriched.queueCurrentIndex = currentIndex
                        enriched.queueTotalCount = totalCount
                        self.downloadProgress = enriched
                        TroveBackgroundScheduler.shared.updateTask(
                            id: taskId,
                            title: enriched.friendlyPhaseTitle,
                            detail: enriched.currentFile,
                            processed: Int((enriched.fraction * 100).rounded()),
                            total: 100,
                            progress: enriched.fraction
                        )
                    }

                    try await Self.installPackAsync(
                        spec: spec,
                        mirror: curMirror,
                        customBase: curCustom,
                        onProgress: { prog in
                            await applyProgress(prog)
                        }
                    )

                    if let mgr = self, mgr.downloadGeneration == gen {
                        mgr.refreshStatus()
                        switch spec.capability {
                        case .face:
                            mgr.activeFacePackId = spec.id
                        case .semantic:
                            mgr.activeSemanticPackId = spec.id
                        case .vlm:
                            mgr.activeVLMPackId = spec.id
                            mgr.onVLMPackMutated?()
                        case .textEmbed, .speech, .audio, .runtime:
                            mgr.onExtendedPackMutated?(spec.capability, spec.id)
                        }
                    } else {
                        return
                    }
                }

                guard let self, self.downloadGeneration == gen else { return }
                self.downloadGeneration &+= 1
                self.downloadTask = nil
                self.downloadProgress.isActive = false
                self.downloadProgress.stage = .ready
                self.downloadProgress.phase = TroveL10n.t("aimodel.s2.phase.ready", fallback: "就绪")
                self.downloadProgress.queuedPackIds = []
                self.downloadProgress.queueCurrentIndex = 0
                self.downloadProgress.queueTotalCount = 0
            } catch is CancellationError {
                guard let self, self.downloadGeneration == gen else { return }
                self.downloadGeneration &+= 1
                self.downloadTask = nil
                self.downloadProgress.isActive = false
                self.downloadProgress.stage = .cancelled
                self.downloadProgress.phase = TroveL10n.t("aimodel.s2.phase.cancelled", fallback: "已取消")
                self.downloadProgress.queuedPackIds = []
                self.downloadProgress.queueCurrentIndex = 0
                self.downloadProgress.queueTotalCount = 0
                self.refreshStatus()
            } catch {
                guard let self, self.downloadGeneration == gen else { return }
                self.downloadGeneration &+= 1
                self.downloadTask = nil
                self.downloadProgress.isActive = false
                self.downloadProgress.error = error.localizedDescription
                self.downloadProgress.stage = .failed
                self.downloadProgress.phase = TroveL10n.t("aimodel.s2.phase.failed", fallback: "失败")
                self.downloadProgress.queuedPackIds = []
                self.downloadProgress.queueCurrentIndex = 0
                self.downloadProgress.queueTotalCount = 0
                self.refreshStatus()
            }
        }
    }

    func cancelInstall() {
        downloadGeneration &+= 1
        downloadTask?.cancel()
        downloadTask = nil
        downloadProgress.isActive = false
        downloadProgress.stage = .cancelled
        downloadProgress.phase = TroveL10n.t("aimodel.s2.phase.cancelled", fallback: "已取消")
        downloadProgress.queuedPackIds = []
        downloadProgress.queueCurrentIndex = 0
        downloadProgress.queueTotalCount = 0
        TroveBackgroundScheduler.shared.finishTask(id: "ai.model.download")
        refreshStatus()
    }

    func cancelDownload() {
        cancelInstall()
    }

    func dismissDownloadError() {
        guard !downloadProgress.isActive else { return }
        downloadProgress = AIModelDownloadProgress()
    }

    private var localImportTask: Task<Void, Never>?

    /// Detached local folder model import owned by `AIModelManager` so closing `AIStudioSheet`
    /// never interrupts copying or CoreML compilation.
    func startImportLocalFolder(
        packId: String,
        sourceDir: URL,
        appState: AppState? = nil,
        onFinished: (@MainActor (Result<Void, Error>) -> Void)? = nil
    ) {
        guard !downloadProgress.isActive else { return }
        localImportTask?.cancel()
        localImportTask = Task { @MainActor [weak self, weak appState] in
            guard let self else { return }
            defer { self.localImportTask = nil }
            do {
                try await self.importLocalFolder(
                    packId: packId,
                    sourceDir: sourceDir,
                    onOpenUI: { [weak appState] in
                        appState?.openAIStudio(tab: .models)
                    }
                )
                onFinished?(.success(()))
                if let appState, !appState.showAIStudioSheet {
                    let packName = Self.spec(for: packId)?.name ?? packId
                    appState.showToast(
                        TroveL10n.f("ai.model.import_done_toast", fallback: "本地 AI 模型「%@」已导入并编译就绪", packName),
                        severity: .success
                    )
                }
            } catch {
                self.downloadProgress.error = error.localizedDescription
                self.downloadProgress.stage = .failed
                self.downloadProgress.phase = TroveL10n.t("aimodel.s2.phase.import_failed", fallback: "导入失败")
                onFinished?(.failure(error))
                if let appState, !appState.showAIStudioSheet {
                    appState.showToast(
                        TroveL10n.f("ai.model.import_failed_toast", fallback: "本地 AI 模型导入失败：%@", error.localizedDescription),
                        severity: .warning
                    )
                }
            }
        }
    }

    func importLocalFolder(
        packId: String,
        sourceDir: URL,
        onOpenUI: (@MainActor () -> Void)? = nil
    ) async throws {
        guard let spec = Self.spec(for: packId) else {
            throw NSError(
                domain: "AIModelManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: TroveL10n.t("aimodel.s2.err.unknown_pack", fallback: "未知模型包")]
            )
        }
        downloadProgress = AIModelDownloadProgress(
            isActive: true,
            packId: packId,
            stage: .importing,
            phase: TroveL10n.t("aimodel.s2.phase.importing", fallback: "正在导入本地模型…"),
            currentFile: sourceDir.lastPathComponent
        )
        let taskId = "ai.model.import.\(packId)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .modelDownload,
            title: TroveL10n.t("task.model_import", fallback: "导入并编译本地 AI 模型"),
            detail: spec.displayName,
            total: 0,
            canCancel: false,
            onOpenUI: onOpenUI
        )
        defer {
            TroveBackgroundScheduler.shared.finishTask(id: taskId)
            downloadProgress.isActive = false
            refreshStatus()
        }

        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let raw = Self.rawDir(packId)
            try fm.createDirectory(at: raw, withIntermediateDirectories: true)

            let srcExt = sourceDir.pathExtension.lowercased()
            if srcExt == "mlpackage" || srcExt == "mlmodelc" {
                let dst = raw.appendingPathComponent(sourceDir.lastPathComponent)
                if fm.fileExists(atPath: dst.path) {
                    try fm.removeItem(at: dst)
                }
                try fm.copyItem(at: sourceDir, to: dst)
            } else {
                let items = try fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: nil)
                for src in items {
                    if spec.isWeMM {
                        guard spec.files.contains(where: { $0.localRelPath == src.lastPathComponent }) else { continue }
                        guard try src.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                            throw CocoaError(.fileReadUnsupportedScheme)
                        }
                    }
                    let dst = raw.appendingPathComponent(src.lastPathComponent)
                    if fm.fileExists(atPath: dst.path) {
                        try fm.removeItem(at: dst)
                    }
                    try fm.copyItem(at: src, to: dst)
                }
            }
            try Self.extractAndCompile(spec: spec)
        }.value

        switch spec.capability {
        case .face:
            activeFacePackId = spec.id
        case .semantic:
            activeSemanticPackId = spec.id
        case .vlm:
            activeVLMPackId = spec.id
            onVLMPackMutated?()
        case .textEmbed, .speech, .audio, .runtime:
            onExtendedPackMutated?(spec.capability, spec.id)
        }
    }

    func deletePack(_ packId: String) {
        let spec = Self.spec(for: packId)
        do {
            let root = Self.packRootDir(packId)
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        } catch {
            fputs("[AIModelManager] deletePack failed for \(packId): \(error.localizedDescription)\n", stderr)
        }
        refreshStatus()
        guard let spec else { return }
        switch spec.capability {
        case .face:
            if activeFacePackId == packId {
                if Self.faceAuraFaceId != packId && readyPackIds.contains(Self.faceAuraFaceId) {
                    activeFacePackId = Self.faceAuraFaceId
                } else if let optimal = Self.allPacks.first(where: {
                    $0.capability == .face && $0.id != packId && $0.isOptimalForCurrentHost && readyPackIds.contains($0.id)
                }) {
                    activeFacePackId = optimal.id
                } else if let fallback = Self.allPacks.first(where: {
                    $0.capability == .face && $0.id != packId && $0.isSupportedOnCurrentHost && readyPackIds.contains($0.id)
                }) {
                    activeFacePackId = fallback.id
                } else {
                    activeFacePackId = Self.faceAuraFaceId
                }
            }
        case .semantic:
            if activeSemanticPackId == packId {
                if let fallback = Self.allPacks.first(where: { $0.capability == .semantic && $0.id != packId && readyPackIds.contains($0.id) }) {
                    activeSemanticPackId = fallback.id
                } else {
                    activeSemanticPackId = Self.semanticSigLIP2Id
                }
            }
        case .vlm:
            if activeVLMPackId == packId {
                activeVLMPackId = Self.vlmFastVLM05BId
            }
            onVLMPackMutated?()
        case .textEmbed, .speech, .audio, .runtime:
            onExtendedPackMutated?(spec.capability, packId)
        }
    }

    // MARK: - Download (HTTP Range Resume + SHA-256), Zip-Slip Guard, Compile & Raw Cleanup

    nonisolated static func installPackAsync(
        spec: AIModelPackSpec,
        mirror: AIModelMirror,
        customBase: String,
        onProgress: @escaping @Sendable (AIModelDownloadProgress) async -> Void
    ) async throws {
        guard spec.isSupportedOnCurrentHost else {
            throw NSError(
                domain: "AIModelManager",
                code: 11,
                userInfo: [
                    NSLocalizedDescriptionKey: spec.compatibilityNote
                        ?? TroveL10n.t("aimodel.s2.err.host_unsupported", fallback: TroveL10n.isEnglish ? "This model is not supported on this Mac." : "当前 Mac 不支持此模型包。")
                ]
            )
        }
        if let hint = spec.preparationHint {
            throw NSError(domain: "AIModelManager", code: 12, userInfo: [NSLocalizedDescriptionKey: hint])
        }
        let fm = FileManager.default
        let raw = rawDir(spec.id)
        try fm.createDirectory(at: raw, withIntermediateDirectories: true)

        let totalExpected = Int64(spec.approxSizeMB) * 1_000_000
        var accumulatedDone: Int64 = 0
        let bases = candidateBases(mirror: mirror, custom: customBase)
        guard !bases.isEmpty else {
            throw NSError(
                domain: "AIModelManager",
                code: 10,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.t(
                        "aimodel.s2.err.custom_mirror_https",
                        fallback: "安全拦截：自定义镜像地址必须使用 HTTPS（仅本地开发测试允许 http://127.0.0.1 / localhost）"
                    )
                ]
            )
        }
        var verifiedHashes: [String: String] = [:]

        for fileSpec in spec.files {
            try Task.checkCancellation()
            let dest = raw.appendingPathComponent(fileSpec.localRelPath)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let pinnedExpected = fileSpec.sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let hasPinnedSHA = !(pinnedExpected?.isEmpty ?? true)

            if let attrs = try? fm.attributesOfItem(atPath: dest.path),
               let curSz = attrs[.size] as? Int64,
               curSz >= fileSpec.minBytes,
               !looksCorruptedOrLFS(url: dest)
            {
                let digest = try? sha256Hex(of: dest)
                let hashOK: Bool = {
                    if let expected = pinnedExpected, !expected.isEmpty {
                        return digest == expected
                    }
                    return digest != nil
                }()
                if hashOK, let digest {
                    verifiedHashes[fileSpec.localRelPath] = digest
                    accumulatedDone += curSz
                    await onProgress(AIModelDownloadProgress(
                        isActive: true,
                        packId: spec.id,
                        stage: .verifying,
                        phase: hasPinnedSHA
                            ? TroveL10n.t("aimodel.s2.phase.verify_existing_sha", fallback: "校验已有文件 (SHA-256)")
                            : TroveL10n.t("aimodel.s2.phase.verify_existing_integrity", fallback: "校验已有文件完整性并记录 SHA-256"),
                        currentFile: dest.lastPathComponent,
                        downloadedBytes: accumulatedDone,
                        totalBytes: max(totalExpected, accumulatedDone),
                        speedMBps: 0,
                        resumedFromBytes: 0,
                        sha256Verified: hasPinnedSHA
                    ))
                    continue
                } else {
                    try? fm.removeItem(at: dest)
                }
            }

            var lastErr: Error?
            var succeeded = false
            var hitOfflineError = false
            for base in bases {
                // Try system proxy (Clash/Surge/VPN) FIRST (`directMode = false`), falling back to direct only if proxy fails.
                for directMode in [false, true] {
                    try Task.checkCancellation()
                    let rev = spec.revision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "main" : spec.revision
                    let urlStr = "\(base)/\(spec.repoId)/resolve/\(rev)/\(fileSpec.remotePath)"
                    guard let url = URL(string: urlStr) else { continue }
                    let isLoopback = (url.host == "127.0.0.1" || url.host == "localhost" || url.host == "::1")
                    if directMode && isLoopback {
                        continue
                    }
                    let baseDone = accumulatedDone
                    let existingPartBytes = fileSize(dest.appendingPathExtension("part"))
                    do {
                        let (gotBytes, digest) = try await downloadSingleFileResumable(
                            url: url,
                            dest: dest,
                            minBytes: fileSpec.minBytes,
                            expectedSHA256: fileSpec.sha256,
                            bypassProxy: directMode,
                            computeDigest: true
                        ) { partial, fileTotal, speed in
                            let fileExpected = max(partial, fileTotal)
                            await onProgress(AIModelDownloadProgress(
                                isActive: true,
                                packId: spec.id,
                                stage: existingPartBytes > 0 ? .resuming : .downloading,
                                phase: existingPartBytes > 0
                                    ? TroveL10n.t("aimodel.s2.phase.resuming_weights", fallback: "正在断点续传模型权重")
                                    : TroveL10n.t("aimodel.s2.phase.downloading_weights", fallback: "正在下载模型权重"),
                                currentFile: dest.lastPathComponent,
                                downloadedBytes: baseDone + partial,
                                totalBytes: max(totalExpected, baseDone + fileExpected),
                                speedMBps: speed,
                                resumedFromBytes: existingPartBytes,
                                sha256Verified: false
                            ))
                        }
                        if let digest {
                            verifiedHashes[fileSpec.localRelPath] = digest
                        }
                        accumulatedDone += gotBytes
                        succeeded = true
                        break
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        lastErr = error
                        if isHardOfflineNetworkError(error) {
                            hitOfflineError = true
                            break
                        }
                    }
                }
                if succeeded || hitOfflineError { break }
            }

            if !succeeded {
                if hitOfflineError {
                    throw NSError(
                        domain: "AIModelManager",
                        code: NSURLErrorNotConnectedToInternet,
                        userInfo: [
                            NSLocalizedDescriptionKey: TroveL10n.t(
                                "aimodel.s2.err.offline",
                                fallback: "当前设备处于离线状态，无法下载模型。请检查网络连接后重试，或点按「⋯ → 本地导入…」离线导入模型目录。"
                            )
                        ]
                    )
                }
                throw lastErr ?? NSError(
                    domain: "AIModelManager",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.f("aimodel.s2.err.download_failed", fallback: "下载失败：%@", fileSpec.localRelPath)
                    ]
                )
            }
        }

        try Task.checkCancellation()
        let compilingCoreMLPhase: String = {
            #if arch(x86_64)
            return TroveL10n.t(
                "aimodel.s2.phase.compiling_coreml_mac",
                fallback: TroveL10n.isEnglish ? "Compiling CoreML model for this Mac…" : "正在为本机编译 CoreML 模型…"
            )
            #else
            return TroveL10n.t("aimodel.s2.phase.compiling_coreml", fallback: "正在为 Apple Neural Engine 编译 CoreML 模型…")
            #endif
        }()
        await onProgress(AIModelDownloadProgress(
            isActive: true,
            packId: spec.id,
            stage: .compiling,
            phase: spec.isWeMM ? TroveL10n.t("wemm.install", fallback: "正在安装本地 WeMM 权重…") : spec.capability == .runtime
                ? TroveL10n.t("aimodel.s2.phase.deploying_runtime", fallback: "正在校验并部署沙箱运行时…")
                : compilingCoreMLPhase,
            currentFile: spec.name,
            downloadedBytes: totalExpected,
            totalBytes: totalExpected,
            speedMBps: 0
        ))
        try extractAndCompile(spec: spec, verifiedHashes: verifiedHashes)

        await onProgress(AIModelDownloadProgress(
            isActive: true,
            packId: spec.id,
            stage: .cleaning,
            phase: TroveL10n.t("aimodel.s2.phase.cleaning", fallback: "正在清理临时权重缓存…"),
            currentFile: spec.name,
            downloadedBytes: totalExpected,
            totalBytes: totalExpected,
            speedMBps: 0
        ))
    }

    nonisolated private static func isHardOfflineNetworkError(_ error: Error) -> Bool {
        let nsErr = error as NSError
        guard nsErr.domain == NSURLErrorDomain else { return false }
        return nsErr.code == NSURLErrorNotConnectedToInternet
            || nsErr.code == NSURLErrorDataNotAllowed
            || nsErr.code == NSURLErrorInternationalRoamingOff
    }

    nonisolated private static func prefersMainlandChinaMirror() -> Bool {
        if let regionCode = Locale.current.region?.identifier.uppercased(), regionCode == "CN" {
            return true
        }
        if let lang = Locale.preferredLanguages.first?.lowercased(),
           lang.hasPrefix("zh-hans") || lang == "zh-cn"
        {
            return true
        }
        return false
    }

    nonisolated private static func candidateBases(mirror: AIModelMirror, custom: String) -> [String] {
        switch mirror {
        case .auto:
            // Region-aware routing: international users hit official Hugging Face first;
            // Mainland China / zh-Hans users hit hf-mirror first with automatic fallback.
            if prefersMainlandChinaMirror() {
                return ["https://hf-mirror.com", "https://huggingface.co"]
            }
            return ["https://huggingface.co", "https://hf-mirror.com"]
        case .hfMirror:
            return ["https://hf-mirror.com"]
        case .huggingFace:
            return ["https://huggingface.co"]
        case .custom:
            let trimmed = custom.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
            if trimmed.isEmpty {
                return prefersMainlandChinaMirror() ? ["https://hf-mirror.com"] : ["https://huggingface.co"]
            }
            guard isAllowedMirrorBaseURL(trimmed) else {
                return []
            }
            return [trimmed]
        }
    }

    /// Computes the streaming lowercase hex SHA-256 digest of a file on disk using constant ~1 MiB RAM.
    nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
        try AICoreMLSupport.sha256Hex(ofFileAt: fileURL)
    }

    nonisolated private static func fileSize(_ url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sz = attrs[.size] as? Int64,
              sz > 0
        else { return 0 }
        return sz
    }

    private enum ResumableTransferOutcome: Sendable {
        case completed(Int64)
        case alreadyComplete(Int64)
        case rangeNotSatisfiable
    }

    /// Streaming HTTP Range resumable downloader writing directly to `.part` on disk so interrupted
    /// transfers resume cleanly on retry without re-downloading previously transferred bytes.
    private final class ResumableDataDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let partURL: URL
        let requestedOffset: Int64
        let onProgress: @Sendable (Int64, Int64, Double) -> Void

        private let lock = NSLock()
        private let startTime = CFAbsoluteTimeGetCurrent()
        private var lastEmit: CFAbsoluteTime = 0
        private var fileHandle: FileHandle?
        private var baseOffset: Int64 = 0
        private var writtenBytes: Int64 = 0
        private var expectedTotal: Int64 = 0
        private var continuation: CheckedContinuation<ResumableTransferOutcome, Error>?
        private var pendingResult: Result<ResumableTransferOutcome, Error>?
        private var finished = false

        init(
            partURL: URL,
            requestedOffset: Int64,
            onProgress: @escaping @Sendable (Int64, Int64, Double) -> Void
        ) {
            self.partURL = partURL
            self.requestedOffset = max(0, requestedOffset)
            self.onProgress = onProgress
        }

        func wait(task: URLSessionDataTask) async throws -> ResumableTransferOutcome {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    let immediate: Result<ResumableTransferOutcome, Error>? = lock.withLock {
                        if let res = pendingResult {
                            pendingResult = nil
                            return res
                        }
                        if Task.isCancelled {
                            finished = true
                            closeHandleLocked()
                            return .failure(CancellationError())
                        }
                        continuation = cont
                        return nil
                    }
                    if let immediate {
                        task.cancel()
                        cont.resume(with: immediate)
                    } else {
                        task.resume()
                    }
                }
            } onCancel: {
                task.cancel()
                self.finish(with: .failure(CancellationError()))
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            let origScheme = task.originalRequest?.url?.scheme?.lowercased()
            let nextScheme = request.url?.scheme?.lowercased()
            // Fail-closed: block HTTPS -> HTTP protocol downgrades and any non-HTTP(S) redirects.
            guard nextScheme == "https" || (nextScheme == "http" && origScheme != "https") else {
                completionHandler(nil)
                return
            }
            var nextReq = request
            if requestedOffset > 0, nextReq.value(forHTTPHeaderField: "Range") == nil {
                nextReq.setValue("bytes=\(requestedOffset)-", forHTTPHeaderField: "Range")
            }
            completionHandler(nextReq)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(with: .failure(NSError(
                    domain: "AIModelManager",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: TroveL10n.t("aimodel.s2.err.invalid_http", fallback: "无效的 HTTP 响应")]
                )))
                return
            }

            let status = http.statusCode
            let crHeader = http.value(forHTTPHeaderField: "Content-Range")
            let cr = Self.parseContentRange(crHeader)
            let fm = FileManager.default

            switch status {
            case 206:
                do {
                    try lock.withLock {
                        if finished { return }
                        if requestedOffset > 0 && (cr.start == nil || cr.start == requestedOffset) {
                            if !fm.fileExists(atPath: partURL.path) {
                                fm.createFile(atPath: partURL.path, contents: nil)
                            }
                            let fh = try FileHandle(forUpdating: partURL)
                            let endPos = try fh.seekToEnd()
                            if Int64(endPos) != requestedOffset {
                                try fh.truncate(atOffset: UInt64(requestedOffset))
                                _ = try fh.seekToEnd()
                            }
                            fileHandle = fh
                            baseOffset = requestedOffset
                            writtenBytes = requestedOffset
                            if let total = cr.total, total > 0 {
                                expectedTotal = total
                            } else if response.expectedContentLength > 0 {
                                expectedTotal = requestedOffset + response.expectedContentLength
                            } else {
                                expectedTotal = 0
                            }
                        } else if cr.start == nil || cr.start == 0 {
                            try openTruncatedHandleLocked(fm: fm)
                            expectedTotal = cr.total ?? max(0, response.expectedContentLength)
                        } else {
                            throw NSError(
                                domain: "AIModelManager",
                                code: 206,
                                userInfo: [
                                    NSLocalizedDescriptionKey: TroveL10n.f(
                                        "aimodel.s2.err.content_range_mismatch",
                                        fallback: "服务器返回不匹配的 Content-Range（%@）",
                                        crHeader ?? ""
                                    )
                                ]
                            )
                        }
                    }
                    completionHandler(.allow)
                } catch {
                    completionHandler(.cancel)
                    finish(with: .failure(error))
                }

            case 200:
                // Server ignored Range or offset was 0: always overwrite from byte 0 to prevent dirty concatenation.
                do {
                    try lock.withLock {
                        if finished { return }
                        try openTruncatedHandleLocked(fm: fm)
                        expectedTotal = max(0, response.expectedContentLength)
                    }
                    completionHandler(.allow)
                } catch {
                    completionHandler(.cancel)
                    finish(with: .failure(error))
                }

            case 416:
                completionHandler(.cancel)
                if requestedOffset > 0, let total = cr.total, total == requestedOffset {
                    finish(with: .success(.alreadyComplete(requestedOffset)))
                } else {
                    finish(with: .success(.rangeNotSatisfiable))
                }

            default:
                completionHandler(.cancel)
                finish(with: .failure(NSError(
                    domain: "AIModelManager",
                    code: status,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(status): \(dataTask.originalRequest?.url?.lastPathComponent ?? "")"]
                )))
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            var emitSnapshot: (Int64, Int64, Double)? = nil
            var writeError: Error? = nil

            lock.withLock {
                guard !finished, let fh = fileHandle else { return }
                do {
                    try fh.write(contentsOf: data)
                    writtenBytes += Int64(data.count)
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastEmit >= 0.12 {
                        lastEmit = now
                        let dt = max(0.05, now - startTime)
                        let sessionBytes = max(0, writtenBytes - baseOffset)
                        let mbps = Double(sessionBytes) / (1024.0 * 1024.0) / dt
                        emitSnapshot = (writtenBytes, expectedTotal, mbps)
                    }
                } catch {
                    writeError = error
                }
            }

            if let writeError {
                dataTask.cancel()
                finish(with: .failure(writeError))
            } else if let (w, tot, mbps) = emitSnapshot {
                onProgress(w, tot, mbps)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let outcome: Result<ResumableTransferOutcome, Error> = lock.withLock {
                closeHandleLocked()
                if let error {
                    if (error as NSError).code == NSURLErrorCancelled {
                        return .failure(CancellationError())
                    }
                    return .failure(error)
                }
                // Detect mid-stream TCP FIN truncation and keep `.part` intact for Range resume.
                if expectedTotal > 0 && writtenBytes < expectedTotal {
                    return .failure(NSError(
                        domain: NSURLErrorDomain,
                        code: NSURLErrorNetworkConnectionLost,
                        userInfo: [
                            NSLocalizedDescriptionKey: TroveL10n.f(
                                "aimodel.s2.err.connection_interrupted",
                                fallback: "下载连接中断，已保留断点缓存（%lld/%lld 字节）",
                                writtenBytes,
                                expectedTotal
                            )
                        ]
                    ))
                }
                return .success(.completed(writtenBytes))
            }
            finish(with: outcome)
        }

        private func openTruncatedHandleLocked(fm: FileManager) throws {
            closeHandleLocked()
            if !fm.fileExists(atPath: partURL.path) {
                fm.createFile(atPath: partURL.path, contents: nil)
            }
            let fh = try FileHandle(forWritingTo: partURL)
            try fh.truncate(atOffset: 0)
            fileHandle = fh
            baseOffset = 0
            writtenBytes = 0
        }

        private func closeHandleLocked() {
            if let fh = fileHandle {
                try? fh.synchronize()
                try? fh.close()
                fileHandle = nil
            }
        }

        private func finish(with result: Result<ResumableTransferOutcome, Error>) {
            let cont: CheckedContinuation<ResumableTransferOutcome, Error>? = lock.withLock {
                closeHandleLocked()
                if finished { return nil }
                finished = true
                if let c = continuation {
                    continuation = nil
                    return c
                }
                pendingResult = result
                return nil
            }
            cont?.resume(with: result)
        }

        private static func parseContentRange(_ header: String?) -> (start: Int64?, end: Int64?, total: Int64?) {
            guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return (nil, nil, nil)
            }
            let body: String
            if raw.lowercased().hasPrefix("bytes ") {
                body = String(raw.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                body = raw
            }
            let parts = body.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return (nil, nil, nil) }
            let rangePart = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let totalPart = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let total = (totalPart == "*") ? nil : Int64(totalPart)
            if rangePart == "*" {
                return (nil, nil, total)
            }
            let bounds = rangePart.split(separator: "-", maxSplits: 1).map(String.init)
            guard bounds.count == 2 else { return (nil, nil, total) }
            return (Int64(bounds[0]), Int64(bounds[1]), total)
        }
    }

    /// Downloads `url` into `dest` using a persistent `.part` file with HTTP `Range` byte-level
    /// resumption (`206 Partial Content` append, `200 OK` safe truncate/overwrite, `416` recovery),
    /// TCP FIN truncation detection, redirect `Range` preservation, loopback proxy bypass, and
    /// optional streaming SHA-256 verification.
    nonisolated static func downloadSingleFile(
        url: URL,
        dest: URL,
        minBytes: Int64 = 1,
        expectedSHA256: String? = nil,
        bypassProxy: Bool = false,
        onChunk: @escaping @Sendable (Int64, Int64, Double) async -> Void = { _, _, _ in }
    ) async throws -> Int64 {
        let result = try await downloadSingleFileResumable(
            url: url,
            dest: dest,
            minBytes: minBytes,
            expectedSHA256: expectedSHA256,
            bypassProxy: bypassProxy,
            computeDigest: false,
            onChunk: onChunk
        )
        return result.bytes
    }

    nonisolated private static func downloadSingleFileResumable(
        url: URL,
        dest: URL,
        minBytes: Int64,
        expectedSHA256: String?,
        bypassProxy: Bool,
        computeDigest: Bool,
        onChunk: @escaping @Sendable (Int64, Int64, Double) async -> Void
    ) async throws -> (bytes: Int64, sha256: String?) {
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partURL = dest.appendingPathExtension("part")

        var attempt = 0
        var finalBytes: Int64 = 0

        while true {
            try Task.checkCancellation()
            var existingOffset = fileSize(partURL)
            if existingOffset >= 16 && looksCorruptedOrLFS(url: partURL) {
                try? fm.removeItem(at: partURL)
                existingOffset = 0
            }

            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 3600
            cfg.waitsForConnectivity = false
            let isLoopback = (url.host == "127.0.0.1" || url.host == "localhost" || url.host == "::1")
            if bypassProxy || isLoopback {
                cfg.connectionProxyDictionary = [:]
            }

            let delegate = ResumableDataDelegate(
                partURL: partURL,
                requestedOffset: existingOffset
            ) { written, total, mbps in
                Task {
                    await onChunk(written, total, mbps)
                }
            }
            let delegateQueue = OperationQueue()
            delegateQueue.name = "com.trove.ai.download.delegate"
            delegateQueue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: delegateQueue)

            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.setValue("Trove-Native/\(AICoreMLSupport.appVersionString)", forHTTPHeaderField: "User-Agent")
            if existingOffset > 0 {
                req.setValue("bytes=\(existingOffset)-", forHTTPHeaderField: "Range")
            }

            let task = session.dataTask(with: req)
            let outcome: ResumableTransferOutcome
            do {
                outcome = try await delegate.wait(task: task)
                session.finishTasksAndInvalidate()
            } catch {
                session.invalidateAndCancel()
                throw error
            }

            switch outcome {
            case .completed(let bytes), .alreadyComplete(let bytes):
                finalBytes = bytes
            case .rangeNotSatisfiable:
                let partSz = fileSize(partURL)
                if existingOffset > 0,
                   partSz >= minBytes,
                   !looksCorruptedOrLFS(url: partURL),
                   let expected = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   !expected.isEmpty,
                   (try? sha256Hex(of: partURL)) == expected
                {
                    finalBytes = partSz
                    break
                }
                try? fm.removeItem(at: partURL)
                if attempt == 0 {
                    attempt += 1
                    continue
                }
                throw NSError(
                    domain: "AIModelManager",
                    code: 416,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.f(
                            "aimodel.s2.err.http_416",
                            fallback: "%@ 断点范围无效（HTTP 416），请重试",
                            dest.lastPathComponent
                        )
                    ]
                )
            }
            break
        }

        let actualSize = fileSize(partURL)
        let written = max(finalBytes, actualSize)

        guard written >= minBytes, !looksCorruptedOrLFS(url: partURL) else {
            try? fm.removeItem(at: partURL)
            throw NSError(
                domain: "AIModelManager",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.f(
                        "aimodel.s2.err.lfs_or_corrupt",
                        fallback: "%@ 校验失败（体积 %lld 字节，疑似 Git LFS 指针或错误页面）",
                        dest.lastPathComponent,
                        written
                    )
                ]
            )
        }

        let normalizedExpected = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let needSHA = computeDigest || (normalizedExpected != nil && !(normalizedExpected?.isEmpty ?? true))
        let computedDigest: String? = needSHA ? try sha256Hex(of: partURL) : nil
        if let expected = normalizedExpected, !expected.isEmpty, let actualHex = computedDigest, actualHex != expected {
            try? fm.removeItem(at: partURL)
            throw NSError(
                domain: "AIModelManager",
                code: 8,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.f(
                        "aimodel.s2.err.sha256_mismatch",
                        fallback: "%@ SHA-256 校验不匹配（预期 %@…，实际 %@…），已清理损坏文件",
                        dest.lastPathComponent,
                        String(expected.prefix(12)),
                        String(actualHex.prefix(12))
                    )
                ]
            )
        }

        if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
        }
        try fm.moveItem(at: partURL, to: dest)
        await onChunk(written, written, 0)
        return (written, computedDigest)
    }

    nonisolated private static func looksCorruptedOrLFS(url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return true }
        defer { try? fh.close() }
        let head = (try? fh.read(upToCount: 256)) ?? Data()
        if head.isEmpty { return true }
        if let str = String(data: head, encoding: .utf8) {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.hasPrefix("version https://git-lfs.github.com")
                || trimmed.hasPrefix("<!doctype html")
                || trimmed.hasPrefix("<html")
            {
                return true
            }
        }
        return false
    }

    // MARK: - Zip-Slip & Path Traversal Protection

    /// Inspects archive member names before extraction, blocking absolute paths, `..` traversal,
    /// NUL bytes, backslash traversal, and any path escaping `extractRoot`.
    nonisolated static func validateArchiveEntries(_ entries: [String], extractRoot: URL) throws {
        let canonicalRoot = extractRoot.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : (canonicalRoot + "/")

        for rawEntry in entries {
            let entry = rawEntry.trimmingCharacters(in: .newlines)
            if entry.isEmpty { continue }
            if entry.contains("\0") || entry.hasPrefix("/") || entry.hasPrefix("\\") || entry.contains("\\") {
                throw NSError(
                    domain: "AIModelManager",
                    code: 9,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.f(
                            "aimodel.s2.err.archive_abs_path",
                            fallback: "安全拦截：压缩包包含非法绝对路径或反斜杠条目（%@）",
                            entry
                        )
                    ]
                )
            }
            let components = entry.split(separator: "/", omittingEmptySubsequences: false)
            if components.contains("..") {
                throw NSError(
                    domain: "AIModelManager",
                    code: 9,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.f(
                            "aimodel.s2.err.archive_traversal",
                            fallback: "安全拦截：压缩包包含路径穿越条目（%@）",
                            entry
                        )
                    ]
                )
            }
            let candidate = extractRoot.appendingPathComponent(entry).standardizedFileURL.path
            if candidate != canonicalRoot && !candidate.hasPrefix(rootPrefix) {
                throw NSError(
                    domain: "AIModelManager",
                    code: 9,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.f(
                            "aimodel.s2.err.archive_escape",
                            fallback: "安全拦截：压缩包条目越出目标目录边界（%@）",
                            entry
                        )
                    ]
                )
            }
        }
    }

    /// Post-extraction symlink & realpath boundary verification: ensures no symlink inside `dir`
    /// points outside `dir`.
    nonisolated private static func verifyExtractedTreeInsideBoundary(dir: URL) throws {
        let fm = FileManager.default
        let canonicalRoot = dir.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : (canonicalRoot + "/")
        guard let en = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else { return }

        for case let u as URL in en {
            let resolved = u.resolvingSymlinksInPath().standardizedFileURL.path
            if resolved != canonicalRoot && !resolved.hasPrefix(rootPrefix) {
                throw NSError(
                    domain: "AIModelManager",
                    code: 9,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.f(
                            "aimodel.s2.err.archive_symlink_escape",
                            fallback: "安全拦截：解压结果包含越界符号链接（%@）",
                            u.lastPathComponent
                        )
                    ]
                )
            }
        }
    }

    /// Pre-extraction entry-type inspection (`tar -tvf` / `tar -tvzf`): rejects symlinks (`l`),
    /// hardlinks (`h`), device nodes, and FIFOs BEFORE any archive member is written to disk.
    nonisolated static func validateArchiveEntryTypes(_ verboseLines: [String]) throws {
        for rawLine in verboseLines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = line.first else { continue }
            if first != "-" && first != "d" {
                throw NSError(
                    domain: "AIModelManager",
                    code: 9,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.f(
                            "aimodel.s2.err.archive_forbidden_entry",
                            fallback: "安全拦截：压缩包包含禁止的符号链接/硬链接或特殊条目（%@）",
                            String(line.prefix(120))
                        )
                    ]
                )
            }
        }
    }

    nonisolated private static func listArchiveEntries(executable: String, arguments: [String]) throws -> [String] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        let outData = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw NSError(
                domain: "AIModelManager",
                code: 9,
                userInfo: [
                    NSLocalizedDescriptionKey: TroveL10n.f(
                        "aimodel.s2.err.archive_inspect_failed",
                        fallback: "无法预检压缩包目录结构（退出码 %lld）",
                        Int(proc.terminationStatus)
                    )
                ]
            )
        }
        let text = String(data: outData, encoding: .utf8) ?? ""
        return text.components(separatedBy: .newlines).filter { !$0.isEmpty }
    }

    nonisolated static func extractAndCompile(
        spec: AIModelPackSpec,
        verifiedHashes: [String: String] = [:]
    ) throws {
        let fm = FileManager.default
        let raw = rawDir(spec.id)
        if spec.isWeMM {
            try deployWeMM(spec, hashes: verifiedHashes)
            return
        }
        let compDir = compiledDir(spec.id)
        try fm.createDirectory(at: compDir, withIntermediateDirectories: true)

        switch spec.extractKind {
        case .directFiles:
            break
        case .tarGz:
            for f in spec.files where f.localRelPath.hasSuffix(".tar.gz") {
                let archive = raw.appendingPathComponent(f.localRelPath)
                if archive.isFilePresent {
                    let verboseEntries = try listArchiveEntries(executable: "/usr/bin/tar", arguments: ["-tvzf", archive.path])
                    try validateArchiveEntryTypes(verboseEntries)
                    let entries = try listArchiveEntries(executable: "/usr/bin/tar", arguments: ["-tzf", archive.path])
                    try validateArchiveEntries(entries, extractRoot: raw)

                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                    proc.arguments = ["-xzf", archive.path, "-C", raw.path]
                    proc.standardOutput = FileHandle.nullDevice
                    proc.standardError = FileHandle.nullDevice
                    try proc.run()
                    proc.waitUntilExit()
                    guard proc.terminationStatus == 0 else {
                        throw NSError(
                            domain: "AIModelManager",
                            code: 5,
                            userInfo: [NSLocalizedDescriptionKey: TroveL10n.t("aimodel.s2.err.extract_targz_failed", fallback: "解压 tar.gz 失败")]
                        )
                    }
                    try verifyExtractedTreeInsideBoundary(dir: raw)
                }
            }
        case .zip:
            for f in spec.files where f.localRelPath.hasSuffix(".zip") {
                let archive = raw.appendingPathComponent(f.localRelPath)
                if archive.isFilePresent {
                    // Use `tar -tvf` + `tar -tf` (libarchive supports zip natively on macOS) to reject symlinks/hardlinks & traversal pre-extraction.
                    let verboseEntries = try listArchiveEntries(executable: "/usr/bin/tar", arguments: ["-tvf", archive.path])
                    try validateArchiveEntryTypes(verboseEntries)
                    let entries = try listArchiveEntries(executable: "/usr/bin/tar", arguments: ["-tf", archive.path])
                    try validateArchiveEntries(entries, extractRoot: raw)

                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    proc.arguments = ["-xk", archive.path, raw.path]
                    proc.standardOutput = FileHandle.nullDevice
                    proc.standardError = FileHandle.nullDevice
                    try proc.run()
                    proc.waitUntilExit()
                    guard proc.terminationStatus == 0 else {
                        throw NSError(
                            domain: "AIModelManager",
                            code: 6,
                            userInfo: [NSLocalizedDescriptionKey: TroveL10n.t("aimodel.s2.err.extract_zip_failed", fallback: "解压 zip 失败")]
                        )
                    }
                    try verifyExtractedTreeInsideBoundary(dir: raw)
                }
            }
        }

        // Preserve lightweight runtime config/tokenizer assets into `compiled/` before cleaning `raw/`.
        preserveMetadataToCompiled(packId: spec.id)

        if spec.capability == .runtime && spec.compiledTargets.isEmpty {
            try deployRuntimeFilesToCompiled(spec: spec)
        }

        let sortedTargets = spec.compiledTargets.sorted { $0.key < $1.key }
        var claimedModelPaths = Set<String>()
        for (key, targetRel) in sortedTargets {
            let destCompiled = compiledModelURL(packId: spec.id, key: key)
            let srcModel = resolveModelSource(
                in: raw,
                targetKey: key,
                preferredRel: targetRel,
                totalTargetCount: sortedTargets.count,
                excluding: claimedModelPaths
            )
            guard let srcModel else {
                throw NSError(
                    domain: "AIModelManager",
                    code: 7,
                    userInfo: [
                        NSLocalizedDescriptionKey: TroveL10n.f(
                            "aimodel.s2.err.missing_coreml_target",
                            fallback: "未找到「%@」对应的 CoreML 模型文件（期望 %@ 或 %@.mlmodelc）",
                            key,
                            targetRel,
                            key
                        )
                    ]
                )
            }
            claimedModelPaths.insert(srcModel.standardizedFileURL.path)
            let stage = compDir.appendingPathComponent(UUID().uuidString + ".mlmodelc")
            defer { try? fm.removeItem(at: stage) }
            if srcModel.pathExtension.lowercased() == "mlmodelc" {
                var isDir: ObjCBool = false
                let contents = (try? fm.contentsOfDirectory(atPath: srcModel.path)) ?? []
                guard fm.fileExists(atPath: srcModel.path, isDirectory: &isDir),
                      isDir.boolValue,
                      !contents.isEmpty
                else {
                    throw NSError(
                        domain: "AIModelManager",
                        code: 7,
                        userInfo: [
                            NSLocalizedDescriptionKey: TroveL10n.f(
                                "aimodel.s2.err.invalid_mlmodelc",
                                fallback: "预编译 CoreML 目录无效或为空：%@",
                                srcModel.lastPathComponent
                            )
                        ]
                    )
                }
                try fm.copyItem(at: srcModel, to: stage)
            } else {
                let tempCompiled = try MLModel.compileModel(at: srcModel)
                try fm.moveItem(at: tempCompiled, to: stage)
            }
            if spec.id == faceKPRPEId {
                let model = try AICoreMLSupport.loadCompiledMLModel(at: stage)
                try FaceCoreMLRuntime.validateKPRPE(model.modelDescription)
            }
            if fm.fileExists(atPath: destCompiled.path) {
                _ = try fm.replaceItemAt(destCompiled, withItemAt: stage)
            } else {
                try fm.moveItem(at: stage, to: destCompiled)
            }
        }

        if !verifiedHashes.isEmpty {
            let manifest = AIModelIntegrityManifest(
                version: 1,
                packId: spec.id,
                installedAt: Date().timeIntervalSince1970,
                fileHashes: verifiedHashes
            )
            try? AICoreMLSupport.writeAtomicJSON(manifest, to: compDir.appendingPathComponent("integrity.json"))
        }

        // Compile succeeded: immediately remove bulky raw weights & archives (~50% disk savings).
        if isPackReady(spec.id) {
            cleanupRawAfterCompile(packId: spec.id)
        }
    }

    nonisolated private static let runtimeAssetExtensions: Set<String> = [
        "js", "mjs", "wasm", "css", "json", "bin",
    ]

    /// Copies verified on-demand sandbox runtime payloads (`.js`, `.mjs`, `.wasm`, `.json`, etc.)
    /// from `raw/` into `compiled/` for `.runtime` packs (Lottie / Rive WASM in `STATE_DIR/runtimes/`).
    nonisolated private static func deployRuntimeFilesToCompiled(spec: AIModelPackSpec) throws {
        let fm = FileManager.default
        let raw = rawDir(spec.id)
        let comp = compiledDir(spec.id)
        guard fm.fileExists(atPath: raw.path) else { return }
        try fm.createDirectory(at: comp, withIntermediateDirectories: true)

        let rawRootPath = raw.resolvingSymlinksInPath().standardizedFileURL.path
        let rawPrefix = rawRootPath.hasSuffix("/") ? rawRootPath : (rawRootPath + "/")
        guard let en = fm.enumerator(
            at: raw,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for case let src as URL in en {
            guard let rv = try? src.resourceValues(forKeys: [.isRegularFileKey]),
                  rv.isRegularFile == true
            else { continue }
            let ext = src.pathExtension.lowercased()
            guard runtimeAssetExtensions.contains(ext) else { continue }
            let srcStd = src.resolvingSymlinksInPath().standardizedFileURL.path
            guard srcStd.hasPrefix(rawPrefix) else { continue }
            let rel = String(srcStd.dropFirst(rawPrefix.count))
            let dst = comp.appendingPathComponent(rel)
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
            try fm.copyItem(at: src, to: dst)
        }
    }

    nonisolated private static func preserveMetadataToCompiled(packId: String) {
        let fm = FileManager.default
        let raw = rawDir(packId)
        let comp = compiledDir(packId)
        guard fm.fileExists(atPath: raw.path) else { return }
        try? fm.createDirectory(at: comp, withIntermediateDirectories: true)

        func copyMatchingFiles(in dir: URL) {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else {
                return
            }
            for src in items {
                let name = src.lastPathComponent
                let shouldKeep = preservedMetadataFilenames.contains(name) || src.pathExtension.lowercased() == "tbin"
                guard shouldKeep else { continue }
                let dst = comp.appendingPathComponent(name)
                if !fm.fileExists(atPath: dst.path) {
                    try? fm.copyItem(at: src, to: dst)
                }
            }
        }

        copyMatchingFiles(in: raw)
        let nestedCompiled = raw.appendingPathComponent("compiled", isDirectory: true)
        if fm.fileExists(atPath: nestedCompiled.path) {
            copyMatchingFiles(in: nestedCompiled)
        }
    }

    /// Safely migrates needed metadata/tokenizer files to `compiled/` and deletes temporary `raw/` weights & archives.
    nonisolated static func cleanupRawAfterCompile(packId: String) {
        let fm = FileManager.default
        let raw = rawDir(packId)
        guard fm.fileExists(atPath: raw.path) else { return }
        preserveMetadataToCompiled(packId: packId)
        // Verify pack stays completely ready (with metadata already in `compiled/`) before removing `raw/`.
        guard isPackReady(packId) else { return }
        if let spec = spec(for: packId), spec.capability == .semantic && !spec.isWeMM {
            let compTok = compiledDir(packId).appendingPathComponent("tokenizer.json")
            guard let attrs = try? fm.attributesOfItem(atPath: compTok.path),
                  let sz = attrs[.size] as? Int64, sz > 1_000_000
            else { return }
        }
        try? fm.removeItem(at: raw)
    }

    nonisolated private static func resolveModelSource(
        in root: URL,
        targetKey: String,
        preferredRel: String,
        totalTargetCount: Int,
        excluding claimedPaths: Set<String>
    ) -> URL? {
        let fm = FileManager.default
        let isAvailable: (URL) -> Bool = { url in
            fm.fileExists(atPath: url.path) && !claimedPaths.contains(url.standardizedFileURL.path)
        }

        // 1. Exact relative path from pack spec (e.g. `siglip2-base-patch16-256-image-fp16.mlpackage`).
        let direct = root.appendingPathComponent(preferredRel)
        if isAvailable(direct) {
            return direct
        }

        let targetURL = URL(fileURLWithPath: preferredRel)
        let targetName = targetURL.lastPathComponent
        let preferredStem = targetURL.deletingPathExtension().lastPathComponent
        let keyCompiledName = "\(targetKey).mlmodelc"
        let stemCompiledName = "\(preferredStem).mlmodelc"

        // 2. Direct pre-compiled `.mlmodelc` at root or `compiled/` subdirectory.
        for candidate in [
            root.appendingPathComponent(keyCompiledName),
            root.appendingPathComponent(stemCompiledName),
            root.appendingPathComponent("compiled").appendingPathComponent(keyCompiledName),
            root.appendingPathComponent("compiled").appendingPathComponent(stemCompiledName),
        ] {
            if isAvailable(candidate) {
                return candidate
            }
        }

        // 3. Collect all top-level CoreML candidates (`.mlpackage`, `.mlmodelc`, `.mlmodel`) without
        // descending into `.mlpackage`/`.mlmodelc` internals (prevents matching inner `Data/.../model.mlmodel`).
        var candidates: [URL] = []
        if let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let u as URL in enumerator {
                let ext = u.pathExtension.lowercased()
                if ext == "mlpackage" || ext == "mlmodelc" {
                    enumerator.skipDescendants()
                    if !claimedPaths.contains(u.standardizedFileURL.path) {
                        candidates.append(u)
                    }
                } else if ext == "mlmodel" {
                    if !claimedPaths.contains(u.standardizedFileURL.path) {
                        candidates.append(u)
                    }
                }
            }
        }

        guard !candidates.isEmpty else { return nil }

        // 4. Exact filename match (either raw package or pre-compiled `.mlmodelc`).
        let exactNames = Set([targetName, keyCompiledName, stemCompiledName].map { $0.lowercased() })
        if let exact = candidates.first(where: { exactNames.contains($0.lastPathComponent.lowercased()) }) {
            return exact
        }

        // 5. Role-aware match for multi-target packs (e.g., SigLIP2 `"image"` vs `"text"`).
        // Never blindly fall back to an arbitrary package on multi-target packs so `"image"` and `"text"`
        // can never map to the same `.mlpackage` or swap roles.
        if totalTargetCount > 1 {
            let keyLower = targetKey.lowercased()
            let roleMatches = candidates.filter { url in
                let stem = url.deletingPathExtension().lastPathComponent.lowercased()
                switch keyLower {
                case "image":
                    let hasImage = stem.contains("image") || stem.contains("vision") || stem.contains("img")
                    let hasText = stem.contains("text") || stem.contains("txt")
                    return hasImage && !hasText
                case "text":
                    let hasText = stem.contains("text") || stem.contains("txt")
                    let hasImage = stem.contains("image") || stem.contains("vision") || stem.contains("img")
                    return hasText && !hasImage
                default:
                    return stem.contains(keyLower)
                }
            }
            if let preferred = roleMatches.first(where: { $0.pathExtension.lowercased() == "mlmodelc" })
                ?? roleMatches.first(where: { $0.pathExtension.lowercased() == "mlpackage" })
                ?? roleMatches.first
            {
                return preferred
            }
            return nil
        }

        // 6. Single-target pack fallback: prefer `.mlmodelc` / `.mlpackage` over bare `.mlmodel`.
        return candidates.first(where: { $0.pathExtension.lowercased() == "mlmodelc" })
            ?? candidates.first(where: { $0.pathExtension.lowercased() == "mlpackage" })
            ?? candidates.first
    }

    nonisolated static func directorySize(_ dir: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path),
              let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        else { return 0 }
        var sum: Int64 = 0
        for case let u as URL in en {
            if let rv = try? u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               rv.isRegularFile == true,
               let sz = rv.fileSize
            {
                sum += Int64(sz)
            }
        }
        return sum
    }
}

private extension URL {
    var isFilePresent: Bool {
        FileManager.default.fileExists(atPath: path)
    }
}

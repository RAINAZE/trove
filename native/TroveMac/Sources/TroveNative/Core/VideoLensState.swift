import Combine
import Foundation

// MARK: - Video Workspace Lens State & Filter Models

enum VideoWallDisplayMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case grid = "grid"
    case filmstrip = "filmstrip"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .grid: return TroveL10n.t("video.lens.mode.grid", fallback: "网格")
        case .filmstrip: return TroveL10n.t("video.lens.mode.filmstrip", fallback: "胶片条带")
        }
    }

    var sfSymbol: String {
        switch self {
        case .grid: return "square.grid.2x2"
        case .filmstrip: return "film"
        }
    }
}

enum VideoAspectRatioFilter: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    case all = "all"
    case landscape16x9 = "16:9"
    case vertical9x16 = "9:16"
    case cinemaWide = "2.39:1"
    case square1x1 = "1:1"
    case classic4x3 = "4:3"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.ratio.all", fallback: "全部")
        case .landscape16x9: return "16:9"
        case .vertical9x16: return "9:16"
        case .cinemaWide: return "2.39:1"
        case .square1x1: return "1:1"
        case .classic4x3: return "4:3"
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .landscape16x9: return "ratio:16:9"
        case .vertical9x16: return "ratio:9:16"
        case .cinemaWide: return "ratio:2.39:1"
        case .square1x1: return "ratio:1:1"
        case .classic4x3: return "ratio:4:3"
        }
    }
}

enum VideoDurationFilter: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    case all = "all"
    case micro = "lt5s"
    case short = "5_15s"
    case medium = "15_60s"
    case long = "1_5m"
    case extended = "gt5m"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.duration.all", fallback: "时长")
        case .micro: return "<5s"
        case .short: return "5–15s"
        case .medium: return "15–60s"
        case .long: return "1–5m"
        case .extended: return ">5m"
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .micro: return "duration<5s"
        case .short: return "duration:5s..15s"
        case .medium: return "duration:15s..60s"
        case .long: return "duration:60s..300s"
        case .extended: return "duration>=300s"
        }
    }
}

enum VideoFPSFilter: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    case all = "all"
    case cinema24 = "24"
    case pal25 = "25"
    case ntsc30 = "30"
    case smooth50_60 = "50_60"
    case highFrame120Plus = "120+"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.fps.all", fallback: "帧率")
        case .cinema24: return "24 fps"
        case .pal25: return "25 fps"
        case .ntsc30: return "30 fps"
        case .smooth50_60: return "50–60 fps"
        case .highFrame120Plus: return "120+ fps"
        }
    }

    var compactLabel: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.fps.all", fallback: "帧率")
        case .cinema24: return "24p"
        case .pal25: return "25p"
        case .ntsc30: return "30p"
        case .smooth50_60: return "50–60p"
        case .highFrame120Plus: return "120+"
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .cinema24: return "fps:23.5..24.5"
        case .pal25: return "fps:24.5..25.5"
        case .ntsc30: return "fps:29.5..30.5"
        case .smooth50_60: return "fps:49.5..60.5"
        case .highFrame120Plus: return "fps>=119"
        }
    }
}

enum VideoResolutionFilter: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    case all = "all"
    case uhd8k = "8k"
    case uhd4k = "4k"
    case qhd2k = "2k"
    case fhd1080p = "1080p"
    case hd720OrLess = "le720p"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.res.all", fallback: "分辨率")
        case .uhd8k: return "8K"
        case .uhd4k: return "4K"
        case .qhd2k: return "2K"
        case .fhd1080p: return "1080p"
        case .hd720OrLess: return "≤720p"
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .uhd8k: return "res:8k"
        case .uhd4k: return "res:4k"
        case .qhd2k: return "res:2k"
        case .fhd1080p: return "res:1080p"
        case .hd720OrLess: return "h<=720"
        }
    }
}

enum VideoCodecFilter: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    case all = "all"
    case prores = "prores"
    case hevc = "hevc"
    case h264 = "h264"
    case av1 = "av1"
    case vp9 = "vp9"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.codec.all", fallback: "全部编码")
        case .prores: return "ProRes"
        case .hevc: return "HEVC / H.265"
        case .h264: return "H.264 / AVC"
        case .av1: return "AV1"
        case .vp9: return "VP9 / WebM"
        }
    }

    var compactLabel: String {
        switch self {
        case .all: return ""
        case .prores: return "ProRes"
        case .hevc: return "HEVC"
        case .h264: return "H.264"
        case .av1: return "AV1"
        case .vp9: return "VP9"
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .prores: return "codec:prores"
        case .hevc: return "codec:hevc"
        case .h264: return "codec:h264"
        case .av1: return "codec:av1"
        case .vp9: return "codec:vp9"
        }
    }
}

enum VideoAudioPresenceFilter: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    case all = "all"
    case withAudio = "with_audio"
    case silent = "silent"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.audio.all", fallback: "全部音轨")
        case .withAudio: return TroveL10n.t("video.lens.tech.has_audio", fallback: "有声")
        case .silent: return TroveL10n.t("video.lens.tech.silent", fallback: "静音")
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .withAudio: return "hasaudio:true"
        case .silent: return "silent:true"
        }
    }
}

enum VideoWatchStatusFilter: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    case all = "all"
    case unwatched = "unwatched"
    case watched = "watched"
    case frequent = "frequent"
    case stale30d = "stale30d"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("video.lens.watch.all", fallback: "全部观看状态")
        case .unwatched: return TroveL10n.t("video.lens.watch.unwatched", fallback: "未观看")
        case .watched: return TroveL10n.t("video.lens.watch.watched", fallback: "已观看")
        case .frequent: return TroveL10n.t("video.lens.watch.frequent", fallback: "常看 (≥3 次)")
        case .stale30d: return TroveL10n.t("video.lens.watch.stale30d", fallback: "30 天未看")
        }
    }

    var compactLabel: String {
        switch self {
        case .all: return ""
        case .unwatched: return TroveL10n.t("video.lens.watch.unwatched", fallback: "未观看")
        case .watched: return TroveL10n.t("video.lens.watch.watched", fallback: "已观看")
        case .frequent: return TroveL10n.t("video.lens.watch.frequent_short", fallback: "常看")
        case .stale30d: return TroveL10n.t("video.lens.watch.stale30d", fallback: "30 天未看")
        }
    }

    var queryToken: String? {
        switch self {
        case .all: return nil
        case .unwatched: return "unwatched:true"
        case .watched: return "watched:true"
        case .frequent: return "playcount>=3"
        case .stale30d: return "lastviewed>=30"
        }
    }
}

/// Field names are also the v1 saved query keys. Each non-default filter
/// contributes one token to the search and one chip to the filter count.
struct VideoLensFilters: Codable, Equatable, Sendable {
    var aspect: VideoAspectRatioFilter = .all
    var duration: VideoDurationFilter = .all
    var fps: VideoFPSFilter = .all
    var resolution: VideoResolutionFilter = .all
    var codec: VideoCodecFilter = .all
    var audio: VideoAudioPresenceFilter = .all
    var watch: VideoWatchStatusFilter = .all
    var hdr = false
    var log = false
    var alpha = false
    var bookmarks = false
    var transcript = false

    var techTokens: [String] {
        [codec.queryToken, audio.queryToken, watch.queryToken,
         hdr ? "has:hdr" : nil, log ? "has:log" : nil, alpha ? "has:alpha" : nil,
         bookmarks ? "has:bookmarks" : nil, transcript ? "has:transcript" : nil]
            .compactMap { $0 }
    }

    var queryTokens: [String] {
        [aspect.queryToken, duration.queryToken, fps.queryToken, resolution.queryToken]
            .compactMap { $0 } + techTokens
    }
}

/// Observable Video Workspace Lens state shared by `VideoLensTopBarView`, `AppState`, and `MetalWallHostView`.
/// Strictly uses `ObservableObject` + `@Published` (zero `@Observable` macro per AGENTS.md).
@MainActor
final class VideoLensState: ObservableObject {
    @Published var displayMode: VideoWallDisplayMode = .grid {
        didSet {
            guard displayMode != oldValue else { return }
            if shouldPersistPreferences {
                UserDefaults.standard.set(displayMode.rawValue, forKey: Self.displayModeKey)
            }
            onDisplayModeChanged?()
        }
    }
    @Published var hoverAudioEnabled: Bool = false {
        didSet {
            guard hoverAudioEnabled != oldValue else { return }
            if shouldPersistPreferences {
                UserDefaults.standard.set(hoverAudioEnabled, forKey: Self.hoverAudioKey)
            }
            onHoverAudioChanged?()
        }
    }

    @Published private var currentFilters = VideoLensFilters()
    var filters: VideoLensFilters {
        get { currentFilters }
        set { setFilters(newValue) }
    }
    var isAnyFilterActive: Bool { filters != VideoLensFilters() }

    func setFilters(_ value: VideoLensFilters, notify: Bool = true) {
        guard currentFilters != value else { return }
        currentFilters = value
        if notify { onFiltersChanged?() }
    }

    func resetFilters(notify: Bool = true) {
        setFilters(VideoLensFilters(), notify: notify)
    }

    var shouldPersistPreferences: Bool = true
    var onFiltersChanged: (() -> Void)?
    var onDisplayModeChanged: (() -> Void)?
    var onHoverAudioChanged: (() -> Void)?

    private static let displayModeKey = "trove.videoLens.displayMode"
    private static let hoverAudioKey = "trove.videoLens.hoverAudioEnabled"

    init() {
        if let raw = UserDefaults.standard.string(forKey: Self.displayModeKey),
           let saved = VideoWallDisplayMode(rawValue: raw) {
            self.displayMode = saved
        }
        if UserDefaults.standard.object(forKey: Self.hoverAudioKey) != nil {
            self.hoverAudioEnabled = UserDefaults.standard.bool(forKey: Self.hoverAudioKey)
        }
    }
}

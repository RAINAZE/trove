import AppKit
import AVFoundation
import SwiftUI

/// Bounded in-memory cache for non-raster Lightbox filmstrip previews (video keyframes, audio art/peaks, 3D/PDF QL).
private final class LightboxFilmstripModalityCache: @unchecked Sendable {
    static let shared = LightboxFilmstripModalityCache()
    private let lock = NSLock()
    private var images: [String: NSImage] = [:]
    private var imageOrder: [String] = []
    private var audioPeaks: [String: [UInt8]] = [:]
    private var audioOrder: [String] = []
    private let maxEntries = 96

    func cachedImage(for key: String) -> NSImage? {
        lock.withLock { images[key] }
    }

    func storeImage(_ image: NSImage, for key: String) {
        lock.withLock {
            images[key] = image
            imageOrder.removeAll { $0 == key }
            imageOrder.append(key)
            while imageOrder.count > maxEntries {
                let victim = imageOrder.removeFirst()
                images.removeValue(forKey: victim)
            }
        }
    }

    func cachedAudioPeaks(for key: String) -> [UInt8]? {
        lock.withLock { audioPeaks[key] }
    }

    func storeAudioPeaks(_ peaks: [UInt8], for key: String) {
        lock.withLock {
            audioPeaks[key] = peaks
            audioOrder.removeAll { $0 == key }
            audioOrder.append(key)
            while audioOrder.count > maxEntries {
                let victim = audioOrder.removeFirst()
                audioPeaks.removeValue(forKey: victim)
            }
        }
    }
}

struct LightboxFilmstripEntry: Identifiable, Hashable {
    let idx: UInt32
    let itemId: String
    let path: String?
    let origPath: String?
    let ext: String
    let domain: AssetDomain
    let isVirtual: Bool
    let virtualKind: VirtualPayloadKind?
    let paletteHexes: [String]

    var id: UInt32 { idx }
}

/// A one-step move retains the overlapping rows. Query order still comes from the current
/// handle, and review selections keep their own ID order even when the query changes.
struct LightboxFilmstripWindow: Equatable {
    struct Source: Equatable {
        let library: ObjectIdentifier
        let revision: UInt64
        let vaultRevision: UInt64
        let inTrash: Bool
        let isReview: Bool
    }

    let source: Source
    let entries: [LightboxFilmstripEntry]

    init(
        source: Source, previous: Self?, center: Int, total: Int, reviewIDs: [String]?,
        resolve: (Int) -> UInt32?, load: (UInt32) -> LightboxFilmstripEntry
    ) {
        self.source = source
        let prior = previous?.source == source ? previous?.entries ?? [] : []
        let positions = max(0, center - 30)..<min(total, center + 31)
        if let reviewIDs {
            let byID = Dictionary(uniqueKeysWithValues: prior.map { ($0.itemId, $0) })
            entries = positions.compactMap { pos in
                byID[reviewIDs[pos]] ?? resolve(pos).map(load)
            }
        } else {
            let byIndex = Dictionary(uniqueKeysWithValues: prior.map { ($0.idx, $0) })
            entries = positions.compactMap { pos in
                resolve(pos).map { byIndex[$0] ?? load($0) }
            }
        }
    }
}

/// Filmstrip thumbnail cell with lower-priority `.utility` decoding (yielding to primary image decode),
/// modality-aware real previews (video keyframes, audio waveforms/art, 3D/PDF QuickLook, virtual swatches),
/// and the Editorial Detached Gallery Keyline selection frame (`padding(2)` gap + concentric `r + 2` keyline).
struct LightboxFilmstripThumbCell: View {
    let entry: LightboxFilmstripEntry
    let isCurrent: Bool
    let deferUncachedDecode: Bool
    let colorSchemeContrast: ColorSchemeContrast

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var loadedImage: NSImage? = nil
    @ViewState private var audioPeaks: [UInt8] = []

    private var isVideo: Bool {
        AssetTaxonomy.videoExts.contains(entry.ext) || entry.domain == .motionVideo
    }

    private var isAudio: Bool {
        AssetTaxonomy.audioExts.contains(entry.ext) || entry.domain == .audioSound
    }

    private var is3DModel: Bool {
        LightboxMediaKind.isInteractiveModel3DExt(entry.ext)
            || MediaDecodePipeline.model3DThumbnailExts.contains(entry.ext)
            || entry.domain == .spatial3d
    }

    private var hasDistinctRasterThumbPath: Bool {
        guard let p = entry.path, !p.isEmpty else { return false }
        if is3DModel {
            let ext = URL(fileURLWithPath: p).pathExtension.lowercased()
            if MediaDecodePipeline.model3DThumbnailExts.contains(ext) || p == entry.origPath {
                return false
            }
        }
        return true
    }

    private var modalityCacheKey: String {
        "\(entry.itemId)|\(entry.origPath ?? entry.path ?? "")|\(entry.ext)"
    }

    var body: some View {
        let isDark = (colorScheme == .dark)
        let isHighContrast = (colorSchemeContrast == .increased)
        let keylineWidth: CGFloat = isHighContrast ? 2.0 : 1.5
        let keylineColor: Color = isDark
            ? (isHighContrast ? Color.white : Color.white.opacity(0.92))
            : (isHighContrast ? Color.black : Color.black.opacity(0.84))
        let displayImage = loadedImage
            ?? (hasDistinctRasterThumbPath ? AsyncThumbnailCache.shared.cachedImage(itemId: entry.itemId, path: entry.path, maxPixel: 120) : nil)
            ?? LightboxFilmstripModalityCache.shared.cachedImage(for: modalityCacheKey)

        Group {
            if let img = displayImage {
                ZStack(alignment: .bottomTrailing) {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 44, height: 44)
                        .clipped()
                    if isVideo {
                        Image(systemName: "play.fill")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(3)
                            .background(Color.black.opacity(0.62), in: Circle())
                            .padding(3)
                    }
                }
            } else {
                modalityCraftedPreview(isDark: isDark)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            if !isCurrent {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.7)
            }
        }
        .padding(2)
        .overlay {
            if isCurrent {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(keylineColor, lineWidth: keylineWidth)
            }
        }
        .opacity(isCurrent ? 1.0 : 0.78)
        .task(priority: .utility) {
            if hasDistinctRasterThumbPath, let hit = AsyncThumbnailCache.shared.cachedImage(itemId: entry.itemId, path: entry.path, maxPixel: 120) {
                loadedImage = hit
                return
            }
            if let modHit = LightboxFilmstripModalityCache.shared.cachedImage(for: modalityCacheKey) {
                loadedImage = modHit
                return
            }
            if isAudio, let peakHit = LightboxFilmstripModalityCache.shared.cachedAudioPeaks(for: modalityCacheKey) {
                audioPeaks = peakHit
            } else if isAudio, let memFloats = AudioWaveformStore.shared.cachedMemoryPeaks(for: entry.itemId), !memFloats.isEmpty {
                let u8 = memFloats.map { UInt8(max(0, min(255, Int((max(0, min(1, $0)) * 255.0).rounded())))) }
                audioPeaks = AudioWaveformStore.resamplePeaks(u8, to: 18)
            }

            if entry.isVirtual {
                loadedImage = nil
                return
            }

            if deferUncachedDecode {
                try? await Task.sleep(nanoseconds: 60_000_000)
                if Task.isCancelled { return }
            }

            // 1. Standard raster thumbnail path (skip raw 3D model paths so Finder white file icons never sneak in)
            if hasDistinctRasterThumbPath, let p = entry.path, !p.isEmpty {
                if let img = await AsyncThumbnailCache.shared.loadThumbnail(itemId: entry.itemId, path: p, maxPixel: 120) {
                    if !Task.isCancelled { loadedImage = img }
                    return
                }
            }

            guard let origP = entry.origPath, !origP.isEmpty, !ICloudPlatformService.isDataless(path: origP) else {
                return
            }
            let cacheKey = modalityCacheKey

            // 2. Video real keyframe extraction via AVAssetImageGenerator
            if isVideo {
                let frameImg: NSImage? = await Task.detached(priority: .utility) {
                    let asset = AVURLAsset(url: URL(fileURLWithPath: origP))
                    let gen = AVAssetImageGenerator(asset: asset)
                    gen.appliesPreferredTrackTransform = true
                    gen.maximumSize = CGSize(width: 120, height: 120)
                    let candidates: [CMTime] = [
                        CMTime(seconds: 0.25, preferredTimescale: 600),
                        .zero,
                    ]
                    for t in candidates {
                        if let res = try? await gen.image(at: t) {
                            let cg = res.image
                            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                        }
                    }
                    return nil
                }.value
                if !Task.isCancelled, let frameImg {
                    LightboxFilmstripModalityCache.shared.storeImage(frameImg, for: cacheKey)
                    loadedImage = frameImg
                }
                return
            }

            // 3. Audio embedded artwork or real mini-waveform bars
            if isAudio {
                let artImg: NSImage? = await Task.detached(priority: .utility) {
                    guard let cg = AudioWaveformStore.extractEmbeddedArtworkCGImage(filePath: origP, maxPixelSize: 120) else {
                        return nil
                    }
                    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }.value
                if !Task.isCancelled, let artImg {
                    LightboxFilmstripModalityCache.shared.storeImage(artImg, for: cacheKey)
                    loadedImage = artImg
                    return
                }
                if audioPeaks.isEmpty {
                    let peaks = await AudioWaveformStore.shared.loadPeaks(
                        assetId: entry.itemId,
                        filePath: origP,
                        barCount: 24,
                        isWritable: false
                    )
                    if !Task.isCancelled, !peaks.isEmpty {
                        let compact = AudioWaveformStore.resamplePeaks(peaks, to: 18)
                        LightboxFilmstripModalityCache.shared.storeAudioPeaks(compact, for: cacheKey)
                        audioPeaks = compact
                    }
                }
                return
            }

            // 4. 3D Models: offscreen SceneKit/ModelIO studio render (NEVER QuickLook white Finder icon;
            // fails cleanly to adaptive Light/Dark `modalityCraftedPreview` cube card) (V-P1-08)
            if is3DModel {
                let extCopy = entry.ext
                let rendered3D: NSImage? = await Task.detached(priority: .utility) {
                    guard let cg = MediaDecodePipeline.render3DModelThumbnailCGImage(
                        atPath: origP,
                        ext: extCopy,
                        pixelSize: 120,
                        allowFallbackCard: false
                    ) else { return nil }
                    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }.value
                if !Task.isCancelled, let rendered3D {
                    LightboxFilmstripModalityCache.shared.storeImage(rendered3D, for: cacheKey)
                    loadedImage = rendered3D
                }
                return
            }

            // 5. PDF/Documents QuickLook thumbnail (falls back cleanly to crafted studio badge)
            if entry.ext == "pdf" {
                let qlImg: NSImage? = await Task.detached(priority: .utility) {
                    MediaImageDecoder.decodeQuickLookNSImage(atPath: origP, maxPixelSize: 120)
                }.value
                if !Task.isCancelled, let qlImg {
                    LightboxFilmstripModalityCache.shared.storeImage(qlImg, for: cacheKey)
                    loadedImage = qlImg
                }
            }
        }
    }

    @ViewBuilder
    private func modalityCraftedPreview(isDark: Bool) -> some View {
        // Virtual color palette / gradient swatch strip
        if !entry.paletteHexes.isEmpty {
            HStack(spacing: 0) {
                ForEach(entry.paletteHexes.prefix(5), id: \.self) { hex in
                    Rectangle().fill(Self.colorFromHex(hex))
                }
            }
            .frame(width: 44, height: 44)
        } else if isAudio {
            ZStack {
                LinearGradient(
                    colors: isDark
                        ? [Color(red: 0.28, green: 0.14, blue: 0.30), Color(red: 0.12, green: 0.16, blue: 0.28)]
                        : [Color(red: 0.94, green: 0.86, blue: 0.95), Color(red: 0.85, green: 0.89, blue: 0.98)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                VStack(spacing: 2) {
                    if !audioPeaks.isEmpty {
                        HStack(alignment: .center, spacing: 1) {
                            ForEach(Array(audioPeaks.prefix(14).enumerated()), id: \.offset) { _, p in
                                let frac = max(0.18, CGFloat(p) / 255.0)
                                Capsule()
                                    .fill(isDark ? Color.pink.opacity(0.92) : Color.pink.opacity(0.78))
                                    .frame(width: 1.8, height: max(3, frac * 18))
                            }
                        }
                        .frame(height: 18)
                    } else {
                        Image(systemName: "waveform")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isDark ? Color.pink : Color.pink.opacity(0.85))
                    }
                    Text(entry.ext.isEmpty ? "AUDIO" : entry.ext.uppercased())
                        .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(isDark ? Color.white.opacity(0.82) : Color.primary.opacity(0.72))
                        .lineLimit(1)
                }
                .padding(.horizontal, 3)
            }
        } else if is3DModel {
            ZStack {
                RadialGradient(
                    colors: isDark
                        ? [Color(red: 0.18, green: 0.26, blue: 0.34), Color(red: 0.09, green: 0.11, blue: 0.15)]
                        : [Color(red: 0.86, green: 0.92, blue: 0.98), Color(red: 0.78, green: 0.84, blue: 0.92)],
                    center: .center,
                    startRadius: 2,
                    endRadius: 30
                )
                VStack(spacing: 2) {
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isDark ? Color.cyan : Color.blue)
                    Text(entry.ext.isEmpty ? "3D" : entry.ext.uppercased())
                        .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(isDark ? Color.white.opacity(0.85) : Color.primary.opacity(0.75))
                        .lineLimit(1)
                }
            }
        } else if isVideo {
            ZStack {
                LinearGradient(
                    colors: isDark
                        ? [Color(red: 0.16, green: 0.18, blue: 0.26), Color(red: 0.08, green: 0.09, blue: 0.13)]
                        : [Color(red: 0.86, green: 0.88, blue: 0.94), Color(red: 0.78, green: 0.81, blue: 0.88)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                VStack(spacing: 2) {
                    Image(systemName: "film")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(isDark ? Color.indigo.opacity(0.95) : Color.indigo)
                    Text(entry.ext.isEmpty ? "VID" : entry.ext.uppercased())
                        .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(isDark ? Color.white.opacity(0.85) : Color.primary.opacity(0.75))
                        .lineLimit(1)
                }
            }
        } else {
            let (symbol, tint, tag): (String, Color, String) = {
                if let vk = entry.virtualKind {
                    switch vk {
                    case .easingCurve:
                        return ("point.topleft.down.to.point.bottomright.curvepath", .orange, "CURVE")
                    case .palette, .gradient, .designTokens:
                        return ("paintpalette.fill", .pink, "COLOR")
                    case .promptTemplate:
                        return ("text.quote", .purple, "PROMPT")
                    case .codeSnippet:
                        return ("chevron.left.forwardslash.chevron.right", .teal, entry.ext.isEmpty ? "CODE" : entry.ext.uppercased())
                    case .markdownNote:
                        return ("doc.richtext", .blue, "NOTE")
                    default:
                        return (vk.sfSymbol, .accentColor, entry.ext.isEmpty ? "CARD" : entry.ext.uppercased())
                    }
                }
                let sym = entry.domain == .unknown ? TroveFormat.sfSymbol(forExt: entry.ext) : entry.domain.sfSymbol
                let label = entry.ext.isEmpty ? "FILE" : String(entry.ext.uppercased().prefix(5))
                return (sym, .secondary, label)
            }()

            ZStack {
                (isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06))
                VStack(spacing: 2) {
                    Image(systemName: symbol)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(tint)
                    Text(tag)
                        .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 2)
            }
        }
    }

    private static func colorFromHex(_ hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else { return .accentColor }
        let r = Double((val >> 16) & 0xFF) / 255.0
        let g = Double((val >> 8) & 0xFF) / 255.0
        let b = Double(val & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }
}

import Foundation

@main
enum CoreUtilsMicroTests {
    static func main() {
        let runner = MicroTestRunner(suite: "core-utils")

// MARK: - 1. BoundedLRUCache Tests

runner.test("bounded_lru_count_bytes_eviction_and_touch_order") {
    let cache = BoundedLRUCache<String, Int>(maxCount: 3, maxBytes: 100)
    var evicted: [(String, Int)] = []

    cache.set("a", value: 1, cost: 30) { k, v, _ in evicted.append((k, v)) }
    cache.set("b", value: 2, cost: 30) { k, v, _ in evicted.append((k, v)) }
    cache.set("c", value: 3, cost: 30) { k, v, _ in evicted.append((k, v)) }
    try expectEqual(cache.count, 3)
    try expectEqual(cache.totalBytes, 90)
    try expect(evicted.isEmpty)

    // `peek` must NOT refresh recency; `get` MUST refresh recency.
    try expectEqual(cache.peek("a"), 1)
    try expectEqual(cache.get("a"), 1) // order now: a (MRU), c, b (LRU)

    // Adding "d" (30B) exceeds both maxCount=3 and maxBytes=100 -> evicts "b" first (LRU), not "a"
    cache.set("d", value: 4, cost: 30) { k, v, _ in evicted.append((k, v)) }
    try expectEqual(evicted.first?.0, "b", "LRU key 'b' must be evicted before recently touched 'a'")
    try expect(cache.contains("a"), "'a' must survive after get() touch")
    try expect(cache.contains("d"))
    try expect(cache.totalBytes <= 100)

    // `evictUntilFreed` frees target byte budget
    let freed = cache.evictUntilFreed(targetFreeBytes: 30, shouldEvict: { _ in true }, onEvict: { _, _, _ in })
    try expect(freed >= 30)

    // `removeAll` clears counts and bytes cleanly
    cache.removeAll()
    try expectEqual(cache.count, 0)
    try expectEqual(cache.totalBytes, 0)
}

// MARK: - 2. TroveLocalization Tests

runner.test("trove_localization_fallback_and_formatting") {
    let origPref = TroveL10n.preference
    defer { TroveL10n.preference = origPref }

    let fallback = TroveL10n.t("nonexistent.micro.test.key", fallback: "Fallback Value")
    try expectEqual(fallback, "Fallback Value")

    let formatted = TroveL10n.f("nonexistent.micro.test.fmt", fallback: "%d items (%@)", 42, "OK")
    try expectEqual(formatted, "42 items (OK)")

    let lang = TroveL10n.activeLanguageCode
    try expect(!lang.isEmpty, "activeLanguageCode must be non-empty")
    try expect(!TroveL10n.termInspector.isEmpty)
}

// MARK: - 3. ApplePhotosURI Tests

runner.test("apple_photos_uri_roundtrip_and_deterministic_ids") {
    let localId = "A1B2C3D4-E5F6-4789-ABCD-EF0123456789/L0/001"
    let uri = ApplePhotosURI.uri(forLocalIdentifier: localId)
    try expect(ApplePhotosURI.isApplePhotosPath(uri))
    try expect(!ApplePhotosURI.isApplePhotosPath("/Users/test/photo.jpg"))
    try expect(!ApplePhotosURI.isApplePhotosPath(nil))

    try expectEqual(ApplePhotosURI.localIdentifier(from: uri), localId)
    if let url = URL(string: uri) {
        try expectEqual(ApplePhotosURI.localIdentifier(fromURL: url), localId)
    }

    // Deterministic IDs must be stable and distinct across inputs
    let id1 = ApplePhotosURI.deterministicAssetId(forLocalIdentifier: localId)
    let id2 = ApplePhotosURI.deterministicAssetId(forLocalIdentifier: localId)
    let idOther = ApplePhotosURI.deterministicAssetId(forLocalIdentifier: "OTHER/L0/001")
    try expectEqual(id1, id2)
    try expect(id1 != idOther)
    try expect(!id1.isEmpty)

    let album1 = ApplePhotosURI.deterministicAlbumFolderId(forKey: "favorites")
    let album2 = ApplePhotosURI.deterministicAlbumFolderId(forKey: "favorites")
    try expectEqual(album1, album2)

    let splitImg = ApplePhotosURI.splitFilename("IMG_1234.HEIC", fallbackIsVideo: false)
    try expectEqual(splitImg.stem, "IMG_1234")
    try expectEqual(splitImg.ext, "heic")

    let splitNoExt = ApplePhotosURI.splitFilename("clip_raw", fallbackIsVideo: true)
    try expectEqual(splitNoExt.stem, "clip_raw")
    try expectEqual(splitNoExt.ext, "mov")

    let meta = ApplePhotosItemMeta.parse(from: [
        "applePhotos": [
            "localId": localId,
            "originalFilename": "IMG_1234.HEIC",
            "mediaType": "image",
            "isFavorite": true,
        ] as [String: Any],
    ])
    try expect(meta != nil)
    try expectEqual(meta?.localId, localId)
    try expectEqual(meta?.isFavorite, true)
}

// MARK: - 4. AudioMIREngine Tests

runner.test("audio_mir_synthetic_self_test_and_trailer_roundtrip") {
    let selfTest = AudioMIREngine.verifySyntheticMIRSelfTest()
    try expect(selfTest.ok, "AudioMIREngine.verifySyntheticMIRSelfTest failed: \(selfTest.detail)")

    // Camelot wheel bounds
    try expectEqual(AudioMIREngine.musicalKeyName(camelotNumber: 1, isMajor: true), "B")
    try expectEqual(AudioMIREngine.musicalKeyName(camelotNumber: 8, isMajor: false), "Am")
    try expect(AudioMIREngine.musicalKeyName(camelotNumber: 0, isMajor: true) == nil)
    try expect(AudioMIREngine.musicalKeyName(camelotNumber: 13, isMajor: false) == nil)

    // 72-byte binary trailer encode/decode exact roundtrip
    let chroma: [Float] = [0.7, 0.1, 0.2, 0.05, 0.5, 0.1, 0.05, 0.4, 0.05, 0.1, 0.05, 0.1]
    let summary = AudioMIRSummary(
        chromagram: chroma,
        camelotNumber: 8,
        camelotIsMajor: true,
        keyConfidence: 0.88,
        estimatedBPM: 124.5,
        bpmConfidence: 0.92,
        stereoCorrelation: 0.78
    )
    let trailer = summary.encodeTrailer()
    try expectEqual(trailer.count, AudioMIRSummary.trailerByteSize, "MIR1 trailer must be 72 bytes")
    guard let decoded = AudioMIRSummary.decodeTrailer(trailer, stereoCorrelation: 0.78) else {
        throw MicroAssertionError(message: "Failed decoding valid MIR1 trailer", file: #filePath, line: #line)
    }
    try expectApprox(decoded.estimatedBPM ?? 0, 124.5, tolerance: 0.1)
    try expectEqual(decoded.camelotNumber, 8)
    try expectEqual(decoded.camelotIsMajor, true)
    try expectEqual(decoded.camelotLabel, "8B")
    try expectEqual(decoded.musicalKeyLabel, "C")
    try expect(AudioMIRSummary.decodeTrailer(Data([0, 1, 2, 3]), stereoCorrelation: nil) == nil, "truncated trailer fails closed")
}

// MARK: - 5. Decoupled WorkspaceModels & TrovePaths Roundtrip

runner.test("workspace_models_and_trove_paths_video_bookmarks_roundtrip") {
    // Legacy JSON compatibility for LightboxVideoBookmark (missing note/color/endTimestampSeconds)
    let legacyJSON = #"{"id":"bm-1","timestampSeconds":12.5,"label":"Intro"}"#
    let decoded = try JSONDecoder().decode(LightboxVideoBookmark.self, from: Data(legacyJSON.utf8))
    try expectEqual(decoded.id, "bm-1")
    try expectApprox(decoded.timestampSeconds, 12.5, tolerance: 1e-6)
    try expectEqual(decoded.label, "Intro")
    try expectEqual(decoded.color, "blue")
    try expect(!decoded.isRange)

    // Range bookmark + CanvasDisplayOptions with relocated WallHDRDisplayMode
    let ranged = LightboxVideoBookmark(id: "bm-2", timestampSeconds: 4.0, endTimestampSeconds: 9.5, label: "Cut", color: "ORANGE")
    try expect(ranged.isRange)
    try expectEqual(ranged.studioColor, .orange)

    var opts = CanvasDisplayOptions()
    opts.hdrDisplayMode = .edr
    opts.layoutMode = .justified
    let optsData = try JSONEncoder().encode(opts)
    let optsBack = try JSONDecoder().decode(CanvasDisplayOptions.self, from: optsData)
    try expectEqual(optsBack.hdrDisplayMode, .edr)
    try expectEqual(optsBack.layoutMode, .justified)

    // TrovePaths isolated video bookmark persistence (uses temp TROVE_STATE_DIR exported by swift_micro_test.sh)
    let libKey = "micro-test-lib-\(UUID().uuidString)"
    TrovePaths.saveVideoBookmarks([decoded, ranged], forLibraryKey: libKey, itemId: "asset-1")
    let loaded = TrovePaths.loadVideoBookmarks(forLibraryKey: libKey, itemId: "asset-1")
    try expectEqual(loaded, [decoded, ranged])
    // Clean up bookmark entry
    TrovePaths.saveVideoBookmarks([], forLibraryKey: libKey, itemId: "asset-1")
    try expect(TrovePaths.loadVideoBookmarks(forLibraryKey: libKey, itemId: "asset-1").isEmpty)
}

        runner.finishAndExit()
    }
}

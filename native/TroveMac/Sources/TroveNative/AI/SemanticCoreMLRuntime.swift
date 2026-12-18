import Accelerate
import CoreGraphics
import CoreML
import Foundation

private struct SigLIPConfig: Decodable {
    var image_size: Int?
    var image_mean: [Float]?
    var image_std: [Float]?
    var text_length: Int?
    var text_lowercase: Bool?
    var logit_scale: Double?
    var logit_bias: Double?
    var embedding_dim: Int?
}

final class SemanticCoreMLRuntime: @unchecked Sendable {
    private let lock = NSLock()
    private var loadedPackId: String?
    private var imageModel: MLModel?
    private var textModel: MLModel?
    private var tokenizer: TroveGemmaTokenizer?
    private var imageInputName: String = "pixel_values"
    private var imageInputIsImage: Bool = false
    private var imageOutputName: String = "image_embeds"
    private var textInputName: String = "input_ids"
    private var textInputIsInt32: Bool = true
    private var textOutputName: String = "text_embeds"
    private var imageSize: Int = 256
    private var imageMean: (Float, Float, Float) = (0.5, 0.5, 0.5)
    private var imageStd: (Float, Float, Float) = (0.5, 0.5, 0.5)
    private var textLength: Int = 64
    private var textLowercase: Bool = true
    private(set) var dim: Int = 768
    private(set) var logitScale: Double = 112.90117645263672
    private(set) var logitBias: Double = -16.77180290222168

    // Bounded LRU text embedding cache (expanded to 1024 to avoid query thrashing).
    private var textCache: [String: [Float]] = [:]
    private var textCacheOrder: [String] = []
    private static let textCacheLimit = 1024

    // Per-tag bilingual prompt-ensembled embedding cache (eliminates 100% miss on candidate list changes).
    private var tagEmbeddingCache: [String: [Float]] = [:]
    private var tagEmbeddingOrder: [String] = []
    private static let tagEmbeddingLimit = 2048

    func reset() {
        WeMMRuntime.shared.reset()
        lock.withLock {
            loadedPackId = nil
            imageModel = nil
            textModel = nil
            tokenizer = nil
            textCache.removeAll()
            textCacheOrder.removeAll()
            tagEmbeddingCache.removeAll()
            tagEmbeddingOrder.removeAll()
        }
    }

    private func ensureConfigLoaded(packId: String) throws {
        let alreadyLoaded = lock.withLock { loadedPackId == packId && tokenizer != nil }
        if alreadyLoaded { return }

        guard AIModelManager.isPackReady(packId) else {
            throw NSError(
                domain: "SemanticSearchEngine",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "SigLIP 2 模型尚未下载安装"]
            )
        }

        // Load config & tokenizer outside the lock.
        var nextImageSize = 256
        var nextMean: (Float, Float, Float) = (0.5, 0.5, 0.5)
        var nextStd: (Float, Float, Float) = (0.5, 0.5, 0.5)
        var nextTextLen = 64
        var nextLower = true
        var nextDim = 768
        var nextScale = 112.90117645263672
        var nextBias = -16.77180290222168

        let cfgURL = AIModelManager.configJSONURL(packId: packId)
        if let data = try? Data(contentsOf: cfgURL),
           let cfg = try? JSONDecoder().decode(SigLIPConfig.self, from: data)
        {
            if let sz = cfg.image_size, sz > 0 { nextImageSize = sz }
            if let m = cfg.image_mean, m.count == 3 { nextMean = (m[0], m[1], m[2]) }
            if let s = cfg.image_std, s.count == 3 { nextStd = (s[0], s[1], s[2]) }
            if let tl = cfg.text_length, tl > 0 { nextTextLen = tl }
            if let lc = cfg.text_lowercase { nextLower = lc }
            if let ls = cfg.logit_scale { nextScale = ls }
            if let lb = cfg.logit_bias { nextBias = lb }
            if let d = cfg.embedding_dim, d > 0 { nextDim = d }
        }

        let tokPath = AIModelManager.tokenizerJSONURL(packId: packId).path
        guard let tok = TroveGemmaTokenizer(tokenizerJSONPath: tokPath) else {
            throw NSError(
                domain: "SemanticSearchEngine",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "加载 Gemma 分词器失败"]
            )
        }

        lock.withLock {
            if loadedPackId == packId && tokenizer != nil { return }
            if loadedPackId != packId {
                imageModel = nil
                textModel = nil
            }
            imageSize = nextImageSize
            imageMean = nextMean
            imageStd = nextStd
            textLength = nextTextLen
            textLowercase = nextLower
            dim = nextDim
            logitScale = nextScale
            logitBias = nextBias
            tokenizer = tok
            loadedPackId = packId
            textCache.removeAll()
            textCacheOrder.removeAll()
            tagEmbeddingCache.removeAll()
            tagEmbeddingOrder.removeAll()
        }
    }

    private struct ImageModelSnapshot {
        let model: MLModel
        let inputName: String
        let isImage: Bool
        let outputName: String
        let size: Int
        let mean: (Float, Float, Float)
        let std: (Float, Float, Float)
        let dim: Int
    }

    private func getImageModel(packId: String) throws -> ImageModelSnapshot {
        try ensureConfigLoaded(packId: packId)
        if let hit: ImageModelSnapshot = lock.withLock({
            guard loadedPackId == packId, let m = imageModel else { return nil }
            return ImageModelSnapshot(
                model: m, inputName: imageInputName, isImage: imageInputIsImage,
                outputName: imageOutputName, size: imageSize, mean: imageMean, std: imageStd, dim: dim
            )
        }) {
            return hit
        }

        // Load CoreML image tower preferring `.cpuAndNeuralEngine` to avoid contending with Metal 120Hz GPU.
        let url = AIModelManager.compiledModelURL(packId: packId, key: "image")
        let model = try AICoreMLSupport.loadCompiledMLModel(at: url)
        var inName = "pixel_values"
        var isImg = false
        var outName = "image_embeds"
        if let (k, desc) = model.modelDescription.inputDescriptionsByName.first {
            inName = k
            isImg = (desc.type == .image)
        }
        if let outDesc = model.modelDescription.outputDescriptionsByName.first {
            outName = outDesc.key
        }

        return lock.withLock {
            if loadedPackId == packId, let existing = imageModel {
                return ImageModelSnapshot(
                    model: existing, inputName: imageInputName, isImage: imageInputIsImage,
                    outputName: imageOutputName, size: imageSize, mean: imageMean, std: imageStd, dim: dim
                )
            }
            imageInputName = inName
            imageInputIsImage = isImg
            imageOutputName = outName
            if loadedPackId == packId {
                imageModel = model
            }
            return ImageModelSnapshot(
                model: model, inputName: inName, isImage: isImg,
                outputName: outName, size: imageSize, mean: imageMean, std: imageStd, dim: dim
            )
        }
    }

    private struct TextModelSnapshot {
        let model: MLModel
        let tok: TroveGemmaTokenizer
        let inputName: String
        let isInt32: Bool
        let outputName: String
        let maxLen: Int
        let lowercase: Bool
        let dim: Int
        let scale: Double
        let bias: Double
    }

    private func getTextModel(packId: String) throws -> TextModelSnapshot {
        try ensureConfigLoaded(packId: packId)
        if let hit: TextModelSnapshot = lock.withLock({
            guard loadedPackId == packId, let m = textModel, let tok = tokenizer else { return nil }
            return TextModelSnapshot(
                model: m, tok: tok, inputName: textInputName, isInt32: textInputIsInt32,
                outputName: textOutputName, maxLen: textLength, lowercase: textLowercase,
                dim: dim, scale: logitScale, bias: logitBias
            )
        }) {
            return hit
        }

        // Prefer `.cpuAndNeuralEngine` to avoid GPU queue contention with Metal wall rendering.
        let url = AIModelManager.compiledModelURL(packId: packId, key: "text")
        let model = try AICoreMLSupport.loadCompiledMLModel(at: url)
        var inName = "input_ids"
        var isInt32 = true
        var outName = "text_embeds"
        if let (k, desc) = model.modelDescription.inputDescriptionsByName.first {
            inName = k
            if let ma = desc.multiArrayConstraint {
                isInt32 = (ma.dataType == .int32)
            }
        }
        if let outDesc = model.modelDescription.outputDescriptionsByName.first {
            outName = outDesc.key
        }

        return try lock.withLock {
            guard let tok = tokenizer else {
                throw NSError(
                    domain: "SemanticSearchEngine",
                    code: 11,
                    userInfo: [NSLocalizedDescriptionKey: "加载 Gemma 分词器失败"]
                )
            }
            if loadedPackId == packId, let existing = textModel {
                return TextModelSnapshot(
                    model: existing, tok: tok, inputName: textInputName, isInt32: textInputIsInt32,
                    outputName: textOutputName, maxLen: textLength, lowercase: textLowercase,
                    dim: dim, scale: logitScale, bias: logitBias
                )
            }
            textInputName = inName
            textInputIsInt32 = isInt32
            textOutputName = outName
            if loadedPackId == packId {
                textModel = model
            }
            return TextModelSnapshot(
                model: model, tok: tok, inputName: inName, isInt32: isInt32,
                outputName: outName, maxLen: textLength, lowercase: textLowercase,
                dim: dim, scale: logitScale, bias: logitBias
            )
        }
    }

    func calibrationParams(packId: String) -> (dim: Int, scale: Double, bias: Double) {
        if let spec = AIModelManager.spec(for: packId), spec.isWeMM {
            return (spec.dim, 0, 0)
        }
        try? ensureConfigLoaded(packId: packId)
        return lock.withLock { (dim, logitScale, logitBias) }
    }

    func encodeImage(path: String, packId: String, quickFill: Bool) throws -> (vector: [Float], quick: Bool) {
        let isWeMM = AIModelManager.spec(for: packId)?.isWeMM == true
        let maxSide = isWeMM ? WeMMRuntime.ImageDetail.standard.rawValue : max(384, try getImageModel(packId: packId).size * 2)
        guard let cg = AICoreMLSupport.loadCGImage(path: path, maxSide: maxSide) else {
            throw NSError(domain: "SemanticSearchEngine", code: 12, userInfo: [NSLocalizedDescriptionKey: "无法解码图片"])
        }
        if isWeMM && quickFill && max(cg.width, cg.height) > WeMMRuntime.ImageDetail.quick.rawValue {
            return (try WeMMRuntime.shared.image(cg, packId: packId, detail: .quick), true)
        }
        return (try encodeImage(cgImage: cg, packId: packId), false)
    }

    /// Encodes a pre-decoded `CGImage` (used by video keyframe extraction and RoI region search)
    /// using aspect-ratio preserving Letterbox preprocessing.
    func encodeImage(cgImage: CGImage, packId: String) throws -> [Float] {
        if AIModelManager.spec(for: packId)?.isWeMM == true {
            return try WeMMRuntime.shared.image(cgImage, packId: packId)
        }
        return try encodeImage(cgImage: cgImage, info: getImageModel(packId: packId))
    }

    /// Crops a top-left normalized `[0, 1]` region of interest from `path` and encodes it via SigLIP 2.
    func encodeImageRegion(path: String, normalizedRect: CGRect, packId: String) throws -> [Float] {
        guard let cg = AICoreMLSupport.loadCGImage(path: path, maxSide: 2048),
              let cropped = AICoreMLSupport.cropNormalizedTopLeft(cg, normalizedRect: normalizedRect)
        else {
            throw NSError(domain: "SemanticSearchEngine", code: 12, userInfo: [NSLocalizedDescriptionKey: "无法裁剪局部区域图像"])
        }
        return try encodeImage(cgImage: cropped, packId: packId)
    }

    private func encodeImage(cgImage cg: CGImage, info: ImageModelSnapshot) throws -> [Float] {
        let sz = info.size
        let provider: MLFeatureProvider
        if info.isImage {
            guard let pb = AICoreMLSupport.makeBGRA32PixelBuffer(from: cg, size: sz, letterbox: true) else {
                throw NSError(domain: "SemanticSearchEngine", code: 13, userInfo: [NSLocalizedDescriptionKey: "PixelBuffer 构建失败"])
            }
            provider = try MLDictionaryFeatureProvider(dictionary: [info.inputName: MLFeatureValue(pixelBuffer: pb)])
        } else {
            guard let arr = Self.makeImageTensor(from: cg, size: sz, mean: info.mean, std: info.std) else {
                throw NSError(domain: "SemanticSearchEngine", code: 14, userInfo: [NSLocalizedDescriptionKey: "图像张量构建失败"])
            }
            provider = try MLDictionaryFeatureProvider(dictionary: [info.inputName: MLFeatureValue(multiArray: arr)])
        }

        let out = try info.model.prediction(from: provider)
        guard let vec = AICoreMLSupport.extractNormalizedVector(from: out, preferredKey: info.outputName, expectedDim: info.dim) else {
            throw NSError(domain: "SemanticSearchEngine", code: 15, userInfo: [NSLocalizedDescriptionKey: "未输出有效图像向量"])
        }
        return vec
    }

    func encodeText(_ rawText: String, packId: String) throws -> [Float] {
        let cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }

        let cacheKey = "\(packId)|\(cleaned)"
        if let hit = lock.withLock({ () -> [Float]? in
            guard let vec = textCache[cacheKey] else { return nil }
            if let idx = textCacheOrder.firstIndex(of: cacheKey) {
                textCacheOrder.remove(at: idx)
                textCacheOrder.append(cacheKey)
            }
            return vec
        }) {
            return hit
        }

        let vec: [Float]
        if AIModelManager.spec(for: packId)?.isWeMM == true {
            vec = try WeMMRuntime.shared.text(cleaned, packId: packId)
        } else {
            let info = try getTextModel(packId: packId)
            let ids = info.tok.encode(cleaned, lowercase: info.lowercase, maxLength: info.maxLen)
            let arr = try MLMultiArray(
                shape: [1, NSNumber(value: info.maxLen)],
                dataType: info.isInt32 ? .int32 : .float32
            )
            if info.isInt32 {
                let ptr = arr.dataPointer.assumingMemoryBound(to: Int32.self)
                for i in 0..<info.maxLen {
                    ptr[i] = i < ids.count ? ids[i] : 0
                }
            } else {
                let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
                for i in 0..<info.maxLen {
                    ptr[i] = Float(i < ids.count ? ids[i] : 0)
                }
            }

            let provider = try MLDictionaryFeatureProvider(dictionary: [info.inputName: MLFeatureValue(multiArray: arr)])
            let out = try info.model.prediction(from: provider)
            guard let result = AICoreMLSupport.extractNormalizedVector(from: out, preferredKey: info.outputName, expectedDim: info.dim) else {
                throw NSError(domain: "SemanticSearchEngine", code: 16, userInfo: [NSLocalizedDescriptionKey: "未输出有效文本向量"])
            }
            vec = result
        }

        lock.withLock {
            if textCache[cacheKey] == nil {
                textCacheOrder.append(cacheKey)
                while textCacheOrder.count > Self.textCacheLimit {
                    let evict = textCacheOrder.removeFirst()
                    textCache.removeValue(forKey: evict)
                }
            }
            textCache[cacheKey] = vec
        }
        return vec
    }

    /// Encodes a free-form search query using bilingual prompt ensembling for short concepts,
    /// while encoding longer natural sentences directly to preserve exact semantics.
    func encodeQueryText(_ rawQuery: String, packId: String) throws -> [Float] {
        let cleaned = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }

        if AIModelManager.spec(for: packId)?.isWeMM == true {
            return try encodeText(cleaned, packId: packId)
        }
        let tokenCount = cleaned.split(whereSeparator: \.isWhitespace).count
        let isShortConcept = cleaned.count <= 14 && tokenCount <= 2
        guard isShortConcept else {
            return try encodeText(cleaned, packId: packId)
        }

        let cacheKey = "\(packId)|__q_ens__|\(cleaned.lowercased())"
        if let hit = lock.withLock({ textCache[cacheKey] }) {
            return hit
        }

        let prompts: [String]
        if Self.containsCJK(cleaned) {
            prompts = [
                cleaned,
                "一张关于\(cleaned)的照片或设计画面",
                "a photo or visual design of \(cleaned)",
            ]
        } else {
            prompts = [
                cleaned,
                "a photo of \(cleaned)",
                "a visual design or artwork of \(cleaned)",
            ]
        }

        var acc: [Float] = []
        var used = 0
        for p in prompts {
            if let v = try? encodeText(p, packId: packId), !v.isEmpty {
                if acc.isEmpty {
                    acc = v
                } else if v.count == acc.count {
                    vDSP_vadd(acc, 1, v, 1, &acc, 1, vDSP_Length(acc.count))
                }
                used += 1
            }
        }
        guard used > 0 else {
            return try encodeText(cleaned, packId: packId)
        }
        let norm = AICoreMLSupport.l2Normalize(acc)
        lock.withLock {
            if textCache[cacheKey] == nil {
                textCacheOrder.append(cacheKey)
                while textCacheOrder.count > Self.textCacheLimit {
                    let evict = textCacheOrder.removeFirst()
                    textCache.removeValue(forKey: evict)
                }
            }
            textCache[cacheKey] = norm
        }
        return norm
    }

    /// Encodes an individual tag with bilingual prompt ensembling and caches per tag
    /// (eliminating the legacy whole-list `tagBankKey` cache invalidation bug).
    func encodeTagEnsembled(_ rawTag: String, packId: String) throws -> [Float] {
        let clean = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [] }
        if AIModelManager.spec(for: packId)?.isWeMM == true { return try encodeText(clean, packId: packId) }
        let tagKey = "\(packId)|\(clean.lowercased())"

        if let hit = lock.withLock({ () -> [Float]? in
            guard let v = tagEmbeddingCache[tagKey] else { return nil }
            if let idx = tagEmbeddingOrder.firstIndex(of: tagKey) {
                tagEmbeddingOrder.remove(at: idx)
                tagEmbeddingOrder.append(tagKey)
            }
            return v
        }) {
            return hit
        }

        let prompts: [String]
        if Self.containsCJK(clean) {
            prompts = [
                "一张关于\(clean)的照片或设计作品",
                "\(clean) 风格的视觉素材",
                "a photo or design of \(clean)",
            ]
        } else {
            prompts = [
                "a photo of \(clean)",
                "a graphic design or artwork of \(clean)",
            ]
        }

        var acc: [Float] = []
        var validCount = 0
        for p in prompts {
            if let v = try? encodeText(p, packId: packId), !v.isEmpty {
                if acc.isEmpty {
                    acc = v
                } else if v.count == acc.count {
                    vDSP_vadd(acc, 1, v, 1, &acc, 1, vDSP_Length(acc.count))
                }
                validCount += 1
            }
        }
        guard validCount > 0 else { return [] }
        let norm = AICoreMLSupport.l2Normalize(acc)

        lock.withLock {
            if tagEmbeddingCache[tagKey] == nil {
                tagEmbeddingOrder.append(tagKey)
                while tagEmbeddingOrder.count > Self.tagEmbeddingLimit {
                    let evict = tagEmbeddingOrder.removeFirst()
                    tagEmbeddingCache.removeValue(forKey: evict)
                }
            }
            tagEmbeddingCache[tagKey] = norm
        }
        return norm
    }

    /// WeMM publishes normalized embeddings without a learned SigLIP logit scale.
    /// A zero scale in index metadata denotes a cosine score.
    static func relevance(_ cosine: Float, scale: Double, bias: Double) -> Float {
        if scale == 0 { return max(0, min(1, cosine)) }
        return Float(1 / (1 + exp(-(scale * Double(cosine) + bias))))
    }

    func scoreTagCandidates(imageVec: [Float], candidates: [String], packId: String) throws -> [TagSuggestion] {
        guard !imageVec.isEmpty, !candidates.isEmpty else { return [] }
        let d = imageVec.count

        var labels: [String] = []
        var matrix: [Float] = []
        labels.reserveCapacity(candidates.count)
        matrix.reserveCapacity(candidates.count * d)

        for c in candidates {
            if let v = try? encodeTagEnsembled(c, packId: packId), v.count == d {
                labels.append(c)
                matrix.append(contentsOf: v)
            }
        }

        let n = labels.count
        guard n > 0 else { return [] }
        var cosines = [Float](repeating: 0, count: n)
        matrix.withUnsafeBufferPointer { mPtr in
            imageVec.withUnsafeBufferPointer { qPtr in
                cosines.withUnsafeMutableBufferPointer { oPtr in
                    guard let mp = mPtr.baseAddress, let qp = qPtr.baseAddress, let op = oPtr.baseAddress else { return }
                    vDSP_mmul(mp, 1, qp, 1, op, 1, vDSP_Length(n), 1, vDSP_Length(d))
                }
            }
        }

        let cal = calibrationParams(packId: packId)
        var out: [TagSuggestion] = []
        out.reserveCapacity(n)
        for i in 0..<n {
            let prob = Self.relevance(cosines[i], scale: cal.scale, bias: cal.bias)
            out.append(TagSuggestion(tag: labels[i], confidence: prob))
        }
        out.sort { $0.confidence > $1.confidence }
        return out
    }

    private static func containsCJK(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
            {
                return true
            }
        }
        return false
    }

    /// Builds an NCHW normalized FP32 tensor with aspect-ratio preserving Letterbox centered padding
    /// (neutral mid-gray `0.5` maps cleanly to `0.0` under SigLIP's `mean=0.5, std=0.5`).
    private static func makeImageTensor(
        from cg: CGImage,
        size: Int,
        mean: (Float, Float, Float),
        std: (Float, Float, Float)
    ) -> MLMultiArray? {
        let count = size * size
        var rgba = [UInt8](repeating: 128, count: count * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ok: Bool = rgba.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: size,
                      height: size,
                      bitsPerComponent: 8,
                      bytesPerRow: size * 4,
                      space: cs,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  )
            else { return false }
            AICoreMLSupport.drawLetterboxed(cg: cg, into: ctx, targetSize: size, padGray: 0.5)
            return true
        }
        guard ok else { return nil }

        guard let arr = try? MLMultiArray(shape: [1, 3, NSNumber(value: size), NSNumber(value: size)], dataType: .float32) else {
            return nil
        }
        let dst = arr.dataPointer.assumingMemoryBound(to: Float.self)
        let scaleR: Float = 1.0 / (255.0 * max(1e-5, std.0))
        let scaleG: Float = 1.0 / (255.0 * max(1e-5, std.1))
        let scaleB: Float = 1.0 / (255.0 * max(1e-5, std.2))
        let biasR: Float = -mean.0 / max(1e-5, std.0)
        let biasG: Float = -mean.1 / max(1e-5, std.1)
        let biasB: Float = -mean.2 / max(1e-5, std.2)

        rgba.withUnsafeBufferPointer { srcBuf in
            guard let src = srcBuf.baseAddress else { return }
            var rScale = scaleR
            var gScale = scaleG
            var bScale = scaleB
            var rBias = biasR
            var gBias = biasG
            var bBias = biasB
            vDSP_vfltu8(src, 4, dst, 1, vDSP_Length(count))
            vDSP_vsmsa(dst, 1, &rScale, &rBias, dst, 1, vDSP_Length(count))
            let gDst = dst.advanced(by: count)
            vDSP_vfltu8(src.advanced(by: 1), 4, gDst, 1, vDSP_Length(count))
            vDSP_vsmsa(gDst, 1, &gScale, &gBias, gDst, 1, vDSP_Length(count))
            let bDst = dst.advanced(by: count * 2)
            vDSP_vfltu8(src.advanced(by: 2), 4, bDst, 1, vDSP_Length(count))
            vDSP_vsmsa(bDst, 1, &bScale, &bBias, bDst, 1, vDSP_Length(count))
        }
        return arr
    }
}

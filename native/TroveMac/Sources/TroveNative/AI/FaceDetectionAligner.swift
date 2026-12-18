import Accelerate
import AppKit
import CoreGraphics
import CoreML
import Foundation
@preconcurrency import Vision

final class FaceCoreMLRuntime: @unchecked Sendable {
    private let lock = NSLock()
    private var loadedPackId: String?
    private var model: MLModel?
    private var inputName: String = "faceImage"
    private var inputIsImage: Bool = true
    private var inputIsNCHW: Bool = true
    private var outputName: String = "embedding"

    func reset() {
        lock.withLock {
            loadedPackId = nil
            model = nil
        }
    }

    private struct ModelSnapshot {
        let model: MLModel
        let inputName: String
        let isImage: Bool
        let isNCHW: Bool
        let outputName: String
    }

    static func validateKPRPE(_ description: MLModelDescription) throws {
        func accepts(_ feature: MLFeatureDescription?, _ shape: [Int]) -> Bool {
            guard let array = feature?.multiArrayConstraint else { return false }
            return array.dataType == .float32 && array.shape.map { $0.intValue } == shape
        }
        let inputs = description.inputDescriptionsByName
        guard inputs.count == 2, accepts(inputs["face"], [1, 3, 112, 112]),
              accepts(inputs["keypoints"], [1, 5, 2]),
              accepts(description.outputDescriptionsByName["embedding"], [1, 512]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    private func getModel(spec: AIModelPackSpec) throws -> ModelSnapshot {
        if let hit: ModelSnapshot = lock.withLock({
            guard loadedPackId == spec.id, let model else { return nil }
            return ModelSnapshot(
                model: model,
                inputName: inputName,
                isImage: inputIsImage,
                isNCHW: inputIsNCHW,
                outputName: outputName
            )
        }) {
            return hit
        }

        guard AIModelManager.isPackReady(spec.id) else {
            throw NSError(
                domain: "FaceRecognitionEngine",
                code: 20,
                userInfo: [NSLocalizedDescriptionKey: "人脸识别模型尚未安装（\(spec.name)）"]
            )
        }

        // Load compiled CoreML model outside NSLock, preferring ANE+CPU to avoid contending with Metal 120Hz GPU.
        let url = AIModelManager.compiledModelURL(packId: spec.id, key: "face")
        let m = try AICoreMLSupport.loadCompiledMLModel(at: url)
        var inName = "faceImage"
        var isImg = true
        var isNCHW = true
        var outName = "embedding"
        let inputs = m.modelDescription.inputDescriptionsByName
        if spec.id == AIModelManager.faceKPRPEId {
            try Self.validateKPRPE(m.modelDescription)
            inName = "face"
            isImg = false
        } else if let (k, desc) = inputs.first {
            inName = k
            isImg = (desc.type == .image)
            if let ma = desc.multiArrayConstraint {
                let shp = ma.shape.map { $0.intValue }
                isNCHW = !(shp.count == 4 && shp[3] == 3)
            }
        }
        if spec.id != AIModelManager.faceKPRPEId, let out = m.modelDescription.outputDescriptionsByName.first {
            outName = out.key
        }

        return lock.withLock {
            if loadedPackId == spec.id, let existing = model {
                return ModelSnapshot(
                    model: existing,
                    inputName: inputName,
                    isImage: inputIsImage,
                    isNCHW: inputIsNCHW,
                    outputName: outputName
                )
            }
            self.model = m
            self.loadedPackId = spec.id
            self.inputName = inName
            self.inputIsImage = isImg
            self.inputIsNCHW = isNCHW
            self.outputName = outName
            return ModelSnapshot(
                model: m,
                inputName: inName,
                isImage: isImg,
                isNCHW: isNCHW,
                outputName: outName
            )
        }
    }

    func embed(aligned112RGBA: [UInt8], keypoints: [Float], spec: AIModelPackSpec) throws -> [Float] {
        let info = try getModel(spec: spec)
        let provider: MLFeatureProvider
        if info.isImage {
            guard let pb = AICoreMLSupport.makeBGRA32PixelBuffer(rgba: aligned112RGBA, size: 112) else {
                throw NSError(domain: "FaceRecognitionEngine", code: 21, userInfo: [NSLocalizedDescriptionKey: "Face PixelBuffer 创建失败"])
            }
            provider = try MLDictionaryFeatureProvider(dictionary: [info.inputName: MLFeatureValue(pixelBuffer: pb)])
        } else {
            guard let ma = Self.makeFaceMultiArray(
                rgba: aligned112RGBA,
                size: 112,
                isNCHW: info.isNCHW,
                colorOrder: spec.colorOrder,
                norm: spec.inputNorm
            ) else {
                throw NSError(domain: "FaceRecognitionEngine", code: 22, userInfo: [NSLocalizedDescriptionKey: "Face MultiArray 创建失败"])
            }
            var features = [info.inputName: MLFeatureValue(multiArray: ma)]
            if spec.id == AIModelManager.faceKPRPEId {
                guard keypoints.count == 10, keypoints.allSatisfy(\.isFinite) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let landmarks = try MLMultiArray(shape: [1, 5, 2], dataType: .float32)
                for (index, value) in keypoints.enumerated() { landmarks[index] = NSNumber(value: value) }
                features["keypoints"] = MLFeatureValue(multiArray: landmarks)
            }
            provider = try MLDictionaryFeatureProvider(dictionary: features)
        }
        let out = try info.model.prediction(from: provider)
        guard let vec = AICoreMLSupport.extractNormalizedVector(from: out, preferredKey: info.outputName, expectedDim: spec.dim) else {
            throw NSError(domain: "FaceRecognitionEngine", code: 23, userInfo: [NSLocalizedDescriptionKey: "人脸嵌入输出无效"])
        }
        return vec
    }

    private static func makeFaceMultiArray(
        rgba: [UInt8],
        size: Int,
        isNCHW: Bool,
        colorOrder: AIModelColorOrder,
        norm: AIModelInputNorm
    ) -> MLMultiArray? {
        let shape: [NSNumber] = isNCHW
            ? [1, 3, NSNumber(value: size), NSNumber(value: size)]
            : [1, NSNumber(value: size), NSNumber(value: size), 3]
        guard let arr = try? MLMultiArray(shape: shape, dataType: .float32) else { return nil }
        let dst = arr.dataPointer.assumingMemoryBound(to: Float.self)
        let count = size * size
        let scale: Float = (norm == .minusOneToOne) ? (1.0 / 127.5) : 1.0
        let bias: Float = (norm == .minusOneToOne) ? -1.0 : 0.0
        let c0 = (colorOrder == .bgr) ? 2 : 0
        let c1 = 1
        let c2 = (colorOrder == .bgr) ? 0 : 2

        if isNCHW {
            for i in 0..<count {
                let s = i * 4
                dst[i] = Float(rgba[s + c0]) * scale + bias
                dst[count + i] = Float(rgba[s + c1]) * scale + bias
                dst[count * 2 + i] = Float(rgba[s + c2]) * scale + bias
            }
        } else {
            for i in 0..<count {
                let s = i * 4
                let d = i * 3
                dst[d] = Float(rgba[s + c0]) * scale + bias
                dst[d + 1] = Float(rgba[s + c1]) * scale + bias
                dst[d + 2] = Float(rgba[s + c2]) * scale + bias
            }
        }
        return arr
    }
}

/// Vision Rev 3 face landmark/quality detector + 5-point Umeyama vImage affine aligner + portrait cropper.
enum FaceDetectionAligner {
    /// Incremented whenever the portrait thumbnail framing algorithm improves so existing
    /// cached face crops that were affected can be seamlessly regenerated in the background.
    /// v3: guards migration against premature version stamping when Apple Photos TCC / decode isn't ready yet.
    static let portraitCropVersion: Int = 3

    private static let arcFaceDst: [(Double, Double)] = [
        (38.2946, 51.6963),
        (73.5318, 51.5014),
        (56.0252, 71.7366),
        (41.5493, 92.3655),
        (70.7299, 92.2041),
    ]

    struct DetectOutcome: Sendable {
        let faces: [(FaceRecord, [Float], Data?)]
        let embedError: String?
        let imageDecoded: Bool
        let isDegradedPreview: Bool

        var canIndex: Bool {
            imageDecoded && (!faces.isEmpty || (!isDegradedPreview && embedError == nil))
        }

        init(
            faces: [(FaceRecord, [Float], Data?)],
            embedError: String?,
            imageDecoded: Bool = true,
            isDegradedPreview: Bool = false
        ) {
            self.faces = faces
            self.embedError = embedError
            self.imageDecoded = imageDecoded
            self.isDegradedPreview = isDegradedPreview
        }
    }

    static func detectAlignAndEmbedSync(
        itemId: String,
        imagePath: String,
        minQuality: Float,
        minWidth: Float,
        runtime: FaceCoreMLRuntime,
        spec: AIModelPackSpec
    ) -> DetectOutcome {
        guard let loaded = AICoreMLSupport.loadCGImageWithMeta(path: imagePath, maxSide: 1280) else {
            return DetectOutcome(faces: [], embedError: nil, imageDecoded: false, isDegradedPreview: false)
        }
        let cgImg = loaded.cgImage
        let width = cgImg.width
        let height = cgImg.height
        let isDegraded = loaded.isDegraded

        let lmReq = VNDetectFaceLandmarksRequest()
        lmReq.revision = VNDetectFaceLandmarksRequestRevision3
        let qReq = VNDetectFaceCaptureQualityRequest()
        if #available(macOS 14.0, *) {
            qReq.revision = VNDetectFaceCaptureQualityRequestRevision3
        } else {
            qReq.revision = VNDetectFaceCaptureQualityRequestRevision2
        }

        let handler = VNImageRequestHandler(cgImage: cgImg, options: [:])
        do {
            try handler.perform([lmReq, qReq])
        } catch {
            return DetectOutcome(
                faces: [],
                embedError: nil,
                imageDecoded: false,
                isDegradedPreview: isDegraded
            )
        }

        guard let obsList = lmReq.results, !obsList.isEmpty else {
            return DetectOutcome(faces: [], embedError: nil, imageDecoded: true, isDegradedPreview: isDegraded)
        }
        let qualList = qReq.results ?? []

        var results: [(FaceRecord, [Float], Data?)] = []
        var firstEmbedError: String? = nil
        let imgSize = CGSize(width: width, height: height)
        // Vision reads CGImage directly. Only alignment and portrait crops need a shared RGBA copy.
        lazy var pixels = AICoreMLSupport.rgbaPixels(cgImg)

        for obs in obsList {
            let bb = obs.boundingBox
            let x1 = Float(bb.minX) * Float(width)
            let x2 = Float(bb.maxX) * Float(width)
            let y1 = Float(1.0 - bb.maxY) * Float(height)
            let y2 = Float(1.0 - bb.minY) * Float(height)
            let bw = x2 - x1
            let bh = y2 - y1
            if bw < minWidth || bh < minWidth { continue }

            var quality = obs.faceCaptureQuality ?? 0.60
            for qObs in qualList {
                if iou(bb, qObs.boundingBox) > 0.5, let fq = qObs.faceCaptureQuality {
                    quality = fq
                    break
                }
            }
            if quality < minQuality { continue }
            guard let rgba = pixels else {
                return DetectOutcome(faces: [], embedError: nil, imageDecoded: false, isDegradedPreview: isDegraded)
            }

            let yaw = obs.yaw?.floatValue ?? 0
            let pts5 = extract5Points(obs: obs, imageSize: imgSize, x1: x1, y1: y1, bw: bw, bh: bh)
            let aligned = warpUmeyama112(rgba: rgba, width: width, height: height, srcPts: pts5)
            let emb: [Float]
            do {
                emb = try runtime.embed(aligned112RGBA: aligned.pixels, keypoints: aligned.keypoints, spec: spec)
                guard emb.count == spec.dim else {
                    if firstEmbedError == nil { firstEmbedError = "人脸向量维度不匹配" }
                    continue
                }
            } catch {
                if firstEmbedError == nil { firstEmbedError = error.localizedDescription }
                continue
            }

            let portraitJPEG = cropPortrait160JPEG(rgba: rgba, width: width, height: height, x1: x1, y1: y1, x2: x2, y2: y2)
            let bn: [Float] = [
                max(0, min(1, x1 / Float(width))),
                max(0, min(1, y1 / Float(height))),
                max(0, min(1, bw / Float(width))),
                max(0, min(1, bh / Float(height))),
            ]
            let rec = FaceRecord(
                i: itemId,
                b: [round2(x1), round2(y1), round2(x2), round2(y2)],
                bn: bn,
                q: (quality * 10000).rounded() / 10000,
                w: round2(bw),
                yaw: (yaw * 1000).rounded() / 1000,
                p: "",
                pinned: nil,
                ignored: nil,
                cover: nil
            )
            results.append((rec, emb, portraitJPEG))
        }
        return DetectOutcome(
            faces: results,
            embedError: firstEmbedError,
            imageDecoded: true,
            isDegradedPreview: isDegraded
        )
    }

    private static func round2(_ v: Float) -> Float {
        (v * 100).rounded() / 100
    }

    private static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        if inter.isNull || inter.isEmpty { return 0 }
        let ia = inter.width * inter.height
        let ua = a.width * a.height + b.width * b.height - ia
        return ua > 1e-6 ? ia / ua : 0
    }

    private static func extract5Points(
        obs: VNFaceObservation,
        imageSize: CGSize,
        x1: Float,
        y1: Float,
        bw: Float,
        bh: Float
    ) -> [(Double, Double)] {
        let h = Double(imageSize.height)
        func toTopLeft(_ pt: CGPoint) -> (Double, Double) {
            (Double(pt.x), h - Double(pt.y))
        }
        func centroid(_ region: VNFaceLandmarkRegion2D?) -> (Double, Double)? {
            guard let region, region.pointCount > 0 else { return nil }
            let pts = region.pointsInImage(imageSize: imageSize)
            var sx = 0.0, sy = 0.0
            for p in pts {
                let tl = toTopLeft(p)
                sx += tl.0
                sy += tl.1
            }
            let n = Double(pts.count)
            return (sx / n, sy / n)
        }

        let lm = obs.landmarks
        var le = centroid(lm?.leftPupil) ?? centroid(lm?.leftEye)
            ?? (Double(x1 + bw * 0.32), Double(y1 + bh * 0.38))
        var re = centroid(lm?.rightPupil) ?? centroid(lm?.rightEye)
            ?? (Double(x1 + bw * 0.68), Double(y1 + bh * 0.38))
        if le.0 > re.0 { swap(&le, &re) }

        let nose: (Double, Double) = {
            if let crest = lm?.noseCrest, crest.pointCount > 0 {
                let pts = crest.pointsInImage(imageSize: imageSize)
                if let last = pts.last { return toTopLeft(last) }
            }
            if let nReg = centroid(lm?.nose) { return nReg }
            return (Double(x1 + bw * 0.50), Double(y1 + bh * 0.58))
        }()

        let (lmouth, rmouth): ((Double, Double), (Double, Double)) = {
            if let lips = lm?.outerLips, lips.pointCount >= 2 {
                let pts = lips.pointsInImage(imageSize: imageSize).map(toTopLeft)
                if let minP = pts.min(by: { $0.0 < $1.0 }),
                   let maxP = pts.max(by: { $0.0 < $1.0 })
                {
                    return (minP, maxP)
                }
            }
            return (
                (Double(x1 + bw * 0.34), Double(y1 + bh * 0.78)),
                (Double(x1 + bw * 0.66), Double(y1 + bh * 0.78))
            )
        }()

        return [le, re, nose, lmouth, rmouth]
    }

    /// SIMD-accelerated vImage affine warp using a top-left origin forward similarity transform
    /// `(u = c*sx - s*sy + tx, v = s*sx + c*sy + ty)`, converted to vImage's bottom-left coordinates.
    private static func warpAffineRGBA(
        rgba: [UInt8],
        width: Int,
        height: Int,
        outSize: Int,
        c: Double,
        s: Double,
        tx: Double,
        ty: Double
    ) -> [UInt8] {
        var out = [UInt8](repeating: 255, count: outSize * outSize * 4)
        var transform = vImage_AffineTransform_Double(
            a: c,
            b: -s,
            c: s,
            d: c,
            tx: tx - s * Double(height),
            ty: Double(outSize) - c * Double(height) - ty
        )
        let backColor: [UInt8] = [30, 30, 30, 255]
        rgba.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                guard let sBase = srcRaw.baseAddress, let dBase = dstRaw.baseAddress else { return }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: sBase),
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: width * 4
                )
                var dstBuf = vImage_Buffer(
                    data: dBase,
                    height: vImagePixelCount(outSize),
                    width: vImagePixelCount(outSize),
                    rowBytes: outSize * 4
                )
                _ = vImageAffineWarpD_ARGB8888(
                    &srcBuf,
                    &dstBuf,
                    nil,
                    &transform,
                    backColor,
                    vImage_Flags(kvImageEdgeExtend | kvImageHighQualityResampling)
                )
            }
        }
        return out
    }

    /// Closed-form 2D orientation-preserving Umeyama similarity transform + vImage 112x112 warp.
    private static func warpUmeyama112(
        rgba: [UInt8],
        width: Int,
        height: Int,
        srcPts: [(Double, Double)]
    ) -> (pixels: [UInt8], keypoints: [Float]) {
        let n = Double(srcPts.count)
        var msx = 0.0, msy = 0.0, mdx = 0.0, mdy = 0.0
        for i in 0..<srcPts.count {
            msx += srcPts[i].0
            msy += srcPts[i].1
            mdx += arcFaceDst[i].0
            mdy += arcFaceDst[i].1
        }
        msx /= n; msy /= n; mdx /= n; mdy /= n

        var a = 0.0, b = 0.0, denom = 0.0
        for i in 0..<srcPts.count {
            let sx = srcPts[i].0 - msx
            let sy = srcPts[i].1 - msy
            let dx = arcFaceDst[i].0 - mdx
            let dy = arcFaceDst[i].1 - mdy
            a += sx * dx + sy * dy
            b += sx * dy - sy * dx
            denom += sx * sx + sy * sy
        }
        let c = denom > 1e-9 ? (a / denom) : 1.0
        let s = denom > 1e-9 ? (b / denom) : 0.0
        let tx = mdx - (c * msx - s * msy)
        let ty = mdy - (s * msx + c * msy)

        // KP-RPE expects detected landmarks in the coordinate space of its input.
        // Apply the same similarity transform as the pixels, keeping pose residuals.
        var points = [Float]()
        points.reserveCapacity(srcPts.count * 2)
        for (x, y) in srcPts {
            let alignedX = c * x - s * y + tx
            let alignedY = s * x + c * y + ty
            points.append(Float(alignedX / 112.0))
            points.append(Float(alignedY / 112.0))
        }
        let pixels = warpAffineRGBA(rgba: rgba, width: width, height: height, outSize: 112, c: c, s: s, tx: tx, ty: ty)
        return (pixels, points)
    }

    /// Computes a strictly in-bounds square portrait crop rect inside `[0, width] × [0, height]`
    /// so avatar thumbnails never sample outside the image or stretch border pixels.
    ///
    /// Strategy:
    /// 1. Prefer `idealSide = faceSpan * 1.65` with a gentle `4%` upward headroom bias when the image has room.
    /// 2. If the ideal square would cross any image edge, first tighten `side` (down to `minTightSide = faceSpan * 1.18`)
    ///    so the face stays genuinely centered without any edge extension.
    /// 3. Only if the face sits closer to an edge than `minTightSide / 2`, keep `minTightSide` (capped to `min(W, H)`)
    ///    and clamp `(sx0, sy0)` strictly inside `[0, W - side] × [0, H - side]` so the whole face remains unclipped
    ///    inside circular avatars and zero edge pixels are ever stretched.
    static func computePortraitCropRect(
        width: Int,
        height: Int,
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float
    ) -> CGRect {
        let w = Double(max(1, width))
        let h = Double(max(1, height))
        let maxImgSide = min(w, h)

        let fx1 = max(0.0, min(w, Double(x1)))
        let fy1 = max(0.0, min(h, Double(y1)))
        let fx2 = max(fx1, min(w, Double(x2)))
        let fy2 = max(fy1, min(h, Double(y2)))
        let fw = max(1.0, fx2 - fx1)
        let fh = max(1.0, fy2 - fy1)
        let faceSpan = max(fw, fh)

        let idealSide = min(maxImgSide, max(4.0, faceSpan * 1.65))
        let minTightSide = min(maxImgSide, max(4.0, faceSpan * 1.18))

        let cx = (fx1 + fx2) * 0.5
        let rawCy = (fy1 + fy2) * 0.5
        let desiredUpShift = fh * 0.04
        let effectiveUpShift = max(0.0, min(desiredUpShift, rawCy - idealSide * 0.5))
        let cy = rawCy - effectiveUpShift

        // Largest square strictly inside [0, w] x [0, h] that keeps (cx, cy) centered.
        let maxCenteredHalf = max(0.0, min(min(cx, w - cx), min(cy, h - cy)))
        let maxCenteredSide = maxCenteredHalf * 2.0

        // Prefer exact centering by tightening zoom smoothly between idealSide and minTightSide;
        // never shrink below minTightSide so close-edge faces stay unclipped inside circular avatars.
        let side = min(maxImgSide, max(minTightSide, min(idealSide, maxCenteredSide)))

        let half = side * 0.5
        let sx0 = max(0.0, min(w - side, cx - half))
        let sy0 = max(0.0, min(h - side, cy - half))
        return CGRect(x: sx0, y: sy0, width: side, height: side)
    }

    /// Returns `true` if the legacy unbounded `1.65×` portrait crop would cross (or nearly touch)
    /// any image boundary, causing `kvImageEdgeExtend` border smearing.
    static func legacyPortraitCropExceededBounds(
        width: Int,
        height: Int,
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float
    ) -> Bool {
        let w = Double(max(1, width))
        let h = Double(max(1, height))
        let cx = Double(x1 + x2) * 0.5
        let cy = Double(y1 + y2) * 0.5 - Double(y2 - y1) * 0.04
        let side = max(4.0, max(Double(x2 - x1), Double(y2 - y1)) * 1.65)
        let half = side * 0.5
        let margin = 1.0
        return (cx - half) < margin
            || (cy - half) < margin
            || (cx + half) > (w - margin)
            || (cy + half) > (h - margin)
    }

    /// In-memory prefilter for background crop migration: estimates detection-frame dimensions from
    /// `b` and `bn` so only faces whose legacy crop crossed an edge need image decoding.
    static func legacyPortraitCropMayExceedBounds(face: FaceRecord) -> Bool {
        guard face.b.count == 4 else { return true }
        let x1 = face.b[0]
        let y1 = face.b[1]
        let x2 = face.b[2]
        let y2 = face.b[3]
        let bw = x2 - x1
        let bh = y2 - y1
        guard bw > 1e-3, bh > 1e-3,
              let bn = face.bn, bn.count == 4,
              bn[2] > 1e-4, bn[3] > 1e-4
        else {
            return true
        }
        let estW = Int((Double(bw) / Double(bn[2])).rounded())
        let estH = Int((Double(bh) / Double(bn[3])).rounded())
        guard estW >= 8, estH >= 8 else { return true }
        return legacyPortraitCropExceededBounds(
            width: estW,
            height: estH,
            x1: x1,
            y1: y1,
            x2: x2,
            y2: y2
        )
    }

    /// Decodes `imagePath` once and re-renders zero-stretch `160×160` portrait thumbnails for the
    /// requested face rows without re-running Vision detection or CoreML embeddings.
    static func regeneratePortraitCropsSync(
        imagePath: String,
        faces: [(row: Int, bn: [Float]?, b: [Float])]
    ) -> [(row: Int, jpeg: Data)] {
        guard !faces.isEmpty,
              let loaded = AICoreMLSupport.loadCGImageAndRGBAWithMeta(path: imagePath, maxSide: 1280)
        else {
            return []
        }
        let rgba = loaded.rgba
        let width = loaded.width
        let height = loaded.height
        guard width > 0, height > 0 else { return [] }

        var out: [(row: Int, jpeg: Data)] = []
        out.reserveCapacity(faces.count)
        for f in faces {
            let x1: Float
            let y1: Float
            let x2: Float
            let y2: Float
            if f.b.count == 4,
               let bn = f.bn, bn.count == 4,
               bn[2] > 1e-4, bn[3] > 1e-4,
               (f.b[2] - f.b[0]) > 1e-3, (f.b[3] - f.b[1]) > 1e-3
            {
                // Reconstruct exact detection-frame dimensions from (b, bn) so faces with
                // negative x1/y1 preserve their true chin/cheek coordinates without clamping shift.
                let detW = (f.b[2] - f.b[0]) / bn[2]
                let detH = (f.b[3] - f.b[1]) / bn[3]
                let sx = Float(width) / detW
                let sy = Float(height) / detH
                x1 = f.b[0] * sx
                y1 = f.b[1] * sy
                x2 = f.b[2] * sx
                y2 = f.b[3] * sy
            } else if let bn = f.bn, bn.count == 4, bn[2] > 0, bn[3] > 0 {
                x1 = bn[0] * Float(width)
                y1 = bn[1] * Float(height)
                x2 = (bn[0] + bn[2]) * Float(width)
                y2 = (bn[1] + bn[3]) * Float(height)
            } else if f.b.count == 4 {
                x1 = f.b[0]
                y1 = f.b[1]
                x2 = f.b[2]
                y2 = f.b[3]
            } else {
                continue
            }
            if let jpeg = cropPortrait160JPEG(
                rgba: rgba,
                width: width,
                height: height,
                x1: x1,
                y1: y1,
                x2: x2,
                y2: y2
            ) {
                out.append((f.row, jpeg))
            }
        }
        return out
    }

    static func cropPortrait160JPEG(
        rgba: [UInt8],
        width: Int,
        height: Int,
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float
    ) -> Data? {
        let cropRect = computePortraitCropRect(
            width: width,
            height: height,
            x1: x1,
            y1: y1,
            x2: x2,
            y2: y2
        )
        let sx0 = Double(cropRect.minX)
        let sy0 = Double(cropRect.minY)
        let side = max(1.0, Double(cropRect.width))

        let outSz = 160
        let invScale = Double(outSz) / side
        let outRGBA = warpAffineRGBA(
            rgba: rgba,
            width: width,
            height: height,
            outSize: outSz,
            c: invScale,
            s: 0.0,
            tx: -sx0 * invScale,
            ty: -sy0 * invScale
        )

        let cs = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(outRGBA) as CFData),
              let cg = CGImage(
                  width: outSz,
                  height: outSz,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: outSz * 4,
                  space: cs,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else { return nil }

        let rep = NSBitmapImageRep(cgImage: cg)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }
}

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
        if let (k, desc) = m.modelDescription.inputDescriptionsByName.first {
            inName = k
            isImg = (desc.type == .image)
            if let ma = desc.multiArrayConstraint {
                let shp = ma.shape.map { $0.intValue }
                isNCHW = !(shp.count == 4 && shp[3] == 3)
            }
        }
        if let out = m.modelDescription.outputDescriptionsByName.first {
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

    func embed(aligned112RGBA: [UInt8], spec: AIModelPackSpec) throws -> [Float] {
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
            provider = try MLDictionaryFeatureProvider(dictionary: [info.inputName: MLFeatureValue(multiArray: ma)])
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
    }

    static func detectAlignAndEmbedSync(
        itemId: String,
        imagePath: String,
        minQuality: Float,
        minWidth: Float,
        runtime: FaceCoreMLRuntime,
        spec: AIModelPackSpec
    ) -> DetectOutcome {
        guard let (cgImg, rgba, width, height) = AICoreMLSupport.loadCGImageAndRGBA(path: imagePath, maxSide: 1280) else {
            return DetectOutcome(faces: [], embedError: nil)
        }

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
            return DetectOutcome(faces: [], embedError: nil)
        }

        guard let obsList = lmReq.results, !obsList.isEmpty else {
            return DetectOutcome(faces: [], embedError: nil)
        }
        let qualList = qReq.results ?? []

        var results: [(FaceRecord, [Float], Data?)] = []
        var firstEmbedError: String? = nil
        let imgSize = CGSize(width: width, height: height)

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

            let yaw = obs.yaw?.floatValue ?? 0
            let pts5 = extract5Points(obs: obs, imageSize: imgSize, x1: x1, y1: y1, bw: bw, bh: bh)
            let aligned = warpUmeyama112(rgba: rgba, width: width, height: height, srcPts: pts5)
            let emb: [Float]
            do {
                emb = try runtime.embed(aligned112RGBA: aligned, spec: spec)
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
        return DetectOutcome(faces: results, embedError: firstEmbedError)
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
        ty: Double,
        edgeExtend: Bool = true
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
        let borderFlag = edgeExtend ? kvImageEdgeExtend : kvImageBackgroundColorFill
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
                    vImage_Flags(borderFlag | kvImageHighQualityResampling)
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
    ) -> [UInt8] {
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

        return warpAffineRGBA(rgba: rgba, width: width, height: height, outSize: 112, c: c, s: s, tx: tx, ty: ty)
    }

    /// Computes an aspect-preserving 1:1 square crop window centered on the detected face
    /// and strictly clamped inside `[0, imageWidth] x [0, imageHeight]` so boundary faces or
    /// narrow/close-up images never stretch or smear edge pixels.
    static func computePortraitCropRect(
        imageWidth: Int,
        imageHeight: Int,
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float,
        padFactor: Double = 1.65
    ) -> (sx0: Double, sy0: Double, side: Double) {
        let imgW = max(1.0, Double(imageWidth))
        let imgH = max(1.0, Double(imageHeight))
        let minDim = min(imgW, imgH)

        let bx1 = max(0.0, min(imgW, Double(min(x1, x2))))
        let bx2 = max(0.0, min(imgW, Double(max(x1, x2))))
        let by1 = max(0.0, min(imgH, Double(min(y1, y2))))
        let by2 = max(0.0, min(imgH, Double(max(y1, y2))))

        let bw = max(1.0, bx2 - bx1)
        let bh = max(1.0, by2 - by1)
        let cx = (bx1 + bx2) * 0.5
        let cy = (by1 + by2) * 0.5 - bh * 0.04

        let idealSide = max(4.0, max(bw, bh) * padFactor)
        let side = min(idealSide, minDim)
        let half = side * 0.5

        let maxX0 = max(0.0, imgW - side)
        let maxY0 = max(0.0, imgH - side)
        let sx0 = min(max(0.0, cx - half), maxX0)
        let sy0 = min(max(0.0, cy - half), maxY0)
        return (sx0: sx0, sy0: sy0, side: side)
    }

    private static func cropPortrait160JPEG(
        rgba: [UInt8],
        width: Int,
        height: Int,
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float
    ) -> Data? {
        let crop = computePortraitCropRect(
            imageWidth: width,
            imageHeight: height,
            x1: x1,
            y1: y1,
            x2: x2,
            y2: y2
        )

        let outSz = 160
        let invScale = Double(outSz) / max(1.0, crop.side)
        let outRGBA = warpAffineRGBA(
            rgba: rgba,
            width: width,
            height: height,
            outSize: outSz,
            c: invScale,
            s: 0.0,
            tx: -crop.sx0 * invScale,
            ty: -crop.sy0 * invScale,
            edgeExtend: false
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

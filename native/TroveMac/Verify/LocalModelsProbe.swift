import CoreGraphics
import Foundation

/// Opt-in integration test. Never opens a library or reads user media.
func verifyLocalModels(faceOnly: Bool, installStagedWeMM: Bool) throws {
    func check(_ condition: Bool, _ reason: String) throws {
        if !condition {
            throw NSError(domain: "LocalModelsProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
        }
    }
    func dot(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(Float(0)) { $0 + $1.0 * $1.1 }
    }
    func checkVector(_ v: [Float], dim: Int) throws {
        try check(v.count == dim && abs(dot(v, v) - 1) < 0.001, "Invalid normalized vector for dimension \(dim)")
    }
    let face = FaceCoreMLRuntime()
    let spec = AIModelManager.kprpePack
    let pixels = (0..<(112 * 112 * 4)).map { UInt8(truncatingIfNeeded: $0 * 47) }
    let points: [Float] = [0.33, 0.46, 0.66, 0.46, 0.5, 0.64, 0.37, 0.82, 0.63, 0.82]
    let a = try face.embed(aligned112RGBA: pixels, keypoints: points, spec: spec)
    let b = try face.embed(aligned112RGBA: pixels, keypoints: points.map { $0 + 0.045 }, spec: spec)
    try checkVector(a, dim: 512)
    try checkVector(b, dim: 512)
    try check(dot(a, b) < 0.99999, "KP-RPE landmarks did not change the embedding")
    print("PASS AdaFace KP-RPE dim=512, shifted landmarks cosine=\(dot(a, b))")
    face.reset()
    if faceOnly { return }

    func solid(_ red: CGFloat, _ blue: CGFloat) throws -> CGImage {
        guard let ctx = CGContext(data: nil, width: 224, height: 224, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw CocoaError(.fileReadUnknown)
        }
        ctx.setFillColor(red: red, green: 0, blue: blue, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 224, height: 224))
        guard let result = ctx.makeImage() else { throw CocoaError(.fileReadUnknown) }
        return result
    }
    let runtime = SemanticCoreMLRuntime()
    defer { runtime.reset() }
    let pack = AIModelManager.weMM4BId
    let light = AIModelManager.semanticSigLIP2Id
    if AIModelManager.isPackReady(light) {
        try checkVector(runtime.encodeQueryText("blue", packId: light), dim: 768)
        print("PASS SigLIP 2 dim=768")
        runtime.reset()
    }
    if installStagedWeMM && !AIModelManager.isPackReady(pack), let spec = AIModelManager.spec(for: pack) {
        try AIModelManager.extractAndCompile(spec: spec)
        print("PASS WeMM 4B SHA-256 and install")
    }
    try check(AIModelManager.isPackReady(pack), "Install WeMM 4B and its runtime first")
    let red = try runtime.encodeImage(cgImage: solid(1, 0), packId: pack)
    let blue = try runtime.encodeImage(cgImage: solid(0, 1), packId: pack)
    let r = try runtime.encodeQueryText("纯红色的图片", packId: pack)
    let bq = try runtime.encodeQueryText("纯蓝色的图片", packId: pack)
    for v in [red, blue, r, bq] { try checkVector(v, dim: 2560) }
    print("WeMM 4B dim=2560, red=\(dot(r, red)),\(dot(r, blue)) blue=\(dot(bq, red)),\(dot(bq, blue))")
    try check(dot(r, red) > dot(r, blue) && dot(bq, blue) > dot(bq, red), "Chinese retrieval ordering failed")
    print("PASS Chinese image retrieval")
    runtime.reset()
    let scratch = TrovePaths.stateRoot().appendingPathComponent("tmp/local-model-test-" + UUID().uuidString)
    let dirs = [pack, AIModelManager.weMM2BId, light].map {
        SemanticSearchEngine.cacheDirectory(for: scratch, packId: $0)
    }
    try check(Set(dirs).count == 3, "Semantic indexes share a path")
    try check(FaceRecognitionEngine.cacheDirectory(for: scratch, packId: spec.id)
              != FaceRecognitionEngine.cacheDirectory(for: scratch, packId: AIModelManager.faceAuraFaceId),
              "KP-RPE and AuraFace share a path")
    print("PASS model index isolation")
}

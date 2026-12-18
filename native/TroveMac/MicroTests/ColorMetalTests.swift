import CoreGraphics
import Foundation
import Metal

private func extractMetalWallShaderSource() throws -> String {
    let repoRoot = ProcessInfo.processInfo.environment["TROVE_REPO_ROOT"]
        ?? FileManager.default.currentDirectoryPath
    let path = URL(fileURLWithPath: repoRoot)
        .appendingPathComponent("native/TroveMac/Sources/TroveNative/Render/MetalWallShaders.swift")
    let raw = try String(contentsOf: path, encoding: .utf8)
    let lines = raw.components(separatedBy: "\n")
    guard let openIdx = lines.firstIndex(where: { $0.contains("let kMetalWallShaderSource = \"\"\"") }),
          let closeIdx = lines[(openIdx + 1)...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("\"\"\"") })
    else {
        throw MicroAssertionError(message: "Failed locating kMetalWallShaderSource in MetalWallShaders.swift", file: #filePath, line: #line)
    }
    return lines[(openIdx + 1)..<closeIdx].joined(separator: "\n") + "\n"
}

@main
enum ColorMetalMicroTests {
    static func main() {
        let runner = MicroTestRunner(suite: "color-metal")

// MARK: - 1. RenderColorSpace & TroveMetalCapabilities CPU Checks

runner.test("render_color_space_display_p3_context_and_cgimage") {
    try expectEqual(RenderColorSpace.displayP3.numberOfComponents, 3)
    try expectEqual(RenderColorSpace.sRGB.numberOfComponents, 3)
    try expectEqual(RenderColorSpace.extendedLinearDisplayP3.numberOfComponents, 3)

    // Display P3 luma weights sum to 1.0
    let w = RenderColorSpace.displayP3LumaWeights
    try expectApprox(w.x + w.y + w.z, 1.0, tolerance: 1e-5, "P3 luma weights sum to 1")

    var rgba = [UInt8](repeating: 0, count: 4 * 4 * 4)
    for i in 0..<16 {
        rgba[i * 4 + 0] = 64  // B
        rgba[i * 4 + 1] = 128 // G
        rgba[i * 4 + 2] = 220 // R
        rgba[i * 4 + 3] = 255 // A
    }
    let ctx = rgba.withUnsafeMutableBytes { ptr in
        RenderColorSpace.makeP3BGRAContext(data: ptr.baseAddress, width: 4, height: 4, bytesPerRow: 16)
    }
    try expect(ctx != nil, "makeP3BGRAContext must succeed")
    let img = RenderColorSpace.makeP3CGImage(width: 4, height: 4) { gc in
        gc.setFillColor(red: 0.85, green: 0.5, blue: 0.25, alpha: 1.0)
        gc.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    }
    try expect(img != nil && img?.width == 4 && img?.height == 4, "makeP3CGImage must produce 4x4 P3 image")
}

runner.test("metal_capabilities_contract") {
    guard let device = TroveMetalCapabilities.sharedDevice else {
        throw MicroSkip(reason: "MTLCreateSystemDefaultDevice() returned nil")
    }
    let storage = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
    if !TroveMetalCapabilities.simulateNonAppleGPU && device.supportsFamily(.apple1) {
        try expectEqual(storage, .shared, "Apple Silicon uses .shared upload storage")
        try expect(TroveMetalCapabilities.supportsASTC(for: device), "Apple Silicon supports ASTC")
    } else {
        try expect(TroveMetalCapabilities.supportsBC7(for: device), "Non-Apple GPU supports BC7")
    }
    try expect(TroveMetalCapabilities.managedReadbackSyncCount >= 0)
}

// MARK: - 2. Headless Metal GPU Numerical Oracle: sRGB <-> Linear, PQ, BT.2390

runner.test("gpu_srgb_linear_and_pq_roundtrip_error_below_1_over_255") {
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue()
    else {
        throw MicroSkip(reason: "No Metal GPU device available")
    }

    let kernelMSL = """
    #include <metal_stdlib>
    using namespace metal;

    \(RenderColorSpace.mslColorScienceHelpers)

    kernel void testColorRoundtrip(
        device float4 *outSrgbErr [[buffer(0)]],
        device float2 *outPQAndTM [[buffer(1)]],
        uint tid [[thread_position_in_grid]]
    ) {
        // 0..255 sRGB code values -> linear -> sRGB roundtrip
        float s = float(tid) / 255.0;
        float3 orig = float3(s, clamp(s * 0.73 + 0.11, 0.0, 1.0), 1.0 - s);
        float3 lin = troveSrgbToLinear(orig);
        float3 back = troveLinearToSrgb(lin);
        float3 err = abs(back - orig);
        float maxErr = max(err.x, max(err.y, err.z));
        // Also verify linear is monotonically non-decreasing with s
        outSrgbErr[tid] = float4(maxErr, lin.x, back.x, orig.x);

        // ST 2084 PQ roundtrip over normalized [0.0001, 1.0] (1..10,000 nits)
        float pqNorm = 0.0001 * pow(10000.0, s);
        float pqEnc = trovePQEncodeScalar(pqNorm);
        float pqDec = trovePQDecode(float3(pqEnc)).x;
        float pqRelErr = abs(pqDec - pqNorm) / max(pqNorm, 1e-4);

        // BT.2390 tonemap with headroom 2.0 on [0.0, 16.0] (diffuse white = 1.0)
        float tmInput = s * 16.0;
        float3 tmRGB = troveTonemapBT2390P3(float3(tmInput), 2.0);
        float tmOut = dot(tmRGB, float3(0.22897456, 0.69173852, 0.07928691));
        outPQAndTM[tid] = float2(pqRelErr, tmOut);
    }
    """

    let opts = MTLCompileOptions()
    opts.languageVersion = .version2_4
    let lib = try device.makeLibrary(source: kernelMSL, options: opts)
    guard let fn = lib.makeFunction(name: "testColorRoundtrip") else {
        throw MicroAssertionError(message: "Missing testColorRoundtrip kernel", file: #filePath, line: #line)
    }
    let pso = try device.makeComputePipelineState(function: fn)

    let count = 256
    guard let srgbBuf = device.makeBuffer(length: count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
          let pqBuf = device.makeBuffer(length: count * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared),
          let cb = queue.makeCommandBuffer(),
          let enc = cb.makeComputeCommandEncoder()
    else {
        throw MicroAssertionError(message: "Failed allocating Metal compute resources", file: #filePath, line: #line)
    }

    enc.setComputePipelineState(pso)
    enc.setBuffer(srgbBuf, offset: 0, index: 0)
    enc.setBuffer(pqBuf, offset: 0, index: 1)
    enc.dispatchThreads(MTLSize(width: count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
    enc.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()

    let srgbPtr = srgbBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
    let pqPtr = pqBuf.contents().bindMemory(to: SIMD2<Float>.self, capacity: count)

    var worstSrgbErr: Float = 0
    var prevLin: Float = -1
    var worstPQRelErr: Float = 0
    var prevTM: Float = -1
    for i in 0..<count {
        let v = srgbPtr[i]
        worstSrgbErr = max(worstSrgbErr, v.x)
        try expect(v.y >= prevLin - 1e-6, "sRGB->linear must be monotonic at code \(i)")
        prevLin = v.y

        let pq = pqPtr[i]
        worstPQRelErr = max(worstPQRelErr, pq.x)
        try expect(pq.y >= prevTM - 2e-3, "BT.2390 tonemap luma must be monotonic at step \(i) (prev=\(prevTM), cur=\(pq.y))")
        try expect(pq.y <= 2.02, "BT.2390 tonemap must clamp within headroom 2.0, got \(pq.y)")
        prevTM = pq.y
    }

    try expect(worstSrgbErr < (1.0 / 255.0), "sRGB<->linear GPU roundtrip maxErr=\(worstSrgbErr) must be < 1/255")
    try expect(worstSrgbErr < 1e-4, "sRGB<->linear float32 precision maxErr=\(worstSrgbErr) expected < 1e-4")
    try expect(worstPQRelErr < 1e-3, "PQ ST2084 HDR roundtrip relative error=\(worstPQRelErr) expected < 1e-3")
}

// MARK: - 3. Headless Metal GPU Numerical Oracle: Production `troveZoomCompositeFragment` Premultiplied Linear Blend

runner.test("gpu_zoom_composite_premultiplied_linear_blend_monotonicity") {
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue()
    else {
        throw MicroSkip(reason: "No Metal GPU device available")
    }

    let wallMSL = try extractMetalWallShaderSource()
    let opts = MTLCompileOptions()
    opts.languageVersion = .version2_4
    let lib = try device.makeLibrary(source: wallMSL, options: opts)
    guard let vs = lib.makeFunction(name: "troveZoomCompositeVertex"),
          let fs = lib.makeFunction(name: "troveZoomCompositeFragment")
    else {
        throw MicroAssertionError(message: "Missing troveZoomCompositeVertex/Fragment", file: #filePath, line: #line)
    }

    // Exact production blend descriptor from MetalWallRenderer.swift:221-228 (premultiplied alpha over bgra8Unorm_srgb)
    let psoDesc = MTLRenderPipelineDescriptor()
    psoDesc.vertexFunction = vs
    psoDesc.fragmentFunction = fs
    psoDesc.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
    psoDesc.colorAttachments[0].isBlendingEnabled = true
    psoDesc.colorAttachments[0].sourceRGBBlendFactor = .one
    psoDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
    psoDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
    psoDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
    let pso = try device.makeRenderPipelineState(descriptor: psoDesc)

    let sampDesc = MTLSamplerDescriptor()
    sampDesc.minFilter = .linear
    sampDesc.magFilter = .linear
    sampDesc.sAddressMode = .clampToEdge
    sampDesc.tAddressMode = .clampToEdge
    guard let sampler = device.makeSamplerState(descriptor: sampDesc) else {
        throw MicroAssertionError(message: "Failed creating sampler", file: #filePath, line: #line)
    }

    func makeSolidSRGBTexture(r: UInt8, g: UInt8, b: UInt8) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: 4, height: 4, mipmapped: false)
        d.usage = [.shaderRead]
        d.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: d) else {
            throw MicroAssertionError(message: "Failed creating solid texture", file: #filePath, line: #line)
        }
        var px = [UInt8](repeating: 0, count: 4 * 4 * 4)
        for i in 0..<16 {
            px[i * 4 + 0] = b
            px[i * 4 + 1] = g
            px[i * 4 + 2] = r
            px[i * 4 + 3] = 255
        }
        tex.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0, withBytes: &px, bytesPerRow: 16)
        return tex
    }

    let targetDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: 4, height: 4, mipmapped: false)
    targetDesc.usage = [.renderTarget, .shaderRead]
    targetDesc.storageMode = .shared
    guard let targetTex = device.makeTexture(descriptor: targetDesc) else {
        throw MicroAssertionError(message: "Failed creating target texture", file: #filePath, line: #line)
    }

    func renderCompositeLuma(bottomClearLinear: Double, topTex: MTLTexture, alpha: Float) throws -> Double {
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = targetTex
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(
            red: bottomClearLinear,
            green: bottomClearLinear,
            blue: bottomClearLinear,
            alpha: 1.0
        )
        guard let cb = queue.makeCommandBuffer(),
              let enc = cb.makeRenderCommandEncoder(descriptor: rpd)
        else {
            throw MicroAssertionError(message: "Failed creating render encoder", file: #filePath, line: #line)
        }
        var a = alpha
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(topTex, index: 0)
        enc.setFragmentSamplerState(sampler, index: 0)
        enc.setFragmentBytes(&a, length: MemoryLayout<Float>.size, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        var px = [UInt8](repeating: 0, count: 4 * 4 * 4)
        targetTex.getBytes(&px, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0)
        let b = Double(px[0]) / 255.0
        let g = Double(px[1]) / 255.0
        let r = Double(px[2]) / 255.0
        return 0.22897456 * r + 0.69173852 * g + 0.07928691 * b
    }

    // Scenario A: Dark-mode canvas (linear 0.012 ≈ sRGB 0.11) dissolving to bright card (sRGB 235)
    let brightTop = try makeSolidSRGBTexture(r: 235, g: 235, b: 235)
    var prevDarkToBright = -1.0
    var maxStepA = 0.0
    for step in 0...20 {
        let t = Float(step) / 20.0
        let alpha = t * t * (3.0 - 2.0 * t) // smoothstep01
        let luma = try renderCompositeLuma(bottomClearLinear: 0.012, topTex: brightTop, alpha: alpha)
        if step > 0 {
            try expect(luma >= prevDarkToBright - 0.004, "dark->bright zoom composite must be monotonic non-decreasing at step=\(step)")
            maxStepA = max(maxStepA, abs(luma - prevDarkToBright))
        }
        prevDarkToBright = luma
    }
    try expect(maxStepA <= 0.12, "dark->bright 5%-step max luma delta \(maxStepA) reasonable without strobe")

    // Scenario B: Dense tail check (0.90..1.00) guarding against commit 08912da sRGB gamma-cliff snap!
    let darkTop = try makeSolidSRGBTexture(r: 28, g: 28, b: 28)
    var prevTail = 2.0
    var maxTailStep = 0.0
    for step in 90...100 {
        let t = Float(step) / 100.0
        let alpha = t * t * (3.0 - 2.0 * t)
        let luma = try renderCompositeLuma(bottomClearLinear: 0.80, topTex: darkTop, alpha: alpha)
        if step > 90 {
            try expect(luma <= prevTail + 0.004, "bright->dark tail must be monotonic non-increasing at t=\(t)")
            maxTailStep = max(maxTailStep, abs(prevTail - luma))
        }
        prevTail = luma
    }
    try expect(maxTailStep <= 0.045, "bright->dark 0.90..1.00 tail must have zero gamma-cliff jump (maxStep=\(maxTailStep))")
    try expectApprox(prevTail, 28.0 / 255.0, tolerance: 2.0 / 255.0, "t=1.0 endpoint must match top layer exactly")
}

        runner.finishAndExit()
    }
}

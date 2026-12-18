import AppKit
import Foundation
import Metal
import QuartzCore
import SwiftUI

// MARK: - Shader Source Language & Sandbox Guard Errors

enum ShaderSourceLanguage: String, Equatable, Sendable {
    /// Strict Trove sandbox MSL snippet (used by default API & V09 security verifier).
    case sandboxMSL
    /// Standalone `.metal` file (strips benign `#include <metal_stdlib>` and `using namespace metal;`).
    case metalFile
    /// GLSL / Shadertoy `.glsl` / `.frag` / `.vert` / `.fsh` fragment shader.
    case glsl
    /// WebGPU Shading Language `.wgsl` (honest static preview — not compiled as MSL).
    case wgsl
    /// DirectX HLSL `.hlsl` (honest static preview — not compiled as MSL).
    case hlsl

    static func detect(url: URL?, title: String? = nil, source: String? = nil) -> ShaderSourceLanguage {
        let ext = (url?.pathExtension.isEmpty == false ? url!.pathExtension : (title.map { URL(fileURLWithPath: $0).pathExtension } ?? ""))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch ext {
        case "wgsl": return .wgsl
        case "hlsl", "fx": return .hlsl
        case "glsl", "frag", "fsh", "vert", "vsh", "fs", "vs": return .glsl
        case "metal", "msl": return .metalFile
        default:
            if let src = source {
                if src.contains("@fragment") || src.contains("fn fs_main") || src.contains("vec4<f32>") {
                    return .wgsl
                }
                if src.contains("SV_Target") || src.contains("SV_POSITION") || src.contains("cbuffer ") {
                    return .hlsl
                }
                if src.contains("gl_FragColor") || src.contains("void mainImage(") || src.contains("#version ") {
                    return .glsl
                }
                if src.contains("#include <metal_stdlib>") {
                    return .metalFile
                }
            }
            return .sandboxMSL
        }
    }

    var displayName: String {
        switch self {
        case .sandboxMSL: return "Metal MSL"
        case .metalFile: return "Metal MSL"
        case .glsl: return "GLSL / Shadertoy"
        case .wgsl: return "WGSL (WebGPU)"
        case .hlsl: return "HLSL (DirectX)"
        }
    }
}

enum ShaderGuardError: LocalizedError, Equatable, Sendable {
    case emptySource
    case sourceTooLarge(Int)
    case unsupportedLiveLanguage(ShaderSourceLanguage)
    case forbiddenConstruct(String)
    case unbalancedBraces
    case compilationFailed(String)
    case canaryGPUError(String)
    case canaryTimeout(gpuDurationMs: Double)

    var errorDescription: String? {
        switch self {
        case .emptySource:
            return TroveL10n.t("shader.err.empty", fallback: "着色器源码为空")
        case .sourceTooLarge(let n):
            return TroveL10n.f("shader.err.too_large", fallback: "着色器源码过大（%d B）", n)
        case .unsupportedLiveLanguage(let lang):
            return TroveL10n.f(
                "shader.err.unsupported_lang",
                fallback: "%@ 暂不支持在 Metal 实时沙箱内编译运行，已切换为只读源码预览（支持 MSL 与 GLSL/Shadertoy 片段着色器）",
                lang.displayName
            )
        case .forbiddenConstruct(let token):
            return TroveL10n.f("shader.err.forbidden", fallback: "沙箱拦截了不安全着色器语法：%@", token)
        case .unbalancedBraces:
            return TroveL10n.t("shader.err.unbalanced_braces", fallback: "着色器大括号不匹配")
        case .compilationFailed(let msg):
            return TroveL10n.f("shader.err.compile_failed", fallback: "Metal 着色器编译失败：%@", msg)
        case .canaryGPUError(let msg):
            return TroveL10n.f("shader.err.canary_gpu", fallback: "128×128 金丝雀试跑 GPU 异常（已熔断）：%@", msg)
        case .canaryTimeout(let ms):
            return TroveL10n.f("shader.err.canary_timeout", fallback: "128×128 金丝雀试跑超时（%.1f ms > 120 ms，已熔断）", ms)
        }
    }
}

/// Static security preprocessor, loop-bound injector (`<= 4096`), and 128×128 offscreen GPU canary probe
/// enforcing Trove's Metal Shader Sandbox safety guarantees.
enum ShaderSandboxGuard {
    static let maxLoopIterations: Int = 4096
    static let maxSourceBytes: Int = 256 * 1024
    static let canarySize: Int = 128
    static let canaryDurationLimitSeconds: Double = 0.120 // 120 ms hard circuit-breaker

    /// Dedicated serial queue for synchronous `waitUntilCompleted()` canary probes so we never block Swift's cooperative thread pool.
    fileprivate static let canaryQueue = DispatchQueue(label: "com.trove.shader.sandbox.canary", qos: .userInitiated)

    /// Precompiled forbidden patterns blocking arbitrary pointer writes, atomics, compute kernels,
    /// arbitrary buffer/texture bindings, and header includes.
    private static let forbiddenRegexes: [(label: String, regex: NSRegularExpression)] = [
        ("#include / #import", #"(?m)^\s*#\s*(?:include|import|embed)\b"#),
        ("atomic operation", #"\batomic(?:_[A-Za-z0-9_]+)?\b"#),
        ("device address space", #"\bdevice\b"#),
        ("threadgroup address space", #"\bthreadgroup(?:_imageblock)?\b"#),
        ("threadgroup/simd barrier", #"\b(?:threadgroup_barrier|simdgroup_barrier|mem_flags|memory_order)\b"#),
        ("compute/mesh kernel", #"(?:\bkernel\s+(?:void|\[\[)|\[\[\s*(?:mesh|object)\s*\]\]|\b(?:mesh|object)\s+void\b)"#),
        ("writable texture access", #"\baccess\s*::\s*(?:write|read_write)\b"#),
        ("texture/buffer write call", #"\.\s*write\s*\("#),
        ("pointer dereference arrow", #"->"#),
        ("pointer cast / raw pointer", #"\b(?:reinterpret_cast|const_cast|uintptr_t|intptr_t|volatile|restrict)\b"#),
        ("pointer type declaration", #"\b(?:void|float\d*|half\d*|int\d*|uint\d*|short\d*|ushort\d*|char\d*|uchar\d*|bool|auto|thread)\s*\*"#),
        ("explicit resource binding", #"\[\[\s*(?:buffer|texture|sampler)\s*\("#),
        ("raytracing / function table", #"\b(?:raytracing|visible_function_table|intersection_function_table)\b"#),
        ("goto jump", #"\bgoto\b"#),
    ].compactMap { item in
        (try? NSRegularExpression(pattern: item.1)).map { (item.0, $0) }
    }

    private static let pointerDerefWriteRegex = try? NSRegularExpression(
        pattern: #"(?:^|[;{(\s])\*[A-Za-z_]\w*\s*(?:\+=|-=|\*=|/=|=|\+\+|--)"#
    )

    private static let metalPreludeRegexes: [NSRegularExpression] = [
        #"(?m)^\s*#\s*include\s*<metal_stdlib>\s*$"#,
        #"(?m)^\s*using\s+namespace\s+metal\s*;\s*$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static let glslDirectiveRegexes: [NSRegularExpression] = [
        #"(?m)^\s*#\s*version\b[^\n]*$"#,
        #"(?m)^\s*#\s*extension\b[^\n]*$"#,
        #"(?m)^\s*precision\s+(?:lowp|mediump|highp)\s+(?:float|int|sampler2D)\s*;\s*$"#,
        #"(?m)^\s*uniform\s+[A-Za-z0-9_]+\s+[A-Za-z0-9_,\s]+\s*;\s*$"#,
        #"(?m)^\s*out\s+vec4\s+[A-Za-z0-9_]+\s*;\s*$"#,
        #"(?m)^\s*in\s+vec[234]\s+[A-Za-z0-9_]+\s*;\s*$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static let glslBaseAliasRegexes: [(NSRegularExpression, String)] = [
        (#"\bvec2\b"#, "float2"), (#"\bvec3\b"#, "float3"), (#"\bvec4\b"#, "float4"),
        (#"\bivec2\b"#, "int2"), (#"\bivec3\b"#, "int3"), (#"\bivec4\b"#, "int4"),
        (#"\buvec2\b"#, "uint2"), (#"\buvec3\b"#, "uint3"), (#"\buvec4\b"#, "uint4"),
        (#"\bmat2\b"#, "float2x2"), (#"\bmat3\b"#, "float3x3"), (#"\bmat4\b"#, "float4x4"),
        (#"\bmod\s*\("#, "fmod("), (#"\binversesqrt\s*\("#, "rsqrt("),
        (#"\bdFdx\s*\("#, "dfdx("), (#"\bdFdy\s*\("#, "dfdy("),
        (#"\bdiscard\b"#, "discard_fragment()"),
        (#"\biTime\b"#, "u_time"),
        (#"\biResolution\b"#, "float3(u_resolution, 1.0)"),
        (#"\biMouse\b"#, "u_mouse4"),
        (#"\biFrame\b"#, "u_frame"),
        (#"\bgl_FragCoord\b"#, "float4(fragCoord, 0.0, 1.0)"),
        (#"\bgl_FragColor\b"#, "_trove_fragColor"),
    ].compactMap { pair in
        (try? NSRegularExpression(pattern: pair.0)).map { ($0, pair.1) }
    }

    private static let glslEntryAliasRegexes: [(NSRegularExpression, String)] = [
        (
            #"\bvoid\s+mainImage\s*\(\s*out\s+float4\s+([A-Za-z_]\w*)\s*,\s*(?:in\s+)?float2\s+([A-Za-z_]\w*)\s*\)"#,
            "void _trove_shadertoy_mainImage(thread float4& $1, float2 $2, float u_time, float2 u_resolution, float2 u_mouse, float4 u_mouse4, int u_frame)"
        ),
        (
            #"\bvoid\s+main\s*\(\s*(?:void)?\s*\)"#,
            "void _trove_glsl_main(thread float4& _trove_fragColor, float2 uv, float2 fragCoord, float u_time, float2 u_resolution, float2 u_mouse, float4 u_mouse4, int u_frame)"
        ),
    ].compactMap { pair in
        (try? NSRegularExpression(pattern: pair.0)).map { ($0, pair.1) }
    }

    /// Backward-compatible strict MSL sandbox entry point (preserves V09 security denylist 100%).
    static func preprocessAndValidate(_ source: String) -> Result<String, ShaderGuardError> {
        preprocessAndValidate(source, language: .sandboxMSL)
    }

    /// Language-aware static security preprocessor, loop-bound injector (`<= 4096`), and MSL harness wrapper.
    static func preprocessAndValidate(
        _ source: String,
        language: ShaderSourceLanguage
    ) -> Result<String, ShaderGuardError> {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptySource) }
        let byteLen = trimmed.utf8.count
        guard byteLen <= maxSourceBytes else { return .failure(.sourceTooLarge(byteLen)) }

        if language == .wgsl || language == .hlsl {
            return .failure(.unsupportedLiveLanguage(language))
        }

        var working = stripComments(trimmed)

        // Language-specific benign prelude stripping BEFORE security denylist:
        // - `.metalFile`: strip ONLY exact `#include <metal_stdlib>` and `using namespace metal;`
        //   (any other `#include` or unsafe construct still fails closed below!)
        // - `.glsl`: strip `#version`, `precision`, and uniform declarations
        if language == .metalFile {
            working = stripBenignMetalPrelude(working)
        } else if language == .glsl {
            working = stripBenignGLSLDirectives(working)
        }

        // 1. Fail-closed static denylist check
        let workingLen = (working as NSString).length
        for rule in forbiddenRegexes {
            if rule.regex.firstMatch(in: working, range: NSRange(location: 0, length: workingLen)) != nil {
                return .failure(.forbiddenConstruct(rule.label))
            }
        }

        // 2. Reject raw pointer dereference writes like `*ptr = ...`
        if let derefWrite = pointerDerefWriteRegex,
           derefWrite.firstMatch(in: working, range: NSRange(location: 0, length: workingLen)) != nil
        {
            return .failure(.forbiddenConstruct("pointer dereference write"))
        }

        // 3. Verify balanced braces
        var braceDepth = 0
        for ch in working {
            if ch == "{" { braceDepth += 1 }
            else if ch == "}" {
                braceDepth -= 1
                if braceDepth < 0 { return .failure(.unbalancedBraces) }
            }
        }
        if braceDepth != 0 {
            return .failure(.unbalancedBraces)
        }

        // 4. Normalize GLSL / Shadertoy vector, math, and entry-point idioms
        let normalized = normalizeGLSLAliases(working, isGLSL: language == .glsl)

        // 5. Inject mandatory `<= 4096` guard into every `for`, `while`, and `do` loop
        let guarded: String
        do {
            var guardCounter = 0
            guarded = try injectLoopBounds(into: normalized, limit: maxLoopIterations, guardIndex: &guardCounter)
        } catch let err as ShaderGuardError {
            return .failure(err)
        } catch {
            return .failure(.unbalancedBraces)
        }

        // 6. Wrap inside our fixed read-only uniform Metal sandbox harness
        return .success(wrapIntoSandboxMSL(guardedBody: guarded))
    }

    /// Runs the mandatory 128×128 single-frame offscreen GPU canary probe.
    /// Trips the circuit breaker immediately on compile error, `MTLCommandBuffer.status == .error`,
    /// or GPU execution time `> 120 ms`.
    static func runCanaryProbe(
        mslSource: String,
        device: MTLDevice
    ) -> Result<(pipeline: MTLRenderPipelineState, gpuDurationMs: Double), ShaderGuardError> {
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: mslSource, options: nil)
        } catch {
            return .failure(.compilationFailed(error.localizedDescription))
        }

        guard let vs = library.makeFunction(name: "trove_sandbox_vs"),
              let fs = library.makeFunction(name: "trove_sandbox_fs")
        else {
            return .failure(.compilationFailed("missing sandbox entry points"))
        }

        let pipeDesc = MTLRenderPipelineDescriptor()
        pipeDesc.vertexFunction = vs
        pipeDesc.fragmentFunction = fs
        pipeDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        let pipeline: MTLRenderPipelineState
        do {
            pipeline = try device.makeRenderPipelineState(descriptor: pipeDesc)
        } catch {
            return .failure(.compilationFailed(error.localizedDescription))
        }

        let rtDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: canarySize,
            height: canarySize,
            mipmapped: false
        )
        rtDesc.usage = [.renderTarget]
        rtDesc.storageMode = .private

        let tex0Desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: 4,
            height: 4,
            mipmapped: false
        )
        tex0Desc.usage = [.shaderRead]
        tex0Desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge

        guard let queue = device.makeCommandQueue(),
              let rtTex = device.makeTexture(descriptor: rtDesc),
              let dummyTex0 = device.makeTexture(descriptor: tex0Desc),
              let sampler = device.makeSamplerState(descriptor: sampDesc),
              let cmdBuf = queue.makeCommandBuffer()
        else {
            return .failure(.canaryGPUError("unable to allocate canary Metal resources"))
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = rtTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        var u = SandboxShaderUniformsGPU(
            u_resolution: SIMD2<Float>(Float(canarySize), Float(canarySize)),
            u_mouse: SIMD2<Float>(0.5, 0.5),
            u_time: 0.0
        )

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else {
            return .failure(.canaryGPUError("unable to create render command encoder"))
        }
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&u, length: MemoryLayout<SandboxShaderUniformsGPU>.stride, index: 0)
        enc.setFragmentTexture(dummyTex0, index: 0)
        enc.setFragmentSamplerState(sampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()

        let wallStart = CFAbsoluteTimeGetCurrent()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        let wallElapsed = CFAbsoluteTimeGetCurrent() - wallStart

        if cmdBuf.status == .error {
            return .failure(.canaryGPUError(cmdBuf.error?.localizedDescription ?? "MTLCommandBuffer.status == .error"))
        }

        let gpuSec: Double = {
            if cmdBuf.gpuEndTime > 0 && cmdBuf.gpuStartTime > 0 && cmdBuf.gpuEndTime >= cmdBuf.gpuStartTime {
                return cmdBuf.gpuEndTime - cmdBuf.gpuStartTime
            }
            return wallElapsed
        }()

        if gpuSec > canaryDurationLimitSeconds {
            return .failure(.canaryTimeout(gpuDurationMs: gpuSec * 1000.0))
        }

        return .success((pipeline: pipeline, gpuDurationMs: gpuSec * 1000.0))
    }

    /// Runs `runCanaryProbe` on a dedicated non-cooperative GCD serial queue so Swift Concurrency workers are never starved.
    static func runCanaryProbeAsync(
        mslSource: String,
        device: MTLDevice
    ) async -> Result<(pipeline: MTLRenderPipelineState, gpuDurationMs: Double), ShaderGuardError> {
        await withCheckedContinuation { cont in
            canaryQueue.async {
                let res = runCanaryProbe(mslSource: mslSource, device: device)
                cont.resume(returning: res)
            }
        }
    }

    // MARK: - Preprocessor Internals

    private static func stripComments(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        let chars = Array(input)
        var i = 0
        while i < chars.count {
            if i + 1 < chars.count && chars[i] == "/" && chars[i + 1] == "/" {
                i += 2
                while i < chars.count && chars[i] != "\n" { i += 1 }
            } else if i + 1 < chars.count && chars[i] == "/" && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") {
                    if chars[i] == "\n" { out.append("\n") }
                    i += 1
                }
                i = min(chars.count, i + 2)
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    private static func stripBenignMetalPrelude(_ input: String) -> String {
        metalPreludeRegexes.reduce(input) { s, re in
            re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
        }
    }

    private static func stripBenignGLSLDirectives(_ input: String) -> String {
        glslDirectiveRegexes.reduce(input) { s, re in
            re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
        }
    }

    private static func normalizeGLSLAliases(_ input: String, isGLSL: Bool) -> String {
        var s = glslBaseAliasRegexes.reduce(input) { acc, pair in
            pair.0.stringByReplacingMatches(in: acc, range: NSRange(location: 0, length: (acc as NSString).length), withTemplate: pair.1)
        }
        if isGLSL {
            s = glslEntryAliasRegexes.reduce(s) { acc, pair in
                pair.0.stringByReplacingMatches(in: acc, range: NSRange(location: 0, length: (acc as NSString).length), withTemplate: pair.1)
            }
        }
        return s
    }

    private static func isIdentChar(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || c == "_")
    }

    /// Walks token stream and injects a unique `uint _trove_guard_N = 0u;` +
    /// `if (++_trove_guard_N > <limit>u) { break; }` guard into every `for`, `while`, and `do` loop
    /// (including brace-balanced single-statement bodies and unbraced `do stmt; while (...);`).
    private static func injectLoopBounds(
        into source: String,
        limit: Int,
        guardIndex: inout Int
    ) throws -> String {
        let chars = Array(source)
        let n = chars.count
        var out = ""
        out.reserveCapacity(n + 256)
        var i = 0

        func skipWS(_ idx: Int) -> Int {
            var p = idx
            while p < n && chars[p].isWhitespace { p += 1 }
            return p
        }

        func matchKeyword(_ kw: String, at pos: Int) -> Bool {
            let kChars = Array(kw)
            guard pos + kChars.count <= n else { return false }
            if pos > 0 && isIdentChar(chars[pos - 1]) { return false }
            for k in 0..<kChars.count where chars[pos + k] != kChars[k] { return false }
            let after = pos + kChars.count
            if after < n && isIdentChar(chars[after]) { return false }
            return true
        }

        func findMatchingParen(openIdx: Int) -> Int? {
            var depth = 0
            var p = openIdx
            while p < n {
                if chars[p] == "(" { depth += 1 }
                else if chars[p] == ")" {
                    depth -= 1
                    if depth == 0 { return p }
                }
                p += 1
            }
            return nil
        }

        func findMatchingBrace(openIdx: Int) -> Int? {
            var depth = 0
            var p = openIdx
            while p < n {
                if chars[p] == "{" { depth += 1 }
                else if chars[p] == "}" {
                    depth -= 1
                    if depth == 0 { return p }
                }
                p += 1
            }
            return nil
        }

        /// Scans a single C/MSL statement starting at `start`, correctly tracking nested `(...)` and `{...}` blocks
        /// (e.g. `if (cond) { foo(); } else { bar(); }` or nested unbraced `for (...) stmt;`).
        func scanSingleStatementEnd(from start: Int) throws -> Int {
            var p = start
            var parenDepth = 0
            while p < n {
                let ch = chars[p]
                if ch == "(" {
                    parenDepth += 1
                    p += 1
                } else if ch == ")" {
                    parenDepth = max(0, parenDepth - 1)
                    p += 1
                } else if ch == "{" && parenDepth == 0 {
                    guard let closeB = findMatchingBrace(openIdx: p) else {
                        throw ShaderGuardError.unbalancedBraces
                    }
                    // If followed by `else`, consume the `else` branch as part of the same statement
                    let afterClose = skipWS(closeB + 1)
                    if matchKeyword("else", at: afterClose) {
                        let elseBody = skipWS(afterClose + 4)
                        return try scanSingleStatementEnd(from: elseBody)
                    }
                    return closeB
                } else if ch == ";" && parenDepth == 0 {
                    let afterSemi = skipWS(p + 1)
                    if matchKeyword("else", at: afterSemi) {
                        let elseBody = skipWS(afterSemi + 4)
                        return try scanSingleStatementEnd(from: elseBody)
                    }
                    return p
                } else {
                    p += 1
                }
            }
            return max(start, n - 1)
        }

        while i < n {
            if matchKeyword("for", at: i) || matchKeyword("while", at: i) {
                let kwLen = matchKeyword("for", at: i) ? 3 : 5
                let afterKw = skipWS(i + kwLen)
                if afterKw < n && chars[afterKw] == "(" {
                    guard let closeParen = findMatchingParen(openIdx: afterKw) else {
                        throw ShaderGuardError.unbalancedBraces
                    }
                    let header = String(chars[i...closeParen])
                    let bodyStart = skipWS(closeParen + 1)

                    // Trailing `while (...);` of a `do ... while (...);`
                    if kwLen == 5 && bodyStart < n && chars[bodyStart] == ";" {
                        out.append(header)
                        i = closeParen + 1
                        continue
                    }

                    guardIndex += 1
                    let varName = "_trove_guard_\(guardIndex)"
                    let guardCheck = "if (++\(varName) > \(limit)u) { break; }"
                    out.append("{ uint \(varName) = 0u; ")
                    out.append(header)

                    if bodyStart < n && chars[bodyStart] == "{" {
                        guard let closeBrace = findMatchingBrace(openIdx: bodyStart) else {
                            throw ShaderGuardError.unbalancedBraces
                        }
                        let innerBody = String(chars[(bodyStart + 1)..<closeBrace])
                        let guardedInner = try injectLoopBounds(into: innerBody, limit: limit, guardIndex: &guardIndex)
                        out.append(" { \(guardCheck) \(guardedInner) } }")
                        i = closeBrace + 1
                        continue
                    } else {
                        let stmtEnd = try scanSingleStatementEnd(from: bodyStart)
                        let rawStmt = stmtEnd >= bodyStart ? String(chars[bodyStart...stmtEnd]) : ";"
                        let guardedStmt = try injectLoopBounds(into: rawStmt, limit: limit, guardIndex: &guardIndex)
                        out.append(" { \(guardCheck) \(guardedStmt) } }")
                        i = min(n, stmtEnd + 1)
                        continue
                    }
                }
            } else if matchKeyword("do", at: i) {
                let bodyStart = skipWS(i + 2)
                guardIndex += 1
                let varName = "_trove_guard_\(guardIndex)"
                let guardCheck = "if (++\(varName) > \(limit)u) { break; }"

                if bodyStart < n && chars[bodyStart] == "{" {
                    guard let closeBrace = findMatchingBrace(openIdx: bodyStart) else {
                        throw ShaderGuardError.unbalancedBraces
                    }
                    let innerBody = String(chars[(bodyStart + 1)..<closeBrace])
                    let guardedInner = try injectLoopBounds(into: innerBody, limit: limit, guardIndex: &guardIndex)
                    let tail = skipWS(closeBrace + 1)
                    if matchKeyword("while", at: tail) {
                        let openP = skipWS(tail + 5)
                        if openP < n && chars[openP] == "(", let closeP = findMatchingParen(openIdx: openP) {
                            let semi = skipWS(closeP + 1)
                            let tailEnd = (semi < n && chars[semi] == ";") ? semi : closeP
                            let whileTail = String(chars[(closeBrace + 1)...tailEnd])
                            out.append("{ uint \(varName) = 0u; do { \(guardCheck) \(guardedInner) }\(whileTail) }")
                            i = tailEnd + 1
                            continue
                        }
                    }
                    out.append("{ uint \(varName) = 0u; do { \(guardCheck) \(guardedInner) } }")
                    i = closeBrace + 1
                    continue
                } else if bodyStart < n {
                    // Unbraced `do stmt; while (cond);`
                    let stmtEnd = try scanSingleStatementEnd(from: bodyStart)
                    let rawStmt = stmtEnd >= bodyStart ? String(chars[bodyStart...stmtEnd]) : ";"
                    let guardedStmt = try injectLoopBounds(into: rawStmt, limit: limit, guardIndex: &guardIndex)
                    let tail = skipWS(stmtEnd + 1)
                    if matchKeyword("while", at: tail) {
                        let openP = skipWS(tail + 5)
                        if openP < n && chars[openP] == "(", let closeP = findMatchingParen(openIdx: openP) {
                            let semi = skipWS(closeP + 1)
                            let tailEnd = (semi < n && chars[semi] == ";") ? semi : closeP
                            let whileTail = String(chars[(stmtEnd + 1)...tailEnd])
                            out.append("{ uint \(varName) = 0u; do { \(guardCheck) \(guardedStmt) }\(whileTail) }")
                            i = tailEnd + 1
                            continue
                        }
                    }
                    out.append("{ uint \(varName) = 0u; do { \(guardCheck) \(guardedStmt) } }")
                    i = min(n, stmtEnd + 1)
                    continue
                }
            }

            out.append(chars[i])
            i += 1
        }
        return out
    }

    private static func wrapIntoSandboxMSL(guardedBody: String) -> String {
        let definesShadertoyMain = guardedBody.contains("_trove_shadertoy_mainImage(")
        let definesGLSLMain = guardedBody.contains("_trove_glsl_main(")
        let definesMainImage = guardedBody.contains("float4 mainImage(")
        let definesShade = guardedBody.contains("float4 shade(")

        let preamble = """
        #include <metal_stdlib>
        using namespace metal;

        // GLSL-compatible math overloads (2-arg atan, scalar-t mix, scalar-y fmod)
        inline float atan(float y, float x) { return metal::atan2(y, x); }
        inline float2 atan(float2 y, float2 x) { return metal::atan2(y, x); }
        inline float3 atan(float3 y, float3 x) { return metal::atan2(y, x); }
        inline float4 atan(float4 y, float4 x) { return metal::atan2(y, x); }
        inline float2 mix(float2 a, float2 b, float t) { return metal::mix(a, b, float2(t)); }
        inline float3 mix(float3 a, float3 b, float t) { return metal::mix(a, b, float3(t)); }
        inline float4 mix(float4 a, float4 b, float t) { return metal::mix(a, b, float4(t)); }
        inline float2 fmod(float2 x, float y) { return metal::fmod(x, float2(y)); }
        inline float3 fmod(float3 x, float y) { return metal::fmod(x, float3(y)); }
        inline float4 fmod(float4 x, float y) { return metal::fmod(x, float4(y)); }

        struct SandboxUniforms {
            float2 u_resolution;
            float2 u_mouse;
            float  u_time;
            float  u_exposure;
            int    u_frame;
            float  u_mouse_down;
        };

        struct SandboxVSOut {
            float4 position [[position]];
            float2 uv;
        };

        vertex SandboxVSOut trove_sandbox_vs(uint vid [[vertex_id]]) {
            float2 pos[6] = {
                float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
                float2( 1.0, -1.0), float2( 1.0,  1.0), float2(-1.0,  1.0)
            };
            float2 uv[6] = {
                float2(0.0, 1.0), float2(1.0, 1.0), float2(0.0, 0.0),
                float2(1.0, 1.0), float2(1.0, 0.0), float2(0.0, 0.0)
            };
            SandboxVSOut out;
            out.position = float4(pos[vid], 0.0, 1.0);
            out.uv = uv[vid];
            return out;
        }
        """

        if definesShadertoyMain {
            return """
            \(preamble)

            \(guardedBody)

            fragment float4 trove_sandbox_fs(
                SandboxVSOut in [[stage_in]],
                constant SandboxUniforms& _u [[buffer(0)]],
                texture2d<float> u_tex0 [[texture(0)]],
                sampler u_samp [[sampler(0)]]
            ) {
                (void)u_tex0; (void)u_samp;
                float4 _col = float4(0.0, 0.0, 0.0, 1.0);
                float2 _fc = float2(in.uv.x * _u.u_resolution.x, (1.0 - in.uv.y) * _u.u_resolution.y);
                float2 _mp = float2(_u.u_mouse.x * _u.u_resolution.x, (1.0 - _u.u_mouse.y) * _u.u_resolution.y);
                float4 _m4 = float4(_mp, _u.u_mouse_down > 0.5 ? _mp : float2(0.0));
                _trove_shadertoy_mainImage(_col, _fc, _u.u_time, _u.u_resolution, _u.u_mouse, _m4, _u.u_frame);
                _col.rgb *= exp2(_u.u_exposure);
                return _col;
            }
            """
        } else if definesGLSLMain {
            return """
            \(preamble)

            \(guardedBody)

            fragment float4 trove_sandbox_fs(
                SandboxVSOut in [[stage_in]],
                constant SandboxUniforms& _u [[buffer(0)]],
                texture2d<float> u_tex0 [[texture(0)]],
                sampler u_samp [[sampler(0)]]
            ) {
                (void)u_tex0; (void)u_samp;
                float4 _col = float4(0.0, 0.0, 0.0, 1.0);
                float2 _fc = float2(in.uv.x * _u.u_resolution.x, (1.0 - in.uv.y) * _u.u_resolution.y);
                float2 _mp = float2(_u.u_mouse.x * _u.u_resolution.x, (1.0 - _u.u_mouse.y) * _u.u_resolution.y);
                float4 _m4 = float4(_mp, _u.u_mouse_down > 0.5 ? _mp : float2(0.0));
                _trove_glsl_main(_col, in.uv, _fc, _u.u_time, _u.u_resolution, _u.u_mouse, _m4, _u.u_frame);
                _col.rgb *= exp2(_u.u_exposure);
                return _col;
            }
            """
        } else if definesMainImage {
            return """
            \(preamble)

            \(guardedBody)

            fragment float4 trove_sandbox_fs(
                SandboxVSOut in [[stage_in]],
                constant SandboxUniforms& _u [[buffer(0)]],
                texture2d<float> u_tex0 [[texture(0)]],
                sampler u_samp [[sampler(0)]]
            ) {
                float4 _col = mainImage(in.uv, _u.u_time, _u.u_resolution, _u.u_mouse, u_tex0, u_samp);
                _col.rgb *= exp2(_u.u_exposure);
                return _col;
            }
            """
        } else if definesShade {
            return """
            \(preamble)

            \(guardedBody)

            fragment float4 trove_sandbox_fs(
                SandboxVSOut in [[stage_in]],
                constant SandboxUniforms& _u [[buffer(0)]],
                texture2d<float> u_tex0 [[texture(0)]],
                sampler u_samp [[sampler(0)]]
            ) {
                (void)u_tex0; (void)u_samp;
                float4 _col = shade(in.uv, _u.u_time, _u.u_resolution, _u.u_mouse);
                _col.rgb *= exp2(_u.u_exposure);
                return _col;
            }
            """
        } else {
            return """
            \(preamble)

            inline float4 _trove_inline_eval(
                float2 uv,
                float2 fragCoord,
                float u_time,
                float2 u_resolution,
                float2 u_mouse,
                float4 u_mouse4,
                int u_frame,
                texture2d<float> u_tex0,
                sampler u_samp
            ) {
                float4 _trove_fragColor = float4(0.0, 0.0, 0.0, 1.0);
                (void)uv; (void)fragCoord; (void)u_time; (void)u_resolution; (void)u_mouse;
                (void)u_mouse4; (void)u_frame; (void)u_tex0; (void)u_samp; (void)_trove_fragColor;
                \(guardedBody)
            }

            fragment float4 trove_sandbox_fs(
                SandboxVSOut in [[stage_in]],
                constant SandboxUniforms& _u [[buffer(0)]],
                texture2d<float> u_tex0 [[texture(0)]],
                sampler u_samp [[sampler(0)]]
            ) {
                const float2 fragCoord = in.uv * _u.u_resolution;
                const float2 _mp = float2(_u.u_mouse.x * _u.u_resolution.x, (1.0 - _u.u_mouse.y) * _u.u_resolution.y);
                const float4 _m4 = float4(_mp, _u.u_mouse_down > 0.5 ? _mp : float2(0.0));
                float4 _col = _trove_inline_eval(in.uv, fragCoord, _u.u_time, _u.u_resolution, _u.u_mouse, _m4, _u.u_frame, u_tex0, u_samp);
                _col.rgb *= exp2(_u.u_exposure);
                return _col;
            }
            """
        }
    }
}

// MARK: - 30 FPS Auto-Pausing Metal Sandbox Surface

private struct SandboxShaderUniformsGPU {
    var u_resolution: SIMD2<Float>
    var u_mouse: SIMD2<Float>
    var u_time: Float
    var u_exposure: Float = 0.0
    var u_frame: Int32 = 0
    var u_mouse_down: Float = 0.0
}

private final class ShaderSandboxMetalNSView: NSView {
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var sampler: MTLSamplerState?
    private var defaultTex0: MTLTexture?

    private(set) var pipelineState: MTLRenderPipelineState? = nil
    private var timer: Timer? = nil
    private var occlusionObserver: NSObjectProtocol? = nil
    private var lastTickTime: CFTimeInterval = CACurrentMediaTime()
    private var accumulatedTime: Double = 0
    private var frameCounter: Int32 = 0
    private var mouseNormalized: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)
    private var isMouseDown: Bool = false
    private var trackingAreaRef: NSTrackingArea? = nil

    var speedMultiplier: Double = 1.0
    var exposureEV: Float = 0.0 {
        didSet {
            if abs(oldValue - exposureEV) > 0.001 && !isPlaying {
                renderFrame()
            }
        }
    }

    var isPlaying: Bool = true {
        didSet {
            guard oldValue != isPlaying else { return }
            if isPlaying {
                lastTickTime = CACurrentMediaTime()
                syncTimerState()
            } else {
                let now = CACurrentMediaTime()
                accumulatedTime += max(0, now - lastTickTime) * speedMultiplier
                lastTickTime = now
                stopTimer()
            }
        }
    }

    override init(frame frameRect: NSRect) {
        self.device = TroveMetalCapabilities.sharedDevice
        self.commandQueue = device?.makeCommandQueue()
        super.init(frame: frameRect)
        wantsLayer = true
        setupResources()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        TroveStageMetalHelpers.makeCAMetalLayer(device: device, pixelFormat: .bgra8Unorm, colorSpaceName: CGColorSpace.sRGB)
    }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    private func setupResources() {
        guard let device else { return }
        metalLayer?.device = device
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .repeat
        sd.tAddressMode = .repeat
        sampler = device.makeSamplerState(descriptor: sd)

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 64, height: 64, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        if let tex = device.makeTexture(descriptor: desc) {
            var px = [UInt8](repeating: 255, count: 64 * 64 * 4)
            for y in 0..<64 {
                for x in 0..<64 {
                    let o = (y * 64 + x) * 4
                    px[o + 0] = UInt8(x * 4)
                    px[o + 1] = UInt8(y * 4)
                    px[o + 2] = UInt8(((x ^ y) & 0x3F) * 4)
                    px[o + 3] = 255
                }
            }
            px.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    tex.replace(region: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0, withBytes: base, bytesPerRow: 64 * 4)
                }
            }
            defaultTex0 = tex
        }
    }

    func setPipeline(_ pipeline: MTLRenderPipelineState?) {
        // Avoid redundant nextDrawable() stalls when SwiftUI re-evaluates unrelated UI state
        if pipelineState === pipeline {
            syncTimerState()
            return
        }
        pipelineState = pipeline
        renderFrame()
        syncTimerState()
    }

    func resetTime() {
        accumulatedTime = 0
        frameCounter = 0
        lastTickTime = CACurrentMediaTime()
        renderFrame()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseDown(with event: NSEvent) {
        isMouseDown = true
        updateMouse(from: event)
    }

    override func mouseUp(with event: NSEvent) {
        isMouseDown = false
        updateMouse(from: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateMouse(from: event)
    }

    override func mouseDragged(with event: NSEvent) {
        isMouseDown = true
        updateMouse(from: event)
    }

    private func updateMouse(from event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let nx = Float(max(0, min(1, pt.x / max(1, bounds.width))))
        let ny = Float(max(0, min(1, 1.0 - pt.y / max(1, bounds.height))))
        mouseNormalized = SIMD2<Float>(nx, ny)
        if !isPlaying { renderFrame() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
            occlusionObserver = nil
        }
        if let win = window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncTimerState()
                }
            }
        }
        syncTimerState()
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
        renderFrame()
    }

    private func updateDrawableSize() {
        TroveStageMetalHelpers.syncDrawableSize(of: metalLayer, in: self)
    }

    private var isEffectivelyVisible: Bool {
        guard let win = window else { return false }
        if isHiddenOrHasHiddenAncestor { return false }
        return win.occlusionState.contains(.visible)
    }

    private func syncTimerState() {
        if isPlaying && pipelineState != nil && isEffectivelyVisible {
            if timer == nil {
                lastTickTime = CACurrentMediaTime()
                timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if !self.isEffectivelyVisible {
                            self.stopTimer()
                            return
                        }
                        self.renderFrame()
                    }
                }
            }
        } else {
            stopTimer()
        }
    }

    func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func renderFrame() {
        guard let ml = metalLayer,
              let pipelineState,
              let commandQueue,
              let sampler,
              let tex0 = defaultTex0
        else { return }
        updateDrawableSize()
        guard ml.drawableSize.width >= 1, ml.drawableSize.height >= 1,
              let drawable = ml.nextDrawable(),
              let cmdBuf = commandQueue.makeCommandBuffer()
        else { return }

        let now = CACurrentMediaTime()
        if isPlaying {
            accumulatedTime += max(0, min(0.25, now - lastTickTime)) * speedMultiplier
            frameCounter &+= 1
        }
        lastTickTime = now

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipelineState)
        var u = SandboxShaderUniformsGPU(
            u_resolution: SIMD2<Float>(Float(ml.drawableSize.width), Float(ml.drawableSize.height)),
            u_mouse: mouseNormalized,
            u_time: Float(accumulatedTime),
            u_exposure: exposureEV,
            u_frame: frameCounter,
            u_mouse_down: isMouseDown ? 1.0 : 0.0
        )
        enc.setFragmentBytes(&u, length: MemoryLayout<SandboxShaderUniformsGPU>.stride, index: 0)
        enc.setFragmentTexture(tex0, index: 0)
        enc.setFragmentSamplerState(sampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    deinit {
        timer?.invalidate()
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }
}

private struct ShaderSandboxMetalRepresentable: NSViewRepresentable {
    let pipeline: MTLRenderPipelineState?
    let isPlaying: Bool
    let speedMultiplier: Double
    let exposureEV: Float
    let resetToken: UInt64

    final class Coordinator {
        var lastResetToken: UInt64 = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ShaderSandboxMetalNSView {
        let v = ShaderSandboxMetalNSView(frame: .zero)
        v.speedMultiplier = speedMultiplier
        v.exposureEV = exposureEV
        v.isPlaying = isPlaying
        v.setPipeline(pipeline)
        context.coordinator.lastResetToken = resetToken
        return v
    }

    func updateNSView(_ nsView: ShaderSandboxMetalNSView, context: Context) {
        nsView.speedMultiplier = speedMultiplier
        nsView.exposureEV = exposureEV
        nsView.isPlaying = isPlaying
        nsView.setPipeline(pipeline)
        if context.coordinator.lastResetToken != resetToken {
            context.coordinator.lastResetToken = resetToken
            nsView.resetTime()
        }
    }

    static func dismantleNSView(_ nsView: ShaderSandboxMetalNSView, coordinator: Coordinator) {
        nsView.stopTimer()
    }
}

// MARK: - Phase 3 Safe Metal Fragment Shader Sandbox Stage View

struct MetalShaderSandboxView: View {
    let shaderURL: URL?
    let initialSource: String?
    let title: String
    var embeddedCompact: Bool = false
    var isWritable: Bool = true
    var readOnlyReason: String = ""
    var onSaveVirtualSource: ((String) -> Void)? = nil
    var onToast: ((String, ToastSeverity) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme

    private enum SandboxStatus {
        case loading
        case live(pipeline: MTLRenderPipelineState, canaryMs: Double, language: ShaderSourceLanguage)
        case staticLanguagePreview(language: ShaderSourceLanguage, notice: String)
        case unsafeFallback(reason: String, language: ShaderSourceLanguage)
    }

    @ViewState private var rawSource: String = ""
    @ViewState private var editDraft: String = ""
    @ViewState private var isEditingSource: Bool = false
    @ViewState private var status: SandboxStatus = .loading
    @ViewState private var detectedLanguage: ShaderSourceLanguage = .sandboxMSL
    @ViewState private var isPlaying: Bool = true
    @ViewState private var showSourcePane: Bool = false
    @ViewState private var speedMultiplier: Double = 1.0
    @ViewState private var exposureEV: Double = 0.0
    @ViewState private var resetToken: UInt64 = 0
    @ViewState private var probeTask: Task<Void, Never>? = nil

    private var isDark: Bool { colorScheme == .dark }

    private var cardBackground: Color {
        isDark ? Color(white: 0.11).opacity(0.96) : Color(nsColor: .windowBackgroundColor).opacity(0.98)
    }

    private var surfaceFill: Color {
        isDark ? Color.black.opacity(0.40) : Color(nsColor: .textBackgroundColor)
    }

    private var chipFill: Color {
        isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.065)
    }

    private var borderColor: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12)
    }

    private var highlightLanguage: CodeLanguage {
        switch detectedLanguage {
        case .sandboxMSL, .metalFile: return .metal
        case .glsl: return .glsl
        case .wgsl: return .wgsl
        case .hlsl: return .hlsl
        }
    }

    var body: some View {
        let content = VStack(spacing: embeddedCompact ? 8 : 12) {
            headerBar

            switch status {
            case .loading:
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(embeddedCompact ? .regular : .large)
                    Text(TroveL10n.t("shader.validating", fallback: "正在校验着色器子集并执行 128×128 金丝雀安全试跑…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, minHeight: embeddedCompact ? 240 : 320, maxHeight: embeddedCompact ? .infinity : 500)

            case .live(let pipeline, _, _):
                VStack(spacing: embeddedCompact ? 6 : 10) {
                    HStack(spacing: 12) {
                        ShaderSandboxMetalRepresentable(
                            pipeline: pipeline,
                            isPlaying: isPlaying,
                            speedMultiplier: speedMultiplier,
                            exposureEV: Float(exposureEV),
                            resetToken: resetToken
                        )
                        .background(Color.black)
                        .frame(minHeight: embeddedCompact ? 220 : 300, maxHeight: embeddedCompact ? .infinity : 460)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(borderColor, lineWidth: 0.75)
                        )

                        if !embeddedCompact && (showSourcePane || isEditingSource) {
                            sourceInspectorPane
                                .frame(width: 360, height: 420)
                        }
                    }

                    // Interactive Speed & Exposure Parameter Bar
                    parameterBar
                }

            case .staticLanguagePreview(let lang, let notice):
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.cyan)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(TroveL10n.f("shader.static_lang_title", fallback: "%@ 源码预览", lang.displayName))
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.cyan)
                            Text(notice)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(Color.cyan.opacity(0.11), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.cyan.opacity(0.32), lineWidth: 0.8)
                    )

                    if !embeddedCompact {
                        sourceInspectorPane
                    } else {
                        Spacer(minLength: 0)
                    }
                }
                .frame(minHeight: embeddedCompact ? 180 : 320, maxHeight: embeddedCompact ? .infinity : 520)

            case .unsafeFallback(let reason, _):
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "shield.slash.fill")
                            .font(.title3)
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(TroveL10n.t("shader.fallback_title", fallback: "已自动熔断并降级为静态源码视图"))
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.orange)
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(4)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.8)
                    )

                    if !embeddedCompact {
                        sourceInspectorPane
                    } else {
                        Spacer(minLength: 0)
                    }
                }
                .frame(minHeight: embeddedCompact ? 180 : 320, maxHeight: embeddedCompact ? .infinity : 520)
            }
        }

        return Group {
            if embeddedCompact {
                content
                    .padding(10)
                    .background(surfaceFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(borderColor, lineWidth: 0.75)
                    )
            } else {
                content
                    .padding(20)
                    .frame(maxWidth: (showSourcePane || isEditingSource) ? 1040 : 920, maxHeight: 680)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(cardBackground)
                            .overlay(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(borderColor, lineWidth: 1)
                            )
                    )
                    .shadow(color: .black.opacity(isDark ? 0.45 : 0.18), radius: 28, y: 12)
            }
        }
        .onAppear { runValidationAndCanary(overrideSource: nil) }
        .troveOnChange(of: shaderURL) { _, _ in
            isEditingSource = false
            runValidationAndCanary(overrideSource: nil)
        }
        .troveOnChange(of: initialSource) { _, next in
            if shaderURL == nil, !isEditingSource, let next, !next.isEmpty, next != rawSource {
                runValidationAndCanary(overrideSource: nil)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveStageTogglePlayPause)) { _ in
            if case .live = status, !isEditingSource {
                isPlaying.toggle()
            }
        }
        .troveOnKeyPress(keys: [.return]) { press in
            if press.modifiers.contains(.command) && isEditingSource {
                recompileLiveDraft()
                return .handled
            }
            return .ignored
        }
        .onDisappear { probeTask?.cancel() }
    }

    private var parameterBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                Image(systemName: "speedometer")
                    .font(.caption2)
                    .foregroundStyle(.cyan)
                Text(String(format: "%.2f×", speedMultiplier))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 38, alignment: .leading)
                Slider(value: $speedMultiplier, in: 0.25...2.5, step: 0.05)
                    .frame(width: embeddedCompact ? 80 : 110)
            }

            HStack(spacing: 6) {
                Image(systemName: "sun.max")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                Text(String(format: "%+.1f EV", exposureEV))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 50, alignment: .leading)
                Slider(value: $exposureEV, in: -2.0...2.0, step: 0.1)
                    .frame(width: embeddedCompact ? 80 : 110)
            }

            Spacer(minLength: 4)

            if abs(speedMultiplier - 1.0) > 0.01 || abs(exposureEV) > 0.01 {
                Button(TroveL10n.t("shader.reset_params", fallback: "重置参数")) {
                    speedMultiplier = 1.0
                    exposureEV = 0.0
                }
                .buttonStyle(.plain)
                .font(.caption2)
                .foregroundStyle(.cyan)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(chipFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var headerBar: some View {
        HStack(spacing: embeddedCompact ? 6 : 8) {
            if !embeddedCompact {
                Image(systemName: "sparkles.tv")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.cyan)
            }

            VStack(alignment: .leading, spacing: 2) {
                if !embeddedCompact {
                    Text(title.isEmpty ? (shaderURL?.lastPathComponent ?? "Metal Shader Sandbox") : title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }

                HStack(spacing: 4) {
                    if !embeddedCompact {
                        badge("30 fps", tint: .secondary)
                        badge("≤4096", tint: .secondary)
                    }
                    switch status {
                    case .live(_, let ms, let lang):
                        badge(lang.displayName, tint: .secondary)
                        badge(String(format: "%.1f ms", ms), tint: .green)
                    case .staticLanguagePreview(let lang, _):
                        badge(lang.displayName, tint: .secondary)
                        badge(TroveL10n.t("shader.badge.source_only", fallback: "源码预览"), tint: .secondary)
                    case .unsafeFallback(_, let lang):
                        badge(lang.displayName, tint: .secondary)
                        badge(TroveL10n.t("shader.badge.tripped", fallback: "已熔断"), tint: .orange)
                    case .loading:
                        EmptyView()
                    }
                }
            }

            Spacer(minLength: 4)

            if case .live = status {
                Button {
                    isPlaying.toggle()
                } label: {
                    Label(
                        isPlaying ? TroveL10n.t("common.pause", fallback: "暂停") : TroveL10n.t("shader.run", fallback: "运行"),
                        systemImage: isPlaying ? "pause.fill" : "play.fill"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, embeddedCompact ? 8 : 10)
                    .padding(.vertical, 4.5)
                    .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    resetToken &+= 1
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary.opacity(0.85))
                        .frame(width: 26, height: 24)
                        .background(chipFill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("shader.reset_time", fallback: "重置 u_time = 0"))
                .help(TroveL10n.t("shader.reset_time", fallback: "重置 u_time = 0"))
            }

            if !embeddedCompact {
                if detectedLanguage != .wgsl && detectedLanguage != .hlsl {
                    Button {
                        if isEditingSource {
                            isEditingSource = false
                        } else {
                            editDraft = rawSource
                            showSourcePane = true
                            isEditingSource = true
                        }
                    } label: {
                        Label(
                            isEditingSource
                                ? TroveL10n.t("shader.done_edit", fallback: "退出编辑")
                                : TroveL10n.t("shader.live_edit", fallback: "实时编辑"),
                            systemImage: isEditingSource ? "checkmark.circle" : "slider.horizontal.below.rectangle"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(isEditingSource ? .mint : .primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(isEditingSource ? Color.mint.opacity(0.20) : chipFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("shader.live_edit_help", fallback: "内存沙箱实时编辑并按 ⌘↩ 重新编译"))
                }

                if case .live = status, !isEditingSource {
                    Button {
                        showSourcePane.toggle()
                    } label: {
                        Label(
                            showSourcePane
                                ? TroveL10n.t("shader.hide_source", fallback: "隐藏源码")
                                : TroveL10n.t("shader.show_source", fallback: "查看源码"),
                            systemImage: "chevron.left.forwardslash.chevron.right"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(showSourcePane ? Color.cyan.opacity(0.22) : chipFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    TrovePasteboard.copy(isEditingSource ? editDraft : rawSource)
                    onToast?(TroveL10n.t("shader.copied", fallback: "已复制着色器源码"), .success)
                } label: {
                    Label(TroveL10n.t("shader.copy_source", fallback: "复制源码"), systemImage: "doc.on.doc")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(chipFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(rawSource.isEmpty && editDraft.isEmpty)
            }
        }
    }

    @ViewBuilder
    private var sourceInspectorPane: some View {
        if isEditingSource {
            VStack(spacing: 0) {
                TextEditor(text: $editDraft)
                    .font(.system(size: 11.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .foregroundStyle(.primary)
                    .padding(8)
                HStack(spacing: 8) {
                    Button {
                        recompileLiveDraft()
                    } label: {
                        Label(TroveL10n.t("shader.recompile", fallback: "重编译 (⌘↩)"), systemImage: "play.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.accentColor, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    if let onSaveVirtualSource {
                        Button {
                            guard isWritable else {
                                onToast?(readOnlyReason, .warning)
                                return
                            }
                            onSaveVirtualSource(editDraft)
                            recompileLiveDraft()
                            onToast?(TroveL10n.t("shader.saved_virtual", fallback: "着色器源码已保存"), .success)
                        } label: {
                            Label(TroveL10n.t("common.save", fallback: "保存"), systemImage: "square.and.arrow.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(isWritable ? .mint : .secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(chipFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(!isWritable)
                        .help(isWritable ? TroveL10n.t("shader.save_virtual_help", fallback: "保存修改到此内联着色器资产") : readOnlyReason)
                    }

                    Spacer()

                    Button(TroveL10n.t("shader.revert_draft", fallback: "还原")) {
                        editDraft = rawSource
                    }
                    .buttonStyle(.plain)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(chipFill)
            }
            .background(surfaceFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.mint.opacity(0.45), lineWidth: 0.9)
            )
        } else {
            let lines = rawSource.isEmpty ? ["// (empty)"] : rawSource.components(separatedBy: .newlines)
            SelectableCodeTextView(
                lines: lines,
                language: highlightLanguage,
                isDark: isDark,
                lineWrap: false,
                matchLines: [],
                activeHitLine: -1,
                scrollTargetLine: nil,
                scrollRequestId: 0
            )
            .background(surfaceFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.75)
            )
        }
    }

    private func recompileLiveDraft() {
        runValidationAndCanary(overrideSource: editDraft)
    }

    @ViewBuilder
    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.16), in: Capsule())
    }

    private func runValidationAndCanary(overrideSource: String?) {
        probeTask?.cancel()
        status = .loading
        let url = shaderURL
        let inline = overrideSource ?? initialSource
        let titleSnap = title

        probeTask = Task.detached(priority: .userInitiated) {
            let loadedText: String
            if let inline, !inline.isEmpty {
                loadedText = inline
            } else if let url,
                      !ICloudPlatformService.isDataless(path: url.path),
                      let text = try? String(contentsOf: url, encoding: .utf8)
            {
                loadedText = text
            } else {
                await MainActor.run {
                    self.rawSource = ""
                    self.detectedLanguage = .sandboxMSL
                    self.status = .unsafeFallback(
                        reason: TroveL10n.t("shader.err.read_failed", fallback: "无法读取着色器源码文件"),
                        language: .sandboxMSL
                    )
                }
                return
            }

            guard !Task.isCancelled else { return }

            let detectedLang = ShaderSourceLanguage.detect(url: url, title: titleSnap, source: loadedText)

            switch ShaderSandboxGuard.preprocessAndValidate(loadedText, language: detectedLang) {
            case .failure(.unsupportedLiveLanguage(let lang)):
                await MainActor.run {
                    self.rawSource = loadedText
                    self.detectedLanguage = lang
                    self.status = .staticLanguagePreview(
                        language: lang,
                        notice: ShaderGuardError.unsupportedLiveLanguage(lang).localizedDescription
                    )
                }
                return

            case .failure(let err):
                await MainActor.run {
                    self.rawSource = loadedText
                    self.detectedLanguage = detectedLang
                    self.status = .unsafeFallback(reason: err.localizedDescription, language: detectedLang)
                }
                return

            case .success(let guardedMSL):
                guard let device = TroveMetalCapabilities.sharedDevice else {
                    await MainActor.run {
                        self.rawSource = loadedText
                        self.detectedLanguage = detectedLang
                        self.status = .unsafeFallback(
                            reason: TroveL10n.t("shader.err.no_metal", fallback: "当前系统无可用 Metal GPU 设备"),
                            language: detectedLang
                        )
                    }
                    return
                }
                let probe = await ShaderSandboxGuard.runCanaryProbeAsync(mslSource: guardedMSL, device: device)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.rawSource = loadedText
                    self.detectedLanguage = detectedLang
                    switch probe {
                    case .success(let ok):
                        self.status = .live(pipeline: ok.pipeline, canaryMs: ok.gpuDurationMs, language: detectedLang)
                    case .failure(let err):
                        self.status = .unsafeFallback(reason: err.localizedDescription, language: detectedLang)
                    }
                }
            }
        }
    }
}

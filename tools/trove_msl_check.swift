import Foundation
import Metal

struct ShaderJob: Decodable {
    let id: String
    let languageVersion: String // "3.0", "2.4", or "default"
    let source: String
    let requiredFunctions: [String]
}

struct RequestPayload: Decodable {
    let shaders: [ShaderJob]
}

struct ShaderResult: Encodable {
    let id: String
    let languageVersion: String
    let ok: Bool
    let skipped: Bool
    let skipReason: String?
    let compileMs: Double
    let checkedFunctions: Int
    let missingFunctions: [String]
    let diagnostics: String?
}

struct ResponsePayload: Encodable {
    let skipped: Bool
    let skipReason: String?
    let deviceName: String?
    let supportsMetal3: Bool
    let totalGpuMs: Double
    let results: [ShaderResult]
}

private func writeJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    if let data = try? encoder.encode(value) {
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
    }
}

private func nowMs() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
}

let inputData: Data
if CommandLine.arguments.count > 1 {
    let path = CommandLine.arguments[1]
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
        fputs("[trove-msl-check] Failed to read input file: \(path)\n", stderr)
        exit(2)
    }
    inputData = data
} else {
    inputData = FileHandle.standardInput.readDataToEndOfFile()
}

let payload: RequestPayload
do {
    payload = try JSONDecoder().decode(RequestPayload.self, from: inputData)
} catch {
    fputs("[trove-msl-check] Failed to decode request JSON: \(error)\n", stderr)
    exit(2)
}

guard let device = MTLCreateSystemDefaultDevice() else {
    writeJSON(ResponsePayload(
        skipped: true,
        skipReason: "MTLCreateSystemDefaultDevice() returned nil (no Metal GPU available)",
        deviceName: nil,
        supportsMetal3: false,
        totalGpuMs: 0,
        results: []
    ))
    exit(0)
}

let supportsMetal3 = device.supportsFamily(.metal3)
let tStart = nowMs()
let jobs = payload.shaders
let lock = NSLock()
var results = [ShaderResult?](repeating: nil, count: jobs.count)

DispatchQueue.concurrentPerform(iterations: jobs.count) { idx in
    let job = jobs[idx]
    let t0 = nowMs()

    if job.languageVersion == "3.0" && !supportsMetal3 {
        let r = ShaderResult(
            id: job.id,
            languageVersion: job.languageVersion,
            ok: true,
            skipped: true,
            skipReason: "Metal device '\(device.name)' does not support Metal 3 (v3.0)",
            compileMs: nowMs() - t0,
            checkedFunctions: 0,
            missingFunctions: [],
            diagnostics: nil
        )
        lock.lock()
        results[idx] = r
        lock.unlock()
        return
    }

    let opts: MTLCompileOptions?
    switch job.languageVersion {
    case "3.0":
        let o = MTLCompileOptions()
        o.languageVersion = .version3_0
        opts = o
    case "2.4":
        let o = MTLCompileOptions()
        o.languageVersion = .version2_4
        opts = o
    default:
        opts = nil
    }

    do {
        let library = try device.makeLibrary(source: job.source, options: opts)
        var missing: [String] = []
        for fn in job.requiredFunctions {
            if library.makeFunction(name: fn) == nil {
                missing.append(fn)
            }
        }
        let r = ShaderResult(
            id: job.id,
            languageVersion: job.languageVersion,
            ok: missing.isEmpty,
            skipped: false,
            skipReason: nil,
            compileMs: nowMs() - t0,
            checkedFunctions: job.requiredFunctions.count,
            missingFunctions: missing,
            diagnostics: nil
        )
        lock.lock()
        results[idx] = r
        lock.unlock()
    } catch {
        let r = ShaderResult(
            id: job.id,
            languageVersion: job.languageVersion,
            ok: false,
            skipped: false,
            skipReason: nil,
            compileMs: nowMs() - t0,
            checkedFunctions: 0,
            missingFunctions: [],
            diagnostics: error.localizedDescription
        )
        lock.lock()
        results[idx] = r
        lock.unlock()
    }
}

let finalResults = results.compactMap { $0 }
let allOk = finalResults.allSatisfy { $0.ok }
let response = ResponsePayload(
    skipped: false,
    skipReason: nil,
    deviceName: device.name,
    supportsMetal3: supportsMetal3,
    totalGpuMs: nowMs() - tStart,
    results: finalResults
)
writeJSON(response)
exit(allOk ? 0 : 1)

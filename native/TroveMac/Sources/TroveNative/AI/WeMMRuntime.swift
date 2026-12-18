import Foundation
import CoreGraphics
import ImageIO
import Darwin

/// One resident worker for all windows. Each JSON line is a separate inference
/// (the worker resets the KV state). No network listener or bundled runtime.
final class WeMMRuntime: @unchecked Sendable {
    static let shared = WeMMRuntime()
    enum ImageDetail: Int {
        case standard = 768
        case quick = 384
    }

    private let queue = DispatchQueue(label: "com.trove.wemm", qos: .userInitiated)
    private let imageAdmission = NSLock()
    private var session: Session?
    private var idle: DispatchWorkItem?

    static var executable: URL {
        AIModelManager.runtimesRootDir.appendingPathComponent("wemm-v1/wemm-native-embed")
    }

    private struct Reply: Decodable {
        let error: String?
        let embedding: [Float]?
        let dimension: Int?
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "WeMM", code: 1, userInfo: [NSLocalizedDescriptionKey: "WeMM · " + message])
    }

    private final class Session {
        let packId: String
        let process = Process()
        let input = Pipe()
        let output = Pipe()

        init(packId: String, directory: URL) throws {
            self.packId = packId
            process.executableURL = WeMMRuntime.executable
            process.arguments = ["--model", directory.path, "--format", "Q4_K_M",
                                 "--gpu-layers", "99", "--context", "4096", "--threads", "4"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try process.run()
        }

        deinit {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }

        func infer(item: [String: String], dimension: Int) throws -> [Float] {
            let request = try JSONSerialization.data(withJSONObject: ["content": [item]])
            guard request.count <= 64 * 1024 else {
                throw failure(TroveL10n.t("wemm.long", fallback: "查询过长，请缩短描述。"))
            }
            try input.fileHandleForWriting.write(contentsOf: request + [10])
            let reader = output.fileHandleForReading
            var reply = Data()
            var buffer = [UInt8](repeating: 0, count: 16384)
            let deadline = ProcessInfo.processInfo.systemUptime + 120
            while reply.last != 10 {
                var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
                let status = poll(&fd, 1, Int32(remaining * 1000))
                if status < 0 && errno == EINTR { continue }
                let count = status > 0 ? Darwin.read(reader.fileDescriptor, &buffer, buffer.count) : 0
                if count < 0 && errno == EINTR { continue }
                guard count > 0, reply.count + count <= 262144 else {
                    throw failure(TroveL10n.t("wemm.worker_error", fallback: "本地推理程序超时或退出，请检查模型和可用内存。"))
                }
                reply.append(contentsOf: buffer.prefix(count))
            }
            let result = try JSONDecoder().decode(Reply.self, from: reply)
            if let message = result.error { throw failure(message) }
            guard result.dimension == dimension, let vector = result.embedding,
                  vector.count == dimension, vector.allSatisfy(\.isFinite),
                  vector.contains(where: { $0 != 0 }) else {
                throw failure(TroveL10n.t("wemm.invalid", fallback: "模型返回的向量无效。"))
            }
            return AICoreMLSupport.l2Normalize(vector)
        }
    }

    func reset() {
        queue.async {
            self.idle?.cancel()
            self.idle = nil
            self.session = nil
        }
    }

    func text(_ value: String, packId: String) throws -> [Float] {
        try infer(["type": "text", "text": value], packId: packId)
    }

    func image(_ cg: CGImage, packId: String, detail: ImageDetail = .standard) throws -> [Float] {
        // Only a bounded, metadata-free raster is passed to the upstream image decoder.
        let dir = AIModelManager.runtimesRootDir.appendingPathComponent("wemm-v1/frames")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = dir.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: path) }
        guard let dest = CGImageDestinationCreateWithURL(path as CFURL, "public.png" as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let scale = min(1, Double(detail.rawValue) / Double(max(cg.width, cg.height)))
        if scale < 1 {
            let width = max(1, Int(Double(cg.width) * scale))
            let height = max(1, Int(Double(cg.height) * scale))
            guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let small = ctx.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
            CGImageDestinationAddImage(dest, small, nil)
        } else {
            CGImageDestinationAddImage(dest, cg, nil)
        }
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
        // Prepare images in parallel, but admit only one to the shared worker at a time.
        // Text searches can queue behind the running image instead of the entire batch.
        return try imageAdmission.withLock {
            try infer(["type": "image", "image": path.path], packId: packId)
        }
    }

    private func infer(_ item: [String: String], packId: String) throws -> [Float] {
        try queue.sync {
            try Task.checkCancellation()
            guard let spec = AIModelManager.spec(for: packId), spec.isWeMM else {
                throw CocoaError(.fileReadUnknown)
            }
            idle?.cancel()
            do {
                if session?.packId != packId || session?.process.isRunning != true {
                    session = nil
                    session = try Session(packId: packId, directory: AIModelManager.compiledDir(packId))
                }
                guard let session else { throw CocoaError(.executableNotLoadable) }
                let vector = try session.infer(item: item, dimension: spec.dim)
                let release = DispatchWorkItem { [weak self] in self?.session = nil }
                idle = release
                queue.asyncAfter(deadline: .now() + 12, execute: release)
                return vector
            } catch {
                session = nil
                throw error
            }
        }
    }
}

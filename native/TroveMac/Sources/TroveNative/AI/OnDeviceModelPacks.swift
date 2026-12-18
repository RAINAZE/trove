import Foundation

extension AIModelPackSpec {
    var isWeMM: Bool {
        id == AIModelManager.weMM4BId || id == AIModelManager.weMM2BId
    }

    var preparationHint: String? {
        if isWeMM && !AIModelManager.hasWeMMRuntime {
            return TroveL10n.t("wemm.setup", fallback: "需安装命令行工具和 CMake。运行 Prepare-WeMM.command，再检查安装并选择要下载的权重。")
        }
        if id == AIModelManager.faceKPRPEId {
            return TroveL10n.t("kprpe.setup", fallback: "请先核对训练数据许可。商业使用需另行授权。安装 uv 后运行 Prepare-AdaFace.command，在本机转换，再点按「检查安装」。")
        }
        return nil
    }
}

extension AIModelManager {
    nonisolated static let weMM4BId = "wemm-embedding-4b-q4"
    nonisolated static let weMM2BId = "wemm-embedding-2b-q4"
    nonisolated static let faceKPRPEId = "adaface-vit-kprpe-webface4m"

    nonisolated static var hasWeMMRuntime: Bool {
        FileManager.default.isExecutableFile(atPath: WeMMRuntime.executable.path)
    }

    nonisolated static var recommendedSemanticId: String {
        #if arch(arm64)
        if #available(macOS 15, *), hasWeMMRuntime {
            return ProcessInfo.processInfo.physicalMemory >= 16 << 30 ? weMM4BId : weMM2BId
        }
        #endif
        return semanticSigLIP2Id
    }

    nonisolated static var selectedSemanticId: String {
        if let id = UserDefaults.standard.string(forKey: "trove.ai.semanticPack"),
           let spec = spec(for: id), spec.capability == .semantic, spec.isSupportedOnCurrentHost {
            return id
        }
        return supportedPacks.first(where: { $0.capability == .semantic && isPackReady($0.id) })?.id
            ?? recommendedSemanticId
    }

    nonisolated static var selectedFaceId: String {
        guard let id = UserDefaults.standard.string(forKey: "trove.ai.facePack"),
              let spec = spec(for: id), spec.capability == .face, spec.isSupportedOnCurrentHost
        else { return faceAuraFaceId }
        return id
    }

    nonisolated static func weMMPack(large: Bool) -> AIModelPackSpec {
        let size = large ? "4B" : "2B"
        func file(_ name: String, _ count: Int64, _ digest: String) -> AIModelRemoteFile {
            AIModelRemoteFile(remotePath: name, localRelPath: name, minBytes: count, sha256: digest)
        }
        return AIModelPackSpec(
            id: large ? weMM4BId : weMM2BId, domain: .semantic,
            name: "WeMM-Embedding-\(size)", subtitle: "Tencent · GGUF Q4_K_M · Metal",
            license: "Apache-2.0", commercialOK: true, dim: large ? 2560 : 2048,
            approxSizeMB: large ? 5937 : 3180, metricsSummary: "GGUF Q4_K_M + FP16 · Metal",
            repoId: "tencent/WeMM-Embedding-\(size)-GGUF",
            revision: large ? "a04cabbcab0932a59ea7542a7cba1ac5b215262e" : "0c5aab338976dccc22c14e6c193e65a219f5b854",
            extractKind: .directFiles,
            files: large ? [
                file("config.json", 2911, "9b21ac1205afdb5b5f29d170d0e746d9348dc4ddf3f83641fafd5e7eb8d2a77f"),
                file("language-Q4_K_M.gguf", 5264643712, "15e7ce5045e4f887d505f603d975c889c3cf69a0d2605e493b355df12c3121f6"),
                file("mmproj-F16.gguf", 672423744, "f78af0b3f08fe670d0304c53a53b61083c3be2e55bbf0a968e522add8172f040")
            ] : [
                file("config.json", 2706, "8f209c782e3ed3f0728442aebb3b46b25e40d68cef8ee9147250edaadf1253c6"),
                file("language-Q4_K_M.gguf", 2511311456, "22cd8cfa1f81ca4ede8ec9a5caedf8543ec8ab06fd35a0cda98d297dec0542f7"),
                file("mmproj-F16.gguf", 668227392, "3898322e24ccfd6044b67ebbd03b68707715fff1284e2b4d24e58412b5d9857e")
            ],
            compiledTargets: [:], colorOrder: .rgb, inputNorm: .uint8ZeroTo255,
            minMacOSMajor: 15, requiresAppleSilicon: true
        )
    }

    nonisolated static let kprpePack = AIModelPackSpec(
        id: faceKPRPEId, domain: .face, name: "AdaFace ViT KP-RPE · WebFace4M",
        subtitle: "ViT Base · KP-RPE · Core ML", license: "AdaFace / WebFace4M",
        commercialOK: false, dim: 512, approxSizeMB: 460, metricsSummary: "RGB 112 × 112 · KP-RPE",
        repoId: "minchul/cvlface_adaface_vit_base_kprpe_webface4m",
        revision: "6530d73fb0af4d1d8287f31d559780c648ebd22a",
        extractKind: .directFiles,
        files: [AIModelRemoteFile(remotePath: "model.safetensors", localRelPath: "model.safetensors",
                                 minBytes: 460344344, sha256: "3c6d37ea874c2f38ffc9a7f0e9247efc994c3fb5c12d044759ac294e19d127f7")],
        compiledTargets: ["face": "face.mlpackage"], colorOrder: .rgb, inputNorm: .minusOneToOne,
        minMacOSMajor: 15, requiresAppleSilicon: true
    )

    nonisolated static func deployWeMM(_ spec: AIModelPackSpec, hashes: [String: String]) throws {
        let fm = FileManager.default
        let raw = rawDir(spec.id)
        let target = compiledDir(spec.id)
        guard hasWeMMRuntime else {
            throw NSError(domain: "WeMM", code: 1, userInfo: [NSLocalizedDescriptionKey: spec.preparationHint ?? spec.name])
        }
        for file in spec.files {
            let src = raw.appendingPathComponent(file.localRelPath)
            let hash = try hashes[file.localRelPath] ?? sha256Hex(of: src)
            guard hash == file.sha256 else {
                throw NSError(domain: "WeMM", code: 2, userInfo: [NSLocalizedDescriptionKey: "SHA-256 · " + file.localRelPath])
            }
        }
        // Publish only the three verified data files. Never execute code from an imported model folder.
        let stage = packRootDir(spec.id).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        for file in spec.files {
            let src = raw.appendingPathComponent(file.localRelPath)
            try fm.linkItem(at: src, to: stage.appendingPathComponent(file.localRelPath))
        }
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: stage)
        } else {
            try fm.moveItem(at: stage, to: target)
        }
        cleanupRawAfterCompile(packId: spec.id)
    }
}

import AppKit
import Foundation

@MainActor
enum TroveAssetPackHandler {
    static func isAssetPackURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "trovepack" || ext == "eaglepack"
    }

    static func handleOpenedPackURLs(_ urls: [URL]) {
        let packURLs = urls.filter { isAssetPackURL($0) }
        guard let first = packURLs.first else { return }

        NSApp.troveActivate()
        let active = WorkspaceWindowManager.shared.activeAppState
        let isTrovePack = first.pathExtension.lowercased() == "trovepack"
        let displayTitle = packURLs.count == 1
            ? first.lastPathComponent
            : TroveL10n.f("pack.open.multi_title", fallback: "%@ 等 %d 个素材包", first.lastPathComponent, packURLs.count)

        let canMergeIntoCurrent = (active.libHandle != nil && active.libraryKind == .troveManaged && active.isWritable)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = isTrovePack
            ? TroveL10n.f("pack.open.trovepack_title", fallback: "打开 Trove 素材包「%@」", displayTitle)
            : TroveL10n.f("pack.open.eaglepack_title", fallback: "打开 Eagle 素材包「%@」", displayTitle)

        if canMergeIntoCurrent {
            alert.informativeText = TroveL10n.f(
                "lifecycle.s2.pack.merge_or_new_info",
                fallback: "可将素材包内的条目、标签与文件夹直接解包合并到当前资源库「%@」，或解包为独立的 .trovelib 资源库。",
                active.libraryName
            )
            alert.addButton(withTitle: TroveL10n.t("lifecycle.s2.pack.btn.unpack_merge", fallback: "解包并合并到当前资源库"))
            alert.addButton(withTitle: TroveL10n.t("lifecycle.s2.pack.btn.unpack_standalone", fallback: "解包为独立资源库…"))
            alert.addButton(withTitle: TroveL10n.t("pack.open.import_current", fallback: "导入当前资源库"))
            alert.addButton(withTitle: TroveL10n.t("action.cancel", fallback: "取消"))

            presentPackAlert(alert) { resp in
                switch resp {
                case .alertFirstButtonReturn:
                    unpackPacksIntoCurrentLibrary(packURLs, appState: active)
                case .alertSecondButtonReturn:
                    unpackPacksIntoNewLibrary(packURLs, appState: active)
                case .alertThirdButtonReturn:
                    active.importExternalURLs(packURLs, targetFolderId: nil, preserveFolderStructure: true)
                default:
                    break
                }
            }
        } else {
            let reasonLine: String
            if active.libHandle == nil {
                reasonLine = TroveL10n.t("lifecycle.s2.pack.info.no_library", fallback: "可将此素材包直接解包为独立的 .trovelib 资源库并在 Trove 中打开。")
            } else if active.libraryKind != .troveManaged {
                reasonLine = TroveL10n.f(
                    "lifecycle.s2.pack.info.non_managed",
                    fallback: "当前打开的是「%@」，可将素材包解包为独立的 .trovelib 资源库，或作为归档文件导入。",
                    active.libraryKind.displayName
                )
            } else {
                reasonLine = TroveL10n.f(
                    "lifecycle.s2.pack.info.read_only",
                    fallback: "当前资源库暂不可写入（%@）。可将此素材包解包为独立的 .trovelib 资源库。",
                    active.readOnlyReasonMessage
                )
            }
            alert.informativeText = reasonLine
            alert.addButton(withTitle: TroveL10n.t("lifecycle.s2.pack.btn.unpack_standalone", fallback: "解包为独立资源库…"))
            let canImportIntoCurrent = (active.libHandle != nil && active.isWritable)
            if canImportIntoCurrent {
                alert.addButton(withTitle: TroveL10n.t("pack.open.import_current", fallback: "导入当前资源库"))
            }
            alert.addButton(withTitle: TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"))
            alert.addButton(withTitle: TroveL10n.t("action.cancel", fallback: "取消"))

            presentPackAlert(alert) { resp in
                if resp == .alertFirstButtonReturn {
                    unpackPacksIntoNewLibrary(packURLs, appState: active)
                } else if canImportIntoCurrent && resp == .alertSecondButtonReturn {
                    active.importExternalURLs(packURLs, targetFolderId: nil, preserveFolderStructure: true)
                } else if (canImportIntoCurrent && resp == .alertThirdButtonReturn)
                    || (!canImportIntoCurrent && resp == .alertSecondButtonReturn)
                {
                    NSWorkspace.shared.activateFileViewerSelecting(packURLs)
                }
            }
        }
    }

    private static func presentPackAlert(
        _ alert: NSAlert,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        if let win = NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? WorkspaceWindowManager.shared.existingMainLibraryWindow(includeMiniaturized: false)
        {
            alert.beginSheetModal(for: win) { resp in
                Task { @MainActor in
                    completion(resp)
                }
            }
            return
        }
        let mgr = WorkspaceWindowManager.shared
        mgr.openWindowInvoker?(mgr.preferredMainWindowSessionId)
        NSApp.troveActivate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            if let win = NSApp.keyWindow
                ?? NSApp.mainWindow
                ?? mgr.existingMainLibraryWindow(includeMiniaturized: false)
            {
                alert.beginSheetModal(for: win) { resp in
                    Task { @MainActor in
                        completion(resp)
                    }
                }
            }
        }
    }

    private static func unpackPacksIntoCurrentLibrary(_ packURLs: [URL], appState: AppState) {
        guard let lib = appState.libHandle, appState.libraryKind == .troveManaged else {
            appState.showToast(
                TroveL10n.t("lifecycle.s2.pack.toast.non_native_library", fallback: "当前资源库不是原生 .trovelib，请解包为独立资源库"),
                severity: .warning
            )
            return
        }
        guard appState.guardWritableForLibraryMutation() else { return }

        appState.showToast(TroveL10n.f("lifecycle.s2.pack.toast.merging", fallback: "正在解包合并 %lld 个素材包…", packURLs.count))
        let wq = appState.writeQueue
        let paths = packURLs.map(\.path)
        Task { @MainActor [weak appState] in
            var totalImported = 0
            var totalSkipped = 0
            var totalFolders = 0
            var errors: [String] = []

            for p in paths {
                let res: [String: Any]? = await withCheckedContinuation { cont in
                    wq.async {
                        cont.resume(returning: lib.importAssetPack(path: p, merge: true, dstPath: nil, dryRun: false))
                    }
                }
                if (res?["status"] as? String) == "success",
                   let d = res?["data"] as? [String: Any]
                {
                    totalImported += (d["imported"] as? NSNumber)?.intValue ?? 0
                    totalSkipped += (d["skipped"] as? NSNumber)?.intValue ?? 0
                    totalFolders += (d["folders"] as? NSNumber)?.intValue ?? 0
                } else {
                    let err = (res?["error"] as? String) ?? (res?["message"] as? String) ?? TroveL10n.t("lifecycle.s2.pack.err.unpack_failed_short", fallback: "解包失败")
                    errors.append("\(URL(fileURLWithPath: p).lastPathComponent): \(err)")
                }
            }

            guard let appState, appState.libHandle === lib else { return }
            if totalImported > 0 || totalFolders > 0 {
                appState.reloadLibrary()
            }
            if errors.isEmpty {
                appState.showToast(
                    TroveL10n.f(
                        "lifecycle.s2.pack.toast.merged_done",
                        fallback: "已解包合并：新增 %lld 项素材、%lld 个文件夹（跳过重复 %lld 项）",
                        totalImported,
                        totalFolders,
                        totalSkipped
                    ),
                    severity: .success
                )
            } else {
                appState.showToast(
                    TroveL10n.f(
                        "lifecycle.s2.pack.toast.merge_partial_fail",
                        fallback: "素材包解包部分失败（成功 %lld 项）：%@",
                        totalImported,
                        errors.first ?? ""
                    ),
                    severity: .warning
                )
            }
        }
    }

    private static func unpackPacksIntoNewLibrary(_ packURLs: [URL], appState: AppState) {
        guard let first = packURLs.first else { return }
        let baseName = first.deletingPathExtension().lastPathComponent
        let panel = NSSavePanel()
        panel.title = TroveL10n.t("lifecycle.s2.pack.panel.title", fallback: "选择新 .trovelib 资源库保存位置")
        panel.prompt = TroveL10n.t("lifecycle.s2.pack.panel.prompt", fallback: "解包并打开")
        panel.nameFieldStringValue = "\(baseName).trovelib"
        panel.directoryURL = first.deletingLastPathComponent()
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let rawURL = panel.url else { return }
        let dstURL: URL = rawURL.pathExtension.lowercased() == "trovelib"
            ? rawURL
            : rawURL.appendingPathExtension("trovelib")
        let dstPath = dstURL.standardizedFileURL.path
        let libName = dstURL.deletingPathExtension().lastPathComponent
        let paths = packURLs.map(\.path)
        let activeLib = appState.libHandle

        appState.showToast(TroveL10n.f("lifecycle.s2.pack.toast.unpacking_new", fallback: "正在解包为独立资源库「%@」…", libName))
        Task { @MainActor [weak appState] in
            let outcome: (imported: Int, skipped: Int, folders: Int, error: String?) = await Task.detached(priority: .userInitiated) {
                var totalImported = 0
                var totalSkipped = 0
                var totalFolders = 0

                if let activeLib {
                    for (idx, p) in paths.enumerated() {
                        let res = activeLib.importAssetPack(path: p, merge: idx > 0, dstPath: dstPath, dryRun: false)
                        if (res?["status"] as? String) == "success",
                           let d = res?["data"] as? [String: Any]
                        {
                            totalImported += (d["imported"] as? NSNumber)?.intValue ?? 0
                            totalSkipped += (d["skipped"] as? NSNumber)?.intValue ?? 0
                            totalFolders += (d["folders"] as? NSNumber)?.intValue ?? 0
                        } else {
                            let err = (res?["error"] as? String) ?? (res?["message"] as? String) ?? TroveL10n.t("lifecycle.s2.pack.err.unpack_failed", fallback: "解包素材包失败")
                            return (totalImported, totalSkipped, totalFolders, err)
                        }
                    }
                    return (totalImported, totalSkipped, totalFolders, nil)
                }

                // No active library open yet: bootstrap destination .trovelib, open temporary handle, and unpack into it.
                if !FileManager.default.fileExists(atPath: dstPath) {
                    let created = TroveLibraryHandle.createManagedLibrary(path: dstPath, name: libName)
                    if (created?["status"] as? String) != "success" {
                        let err = (created?["error"] as? String) ?? (created?["message"] as? String) ?? TroveL10n.t("lifecycle.s2.pack.err.create_dest_failed", fallback: "无法创建目标资源库")
                        return (0, 0, 0, err)
                    }
                }
                guard let tempLib = TroveLibraryHandle(path: dstPath, cacheDir: nil) else {
                    return (0, 0, 0, TroveL10n.t("lifecycle.s2.pack.err.open_dest_failed", fallback: "无法打开新建目标资源库"))
                }
                for p in paths {
                    let res = tempLib.importAssetPack(path: p, merge: true, dstPath: nil, dryRun: false)
                    if (res?["status"] as? String) == "success",
                       let d = res?["data"] as? [String: Any]
                    {
                        totalImported += (d["imported"] as? NSNumber)?.intValue ?? 0
                        totalSkipped += (d["skipped"] as? NSNumber)?.intValue ?? 0
                        totalFolders += (d["folders"] as? NSNumber)?.intValue ?? 0
                    } else {
                        let err = (res?["error"] as? String) ?? (res?["message"] as? String) ?? TroveL10n.t("lifecycle.s2.pack.err.unpack_failed", fallback: "解包素材包失败")
                        return (totalImported, totalSkipped, totalFolders, err)
                    }
                }
                return (totalImported, totalSkipped, totalFolders, nil)
            }.value

            guard let appState else { return }
            if let err = outcome.error {
                appState.showToast(TroveL10n.f("lifecycle.s2.pack.toast.unpack_failed", fallback: "解包素材包失败：%@", err), severity: .warning)
                return
            }
            appState.openLibrary(path: dstPath)
            appState.showToast(
                TroveL10n.f(
                    "lifecycle.s2.pack.toast.unpacked_new_done",
                    fallback: "已解包 %lld 项素材、%lld 个文件夹至「%@」",
                    outcome.imported,
                    outcome.folders,
                    libName
                ),
                severity: .success
            )
        }
    }
}

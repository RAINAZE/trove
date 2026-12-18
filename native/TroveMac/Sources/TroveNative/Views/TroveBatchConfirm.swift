import AppKit

// MARK: - Shared Confirmation Helper for Menu / Sidebar / QuickJump Empty Trash

@MainActor
enum TroveBatchConfirm {
    static func confirmAndEmptyTrash(appState: AppState) {
        guard !appState.isInPlaceLibrary else {
            appState.showToast(TroveL10n.t("maint.s2.trash.inplace_forbidden_toast", fallback: "原位模式禁止清空废纸篓：请单独将隐藏素材移至系统废纸篓"))
            return
        }
        guard appState.isWritable else {
            _ = appState.guardWritableForLibraryMutation()
            return
        }
        guard appState.deletedCount > 0 else {
            appState.showToast(TroveL10n.t("maint.s2.trash.already_empty_toast", fallback: "废纸篓已经是空的"))
            return
        }
        // macos-ui-lint:disable-next-line UI-SURFACE-006 -- non-blocking NSAlert.beginSheetModal(for:) for AppKit/MenuBar callers
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = TroveL10n.t("maint.s2.trash.empty_alert.title", fallback: "确认永久清空废纸篓？")
        alert.informativeText = TroveL10n.f(
            "maint.s2.trash.confirm_dialog.message",
            fallback: "将清空废纸篓中的 %@ 项素材（原文件会移至库外安全隔离区）。",
            TroveFormat.count(appState.deletedCount)
        )
        let destructiveBtn = alert.addButton(withTitle: TroveL10n.t("maint.s2.trash.confirm_dialog.confirm", fallback: "清空废纸篓"))
        let cancelBtn = alert.addButton(withTitle: TroveL10n.t("maint.s2.common.cancel", fallback: "取消"))
        destructiveBtn.keyEquivalent = ""
        destructiveBtn.hasDestructiveAction = true
        cancelBtn.keyEquivalent = "\u{1b}"
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn {
                appState.libraryOps.startEmptyTrash(appState: appState)
            }
        }
        if let hostWindow = NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? WorkspaceWindowManager.shared.existingMainLibraryWindow(includeMiniaturized: false)
        {
            alert.beginSheetModal(for: hostWindow, completionHandler: finish)
        } else {
            // Fallback to Library Maintenance sheet if no window is currently attached.
            appState.openBatchSheet(.maintenance)
        }
    }
}

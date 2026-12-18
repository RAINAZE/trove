import AppKit
import SwiftUI

extension LightboxOverlayView {
    // MARK: - Native Right-Click / Control-Click Context Menu

    @MainActor
    private func revealCurrentItemInFinder() {
        guard !appState.privacyVault.isPrivacyShieldActive,
              let lib = appState.libHandle
        else { return }
        if appState.isItemHiddenInLockedVault(itemIdx: itemIdx) {
            appState.showLockedVaultBlockedToast()
            return
        }
        if let orig = lib.originalPath(itemIdx: itemIdx), ApplePhotosURI.isApplePhotosPath(orig) {
            ApplePhotosBridge.shared.openApplePhotosApp()
            appState.showToast(
                TroveL10n.t("apple_photos.reveal.opened_photos", fallback: "已打开系统「照片」App（原位只读模式不直接暴露图库内部目录）")
            )
            return
        }
        if !lib.revealItem(itemIdx: itemIdx) {
            appState.showToast(TroveL10n.t("toast.no_local_file_for_action", fallback: "当前素材没有对应的本地文件"))
        }
    }

    @MainActor
    private func restoreCurrentItemFromTrash() {
        guard appState.guardWritableForLibraryMutation() else { return }
        appState.setSelection([itemIdx], primary: itemIdx)
        let restoringIdx = itemIdx
        let fallbackNextIdx: UInt32? = {
            guard let qh = appState.queryHandle, let pos = qh.pos(for: restoringIdx) else { return nil }
            if pos + 1 < qh.total { return qh.itemIdx(at: pos + 1) }
            if pos > 0 { return qh.itemIdx(at: pos - 1) }
            return nil
        }()
        appState.restoreSelectedFromTrash()
        if stagePresentation.isCurrentLightboxItem(restoringIdx) {
            advanceLightboxAfterRemoval(fallbackNextIdx: fallbackNextIdx, allowFirstFallback: true)
        }
    }

    @MainActor
    private func moveCurrentItemToTrashFromContextMenu(forceSystemTrashPrompt: Bool = false) {
        guard appState.pendingInPlaceDeleteItems.isEmpty,
              appState.scope != .trash,
              appState.guardWritableForLibraryMutation()
        else { return }
        // Explicitly narrow selection to ONLY the Lightbox item (never delete a stale multi-item wall selection)
        // and bypass keyboard-only text-input responder guards when triggered via native right-click menu.
        appState.setSelection([itemIdx], primary: itemIdx)
        let deletingIdx = itemIdx
        let fallbackNextIdx: UInt32? = {
            guard let qh = appState.queryHandle, let pos = qh.pos(for: deletingIdx) else { return nil }
            if pos + 1 < qh.total { return qh.itemIdx(at: pos + 1) }
            if pos > 0 { return qh.itemIdx(at: pos - 1) }
            return nil
        }()
        let onConfirmed: @MainActor () -> Void = {
            guard stagePresentation.isCurrentLightboxItem(deletingIdx) else { return }
            advanceLightboxAfterRemoval(fallbackNextIdx: fallbackNextIdx, allowFirstFallback: true)
        }
        if forceSystemTrashPrompt {
            appState.promptMoveSelectedToSystemTrash(onConfirmed: onConfirmed)
        } else {
            appState.moveSelectedToTrash(onConfirmed: onConfirmed)
        }
    }

    @MainActor
    func buildLightboxContextMenu(for event: NSEvent, in view: NSView) -> NSMenu? {
        guard !appState.privacyVault.isPrivacyShieldActive else { return nil }
        guard let lib = appState.libHandle else { return nil }

        let targetIdx = itemIdx
        let itemId = brief?.id ?? lib.itemId(itemIdx: targetIdx) ?? ""
        let writable = appState.isWritable
        let readOnlyTip = appState.readOnlyReasonMessage

        let menu = NSMenu()
        menu.autoenablesItems = false

        // 1. View & Stage Controls (Zoom / Rotate / Backdrop / Clean Mode / Inspector)
        if supportsZoomAndRotate {
            let is1to1 = (mediaKind == .staticImage) ? metalStageController.isOneToOneMode : isOneToOneMode
            let liveZoom = (mediaKind == .staticImage) ? metalStageController.zoomScale : zoomScale
            let isFit = !is1to1 && abs(liveZoom - 1.0) <= 0.02
            let clickAnchor: CGPoint? = {
                if mediaKind == .staticImage, let stageView = metalStageController.stageView, view === stageView {
                    return stageView.convert(event.locationInWindow, from: nil)
                }
                return nil
            }()

            menu.addItem(LightboxActionMenuItem(
                title: TroveL10n.t("lightbox.ctx.fit_window", fallback: "适应窗口"),
                keyEquivalent: "0",
                modifierMask: .command,
                state: isFit ? .on : .off
            ) {
                setFitMode()
            })

            menu.addItem(LightboxActionMenuItem(
                title: TroveL10n.t("lightbox.zoom.one_to_one", fallback: "1:1 原像素"),
                keyEquivalent: "1",
                modifierMask: .command,
                state: is1to1 ? .on : .off
            ) {
                setOneToOneMode(anchorInViewport: clickAnchor)
            })

            menu.addItem(LightboxActionMenuItem(
                title: TroveL10n.t("lightbox.action.rotate", fallback: "顺时针旋转 90 度")
            ) {
                rotateClockwiseAndPersist()
            })

            let bgMenu = NSMenu()
            bgMenu.autoenablesItems = false
            for style in LightboxStageBackground.allCases {
                bgMenu.addItem(LightboxActionMenuItem(
                    title: style.label,
                    state: appState.lightboxStageBackground == style ? .on : .off
                ) {
                    appState.lightboxStageBackground = style
                })
            }
            bgMenu.addItem(.separator())
            bgMenu.addItem(LightboxActionMenuItem(
                title: TroveL10n.t("lightbox.stage.checkerboard", fallback: "透明背景棋盘格"),
                state: showCheckerboard ? .on : .off
            ) {
                showCheckerboard.toggle()
            })
            let bgParent = NSMenuItem(
                title: TroveL10n.t("lightbox.ctx.stage_backdrop", fallback: "舞台背景"),
                action: nil,
                keyEquivalent: ""
            )
            bgParent.submenu = bgMenu
            menu.addItem(bgParent)

            menu.addItem(.separator())
        }

        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("lightbox.ctx.clean_mode", fallback: "纯净全屏"),
            state: isCleanMode ? .on : .off
        ) {
            troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, TroveMotion.subtleState) {
                isCleanMode.toggle()
            }
        })

        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("lightbox.ctx.inspector", fallback: "检查器"),
            keyEquivalent: "i",
            modifierMask: .command,
            state: appState.showInspector ? .on : .off
        ) {
            troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.22)) {
                appState.showInspector.toggle()
            }
        })

        if appState.review.lightboxIDs != nil || !appState.neighborItemIndices(around: targetIdx).isEmpty {
            menu.addItem(.separator())
            menu.addItem(LightboxActionMenuItem(
                title: TroveL10n.t("canvas.ctx.compare", fallback: "双图对比")
            ) {
                stopHighlightReelIfActive()
                stagePresentation.switchFromLightbox(to: .compare, itemIdx: targetIdx)
            })
            menu.addItem(LightboxActionMenuItem(
                title: TroveL10n.t("canvas.ctx.survey", fallback: "集中审视")
            ) {
                stopHighlightReelIfActive()
                stagePresentation.switchFromLightbox(to: .survey, itemIdx: targetIdx)
            })
        }

        // 2. Asset Flow & System Actions (Parity with Main Wall)
        menu.addItem(.separator())

        let isInShelf = !itemId.isEmpty && appState.shelfItemIds.contains(itemId)
        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("canvas.ctx.toggle_shelf", fallback: "加入或移出暂存架"),
            state: isInShelf ? .on : .off
        ) {
            appState.toggleShelf(itemIdx: targetIdx)
        })

        if !itemId.isEmpty {
            let boards = appState.extendedMeta.doc.moodboards
            if boards.count > 1 {
                let moodMenu = NSMenu()
                moodMenu.autoenablesItems = false
                for b in boards {
                    let title = b.id == appState.activeMoodboardId
                        ? TroveL10n.f("canvas.ctx.moodboard_current", fallback: "%@（当前）", b.name)
                        : b.name
                    moodMenu.addItem(LightboxActionMenuItem(title: title) {
                        _ = appState.addItemIdsToMoodboard([itemId], boardId: b.id)
                    })
                }
                let moodParent = NSMenuItem(
                    title: TroveL10n.t("canvas.ctx.add_to_moodboard", fallback: "加入情绪板"),
                    action: nil,
                    keyEquivalent: ""
                )
                moodParent.submenu = moodMenu
                menu.addItem(moodParent)
            } else {
                let targetBoardId = appState.activeMoodboardId ?? boards.first?.id
                menu.addItem(LightboxActionMenuItem(
                    title: TroveL10n.t("canvas.ctx.add_to_moodboard", fallback: "加入情绪板")
                ) {
                    _ = appState.addItemIdsToMoodboard([itemId], boardId: targetBoardId)
                })
            }
        }

        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("canvas.ctx.quick_look", fallback: "快速查看")
        ) {
            openSystemQuickLook()
        })

        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("canvas.ctx.open_external", fallback: "用默认应用打开")
        ) {
            appState.openItemsInDefaultApp([targetIdx])
        })

        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("canvas.ctx.reveal_finder", fallback: "在 Finder 中显示")
        ) {
            revealCurrentItemInFinder()
        })

        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("canvas.ctx.copy_assets", fallback: "复制素材"),
            keyEquivalent: "c",
            modifierMask: .command
        ) {
            _ = ClipboardService.copySelection(from: appState, itemIndices: [targetIdx])
        })

        let hasLocalOrThumbPath = (lib.originalPath(itemIdx: targetIdx) ?? lib.thumbPath(itemIdx: targetIdx)) != nil
        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("canvas.ctx.copy_paths", fallback: "复制文件路径"),
            keyEquivalent: "c",
            modifierMask: [.command, .option],
            isEnabled: !itemId.isEmpty && hasLocalOrThumbPath
        ) {
            appState.copyFilePaths(forItemIds: [itemId])
        })

        // 3. Similarity & Format Painter
        menu.addItem(.separator())

        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("canvas.ctx.find_color_similar", fallback: "查找相近色调")
        ) {
            if case .inline = presentationMode {
                closeLightboxAndStopReel()
            }
            appState.findColorSimilar(itemIdx: targetIdx)
        })

        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("canvas.ctx.find_visual_similar", fallback: "查找相似画面")
        ) {
            if case .inline = presentationMode {
                closeLightboxAndStopReel()
            }
            appState.findVisualSimilar(itemIdx: targetIdx)
        })

        let isPainterSource = appState.painterSourceItemIdx == targetIdx
        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("canvas.ctx.set_painter_source", fallback: "设为格式刷源"),
            state: isPainterSource ? .on : .off,
            isEnabled: writable || isPainterSource,
            toolTip: (writable || isPainterSource) ? nil : readOnlyTip
        ) {
            appState.togglePainterSource(itemIdx: targetIdx)
        })

        // 3b. 2D Optical Instruments, Soft-Proof & Pin Reference (I1 / I11)
        if is2DStaticStage {
            let optMenu = NSMenu()
            optMenu.autoenablesItems = false
            let scopeCtrl = metalStageController.scopeController
            optMenu.addItem(LightboxActionMenuItem(
                title: "\(TroveL10n.t("scope.mode.waveform", fallback: "Waveform")) (⌥W)",
                state: scopeCtrl.mode == .lumaWaveform ? .on : .off
            ) {
                scopeCtrl.mode = (scopeCtrl.mode == .lumaWaveform) ? .off : .lumaWaveform
            })
            optMenu.addItem(LightboxActionMenuItem(
                title: "\(TroveL10n.t("scope.mode.parade", fallback: "RGB Parade")) (⌥P)",
                state: scopeCtrl.mode == .rgbParade ? .on : .off
            ) {
                scopeCtrl.mode = (scopeCtrl.mode == .rgbParade) ? .off : .rgbParade
            })
            optMenu.addItem(LightboxActionMenuItem(
                title: "\(TroveL10n.t("scope.mode.vectorscope", fallback: "Vectorscope")) (⌥D)",
                state: scopeCtrl.mode == .vectorscope ? .on : .off
            ) {
                scopeCtrl.mode = (scopeCtrl.mode == .vectorscope) ? .off : .vectorscope
            })
            optMenu.addItem(LightboxActionMenuItem(
                title: "\(TroveL10n.t("scope.mode.cie", fallback: "CIE Chromaticity")) (⌥D)",
                state: scopeCtrl.mode == .cieChromaticity ? .on : .off
            ) {
                scopeCtrl.mode = (scopeCtrl.mode == .cieChromaticity) ? .off : .cieChromaticity
            })
            optMenu.addItem(LightboxActionMenuItem(
                title: "\(TroveL10n.t("scope.elzone.title", fallback: "EL Zone ±6 EV")) (⌥E)",
                state: metalStageController.elZoneEnabled ? .on : .off
            ) {
                metalStageController.toggleELZone()
            })
            optMenu.addItem(.separator())
            optMenu.addItem(LightboxActionMenuItem(
                title: TroveL10n.t("lightbox.inspect.softproof_menu", fallback: "ColorSync 软打样 (⇧S)"),
                state: metalStageController.softProofEnabled ? .on : .off
            ) {
                metalStageController.toggleSoftProof()
            })
            optMenu.addItem(LightboxActionMenuItem(
                title: TroveL10n.t("lightbox.inspect.probe_menu", fallback: "实时光学取色探针 (⇧O)"),
                state: metalStageController.showOpticalProbe ? .on : .off
            ) {
                metalStageController.toggleOpticalProbe()
            })
            optMenu.addItem(.separator())
            optMenu.addItem(LightboxActionMenuItem(
                title: pinnedReferenceIdx != nil
                    ? TroveL10n.t("lightbox.pin_ref.unpin_menu", fallback: "取消固定对比参考 (⇧R)")
                    : TroveL10n.t("lightbox.pin_ref.pin_menu", fallback: "固定为卷帘对比参考 (⇧R)"),
                state: pinnedReferenceIdx != nil ? .on : .off
            ) {
                togglePinReference()
            })

            let optParent = NSMenuItem(
                title: TroveL10n.t("lightbox.inspect.instruments_submenu", fallback: "光学示波器与软打样"),
                action: nil,
                keyEquivalent: ""
            )
            optParent.submenu = optMenu
            menu.addItem(optParent)
        }

        // 4. Triage, Rating, Organization, Rename, Export & iCloud
        menu.addItem(.separator())

        if !itemId.isEmpty {
            let currentTriage = appState.displayTriage(for: itemId)
            let triMenu = NSMenu()
            triMenu.autoenablesItems = false
            triMenu.addItem(LightboxActionMenuItem(
                title: TroveL10n.t("canvas.ctx.triage_pick", fallback: "精选"),
                state: currentTriage == .pick ? .on : .off
            ) {
                if appState.setTriage(.pick, forItemIds: [itemId]) && autoAdvance == .flag && stagePresentation.canStepLightbox(1, from: targetIdx) {
                    stagePresentation.stepLightbox(1, from: targetIdx)
                }
            })
            triMenu.addItem(LightboxActionMenuItem(
                title: TroveL10n.t("canvas.ctx.triage_reject", fallback: "淘汰"),
                state: currentTriage == .reject ? .on : .off
            ) {
                if appState.setTriage(.reject, forItemIds: [itemId]) && autoAdvance == .flag && stagePresentation.canStepLightbox(1, from: targetIdx) {
                    stagePresentation.stepLightbox(1, from: targetIdx)
                }
            })
            triMenu.addItem(LightboxActionMenuItem(
                title: TroveL10n.t("canvas.ctx.triage_clear", fallback: "清除标记"),
                state: currentTriage == .none ? .on : .off
            ) {
                appState.setTriage(.none, forItemIds: [itemId])
            })
            let triParent = NSMenuItem(
                title: TroveL10n.t("canvas.ctx.triage_menu", fallback: "审片标记"),
                action: nil,
                keyEquivalent: ""
            )
            triParent.submenu = triMenu
            menu.addItem(triParent)
        }

        let currentStar = brief?.star ?? 0
        let rateMenu = NSMenu()
        rateMenu.autoenablesItems = false
        for star in 0...5 {
            let label = star == 0
                ? TroveL10n.t("canvas.ctx.clear_rating", fallback: "清除评分")
                : String(repeating: "★", count: star)
            rateMenu.addItem(LightboxActionMenuItem(
                title: label,
                state: currentStar == star ? .on : .off,
                isEnabled: writable,
                toolTip: writable ? nil : readOnlyTip
            ) {
                let accepted: Bool
                if !itemId.isEmpty {
                    accepted = appState.updateItems(ids: [itemId], spec: ["star": star])
                } else {
                    appState.setSelection([targetIdx], primary: targetIdx)
                    accepted = appState.updateSelectedItems(spec: ["star": star])
                }
                if accepted && autoAdvance == .rating && star > 0 && stagePresentation.canStepLightbox(1, from: targetIdx) {
                    stagePresentation.stepLightbox(1, from: targetIdx)
                }
            })
        }
        let rateParent = NSMenuItem(
            title: TroveL10n.t("canvas.ctx.rating_menu", fallback: "评分"),
            action: nil,
            keyEquivalent: ""
        )
        rateParent.submenu = rateMenu
        rateParent.isEnabled = writable
        if !writable { rateParent.toolTip = readOnlyTip }
        menu.addItem(rateParent)

        if !itemId.isEmpty {
            let writableFolders = appState.writableFolders
            let writableTree = appState.writableFolderTree
            if !writableFolders.isEmpty {
                let folderMenu = buildLightboxFolderSubmenu(
                    tree: writableTree,
                    flatFolders: writableFolders,
                    itemId: itemId,
                    isEnabled: writable,
                    readOnlyTip: readOnlyTip,
                    excludePhysicalFS: appState.isInPlaceLibrary
                )
                let folderTitle = appState.isInPlaceLibrary
                    ? TroveL10n.t("canvas.ctx.add_to_virtual_collection", fallback: "归档到虚拟合集")
                    : TroveL10n.t("canvas.ctx.add_to_folder", fallback: "添加到文件夹")
                let folderParent = NSMenuItem(title: folderTitle, action: nil, keyEquivalent: "")
                folderParent.submenu = folderMenu
                folderParent.isEnabled = writable
                if !writable { folderParent.toolTip = readOnlyTip }
                menu.addItem(folderParent)
            }
        }

        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("lightbox.tag.title", fallback: "添加标签"),
            isEnabled: writable,
            toolTip: writable ? nil : readOnlyTip
        ) {
            if isCleanMode {
                isCleanMode = false
                DispatchQueue.main.async {
                    showQuickTagPopover = true
                }
            } else {
                showQuickTagPopover = true
            }
        })

        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("canvas.ctx.rename", fallback: "重命名…"),
            isEnabled: writable,
            toolTip: writable ? nil : readOnlyTip
        ) {
            appState.setSelection([targetIdx], primary: targetIdx)
            appState.promptRenamePrimaryItem()
        })

        let exportEnabled = !appState.isInPlaceOfflineReadOnly
        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("canvas.ctx.export_single", fallback: "导出素材…"),
            keyEquivalent: "e",
            modifierMask: [.command, .shift],
            isEnabled: exportEnabled,
            toolTip: exportEnabled ? nil : TroveL10n.t("canvas.ctx.export_offline_tip", fallback: "原位目录当前离线，无法导出")
        ) {
            if !itemId.isEmpty {
                appState.openExportSheet(itemIds: [itemId])
            } else {
                appState.setSelection([targetIdx], primary: targetIdx)
                appState.openExportSheet()
            }
        })

        if !itemId.isEmpty, appState.supportsCloudHydration || !appState.cloudConflictVersions.isEmpty || appState.hasSyncConflict {
            let beforeCount = menu.items.count
            ICloudContextMenuBuilder.appendCloudSubmenuIfRelevant(
                to: menu,
                appState: appState,
                itemIds: [itemId],
                target: contextMenuBridge,
                downloadAction: #selector(LightboxContextMenuBridge.handleCloudDownload),
                evictAction: #selector(LightboxContextMenuBridge.handleCloudEvict),
                resolveConflictAction: #selector(LightboxContextMenuBridge.handleCloudResolveConflict)
            )
            if menu.items.count > beforeCount,
               let cloudSub = menu.items.last?.submenu,
               appState.cloudResidency(forItemId: itemId).isDownloading
            {
                let cancelItem = LightboxActionMenuItem(
                    title: TroveL10n.t("canvas.ctx.cancel_download", fallback: "取消下载")
                ) {
                    appState.cancelHydration(ids: [itemId])
                }
                cloudSub.insertItem(cancelItem, at: min(1, cloudSub.items.count))
            }
        }

        // 5. Trash / Restore & Close
        menu.addItem(.separator())

        if appState.scope == .trash {
            menu.addItem(LightboxActionMenuItem(
                title: appState.restoreFromTrashActionTitle,
                isEnabled: writable,
                toolTip: writable ? nil : readOnlyTip
            ) {
                restoreCurrentItemFromTrash()
            })
        } else {
            menu.addItem(LightboxActionMenuItem(
                title: appState.moveToTrashActionTitle,
                isEnabled: writable,
                toolTip: writable ? nil : readOnlyTip
            ) {
                moveCurrentItemToTrashFromContextMenu()
            })

            if appState.canMoveInPlaceToSystemTrash && appState.skipInPlaceHideConfirm {
                menu.addItem(LightboxActionMenuItem(
                    title: appState.moveToSystemTrashActionTitle,
                    isEnabled: writable,
                    toolTip: writable ? nil : readOnlyTip
                ) {
                    moveCurrentItemToTrashFromContextMenu(forceSystemTrashPrompt: true)
                })
            }
        }

        menu.addItem(.separator())
        menu.addItem(LightboxActionMenuItem(
            title: TroveL10n.t("lightbox.action.close", fallback: "关闭大图")
        ) {
            closeLightboxAndStopReel()
        })

        return menu
    }

    @MainActor
    private func buildLightboxFolderSubmenu(
        tree: [FolderTreeNode],
        flatFolders: [FlatFolderItem],
        itemId: String,
        isEnabled: Bool,
        readOnlyTip: String,
        excludePhysicalFS: Bool
    ) -> NSMenu {
        let rootMenu = NSMenu()
        rootMenu.autoenablesItems = false
        let filteredTree = excludePhysicalFS ? tree.filter { !$0.isPhysicalFS } : tree
        if !filteredTree.isEmpty {
            populateLightboxFolderMenu(
                rootMenu,
                nodes: filteredTree,
                itemId: itemId,
                isEnabled: isEnabled,
                readOnlyTip: readOnlyTip,
                excludePhysicalFS: excludePhysicalFS
            )
        } else {
            let filteredFlat = excludePhysicalFS ? flatFolders.filter { !$0.isPhysicalFS } : flatFolders
            for f in filteredFlat {
                let indent = String(repeating: "  ", count: min(f.depth, 4))
                let fid = f.id
                rootMenu.addItem(LightboxActionMenuItem(
                    title: "\(indent)\(f.name)",
                    isEnabled: isEnabled,
                    toolTip: isEnabled ? nil : readOnlyTip
                ) {
                    appState.addItems(ids: [itemId], toFolder: fid)
                })
            }
        }
        return rootMenu
    }

    @MainActor
    private func populateLightboxFolderMenu(
        _ menu: NSMenu,
        nodes: [FolderTreeNode],
        itemId: String,
        isEnabled: Bool,
        readOnlyTip: String,
        excludePhysicalFS: Bool
    ) {
        for node in nodes {
            if excludePhysicalFS && node.isPhysicalFS { continue }
            let validChildren = excludePhysicalFS ? node.children.filter { !$0.isPhysicalFS } : node.children
            let nodeId = node.id
            if validChildren.isEmpty {
                menu.addItem(LightboxActionMenuItem(
                    title: node.name,
                    isEnabled: isEnabled,
                    toolTip: isEnabled ? nil : readOnlyTip
                ) {
                    appState.addItems(ids: [itemId], toFolder: nodeId)
                })
            } else {
                let sub = NSMenu()
                sub.autoenablesItems = false
                sub.addItem(LightboxActionMenuItem(
                    title: TroveL10n.f("canvas.ctx.put_into_folder", fallback: "放入「%@」", node.name),
                    isEnabled: isEnabled,
                    toolTip: isEnabled ? nil : readOnlyTip
                ) {
                    appState.addItems(ids: [itemId], toFolder: nodeId)
                })
                sub.addItem(.separator())
                populateLightboxFolderMenu(
                    sub,
                    nodes: validChildren,
                    itemId: itemId,
                    isEnabled: isEnabled,
                    readOnlyTip: readOnlyTip,
                    excludePhysicalFS: excludePhysicalFS
                )
                let parentItem = NSMenuItem(title: node.name, action: nil, keyEquivalent: "")
                parentItem.submenu = sub
                parentItem.isEnabled = isEnabled
                if !isEnabled { parentItem.toolTip = readOnlyTip }
                menu.addItem(parentItem)
            }
        }
    }
}

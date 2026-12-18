import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
private func isInsideWindowTitlebar(_ view: NSView) -> Bool {
    var cur: NSView? = view
    while let node = cur {
        let name = String(describing: type(of: node))
        if name.contains("Titlebar") || name.contains("Toolbar") {
            return true
        }
        cur = node.superview
    }
    return false
}

@MainActor
private func matchesViewModeToolbarControl(_ view: NSView) -> Bool {
    if let seg = view as? NSSegmentedControl,
       (seg.segmentCount == 3 || seg.segmentCount == 4),
       isInsideWindowTitlebar(seg)
    {
        return true
    }
    if view.identifier?.rawValue == "trove.toolbar.viewMode"
        || view.accessibilityIdentifier() == "trove.toolbar.viewMode"
    {
        return true
    }
    if let ctrl = view as? NSControl {
        if ctrl.cell?.accessibilityIdentifier() == "trove.toolbar.viewMode" {
            return true
        }
        let labels: [String?] = [
            ctrl.accessibilityLabel(),
            ctrl.accessibilityTitle(),
            ctrl.cell?.accessibilityLabel(),
            ctrl.cell?.accessibilityTitle(),
            (ctrl as? NSButton)?.title,
            (ctrl as? NSPopUpButton)?.title,
        ]
        for lbl in labels where lbl == "画布布局模式" || lbl == "视图模式" || lbl == "Canvas Layout Mode" || lbl == "View Mode" {
            return true
        }
        if ctrl.toolTip?.hasPrefix("视图模式：") == true
            || ctrl.accessibilityHelp()?.hasPrefix("视图模式：") == true
            || ctrl.toolTip?.hasPrefix("画布形态：") == true
            || ctrl.accessibilityHelp()?.hasPrefix("画布形态：") == true
            || ctrl.toolTip?.hasPrefix("Canvas Form:") == true
            || ctrl.accessibilityHelp()?.hasPrefix("Canvas Form:") == true
        {
            return true
        }
        if let pop = ctrl as? NSPopUpButton,
           pop.itemTitles.contains(where: { $0.hasPrefix("瀑布流") })
        {
            return true
        }
        if let menu = ctrl.menu,
           menu.items.contains(where: { $0.title.hasPrefix("瀑布流") })
        {
            return true
        }
    }
    return false
}

@MainActor
private func matchesViewModeToolbarFallbackView(_ view: NSView) -> Bool {
    if view.toolTip?.hasPrefix("视图模式：") == true
        || view.accessibilityHelp()?.hasPrefix("视图模式：") == true
        || view.toolTip?.hasPrefix("画布形态：") == true
        || view.accessibilityHelp()?.hasPrefix("画布形态：") == true
        || view.toolTip?.hasPrefix("Canvas Form:") == true
        || view.accessibilityHelp()?.hasPrefix("Canvas Form:") == true
        || view.accessibilityTitle() == "画布布局模式"
        || view.accessibilityTitle() == "视图模式"
        || view.accessibilityLabel() == "画布布局模式"
        || view.accessibilityLabel() == "视图模式"
    {
        return true
    }
    if let menu = view.menu,
       menu.items.contains(where: { $0.title.hasPrefix("瀑布流") })
    {
        return true
    }
    return false
}

@MainActor
private func findToolbarSegmentedControl(in view: NSView) -> NSView? {
    func search(_ node: NSView, predicate: (NSView) -> Bool) -> NSView? {
        if predicate(node) {
            return node
        }
        for sub in node.subviews {
            if let found = search(sub, predicate: predicate) {
                return found
            }
        }
        return nil
    }
    if let toolbar = view.window?.toolbar {
        var allItems: [NSToolbarItem] = []
        for item in toolbar.items {
            allItems.append(item)
            if let group = item as? NSToolbarItemGroup {
                allItems.append(contentsOf: group.subitems)
            }
        }
        for item in allItems {
            if let itemView = item.view, itemView.window != nil {
                if let seg = search(itemView, predicate: { v in
                    (v as? NSSegmentedControl).map { $0.segmentCount == 3 || $0.segmentCount == 4 } ?? false
                }) {
                    return seg
                }
            }
        }
        for item in allItems {
            let isMatch = item.label == "视图模式"
                || item.label == "画布布局模式"
                || item.toolTip?.hasPrefix("视图模式：") == true
                || item.toolTip?.hasPrefix("画布形态：") == true
                || item.toolTip?.hasPrefix("Canvas Form:") == true
                || (item as? NSMenuToolbarItem)?.menu.items.contains(where: { $0.title.hasPrefix("瀑布流") }) == true
            if isMatch, let itemView = item.view, itemView.window != nil {
                return itemView
            }
        }
    }
    if let exact = search(view, predicate: matchesViewModeToolbarControl) {
        return exact
    }
    return search(view, predicate: matchesViewModeToolbarFallbackView)
}

#if TROVE_SDK_26
@available(macOS 26.0, *)
private func findGlassEffectViews(in view: NSView) -> [NSGlassEffectView] {
    var out: [NSGlassEffectView] = []
    if let g = view as? NSGlassEffectView {
        out.append(g)
    }
    for sub in view.subviews {
        out.append(contentsOf: findGlassEffectViews(in: sub))
    }
    return out
}
#endif

@MainActor
private func captureWindowPNG(
    window: NSWindow,
    wall: MetalWallHostView,
    showFilterBar: Bool,
    to path: String
) -> Bool {
    // Capture the actual layer order, including the native workspace bar and inspector.
    if captureWindowViaWindowServer(window: window, to: path) { return true }
    guard let rootView = window.contentView?.superview ?? window.contentView else { return false }
    let rootBounds = rootView.bounds
    guard rootBounds.width >= 2, rootBounds.height >= 2 else { return false }

    guard let rep = rootView.bitmapImageRepForCachingDisplay(in: rootBounds) else { return false }
    rootView.cacheDisplay(in: rootBounds, to: rep)

    let scale = max(1, Int((window.backingScaleFactor).rounded()))
    let pxW = Int(rootBounds.width) * scale
    let pxH = Int(rootBounds.height) * scale

    guard let outRep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pxW,
        pixelsHigh: pxH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return false }
    outRep.size = rootBounds.size

    guard let ctx = NSGraphicsContext(bitmapImageRep: outRep) else { return false }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    defer { NSGraphicsContext.restoreGraphicsState() }

    rep.draw(in: rootBounds)

    if wall.window != nil, let wallCG = wall.snapshotCanvasCGImage() {
        let wallRect = wall.convert(wall.bounds, to: rootView)
        let cg = ctx.cgContext
        cg.saveGState()
        cg.clip(to: wallRect)
        cg.draw(wallCG, in: wallRect)
        cg.restoreGState()

        let topCut = max(52, wall.topContentInset + wall.displayedTopExtra)
        let topStrip = CGRect(
            x: wallRect.minX,
            y: wallRect.maxY - topCut,
            width: wallRect.width,
            height: max(0.0, rootBounds.maxY - (wallRect.maxY - topCut))
        )
        if topStrip.height > 1 {
            rep.draw(in: topStrip, from: topStrip, operation: .sourceOver, fraction: 1.0, respectFlipped: false, hints: nil)
        }
        let botW = min(210.0, wallRect.width)
        let botH: CGFloat = 46.0
        let botRect = CGRect(
            x: max(wallRect.minX, wallRect.maxX - botW - 10.0),
            y: wallRect.minY + 8.0,
            width: botW,
            height: botH
        )
        cg.saveGState()
        let cr = botH * 0.5
        cg.addPath(CGPath(roundedRect: botRect, cornerWidth: cr, cornerHeight: cr, transform: nil))
        cg.clip()
        rep.draw(in: botRect, from: botRect, operation: .sourceOver, fraction: 1.0, respectFlipped: false, hints: nil)
        cg.restoreGState()

        var drewNativeGlassOverlay = false
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            drewNativeGlassOverlay = true
            for g in findGlassEffectViews(in: rootView) {
                guard !g.isHiddenOrHasHiddenAncestor, g.alphaValue > 0.05 else { continue }
                let gRect = g.convert(g.bounds, to: rootView)
                guard gRect.width > 12.0, gRect.height > 12.0, gRect.intersects(wallRect) else { continue }
                let drawRect = gRect.insetBy(dx: -1.5, dy: -1.5).intersection(rootBounds)
                guard drawRect.width > 1.0, drawRect.height > 1.0 else { continue }
                let gCr = g.cornerRadius > 0 ? g.cornerRadius + 1.5 : drawRect.height * 0.5
                let cr = min(drawRect.height * 0.5, gCr)
                cg.saveGState()
                cg.addPath(CGPath(roundedRect: drawRect, cornerWidth: cr, cornerHeight: cr, transform: nil))
                cg.clip()
                rep.draw(in: drawRect, from: drawRect, operation: .sourceOver, fraction: 1.0, respectFlipped: false, hints: nil)
                cg.restoreGState()
            }
        }
        #endif
        if !drewNativeGlassOverlay && showFilterBar {
            let filterStrip = CGRect(
                x: wallRect.minX,
                y: wallRect.maxY - topCut - 46.0,
                width: wallRect.width,
                height: 46.0
            ).intersection(wallRect)
            if filterStrip.height > 1 {
                rep.draw(in: filterStrip, from: filterStrip, operation: .sourceOver, fraction: 1.0, respectFlipped: false, hints: nil)
            }
        }
    }

    guard let pngData = outRep.representation(using: .png, properties: [:]) else { return false }
    do {
        try pngData.write(to: URL(fileURLWithPath: path))
        return true
    } catch {
        return false
    }
}

@MainActor
private func renderInspectorPNG(appState: AppState, to path: String) -> Bool {
    let root = ScrollView {
        InspectorView(appState: appState, inspector: appState.inspector)
    }
    .frame(width: 300, height: 820, alignment: .topLeading)
    .background(Color(nsColor: .windowBackgroundColor))

    let hosting = NSHostingView(rootView: root)
    hosting.appearance = NSAppearance(named: .aqua)
    let rect = NSRect(x: 0, y: 0, width: 300, height: 820)
    hosting.frame = rect
    let offWin = NSWindow(
        contentRect: NSRect(x: -20000, y: -20000, width: 300, height: 820),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    offWin.appearance = NSAppearance(named: .aqua)
    offWin.contentView = hosting
    offWin.displayIfNeeded()
    hosting.layoutSubtreeIfNeeded()
    defer { offWin.orderOut(nil) }
    guard let rep = hosting.bitmapImageRepForCachingDisplay(in: rect) else { return false }
    hosting.cacheDisplay(in: rect, to: rep)
    guard let data = rep.representation(using: .png, properties: [:]) else { return false }
    do {
        try data.write(to: URL(fileURLWithPath: path))
        return true
    } catch {
        return false
    }
}

@MainActor
private func renderSettingsTabPNG(
    appState: AppState,
    tab: SettingsTab,
    to path: String,
    width: CGFloat = 820,
    height: CGFloat = 620,
    dark: Bool = false
) -> Bool {
    let savedTab = appState.selectedSettingsTab
    appState.selectedSettingsTab = tab
    defer { appState.selectedSettingsTab = savedTab }

    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let root = TroveSettingsView(appState: appState)
        .environment(\.colorScheme, dark ? .dark : .light)
        .frame(width: width, height: height, alignment: .topLeading)
        .background(TroveGlassTokens.canvasBackground)

    let hosting = NSHostingView(rootView: root)
    hosting.appearance = appearance
    let rect = NSRect(x: 0, y: 0, width: width, height: height)
    hosting.frame = rect
    let offWin = NSWindow(
        contentRect: NSRect(x: -20000, y: -20000, width: width, height: height),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    offWin.appearance = appearance
    offWin.contentView = hosting
    offWin.displayIfNeeded()
    hosting.layoutSubtreeIfNeeded()
    defer {
        offWin.contentView = nil
        offWin.orderOut(nil)
    }
    guard let rep = hosting.bitmapImageRepForCachingDisplay(in: rect) else { return false }
    hosting.cacheDisplay(in: rect, to: rep)
    guard let data = rep.representation(using: .png, properties: [:]) else { return false }
    do {
        try data.write(to: URL(fileURLWithPath: path))
        return true
    } catch {
        return false
    }
}

@MainActor
private func renderSettingsSyncTabPNG(appState: AppState, to path: String) -> Bool {
    renderSettingsTabPNG(appState: appState, tab: .sync, to: path, width: 680, height: 520, dark: false)
}

@MainActor
private func findVisibleLibraryManagerWindow(excluding mainWin: NSWindow? = nil) -> NSWindow? {
    let targetId = WorkspaceWindowManager.libraryManagerWindowID.lowercased()
    let expectedTitle = TroveL10n.t("libmgr.title", fallback: "资源库管理")
    return NSApp.windows.first { w in
        if let mainWin, w === mainWin { return false }
        guard w.isVisible else { return false }
        let wid = w.identifier?.rawValue.lowercased() ?? ""
        if wid == targetId || wid.contains(targetId) {
            return true
        }
        return !WorkspaceWindowManager.shared.isMainLibraryWindow(w)
            && w.styleMask.contains(.titled)
            && w.title == expectedTitle
    }
}

@MainActor
private func captureWindowViaWindowServer(window: NSWindow, to path: String) -> Bool {
    let winNum = window.windowNumber
    guard winNum > 0 else { return false }
    let fm = FileManager.default
    try? fm.removeItem(atPath: path)
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    proc.arguments = ["-x", "-o", "-l", "\(winNum)", path]
    proc.standardOutput = Pipe()
    proc.standardError = Pipe()
    do {
        try proc.run()
        proc.waitUntilExit()
    } catch {
        return false
    }
    guard proc.terminationStatus == 0,
          let attrs = try? fm.attributesOfItem(atPath: path),
          let bytes = attrs[.size] as? Int,
          bytes > 4096
    else {
        return false
    }
    return true
}

@MainActor
func captureRoundedMacOS27WindowPNG(window: NSWindow, to path: String, cornerRadius: CGFloat = 26.0) -> Bool {
    guard let rootView = window.contentView?.superview ?? window.contentView else { return false }
    let rootBounds = rootView.bounds
    guard rootBounds.width >= 2, rootBounds.height >= 2 else { return false }
    rootView.layoutSubtreeIfNeeded()
    window.displayIfNeeded()

    // Prefer WindowServer single-window capture so macOS 27 Liquid Glass sidebars,
    // NSScrollPocket soft edges, unified toolbar capsules, and .safeAreaBar render authentically.
    if captureWindowViaWindowServer(window: window, to: path) {
        return true
    }

    guard let rep = rootView.bitmapImageRepForCachingDisplay(in: rootBounds) else { return false }
    rootView.cacheDisplay(in: rootBounds, to: rep)

    let scale = max(1, Int((window.backingScaleFactor).rounded()))
    let pxW = max(2, Int(rootBounds.width.rounded()) * scale)
    let pxH = max(2, Int(rootBounds.height.rounded()) * scale)

    guard let outRep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pxW,
        pixelsHigh: pxH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return false }
    outRep.size = rootBounds.size

    guard let ctx = NSGraphicsContext(bitmapImageRep: outRep) else { return false }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    defer { NSGraphicsContext.restoreGraphicsState() }

    let cg = ctx.cgContext
    let isDark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    var backingColor = (isDark
        ? NSColor(srgbRed: 16.0 / 255.0, green: 16.0 / 255.0, blue: 16.0 / 255.0, alpha: 1.0)
        : NSColor(srgbRed: 243.0 / 255.0, green: 243.0 / 255.0, blue: 243.0 / 255.0, alpha: 1.0)
    ).cgColor
    window.effectiveAppearance.performAsCurrentDrawingAppearance {
        backingColor = TroveGlassTokens.canvasNSColor.cgColor
    }

    let cr = min(cornerRadius, min(rootBounds.width, rootBounds.height) * 0.5)
    let clipPath = CGPath(roundedRect: rootBounds, cornerWidth: cr, cornerHeight: cr, transform: nil)
    cg.saveGState()
    cg.addPath(clipPath)
    cg.clip()
    cg.setFillColor(backingColor)
    cg.fill(rootBounds)
    rep.draw(in: rootBounds)
    cg.restoreGState()

    let rimRect = rootBounds.insetBy(dx: 0.25, dy: 0.25)
    let rimPath = CGPath(roundedRect: rimRect, cornerWidth: max(0, cr - 0.25), cornerHeight: max(0, cr - 0.25), transform: nil)
    cg.saveGState()
    cg.addPath(rimPath)
    cg.setLineWidth(0.5)
    cg.setStrokeColor(
        (isDark
            ? NSColor.white.withAlphaComponent(0.14)
            : NSColor.black.withAlphaComponent(0.10)
        ).cgColor
    )
    cg.strokePath()
    cg.restoreGState()

    guard let pngData = outRep.representation(using: .png, properties: [:]) else { return false }
    do {
        try pngData.write(to: URL(fileURLWithPath: path))
        return true
    } catch {
        return false
    }
}

@MainActor
private func renderLibraryManagerPNG(
    appState: AppState,
    initialProbeResults: [String: LibraryProbeResult] = [:],
    to path: String,
    width: CGFloat = 820,
    height: CGFloat = 580,
    dark: Bool = false
) async -> Bool {
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let root = LibraryManagerView(
        appState: appState,
        enableAsyncProbing: false,
        initialProbeResults: initialProbeResults
    )
    .environment(\.colorScheme, dark ? .dark : .light)

    let hostingController = NSHostingController(rootView: root)
    let win = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: width, height: height),
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
        backing: .buffered,
        defer: false
    )
    win.title = TroveL10n.t("libmgr.title", fallback: "资源库管理")
    win.identifier = NSUserInterfaceItemIdentifier("verify-library-manager-preview")
    win.toolbarStyle = .unified
    win.titlebarSeparatorStyle = .none
    win.backgroundColor = TroveGlassTokens.canvasNSColor
    win.appearance = appearance
    win.isReleasedWhenClosed = false
    win.contentViewController = hostingController
    win.setFrame(NSRect(x: 0, y: 0, width: width, height: height), display: true)
    win.center()

    NSApp.activate(ignoringOtherApps: true)
    win.makeKeyAndOrderFront(nil)

    // Let SwiftUI bridge NavigationSplitView -> NSSplitViewController floating Liquid Glass sidebar,
    // .toolbar / .searchable -> unified NSToolbar capsules, and .safeAreaBar -> .glassProminent.
    try? await Task.sleep(nanoseconds: 240_000_000)
    win.contentView?.superview?.layoutSubtreeIfNeeded()
    win.displayIfNeeded()
    try? await Task.sleep(nanoseconds: 100_000_000)
    win.contentView?.superview?.layoutSubtreeIfNeeded()
    win.displayIfNeeded()

    let captured = captureRoundedMacOS27WindowPNG(window: win, to: path)

    win.orderOut(nil)
    win.contentViewController = nil
    win.close()
    WorkspaceWindowManager.shared.registerLibraryManagerWindow(nil)
    try? await Task.sleep(nanoseconds: 60_000_000)
    return captured
}

private struct LibraryManagerVerifyFixture {
    let activePath: String
    let entries: [RecentLibraryEntry]
    let probes: [String: LibraryProbeResult]
    let discoveredICloud: [URL]
}

private func makeLibraryManagerVerifyFixture(now: Double = Date().timeIntervalSince1970) -> LibraryManagerVerifyFixture {
    let home = NSHomeDirectory()
    let icloudRoot = "\(home)/Library/Mobile Documents/com~apple~CloudDocs/Trove"
    let photosPath = TrovePaths.stateRoot()
        .appendingPathComponent("apple-photos/system-photos-library", isDirectory: true)
        .path

    func makeProbe(
        path: String,
        kind: LibraryKind,
        name: String,
        exists: Bool = true,
        writable: Bool = true,
        hasSyncConflict: Bool = false,
        isCatalogDataless: Bool = false,
        cloudProvider: String? = nil,
        isCloudSyncedPath: Bool = false,
        sourceProvider: String? = nil,
        itemCount: Int,
        folderCount: Int
    ) -> LibraryProbeResult {
        LibraryProbeResult(
            path: path,
            exists: exists,
            kind: kind,
            rawLibraryKind: kind.rawValue,
            libraryId: "trv_mock_\(abs(path.hashValue) % 100_000)",
            name: name,
            formatVersion: 2,
            syncSafeMode: isCloudSyncedPath,
            hasSyncConflict: hasSyncConflict,
            conflictFiles: hasSyncConflict ? ["catalog (conflicted copy 2026-12-04).sqlite"] : [],
            catalogPath: exists ? "\(path)/catalog.sqlite" : nil,
            itemCount: itemCount,
            folderCount: folderCount,
            tagCount: 24,
            cloudProvider: cloudProvider,
            isCatalogDataless: isCatalogDataless,
            storeSuspended: false,
            dataVersion: 12,
            lastWriterDevice: nil,
            lastWriterHost: nil,
            lastWriterTsMs: nil,
            writable: writable,
            isCloudSyncedPath: isCloudSyncedPath,
            xmpMode: kind == .inPlaceFolder ? "readonly" : nil,
            sourceProvider: sourceProvider
        )
    }

    var entries: [RecentLibraryEntry] = []
    var probes: [String: LibraryProbeResult] = [:]

    func add(
        path: String,
        name: String,
        kind: LibraryKind,
        items: Int,
        folders: Int,
        ageSec: Double,
        pinned: Bool = false,
        exists: Bool = true,
        writable: Bool = true,
        conflict: Bool = false,
        dataless: Bool = false,
        cloudProvider: String? = nil,
        isCloudSynced: Bool = false,
        sourceProvider: String? = nil
    ) {
        entries.append(
            RecentLibraryEntry(
                path: path,
                name: name,
                itemCount: items,
                lastOpened: now - ageSec,
                kind: kind,
                isPinned: pinned ? true : nil,
                sourceProvider: sourceProvider,
                libraryId: "trv_mock_\(entries.count + 1)",
                cloudProvider: cloudProvider
            )
        )
        probes[path] = makeProbe(
            path: path,
            kind: kind,
            name: name,
            exists: exists,
            writable: writable,
            hasSyncConflict: conflict,
            isCatalogDataless: dataless,
            cloudProvider: cloudProvider,
            isCloudSyncedPath: isCloudSynced,
            sourceProvider: sourceProvider,
            itemCount: items,
            folderCount: folders
        )
    }

    // Pinned (3): Active .trovelib (iCloud), In-Place folder, Apple Photos
    let activePath = "\(icloudRoot)/Studio Design Vault.trovelib"
    add(
        path: activePath,
        name: "Studio Design Vault",
        kind: .troveManaged,
        items: 18_420,
        folders: 42,
        ageSec: 120,
        pinned: true,
        cloudProvider: "iCloud Drive",
        isCloudSynced: true
    )
    add(
        path: "\(home)/Pictures/Client Shoots 2026",
        name: "Client Shoots 2026",
        kind: .inPlaceFolder,
        items: 6_340,
        folders: 19,
        ageSec: 7_200,
        pinned: true
    )
    add(
        path: photosPath,
        name: "Apple Photos",
        kind: .inPlaceFolder,
        items: 41_280,
        folders: 64,
        ageSec: 18_000,
        pinned: true,
        cloudProvider: "iCloud Photos",
        sourceProvider: ApplePhotosURI.sourceProviderKey
    )

    // Top visible unpinned rows covering Sync Conflict, Cloud Only, Read-Only Eagle, Offline drive
    add(
        path: "\(icloudRoot)/Brand Guidelines Cloud.trovelib",
        name: "Brand Guidelines Cloud",
        kind: .troveManaged,
        items: 3_190,
        folders: 14,
        ageSec: 32_400,
        writable: false,
        conflict: true,
        cloudProvider: "iCloud Drive",
        isCloudSynced: true
    )
    add(
        path: "\(icloudRoot)/Keynote 2026 Archive.trovelib",
        name: "Keynote 2026 Archive",
        kind: .troveManaged,
        items: 2_480,
        folders: 11,
        ageSec: 64_800,
        dataless: true,
        cloudProvider: "iCloud Drive",
        isCloudSynced: true
    )
    add(
        path: "\(home)/Design/Legacy Reference Pack.library",
        name: "Legacy Reference Pack",
        kind: .eagleLegacy,
        items: 14_750,
        folders: 86,
        ageSec: 172_800,
        writable: false
    )
    add(
        path: "/Volumes/StudioRAID-4TB/Trove/2025 Commercial RAW.trovelib",
        name: "2025 Commercial RAW",
        kind: .troveManaged,
        items: 29_110,
        folders: 52,
        ageSec: 432_000,
        exists: false
    )

    // Additional 15 libraries (total = 22) to exercise 20+ scale, scrolling, truncation, and filter counts
    add(
        path: "\(home)/Documents/Trove/Product Packaging System.trovelib",
        name: "Product Packaging System & Print Proofs",
        kind: .troveManaged,
        items: 8_920,
        folders: 31,
        ageSec: 518_400
    )
    add(
        path: "\(home)/Projects/UI Motion Studies",
        name: "UI Motion Studies",
        kind: .inPlaceFolder,
        items: 1_840,
        folders: 9,
        ageSec: 604_800
    )
    add(
        path: "\(home)/Design/Typography Specimens.library",
        name: "Typography Specimens",
        kind: .eagleLegacy,
        items: 9_610,
        folders: 47,
        ageSec: 864_000
    )
    add(
        path: "\(icloudRoot)/Editorial Photography.trovelib",
        name: "Editorial Photography",
        kind: .troveManaged,
        items: 12_305,
        folders: 28,
        ageSec: 1_036_800,
        cloudProvider: "iCloud Drive",
        isCloudSynced: true
    )
    add(
        path: "\(home)/Assets/3D Materials & Shaders",
        name: "3D Materials & Shaders",
        kind: .inPlaceFolder,
        items: 4_512,
        folders: 22,
        ageSec: 1_209_600,
        writable: false
    )
    add(
        path: "\(home)/Documents/Trove/Iconography Master.trovelib",
        name: "Iconography Master",
        kind: .troveManaged,
        items: 21_400,
        folders: 63,
        ageSec: 1_468_800
    )
    add(
        path: "\(home)/Design/Packaging Inspiration.library",
        name: "Packaging Inspiration",
        kind: .eagleLegacy,
        items: 5_290,
        folders: 33,
        ageSec: 1_728_000
    )
    add(
        path: "/Volumes/ColdArchive/Trove/2024 Film Stills.trovelib",
        name: "2024 Film Stills",
        kind: .troveManaged,
        items: 62_840,
        folders: 115,
        ageSec: 2_160_000,
        exists: false
    )
    add(
        path: "\(home)/Pictures/Architecture Trips",
        name: "Architecture Trips",
        kind: .inPlaceFolder,
        items: 7_730,
        folders: 25,
        ageSec: 2_592_000
    )
    add(
        path: "\(home)/Documents/Trove/Sound Effects & Stems.trovelib",
        name: "Sound Effects & Stems",
        kind: .troveManaged,
        items: 3_960,
        folders: 18,
        ageSec: 3_024_000
    )
    add(
        path: "\(home)/Design/Web Landing Archive.library",
        name: "Web Landing Archive",
        kind: .eagleLegacy,
        items: 11_120,
        folders: 41,
        ageSec: 3_456_000
    )
    add(
        path: "\(home)/Documents/Trove/Color Palettes & LUTs.trovelib",
        name: "Color Palettes & LUTs",
        kind: .troveManaged,
        items: 1_620,
        folders: 12,
        ageSec: 4_320_000
    )
    add(
        path: "\(home)/Projects/Industrial Prototypes",
        name: "Industrial Prototypes",
        kind: .inPlaceFolder,
        items: 2_890,
        folders: 16,
        ageSec: 5_184_000
    )
    add(
        path: "\(home)/Documents/Trove/AI Prompt Reference.trovelib",
        name: "AI Prompt Reference",
        kind: .troveManaged,
        items: 15_430,
        folders: 38,
        ageSec: 6_048_000
    )
    add(
        path: "\(home)/Pictures/Analog Film Scans",
        name: "Analog Film Scans",
        kind: .inPlaceFolder,
        items: 128_450,
        folders: 142,
        ageSec: 7_776_000
    )

    let discoveredICloud = [
        URL(fileURLWithPath: "\(icloudRoot)/Field Captures.trovelib"),
        URL(fileURLWithPath: "\(icloudRoot)/Shared Moodboards.trovelib"),
    ]

    return LibraryManagerVerifyFixture(
        activePath: activePath,
        entries: entries,
        probes: probes,
        discoveredICloud: discoveredICloud
    )
}

@MainActor
private func isEligibleLiveUIMainWindow(_ window: NSWindow) -> Bool {
    guard window.isVisible, !window.isMiniaturized, window.contentView != nil else { return false }
    guard window.frame.width >= 400 && window.frame.height >= 300 else { return false }
    if window is NSPanel { return false }
    let typeName = String(describing: type(of: window))
    if typeName.contains("StatusBar") || typeName.contains("MenuBar") { return false }
    let wid = window.identifier?.rawValue.lowercased() ?? ""
    if wid.contains("settings")
        || wid.contains("detached-stage")
        || wid.contains(WorkspaceWindowManager.libraryManagerWindowID.lowercased())
    {
        return false
    }
    return window.styleMask.contains(.titled) && window.canBecomeMain
}

@MainActor
private func findEligibleLiveUIMainWindow(wall: MetalWallHostView? = nil) -> NSWindow? {
    if let wallWin = wall?.window, isEligibleLiveUIMainWindow(wallWin) {
        return wallWin
    }
    return NSApp.windows.first(where: { isEligibleLiveUIMainWindow($0) })
}

// Capture the composited tab selection, which an offscreen bitmap can't reproduce.
@MainActor
private func captureArrangeTabs(_ st: AppState, outDir: String) async -> [String] {
    st.showViewOptions = true
    defer { st.showViewOptions = false }
    let tabs = ViewArrangeTab.allCases
    func tabControl() -> NSSegmentedControl? {
        for window in NSApp.windows where window.isVisible {
            guard let view = window.contentView else { continue }
            let controls = E2EProbeUtil.findSubviews(ofType: NSSegmentedControl.self, in: view)
            if let control = controls.first(where: {
                $0.segmentCount == tabs.count && $0.label(forSegment: 0) == ViewArrangeTab.display.label
            }) { return control }
        }
        return nil
    }
    _ = await E2EProbeUtil.waitUntil(timeout: 2) { tabControl() != nil }
    var captured = [String]()
    for (i, tab) in tabs.enumerated() {
        guard let control = tabControl() else { break }
        if i > 0 {
            control.selectedSegment = i
            control.sendAction(control.action, to: control.target)
        }
        try? await Task.sleep(nanoseconds: 320_000_000)
        // Allow AppKit to finish resizing the popover before capturing the
        // newly selected tab. The old control can leave the view hierarchy.
        let ready = await E2EProbeUtil.waitUntil(timeout: 1) {
            guard let current = tabControl(), let root = current.window?.contentView else { return false }
            return current.selectedSegment == i && current.label(forSegment: i) == tab.label
                && root.bounds.contains(current.convert(current.bounds, to: root))
        }
        guard ready, let window = tabControl()?.window,
              captureRoundedMacOS27WindowPNG(window: window, to: "\(outDir)/08_\(tab.rawValue).png")
        else { break }
        captured.append(tab.label)
    }
    return captured
}

/// Exercise the real split view after scroll/zoom telemetry has finished.
/// Report the synchronous mode-change cost separately from animation and settling.
@MainActor
private func sampleWorkspaceChanges(_ state: AppState, wall: MetalWallHostView, cycles: Int) async -> (ok: Bool, samples: [[String: Any]]) {
    guard let query = state.queryHandle, query.total > 0, let first = query.itemIdx(at: 0) else { return (false, []) }
    let original = state.workbench.mode
    state.restoreCanvasFocus()
    guard let window = wall.window else { return (false, []) }
    var rows = [[String: Any]]()
    var passed = true
    for cycle in 0..<cycles {
        var selected = first
        if cycle == 0 {
            wall.scrollToTop()
        } else if let layout = wall.activeLayout {
            let limits = wall.scrollYBounds64(forContentHeight64: layout.totalHeight64)
            let fraction = Double(1 + (cycle * 7) % 19) / 20
            wall.setScrollY64(limits.minY + (limits.maxY - limits.minY) * fraction)
            guard let anchor = wall.captureScrollAnchor() else { return (false, rows) }
            selected = anchor.itemIdx
        }
        state.setSelection([selected], primary: selected)
        try? await Task.sleep(nanoseconds: 400_000_000)
        let zoom = state.cardWidth
        let origin = wall.currentScrollY64
        func anchorY() -> Double? {
            guard let rect = wall.activeLayout?.rectV4(for: selected) else { return nil }
            // At the top we preserve the scroll edge. Mid-wall the resize anchor
            // is the selected card's centre, since the card changes height.
            return rect.y - wall.currentScrollY64 + Double(rect.h) * 0.5
        }
        guard let originalY = anchorY() else { return (false, rows) }
        for target in [WorkspaceMode.organize, .review, .deliver, .browse, original] where target != state.workbench.mode {
            let start = CACurrentMediaTime()
            state.workbench.mode = target
            let elapsed = (CACurrentMediaTime() - start) * 1000
            try? await Task.sleep(nanoseconds: 860_000_000)
            let delta = abs(wall.currentScrollY64 - origin)
            let drift = cycle == 0 ? delta : anchorY().map { abs($0 - originalY) }
            let focusStable = window.firstResponder === wall.documentView
            let selectionStable = state.primarySelectedIndex == selected && state.selectedItemIndices == [selected]
            let settled = wall.resizeSession == nil && wall.resizeSprings.isEmpty && !state.workbench.panelChangePending
            let stable = focusStable && state.workbench.mode == target && state.wallView === wall
                && selectionStable && state.cardWidth == zoom && settled && drift != nil
                && (cycle == 0 ? delta <= 0.5 : (drift ?? .infinity) <= 1.0)
            rows.append(["cycle": cycle + 1, "target": target.rawValue, "dispatch_ms": elapsed,
                         "focus_stable": focusStable, "key_window": window.isKeyWindow,
                         "selection_stable": selectionStable, "zoom_stable": state.cardWidth == zoom,
                         "resize_pending": wall.resizeSession != nil, "panel_pending": state.workbench.panelChangePending,
                         "settled": settled, "rendered_y_pt": wall.resizeSession.map { Double($0.liveScrollY) } ?? wall.currentScrollY64,
                         "responder": window.firstResponder.map { String(describing: type(of: $0)) } ?? "none",
                         "start_y_pt": origin, "top_delta_pt": delta, "anchor_drift_pt": drift ?? -1.0,
                         "footprint_mib": verifyCurrentProcessRssMb(), "stable": stable])
            passed = passed && stable
        }
    }
    state.clearSelection()
    return (passed && !rows.isEmpty, rows)
}

@MainActor
func runLiveUITest(outDir: String, appState st: AppState, workspaceCycles: Int = 1) async {
    let fm = FileManager.default
    try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    var hostedFallbackWindow: NSWindow? = nil
    var readyWindow: NSWindow?
    for attempt in 0..<150 {
        if attempt == 15 && findEligibleLiveUIMainWindow(wall: st.wallView) == nil {
            let hc = NSHostingController(rootView: ContentView(appState: st))
            let w = NSWindow(
                contentRect: NSRect(x: 45, y: 78, width: 1380, height: 845),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            w.title = "Trove"
            w.isReleasedWhenClosed = false
            w.toolbarStyle = .unified
            w.contentViewController = hc
            w.setFrame(NSRect(x: 45, y: 78, width: 1380, height: 845), display: true)
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            hostedFallbackWindow = w
        }
        if let win = findEligibleLiveUIMainWindow(wall: st.wallView),
           !st.isLoadingLibrary,
           st.libHandle != nil,
           st.layoutHandle != nil,
           let wall = st.wallView,
           wall.bounds.width > 120
        {
            readyWindow = win
            break
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    _ = hostedFallbackWindow

    guard let win = readyWindow, var wall = st.wallView else {
        let winSummary = NSApp.windows.map {
            "class=\(type(of: $0)) title=\($0.title) vis=\($0.isVisible) min=\($0.isMiniaturized) frame=\($0.frame)"
        }.joined(separator: "; ")
        let wallW = st.wallView?.bounds.width ?? -1
        let msg = "[TroveVerify --live-ui-test] timed out waiting for visible library window (windows=\(NSApp.windows.count) [\(winSummary)], loading=\(st.isLoadingLibrary), lib=\(st.libHandle != nil), layout=\(st.layoutHandle != nil), matched=\(st.matchedTotal), mode=\(st.layoutMode), wallW=\(wallW))\n"
        fputs(msg, stderr)
        exit(9)
    }

    func waitForActiveWall(fallback: MetalWallHostView) async -> MetalWallHostView {
        for _ in 0..<80 {
            if let live = st.wallView,
               live.window != nil,
               live.bounds.width > 120,
               live.activeLayout != nil
            {
                return live
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return st.wallView ?? fallback
    }

    NSApp.activate(ignoringOtherApps: true)
    win.makeKeyAndOrderFront(nil)
    st.showFilterBar = false
    st.workbench.sidebarVisible = true
    st.showInspector = true
    st.showShelf = false
    st.showQuickJump = false
    if st.layoutMode == .list {
        st.setLayoutMode(.masonry)
    }
    try? await Task.sleep(nanoseconds: 500_000_000)

    let settled = await E2EProbeUtil.waitUntil(timeout: 2) {
        !wall.hasActiveCABoundsAnimation && wall.resizeSession == nil && wall.resizeSprings.isEmpty
    }
    let sidebarSpan = wall.convert(wall.bounds, to: nil).minX
    let rootView = win.contentView?.superview ?? win.contentView
    let seg = rootView.flatMap { findToolbarSegmentedControl(in: $0) }
    let segRect0 = seg.map { $0.convert($0.bounds, to: nil) } ?? .zero
    let segIntrinsic0 = seg?.intrinsicContentSize ?? .zero
    let segPresRect0: CGRect = {
        guard let s = seg, let pres = s.layer?.presentation(), let rv = rootView else { return .zero }
        return s.layer?.superlayer?.convert(pres.frame, to: rv.layer) ?? pres.frame
    }()
    let hasSegPres0 = (seg?.layer?.presentation() != nil && rootView != nil)

    var captures: [String: Bool] = [:]
    captures["01_normal"] = captureWindowPNG(window: win, wall: wall, showFilterBar: st.showFilterBar, to: "\(outDir)/01_normal.png")

    enum SamplePhase { case unrelated, inspector }
    @MainActor
    final class ToolbarSegSampler {
        var phase: SamplePhase = .unrelated
        var unrelatedMaxDx: CGFloat = 0
        var unrelatedMaxDy: CGFloat = 0
        var unrelatedMaxDw: CGFloat = 0
        var allOpsMaxDw: CGFloat = 0
        var allOpsMaxDy: CGFloat = 0
        var presUnrelatedMaxDx: CGFloat = 0
        var presAllMaxDw: CGFloat = 0
        var samples: Int = 0
    }
    let sampler = ToolbarSegSampler()

    let timer = Timer.scheduledTimer(withTimeInterval: 0.016, repeats: true) { _ in
        MainActor.assumeIsolated {
            guard let s = seg else { return }
            let r = s.convert(s.bounds, to: nil)
            let dx = abs(r.origin.x - segRect0.origin.x)
            let dy = abs(r.origin.y - segRect0.origin.y)
            let dw = abs(r.size.width - segRect0.size.width)
            sampler.samples += 1
            sampler.allOpsMaxDw = max(sampler.allOpsMaxDw, dw)
            sampler.allOpsMaxDy = max(sampler.allOpsMaxDy, dy)
            if sampler.phase == .unrelated {
                sampler.unrelatedMaxDx = max(sampler.unrelatedMaxDx, dx)
                sampler.unrelatedMaxDy = max(sampler.unrelatedMaxDy, dy)
                sampler.unrelatedMaxDw = max(sampler.unrelatedMaxDw, dw)
            }
            if hasSegPres0, let pres = s.layer?.presentation(), let rv = rootView {
                let pr = s.layer?.superlayer?.convert(pres.frame, to: rv.layer) ?? pres.frame
                let pdx = abs(pr.origin.x - segPresRect0.origin.x)
                let pdw = abs(pr.size.width - segPresRect0.size.width)
                sampler.presAllMaxDw = max(sampler.presAllMaxDw, pdw)
                if sampler.phase == .unrelated {
                    sampler.presUnrelatedMaxDx = max(sampler.presUnrelatedMaxDx, pdx)
                }
            }
        }
    }

    st.selectedItemIndices = [0]
    st.primarySelectedIndex = 0
    try? await Task.sleep(nanoseconds: 80_000_000)
    st.selectedItemIndices = [0, 1, 2, 3]
    try? await Task.sleep(nanoseconds: 80_000_000)
    st.clearSelection()
    try? await Task.sleep(nanoseconds: 80_000_000)

    st.showToast("实机抖动验证提示")
    try? await Task.sleep(nanoseconds: 90_000_000)
    st.toastMessage = nil
    try? await Task.sleep(nanoseconds: 90_000_000)

    st.showShelf = true
    try? await Task.sleep(nanoseconds: 240_000_000)
    st.showShelf = false
    try? await Task.sleep(nanoseconds: 240_000_000)

    // Smart headroom contract (at very top): opening glides row 1 down >= 30pt, closing returns within <= 1.0pt
    wall.scrollToTop()
    try? await Task.sleep(nanoseconds: 120_000_000)
    let wallTopInset0 = wall.topContentInset
    let wallScrollY0 = wall.currentScrollY
    st.showFilterBar = true
    try? await Task.sleep(nanoseconds: 450_000_000)
    let filterTopOpenShiftPt = Double(wallScrollY0 - wall.currentScrollY)
    let filterTopBaseInsetDeltaOpen = abs(Double(wall.topContentInset - wallTopInset0))
    #if TROVE_SDK_26
    var filterGlassCount = 0
    var filterGlassHeight = 0.0
    if #available(macOS 26.0, *), let rv = rootView {
        let wallRect = wall.convert(wall.bounds, to: rv)
        // The workspace occupies the first row. Identify the newly opened filter row
        // inside the actual headroom, independent of control density or titlebar height.
        let bottom = wallRect.maxY - wall.topContentInset - wall.displayedTopExtra
        let top = bottom + CGFloat(filterTopOpenShiftPt)
        let glasses = findGlassEffectViews(in: rv).filter { gv in
            let gr = gv.convert(gv.bounds, to: rv)
            return !gv.isHiddenOrHasHiddenAncestor && gr.width > 40 && gr.height >= 26 && gr.height <= 42
                && gr.minX >= wallRect.minX - 8 && gr.maxX <= wallRect.maxX + 8
                && gr.midY >= bottom && gr.midY <= top
        }
        filterGlassCount = glasses.count
        filterGlassHeight = glasses.map { Double($0.bounds.height) }.max() ?? 0.0
    }
    #else
    let filterGlassCount = 0
    let filterGlassHeight = 0.0
    #endif
    let titlebarSeparatorNone = (win.titlebarSeparatorStyle == .none)
    captures["02_filter_open"] = captureWindowPNG(window: win, wall: wall, showFilterBar: st.showFilterBar, to: "\(outDir)/02_filter_open.png")

    st.filters.minRating = 3
    st.runQueryAndLayout()
    try? await Task.sleep(nanoseconds: 360_000_000)
    captures["02b_filter_active"] = captureWindowPNG(window: win, wall: st.wallView ?? wall, showFilterBar: st.showFilterBar, to: "\(outDir)/02b_filter_active.png")
    st.filters.clear()
    st.runQueryAndLayout()
    try? await Task.sleep(nanoseconds: 140_000_000)
    wall = await waitForActiveWall(fallback: wall)

    st.setScope(.inbox)
    try? await Task.sleep(nanoseconds: 160_000_000)
    st.setScope(.all)
    try? await Task.sleep(nanoseconds: 280_000_000)
    wall = await waitForActiveWall(fallback: wall)

    st.showFilterBar = false
    try? await Task.sleep(nanoseconds: 450_000_000)
    let filterTopCloseDeltaPt = max(
        abs(Double(wall.topContentInset - wallTopInset0)),
        abs(Double(wall.currentScrollY - wallScrollY0))
    )
    captures["04_filter_closed"] = captureWindowPNG(window: win, wall: wall, showFilterBar: st.showFilterBar, to: "\(outDir)/04_filter_closed.png")

    // Smart headroom contract (scrolled down, not at top): toggling filter bar causes <= 0.5pt canvas shift (zero jump)
    wall.simulateLiveFastScrollStep(deltaY: 420.0)
    try? await Task.sleep(nanoseconds: 120_000_000)
    let scrolledTopInset0 = wall.topContentInset
    let scrolledScrollY0 = wall.currentScrollY
    st.showFilterBar = true
    try? await Task.sleep(nanoseconds: 360_000_000)
    let scrolledShiftOpen = max(
        abs(Double(wall.topContentInset - scrolledTopInset0)),
        abs(Double(wall.currentScrollY - scrolledScrollY0))
    )
    st.showFilterBar = false
    try? await Task.sleep(nanoseconds: 360_000_000)
    let scrolledShiftClose = max(
        abs(Double(wall.topContentInset - scrolledTopInset0)),
        abs(Double(wall.currentScrollY - scrolledScrollY0))
    )
    let filterToggleCanvasShiftPt = max(scrolledShiftOpen, scrolledShiftClose)
    wall.scrollToTop()
    try? await Task.sleep(nanoseconds: 100_000_000)

    st.showQuickJump = true
    try? await Task.sleep(nanoseconds: 200_000_000)
    st.showQuickJump = false
    try? await Task.sleep(nanoseconds: 200_000_000)

    sampler.phase = .inspector
    st.showInspector = false
    try? await Task.sleep(nanoseconds: 450_000_000)
    st.showInspector = true
    try? await Task.sleep(nanoseconds: 450_000_000)

    timer.invalidate()

    @MainActor
    final class FrameCollector {
        var zoomDts: [Double] = []
        var scrollDts: [Double] = []
        var resizeDts: [Double] = []
        var intervalsByToggle: [String: [Double]] = [:]
        var handoffs: [[String: Any]] = []
        var commitDelays: [String: Double] = [:]
        var currentToggle = ""
        var collectingZoom = true
        var scrollBlanks = [Double]()
        var collectingScroll = false
        var collectingResize = false
        let traceFrames = CommandLine.arguments.contains("--trace-frames")
        var frameTrace = [[String: Any]]()
        var lastInput = CFTimeInterval.zero

        // Queue delay includes drawing and any other work ahead of this block.
        // Keep this optional so the regular benchmark has no extra callbacks.
        func trace(_ wall: MetalWallHostView, interval: Double, phase: String) {
            let now = CACurrentMediaTime()
            let index = frameTrace.count
            let renderer = wall.renderer
            frameTrace.append([
                "phase": phase, "interval_ms": interval,
                "since_input_ms": (now - lastInput) * 1000,
                "width": wall.bounds.width, "scroll_y": wall.currentScrollY64,
                "in_flight": Int(renderer?.currentFrameNumber ?? 0) - Int(renderer?.completedFrameNumber ?? 0),
                "settling": wall.resizeSession?.settleRequested == true,
                "since_sync_ms": (now - wall.lastSyncLayoutRenderTime) * 1000,
                "previous_l1": wall.lastFrameVisualAudit?.l1HitCards ?? 0
            ])
            DispatchQueue.main.async {
                self.frameTrace[index]["queue_delay_ms"] = (CACurrentMediaTime() - now) * 1000
            }
        }
    }
    let collector = FrameCollector()

    wall.resetLiveTelemetry()
    let previousAudit = wall.renderer?.enableVisualAudit ?? false
    wall.renderer?.enableVisualAudit = true
    defer { wall.renderer?.enableVisualAudit = previousAudit }
    wall.liveFrameTelemetryHook = { [weak wall] dtMs, isZoom, isRes in
        if collector.collectingZoom && isZoom { collector.zoomDts.append(dtMs) }
        if collector.collectingScroll && !isZoom && !isRes {
            if collector.traceFrames, let wall { collector.trace(wall, interval: dtMs, phase: "scroll") }
            collector.scrollDts.append(dtMs)
            if let audit = wall?.lastFrameVisualAudit, audit.totalCards > 0 {
                collector.scrollBlanks.append(audit.blankRatio)
            }
        }
        if collector.collectingResize && isRes {
            collector.resizeDts.append(dtMs)
            let tName = collector.currentToggle
            if collector.traceFrames, let wall { collector.trace(wall, interval: dtMs, phase: tName) }
            collector.intervalsByToggle[tName, default: []].append(dtMs)
            if let wall, let session = wall.resizeSession, session.settleRequested {
                collector.handoffs.append([
                    "toggle": tName, "interval_ms": dtMs,
                    "since_sync_ms": (CACurrentMediaTime() - wall.lastSyncLayoutRenderTime) * 1000,
                    "layout_ms": session.lastLayoutMs, "springs": session.springsActive,
                    "width_delta_pt": wall.effectiveVisibleWidth - session.renderedWidth
                ])
            }
        }
    }

    let winPinPt = wall.convert(NSPoint(x: wall.bounds.midX, y: wall.bounds.midY), to: nil)
    for step in 0...21 {
        let phase: NSEvent.Phase = (step == 0) ? .began : (step == 21 ? .ended : .changed)
        let delta: Float = (step == 21) ? 0.0 : 0.036
        wall.simulateLiveMagnify(delta: delta, windowPoint: winPinPt, phase: phase)
        try? await Task.sleep(nanoseconds: 16_000_000)
    }
    try? await Task.sleep(nanoseconds: 400_000_000)
    let zoomDLPauses = wall.displayLinkPauseCountDuringSession
    collector.collectingZoom = false

    for step in 0...6 {
        let phase: NSEvent.Phase = (step == 0) ? .began : .changed
        wall.simulateLiveMagnify(delta: 0.042, windowPoint: winPinPt, phase: phase)
        try? await Task.sleep(nanoseconds: 16_000_000)
    }
    try? await Task.sleep(nanoseconds: 32_000_000)
    captures["03_zoom_mid"] = captureWindowPNG(window: win, wall: wall, showFilterBar: st.showFilterBar, to: "\(outDir)/03_zoom_mid.png")
    wall.simulateLiveMagnify(delta: 0.0, windowPoint: winPinPt, phase: .ended)
    try? await Task.sleep(nanoseconds: 320_000_000)

    wall.resetZoomToDefault()
    for _ in 0..<45 {
        if wall.zoomSession == nil { break }
        try? await Task.sleep(nanoseconds: 35_000_000)
    }
    wall.scrollToTop()
    try? await Task.sleep(nanoseconds: 120_000_000)

    wall.resetLiveTelemetry()
    collector.collectingScroll = true
    for step in 0..<45 {
        let dy: Float = (step < 32) ? 240.0 : Float(max(20, (45 - step) * 16))
        if collector.traceFrames { collector.lastInput = CACurrentMediaTime() }
        wall.simulateLiveFastScrollStep(deltaY: dy)
        try? await Task.sleep(nanoseconds: 16_000_000)
    }
    try? await Task.sleep(nanoseconds: 200_000_000)
    collector.collectingScroll = false
    let settledScrollAudit = wall.lastFrameVisualAudit

    wall.scrollToTop()
    try? await Task.sleep(nanoseconds: 100_000_000)
    let maxCols = wall.zoomToMaxColsImmediate()
    try? await Task.sleep(nanoseconds: 450_000_000)
    captures["06_macro_max_cols"] = captureWindowPNG(window: win, wall: wall, showFilterBar: st.showFilterBar, to: "\(outDir)/06_macro_max_cols.png")

    wall.resetZoomToDefault()
    for _ in 0..<45 {
        if wall.zoomSession == nil { break }
        try? await Task.sleep(nanoseconds: 35_000_000)
    }
    wall.scrollToTop()
    try? await Task.sleep(nanoseconds: 120_000_000)

    wall.resetLiveTelemetry()
    collector.collectingResize = true
    // A stable split view can finish without another resize frame. Measure the actual
    // model commit independently, including delays after the last synchronous draw.
    let commits = st.$layoutRevision.dropFirst().sink { _ in
        guard wall.resizeSession == nil else { return }
        collector.commitDelays[collector.currentToggle] = (CACurrentMediaTime() - wall.lastSyncLayoutRenderTime) * 1000
    }
    func toggleSidebar() {
        // The active key window can change while sampling. Drive the split view
        // through its workspace binding so telemetry and input target the same wall.
        st.workbench.sidebarVisible = !(st.workbench.sidebarVisible ?? true)
    }
    var layoutsSettled = true
    for (name, toggle) in [
        ("insp_off", st.toggleInspector), ("insp_on", st.toggleInspector),
        ("sidebar_off", toggleSidebar), ("sidebar_on", toggleSidebar)
    ] {
        collector.currentToggle = name
        let previousWidth = st.viewportWidth
        if collector.traceFrames { collector.lastInput = CACurrentMediaTime() }
        toggle()
        try? await Task.sleep(nanoseconds: 860_000_000)
        let settled = collector.commitDelays[name] != nil && abs(st.viewportWidth - previousWidth) > 0.5
            && wall.resizeSession == nil && wall.resizeSprings.isEmpty
            && abs(st.viewportWidth - wall.effectiveVisibleWidth) <= 0.5
        layoutsSettled = layoutsSettled && settled
    }
    commits.cancel()
    collector.collectingResize = false
    let presentsTxAtRest = wall.isPresentsWithTransactionActive
    wall.liveFrameTelemetryHook = nil

    wall.scrollToTop()
    try? await Task.sleep(nanoseconds: 100_000_000)
    st.clearSelection()
    try? await Task.sleep(nanoseconds: 100_000_000)
    captures["inspector_01_overview"] = renderInspectorPNG(appState: st, to: "\(outDir)/inspector_01_overview.png")

    st.handleItemClick(itemIdx: 0, command: false, shift: false)
    try? await Task.sleep(nanoseconds: 320_000_000)
    captures["05_inspector_single"] = captureWindowPNG(window: win, wall: wall, showFilterBar: st.showFilterBar, to: "\(outDir)/05_inspector_single.png")
    captures["inspector_02_single"] = renderInspectorPNG(appState: st, to: "\(outDir)/inspector_02_single.png")

    st.selectedItemIndices = [0, 1, 2, 3]
    st.primarySelectedIndex = 0
    try? await Task.sleep(nanoseconds: 120_000_000)
    captures["inspector_03_batch"] = renderInspectorPNG(appState: st, to: "\(outDir)/inspector_03_batch.png")
    st.clearSelection()

    // iCloud & Sync UI regression guard: verify SettingsTab.sync rendering + cloud state banners settle
    // with zero runaway `objectWillChange` loops on the main thread.
    captures["07_settings_sync"] = renderSettingsSyncTabPNG(appState: st, to: "\(outDir)/07_settings_sync.png")
    // Drain any detached refreshCloudStatus triggered by ICloudSettingsTab.onAppear so it never
    // races against the synthetic lease / hydration state injected below.
    if let pendingCloudTask = st.cloudStatusRefreshTask {
        pendingCloudTask.cancel()
        _ = await pendingCloudTask.value
        st.cloudStatusRefreshTask = nil
    }
    let savedICloudLib = st.isICloudLibrary
    let savedCloudState = st.cloudSyncState
    let savedSoftLease = st.cloudSoftLeasePeer
    let savedHydratingIdx = st.isHydratingLibraryIndex
    let savedWritable = st.summary.storageWritable
    let savedCloudOnly = st.cloudOnlyCount

    let testLease = CloudSoftLeaseInfo(
        deviceId: "liveui_peer",
        hostName: "Studio-Mac-LiveUI",
        appVersion: "0.8.0",
        pid: 4242,
        updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000.0)
    )
    st.isICloudLibrary = true
    st.cloudOnlyCount = 3
    st.cloudSoftLeasePeer = testLease
    st.cloudSyncState = .leaseContended(testLease)
    st.summary.storageWritable = false
    try? await Task.sleep(nanoseconds: 120_000_000)
    let leaseReasonOk = (st.activeReadOnlyReason == .icloudSoftLease(hostName: testLease.hostName))
        && st.readOnlyReasonMessage.contains(testLease.hostName)

    st.cloudSoftLeasePeer = nil
    st.isHydratingLibraryIndex = true
    st.cloudSyncState = .hydratingIndex(0.45)
    try? await Task.sleep(nanoseconds: 100_000_000)
    let hydratingReasonOk = (st.activeReadOnlyReason == .icloudIndexHydrating)
        && !st.readOnlyReasonMessage.isEmpty

    st.isHydratingLibraryIndex = savedHydratingIdx
    st.cloudSoftLeasePeer = savedSoftLease
    st.cloudSyncState = savedCloudState
    st.isICloudLibrary = savedICloudLib
    st.cloudOnlyCount = savedCloudOnly
    st.summary.storageWritable = savedWritable
    try? await Task.sleep(nanoseconds: 220_000_000)

    final class LiveSyncOwcCounter {
        var count: Int = 0
    }
    let syncOwcCounter = LiveSyncOwcCounter()
    let syncStCanc = st.objectWillChange.sink { _ in syncOwcCounter.count += 1 }
    let syncHydCanc = st.cloudHydration.objectWillChange.sink { _ in syncOwcCounter.count += 1 }
    let syncMigCanc = st.cloudMigrator.objectWillChange.sink { _ in syncOwcCounter.count += 1 }
    defer {
        syncStCanc.cancel()
        syncHydCanc.cancel()
        syncMigCanc.cancel()
    }
    syncOwcCounter.count = 0
    try? await Task.sleep(nanoseconds: 300_000_000)
    let icloudUiIdleOwcCount = syncOwcCounter.count
    let icloudUiOk = (captures["07_settings_sync"] == true)
        && leaseReasonOk
        && hydratingReasonOk
        && (icloudUiIdleOwcCount == 0)

    let zSorted = collector.zoomDts.sorted()
    let sSorted = collector.scrollDts.sorted()
    let rSorted = collector.resizeDts.sorted()
    let zoomDropped = collector.zoomDts.filter { $0 > 25.0 }.count
    let scrollDropped = collector.scrollDts.filter { $0 > 25.0 }.count
    let scrollP99 = verifyPercentile(sSorted, 0.99)
    let resizeDropped = collector.resizeDts.filter { $0 > 25.0 }.count
    let resizeP99 = verifyPercentile(rSorted, 0.99)

    let toolbarOk = (seg != nil)
        && segRect0.width >= segIntrinsic0.width - 0.5
        && segRect0.height >= segIntrinsic0.height - 0.5
        && sampler.unrelatedMaxDx <= 0.5
        && sampler.unrelatedMaxDy <= 0.5
        && sampler.unrelatedMaxDw <= 0.5
        && sampler.allOpsMaxDw <= 0.5
        && sampler.presUnrelatedMaxDx <= 0.5
        && sampler.presAllMaxDw <= 0.5
    let chromeOk: Bool = {
        let baseOk = settled && sidebarSpan >= TroveGlassTokens.sidebarMinWidth && filterToggleCanvasShiftPt <= 0.5
            && filterTopBaseInsetDeltaOpen <= 0.5
            && filterTopOpenShiftPt >= 30.0
            && filterTopCloseDeltaPt <= 1.0
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            return baseOk && titlebarSeparatorNone && filterGlassCount >= 2 && (30.0...38.0).contains(filterGlassHeight)
        }
        #endif
        return baseOk
    }()
    let maxFps = win.screen?.maximumFramesPerSecond ?? 60
    let zoomOk = zSorted.count >= 12 && zoomDLPauses == 0
    let scrollOk = sSorted.count >= 20 && scrollP99 <= 25.0
    let visualSamples = !collector.scrollBlanks.isEmpty && (settledScrollAudit?.totalCards ?? 0) > 0
    let macroOk = maxCols >= 32
    let resizeP50 = verifyPercentile(rSorted, 0.50)
    let resizeP99Limit: Double = (maxFps >= 90) ? 25.0 : 36.0
    let resizeOk = layoutsSettled && !presentsTxAtRest && rSorted.count >= 36 && resizeP50 <= 20.0 && resizeP99 <= resizeP99Limit
    let audit = wall.lastFrameVisualAudit
    let scrollDropped16 = collector.scrollDts.filter { $0 > 16.0 }.count
    let zoomDropped16 = collector.zoomDts.filter { $0 > 16.0 }.count
    let zoomP99 = verifyPercentile(zSorted, 0.99)
    let switchingStart = CACurrentMediaTime()
    let continuity = await sampleWorkspaceChanges(st, wall: wall, cycles: workspaceCycles)
    let switchingDuration = CACurrentMediaTime() - switchingStart
    let arrangeTabs = await captureArrangeTabs(st, outDir: outDir)
    st.showQuickJump = true
    try? await Task.sleep(nanoseconds: 350_000_000)
    captures["09_quick_jump"] = captureWindowPNG(window: win, wall: wall, showFilterBar: st.showFilterBar, to: "\(outDir)/09_quick_jump.png")
    st.showQuickJump = false
    let passed = settled && toolbarOk && chromeOk && zoomOk && scrollOk && visualSamples && macroOk && resizeOk && icloudUiOk && continuity.ok
        && arrangeTabs == ViewArrangeTab.allCases.map(\.label) && captures["09_quick_jump"] == true

    var report: [String: Any] = [
        "display_max_fps": maxFps,
        "checks": ["initial_layout": settled, "toolbar": toolbarOk, "chrome": chromeOk,
                   "scroll": scrollOk, "visual_samples": visualSamples, "zoom": zoomOk, "resize": resizeOk, "macro": macroOk,
                   "tabs": arrangeTabs == ViewArrangeTab.allCases.map(\.label), "cloud_ui": icloudUiOk,
                   "workspaces": continuity.ok, "quick_jump": captures["09_quick_jump"] == true],
        "filter_top_base_inset_delta": filterTopBaseInsetDeltaOpen,
        "workspace_elapsed_seconds": switchingDuration,
        "workspace_changes": continuity.samples,
        "workspace_changes_ok": continuity.ok,
        "sidebar_driver": "workspace",
        "sidebar_span_pt": sidebarSpan,
        "arrange_tabs": arrangeTabs,
        "toolbar_seg_found": seg != nil,
        "toolbar_seg_width": (Double(segRect0.width) * 100.0).rounded() / 100.0,
        "toolbar_seg_height": (Double(segRect0.height) * 100.0).rounded() / 100.0,
        "toolbar_seg_intrinsic_width": (Double(segIntrinsic0.width) * 100.0).rounded() / 100.0,
        "toolbar_seg_intrinsic_height": (Double(segIntrinsic0.height) * 100.0).rounded() / 100.0,
        "toolbar_seg_samples": sampler.samples,
        "toolbar_seg_unrelated_max_dx": (Double(sampler.unrelatedMaxDx) * 1000.0).rounded() / 1000.0,
        "toolbar_seg_unrelated_max_dy": (Double(sampler.unrelatedMaxDy) * 1000.0).rounded() / 1000.0,
        "toolbar_seg_unrelated_max_dw": (Double(sampler.unrelatedMaxDw) * 1000.0).rounded() / 1000.0,
        "toolbar_seg_all_max_dw": (Double(sampler.allOpsMaxDw) * 1000.0).rounded() / 1000.0,
        "toolbar_seg_all_max_dy": (Double(sampler.allOpsMaxDy) * 1000.0).rounded() / 1000.0,
        "toolbar_seg_pres_unrelated_max_dx": (Double(sampler.presUnrelatedMaxDx) * 1000.0).rounded() / 1000.0,
        "toolbar_seg_pres_max_dw": (Double(sampler.presAllMaxDw) * 1000.0).rounded() / 1000.0,
        "titlebar_separator_none": titlebarSeparatorNone,
        "filter_toggle_canvas_shift_pt": (filterToggleCanvasShiftPt * 100.0).rounded() / 100.0,
        "filter_top_open_shift_pt": (filterTopOpenShiftPt * 100.0).rounded() / 100.0,
        "filter_top_close_delta_pt": (filterTopCloseDeltaPt * 100.0).rounded() / 100.0,
        "filter_scrolled_start_y": (Double(scrolledScrollY0) * 100.0).rounded() / 100.0,
        "filter_glass_capsule_count": filterGlassCount,
        "filter_glass_height": (filterGlassHeight * 100.0).rounded() / 100.0,
        "max_cols": maxCols,
        "live_zoom_frames": zSorted.count,
        "live_zoom_dt_p50_ms": verifyPercentile(zSorted, 0.50),
        "live_zoom_dt_p95_ms": verifyPercentile(zSorted, 0.95),
        "live_zoom_dt_p99_ms": zoomP99,
        "live_zoom_dt_max_ms": (zSorted.last.map { ($0 * 1000.0).rounded() / 1000.0 }) ?? 0.0,
        "live_zoom_dropped_frames_gt16ms": zoomDropped16,
        "live_zoom_dropped_frames_gt25ms": zoomDropped,
        "live_zoom_dl_pauses": zoomDLPauses,
        "live_scroll_frames": sSorted.count,
        "live_scroll_intervals_ms": collector.scrollDts.map { ($0 * 1000).rounded() / 1000 },
        "live_scroll_blank_samples": collector.scrollBlanks.count,
        "live_scroll_blank_ratio_p95": verifyPercentile(collector.scrollBlanks.sorted(), 0.95),
        "live_scroll_blank_ratio_max": collector.scrollBlanks.max() ?? 0.0,
        "live_scroll_settled_cards": settledScrollAudit?.totalCards ?? 0,
        "live_scroll_settled_blank_ratio": settledScrollAudit?.blankRatio ?? 0.0,
        "live_scroll_settled_detail_p50": verifyPercentile(settledScrollAudit?.steadySharpnessSamples.sorted() ?? [], 0.5),
        "live_scroll_dt_p50_ms": verifyPercentile(sSorted, 0.50),
        "live_scroll_dt_p95_ms": verifyPercentile(sSorted, 0.95),
        "live_scroll_dt_p99_ms": scrollP99,
        "live_scroll_dt_max_ms": (sSorted.last.map { ($0 * 1000.0).rounded() / 1000.0 }) ?? 0.0,
        "live_scroll_dropped_frames_gt16ms": scrollDropped16,
        "live_scroll_dropped_frames_gt25ms": scrollDropped,
        "live_resize_frames": rSorted.count,
        "live_resize_handoffs": collector.handoffs,
        "live_resize_commit_after_sync_ms": collector.commitDelays,
        "live_resize_layouts_settled": layoutsSettled,
        "live_resize_frames_by_toggle": collector.intervalsByToggle.mapValues(\.count),
        "live_resize_intervals_by_toggle_ms": collector.intervalsByToggle.mapValues { times in
            times.map { ($0 * 100.0).rounded() / 100.0 }
        },
        "live_resize_dt_p50_ms": verifyPercentile(rSorted, 0.50),
        "live_resize_dt_p95_ms": verifyPercentile(rSorted, 0.95),
        "live_resize_dt_p99_ms": resizeP99,
        "live_resize_dt_max_ms": (rSorted.last.map { ($0 * 1000.0).rounded() / 1000.0 }) ?? 0.0,
        "live_resize_dropped_frames_gt25ms": resizeDropped,
        "live_resize_slow_dts_ms": collector.resizeDts.filter { $0 > 25.0 }.map { ($0 * 100.0).rounded() / 100.0 },
        "presents_with_tx_at_rest": presentsTxAtRest,
        "audit_blank_ratio": audit?.blankRatio ?? 0.0,
        "audit_fade_back_regressions": audit?.fadeBackRegressions ?? 0,
        "icloud_ui_ok": icloudUiOk,
        "icloud_ui_idle_owc_count": icloudUiIdleOwcCount,
        "captures": captures,
        "passed": passed,
    ]
    if collector.traceFrames { report["frame_trace"] = collector.frameTrace }
    if CommandLine.arguments.contains("--measure-close") {
        // The verify delegate exits when its last window closes. Keep a blank offscreen
        // window alive for the whole measurement so its cost is included in each sample.
        let keeper = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 32, height: 32),
                              styleMask: [.titled], backing: .buffered, defer: false)
        keeper.isReleasedWhenClosed = false
        keeper.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        keeper.orderBack(nil)
        report["before_idle_mib"] = verifyCurrentProcessRssMb()
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        report["after_idle_mib"] = verifyCurrentProcessRssMb()
        report["pipeline_before_close_bytes"] = wall.mediaPipeline?.currentBytes ?? 0
        let originalLibrary = st.libHandle
        report["fallback_window"] = win === hostedFallbackWindow
        report["auto_release_on_close"] = win.isReleasedWhenClosed
        win.close()
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        report["window_closed"] = !win.isVisible
        report["after_close_mib"] = verifyCurrentProcessRssMb()
        // Return first so the sampling stack, its view references and the
        // screenshot closures do not keep the tested window alive themselves.
        Task { @MainActor [weak win, weak wall, weak st, weak originalLibrary, weak renderer = wall.renderer,
                          weak pipeline = wall.mediaPipeline, report] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            var final = report
            final["after_probe_return_mib"] = verifyCurrentProcessRssMb()
            final["library_detached"] = st?.libHandle == nil
            final["pipeline_after_close_bytes"] = pipeline?.currentBytes ?? 0
            final["pipeline_bound_items"] = pipeline?.itemIdByIdx.count ?? 0
            final["released"] = ["window": win == nil, "wall": wall == nil, "state": st == nil,
                                 "renderer": renderer == nil, "pipeline": pipeline == nil, "library": originalLibrary == nil]
            keeper.orderOut(nil)
            finishLiveUIReport(final, passed: passed)
        }
        return
    }
    finishLiveUIReport(report, passed: passed)
}

private func finishLiveUIReport(_ report: [String: Any], passed: Bool) -> Never {
    if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
       let str = String(data: data, encoding: .utf8)
    {
        print(str)
        fflush(stdout)
    }
    exit(passed ? 0 : 8)
}

// MARK: - Day-0 Cold Start Live UI Verification (--live-ui-test --day0)

@MainActor
func runDay0LiveUITest(outDir: String, appState st: AppState, isolatedStateDir: URL?) async {
    let fm = FileManager.default
    try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    defer {
        if let isolatedStateDir {
            try? fm.removeItem(at: isolatedStateDir)
        }
    }

    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    var hostedFallbackWindow: NSWindow? = nil
    var readyWindow: NSWindow? = nil

    for attempt in 0..<120 {
        if attempt == 15 && findEligibleLiveUIMainWindow() == nil {
            let hc = NSHostingController(rootView: ContentView(appState: st))
            let w = NSWindow(
                contentRect: NSRect(x: 60, y: 80, width: 1280, height: 800),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            w.title = "Trove"
            w.toolbarStyle = .unified
            w.contentViewController = hc
            w.setFrame(NSRect(x: 60, y: 80, width: 1280, height: 800), display: true)
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            hostedFallbackWindow = w
        }
        if let win = findEligibleLiveUIMainWindow(),
           !st.isLoadingLibrary
        {
            readyWindow = win
            break
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    _ = hostedFallbackWindow

    guard let win = readyWindow else {
        fputs("[TroveVerify --live-ui-test --day0] timed out waiting for visible Day-0 welcome window\n", stderr)
        exit(9)
    }

    NSApp.activate(ignoringOtherApps: true)
    win.makeKeyAndOrderFront(nil)
    try? await Task.sleep(nanoseconds: 450_000_000)

    let noLibraryLoaded = (st.libHandle == nil) && !st.isLoadingLibrary
    let rootView = win.contentView?.superview ?? win.contentView
    let seg = rootView.flatMap { findToolbarSegmentedControl(in: $0) }
    let segRect0 = seg.map { $0.convert($0.bounds, to: nil) } ?? .zero
    let segIntrinsic0 = seg?.intrinsicContentSize ?? .zero
    let segPresRect0: CGRect = {
        guard let s = seg, let pres = s.layer?.presentation(), let rv = rootView else { return .zero }
        return s.layer?.superlayer?.convert(pres.frame, to: rv.layer) ?? pres.frame
    }()
    let hasSegPres0 = (seg?.layer?.presentation() != nil && rootView != nil)

    var captures: [String: Bool] = [:]
    let welcomePath = "\(outDir)/01_day0_welcome.png"
    captures["01_day0_welcome"] = verifyCapturePlainWindowPNG(window: win, to: welcomePath)

    enum Day0Phase { case unrelated, inspector }
    @MainActor
    final class Day0ToolbarSampler {
        var phase: Day0Phase = .unrelated
        var unrelatedMaxDx: CGFloat = 0
        var unrelatedMaxDy: CGFloat = 0
        var unrelatedMaxDw: CGFloat = 0
        var allOpsMaxDw: CGFloat = 0
        var allOpsMaxDy: CGFloat = 0
        var presUnrelatedMaxDx: CGFloat = 0
        var presAllMaxDw: CGFloat = 0
        var samples: Int = 0
    }
    let sampler = Day0ToolbarSampler()

    let timer = Timer.scheduledTimer(withTimeInterval: 0.016, repeats: true) { _ in
        MainActor.assumeIsolated {
            guard let s = seg else { return }
            let r = s.convert(s.bounds, to: nil)
            let dx = abs(r.origin.x - segRect0.origin.x)
            let dy = abs(r.origin.y - segRect0.origin.y)
            let dw = abs(r.size.width - segRect0.size.width)
            sampler.samples += 1
            sampler.allOpsMaxDw = max(sampler.allOpsMaxDw, dw)
            sampler.allOpsMaxDy = max(sampler.allOpsMaxDy, dy)
            if sampler.phase == .unrelated {
                sampler.unrelatedMaxDx = max(sampler.unrelatedMaxDx, dx)
                sampler.unrelatedMaxDy = max(sampler.unrelatedMaxDy, dy)
                sampler.unrelatedMaxDw = max(sampler.unrelatedMaxDw, dw)
            }
            if hasSegPres0, let pres = s.layer?.presentation(), let rv = rootView {
                let pr = s.layer?.superlayer?.convert(pres.frame, to: rv.layer) ?? pres.frame
                let pdx = abs(pr.origin.x - segPresRect0.origin.x)
                let pdw = abs(pr.size.width - segPresRect0.size.width)
                sampler.presAllMaxDw = max(sampler.presAllMaxDw, pdw)
                if sampler.phase == .unrelated {
                    sampler.presUnrelatedMaxDx = max(sampler.presUnrelatedMaxDx, pdx)
                }
            }
        }
    }

    // Exercise Day-0 UI interactions without opening any library
    st.showToast("Day-0 欢迎页实屏防抖检测")
    try? await Task.sleep(nanoseconds: 140_000_000)
    st.toastMessage = nil
    try? await Task.sleep(nanoseconds: 140_000_000)

    sampler.phase = .inspector
    st.showInspector = false
    try? await Task.sleep(nanoseconds: 380_000_000)
    st.showInspector = true
    try? await Task.sleep(nanoseconds: 380_000_000)

    timer.invalidate()

    // Present & capture LibrarySetupWizardSheet (Create + Migrate)
    st.openSetupWizard(.create)
    var wizardCreateSheetPresented = false
    for _ in 0..<30 {
        if win.attachedSheet != nil {
            wizardCreateSheetPresented = true
            break
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    try? await Task.sleep(nanoseconds: 180_000_000)
    if let sheetWin = win.attachedSheet {
        captures["02_day0_wizard_create"] = verifyCapturePlainWindowPNG(window: sheetWin, to: "\(outDir)/02_day0_wizard_create.png")
    } else {
        captures["02_day0_wizard_create"] = verifyCapturePlainWindowPNG(window: win, to: "\(outDir)/02_day0_wizard_create.png")
    }
    st.showSetupWizard = nil
    for _ in 0..<25 {
        if win.attachedSheet == nil { break }
        try? await Task.sleep(nanoseconds: 40_000_000)
    }

    st.openSetupWizard(.migrate(preselectedSource: nil))
    var wizardMigrateSheetPresented = false
    for _ in 0..<30 {
        if win.attachedSheet != nil {
            wizardMigrateSheetPresented = true
            break
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    try? await Task.sleep(nanoseconds: 180_000_000)
    if let sheetWin = win.attachedSheet {
        captures["03_day0_wizard_migrate"] = verifyCapturePlainWindowPNG(window: sheetWin, to: "\(outDir)/03_day0_wizard_migrate.png")
    } else {
        captures["03_day0_wizard_migrate"] = verifyCapturePlainWindowPNG(window: win, to: "\(outDir)/03_day0_wizard_migrate.png")
    }
    st.showSetupWizard = nil
    for _ in 0..<25 {
        if win.attachedSheet == nil { break }
        try? await Task.sleep(nanoseconds: 40_000_000)
    }

    // Render all Settings panes offscreen (verifies unified macOS 27 sidebar + grouped Forms across Light & Dark,
    // and guarantees switching into MCP / Ingest never hides or overflows the persistent sidebar).
    captures["04_day0_settings_sync"] = renderSettingsSyncTabPNG(appState: st, to: "\(outDir)/04_day0_settings_sync.png")
    captures["05_day0_settings_general"] = renderSettingsTabPNG(appState: st, tab: .general, to: "\(outDir)/05_day0_settings_general.png")
    captures["06_day0_settings_browsing"] = renderSettingsTabPNG(appState: st, tab: .browsing, to: "\(outDir)/06_day0_settings_browsing.png")
    captures["07_day0_settings_intelligence"] = renderSettingsTabPNG(appState: st, tab: .intelligence, to: "\(outDir)/07_day0_settings_intelligence.png")
    captures["08_day0_settings_ingest"] = renderSettingsTabPNG(appState: st, tab: .ingest, to: "\(outDir)/08_day0_settings_ingest.png")
    captures["09_day0_settings_mcp"] = renderSettingsTabPNG(appState: st, tab: .mcp, to: "\(outDir)/09_day0_settings_mcp.png")
    captures["10_day0_settings_mcp_dark"] = renderSettingsTabPNG(appState: st, tab: .mcp, to: "\(outDir)/10_day0_settings_mcp_dark.png", dark: true)
    captures["11_day0_settings_browsing_dark"] = renderSettingsTabPNG(appState: st, tab: .browsing, to: "\(outDir)/11_day0_settings_browsing_dark.png", dark: true)

    // Library Manager Window (macOS 27 single-instance Window) verification:
    // 1) Real titled .unified NSWindow (820x580) captures for Light, Dark (22-library mock fixture), and Empty State.
    // 2) Functional checks: togglePinLibrary, non-destructive removeRecentLibrary,
    //    and real "library-manager" NSWindow lifecycle (openLibraryManager() + dismissLibraryManagerAndRun handoff).
    let savedRecentLibraries = st.recentLibraries
    let savedDiscoveredICloud = st.discoveredICloudLibraries
    let libMgrScratchRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("trove_libmgr_verify_\(ProcessInfo.processInfo.processIdentifier)_\(UUID().uuidString.prefix(8))", isDirectory: true)
    var libraryManagerPinOk = false
    var libraryManagerRemoveNonDestructiveOk = false
    var libraryManagerWindowPresented = false
    var libraryManagerHandoffOk = false
    do {
        let fixture = makeLibraryManagerVerifyFixture()
        let mockState = AppState(isPrimaryWindowSession: false)
        mockState.isLiveUITestMode = true
        mockState.ingestManager.isPrimaryHTTPPortOwner = false
        mockState.ingestManager.shouldAutoStartHTTP = false

        // Attach a real temporary TroveLibraryHandle so the active status anchor, Current Library menu, and Active row render natively.
        try? fm.createDirectory(at: libMgrScratchRoot, withIntermediateDirectories: true)
        let activeCacheDir = libMgrScratchRoot.appendingPathComponent("cache", isDirectory: true)
        try? fm.createDirectory(at: activeCacheDir, withIntermediateDirectories: true)
        let activeDiskLibURL = try? E2EProbeUtil.makeTempManagedLib(under: libMgrScratchRoot, name: "MockActive")
        let activeHandle = activeDiskLibURL.flatMap { TroveLibraryHandle(path: $0.path, cacheDir: activeCacheDir.path) }

        mockState.libHandle = activeHandle
        mockState.libraryPath = fixture.activePath
        mockState.libraryName = "Studio Design Vault"
        mockState.libraryKind = .troveManaged
        mockState.aliveCount = 18_420
        mockState.isICloudLibrary = true
        mockState.summary.storageWritable = true
        mockState.flatFolders = (0..<42).map { idx in
            FlatFolderItem(id: "mock_f_\(idx)", name: "Folder \(idx)", depth: 0, count: 12, own: 12)
        }
        // Let AppState.init's detached iCloud discovery task settle before seeding deterministic mock URLs.
        try? await Task.sleep(nanoseconds: 140_000_000)
        mockState.recentLibraries = fixture.entries
        mockState.discoveredICloudLibraries = fixture.discoveredICloud

        captures["12_day0_library_manager_light"] = await renderLibraryManagerPNG(
            appState: mockState,
            initialProbeResults: fixture.probes,
            to: "\(outDir)/12_day0_library_manager_light.png",
            width: 820,
            height: 580,
            dark: false
        )
        mockState.discoveredICloudLibraries = fixture.discoveredICloud
        captures["13_day0_library_manager_dark"] = await renderLibraryManagerPNG(
            appState: mockState,
            initialProbeResults: fixture.probes,
            to: "\(outDir)/13_day0_library_manager_dark.png",
            width: 820,
            height: 580,
            dark: true
        )

        let emptyState = AppState(isPrimaryWindowSession: false)
        emptyState.isLiveUITestMode = true
        emptyState.ingestManager.isPrimaryHTTPPortOwner = false
        emptyState.ingestManager.shouldAutoStartHTTP = false
        emptyState.libHandle = nil
        emptyState.libraryPath = ""
        emptyState.recentLibraries = []
        emptyState.discoveredICloudLibraries = []
        captures["14_day0_library_manager_empty"] = await renderLibraryManagerPNG(
            appState: emptyState,
            initialProbeResults: [:],
            to: "\(outDir)/14_day0_library_manager_empty.png",
            width: 820,
            height: 580,
            dark: false
        )

        // Functional check 1: togglePinLibrary preserves metadata and toggles cleanly.
        let pinTargetPath = fixture.entries[4].path // Keynote 2026 Archive (unpinned)
        let beforePinCount = mockState.recentLibraries.count
        let beforeCloud = mockState.recentLibraries.first(where: { $0.path == pinTargetPath })?.cloudProvider
        mockState.togglePinLibrary(path: pinTargetPath)
        let pinnedAfterFirst = mockState.recentLibraries.first(where: { $0.path == pinTargetPath })
        mockState.togglePinLibrary(path: pinTargetPath)
        let pinnedAfterSecond = mockState.recentLibraries.first(where: { $0.path == pinTargetPath })
        libraryManagerPinOk = (mockState.recentLibraries.count == beforePinCount)
            && (pinnedAfterFirst?.pinned == true)
            && (pinnedAfterFirst?.cloudProvider == beforeCloud)
            && (pinnedAfterSecond?.pinned == false)

        // Functional check 2: removeRecentLibrary removes ONLY from list and NEVER touches disk files.
        let removeDir = libMgrScratchRoot.appendingPathComponent("KeepMeOnDisk.trovelib", isDirectory: true)
        let sentinelFile = removeDir.appendingPathComponent("manifest.json")
        try? fm.createDirectory(at: removeDir, withIntermediateDirectories: true)
        try? Data("{\"keep\":true}".utf8).write(to: sentinelFile)
        mockState.recentLibraries.append(
            RecentLibraryEntry(
                path: removeDir.path,
                name: "KeepMeOnDisk",
                itemCount: 42,
                lastOpened: Date().timeIntervalSince1970,
                kind: .troveManaged
            )
        )
        let countBeforeRemove = mockState.recentLibraries.count
        mockState.removeRecentLibrary(path: removeDir.path)
        let stillInList = mockState.recentLibraries.contains(where: { AppState.libraryPathsMatch($0.path, removeDir.path) })
        libraryManagerRemoveNonDestructiveOk = (mockState.recentLibraries.count == countBeforeRemove - 1)
            && !stillInList
            && fm.fileExists(atPath: sentinelFile.path)

        mockState.libHandle = nil
        mockState.shutdownSession(synchronousCheckpoint: false)
        emptyState.shutdownSession(synchronousCheckpoint: false)
    }
    try? fm.removeItem(at: libMgrScratchRoot)

    // Restore Day-0 AppState & focus before live "library-manager" NSWindow lifecycle check.
    st.recentLibraries = savedRecentLibraries
    st.discoveredICloudLibraries = savedDiscoveredICloud
    WorkspaceWindowManager.shared.closeLibraryManagerWindow()
    win.makeKeyAndOrderFront(nil)
    try? await Task.sleep(nanoseconds: 80_000_000)

    // Functional check 3: real single-instance "library-manager" NSWindow openLibraryManager()
    // + dismissLibraryManagerAndRun(_:) handoff + clean teardown.
    st.openLibraryManager()
    let targetSessionMatched = (WorkspaceWindowManager.shared.libraryManagerTargetSessionId == st.windowSessionId)
    var liveLibraryManagerWin: NSWindow? = nil
    for _ in 0..<40 {
        if let mgrWin = findVisibleLibraryManagerWindow(excluding: win) {
            liveLibraryManagerWin = mgrWin
            break
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    try? await Task.sleep(nanoseconds: 140_000_000)
    let mgrWinNotMain = liveLibraryManagerWin.map { !WorkspaceWindowManager.shared.isMainLibraryWindow($0) } ?? false
    let mgrWinChromeOk = liveLibraryManagerWin.map {
        $0.toolbarStyle == .unified && $0.titlebarSeparatorStyle == .none
    } ?? false
    libraryManagerWindowPresented = (liveLibraryManagerWin != nil) && mgrWinNotMain && mgrWinChromeOk

    var handoffRan = false
    st.dismissLibraryManagerAndRun {
        handoffRan = true
    }
    for _ in 0..<35 {
        if handoffRan && findVisibleLibraryManagerWindow(excluding: win) == nil { break }
        try? await Task.sleep(nanoseconds: 40_000_000)
    }
    let closedCleanly = (findVisibleLibraryManagerWindow(excluding: win) == nil)
    libraryManagerHandoffOk = targetSessionMatched && handoffRan && closedCleanly
    WorkspaceWindowManager.shared.closeLibraryManagerWindow()
    win.makeKeyAndOrderFront(nil)
    st.recentLibraries = savedRecentLibraries
    st.discoveredICloudLibraries = savedDiscoveredICloud

    // Regression guard: verify MenuBarExtra + WorkspaceWindowManager + SettingsTab.sync settle to zero
    // runaway `objectWillChange` loops at idle and after toggling `keepMenuBarResident` true -> false.
    final class OwcCounter {
        var count: Int = 0
    }
    let owcCounter = OwcCounter()
    let wmCancellable = WorkspaceWindowManager.shared.objectWillChange.sink { _ in
        owcCounter.count += 1
    }
    let stCancellable = st.objectWillChange.sink { _ in
        owcCounter.count += 1
    }
    let hydCancellable = st.cloudHydration.objectWillChange.sink { _ in
        owcCounter.count += 1
    }
    defer {
        wmCancellable.cancel()
        stCancellable.cancel()
        hydCancellable.cancel()
    }

    try? await Task.sleep(nanoseconds: 240_000_000)
    owcCounter.count = 0
    try? await Task.sleep(nanoseconds: 350_000_000)
    let idleOwcCount = owcCounter.count

    // Also verify switching through MCP and Ingest panes settles to zero idle objectWillChange loops
    // and never strands or locks Settings state.
    let savedSettingsTab = st.selectedSettingsTab
    st.selectedSettingsTab = .ingest
    try? await Task.sleep(nanoseconds: 120_000_000)
    st.selectedSettingsTab = .mcp
    try? await Task.sleep(nanoseconds: 120_000_000)
    st.selectedSettingsTab = .sync
    try? await Task.sleep(nanoseconds: 180_000_000)
    owcCounter.count = 0
    try? await Task.sleep(nanoseconds: 300_000_000)
    let syncTabIdleOwcCount = owcCounter.count
    st.selectedSettingsTab = savedSettingsTab

    let savedMenuBar = st.keepMenuBarResident
    st.keepMenuBarResident = true
    try? await Task.sleep(nanoseconds: 220_000_000)
    owcCounter.count = 0
    try? await Task.sleep(nanoseconds: 300_000_000)
    let menuBarOnIdleOwcCount = owcCounter.count

    st.keepMenuBarResident = savedMenuBar
    try? await Task.sleep(nanoseconds: 220_000_000)
    owcCounter.count = 0
    try? await Task.sleep(nanoseconds: 300_000_000)
    let menuBarOffIdleOwcCount = owcCounter.count
    let mainThreadIdleOk = (
        idleOwcCount == 0
        && syncTabIdleOwcCount == 0
        && menuBarOnIdleOwcCount == 0
        && menuBarOffIdleOwcCount == 0
    )
    let settingsSyncCaptured = (captures["04_day0_settings_sync"] == true)
    let libraryManagerCapturesOk = (captures["12_day0_library_manager_light"] == true)
        && (captures["13_day0_library_manager_dark"] == true)
        && (captures["14_day0_library_manager_empty"] == true)
    let libraryManagerOk = libraryManagerCapturesOk
        && libraryManagerPinOk
        && libraryManagerRemoveNonDestructiveOk
        && libraryManagerWindowPresented
        && libraryManagerHandoffOk

    let welcomeFileBytes = (try? fm.attributesOfItem(atPath: welcomePath)[.size] as? Int) ?? 0
    let toolbarOk = (seg != nil)
        && segRect0.width >= segIntrinsic0.width - 0.5
        && segRect0.height >= segIntrinsic0.height - 0.5
        && sampler.unrelatedMaxDx <= 0.5
        && sampler.unrelatedMaxDy <= 0.5
        && sampler.unrelatedMaxDw <= 0.5
        && sampler.allOpsMaxDw <= 0.5
        && sampler.presUnrelatedMaxDx <= 0.5
        && sampler.presAllMaxDw <= 0.5
    let titlebarSeparatorNone = (win.titlebarSeparatorStyle == .none)
    let welcomeCaptureOk = (captures["01_day0_welcome"] == true) && welcomeFileBytes > 4096
    let passed = noLibraryLoaded && welcomeCaptureOk && toolbarOk && wizardCreateSheetPresented && wizardMigrateSheetPresented && settingsSyncCaptured && libraryManagerOk && mainThreadIdleOk

    let report: [String: Any] = [
        "mode": "day0",
        "no_library_loaded": noLibraryLoaded,
        "window_width": Double(win.frame.width.rounded()),
        "window_height": Double(win.frame.height.rounded()),
        "titlebar_separator_none": titlebarSeparatorNone,
        "toolbar_seg_found": seg != nil,
        "toolbar_seg_samples": sampler.samples,
        "toolbar_seg_unrelated_max_dx": (Double(sampler.unrelatedMaxDx) * 1000.0).rounded() / 1000.0,
        "toolbar_seg_unrelated_max_dy": (Double(sampler.unrelatedMaxDy) * 1000.0).rounded() / 1000.0,
        "toolbar_seg_unrelated_max_dw": (Double(sampler.unrelatedMaxDw) * 1000.0).rounded() / 1000.0,
        "toolbar_seg_all_max_dw": (Double(sampler.allOpsMaxDw) * 1000.0).rounded() / 1000.0,
        "toolbar_seg_pres_unrelated_max_dx": (Double(sampler.presUnrelatedMaxDx) * 1000.0).rounded() / 1000.0,
        "toolbar_seg_pres_max_dw": (Double(sampler.presAllMaxDw) * 1000.0).rounded() / 1000.0,
        "wizard_create_sheet_presented": wizardCreateSheetPresented,
        "wizard_migrate_sheet_presented": wizardMigrateSheetPresented,
        "settings_sync_tab_captured": settingsSyncCaptured,
        "library_manager_captures_ok": libraryManagerCapturesOk,
        "library_manager_pin_ok": libraryManagerPinOk,
        "library_manager_remove_nondestructive_ok": libraryManagerRemoveNonDestructiveOk,
        "library_manager_window_presented": libraryManagerWindowPresented,
        "library_manager_handoff_ok": libraryManagerHandoffOk,
        "library_manager_ok": libraryManagerOk,
        "idle_owc_count": idleOwcCount,
        "sync_tab_idle_owc_count": syncTabIdleOwcCount,
        "menubar_on_idle_owc_count": menuBarOnIdleOwcCount,
        "menubar_off_idle_owc_count": menuBarOffIdleOwcCount,
        "main_thread_idle_ok": mainThreadIdleOk,
        "welcome_png_bytes": welcomeFileBytes,
        "captures": captures,
        "passed": passed,
    ]
    if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
       let str = String(data: data, encoding: .utf8)
    {
        print(str)
        fflush(stdout)
    }
    exit(passed ? 0 : 8)
}

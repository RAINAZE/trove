import CoreGraphics
import CryptoKit
import Foundation
import Metal

struct L0SlotInfo {
    let slotIndex: UInt32
    let sliceIndex: UInt16
    let contentW: UInt16
    let contentH: UInt16
    let boxX: UInt16
    let boxY: UInt16
    let hasAlpha: Bool
    let mtimeNs: Int64
    let uvRect: SIMD4<Float>
    let aspect: Float
}

/// Manages a **Windowed Paged LRU** GPU `type2DArray` Display P3 ASTC 8×8 atlas backed by an out-of-library
/// full-library `mmap` disk store (`l0_<key>_128v4_8x8_p3.{bin,idx}`).
///
/// Key 500k invariants:
/// - Unified `cellPx = 128` (`contentMaxPx = 116`, 4 mips) rasterized natively in Display P3 with `.astc_8x8_srgb`
///   (`5,440 B/tile`, 75% smaller than 4×4, zero 32k resolution cliff, zero gamut shift on L0→L1→L2 promotion).
/// - GPU VRAM is hard-capped by host physical memory (`64–192` slices ≈ `89–267 MiB`, always `<= 512 MiB`)
///   with O(1) free-list + Clock-LRU eviction and zero-allocation mmap→GPU Blit page-in.
/// - Background baker pulls pages via a sorted cursor (never queuing 31k `BlockOperation`s) and
///   dynamically throttles on `thermalState`, `isLowPowerModeEnabled`, and active 120Hz scrolling.
final class L0AstcAtlasStore {
    static let defaultAstcBlockSize: Int = 8

    /// Ref-counted `mmap` backing so concurrent `openLibraryCache`/`deinit`/remap can never `munmap`
    /// memory while `encodePendingUploads` is copying from it off-lock.
    private final class MmapRegion {
        let ptr: UnsafeMutableRawPointer
        let length: Int

        init(ptr: UnsafeMutableRawPointer, length: Int) {
            self.ptr = ptr
            self.length = length
        }

        deinit {
            munmap(ptr, length)
        }
    }

    /// Ref-counted POSIX file descriptor wrapper so `diskQueue` cannot `close(fd)` while
    /// the render thread is performing a fallback `pread` outside `self.lock`.
    private final class FdHandle {
        let fd: Int32

        init(_ fd: Int32) {
            self.fd = fd
        }

        deinit {
            if fd >= 0 {
                close(fd)
            }
        }
    }

    struct PendingTileUpload {
        let itemId: String
        let info: L0SlotInfo
        let astcMipData: Data
    }

    struct BakeCandidate {
        let itemId: String
        let thumbPath: String
        let origPath: String
        let mtimeNs: Int64
        var priority: Float
        var isUrgent: Bool { priority < L0AstcAtlasStore.urgentBakeLimit }
    }

    private static let urgentBakeLimit: Float = 1.5
    private enum BakeState {
        case background(Int)
        case urgentOrRunning
    }

    private struct GpuSlotRecord {
        var itemId: String?
        var diskSlot: UInt32 = 0
        var lastUsedFrame: UInt64 = 0
    }

    let device: MTLDevice
    let isBC7Backend: Bool
    let pixelFormat: MTLPixelFormat
    let pageSize: Int
    let cellPx: Int
    let contentMaxPx: Int
    let borderPx: Int
    let mipCount: Int
    let lodMaxClamp: Float
    let astcBlockSize: Int
    var blockSize: Int { astcBlockSize }
    let tilesPerSide: Int
    let tilesPerSlice: Int
    let tileAstcBytes: Int
    var tileBytes: Int { tileAstcBytes }
    let maxGpuSlices: Int
    var maxGpuSlots: Int { maxGpuSlices * tilesPerSlice }
    private let activeBinMagic: UInt32
    private let activeIdxMagic: UInt32
    let cacheFileSuffix: String

    let lock = NSLock()
    private(set) var arrayTexture: MTLTexture?
    private var sliceCapacity: Int = 0
    private var retiredTextures: [(tex: MTLTexture, expireAfterFrame: UInt64)] = []

    // Full-library disk slot catalog protected by `lock` (unbounded for 500k+ items)
    var slotsByItemId: [String: L0SlotInfo] = [:]
    var nextFreeSlot: UInt32 = 0

    // Bounded GPU-resident Windowed LRU table protected by `lock`
    private var gpuSlots: [GpuSlotRecord] = []
    private var freeGpuSlots: [Int] = []
    private var gpuSlotByItemId: [String: Int] = [:]
    private var gpuLruCursor: Int = 0
    private var evictedItemIdsBuffer: [String] = []

    // Pending GPU uploads staged cleanly until `encodePendingUploads` runs on the render thread
    var pendingUploads: [PendingTileUpload] = []
    private var pendingMmapSlots: [(itemId: String, info: L0SlotInfo, priority: Float)] = []
    private var pendingMmapItemIds: Set<String> = []
    private var activeMmapRegion: MmapRegion?
    var onTilesReady: (() -> Void)?
    /// Leaf lock protecting vault callback & library path snapshot (NEVER held across external calls or `self.lock`).
    private let vaultMetaLock = NSLock()
    private var _isVaultAsset: ((String) -> Bool)? = { itemId in
        VaultCacheGate.shared.isVaultAsset(itemId: itemId)
    }
    private var _vaultLibraryPath: String = ""
    private var _onApplePhotosImageDecoded: ((String, CGImage) -> Void)?

    /// P0-03 Private Vault gate: returns `true` for any asset belonging to a Private Vault folder.
    /// Vault assets are strictly forbidden from L0 disk atlas baking, mmap page-in, and `.bin`/`.idx` persistence.
    var isVaultAsset: ((String) -> Bool)? {
        get { vaultMetaLock.withLock { _isVaultAsset } }
        set { vaultMetaLock.withLock { _isVaultAsset = newValue } }
    }

    /// Optional zero-extra-decode piggyback hook invoked off-main whenever `bakeSingleTile`
    /// decodes a local `CGImage` for an Apple Photos asset (used for palette extraction & deferred AI retry).
    var onApplePhotosImageDecoded: ((String, CGImage) -> Void)? {
        get { vaultMetaLock.withLock { _onApplePhotosImageDecoded } }
        set { vaultMetaLock.withLock { _onApplePhotosImageDecoded = newValue } }
    }

    /// Always invoked OUTSIDE `self.lock` so callbacks can never trigger lock-order inversions.
    private func isBlockedVaultItem(_ itemId: String) -> Bool {
        let (check, libPath): (((String) -> Bool)?, String) = vaultMetaLock.withLock {
            (_isVaultAsset, _vaultLibraryPath)
        }
        if let check, check(itemId) {
            return true
        }
        return VaultCacheGate.shared.isVaultAsset(itemId: itemId, libraryPath: libPath)
    }

    // Staging ring for blit copies (`storageMode = .shared`)
    private var stagingBuffers: [MTLBuffer?] = [nil, nil, nil]
    private var stagingCapacities: [Int] = [0, 0, 0]
    private var retiredStagingBuffers: [(buf: MTLBuffer, expireAfterFrame: UInt64)] = []
    private var pendingStagingTrim: Bool = false

    // Disk persistence isolated onto serial `diskQueue` (never performs disk I/O while holding `self.lock`)
    private let diskQueue = DispatchQueue(label: "com.trove.l0-astc-disk", qos: .utility)
    private let diskQueueKey = DispatchSpecificKey<UInt8>()
    private var binFdHandle: FdHandle?
    private var idxFd: Int32 = -1
    private var binURL: URL?
    private var idxURL: URL?
    private var binCapacityBytes: Int = 0
    private var diskEpoch: UInt64 = 0
    private var idxTotalWrittenRecords: Int = 0
    private var currentLibraryPath: String = ""

    // Cursor-based thermal-aware background baker
    private let bakeQueue: OperationQueue
    private var bakeCursorQueue: [BakeCandidate] = []
    private var urgentBakes: [BakeCandidate] = []
    private var urgentBakesNeedSort = false
    private var capacityWaiter: AsyncStream<Void>.Continuation?
    private var bakeCursorNeedsSort: Bool = false
    private var activeBakeOps: Int = 0
    private var bakeStates: [String: BakeState] = [:]
    /// Bounded negative backoff for failed L0 tile bakes so non-ImageIO/corrupt items never spin in a 120Hz re-enqueue loop.
    private var failedBakeBackoff: [String: (mtimeNs: Int64, retryAfter: CFTimeInterval)] = [:]
    private static let bakeFailureBackoffSeconds: CFTimeInterval = 60.0
    private static let maxFailedBackoffEntries: Int = 8192
    private var isResetting: Bool = false
    private var isInteractionActive: Bool = false
    private var thermalObserver: NSObjectProtocol?
    private var powerObserver: NSObjectProtocol?

    // Stats for telemetry / tests
    private(set) var mmapRestoredCount: Int = 0
    var bakedCount: Int = 0
    private(set) var gpuPageInCount: Int = 0
    private(set) var gpuEvictionCount: Int = 0

    /// Format v4: Display P3 unified ASTC 8×8 (Apple GPU) or BC7 Mode 6 (Intel/AMD GPU) Windowed Paged LRU atlas
    /// with Metal top-left row orientation (`5,440 B/tile` parity across both backends).
    static let cacheFormatVersion: Int = 4
    static let binMagic: UInt32 = 0x544C3034 // "TL04" (v4 Display P3 ASTC 8x8 top-left)
    static let bc7BinMagic: UInt32 = 0x544C4234 // "TLB4" (v4 Display P3 BC7 4x4 top-left)
    private static let binHeaderBytes = 16
    static let idxMagic: UInt32 = 0x54493034 // "TI04" (v4 Display P3 ASTC index)
    static let bc7IdxMagic: UInt32 = 0x54494234 // "TIB4" (v4 Display P3 BC7 index)
    private static let coalescedWriteTargetBytes = 64 * 1024

    static func libraryHash(path: String) -> String {
        TrovePaths.libraryKey(for: URL(fileURLWithPath: path))
    }

    /// Legacy SHA-256 16-hex path hash used prior to unified `TrovePaths.libraryKey(for:)`.
    static func legacySha256LibraryHash(path: String) -> String {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Computes hard GPU slice cap based on host physical RAM (`64–192` slices ≈ `89–267 MiB`, strictly `<= 512 MiB`).
    static func recommendedMaxGpuSlices() -> Int {
        let physGB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))
        if physGB <= 8 { return 64 }
        if physGB <= 18 { return 96 }
        return 192
    }

    /// Computes VRAM-aware GPU slice cap bounded by both host RAM and `device.recommendedMaxWorkingSetSize`
    /// (preserves exact `64/96/192` Apple Silicon tiers while protecting 1.5 GB Intel iGPUs & 2–4 GB AMD dGPUs).
    static func recommendedMaxGpuSlices(for device: MTLDevice, tileBytes: Int, tilesPerSlice: Int) -> Int {
        let baseSlices = recommendedMaxGpuSlices()
        let sliceBytes = max(1, tileBytes * max(1, tilesPerSlice))
        let budgetBytes = TroveMetalCapabilities.vramBudgetBytes(
            for: device,
            physicalFraction: 0.04,
            vramFraction: 0.10,
            minBytes: 32 * 1024 * 1024,
            maxBytes: 268 * 1024 * 1024
        )
        let vramSlices = max(16, budgetBytes / sliceBytes)
        return min(baseSlices, vramSlices)
    }

    init(device: MTLDevice, expectedItemCount: Int, maxGpuSlices: Int? = nil) {
        self.device = device
        let useASTC = TroveMetalCapabilities.supportsASTC(for: device)
        let useBC7 = !useASTC && TroveMetalCapabilities.supportsBC7(for: device)
        self.isBC7Backend = useBC7

        if useBC7 {
            self.pixelFormat = .bc7_rgbaUnorm_srgb
            self.pageSize = 1024
            self.cellPx = 64
            self.contentMaxPx = 56
            self.borderPx = 4
            self.mipCount = 4
            self.lodMaxClamp = 3.0
            self.astcBlockSize = 4
            self.activeBinMagic = Self.bc7BinMagic
            self.activeIdxMagic = Self.bc7IdxMagic
            self.cacheFileSuffix = "64v\(Self.cacheFormatVersion)_bc7_p3"
            self.tilesPerSide = 1024 / 64
            self.tilesPerSlice = self.tilesPerSide * self.tilesPerSide
            self.tileAstcBytes = AtlasTileRasterizer.expectedTotalBC7Bytes(cellPx: 64, mipCount: 4)
        } else {
            let blk = Self.defaultAstcBlockSize
            self.pixelFormat = (blk == 8) ? .astc_8x8_srgb : .astc_4x4_srgb
            self.pageSize = 2048
            self.cellPx = 128
            self.contentMaxPx = 116
            self.borderPx = 6
            self.mipCount = 4
            self.lodMaxClamp = 3.0
            self.astcBlockSize = blk
            self.activeBinMagic = Self.binMagic
            self.activeIdxMagic = Self.idxMagic
            self.cacheFileSuffix = (blk == 8) ? "128v\(Self.cacheFormatVersion)_8x8_p3" : "128v\(Self.cacheFormatVersion)_p3"
            self.tilesPerSide = 2048 / 128
            self.tilesPerSlice = self.tilesPerSide * self.tilesPerSide
            self.tileAstcBytes = AtlasTileRasterizer.expectedTotalAstcBytes(cellPx: 128, mipCount: 4, blockSize: blk)
        }

        let defaultMaxSlices = Self.recommendedMaxGpuSlices(
            for: device,
            tileBytes: self.tileAstcBytes,
            tilesPerSlice: self.tilesPerSlice
        )
        self.maxGpuSlices = max(4, min(256, maxGpuSlices ?? defaultMaxSlices))
        self.diskQueue.setSpecific(key: self.diskQueueKey, value: 1)

        let q = OperationQueue()
        q.name = "com.trove.l0-astc-baker"
        q.qualityOfService = .utility
        q.maxConcurrentOperationCount = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
        self.bakeQueue = q

        allocateInitialTexture(minItems: max(256, min(expectedItemCount, 2048)))

        let nc = NotificationCenter.default
        thermalObserver = nc.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.lock.withLock { self?.pumpBakeCursorLocked() }
        }
        powerObserver = nc.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.lock.withLock { self?.pumpBakeCursorLocked() }
        }
    }

    deinit {
        if let obs = thermalObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = powerObserver { NotificationCenter.default.removeObserver(obs) }
        bakeQueue.cancelAllOperations()
        if DispatchQueue.getSpecific(key: diskQueueKey) != nil {
            closeDiskFilesOnDiskQueue()
        } else {
            diskQueue.sync {
                closeDiskFilesOnDiskQueue()
            }
        }
    }

    /// Notify baker when the user is actively scrolling, pinching, or resizing so background baking yields CPU/IO.
    func setInteractionActive(_ active: Bool) {
        lock.lock()
        let changed = (isInteractionActive != active)
        isInteractionActive = active
        if changed && !active {
            pumpBakeCursorLocked()
        }
        lock.unlock()
    }

    private func computeEffectiveBakeConcurrencyLocked() -> Int {
        let info = ProcessInfo.processInfo
        switch info.thermalState {
        case .critical:
            return 0
        case .serious:
            return isInteractionActive ? 0 : 1
        case .fair:
            if info.isLowPowerModeEnabled || isInteractionActive { return 1 }
            return 2
        case .nominal:
            if info.isLowPowerModeEnabled { return 1 }
            if isInteractionActive { return 1 }
            return max(2, min(4, info.activeProcessorCount / 2))
        @unknown default:
            return 2
        }
    }

    private func allocateInitialTexture(minItems: Int) {
        let slicesNeeded = max(2, min(8, (minItems + tilesPerSlice - 1) / tilesPerSlice + 1))
        let clampedSlices = min(maxGpuSlices, slicesNeeded)
        if let tex = makeArrayTexture(slices: clampedSlices) {
            self.arrayTexture = tex
            self.sliceCapacity = clampedSlices
            growGpuSlotTableLocked(toSlices: clampedSlices)
        }
    }

    private func makeArrayTexture(slices: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type2DArray
        desc.pixelFormat = pixelFormat
        desc.width = pageSize
        desc.height = pageSize
        desc.arrayLength = max(1, slices)
        desc.mipmapLevelCount = mipCount
        desc.storageMode = .private
        desc.usage = [.shaderRead]
        let tex = device.makeTexture(descriptor: desc)
        let tag = isBC7Backend ? "BC7" : "ASTC\(astcBlockSize)x\(astcBlockSize)"
        tex?.label = "L0_\(tag)_\(cellPx)_\(slices)slices"
        return tex
    }

    private func encodeCompressedMipChain(bgra: [UInt8]) -> Data? {
        if isBC7Backend {
            return AtlasTileRasterizer.encodeBC7MipChain(
                bgra: bgra,
                cellPx: cellPx,
                mipCount: mipCount
            )
        }
        return AtlasTileRasterizer.encodeASTCMipChain(
            bgra: bgra,
            cellPx: cellPx,
            mipCount: mipCount,
            blockSize: astcBlockSize,
            colorSpace: AtlasTileRasterizer.displayP3Space
        )
    }

    private func growGpuSlotTableLocked(toSlices newSlices: Int) {
        let oldSlots = gpuSlots.count
        let totalSlots = newSlices * tilesPerSlice
        if totalSlots > oldSlots {
            gpuSlots.append(contentsOf: repeatElement(GpuSlotRecord(), count: totalSlots - oldSlots))
            freeGpuSlots.reserveCapacity(freeGpuSlots.count + (totalSlots - oldSlots))
            for idx in stride(from: totalSlots - 1, through: oldSlots, by: -1) {
                freeGpuSlots.append(idx)
            }
        }
    }

    private func resetGpuSlotTableLocked() {
        gpuSlotByItemId.removeAll(keepingCapacity: true)
        evictedItemIdsBuffer.removeAll(keepingCapacity: true)
        freeGpuSlots.removeAll(keepingCapacity: true)
        freeGpuSlots.reserveCapacity(gpuSlots.count)
        for i in stride(from: gpuSlots.count - 1, through: 0, by: -1) {
            gpuSlots[i].itemId = nil
            gpuSlots[i].diskSlot = 0
            gpuSlots[i].lastUsedFrame = 0
            freeGpuSlots.append(i)
        }
        gpuLruCursor = 0
    }

    func makeSlotInfo(slot: UInt32, cw: Int, ch: Int, boxX: Int, boxY: Int, hasAlpha: Bool, mtimeNs: Int64) -> L0SlotInfo {
        let clampedSlot = Int(slot) % max(1, maxGpuSlots)
        let uv = AtlasSlotUV.compute(
            slot: clampedSlot,
            tilesPerSide: tilesPerSide,
            tilesPerSlice: tilesPerSlice,
            cellPx: cellPx,
            pageSize: pageSize,
            cw: cw,
            ch: ch,
            boxX: boxX,
            boxY: boxY
        )
        return L0SlotInfo(
            slotIndex: slot,
            sliceIndex: uv.slice,
            contentW: UInt16(cw),
            contentH: UInt16(ch),
            boxX: UInt16(boxX),
            boxY: UInt16(boxY),
            hasAlpha: hasAlpha,
            mtimeNs: mtimeNs,
            uvRect: uv.uvRect,
            aspect: uv.aspect
        )
    }

    private func makeGpuAddressedSlotInfo(diskInfo: L0SlotInfo, gpuSlot: Int) -> L0SlotInfo {
        let uv = AtlasSlotUV.compute(
            slot: gpuSlot,
            tilesPerSide: tilesPerSide,
            tilesPerSlice: tilesPerSlice,
            cellPx: cellPx,
            pageSize: pageSize,
            cw: Int(diskInfo.contentW),
            ch: Int(diskInfo.contentH),
            boxX: Int(diskInfo.boxX),
            boxY: Int(diskInfo.boxY)
        )
        return L0SlotInfo(
            slotIndex: diskInfo.slotIndex,
            sliceIndex: uv.slice,
            contentW: diskInfo.contentW,
            contentH: diskInfo.contentH,
            boxX: diskInfo.boxX,
            boxY: diskInfo.boxY,
            hasAlpha: diskInfo.hasAlpha,
            mtimeNs: diskInfo.mtimeNs,
            uvRect: uv.uvRect,
            aspect: uv.aspect
        )
    }

    // MARK: - Windowed GPU LRU Slot Management

    func touchGpuSlot(itemId: String, currentFrame: UInt64) {
        lock.lock()
        if let gSlot = gpuSlotByItemId[itemId], gSlot < gpuSlots.count {
            gpuSlots[gSlot].lastUsedFrame = currentFrame
        }
        lock.unlock()
    }

    func touchGpuSlots(_ itemIds: [String], currentFrame: UInt64) {
        guard !itemIds.isEmpty else { return }
        lock.lock()
        for iid in itemIds {
            if let gSlot = gpuSlotByItemId[iid], gSlot < gpuSlots.count {
                gpuSlots[gSlot].lastUsedFrame = currentFrame
            }
        }
        lock.unlock()
    }

    /// Requests a zero-allocation mmap→GPU page-in for a visible item whose tile already lives on disk.
    /// Returns `true` if the item exists in disk catalog (resident or queued for page-in), `false` if needs bake.
    @discardableResult
    func requestMmapPageIn(
        itemId: String,
        priority: Float = 0.0,
        currentFrame: UInt64 = 0,
        knownNonVault: Bool = false
    ) -> Bool {
        if !knownNonVault && isBlockedVaultItem(itemId) {
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        if let gSlot = gpuSlotByItemId[itemId], gSlot < gpuSlots.count {
            gpuSlots[gSlot].lastUsedFrame = max(gpuSlots[gSlot].lastUsedFrame, currentFrame)
            return true
        }
        guard let diskInfo = slotsByItemId[itemId] else {
            return false
        }
        if pendingMmapItemIds.insert(itemId).inserted {
            pendingMmapSlots.append((itemId: itemId, info: diskInfo, priority: priority))
        }
        return true
    }

    /// Batched mmap→GPU page-in request acquiring `self.lock` ONCE per frame (strictly called outside
    /// `MediaDecodePipeline.lock` to guarantee acyclic lock ordering and zero main-thread contention).
    func requestMmapPageInBatch(
        _ requests: [(itemId: String, priority: Float)],
        currentFrame: UInt64,
        knownNonVault: Bool = false
    ) -> (pagedInAny: Bool, missingIndices: [Int]) {
        guard !requests.isEmpty else { return (false, []) }
        var allowedIndices: [Int] = []
        allowedIndices.reserveCapacity(requests.count)
        if knownNonVault {
            allowedIndices.append(contentsOf: 0..<requests.count)
        } else {
            for i in 0..<requests.count {
                if !isBlockedVaultItem(requests[i].itemId) {
                    allowedIndices.append(i)
                }
            }
        }
        guard !allowedIndices.isEmpty else { return (false, []) }

        var pagedInAny = false
        var promoted = false
        var missingIndices: [Int] = []
        missingIndices.reserveCapacity(min(64, allowedIndices.count))

        lock.lock()
        for i in allowedIndices {
            let req = requests[i]
            if let gSlot = gpuSlotByItemId[req.itemId], gSlot < gpuSlots.count {
                gpuSlots[gSlot].lastUsedFrame = max(gpuSlots[gSlot].lastUsedFrame, currentFrame)
                pagedInAny = true
                continue
            }
            guard let diskInfo = slotsByItemId[req.itemId] else {
                // Only unresolved items need a round trip through the library for paths.
                if let state = bakeStates[req.itemId] {
                    if promoteBakeLocked(state, priority: req.priority) { promoted = true }
                } else {
                    missingIndices.append(i)
                }
                continue
            }
            if pendingMmapItemIds.insert(req.itemId).inserted {
                pendingMmapSlots.append((itemId: req.itemId, info: diskInfo, priority: req.priority))
            }
            pagedInAny = true
        }
        if promoted { pumpBakeCursorLocked() }
        lock.unlock()
        return (pagedInAny, missingIndices)
    }

    /// P0-03: Immediately purges Private Vault items from L0 GPU slots, pending queues, bake cursors,
    /// and compacts `.idx` on disk so locked vault thumbnails never linger in VRAM or mmap catalogs.
    func purgeVaultItems(_ itemIds: Set<String>) {
        guard !itemIds.isEmpty else { return }

        var removedFromDiskCatalog = false
        var hadResidentGpuSlot = false
        lock.lock()
        for iid in itemIds {
            if slotsByItemId.removeValue(forKey: iid) != nil {
                removedFromDiskCatalog = true
            }
            if let gSlot = gpuSlotByItemId.removeValue(forKey: iid), gSlot < gpuSlots.count {
                gpuSlots[gSlot].itemId = nil
                gpuSlots[gSlot].diskSlot = 0
                gpuSlots[gSlot].lastUsedFrame = 0
                freeGpuSlots.append(gSlot)
                evictedItemIdsBuffer.append(iid)
                hadResidentGpuSlot = true
            }
            bakeStates.removeValue(forKey: iid)
            pendingMmapItemIds.remove(iid)
            failedBakeBackoff.removeValue(forKey: iid)
        }
        if !pendingUploads.isEmpty {
            pendingUploads.removeAll { itemIds.contains($0.itemId) }
        }
        if !pendingMmapSlots.isEmpty {
            pendingMmapSlots.removeAll { itemIds.contains($0.itemId) }
        }
        if !bakeCursorQueue.isEmpty {
            bakeCursorQueue.removeAll { itemIds.contains($0.itemId) }
            reindexBakeQueueLocked()
        }
        urgentBakes.removeAll { itemIds.contains($0.itemId) }
        resumeScanIfNeededLocked()
        if hadResidentGpuSlot, let old = arrayTexture {
            // Reallocate clean GPU backing texture so purged vault pixels are immediately scrubbed from VRAM.
            retiredTextures.append((tex: old, expireAfterFrame: 0))
            let targetSlices = max(4, sliceCapacity)
            if let fresh = makeArrayTexture(slices: targetSlices) {
                arrayTexture = fresh
                for (iid, _) in gpuSlotByItemId {
                    evictedItemIdsBuffer.append(iid)
                }
                gpuSlots = Array(repeating: GpuSlotRecord(), count: targetSlices * tilesPerSlice)
                resetGpuSlotTableLocked()
            }
        }
        let capturedEpoch = diskEpoch
        lock.unlock()

        if removedFromDiskCatalog {
            diskQueue.async { [weak self] in
                guard let self else { return }
                let curEpoch = self.lock.withLock { self.diskEpoch }
                guard curEpoch == capturedEpoch else { return }
                self.rewriteIndexExcludingPurgedOnDiskQueue()
            }
        }
    }

    private func rewriteIndexExcludingPurgedOnDiskQueue() {
        guard idxFd >= 0, let iURL = idxURL else { return }
        let liveSnapshot = lock.withLock { slotsByItemId }
        var compacted = Data(capacity: 4 + liveSnapshot.count * 44)
        var magic = activeIdxMagic
        withUnsafeBytes(of: &magic) { compacted.append(contentsOf: $0) }
        for (iid, info) in liveSnapshot {
            appendIndexRecordBytes(itemId: iid, info: info, into: &compacted)
        }
        let tmpURL = iURL.appendingPathExtension("tmp")
        do {
            try compacted.write(to: tmpURL, options: .atomic)
            close(idxFd)
            idxFd = -1
            if rename(tmpURL.path, iURL.path) == 0 {
                idxFd = open(iURL.path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR | S_IRGRP)
                idxTotalWrittenRecords = liveSnapshot.count
            } else {
                try? FileManager.default.removeItem(at: tmpURL)
                idxFd = open(iURL.path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR | S_IRGRP)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
        }
    }

    /// Drains itemIds evicted from GPU VRAM since last check (disk copy remains valid for future page-in).
    func drainEvictedItemIds() -> [String] {
        lock.lock()
        let out = evictedItemIdsBuffer
        evictedItemIdsBuffer.removeAll(keepingCapacity: true)
        lock.unlock()
        return out
    }

    /// Trims non-viewport GPU slices under macOS memory pressure without touching the disk mmap cache.
    /// Returns itemIds evicted from GPU VRAM so `MediaDecodePipeline` clears their `mainSlotArray.l0`.
    func trimGpuMemory(targetFraction: Double, currentFrame: UInt64) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let clampedFrac = max(0.10, min(1.0, targetFraction))
        let targetSlices = max(2, min(sliceCapacity, Int((Double(sliceCapacity) * clampedFrac).rounded(.up))))
        let targetSlots = targetSlices * tilesPerSlice

        var evicted: [String] = []
        if gpuSlotByItemId.count > targetSlots {
            // Collect cold candidates not used in the last 3 frames
            var cold: [(slot: Int, lastUsed: UInt64, itemId: String)] = []
            cold.reserveCapacity(gpuSlotByItemId.count)
            for (iid, s) in gpuSlotByItemId where s < gpuSlots.count {
                let lf = gpuSlots[s].lastUsedFrame
                if currentFrame > lf + 3 {
                    cold.append((s, lf, iid))
                }
            }
            cold.sort { $0.lastUsed < $1.lastUsed }
            let toDrop = max(0, gpuSlotByItemId.count - targetSlots)
            for entry in cold.prefix(toDrop) {
                gpuSlotByItemId.removeValue(forKey: entry.itemId)
                gpuSlots[entry.slot].itemId = nil
                gpuSlots[entry.slot].diskSlot = 0
                gpuSlots[entry.slot].lastUsedFrame = 0
                freeGpuSlots.append(entry.slot)
                evicted.append(entry.itemId)
                gpuEvictionCount += 1
            }
        }

        // Defer staging buffer retirement to the render thread to avoid racing `encodePendingUploads`
        pendingStagingTrim = true

        // If severe pressure (`targetFraction <= 0.25`) and texture is much larger than targetSlices, rebuild compact GPU pool.
        if clampedFrac <= 0.25 && sliceCapacity > max(4, targetSlices * 2) {
            if let oldTex = arrayTexture {
                retiredTextures.append((tex: oldTex, expireAfterFrame: currentFrame + 3))
            }
            if let fresh = makeArrayTexture(slices: max(4, targetSlices)) {
                arrayTexture = fresh
                sliceCapacity = max(4, targetSlices)
                for (iid, _) in gpuSlotByItemId {
                    evicted.append(iid)
                }
                gpuSlots = Array(repeating: GpuSlotRecord(), count: sliceCapacity * tilesPerSlice)
                resetGpuSlotTableLocked()
            }
        }
        return evicted
    }

    private func pickSafeGpuVictimLocked(currentFrame: UInt64) -> Int? {
        let n = gpuSlots.count
        guard n > 0 else { return nil }
        let start = gpuLruCursor % n
        let quickWindow = min(n, 128)

        var bestIdx = -1
        var bestFrame: UInt64 = .max

        for step in 0..<quickWindow {
            let idx = (start + step) % n
            let lf = gpuSlots[idx].lastUsedFrame
            guard currentFrame > lf + 2 else { continue }
            if gpuSlots[idx].itemId == nil {
                gpuLruCursor = (idx + 1) % n
                return idx
            }
            if lf < bestFrame {
                bestFrame = lf
                bestIdx = idx
            }
        }
        if bestIdx >= 0 {
            gpuLruCursor = (bestIdx + 1) % n
            return bestIdx
        }

        if quickWindow < n {
            for step in quickWindow..<n {
                let idx = (start + step) % n
                let lf = gpuSlots[idx].lastUsedFrame
                guard currentFrame > lf + 2 else { continue }
                if gpuSlots[idx].itemId == nil {
                    gpuLruCursor = (idx + 1) % n
                    return idx
                }
                if lf < bestFrame {
                    bestFrame = lf
                    bestIdx = idx
                }
            }
            if bestIdx >= 0 {
                gpuLruCursor = (bestIdx + 1) % n
                return bestIdx
            }
        }
        return nil
    }

    /// Assigns a bounded GPU slot (`0 ..< maxGpuSlots`) for `itemId`, growing `arrayTexture` lazily up to `maxGpuSlices`
    /// and evicting via Clock-LRU once at capacity. Returns nil only if every GPU slot was used in the current frame.
    private func allocateGpuSlotLocked(
        itemId: String,
        diskSlot: UInt32,
        currentFrame: UInt64,
        oldTexToCopy: inout MTLTexture?,
        oldSliceCount: inout Int
    ) -> Int? {
        if let existing = gpuSlotByItemId[itemId], existing < gpuSlots.count {
            if currentFrame > gpuSlots[existing].lastUsedFrame + 2 || gpuSlots[existing].diskSlot == diskSlot {
                gpuSlots[existing].diskSlot = diskSlot
                gpuSlots[existing].lastUsedFrame = currentFrame
                return existing
            }
        }

        if let free = freeGpuSlots.popLast() {
            assignGpuSlotRecordLocked(slot: free, itemId: itemId, diskSlot: diskSlot, currentFrame: currentFrame)
            return free
        }

        if sliceCapacity < maxGpuSlices {
            let growStep = min(maxGpuSlices, max(sliceCapacity + 4, min(sliceCapacity * 2, sliceCapacity + 16)))
            if let newTex = makeArrayTexture(slices: growStep) {
                if let oldTex = arrayTexture {
                    if oldTexToCopy == nil {
                        oldTexToCopy = oldTex
                        oldSliceCount = sliceCapacity
                    }
                    retiredTextures.append((tex: oldTex, expireAfterFrame: currentFrame + 3))
                }
                arrayTexture = newTex
                sliceCapacity = growStep
                growGpuSlotTableLocked(toSlices: growStep)
                if let free = freeGpuSlots.popLast() {
                    assignGpuSlotRecordLocked(slot: free, itemId: itemId, diskSlot: diskSlot, currentFrame: currentFrame)
                    return free
                }
            }
        }

        if let victim = pickSafeGpuVictimLocked(currentFrame: currentFrame) {
            if let prevId = gpuSlots[victim].itemId, prevId != itemId {
                if gpuSlotByItemId[prevId] == victim {
                    gpuSlotByItemId.removeValue(forKey: prevId)
                    evictedItemIdsBuffer.append(prevId)
                    gpuEvictionCount += 1
                }
            }
            assignGpuSlotRecordLocked(slot: victim, itemId: itemId, diskSlot: diskSlot, currentFrame: currentFrame)
            return victim
        }
        return nil
    }

    private func assignGpuSlotRecordLocked(slot: Int, itemId: String, diskSlot: UInt32, currentFrame: UInt64) {
        if let prevSlot = gpuSlotByItemId[itemId], prevSlot != slot, prevSlot < gpuSlots.count {
            gpuSlots[prevSlot].itemId = nil
            gpuSlots[prevSlot].diskSlot = 0
        }
        gpuSlots[slot].itemId = itemId
        gpuSlots[slot].diskSlot = diskSlot
        gpuSlots[slot].lastUsedFrame = currentFrame
        gpuSlotByItemId[itemId] = slot
    }

    // MARK: - Disk Persistence (`mmap` + Coalesced 64KB Writes + `.idx` Compaction GC)

    func openLibraryCache(libraryPath: String, clearExisting: Bool = false) {
        vaultMetaLock.withLock { _vaultLibraryPath = libraryPath }
        lock.lock()
        isResetting = true
        currentLibraryPath = libraryPath
        bakeQueue.cancelAllOperations()
        bakeCursorQueue.removeAll(keepingCapacity: false)
        urgentBakes.removeAll()
        activeBakeOps = 0
        pendingUploads.removeAll()
        resumeScanIfNeededLocked()
        pendingMmapSlots.removeAll()
        pendingMmapItemIds.removeAll()
        activeMmapRegion = nil
        bakeStates.removeAll()
        failedBakeBackoff.removeAll(keepingCapacity: false)
        slotsByItemId.removeAll()
        resetGpuSlotTableLocked()
        nextFreeSlot = 0
        mmapRestoredCount = 0
        bakedCount = 0
        gpuPageInCount = 0
        gpuEvictionCount = 0
        lock.unlock()

        var loadedRecords: [(String, L0SlotInfo)] = []
        var restoredRegion: MmapRegion?

        diskQueue.sync {
            lock.withLock { diskEpoch &+= 1 }
            closeDiskFilesOnDiskQueue()

            let dir = TrovePaths.nativeThumbCacheDir()
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                fputs("[L0AstcAtlasStore] createDirectory failed: \(error.localizedDescription)\n", stderr)
            }
            let hash = Self.libraryHash(path: libraryPath)
            let suffix = cacheFileSuffix
            let bURL = dir.appendingPathComponent("l0_\(hash)_\(suffix).bin")
            let iURL = dir.appendingPathComponent("l0_\(hash)_\(suffix).idx")
            self.binURL = bURL
            self.idxURL = iURL

            // Remove obsolete disk caches (v1/v2 sRGB and v3 bottom-up ASTC) for this library so they never linger or get misread.
            for legacySuffix in ["128v1", "128v2", "128v2_8x8", "128v3_p3", "128v3_8x8_p3"] where legacySuffix != suffix {
                let legacyBin = dir.appendingPathComponent("l0_\(hash)_\(legacySuffix).bin")
                let legacyIdx = dir.appendingPathComponent("l0_\(hash)_\(legacySuffix).idx")
                if FileManager.default.fileExists(atPath: legacyBin.path) {
                    try? FileManager.default.removeItem(at: legacyBin)
                }
                if FileManager.default.fileExists(atPath: legacyIdx.path) {
                    try? FileManager.default.removeItem(at: legacyIdx)
                }
            }

            if clearExisting {
                try? FileManager.default.removeItem(at: bURL)
                try? FileManager.default.removeItem(at: iURL)
            } else {
                migrateLegacyAtlasFilesIfNeeded(
                    dir: dir,
                    libraryPath: libraryPath,
                    targetKey: hash,
                    suffix: suffix,
                    targetBinURL: bURL,
                    targetIdxURL: iURL
                )
            }

            let bFd = open(bURL.path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR | S_IRGRP)
            let iFd = open(iURL.path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR | S_IRGRP)
            if bFd < 0 || iFd < 0 {
                fputs("[L0AstcAtlasStore] open cache files failed (errno=\(errno)): \(bURL.path)\n", stderr)
            }
            let newBinHandle: FdHandle? = (bFd >= 0) ? FdHandle(bFd) : nil
            lock.withLock { self.binFdHandle = newBinHandle }
            self.idxFd = iFd

            if bFd >= 0 && iFd >= 0 {
                var st = stat()
                if fstat(bFd, &st) == 0 && st.st_size >= Self.binHeaderBytes {
                    var hdr = [UInt8](repeating: 0, count: Self.binHeaderBytes)
                    let rd = pread(bFd, &hdr, Self.binHeaderBytes, 0)
                    let magic = hdr.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self) }
                    let savedCell = hdr.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt16.self) }
                    let savedMip = hdr.withUnsafeBytes { $0.load(fromByteOffset: 6, as: UInt16.self) }
                    let savedStride = hdr.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt32.self) }
                    let savedBlock = hdr.withUnsafeBytes { $0.load(fromByteOffset: 12, as: UInt32.self) }
                    if rd == Self.binHeaderBytes,
                       magic == activeBinMagic,
                       Int(savedCell) == cellPx,
                       Int(savedMip) == mipCount,
                       Int(savedStride) == tileAstcBytes,
                       Int(savedBlock) == astcBlockSize
                    {
                        binCapacityBytes = Int(st.st_size)
                        if let idxData = try? Data(contentsOf: iURL), idxData.count >= 4 {
                            let parsed = parseIndexData(idxData, maxFileBytes: binCapacityBytes)
                            loadedRecords = parsed.records
                            idxTotalWrittenRecords = parsed.rawRecordCount
                        }
                        if !loadedRecords.isEmpty && st.st_size > Self.binHeaderBytes {
                            let len = Int(st.st_size)
                            let mapped = mmap(nil, len, PROT_READ, MAP_SHARED, bFd, 0)
                            if mapped != MAP_FAILED, let base = mapped {
                                restoredRegion = MmapRegion(ptr: base, length: len)
                            }
                        }
                    } else {
                        writeEmptyBinHeaderOnDiskQueue(bFd: bFd)
                        if ftruncate(iFd, 0) != 0 {
                            fputs("[L0AstcAtlasStore] ftruncate idx failed (errno=\(errno))\n", stderr)
                        }
                        idxTotalWrittenRecords = 0
                    }
                } else {
                    writeEmptyBinHeaderOnDiskQueue(bFd: bFd)
                    if ftruncate(iFd, 0) != 0 {
                        fputs("[L0AstcAtlasStore] ftruncate idx failed (errno=\(errno))\n", stderr)
                    }
                    idxTotalWrittenRecords = 0
                }
            }
        }

        lock.lock()
        isResetting = false
        if !loadedRecords.isEmpty, let region = restoredRegion {
            var maxSlot: UInt32 = 0
            var dedup: [String: L0SlotInfo] = [:]
            dedup.reserveCapacity(loadedRecords.count)
            for (iid, info) in loadedRecords {
                dedup[iid] = info
                if info.slotIndex + 1 > maxSlot {
                    maxSlot = info.slotIndex + 1
                }
            }
            self.slotsByItemId = dedup
            self.nextFreeSlot = maxSlot
            self.activeMmapRegion = region

            // Eagerly pre-fault up to `maxGpuSlots` when the entire library fits in VRAM (<=24k items),
            // or only the initial window (2048 tiles) on huge 100k–500k libraries so cold start stays <350ms!
            let eagerLimit = (dedup.count <= maxGpuSlots) ? dedup.count : min(maxGpuSlots, 2048)
            var ordered = Array(dedup)
            if dedup.count > eagerLimit {
                ordered.sort { $0.value.slotIndex < $1.value.slotIndex }
            }
            pendingMmapSlots.removeAll(keepingCapacity: true)
            pendingMmapItemIds.removeAll(keepingCapacity: true)
            pendingMmapSlots.reserveCapacity(eagerLimit)

            var validTotal = 0
            for (iid, info) in ordered {
                let offset = Self.binHeaderBytes + Int(info.slotIndex) * tileAstcBytes
                if offset + tileAstcBytes <= region.length {
                    validTotal += 1
                    if pendingMmapSlots.count < eagerLimit {
                        pendingMmapSlots.append((iid, info, Float(pendingMmapSlots.count)))
                        pendingMmapItemIds.insert(iid)
                    }
                }
            }
            mmapRestoredCount = validTotal
        }
        lock.unlock()

        // Background compaction GC if loaded index had >25% dead/duplicate records
        if !loadedRecords.isEmpty {
            let uniqueCount = loadedRecords.count
            diskQueue.async { [weak self] in
                self?.compactIndexIfNeededOnDiskQueue(liveUniqueCountHint: uniqueCount)
            }
        }
    }

    private func migrateLegacyAtlasFilesIfNeeded(
        dir: URL,
        libraryPath: String,
        targetKey: String,
        suffix: String,
        targetBinURL: URL,
        targetIdxURL: URL
    ) {
        let fm = FileManager.default
        if fm.fileExists(atPath: targetBinURL.path),
           fm.fileExists(atPath: targetIdxURL.path),
           let attrs = try? fm.attributesOfItem(atPath: targetBinURL.path),
           let sz = attrs[.size] as? Int64,
           sz > Int64(Self.binHeaderBytes)
        {
            return
        }

        let libURL = URL(fileURLWithPath: libraryPath)
        let resolvedURL = libURL.standardizedFileURL.resolvingSymlinksInPath()
        var candidates: [String] = []
        var seen: Set<String> = [targetKey]
        func appendCandidate(_ k: String) {
            if !k.isEmpty && seen.insert(k).inserted {
                candidates.append(k)
            }
        }
        appendCandidate(Self.legacySha256LibraryHash(path: libraryPath))
        if resolvedURL.path != libURL.standardizedFileURL.path {
            appendCandidate(Self.legacySha256LibraryHash(path: resolvedURL.path))
        }
        appendCandidate(TrovePaths.legacyFNV64LibraryKey(for: libURL))
        if resolvedURL.path != libURL.standardizedFileURL.path {
            appendCandidate(TrovePaths.legacyFNV64LibraryKey(for: resolvedURL))
        }

        for oldKey in candidates {
            let oldBin = dir.appendingPathComponent("l0_\(oldKey)_\(suffix).bin")
            let oldIdx = dir.appendingPathComponent("l0_\(oldKey)_\(suffix).idx")
            guard fm.fileExists(atPath: oldBin.path),
                  fm.fileExists(atPath: oldIdx.path),
                  let binAttrs = try? fm.attributesOfItem(atPath: oldBin.path),
                  let binSz = binAttrs[.size] as? Int64,
                  binSz > Int64(Self.binHeaderBytes),
                  let idxAttrs = try? fm.attributesOfItem(atPath: oldIdx.path),
                  let idxSz = idxAttrs[.size] as? Int64,
                  idxSz >= 4
            else { continue }

            try? fm.removeItem(at: targetBinURL)
            try? fm.removeItem(at: targetIdxURL)
            do {
                try fm.moveItem(at: oldBin, to: targetBinURL)
                do {
                    try fm.moveItem(at: oldIdx, to: targetIdxURL)
                    return
                } catch {
                    try? fm.moveItem(at: targetBinURL, to: oldBin)
                    fputs("[L0AstcAtlasStore] migrate legacy idx \(oldIdx.lastPathComponent) failed: \(error.localizedDescription)\n", stderr)
                }
            } catch {
                fputs("[L0AstcAtlasStore] migrate legacy bin \(oldBin.lastPathComponent) failed: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    private func writeEmptyBinHeaderOnDiskQueue(bFd: Int32) {
        if ftruncate(bFd, off_t(Self.binHeaderBytes)) != 0 {
            fputs("[L0AstcAtlasStore] ftruncate bin failed (errno=\(errno))\n", stderr)
        }
        var hdr = Data(count: Self.binHeaderBytes)
        hdr.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: activeBinMagic, toByteOffset: 0, as: UInt32.self)
            raw.storeBytes(of: UInt16(cellPx), toByteOffset: 4, as: UInt16.self)
            raw.storeBytes(of: UInt16(mipCount), toByteOffset: 6, as: UInt16.self)
            raw.storeBytes(of: UInt32(tileAstcBytes), toByteOffset: 8, as: UInt32.self)
            raw.storeBytes(of: UInt32(astcBlockSize), toByteOffset: 12, as: UInt32.self)
        }
        hdr.withUnsafeBytes { raw in
            let written = pwrite(bFd, raw.baseAddress, Self.binHeaderBytes, 0)
            if written != Self.binHeaderBytes {
                fputs("[L0AstcAtlasStore] pwrite header short write: \(written)\n", stderr)
            }
        }
        binCapacityBytes = Self.binHeaderBytes
    }

    private func parseIndexData(_ data: Data, maxFileBytes: Int) -> (records: [(String, L0SlotInfo)], rawRecordCount: Int) {
        var out: [(String, L0SlotInfo)] = []
        var rawCount = 0
        guard data.count >= 4 else { return (out, 0) }
        let magic = data.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self) }
        guard magic == activeIdxMagic else { return (out, 0) }
        var pos = 4
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while pos + 24 <= data.count {
                let idLen = Int((base + pos).loadUnaligned(as: UInt16.self))
                if idLen == 0 || idLen > 512 || pos + 24 + idLen > data.count { break }
                rawCount += 1
                let slot = (base + pos + 2).loadUnaligned(as: UInt32.self)
                let cw = Int((base + pos + 6).loadUnaligned(as: UInt16.self))
                let ch = Int((base + pos + 8).loadUnaligned(as: UInt16.self))
                let bx = Int((base + pos + 10).loadUnaligned(as: UInt16.self))
                let by = Int((base + pos + 12).loadUnaligned(as: UInt16.self))
                let flags = (base + pos + 14).loadUnaligned(as: UInt16.self)
                let mtime = (base + pos + 16).loadUnaligned(as: Int64.self)
                let idStart = base.advanced(by: pos + 24)
                let idBuf = UnsafeBufferPointer(start: idStart.assumingMemoryBound(to: UInt8.self), count: idLen)
                if let itemId = String(bytes: idBuf, encoding: .utf8) {
                    let endByte = Self.binHeaderBytes + (Int(slot) + 1) * tileAstcBytes
                    if endByte <= maxFileBytes, cw > 0, ch > 0 {
                        let info = makeSlotInfo(
                            slot: slot,
                            cw: cw,
                            ch: ch,
                            boxX: bx,
                            boxY: by,
                            hasAlpha: (flags & 1) != 0,
                            mtimeNs: mtime
                        )
                        out.append((itemId, info))
                    }
                }
                pos += 24 + idLen
            }
        }
        return (out, rawCount)
    }

    func enqueueDiskRecords(_ entries: [(String, L0SlotInfo, Data)], synchronous: Bool = false) {
        let filtered = entries.filter { !isBlockedVaultItem($0.0) }
        guard !filtered.isEmpty else { return }
        if synchronous {
            diskQueue.sync { [weak self] in
                self?.appendDiskRecordsOnDiskQueue(filtered)
            }
        } else {
            let capturedEpoch = lock.withLock { diskEpoch }
            diskQueue.async { [weak self] in
                guard let self else { return }
                let curEpoch = self.lock.withLock { self.diskEpoch }
                guard curEpoch == capturedEpoch else { return }
                self.appendDiskRecordsOnDiskQueue(filtered)
            }
        }
    }

    /// Coalesced 64KB+ batch `pwrite` into `.bin` + batched append into `.idx` + periodic `.idx` compaction GC.
    private func appendDiskRecordsOnDiskQueue(_ entries: [(String, L0SlotInfo, Data)]) {
        let activeBinHandle = lock.withLock { binFdHandle }
        guard let binHandle = activeBinHandle, binHandle.fd >= 0, idxFd >= 0, !entries.isEmpty else { return }
        let binFd = binHandle.fd

        var ist = stat()
        if fstat(idxFd, &ist) == 0 && ist.st_size < 4 {
            var m = activeIdxMagic
            withUnsafeBytes(of: &m) { raw in
                let w = pwrite(idxFd, raw.baseAddress, 4, 0)
                if w != 4 {
                    fputs("[L0AstcAtlasStore] pwrite idx magic failed (errno=\(errno))\n", stderr)
                }
            }
        }

        let sorted = entries.filter { $0.2.count == tileAstcBytes }.sorted { $0.1.slotIndex < $1.1.slotIndex }
        guard !sorted.isEmpty else { return }

        var maxEnd = binCapacityBytes
        for (_, info, _) in sorted {
            let end = Self.binHeaderBytes + (Int(info.slotIndex) + 1) * tileAstcBytes
            if end > maxEnd { maxEnd = end }
        }
        let didGrowBin = maxEnd > binCapacityBytes
        if didGrowBin {
            if ftruncate(binFd, off_t(maxEnd)) == 0 {
                binCapacityBytes = maxEnd
            } else {
                fputs("[L0AstcAtlasStore] ftruncate bin grow failed (errno=\(errno))\n", stderr)
                return
            }
        }

        // Coalesce contiguous slot writes into >= 64KB chunks to eliminate 500k tiny scattered `pwrite` syscalls!
        var coalesceBuf = Data(capacity: max(Self.coalescedWriteTargetBytes + tileAstcBytes, tileAstcBytes * 16))
        var runStartSlot: UInt32? = nil
        var runNextSlot: UInt32 = 0

        func flushCoalescedRun() {
            guard let startSlot = runStartSlot, !coalesceBuf.isEmpty else { return }
            let fileOffset = off_t(Self.binHeaderBytes + Int(startSlot) * tileAstcBytes)
            coalesceBuf.withUnsafeBytes { raw in
                if let ptr = raw.baseAddress {
                    let w = pwrite(binFd, ptr, coalesceBuf.count, fileOffset)
                    if w != coalesceBuf.count {
                        fputs("[L0AstcAtlasStore] coalesced pwrite failed (wrote \(w)/\(coalesceBuf.count), errno=\(errno))\n", stderr)
                    }
                }
            }
            coalesceBuf.removeAll(keepingCapacity: true)
            runStartSlot = nil
        }

        var idxAppend = Data(capacity: sorted.count * 48)
        for (itemId, info, astcData) in sorted {
            if let _ = runStartSlot, (info.slotIndex != runNextSlot || coalesceBuf.count >= Self.coalescedWriteTargetBytes) {
                flushCoalescedRun()
            }
            if runStartSlot == nil {
                runStartSlot = info.slotIndex
                runNextSlot = info.slotIndex
            }
            coalesceBuf.append(astcData)
            runNextSlot = info.slotIndex &+ 1

            appendIndexRecordBytes(itemId: itemId, info: info, into: &idxAppend)
        }
        flushCoalescedRun()

        if !idxAppend.isEmpty {
            _ = lseek(idxFd, 0, SEEK_END)
            idxAppend.withUnsafeBytes { raw in
                if let ptr = raw.baseAddress {
                    let w = write(idxFd, ptr, idxAppend.count)
                    if w != idxAppend.count {
                        fputs("[L0AstcAtlasStore] write idx append failed (errno=\(errno))\n", stderr)
                    }
                }
            }
            idxTotalWrittenRecords += sorted.count
        }

        // Refresh mmap region if file grew significantly so newly baked tiles can page-in without pread
        if didGrowBin && binCapacityBytes > Self.binHeaderBytes {
            let curMappedLen = lock.withLock { activeMmapRegion?.length ?? 0 }
            if curMappedLen == 0 || binCapacityBytes - curMappedLen >= 4 * 1024 * 1024 {
                let mapped = mmap(nil, binCapacityBytes, PROT_READ, MAP_SHARED, binFd, 0)
                if mapped != MAP_FAILED, let base = mapped {
                    let newRegion = MmapRegion(ptr: base, length: binCapacityBytes)
                    lock.withLock { self.activeMmapRegion = newRegion }
                }
            }
        }

        compactIndexIfNeededOnDiskQueue(liveUniqueCountHint: nil)
    }

    private func appendIndexRecordBytes(itemId: String, info: L0SlotInfo, into buf: inout Data) {
        let idBytes = Array(itemId.utf8.prefix(512))
        var rec = [UInt8](repeating: 0, count: 24 + idBytes.count)
        rec.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt16(idBytes.count), toByteOffset: 0, as: UInt16.self)
            raw.storeBytes(of: info.slotIndex, toByteOffset: 2, as: UInt32.self)
            raw.storeBytes(of: info.contentW, toByteOffset: 6, as: UInt16.self)
            raw.storeBytes(of: info.contentH, toByteOffset: 8, as: UInt16.self)
            raw.storeBytes(of: info.boxX, toByteOffset: 10, as: UInt16.self)
            raw.storeBytes(of: info.boxY, toByteOffset: 12, as: UInt16.self)
            raw.storeBytes(of: UInt16(info.hasAlpha ? 1 : 0), toByteOffset: 14, as: UInt16.self)
            raw.storeBytes(of: info.mtimeNs, toByteOffset: 16, as: Int64.self)
        }
        for i in 0..<idBytes.count {
            rec[24 + i] = idBytes[i]
        }
        buf.append(contentsOf: rec)
    }

    /// Rewrites `.idx` atomically when append-only updates accumulate >25% duplicate/stale records.
    private func compactIndexIfNeededOnDiskQueue(liveUniqueCountHint: Int?) {
        guard idxFd >= 0, let iURL = idxURL else { return }
        let liveSnapshot = lock.withLock { slotsByItemId }
        let liveCount = liveUniqueCountHint ?? liveSnapshot.count
        guard liveCount > 0 else { return }
        let threshold = max(2048, liveCount + max(512, liveCount / 4))
        guard idxTotalWrittenRecords > threshold else { return }

        var compacted = Data(capacity: 4 + liveSnapshot.count * 44)
        var magic = activeIdxMagic
        withUnsafeBytes(of: &magic) { compacted.append(contentsOf: $0) }
        for (iid, info) in liveSnapshot {
            appendIndexRecordBytes(itemId: iid, info: info, into: &compacted)
        }

        let tmpURL = iURL.appendingPathExtension("tmp")
        do {
            try compacted.write(to: tmpURL, options: .atomic)
            close(idxFd)
            idxFd = -1
            if rename(tmpURL.path, iURL.path) == 0 {
                idxFd = open(iURL.path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR | S_IRGRP)
                idxTotalWrittenRecords = liveSnapshot.count
            } else {
                try? FileManager.default.removeItem(at: tmpURL)
                idxFd = open(iURL.path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR | S_IRGRP)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
        }
    }

    private func closeDiskFilesOnDiskQueue() {
        let oldBinHandle: FdHandle? = lock.withLock {
            let h = binFdHandle
            binFdHandle = nil
            return h
        }
        _ = oldBinHandle // drops outside lock; closes fd once no render-thread pread retains it
        if idxFd >= 0 {
            close(idxFd)
            idxFd = -1
        }
        binURL = nil
        idxURL = nil
        binCapacityBytes = 0
        idxTotalWrittenRecords = 0
    }

    // MARK: - Lookup, Slow-Channel Ingestion & Cursor-Based Streaming Baker

    func slotSnapshot() -> [String: L0SlotInfo] {
        lock.lock()
        // Return GPU-resident slot info for items currently in VRAM (disk-only items will page-in on demand)
        var out: [String: L0SlotInfo] = [:]
        out.reserveCapacity(gpuSlotByItemId.count)
        for (iid, gSlot) in gpuSlotByItemId {
            if let diskInfo = slotsByItemId[iid] {
                out[iid] = makeGpuAddressedSlotInfo(diskInfo: diskInfo, gpuSlot: gSlot)
            }
        }
        lock.unlock()
        return out
    }

    func lookup(itemId: String) -> L0SlotInfo? {
        lock.lock()
        let v = slotsByItemId[itemId]
        lock.unlock()
        return v
    }

    /// Feeds an already-decoded slow-channel `CGImage` (video poster, PDF, SVG, 3D, font specimen)
    /// directly into L0 ASTC so non-ImageIO items are immediately resident in L0 and persisted on disk.
    func ingestExternalCGImage(itemId: String, cgImage: CGImage, mtimeNs: Int64) {
        guard !isBlockedVaultItem(itemId) else { return }
        lock.lock()
        if isResetting {
            lock.unlock()
            return
        }
        if let existing = slotsByItemId[itemId], existing.mtimeNs == mtimeNs {
            lock.unlock()
            return
        }
        lock.unlock()

        guard let raster = AtlasTileRasterizer.rasterizeExtrudedBGRA(
            cgImage: cgImage,
            cellPx: cellPx,
            contentMaxPx: contentMaxPx,
            useDisplayP3: true
        ),
              let astc = encodeCompressedMipChain(bgra: raster.bgra)
        else { return }

        var diskEntry: (String, L0SlotInfo, Data)?
        var readyCb: (() -> Void)?
        lock.lock()
        if !isResetting {
            let slot: UInt32
            if let existing = slotsByItemId[itemId] {
                slot = existing.slotIndex
            } else {
                slot = nextFreeSlot
                nextFreeSlot += 1
            }
            let info = makeSlotInfo(
                slot: slot,
                cw: raster.contentW,
                ch: raster.contentH,
                boxX: raster.boxX,
                boxY: raster.boxY,
                hasAlpha: raster.hasAlpha,
                mtimeNs: mtimeNs
            )
            slotsByItemId[itemId] = info
            failedBakeBackoff.removeValue(forKey: itemId)
            pendingUploads.append(PendingTileUpload(itemId: itemId, info: info, astcMipData: astc))
            bakedCount += 1
            diskEntry = (itemId, info, astc)
            readyCb = onTilesReady
        }
        lock.unlock()

        if let entry = diskEntry {
            enqueueDiskRecords([entry], synchronous: false)
            readyCb?()
        }
    }

    /// Clears failure backoff entries (e.g. immediately after Apple Photos authorization is granted).
    func clearFailedBakeBackoff() {
        lock.lock()
        failedBakeBackoff.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    static let initialBakeBatchSize = 512

    // A hidden window may stop consuming uploads while the CPU baker is still running.
    private var hasScanCapacityLocked: Bool {
        bakeCursorQueue.count + urgentBakes.count + pendingUploads.count < Self.initialBakeBatchSize
    }

    /// The initial scan has one producer. Suspend it while the baker has a full batch,
    /// without blocking a worker or delaying requests from the viewport.
    func waitForBakeCapacity() async {
        let room = AsyncStream<Void> { continuation in
            lock.withLock {
                if Task.isCancelled || hasScanCapacityLocked {
                    continuation.finish()
                } else {
                    capacityWaiter = continuation
                }
            }
        }
        for await _ in room {}
    }

    private func resumeScanIfNeededLocked() {
        if capacityWaiter != nil && hasScanCapacityLocked {
            capacityWaiter?.finish()
            capacityWaiter = nil
        }
    }

    /// Enqueue missing or stale (`mtimeNs` mismatch) items into the cursor-based streaming baker
    /// (viewport priority first, bounded concurrency, thermal/low-power/scroll aware — NEVER queues 31k operations).
    func scheduleStreamingBake(candidates: [BakeCandidate]) {
        guard !candidates.isEmpty else { return }

        // Filter Private Vault items strictly OUTSIDE `self.lock` so `isVaultAsset` never runs under `self.lock`.
        var safeCandidates: [BakeCandidate] = []
        safeCandidates.reserveCapacity(candidates.count)
        for c in candidates {
            if !isBlockedVaultItem(c.itemId) {
                safeCandidates.append(c)
            }
        }
        guard !safeCandidates.isEmpty else { return }

        lock.lock()
        guard !isResetting else {
            lock.unlock()
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        for c in safeCandidates {
            if let state = bakeStates[c.itemId] {
                _ = promoteBakeLocked(state, priority: c.priority)
                continue
            }
            if let backoff = failedBakeBackoff[c.itemId],
               backoff.mtimeNs == c.mtimeNs,
               now < backoff.retryAfter
            {
                continue
            }
            if let existing = slotsByItemId[c.itemId], existing.mtimeNs == c.mtimeNs {
                // Already baked on disk: if not resident on GPU and high priority (viewport), trigger mmap page-in!
                if c.priority < 2.0, gpuSlotByItemId[c.itemId] == nil {
                    if pendingMmapItemIds.insert(c.itemId).inserted {
                        pendingMmapSlots.append((c.itemId, existing, c.priority))
                    }
                }
                continue
            }
            if c.isUrgent {
                enqueueUrgentLocked(c)
            } else {
                bakeStates[c.itemId] = .background(bakeCursorQueue.count)
                bakeCursorQueue.append(c)
                bakeCursorNeedsSort = true
            }
        }
        let hadMmapPageIn = !pendingMmapSlots.isEmpty
        let readyCb = hadMmapPageIn ? onTilesReady : nil
        pumpBakeCursorLocked()
        lock.unlock()

        if hadMmapPageIn {
            readyCb?()
        }
    }

    private func enqueueUrgentLocked(_ candidate: BakeCandidate) {
        bakeStates[candidate.itemId] = .urgentOrRunning
        urgentBakes.append(candidate)
        urgentBakesNeedSort = true
    }

    // Swap out one background candidate in O(1). Restore background order only after interaction.
    private func promoteBakeLocked(_ state: BakeState, priority: Float) -> Bool {
        guard priority < Self.urgentBakeLimit, case .background(let index) = state else { return false }
        let last = bakeCursorQueue.count - 1
        bakeCursorQueue.swapAt(index, last)
        var candidate = bakeCursorQueue.removeLast()
        if index < last { bakeStates[bakeCursorQueue[index].itemId] = .background(index) }
        candidate.priority = priority
        enqueueUrgentLocked(candidate)
        bakeCursorNeedsSort = true
        return true
    }

    private func reindexBakeQueueLocked() {
        for (index, candidate) in bakeCursorQueue.enumerated() {
            bakeStates[candidate.itemId] = .background(index)
        }
    }

    private func pumpBakeCursorLocked() {
        guard !isResetting, !urgentBakes.isEmpty || (!isInteractionActive && !bakeCursorQueue.isEmpty) else { return }
        let maxWorkers = computeEffectiveBakeConcurrencyLocked()
        guard activeBakeOps < maxWorkers else { return }
        bakeQueue.maxConcurrentOperationCount = maxWorkers

        if urgentBakesNeedSort {
            urgentBakes.sort { $0.priority > $1.priority }
            urgentBakesNeedSort = false
        }

        let batchSize = isInteractionActive ? 8 : 16
        while activeBakeOps < maxWorkers {
            let isUrgent = !urgentBakes.isEmpty
            var batch: [BakeCandidate] = []
            if isUrgent {
                batch.reserveCapacity(batchSize)
                while batch.count < batchSize, let candidate = urgentBakes.popLast() {
                    batch.append(candidate)
                }
            } else {
                if isInteractionActive || bakeCursorQueue.isEmpty { break }
                if bakeCursorNeedsSort {
                    bakeCursorQueue.sort { $0.priority > $1.priority }
                    reindexBakeQueueLocked()
                    bakeCursorNeedsSort = false
                }
                batch.reserveCapacity(batchSize)
                while batch.count < batchSize, let candidate = bakeCursorQueue.popLast() {
                    bakeStates[candidate.itemId] = .urgentOrRunning
                    batch.append(candidate)
                }
            }
            let capturedBatch = batch
            activeBakeOps += 1
            let op = BlockOperation { [weak self] in
                self?.runBakeBatch(capturedBatch)
            }
            op.queuePriority = isUrgent ? .high : .low
            bakeQueue.addOperation(op)
        }
        resumeScanIfNeededLocked()
    }

    private func runBakeBatch(_ batch: [BakeCandidate]) {
        var diskBatch: [(String, L0SlotInfo, Data)] = []
        diskBatch.reserveCapacity(batch.count)
        let shouldGentleYield = ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.isLowPowerModeEnabled

        for cand in batch {
            let reset = lock.withLock { isResetting }
            if reset { break }
            if isBlockedVaultItem(cand.itemId) {
                lock.withLock { _ = bakeStates.removeValue(forKey: cand.itemId) }
                continue
            }

            if let tile = bakeSingleTile(candidate: cand) {
                lock.lock()
                if !isResetting {
                    let slot: UInt32
                    if let existing = slotsByItemId[cand.itemId] {
                        slot = existing.slotIndex
                    } else {
                        slot = nextFreeSlot
                        nextFreeSlot += 1
                    }
                    let info = makeSlotInfo(
                        slot: slot,
                        cw: tile.cw,
                        ch: tile.ch,
                        boxX: tile.boxX,
                        boxY: tile.boxY,
                        hasAlpha: tile.hasAlpha,
                        mtimeNs: cand.mtimeNs
                    )
                    slotsByItemId[cand.itemId] = info
                    failedBakeBackoff.removeValue(forKey: cand.itemId)
                    pendingUploads.append(PendingTileUpload(itemId: cand.itemId, info: info, astcMipData: tile.astc))
                    bakedCount += 1
                    diskBatch.append((cand.itemId, info, tile.astc))
                }
                bakeStates.removeValue(forKey: cand.itemId)
                lock.unlock()
            } else {
                let retryAt = CFAbsoluteTimeGetCurrent() + Self.bakeFailureBackoffSeconds
                lock.lock()
                bakeStates.removeValue(forKey: cand.itemId)
                if !isResetting {
                    if failedBakeBackoff.count >= Self.maxFailedBackoffEntries {
                        failedBakeBackoff.removeAll(keepingCapacity: true)
                    }
                    failedBakeBackoff[cand.itemId] = (cand.mtimeNs, retryAt)
                }
                lock.unlock()
            }

            if shouldGentleYield {
                Thread.sleep(forTimeInterval: 0.008)
            }
        }

        if !diskBatch.isEmpty {
            enqueueDiskRecords(diskBatch, synchronous: false)
        }

        lock.lock()
        activeBakeOps = max(0, activeBakeOps - 1)
        let cb = !diskBatch.isEmpty ? onTilesReady : nil
        pumpBakeCursorLocked()
        lock.unlock()

        cb?()
    }

    func bakeSingleTile(candidate: BakeCandidate) -> (astc: Data, cw: Int, ch: Int, boxX: Int, boxY: Int, hasAlpha: Bool)? {
        let thumbURL = candidate.thumbPath.isEmpty ? nil : URL(fileURLWithPath: candidate.thumbPath)
        let origURL = candidate.origPath.isEmpty ? nil : URL(fileURLWithPath: candidate.origPath)
        lock.lock()
        let libPathSnap = currentLibraryPath
        lock.unlock()

        var raster: (bgra: [UInt8], contentW: Int, contentH: Int, boxX: Int, boxY: Int, hasAlpha: Bool)?
        // Zero-download Apple Photos fast path: decode local preview/render via PhotoKit (isNetworkAccessAllowed = false).
        if let apLocalId = ApplePhotosURI.localIdentifier(from: candidate.origPath)
            ?? ApplePhotosURI.localIdentifier(from: candidate.thumbPath)
        {
            guard ApplePhotosBridge.shared.currentAuthState().canReadLibrary else { return nil }
            let res = ApplePhotosBridge.shared.requestCGImageSync(
                localIdentifier: apLocalId,
                maxPixelSize: max(cellPx * 2, 256),
                version: .edited,
                allowNetwork: false
            )
            guard let cg = res.image else { return nil }
            if let decodedHook = onApplePhotosImageDecoded {
                decodedHook(candidate.itemId, cg)
            }
            raster = AtlasTileRasterizer.rasterizeExtrudedBGRA(
                cgImage: cg,
                cellPx: cellPx,
                contentMaxPx: contentMaxPx,
                useDisplayP3: true
            )
        }
        // Download-storm Gate 1: NEVER rasterize SF_DATALESS / .icloud evicted files in background L0 baking.
        if raster == nil,
           let tUrl = thumbURL,
           ICloudPlatformService.isLocallyReadable(path: tUrl.path)
        {
            raster = AtlasTileRasterizer.rasterizeExtrudedBGRA(
                url: tUrl,
                cellPx: cellPx,
                contentMaxPx: contentMaxPx,
                allowOriginalFallback: true,
                useDisplayP3: true
            )
        }
        if raster == nil,
           let oUrl = origURL,
           ICloudPlatformService.isLocallyReadable(path: oUrl.path)
        {
            raster = AtlasTileRasterizer.rasterizeExtrudedBGRA(
                url: oUrl,
                cellPx: cellPx,
                contentMaxPx: contentMaxPx,
                allowOriginalFallback: true,
                useDisplayP3: true
            )
        }
        if raster == nil, !libPathSnap.isEmpty,
           let previewPath = ICloudPlatformService.existingLightweightPreviewPath(libraryPath: libPathSnap, itemId: candidate.itemId)
        {
            raster = AtlasTileRasterizer.rasterizeExtrudedBGRA(
                url: URL(fileURLWithPath: previewPath),
                cellPx: cellPx,
                contentMaxPx: contentMaxPx,
                allowOriginalFallback: true,
                useDisplayP3: true
            )
        }
        guard let r = raster,
              let astc = encodeCompressedMipChain(bgra: r.bgra)
        else { return nil }
        return (astc, r.contentW, r.contentH, r.boxX, r.boxY, r.hasAlpha)
    }

    // MARK: - Main-Thread GPU Upload (Windowed LRU Blit Encoder)

    /// Encode up to `maxTilesPerFrame` pending ASTC tiles (both freshly baked and mmap page-ins) into `commandBuffer`,
    /// returning committed `(itemId, L0SlotInfo)` pairs with GPU-addressed `sliceIndex`/`uvRect`.
    func encodePendingUploads(
        commandBuffer: MTLCommandBuffer,
        ringSlot: Int,
        currentFrame: UInt64,
        completedFrame: UInt64,
        maxTilesPerFrame: Int = 512
    ) -> [(String, L0SlotInfo)] {
        lock.lock()
        retiredTextures.removeAll { completedFrame >= $0.expireAfterFrame }
        retiredStagingBuffers.removeAll { completedFrame >= $0.expireAfterFrame }
        let shouldTrimStaging = pendingStagingTrim
        if shouldTrimStaging {
            pendingStagingTrim = false
        }
        let pendingMemCount = pendingUploads.count
        let pendingMmapCount = pendingMmapSlots.count
        lock.unlock()

        if shouldTrimStaging {
            let expireFrame = currentFrame + 3
            var toRetire: [MTLBuffer] = []
            for i in 0..<stagingBuffers.count {
                if let buf = stagingBuffers[i] {
                    toRetire.append(buf)
                    stagingBuffers[i] = nil
                    stagingCapacities[i] = 0
                }
            }
            if !toRetire.isEmpty {
                lock.lock()
                for buf in toRetire {
                    retiredStagingBuffers.append((buf, expireFrame))
                }
                lock.unlock()
            }
        }

        let expectedCount = min(maxTilesPerFrame, pendingMemCount + pendingMmapCount)
        guard expectedCount > 0 else { return [] }

        // Acquire staging buffer and blit encoder BEFORE mutating queues or swapping arrayTexture
        let slot = ((ringSlot % 3) + 3) % 3
        let totalBytes = expectedCount * tileAstcBytes
        if stagingBuffers[slot] == nil || stagingCapacities[slot] < totalBytes {
            let allocBytes = max(totalBytes, 4 * 1024 * 1024)
            guard let buf = device.makeBuffer(length: allocBytes, options: .storageModeShared) else {
                return []
            }
            buf.label = "L0_Staging_\(slot)"
            stagingBuffers[slot] = buf
            stagingCapacities[slot] = allocBytes
        }
        guard let stg = stagingBuffers[slot],
              let blit = commandBuffer.makeBlitCommandEncoder()
        else { return [] }
        blit.label = "L0AstcUploadBlit"

        lock.lock()
        let takeMem = min(expectedCount, pendingUploads.count)
        let batchMem = Array(pendingUploads.prefix(takeMem))
        if takeMem > 0 { pendingUploads.removeFirst(takeMem) }

        // Retain ref-counted MmapRegion and FdHandle locally so munmap/close cannot race with openLibraryCache/remap!
        let mmapRegion = activeMmapRegion
        let activeBinHandle = binFdHandle

        var oldTextureToCopy: MTLTexture?
        var oldSliceCount = 0

        var resolvedMem: [(itemId: String, gpuSlot: Int, gpuInfo: L0SlotInfo, astcData: Data)] = []
        resolvedMem.reserveCapacity(batchMem.count)
        var deferredMem: [PendingTileUpload] = []

        for item in batchMem {
            if let gSlot = allocateGpuSlotLocked(
                itemId: item.itemId,
                diskSlot: item.info.slotIndex,
                currentFrame: currentFrame,
                oldTexToCopy: &oldTextureToCopy,
                oldSliceCount: &oldSliceCount
            ) {
                let gpuInfo = makeGpuAddressedSlotInfo(diskInfo: item.info, gpuSlot: gSlot)
                resolvedMem.append((item.itemId, gSlot, gpuInfo, item.astcMipData))
            } else {
                deferredMem.append(item)
            }
        }

        let remainBudget = expectedCount - takeMem
        var resolvedMmap: [(itemId: String, gpuSlot: Int, gpuInfo: L0SlotInfo, diskSlot: UInt32)] = []
        if remainBudget > 0 && !pendingMmapSlots.isEmpty {
            if pendingMmapSlots.count > remainBudget {
                pendingMmapSlots.sort { $0.priority < $1.priority }
            }
            resolvedMmap.reserveCapacity(min(remainBudget, pendingMmapSlots.count))
            var consumed = 0
            for item in pendingMmapSlots {
                // A fresh bake can win the slot in this or an earlier frame before its disk
                // write finishes. Discard the redundant read without spending the upload budget.
                if gpuSlotByItemId[item.itemId] == nil {
                    guard let gSlot = allocateGpuSlotLocked(
                        itemId: item.itemId,
                        diskSlot: item.info.slotIndex,
                        currentFrame: currentFrame,
                        oldTexToCopy: &oldTextureToCopy,
                        oldSliceCount: &oldSliceCount
                    ) else { break }
                    let gpuInfo = makeGpuAddressedSlotInfo(diskInfo: item.info, gpuSlot: gSlot)
                    resolvedMmap.append((item.itemId, gSlot, gpuInfo, item.info.slotIndex))
                }
                pendingMmapItemIds.remove(item.itemId)
                consumed += 1
                if resolvedMmap.count == remainBudget { break }
            }
            pendingMmapSlots.removeFirst(consumed)
            gpuPageInCount += resolvedMmap.count
        }

        if !deferredMem.isEmpty { pendingUploads.insert(contentsOf: deferredMem, at: 0) }
        resumeScanIfNeededLocked()

        guard let dstTex = self.arrayTexture, (!resolvedMem.isEmpty || !resolvedMmap.isEmpty || oldTextureToCopy != nil) else {
            lock.unlock()
            blit.endEncoding()
            return []
        }
        lock.unlock()

        if let oldTex = oldTextureToCopy, oldSliceCount > 0 {
            AtlasBlitHelper.copySlices(
                blit: blit,
                from: oldTex,
                to: dstTex,
                sliceCount: oldSliceCount,
                mipCount: mipCount,
                pageSize: pageSize,
                minMipDim: astcBlockSize
            )
        }

        let basePtr = stg.contents()
        let blockSz = astcBlockSize
        var committed: [(String, L0SlotInfo)] = []
        committed.reserveCapacity(resolvedMem.count + resolvedMmap.count)

        var cursor = 0
        @inline(__always)
        func copyMipsToBlit(itemId: String, gpuSlot: Int, info: L0SlotInfo, srcPtr: UnsafeRawPointer, srcLen: Int) {
            let slice = gpuSlot / tilesPerSlice
            guard slice < dstTex.arrayLength else { return }
            let inSlice = gpuSlot % tilesPerSlice
            let col = inSlice % tilesPerSide
            let row = inSlice / tilesPerSide
            var mipSrcOff = 0
            for mip in 0..<mipCount {
                let mipTileDim = cellPx >> mip
                let blocks = max(1, (mipTileDim + blockSz - 1) / blockSz)
                let mipByteCount = blocks * blocks * 16
                guard mipSrcOff + mipByteCount <= srcLen else { break }
                memcpy(basePtr.advanced(by: cursor), srcPtr.advanced(by: mipSrcOff), mipByteCount)
                let originX = (col * cellPx) >> mip
                let originY = (row * cellPx) >> mip
                let bytesPerRow = blocks * 16
                blit.copy(
                    from: stg,
                    sourceOffset: cursor,
                    sourceBytesPerRow: bytesPerRow,
                    sourceBytesPerImage: mipByteCount,
                    sourceSize: MTLSize(width: mipTileDim, height: mipTileDim, depth: 1),
                    to: dstTex,
                    destinationSlice: slice,
                    destinationLevel: mip,
                    destinationOrigin: MTLOrigin(x: originX, y: originY, z: 0)
                )
                cursor += mipByteCount
                mipSrcOff += mipByteCount
            }
            committed.append((itemId, info))
        }

        for item in resolvedMem {
            item.astcData.withUnsafeBytes { raw in
                guard let srcPtr = raw.baseAddress else { return }
                copyMipsToBlit(itemId: item.itemId, gpuSlot: item.gpuSlot, info: item.gpuInfo, srcPtr: srcPtr, srcLen: raw.count)
            }
        }

        var preadScratch: [UInt8]? = nil
        for item in resolvedMmap {
            let offset = Self.binHeaderBytes + Int(item.diskSlot) * tileAstcBytes
            if let region = mmapRegion, offset + tileAstcBytes <= region.length {
                copyMipsToBlit(
                    itemId: item.itemId,
                    gpuSlot: item.gpuSlot,
                    info: item.gpuInfo,
                    srcPtr: UnsafeRawPointer(region.ptr.advanced(by: offset)),
                    srcLen: tileAstcBytes
                )
            } else if let binHandle = activeBinHandle, binHandle.fd >= 0 {
                // Fallback pread for tiles freshly baked beyond initial mmap boundary before remap
                if preadScratch == nil { preadScratch = [UInt8](repeating: 0, count: tileAstcBytes) }
                let rd = preadScratch!.withUnsafeMutableBytes { raw in
                    pread(binHandle.fd, raw.baseAddress, tileAstcBytes, off_t(offset))
                }
                if rd == tileAstcBytes {
                    preadScratch!.withUnsafeBytes { raw in
                        if let ptr = raw.baseAddress {
                            copyMipsToBlit(itemId: item.itemId, gpuSlot: item.gpuSlot, info: item.gpuInfo, srcPtr: ptr, srcLen: tileAstcBytes)
                        }
                    }
                }
            }
        }

        blit.endEncoding()
        return committed
    }

    func flushAllPendingUploadsSync(commandQueue: MTLCommandQueue, maxWaitMs: Double = 4000) -> [(String, L0SlotInfo)] {
        var allCommitted: [(String, L0SlotInfo)] = []
        let start = CFAbsoluteTimeGetCurrent()
        var ring = 0
        while (CFAbsoluteTimeGetCurrent() - start) * 1000.0 < maxWaitMs {
            lock.lock()
            let hasPending = !pendingUploads.isEmpty || !pendingMmapSlots.isEmpty
            lock.unlock()
            if !hasPending { break }
            let batchCommitted: [(String, L0SlotInfo)]? = autoreleasepool {
                guard let cb = commandQueue.makeCommandBuffer() else { return nil }
                let c = encodePendingUploads(
                    commandBuffer: cb,
                    ringSlot: ring,
                    currentFrame: UInt64(ring + 10),
                    completedFrame: UInt64(ring + 10),
                    maxTilesPerFrame: 2048
                )
                cb.commit()
                cb.waitUntilCompleted()
                return c
            }
            guard let c = batchCommitted, !c.isEmpty else { break }
            allCommitted.append(contentsOf: c)
            ring += 1
        }
        return allCommitted
    }

    var tileCount: Int {
        lock.lock()
        let v = slotsByItemId.count
        lock.unlock()
        return v
    }

    var residentGpuTileCount: Int {
        lock.lock()
        let v = gpuSlotByItemId.count
        lock.unlock()
        return v
    }

    var hasPendingUploads: Bool {
        lock.lock()
        let v = !pendingUploads.isEmpty || !pendingMmapSlots.isEmpty
        lock.unlock()
        return v
    }

    var gpuBytes: Int {
        lock.withLock { arrayTexture?.allocatedSize ?? 0 }
    }
}

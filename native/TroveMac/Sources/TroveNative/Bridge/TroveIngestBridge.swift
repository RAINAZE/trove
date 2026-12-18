import CTroveFFI
import Darwin
import Foundation

/// Swift mirror of C `TroveIngestEventKind` (1..8 in `trove_ffi.h` / `ingest_ffi.rs`), named distinctly
/// to avoid lookup ambiguity with `CTroveFFI.TroveIngestEventKind`.
enum IngestEventKind: UInt32, Sendable {
    case libraryChanged = 1
    case httpCollect = 2
    case watchImport = 3
    case watchError = 4
    case importProgress = 5
    case importFinished = 6
    case httpStatus = 7
    case pairingPinIssued = 8
}

struct TroveIngestEvent: Sendable {
    let kindRaw: UInt32
    let libRev: UInt64
    let payloadJSON: String

    var kind: IngestEventKind? {
        IngestEventKind(rawValue: kindRaw)
    }

    func decodedPayloadDict() -> [String: Any]? {
        guard !payloadJSON.isEmpty,
              let data = payloadJSON.data(using: .utf8)
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

private final class CallbackBox<Input, Output>: @unchecked Sendable {
    private let handler: @Sendable (Input) -> Output

    init(handler: @escaping @Sendable (Input) -> Output) {
        self.handler = handler
    }

    func invoke(_ input: Input) -> Output {
        handler(input)
    }
}

private typealias IngestEventCallbackBox = CallbackBox<TroveIngestEvent, Void>
private typealias SemanticBridgeCallbackBox = CallbackBox<String, String?>

/// C-ABI callback trampoline: synchronously copies `payload_json_utf8` into a Swift `String`
/// before returning control to Rust, then forwards the owned value type.
private let troveIngestEventTrampoline: @convention(c) (
    UnsafeMutableRawPointer?,
    UInt32,
    UInt64,
    UnsafePointer<CChar>?
) -> Void = { userData, eventKind, libRev, payloadPtr in
    guard let userData else { return }
    let payload = payloadPtr.map { String(cString: $0) } ?? ""
    let event = TroveIngestEvent(kindRaw: eventKind, libRev: libRev, payloadJSON: payload)
    Unmanaged<IngestEventCallbackBox>.fromOpaque(userData).takeUnretainedValue().invoke(event)
}

/// C-ABI semantic bridge trampoline called from Rust loopback HTTP worker threads.
/// Returns a `strdup`-allocated UTF-8 JSON C string which Rust frees with `libc::free`.
private let troveSemanticBridgeTrampoline: @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? = { userData, reqPtr in
    guard let userData else { return nil }
    let reqJSON = reqPtr.map { String(cString: $0) } ?? "{}"
    guard let respJSON = Unmanaged<SemanticBridgeCallbackBox>
        .fromOpaque(userData)
        .takeUnretainedValue()
        .invoke(reqJSON)
    else { return nil }
    return respJSON.withCString { strdup($0) }
}

/// Thread-safe drain guard for C-ABI opaque pointers whose `*_free` joins Rust worker threads.
/// Tracks in-flight calls via `NSCondition` so `drainForClose` waits until all active calls exit
/// before returning the raw pointer for destruction, making `close()` idempotent and race-free.
final class TrackedFFIPointer: @unchecked Sendable {
    private let cond = NSCondition()
    private var ptr: OpaquePointer?
    private var inFlightCalls: Int = 0
    private var isClosing: Bool = false

    init(_ ptr: OpaquePointer) {
        self.ptr = ptr
    }

    func withActivePtr<R>(_ body: (OpaquePointer) -> R) -> R? {
        cond.lock()
        guard let p = ptr, !isClosing else {
            cond.unlock()
            return nil
        }
        inFlightCalls += 1
        cond.unlock()

        defer {
            cond.lock()
            inFlightCalls -= 1
            if inFlightCalls == 0 && isClosing {
                cond.broadcast()
            }
            cond.unlock()
        }
        return body(p)
    }

    /// Synchronously executes `body` while holding the internal condition lock (for associated retained state).
    func withLock<R>(_ body: (_ isClosing: Bool) -> R) -> R {
        cond.lock()
        defer { cond.unlock() }
        return body(isClosing)
    }

    /// Marks closing, waits for all in-flight calls to finish, clears the stored pointer, and runs `extractState`
    /// under the lock before returning the drained pointer (or `nil` if already closed).
    func drainForClose<State>(_ extractState: () -> State) -> (OpaquePointer, State)? {
        cond.lock()
        if isClosing || ptr == nil {
            cond.unlock()
            return nil
        }
        isClosing = true
        while inFlightCalls > 0 {
            cond.wait()
        }
        let rawPtr = ptr!
        ptr = nil
        let state = extractState()
        cond.unlock()
        return (rawPtr, state)
    }
}

/// Thread-safe, leak-free wrapper around Rust `TroveIngestRuntime`.
/// Guarantees that `trove_ingest_runtime_free` stops & joins all worker threads
/// before releasing the retained C callback context or bound library handle.
final class TroveIngestRuntimeHandle: @unchecked Sendable {
    private let handle: TrackedFFIPointer
    private let semanticBridgeLock = NSLock()
    private var callbackBoxRaw: UnsafeMutableRawPointer?
    private var semanticBridgeBoxRaw: UnsafeMutableRawPointer?
    private var boundLibrary: TroveLibraryHandle?

    let stateDir: String

    init?(stateDir: String, onEvent: @escaping @Sendable (TroveIngestEvent) -> Void) {
        let rawBox = Unmanaged.passRetained(IngestEventCallbackBox(handler: onEvent)).toOpaque()
        let rawPtr: OpaquePointer? = stateDir.withCString { dirPtr in
            trove_ingest_runtime_create(dirPtr, troveIngestEventTrampoline, rawBox)
        }
        guard let valid = rawPtr else {
            Unmanaged<IngestEventCallbackBox>.fromOpaque(rawBox).release()
            return nil
        }
        self.handle = TrackedFFIPointer(valid)
        self.callbackBoxRaw = rawBox
        self.stateDir = stateDir
    }

    deinit {
        close()
    }

    /// Synchronously unbinds library, stops HTTP/Watch threads, joins via `trove_ingest_runtime_free`,
    /// and releases the callback box. Safe to call multiple times.
    func close() {
        guard let (rawPtr, boxes) = handle.drainForClose({ () -> (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) in
            let b = (self.callbackBoxRaw, self.semanticBridgeBoxRaw)
            self.callbackBoxRaw = nil
            self.semanticBridgeBoxRaw = nil
            return b
        }) else { return }

        _ = trove_ingest_set_semantic_bridge(rawPtr, nil, nil)
        _ = trove_ingest_bind_library(rawPtr, nil, nil)
        trove_ingest_http_stop(rawPtr)
        trove_ingest_runtime_free(rawPtr)

        handle.withLock { _ in boundLibrary = nil }
        if let rawSemanticBox = boxes.1 {
            Unmanaged<SemanticBridgeCallbackBox>.fromOpaque(rawSemanticBox).release()
        }
        if let rawBox = boxes.0 {
            Unmanaged<IngestEventCallbackBox>.fromOpaque(rawBox).release()
        }
    }

    /// Registers or clears the local `/api/ai/semantic-search` bridge callback.
    /// Serialized under `semanticBridgeLock` and swapped strictly inside `withActivePtr` (while
    /// `inFlightCalls > 0`, preventing `drainForClose` from tearing down concurrently), releasing any
    /// previous retained callback box only after Rust's `RwLock` write lock returns.
    @discardableResult
    func setSemanticBridge(_ handler: (@Sendable (String) -> String?)?) -> Bool {
        semanticBridgeLock.lock()
        defer { semanticBridgeLock.unlock() }

        let newRawBox = handler.map { Unmanaged.passRetained(SemanticBridgeCallbackBox(handler: $0)).toOpaque() }
        var oldBoxToRelease: UnsafeMutableRawPointer?

        let ok = handle.withActivePtr { p -> Bool in
            let installed = newRawBox.map { trove_ingest_set_semantic_bridge(p, troveSemanticBridgeTrampoline, $0) }
                ?? trove_ingest_set_semantic_bridge(p, nil, nil)
            if installed {
                oldBoxToRelease = handle.withLock { _ in
                    let old = semanticBridgeBoxRaw
                    semanticBridgeBoxRaw = newRawBox
                    return old
                }
            }
            return installed
        } ?? false

        if ok {
            oldBoxToRelease.map { Unmanaged<SemanticBridgeCallbackBox>.fromOpaque($0).release() }
        } else {
            newRawBox.map { Unmanaged<SemanticBridgeCallbackBox>.fromOpaque($0).release() }
        }
        return ok
    }

    @discardableResult
    func bindLibrary(_ lib: TroveLibraryHandle?, journalDir: String?) -> Bool {
        let ok = handle.withActivePtr { p in
            FFIJSON.withOptionalCString(journalDir) { trove_ingest_bind_library(p, lib?.ptr, $0) }
        } ?? false
        if ok {
            handle.withLock { closing in
                if !closing { boundLibrary = lib }
            }
        }
        return ok
    }

    @discardableResult
    func startHTTP(preferredPort: UInt16, fallbackSpan: UInt16 = 9, authToken: String? = nil) -> Bool {
        handle.withActivePtr { p in
            FFIJSON.withOptionalCString(authToken) { trove_ingest_http_start(p, preferredPort, fallbackSpan, $0) }
        } ?? false
    }

    func stopHTTP() {
        _ = handle.withActivePtr { trove_ingest_http_stop($0) }
    }

    @discardableResult
    func setHTTPToken(_ token: String?) -> Bool {
        handle.withActivePtr { p in
            FFIJSON.withOptionalCString(token) { trove_ingest_http_set_token(p, $0) }
        } ?? false
    }

    func statusJSON() -> String? {
        handle.withActivePtr { FFIJSON.takeString(trove_ingest_status_json($0)) }.flatMap { $0 }
    }

    func statusDict() -> [String: Any]? {
        handle.withActivePtr { FFIJSON.decodeDict(trove_ingest_status_json($0)) }.flatMap { $0 }
    }

    func collect(requestJSON: String) -> [String: Any]? {
        handle.withActivePtr { p in
            requestJSON.withCString { FFIJSON.decodeDict(trove_ingest_collect_json(p, $0)) }
        }.flatMap { $0 }
    }

    func collect(request: [String: Any]) -> [String: Any]? {
        guard let jsonStr = FFIJSON.encode(request, context: "ingest.collect") else { return nil }
        return collect(requestJSON: jsonStr)
    }

    func configureWatch(configJSON: String?) -> [String: Any]? {
        handle.withActivePtr { p in
            FFIJSON.withOptionalCString(configJSON) { FFIJSON.decodeDict(trove_watch_configure_json(p, $0)) }
        }.flatMap { $0 }
    }

    func configureWatch(config: [String: Any]?) -> [String: Any]? {
        guard let config else { return configureWatch(configJSON: nil) }
        guard let jsonStr = FFIJSON.encode(config, context: "watch.configure") else { return nil }
        return configureWatch(configJSON: jsonStr)
    }

    @discardableResult
    func watchScanNow() -> Bool {
        handle.withActivePtr { trove_watch_scan_now($0) } ?? false
    }
}

/// Thread-safe, leak-free wrapper around Rust `TroveImportJob`.
/// Retains the bound `TroveLibraryHandle` and C callback context until `trove_import_job_free` joins.
final class TroveImportJobHandle: @unchecked Sendable {
    private let handle: TrackedFFIPointer
    private var callbackBoxRaw: UnsafeMutableRawPointer?
    private var retainedLibrary: TroveLibraryHandle?

    init?(
        library: TroveLibraryHandle,
        requestJSON: String,
        journalDir: String?,
        onEvent: @escaping @Sendable (TroveIngestEvent) -> Void
    ) {
        let rawBox = Unmanaged.passRetained(IngestEventCallbackBox(handler: onEvent)).toOpaque()
        let rawPtr: OpaquePointer? = requestJSON.withCString { rPtr in
            FFIJSON.withOptionalCString(journalDir) { jPtr in
                trove_import_start_json(library.ptr, rPtr, jPtr, troveIngestEventTrampoline, rawBox)
            }
        }
        guard let valid = rawPtr else {
            Unmanaged<IngestEventCallbackBox>.fromOpaque(rawBox).release()
            return nil
        }
        self.handle = TrackedFFIPointer(valid)
        self.callbackBoxRaw = rawBox
        self.retainedLibrary = library
    }

    convenience init?(
        library: TroveLibraryHandle,
        request: [String: Any],
        journalDir: String?,
        onEvent: @escaping @Sendable (TroveIngestEvent) -> Void
    ) {
        guard let jsonStr = FFIJSON.encode(request, context: "import.start") else { return nil }
        self.init(library: library, requestJSON: jsonStr, journalDir: journalDir, onEvent: onEvent)
    }

    deinit {
        close()
    }

    func cancel() {
        _ = handle.withActivePtr { trove_import_cancel($0) }
    }

    func statusDict() -> [String: Any]? {
        handle.withActivePtr { FFIJSON.decodeDict(trove_import_status_json($0)) }.flatMap { $0 }
    }

    /// Cancels/joins the Rust import worker thread via `trove_import_job_free`,
    /// then releases the library and callback box. Safe to call multiple times.
    func close() {
        guard let (rawPtr, rawBox) = handle.drainForClose({ () -> UnsafeMutableRawPointer? in
            let b = self.callbackBoxRaw
            self.callbackBoxRaw = nil
            return b
        }) else { return }

        trove_import_job_free(rawPtr)
        handle.withLock { _ in retainedLibrary = nil }
        rawBox.map { Unmanaged<IngestEventCallbackBox>.fromOpaque($0).release() }
    }
}

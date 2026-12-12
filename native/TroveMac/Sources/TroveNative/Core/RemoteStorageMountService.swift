import AppKit
import CryptoKit
import Foundation
import Network
import Security

/// Remote cold-source storage mount kinds backed by Rust `trove_store::StorageProvider`.
enum RemoteMountKind: String, Codable, CaseIterable, Sendable {
    case googleDrive = "google_drive"
    case smbNas = "smb_nas"
    case webDav = "webdav"

    var displayLabel: String {
        switch self {
        case .googleDrive: return "Google Drive"
        case .smbNas: return "NAS (SMB/NFS)"
        case .webDav: return "WebDAV"
        }
    }

    var systemImage: String {
        switch self {
        case .googleDrive: return "externaldrive.badge.icloud"
        case .smbNas: return "server.rack"
        case .webDav: return "network"
        }
    }
}

/// Persisted remote cold-source mount record (stored strictly in local `STATE_DIR`,
/// never on SMB/NFS/cloud directories).
struct RemoteStorageMountRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var kind: RemoteMountKind
    var displayName: String
    /// Local mount path (SMB), WebDAV base URL, or Google Drive folder ID (`root` or ID).
    var endpoint: String
    /// Optional sub-prefix or Drive folder ID.
    var rootPrefix: String
    var readOnly: Bool
    var createdAtMs: Int64
}

/// Persisted Google Drive OAuth session stored securely in macOS Keychain (never in Git/library).
struct GoogleDriveOAuthSession: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String
    var clientId: String
    var userEmail: String
    var displayName: String
    var expiresAtEpoch: Double

    var isExpired: Bool {
        expiresAtEpoch > 0 && Date().timeIntervalSince1970 >= (expiresAtEpoch - 60)
    }
}

/// Local storage mount registry + macOS Keychain OAuth 2.0 PKCE client for Google Drive.
enum RemoteStorageMountStore {
    private static let keychainService = "com.trove.native.gdrive.oauth"
    private static let keychainAccount = "default"

    static func mountsFileURL() -> URL {
        TrovePaths.appSupportDir().appendingPathComponent("remote-storage-mounts.json")
    }

    static func loadMounts() -> [RemoteStorageMountRecord] {
        let url = mountsFileURL()
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([RemoteStorageMountRecord].self, from: data)
        else {
            return []
        }
        return decoded
    }

    @discardableResult
    static func saveMounts(_ mounts: [RemoteStorageMountRecord]) -> Bool {
        let url = mountsFileURL()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(mounts) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Keychain OAuth Session Persistence

    static func loadGoogleDriveSession() -> GoogleDriveOAuthSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(GoogleDriveOAuthSession.self, from: data)
    }

    @discardableResult
    static func saveGoogleDriveSession(_ session: GoogleDriveOAuthSession) -> Bool {
        guard let data = try? JSONEncoder().encode(session) else { return false }
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(baseQuery as CFDictionary)
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    static func clearGoogleDriveSession() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Zero-dependency OAuth 2.0 PKCE browser sign-in & connectivity prober for Google Drive / WebDAV / SMB.
enum RemoteStorageConnectivity {
    enum AuthError: LocalizedError {
        case missingClientId
        case loopbackListenerFailed(String)
        case stateMismatch
        case tokenExchangeFailed(String)
        case probeFailed(String)

        var errorDescription: String? {
            switch self {
            case .missingClientId:
                return "请先填写 Google OAuth Desktop Client ID（或直接粘贴测试用 Access Token）。"
            case .loopbackListenerFailed(let msg):
                return "本地 OAuth 回调端口启动失败：\(msg)"
            case .stateMismatch:
                return "OAuth state 校验失败，请重试登录。"
            case .tokenExchangeFailed(let msg):
                return "换取 Google OAuth Token 失败：\(msg)"
            case .probeFailed(let msg):
                return msg
            }
        }
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomURLSafeString(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URLEncode(Data(bytes))
    }

    /// Launches the system browser for Google OAuth 2.0 PKCE loopback authorization, exchanges
    /// the code for tokens, verifies the signed-in Google account, and persists to Keychain.
    static func signInGoogleDriveWithBrowser(
        clientId: String,
        clientSecret: String = ""
    ) async throws -> GoogleDriveOAuthSession {
        let trimmedId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { throw AuthError.missingClientId }

        let verifier = randomURLSafeString(byteCount: 48)
        let challenge = base64URLEncode(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = randomURLSafeString(byteCount: 16)

        let (port, codeFuture) = try startLoopbackOAuthReceiver(expectedState: state)
        let redirectURI = "http://127.0.0.1:\(port)/oauth/callback"

        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: trimmedId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(
                name: "scope",
                value: "https://www.googleapis.com/auth/drive.readonly https://www.googleapis.com/auth/userinfo.email"
            ),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
        ]
        if let authURL = comps.url {
            await MainActor.run {
                _ = NSWorkspace.shared.open(authURL)
            }
        }

        let authCode = try await codeFuture.value

        // Exchange authorization code for OAuth tokens
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var formItems: [(String, String)] = [
            ("client_id", trimmedId),
            ("code", authCode),
            ("code_verifier", verifier),
            ("grant_type", "authorization_code"),
            ("redirect_uri", redirectURI),
        ]
        let trimmedSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSecret.isEmpty {
            formItems.append(("client_secret", trimmedSecret))
        }
        var formComps = URLComponents()
        formComps.queryItems = formItems.map { URLQueryItem(name: $0.0, value: $0.1) }
        req.httpBody = formComps.percentEncodedQuery?.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String,
              !accessToken.isEmpty
        else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
            throw AuthError.tokenExchangeFailed(msg)
        }
        let refreshToken = (json["refresh_token"] as? String) ?? ""
        let expiresIn = (json["expires_in"] as? Double) ?? 3600.0
        let profile = try await probeGoogleDrive(accessToken: accessToken)

        let session = GoogleDriveOAuthSession(
            accessToken: accessToken,
            refreshToken: refreshToken,
            clientId: trimmedId,
            userEmail: profile.email,
            displayName: profile.displayName,
            expiresAtEpoch: Date().timeIntervalSince1970 + expiresIn
        )
        _ = RemoteStorageMountStore.saveGoogleDriveSession(session)
        return session
    }

    private final class LoopbackOAuthBox: @unchecked Sendable {
        let lock = NSLock()
        var boundPort: UInt16 = 0
        var startError: Error? = nil
        var resolved: Bool = false
        var continuation: CheckedContinuation<String, Error>? = nil
        var pendingResult: Result<String, Error>? = nil

        func resolve(_ result: Result<String, Error>, listener: NWListener) {
            lock.lock()
            guard !resolved else {
                lock.unlock()
                return
            }
            resolved = true
            let cont = continuation
            continuation = nil
            if cont == nil {
                pendingResult = result
            }
            lock.unlock()
            listener.cancel()
            if let cont {
                switch result {
                case .success(let code): cont.resume(returning: code)
                case .failure(let err): cont.resume(throwing: err)
                }
            }
        }

        func attachContinuation(_ cont: CheckedContinuation<String, Error>) {
            lock.lock()
            if let already = pendingResult {
                pendingResult = nil
                lock.unlock()
                switch already {
                case .success(let code): cont.resume(returning: code)
                case .failure(let err): cont.resume(throwing: err)
                }
                return
            }
            if resolved {
                lock.unlock()
                cont.resume(throwing: AuthError.loopbackListenerFailed("回调已提前结束"))
                return
            }
            continuation = cont
            lock.unlock()
        }
    }

    private static func startLoopbackOAuthReceiver(
        expectedState: String
    ) throws -> (port: UInt16, task: Task<String, Error>) {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener: NWListener
        do {
            listener = try NWListener(using: params)
        } catch {
            throw AuthError.loopbackListenerFailed(error.localizedDescription)
        }

        let readySem = DispatchSemaphore(value: 0)
        let box = LoopbackOAuthBox()

        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                box.lock.lock()
                box.boundPort = listener.port?.rawValue ?? 0
                box.lock.unlock()
                readySem.signal()
            case .failed(let err):
                box.lock.lock()
                box.startError = err
                box.lock.unlock()
                readySem.signal()
                box.resolve(.failure(err), listener: listener)
            default:
                break
            }
        }

        listener.newConnectionHandler = { conn in
            conn.start(queue: DispatchQueue.global(qos: .userInitiated))
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let firstLine = raw.split(separator: "\r\n").first.map(String.init) ?? ""
                let pathPart = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let comps = URLComponents(string: "http://127.0.0.1\(pathPart)")
                let queryItems = comps?.queryItems ?? []
                let code = queryItems.first(where: { $0.name == "code" })?.value
                let state = queryItems.first(where: { $0.name == "state" })?.value
                let errParam = queryItems.first(where: { $0.name == "error" })?.value

                if let code, !code.isEmpty, state == expectedState {
                    let html = "<html><body style='font-family:-apple-system;padding:32px'><h2>Trove Google Drive 授权成功</h2><p>可以关闭此页面并返回 Trove。</p></body></html>"
                    let httpResp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n\(html)"
                    conn.send(content: Data(httpResp.utf8), completion: .contentProcessed { _ in
                        conn.cancel()
                        box.resolve(.success(code), listener: listener)
                    })
                } else {
                    let reason = errParam ?? "state_mismatch"
                    let html = "<html><body style='font-family:-apple-system;padding:32px'><h2>授权未完成</h2><p>\(reason)</p></body></html>"
                    let httpResp = "HTTP/1.1 400 Bad Request\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n\(html)"
                    conn.send(content: Data(httpResp.utf8), completion: .contentProcessed { _ in
                        conn.cancel()
                        box.resolve(.failure(AuthError.stateMismatch), listener: listener)
                    })
                }
            }
        }

        listener.start(queue: DispatchQueue.global(qos: .userInitiated))
        _ = readySem.wait(timeout: .now() + 3.0)
        box.lock.lock()
        let err = box.startError
        let port = box.boundPort
        box.lock.unlock()
        if let err {
            throw AuthError.loopbackListenerFailed(err.localizedDescription)
        }
        guard port > 0 else {
            listener.cancel()
            throw AuthError.loopbackListenerFailed("未能分配本地回调端口")
        }

        let task = Task<String, Error> {
            try await withCheckedThrowingContinuation { cont in
                box.attachContinuation(cont)
            }
        }
        return (port, task)
    }

    static func probeGoogleDrive(accessToken: String) async throws -> (email: String, displayName: String) {
        let token = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw AuthError.probeFailed("Access Token 为空") }
        var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(emailAddress,displayName)")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 12
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let user = json["user"] as? [String: Any],
              let email = user["emailAddress"] as? String
        else {
            throw AuthError.probeFailed("Google Drive 验证失败（HTTP \(code)）")
        }
        let name = (user["displayName"] as? String) ?? email
        return (email: email, displayName: name)
    }

    static func probeWebDAV(baseURL: String, authHeader: String) async throws -> String {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else {
            throw AuthError.probeFailed("无效的 WebDAV 地址")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "OPTIONS"
        req.timeoutInterval = 10
        let auth = authHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        if !auth.isEmpty {
            req.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        let (_, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<400).contains(code) else {
            throw AuthError.probeFailed("WebDAV 响应异常（HTTP \(code)）")
        }
        return "WebDAV 连接正常（HTTP \(code)）"
    }

    static func probeRemoteWorker(baseURL: String, token: String) async throws -> String {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(trimmed)/v1/health") else {
            throw AuthError.probeFailed("无效的算力机地址")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        let tok = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tok.isEmpty {
            req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw AuthError.probeFailed("算力机探测失败（HTTP \(code)）")
        }
        let ver = (json["version"] as? String) ?? "unknown"
        let models = (json["models"] as? [String])?.joined(separator: ", ") ?? ""
        let qDepth = (json["queueDepth"] as? Int) ?? 0
        return "在线（\(ver) · 队列 \(qDepth)\(models.isEmpty ? "" : " · \(models)")）"
    }
}

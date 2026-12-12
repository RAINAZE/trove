import AppKit
import Foundation
import SwiftUI

// MARK: - Remote Cold-Source Storage Mount Section (Google Drive / NAS SMB / WebDAV)

struct RemoteStorageMountSettingsSection: View {
    @ViewState private var gdriveSession: GoogleDriveOAuthSession? = RemoteStorageMountStore.loadGoogleDriveSession()
    @ViewState private var mounts: [RemoteStorageMountRecord] = RemoteStorageMountStore.loadMounts()

    @ViewState private var oauthClientId: String = ""
    @ViewState private var manualAccessToken: String = ""
    @ViewState private var showManualTokenInput: Bool = false
    @ViewState private var gdriveFolderId: String = "root"
    @ViewState private var gdriveMountName: String = "Google Drive"

    @ViewState private var smbMountPath: String = ""
    @ViewState private var smbMountName: String = "局域网 NAS"
    @ViewState private var webDavURL: String = ""
    @ViewState private var webDavAuth: String = ""
    @ViewState private var webDavName: String = "WebDAV NAS"

    @ViewState private var isWorking: Bool = false
    @ViewState private var statusMessage: String? = nil
    @ViewState private var statusIsError: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            googleDriveAuthSection
            remoteMountsSection
        }
    }

    private var googleDriveAuthSection: some View {
        TroveSettingsSection(
            TroveL10n.t("remote.storage.gdrive.section", fallback: "Google Drive 登录与云盘冷源挂载")
        ) {
            TroveSettingsRow(
                TroveL10n.t("remote.storage.gdrive.account_row", fallback: "Google Drive 账号")
            ) {
                HStack(spacing: 8) {
                    if let session = gdriveSession {
                        AIStatusBadge(
                            session.userEmail,
                            style: session.isExpired ? .warning : .active
                        )
                        TroveGlassPillButton(
                            title: TroveL10n.t("remote.storage.gdrive.verify", fallback: "测试连接"),
                            style: .subtle,
                            compact: true
                        ) {
                            verifyCurrentGoogleDriveSession()
                        }
                        TroveGlassPillButton(
                            title: TroveL10n.t("remote.storage.gdrive.signout", fallback: "退出登录"),
                            style: .subtle,
                            compact: true
                        ) {
                            RemoteStorageMountStore.clearGoogleDriveSession()
                            gdriveSession = nil
                            setStatus(
                                TroveL10n.t("remote.storage.gdrive.signed_out", fallback: "已退出 Google Drive 并清除钥匙串凭据"),
                                isError: false
                            )
                        }
                    } else {
                        AIStatusBadge(
                            TroveL10n.t("remote.storage.gdrive.not_connected", fallback: "未连接"),
                            style: .neutral
                        )
                    }
                }
            }

            if gdriveSession == nil {
                TroveSettingsRowDivider()
                TroveSettingsRow(
                    TroveL10n.t("remote.storage.gdrive.client_id", fallback: "OAuth Client ID")
                ) {
                    HStack(spacing: 8) {
                        TextField("xxxx.apps.googleusercontent.com", text: $oauthClientId)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 240)
                        TroveGlassPillButton(
                            title: TroveL10n.t("remote.storage.gdrive.signin_browser", fallback: "浏览器登录授权"),
                            style: .accent,
                            compact: true
                        ) {
                            signInWithBrowser()
                        }
                        .disabled(isWorking)
                    }
                }

                TroveSettingsRowDivider()
                TroveSettingsRow(
                    TroveL10n.t("remote.storage.gdrive.manual_token_toggle", fallback: "直接粘贴 OAuth Token")
                ) {
                    Toggle("", isOn: $showManualTokenInput)
                        .labelsHidden()
                }

                if showManualTokenInput {
                    TroveSettingsRowDivider()
                    TroveSettingsRow(
                        TroveL10n.t("remote.storage.gdrive.access_token", fallback: "Access Token")
                    ) {
                        HStack(spacing: 8) {
                            SecureField("ya29....", text: $manualAccessToken)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 220)
                            TroveGlassPillButton(
                                title: TroveL10n.t("remote.storage.gdrive.connect_token", fallback: "验证并保存"),
                                style: .subtle,
                                compact: true
                            ) {
                                connectWithManualToken()
                            }
                            .disabled(isWorking)
                        }
                    }
                }
            } else {
                TroveSettingsRowDivider()
                TroveSettingsRow(
                    TroveL10n.t("remote.storage.gdrive.mount_folder", fallback: "挂载云盘文件夹")
                ) {
                    HStack(spacing: 8) {
                        TextField(
                            TroveL10n.t("remote.storage.gdrive.mount_name_ph", fallback: "显示名称"),
                            text: $gdriveMountName
                        )
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)

                        TextField("root / Folder ID", text: $gdriveFolderId)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 130)

                        TroveGlassPillButton(
                            title: TroveL10n.t("remote.storage.action.mount", fallback: "挂载冷源"),
                            style: .accent,
                            compact: true
                        ) {
                            addMount(
                                kind: .googleDrive,
                                name: gdriveMountName.isEmpty ? "Google Drive" : gdriveMountName,
                                endpoint: gdriveFolderId.isEmpty ? "root" : gdriveFolderId,
                                prefix: ""
                            )
                        }
                    }
                }
            }

            if let msg = statusMessage {
                TroveSettingsRowDivider()
                HStack(spacing: 6) {
                    Image(systemName: statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(statusIsError ? Color.orange : Color.green)
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(statusIsError ? Color.orange : Color.secondary)
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var remoteMountsSection: some View {
        TroveSettingsSection(
            TroveL10n.t("remote.storage.nas.section", fallback: "局域网 NAS（SMB / WebDAV）与已挂载冷源")
        ) {
            TroveSettingsRow(
                TroveL10n.t("remote.storage.smb.row", fallback: "SMB / NFS 挂载卷")
            ) {
                HStack(spacing: 8) {
                    TextField("/Volumes/U盘", text: $smbMountPath)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 165)
                    TroveGlassPillButton(
                        title: TroveL10n.t("remote.storage.smb.choose", fallback: "选择卷…"),
                        style: .subtle,
                        compact: true
                    ) {
                        chooseSMBFolder()
                    }
                    TroveGlassPillButton(
                        title: TroveL10n.t("remote.storage.action.mount", fallback: "挂载冷源"),
                        style: .subtle,
                        compact: true
                    ) {
                        let p = smbMountPath.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !p.isEmpty else {
                            setStatus("请先选择或填写已挂载的 SMB/NAS 目录路径", isError: true)
                            return
                        }
                        let label = URL(fileURLWithPath: p).lastPathComponent
                        addMount(
                            kind: .smbNas,
                            name: label.isEmpty ? smbMountName : label,
                            endpoint: p,
                            prefix: ""
                        )
                    }
                }
            }

            TroveSettingsRowDivider()
            TroveSettingsRow(
                TroveL10n.t("remote.storage.webdav.row", fallback: "WebDAV 端点")
            ) {
                HStack(spacing: 8) {
                    TextField("http://nas.local:5005/dav", text: $webDavURL)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 185)
                    SecureField("Basic ...", text: $webDavAuth)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                    TroveGlassPillButton(
                        title: TroveL10n.t("remote.storage.action.mount", fallback: "挂载冷源"),
                        style: .subtle,
                        compact: true
                    ) {
                        mountWebDAV()
                    }
                    .disabled(isWorking)
                }
            }

            TroveSettingsRowDivider()
            Text(
                TroveL10n.t(
                    "remote.storage.local_index_note",
                    fallback: "架构守卫：SQLite 索引、向量库与缩略图缓存严守本机高速盘，所有 NAS / Google Drive 仅作冷源流式读取。"
                )
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            if !mounts.isEmpty {
                TroveSettingsRowDivider()
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(mounts) { m in
                        HStack(spacing: 8) {
                            Image(systemName: m.kind.systemImage)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(m.displayName) · \(m.kind.displayLabel)")
                                    .font(.caption.weight(.medium))
                                Text(m.endpoint)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            TroveGlassPillButton(
                                title: TroveL10n.t("remote.storage.action.remove", fallback: "移除"),
                                style: .subtle,
                                compact: true
                            ) {
                                mounts.removeAll { $0.id == m.id }
                                _ = RemoteStorageMountStore.saveMounts(mounts)
                            }
                        }
                    }
                }
            }
        }
    }

    private func setStatus(_ msg: String, isError: Bool) {
        statusMessage = msg
        statusIsError = isError
    }

    private func signInWithBrowser() {
        isWorking = true
        let cid = oauthClientId
        Task {
            do {
                let session = try await RemoteStorageConnectivity.signInGoogleDriveWithBrowser(clientId: cid)
                await MainActor.run {
                    self.gdriveSession = session
                    self.isWorking = false
                    self.setStatus("已登录 Google Drive：\(session.userEmail)", isError: false)
                }
            } catch {
                await MainActor.run {
                    self.isWorking = false
                    self.setStatus(error.localizedDescription, isError: true)
                }
            }
        }
    }

    private func connectWithManualToken() {
        isWorking = true
        let tok = manualAccessToken
        Task {
            do {
                let prof = try await RemoteStorageConnectivity.probeGoogleDrive(accessToken: tok)
                let session = GoogleDriveOAuthSession(
                    accessToken: tok.trimmingCharacters(in: .whitespacesAndNewlines),
                    refreshToken: "",
                    clientId: oauthClientId.trimmingCharacters(in: .whitespacesAndNewlines),
                    userEmail: prof.email,
                    displayName: prof.displayName,
                    expiresAtEpoch: Date().timeIntervalSince1970 + 3600
                )
                _ = RemoteStorageMountStore.saveGoogleDriveSession(session)
                await MainActor.run {
                    self.gdriveSession = session
                    self.manualAccessToken = ""
                    self.isWorking = false
                    self.setStatus("Google Drive 凭据已验证并存入钥匙串：\(prof.email)", isError: false)
                }
            } catch {
                await MainActor.run {
                    self.isWorking = false
                    self.setStatus(error.localizedDescription, isError: true)
                }
            }
        }
    }

    private func verifyCurrentGoogleDriveSession() {
        guard let session = gdriveSession else { return }
        isWorking = true
        Task {
            do {
                let prof = try await RemoteStorageConnectivity.probeGoogleDrive(accessToken: session.accessToken)
                await MainActor.run {
                    self.isWorking = false
                    self.setStatus("Google Drive 连接正常：\(prof.email)", isError: false)
                }
            } catch {
                await MainActor.run {
                    self.isWorking = false
                    self.setStatus(error.localizedDescription, isError: true)
                }
            }
        }
    }

    private func chooseSMBFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url {
            smbMountPath = url.path
            smbMountName = url.lastPathComponent
        }
    }

    private func mountWebDAV() {
        let urlStr = webDavURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !urlStr.isEmpty else {
            setStatus("请先填写 WebDAV 端点地址", isError: true)
            return
        }
        isWorking = true
        let auth = webDavAuth
        Task {
            do {
                let okMsg = try await RemoteStorageConnectivity.probeWebDAV(baseURL: urlStr, authHeader: auth)
                await MainActor.run {
                    self.isWorking = false
                    self.addMount(kind: .webDav, name: self.webDavName, endpoint: urlStr, prefix: "")
                    self.setStatus(okMsg, isError: false)
                }
            } catch {
                await MainActor.run {
                    self.isWorking = false
                    self.setStatus(error.localizedDescription, isError: true)
                }
            }
        }
    }

    private func addMount(kind: RemoteMountKind, name: String, endpoint: String, prefix: String) {
        let rec = RemoteStorageMountRecord(
            id: UUID().uuidString.lowercased(),
            kind: kind,
            displayName: name,
            endpoint: endpoint,
            rootPrefix: prefix,
            readOnly: true,
            createdAtMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
        mounts.append(rec)
        _ = RemoteStorageMountStore.saveMounts(mounts)
        setStatus("已添加冷源挂载：\(name)", isError: false)
    }
}

// MARK: - Remote GPU Worker (Colab L4 / LAN Worker) Settings Section

struct RemoteGPUWorkerSettingsSection: View {
    @ObservedObject var appState: AppState
    @ViewState private var settings: RemoteWorkerSettings = RemoteWorkerSettings.load()
    @ViewState private var probeStatus: String? = nil
    @ViewState private var probeIsError: Bool = false
    @ViewState private var isProbing: Bool = false
    @ViewState private var showWorkbench: Bool = false

    var body: some View {
        TroveSettingsSection(
            TroveL10n.t("remote.worker.section", fallback: "外置独显算力机（Colab L4 / 局域网 Worker）")
        ) {
            TroveSettingsRow(
                TroveL10n.t("remote.worker.mode_row", fallback: "推理调度模式")
            ) {
                Picker("", selection: $settings.mode) {
                    Text(TroveL10n.t("remote.worker.mode.lan", fallback: "Colab L4 / 局域网算力机"))
                        .tag(RemoteWorkerMode.lanWorker)
                    Text(TroveL10n.t("remote.worker.mode.cloud", fallback: "云端 API"))
                        .tag(RemoteWorkerMode.cloudApi)
                    Text(TroveL10n.t("remote.worker.mode.disabled", fallback: "关闭自动推理"))
                        .tag(RemoteWorkerMode.disabled)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 210)
            }

            if settings.mode != .disabled {
                TroveSettingsRowDivider()
                TroveSettingsRow(
                    TroveL10n.t("remote.worker.url_row", fallback: "Worker 地址")
                ) {
                    TextField("https://worker.example.com 或 http://worker.local:8790", text: $settings.lanWorkerURL)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 280)
                }

                TroveSettingsRowDivider()
                TroveSettingsRow(
                    TroveL10n.t("remote.worker.token_row", fallback: "Bearer Token")
                ) {
                    SecureField("TROVE_WORKER_TOKEN", text: $settings.lanWorkerToken)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 280)
                }

                TroveSettingsRowDivider()
                TroveSettingsRow(
                    TroveL10n.t("remote.worker.fallback_row", fallback: "算力机离线时允许回退云端 API")
                ) {
                    Toggle("", isOn: $settings.cloudFallbackEnabled)
                        .labelsHidden()
                }
            }

            TroveSettingsRowDivider()
            HStack(spacing: 8) {
                TroveGlassPillButton(
                    title: TroveL10n.t("remote.worker.action.save", fallback: "保存配置"),
                    style: .accent,
                    compact: true
                ) {
                    _ = settings.save()
                    probeIsError = false
                    probeStatus = TroveL10n.t("remote.worker.status.saved", fallback: "已保存至本机 STATE_DIR/remote-worker-config.json")
                }

                if settings.mode != .disabled {
                    TroveGlassPillButton(
                        title: TroveL10n.t("remote.worker.action.probe", fallback: "探测算力机健康状态"),
                        style: .subtle,
                        compact: true
                    ) {
                        probeWorker()
                    }
                    .disabled(isProbing)
                }

                TroveGlassPillButton(
                    title: TroveL10n.t("remote.worker.action.open_workbench", fallback: "打开分类与打标工作台…"),
                    style: .subtle,
                    compact: true
                ) {
                    _ = settings.save()
                    showWorkbench = true
                }
                .disabled(appState.libHandle == nil)
                Spacer()
            }

            if let msg = probeStatus {
                HStack(spacing: 6) {
                    Image(systemName: probeIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(probeIsError ? Color.orange : Color.green)
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(probeIsError ? Color.orange : Color.secondary)
                }
                .padding(.top, 2)
            }
        }
        .sheet(isPresented: $showWorkbench) {
            RemoteTaxonomyWorkbenchSheet(appState: appState)
        }
    }

    private func probeWorker() {
        isProbing = true
        let url = settings.mode == .cloudApi ? settings.cloudAPIURL : settings.lanWorkerURL
        let tok = settings.mode == .cloudApi ? settings.cloudAPIToken : settings.lanWorkerToken
        Task {
            do {
                let summary = try await RemoteStorageConnectivity.probeRemoteWorker(baseURL: url, token: tok)
                await MainActor.run {
                    self.isProbing = false
                    self.probeIsError = false
                    self.probeStatus = summary
                }
            } catch {
                await MainActor.run {
                    self.isProbing = false
                    self.probeIsError = true
                    self.probeStatus = error.localizedDescription
                }
            }
        }
    }
}

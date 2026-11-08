import AppKit
import UniformTypeIdentifiers
import SessionCore

@MainActor
final class GoogleCloudOAuthSettingsView: NSView {
    private let store: AIStore
    private var provider: AIProviderConfiguration?
    private let status = NSTextField(wrappingLabelWithString: "")
    private var login: ActionButton!, disconnect: ActionButton!, cancel: ActionButton!
    private var task: Task<Void, Never>?
    private var ticket = UUID()
    private var flow: GoogleCloudLogin?
    var onAuthorized: (() -> Void)?
    init(store: AIStore) {
        self.store = store
        super.init(frame: .zero)
        let title = NSTextField(labelWithString: "Google Cloud 模型目录"); title.font = .systemFont(ofSize: 12, weight: .semibold)
        let note = NSTextField(wrappingLabelWithString: "登录 Google 账号后自动获取模型目录。授权范围为 Google AI 平台；OAuth 用于读取目录，聊天继续使用现有 Key。首次需导入此项目的“桌面应用”OAuth 客户端。")
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        let client = ActionButton("导入 OAuth 客户端…") { [weak self] in self?.importClient() }; client.identifier = .init("Docklark.AI.Google.ImportClient")
        login = ActionButton("登录 Google Cloud") { [weak self] in self?.signIn() }; login.identifier = .init("Docklark.AI.Google.Login")
        disconnect = ActionButton("退出本机登录") { [weak self] in self?.signOut() }; disconnect.identifier = .init("Docklark.AI.Google.Logout")
        cancel = ActionButton("取消登录") { [weak self] in self?.cancelPending(); self?.status.stringValue = "登录已取消。" }; cancel.isHidden = true
        cancel.identifier = .init("Docklark.AI.Google.Cancel")
        for b in [client, login!, disconnect!, cancel!] { b.controlSize = .small }
        let buttons = NSStackView(views: [client, login, disconnect, cancel]); buttons.spacing = 6; buttons.detachesHiddenViews = true
        status.font = .systemFont(ofSize: 10); status.textColor = .secondaryLabelColor; status.identifier = .init("Docklark.AI.Google.Status")
        let root = NSStackView(views: [title, note, buttons, status]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 7; root.distribution = .fill
        for v in [note, buttons, status] { v.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func configure(_ value: AIProviderConfiguration) {
        guard provider?.id != value.id || provider?.baseURL != value.baseURL else { return }
        cancelPending(); provider = value; isHidden = !value.isGoogleCloudGemini
        if !isHidden { refreshStatus() }
    }
    func cancelPending() { ticket = UUID(); task?.cancel(); task = nil; flow?.cancel(); flow = nil; login.isEnabled = true; cancel.isHidden = true }
    private func refreshStatus() {
        guard let provider else { return }; let current = ticket
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let client = try await store.googleClient(for: provider.id), token = try await store.googleToken(for: provider.id)
                guard ticket == current else { return }
                status.stringValue = token != nil ? "已连接 Google Cloud · 令牌自动刷新。" : client != nil ? "桌面客户端已配置，点击登录以授权读取模型目录。" : "请先导入 Google Cloud 桌面客户端 JSON，再点击登录。"
                disconnect.isEnabled = token != nil
            } catch { if ticket == current { status.stringValue = AIError.storageUnavailable.localizedDescription } }
        }
    }
    private func importClient() {
        guard let window, let provider else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url, self.provider?.id == provider.id else { return }
            do {
                let data = try AIFileIO.read(url, limit: 32768); let client = try GoogleOAuthClient(json: data)
                cancelPending(); let current = ticket
                task = Task { [weak self] in guard let self else { return }; do { try await store.saveGoogleClient(client, providerID: provider.id); if ticket == current { refreshStatus() } } catch { if ticket == current { status.stringValue = AIError.oauthUnavailable.localizedDescription } } }
            } catch { status.stringValue = "无法读取桌面 OAuth 客户端。请从此项目的 Google Auth Platform 创建“桌面应用”客户端。" }
        }
    }
    private func signIn() {
        guard let provider else { return }; cancelPending(); let current = ticket
        login.isEnabled = false; cancel.isHidden = false; status.stringValue = "正在浏览器中登录，请在授权完成后返回 Docklark…"
        task = Task { [weak self] in
            guard let self else { return }
            do {
                guard let client = try await store.googleClient(for: provider.id) else { throw AIError.toolDenied("请先导入此项目的桌面 OAuth 客户端 JSON。") }
                let flow = GoogleCloudLogin(); self.flow = flow
                let token = try await flow.authorize(client: client)
                guard current == ticket, !Task.isCancelled else { return }
                try await store.saveGoogleToken(token, providerID: provider.id)
                guard current == ticket else { return }
                self.flow = nil; login.isEnabled = true; cancel.isHidden = true; disconnect.isEnabled = true
                status.stringValue = "已连接 Google Cloud · 令牌自动刷新。"; onAuthorized?()
            } catch {
                guard current == ticket else { return }; flow = nil; login.isEnabled = true; cancel.isHidden = true
                status.stringValue = error is CancellationError ? "登录已取消。" : (error as? AIError)?.localizedDescription ?? AIError.oauthUnavailable.localizedDescription
            }
        }
    }
    private func signOut() {
        guard let provider else { return }; cancelPending(); let current = ticket
        task = Task { [weak self] in guard let self else { return }; do { try await store.disconnectGoogle(provider.id); if current == ticket { refreshStatus() } } catch { if current == ticket { status.stringValue = AIError.storageUnavailable.localizedDescription } } }
    }
}

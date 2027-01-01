import MemosWatchCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var phone: PhoneConnectivityManager
    @Environment(\.openURL) private var openURL
    @FocusState private var editingKaneo: Bool
    @State private var kaneoAddress = ""
    @State private var kaneoError: String?
    @State private var kaneoCleared = false
    @State private var server = ""
    @State private var token = ""
    @State private var tokenBoundServer = ""
    @State private var savedToken = ""
    @State private var reveal = false
    @State private var testing = false
    @State private var serverError: String?
    @State private var tokenError: String?
    @State private var adding = false
    @State private var newTag = ""
    @State private var loaded = false

    private var normalized: String { server.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var tags: [String] { AppConfig.tags([phone.config.defaultTag] + phone.config.quickTags) }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "设置")
            ScrollView {
                VStack(spacing: 20) {
                    overview
                    service
                    board
                    preferences
                    if let notice = phone.notice {
                        Text(notice).memosFont(13).foregroundStyle(IOSTheme.secondary)
                    }
                }.padding(.horizontal, 14).padding(.top, 7).padding(.bottom, 16)
            }.scrollDismissesKeyboard(.interactively)
        }
        .memosFont(15).background(IOSTheme.page.ignoresSafeArea()).toolbar(.hidden, for: .navigationBar)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            server = phone.config.serverURL
            kaneoAddress = phone.config.kaneoURL ?? ""
        }
        .onChange(of: editingKaneo) { _, editing in
            if !editing { saveKaneoAddress() }
        }
        .onDisappear { saveKaneoAddress() }
        .onChange(of: server) { _, _ in bindToken() }
        .alert("新增快捷标签", isPresented: $adding) {
            TextField("标签名", text: $newTag)
            Button("取消", role: .cancel) {}
            Button("添加") {
                if let tag = AppConfig.tag(newTag) {
                    update { $0.quickTags = AppConfig.tags(tags + [tag]) }
                }
            }.disabled(AppConfig.tag(newTag) == nil || RecordingItem.inlineTags(in: "#" + newTag) != [newTag])
        }
    }

    private var divider: some View { IOSTheme.divider.frame(height: 0.5) }

    private func section(_ title: String, @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).memosFont(13).foregroundStyle(IOSTheme.secondary).padding(.leading, 16)
            VStack(spacing: 0, content: rows).memoCard(vertical: 0)
        }
    }

    private var overview: some View {
        let enabled = phone.config.enableAITranscription
        let ready = phone.profile?.aiFeatures?.transcription == true
        let watch = phone.reachable ? "已连接" : phone.installed ? "已安装" : phone.paired ? "已配对" : "未配对"
        let versionText: String = {
            guard phone.online else { return "未连接" }
            let version = phone.profile?.version.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return version.isEmpty ? "在线" : "\(version) · 在线"
        }()
        return section("连接状态") {
            statusRow("Memos 版本", versionText)
            divider
            statusRow("AI 语音转写", enabled ? (ready ? "已就绪" : "未就绪") : "已关闭")
            divider
            statusRow("Apple Watch SE 2", watch)
        }
    }

    private func statusRow(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name)
            Spacer()
            Text(value).memosFont(14).foregroundStyle(IOSTheme.secondary)
        }.frame(minHeight: 46)
    }

    private var service: some View {
        section("服务配置") {
            HStack {
                Text("服务器地址").fixedSize()
                TextField("服务器地址", text: $server, prompt: Text("https://").foregroundColor(IOSTheme.placeholder))
                    .keyboardType(.URL).memosFont(14).foregroundStyle(IOSTheme.secondary)
            }.frame(minHeight: 46)
            if let serverError { errorText(serverError) }
            divider
            HStack(spacing: 8) {
                Text("访问令牌").fixedSize()
                Group {
                    if reveal { TextField("访问令牌", text: $token, prompt: tokenPrompt) }
                    else { SecureField("访问令牌", text: $token, prompt: tokenPrompt) }
                }.memosFont(14).foregroundStyle(IOSTheme.secondary)
                    .onChange(of: token) { _, _ in tokenError = nil }
                if normalized == tokenBoundServer && !savedToken.isEmpty && savedToken == token {
                    Text("已保存").memosFont(12).foregroundStyle(IOSTheme.secondary).fixedSize()
                }
                Button { reveal.toggle() } label: {
                    Image(systemName: reveal ? "eye.slash" : "eye").foregroundStyle(IOSTheme.secondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.padding(.trailing, -12).accessibilityLabel(reveal ? "隐藏令牌" : "显示令牌")
            }.frame(minHeight: 46)
            if let tokenError { errorText(tokenError) }
            divider
            Button {
                testing = true
                Task { await testAndSave() }
            } label: {
                HStack {
                    if testing { ProgressView().tint(IOSTheme.secondary) }
                    Text(testing ? "正在测试连接…" : "测试并保存")
                }.frame(maxWidth: .infinity)
            }.buttonStyle(PrimaryStyle(height: 40)).padding(.vertical, 14)
        }
        .multilineTextAlignment(.trailing).textInputAutocapitalization(.never).autocorrectionDisabled()
        .tint(IOSTheme.ink).disabled(testing)
    }

    private var tokenPrompt: Text { Text("输入令牌").foregroundColor(IOSTheme.placeholder) }

    private func errorText(_ message: String) -> some View {
        Text(message).memosFont(12).foregroundStyle(IOSTheme.error).lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .trailing).padding(.bottom, 10)
    }

    private var board: some View {
        let url = AppConfig.validatedKaneoURL(kaneoAddress).flatMap(URL.init(string:))
        return section("看板集成（可选）") {
            HStack {
                Text("看板地址").fixedSize()
                TextField("看板地址", text: $kaneoAddress,
                          prompt: Text("https://todo.example.com").foregroundColor(IOSTheme.placeholder))
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .multilineTextAlignment(.trailing).memosFont(14).foregroundStyle(IOSTheme.secondary)
                    .focused($editingKaneo).submitLabel(.done)
                    .onSubmit { saveKaneoAddress() }
                    .onChange(of: kaneoAddress) { _, value in
                        kaneoError = nil
                        if !value.isEmpty { kaneoCleared = false }
                    }
            }.frame(minHeight: 46)
            if let kaneoError { errorText(kaneoError) }
            Text(kaneoCleared ? "已隐藏主页「Kaneo」入口" : "留空则隐藏主页「Kaneo」入口")
                .memosFont(12).foregroundStyle(IOSTheme.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 12)
            preference("保留页面状态", \.keepKaneoAlive)
            Text("切回 Memos 时保留看板页面，再次打开无需重新加载")
                .memosFont(12).foregroundStyle(IOSTheme.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 12)
            divider
            Button {
                editingKaneo = false
                if let url { openURL(url) }
            } label: {
                HStack {
                    Text("在 Safari 中打开")
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 13)).foregroundStyle(IOSTheme.placeholder)
                }.frame(minHeight: 46).contentShape(Rectangle())
            }.disabled(url == nil)
        }.toggleStyle(MemosSwitch()).tint(IOSTheme.ink).disabled(testing)
    }

    private func saveKaneoAddress() {
        let trimmed = kaneoAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = AppConfig.validatedKaneoURL(trimmed)
        guard trimmed.isEmpty || url != nil else {
            kaneoError = "请输入完整的 HTTPS 看板地址，或留空隐藏"
            return
        }
        kaneoError = nil
        kaneoAddress = trimmed
        guard url != phone.config.kaneoURL else { return }
        update { $0.kaneoURL = url }
        kaneoCleared = url == nil && phone.config.kaneoURL == nil
    }

    private var preferences: some View {
        section("偏好与标签") {
            Menu {
                ForEach(tags, id: \.self) { tag in
                    Button("#" + tag) { update { $0.defaultTag = tag } }
                }
            } label: {
                HStack {
                    Text("默认标签").fixedSize()
                    Spacer()
                    Text("#" + phone.config.defaultTag).tagStyle()
                }.frame(minHeight: 46).contentShape(Rectangle())
            }
            divider
            HStack(spacing: 12) {
                Text("快捷标签").fixedSize()
                TagFlow(trailing: true) {
                    ForEach(tags, id: \.self) { tag in
                        if tag == phone.config.defaultTag {
                            Text("#" + tag).tagStyle()
                        } else {
                            Button {
                                update { $0.quickTags = tags.filter { $0 != tag } }
                            } label: {
                                HStack(spacing: 4) {
                                    Text("#" + tag)
                                    Image(systemName: "xmark").font(.system(size: 9))
                                }.tagStyle()
                            }.accessibilityLabel("删除 \(tag)")
                        }
                    }
                    Button { newTag = ""; adding = true } label: {
                        Image(systemName: "plus").font(.system(size: 12)).foregroundStyle(IOSTheme.action)
                            .frame(width: 22, height: 22)
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(IOSTheme.addBorder))
                    }.accessibilityLabel("添加快捷标签")
                }
            }.padding(.vertical, 12)
            preference("表盘自动开录", \.autoRecordFromWidget)
            preference("AI 语音转写", \.enableAITranscription)
            preference("服务端后台识别（推荐）", \.preferServerAsyncTranscription)
            Text("立即上传原声并创建闪记，由服务端后台识别和生成摘要，避免重复消耗转写额度。旧版服务端可关闭此项。")
                .memosFont(12).foregroundStyle(IOSTheme.action)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 12)
            preference("AI 标签建议", \.enableAISuggestTags)
            preference("同步后清理本地原声", \.autoDeleteSyncedAudio)
        }.toggleStyle(MemosSwitch()).disabled(testing)
    }

    private func preference(_ name: String, _ key: WritableKeyPath<AppConfig, Bool>) -> some View {
        VStack(spacing: 0) {
            divider
            Toggle(name, isOn: Binding(get: { phone.config[keyPath: key] }, set: { value in
                update { $0[keyPath: key] = value }
            })).frame(minHeight: 46)
        }
    }

    private func update(_ change: (inout AppConfig) -> Void) {
        var next = phone.config
        change(&next)
        do { try phone.savePreferences(next) }
        catch { phone.failure = error.localizedDescription }
    }

    private func bindToken() {
        serverError = nil
        tokenError = nil
        guard normalized != tokenBoundServer else { return }
        reveal = false
        token = ""
        savedToken = ""
        tokenBoundServer = normalized
        do {
            savedToken = try KeychainStore(server: normalized).loadToken() ?? ""
            token = savedToken
        } catch { tokenError = error.localizedDescription }
    }

    private func testAndSave() async {
        defer { testing = false }
        serverError = nil
        tokenError = nil
        guard normalized == tokenBoundServer else { bindToken(); return }
        let serverURL = normalized
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let keys = MemoryTokenStore()
        keys.saveToken(cleanToken)
        do {
            let checked = try await MemosAPIClient(serverURL: serverURL, tokens: keys).profile()
            var next = phone.config
            next.serverURL = serverURL
            try phone.save(next, token: cleanToken, checked: checked)
            token = cleanToken
            savedToken = cleanToken
            reveal = false
        } catch MemosError.unauthorized, MemosError.missingToken, MemosError.http(401), MemosError.http(403) {
            tokenError = "请检查访问令牌和管理员权限"
        } catch { serverError = "连接或保存失败：\(error.localizedDescription)" }
    }
}

private struct MemosSwitch: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack {
                configuration.label
                Spacer()
                Capsule().fill(configuration.isOn ? IOSTheme.green : IOSTheme.edge)
                    .frame(width: 44, height: 26)
                    .overlay {
                        Circle().fill(.white).frame(width: 22, height: 22).offset(x: configuration.isOn ? 9 : -9)
                    }.animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: configuration.isOn)
            }.contentShape(Rectangle())
        }.accessibilityValue(configuration.isOn ? "已开启" : "已关闭")
    }
}

import SwiftUI

struct ModelSettingsLink: View {
    @ObservedObject private var models = SubscriptionModels.shared
    @ObservedObject private var endpoints = ModelEndpoints.shared
    @AppStorage(ModelSource.key) private var source = ModelSource.chatgpt

    var body: some View {
        NavigationLink {
            ModelSettingsView()
        } label: {
            LabeledContent {
                Text(endpoints.endpoint(source)?.name
                     ?? (models.signedIn ? (models.selected.isEmpty ? "已登录" : models.title(of: models.selected))
                         : CaptionAgent.byCodex ? "Codex 的登录" : "未登录"))
            } label: {
                Label("模型", systemImage: "cpu")
            }
        }
        .accessibilityIdentifier("settings-model")
        .task { await models.load() }
    }
}

/// 设置 → 模型: where 文案、话题 and the 发布机's taps come from: the ChatGPT sign-in (the default) or an endpoint set up
/// below (ModelEndpoints: name, address, token, model, as CC Switch does). 测试连接 and 退出登录 apart, so neither is tapped
/// for the other; what the test found right under it.
struct ModelSettingsView: View {
    @AppStorage(PhoneAgent.legacyKey) private var legacy = true
    /// Nil until set here: then the device's own line (ModelRoute.standard).
    @AppStorage(ModelRoute.key) private var chosenRoute: ModelRoute?
    @AppStorage(ModelSource.key) private var source = ModelSource.chatgpt
    @ObservedObject private var models = SubscriptionModels.shared
    @ObservedObject private var endpoints = ModelEndpoints.shared
    @State private var adding = false

    private var route: Binding<ModelRoute> {
        Binding(get: { chosenRoute ?? ModelRoute.standard }, set: { next in
            if ModelRoute.current != next { models.withdraw() }
            chosenRoute = next
        })
    }

    private var endpoint: ModelEndpoint? { endpoints.endpoint(source) }

    /// The picker's value: an endpoint that is gone (or an older build's fixed 「网关」) reads as the ChatGPT sign-in.
    private var picked: Binding<String> {
        Binding(get: { endpoint == nil ? ModelSource.chatgpt : source }, set: { ModelSource.selected = $0; models.clearMessage() })
    }

    var body: some View {
        Form {
            Section {
                Picker("模型来源", selection: picked) {
                    Text("ChatGPT 账号").tag(ModelSource.chatgpt)
                    ForEach(endpoints.all) { Text($0.name).tag($0.id.uuidString) }
                }
                .pickerStyle(.menu)
                .tint(.secondary)
                .accessibilityIdentifier("model-source")
                .disabled(models.busy)
                #if !targetEnvironment(macCatalyst)
                ModelSharingButton(manage: true, action: { Task { await models.load() } }) {
                    LabeledContent("数据共享", value: ModelConsent.current.allowed ? "已同意" : "未同意")
                }
                .accessibilityIdentifier("model-share")
                #endif
            } footer: {
                Text(Dev.isMac ? "用来生成文案、话题，挑平台推荐话题。" : "用来生成文案、话题，挑平台推荐话题，以及在本机发布时看屏幕操作。")
            }
            if let endpoint { inUse(endpoint) } else { chatGPT }
            list
            // 本机发布 is the iPhone's and the iPad's: the Mac publishes as a 发布机 (设置 → 用作发布机).
            if !Dev.isMac {
                Section {
                    Picker("操作方式", selection: $legacy) {
                        Text("由模型操作").tag(false)
                        Text("按固定步骤").tag(true)
                    }
                    .pickerStyle(.menu)
                    .tint(.secondary)
                    .accessibilityIdentifier("model-publish-way")
                } header: {
                    Text("本机发布")
                } footer: {
                    if !legacy, !ModelConsent.current.allowed {
                        Text("尚未同意数据共享，本机不会由模型操作。")
                    } else if !legacy, !models.available {
                        Text(endpoint != nil ? "端点还没有令牌：先填写，或者改成按固定步骤。" : "还没登录 ChatGPT：先登录，或者改成按固定步骤。")
                    }
                }
            }
            if endpoint == nil, models.signedIn {
                Section {
                    Button("退出登录", role: .destructive) { Task { await models.signOut() } }
                        .accessibilityIdentifier("model-sign-out")
                }
                .disabled(models.busy)
            }
        }
        .navigationTitle("模型")
        .navigationBarTitleDisplayMode(.inline)
        .task { await models.load() }
        .onAppear { models.clearMessage() }
        .sheet(isPresented: $adding) {
            NavigationStack { EndpointTemplatesView { adding = false } }
        }
    }

    /// The endpoint in use: the person's own name, address and model, and a test that says whether it answered.
    @ViewBuilder private func inUse(_ endpoint: ModelEndpoint) -> some View {
        Section {
            LabeledContent("地址", value: endpoint.caption.components(separatedBy: " · ").first ?? "")
            LabeledContent("模型", value: endpoint.model)
            LabeledContent("接口格式", value: endpoint.format.title)
            ModelSharingButton(action: { Task { await models.test() } }) { Text("测试连接") }
                .accessibilityIdentifier("model-test")
            status
        } header: {
            Text(endpoint.name)
        } footer: {
            if endpoints.token(endpoint) == nil { Text("还没有令牌：在下面的端点里填写。") }
        }
        .disabled(models.busy)
    }

    /// 端点: the ones set up here, the one in use marked; tap to change, swipe to delete, 添加端点 from a template.
    private var list: some View {
        Section {
            ForEach(endpoints.all) { e in
                NavigationLink {
                    EndpointEditView(original: e)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(e.name)
                            Text(e.caption).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if e.id.uuidString == source { Text("使用中").foregroundStyle(.secondary) }
                    }
                }
                .accessibilityIdentifier("endpoint-row")
            }
            .onDelete { offsets in offsets.map { endpoints.all[$0] }.forEach(endpoints.delete) }
            Button("添加端点") { adding = true }
                .accessibilityIdentifier("endpoint-add")
        } header: {
            Text("端点")
        } footer: {
            if endpoints.all.isEmpty { Text("接入自己的模型服务：填地址、令牌和模型。") }
        }
        .disabled(models.busy)
    }

    @ViewBuilder private var status: some View {
        if models.busy {
            ProgressView()
        } else if let message = models.message {
            Text(message).font(.footnote)
                .foregroundStyle(models.failed ? Color.red : Color.secondary)
                .textSelection(.enabled)
                .accessibilityIdentifier("model-message")
        }
    }

    @ViewBuilder private var chatGPT: some View {
            Section {
                if models.signedIn {
                    LabeledContent("账号", value: models.record?.account.email ?? "")
                    if !models.choices.isEmpty {
                        Picker("模型", selection: Binding(get: { models.selected }, set: models.select)) {
                            ForEach(models.choices) { Text($0.title).tag($0.id) }
                        }
                        .pickerStyle(.menu)
                        .tint(.secondary)
                    }
                    ModelSharingButton(action: { Task { await models.test() } }) { Text("测试连接") }
                        .accessibilityIdentifier("model-test")
                } else {
                    #if targetEnvironment(macCatalyst)
                    // Not signed in here: Codex's sign-in on this Mac writes 文案 and 话题 meanwhile (MacBrain).
                    if CaptionAgent.byCodex {
                        LabeledContent("正在使用", value: "这台 Mac 上 Codex 的登录")
                        LabeledContent("模型", value: MacBrain.codexSlug)
                    }
                    #endif
                    ModelSharingButton(action: { Task { await models.signIn() } }) { Text("使用 ChatGPT 继续") }
                        .accessibilityIdentifier("model-sign-in")
                }
                status
            } header: {
                Text("ChatGPT")
            } footer: {
                if Dev.isMac, CaptionAgent.byCodex {
                    Text("没在这里登录时，用这台 Mac 上 Codex 已有的登录。")
                }
            }
            .disabled(models.busy)
            Section {
                Picker("连接方式", selection: route) {
                    ForEach(ModelRoute.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .tint(.secondary)
                .accessibilityIdentifier("model-route")
            } footer: {
                // Which server, or why that line cannot work here; the ChatGPT sign-in itself stays on this device.
                if route.wrappedValue == .server {
                    if let server = ModelRoute.server() {
                        Text("模型请求和授权信息经 \(server.host) 转发给 OpenAI。")
                    } else {
                        Text("这台设备还没有连上 OneFlow 服务器。")
                    }
                }
            }
            .disabled(models.busy)
    }
}

/// 添加端点: the templates; picking one opens the fill-in page with its address, format and model filled.
struct EndpointTemplatesView: View {
    let done: () -> Void

    var body: some View {
        Form {
            Section {
                ForEach(EndpointTemplate.all) { t in
                    NavigationLink {
                        EndpointEditView(template: t, done: done)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.name)
                            Text(t.caption).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("template-" + t.id)
                }
            } header: {
                Text("模板")
            } footer: {
                Text("选一个模板，填上令牌就能用；地址和模型也都能改。")
            }
        }
        .navigationTitle("添加端点")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消", action: done) }
        }
    }
}

/// One endpoint: name, address, token (masked, kept in the Keychain), model and format; 测试连接 with what is filled in,
/// before saving. 保存 does not switch to it: 模型来源 does.
struct EndpointEditView: View {
    private let original: ModelEndpoint?
    @State private var testRequest: ModelEndpoint?
    private let done: (() -> Void)?
    @State private var name: String
    @State private var address: String
    @State private var model: String
    @State private var format: ModelEndpoint.Format
    @State private var token = ""
    @State private var saveFailed = false
    @State private var confirmDelete = false
    @ObservedObject private var models = SubscriptionModels.shared
    @ObservedObject private var endpoints = ModelEndpoints.shared
    @Environment(\.dismiss) private var dismiss

    init(original: ModelEndpoint) {
        self.original = original
        done = nil
        _name = State(initialValue: original.name)
        _address = State(initialValue: original.address)
        _model = State(initialValue: original.model)
        _format = State(initialValue: original.format)
    }

    init(template: EndpointTemplate, done: @escaping () -> Void) {
        original = nil
        self.done = done
        _name = State(initialValue: template.name)
        _address = State(initialValue: template.address)
        _model = State(initialValue: template.model)
        _format = State(initialValue: template.format)
    }

    @State private var newID = UUID()

    private var draft: ModelEndpoint {
        ModelEndpoint(id: original?.id ?? newID, name: name.trimmingCharacters(in: .whitespaces),
                      address: ModelEndpoint.base(address), model: model.trimmingCharacters(in: .whitespaces), format: format)
    }

    private var typedToken: String? {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    private var hasToken: Bool { typedToken != nil || original.flatMap(endpoints.token) != nil }

    private var complete: Bool { !draft.name.isEmpty && draft.url("responses") != nil && !draft.model.isEmpty && hasToken }

    var body: some View {
        Form {
            Section {
                field("名称", text: $name, prompt: "我的网关", id: "endpoint-name")
                field("地址", text: $address, prompt: "https://…/v1", id: "endpoint-address")
                LabeledContent("令牌") {
                    SecureField("令牌", text: $token, prompt: Text(original.flatMap(endpoints.masked) ?? "必填"))
                        .multilineTextAlignment(.trailing)
                        .textContentType(.password)
                        .accessibilityIdentifier("endpoint-token")
                }
                field("模型", text: $model, prompt: "模型名", id: "endpoint-model")
                Picker("接口格式", selection: $format) {
                    ForEach(ModelEndpoint.Format.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .tint(.secondary)
                .accessibilityIdentifier("endpoint-format")
            } footer: {
                Text(saveFailed ? "令牌没能存进这台设备的钥匙串，请再试一次。" : "令牌只保存在这台设备的钥匙串里。")
                    .foregroundStyle(saveFailed ? Color.red : Color.secondary)
            }
            Section {
                Button("测试连接") {
                    if Dev.isMac || ModelConsent.endpoint(draft).allowed && typedToken == nil {
                        Task { await models.test(draft, token: typedToken) }
                    } else {
                        testRequest = draft
                    }
                }
                    .disabled(!complete)
                    .accessibilityIdentifier("endpoint-test")
                    .alert("允许这次连接测试？", isPresented: Binding(get: { testRequest != nil },
                        set: { if !$0 { testRequest = nil } }), presenting: testRequest) { endpoint in
                        Button("仅同意这次测试") {
                            let key = typedToken
                            Task { await models.test(endpoint, token: key, testOnly: true) }
                        }
                        Button("不同意", role: .cancel) {}
                    } message: { endpoint in
                        Text("将令牌、模型名和固定测试文字直接发给「\(endpoint.name)」\n\(endpoint.address)\n不会发送稿件，也不会开启数据共享。")
                    }
                if models.busy {
                    ProgressView()
                } else if let message = models.message {
                    Text(message).font(.footnote)
                        .foregroundStyle(models.failed ? Color.red : Color.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("endpoint-message")
                }
            }
            if let original {
                Section {
                    Button("删除端点", role: .destructive) { confirmDelete = true }
                        .accessibilityIdentifier("endpoint-delete")
                        .confirmationDialog("删除端点「\(original.name)」？", isPresented: $confirmDelete, titleVisibility: .visible) {
                            Button("删除", role: .destructive) {
                                endpoints.delete(original)
                                dismiss()
                            }
                        }
                }
            }
        }
        .disabled(models.busy)
        .navigationTitle(original == nil ? "添加端点" : "编辑端点")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    guard endpoints.save(draft, token: typedToken) else { saveFailed = true; return }
                    if let done { done() } else { dismiss() }
                }
                .disabled(!complete || models.busy)
                .accessibilityIdentifier("endpoint-save")
            }
        }
        .onAppear { models.clearMessage() }
        .onDisappear { models.clearMessage() }
    }

    private func field(_ title: String, text: Binding<String>, prompt: String, id: String) -> some View {
        LabeledContent(title) {
            TextField(title, text: text, prompt: Text(prompt))
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(id == "endpoint-address" ? .URL : .default)
                .accessibilityIdentifier(id)
        }
    }
}

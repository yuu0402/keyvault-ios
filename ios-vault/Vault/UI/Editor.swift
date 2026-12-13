import SwiftUI

struct Editor: View {
    let model: AppModel
    let item: KeyItem?
    @Environment(\.dismiss) var dismiss
    @State private var draft: KeyDraft
    @State private var tags: String
    @State private var confirming = false
    @State private var error = ""
    @State private var saving = false

    init(model: AppModel, item: KeyItem?, route: KeyItem? = nil) {
        self.model = model
        self.item = item
        let seed = item ?? route
        _draft = State(initialValue: seed.map(KeyDraft.init) ?? KeyDraft())
        _tags = State(initialValue: seed?.tags.joined(separator: "，") ?? "")
    }
    var body: some View {
        NavigationStack {
            Form {
                if draft.directoryID != nil && model.overview.server.directoryLinking {
                    Section {
                        Label("保存后，钥匙将替代这条空线路。", systemImage: "link")
                        Text("请核对服务地址，只填写为这个站点签发的 API Key。删除钥匙后，原线路会重新显示。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("基本信息") {
                    TextField("名称，例如「工作主力」", text: $draft.label)
                    Picker("服务商", selection: $draft.provider) {
                        ForEach(ProviderInfo.choices, id: \.id) { choice in Text(choice.title).tag(choice.id) }
                    }
                    if (model.overview.server.build ?? 0) >= 14 {
                        Picker("钥匙类型", selection: $draft.keyType) {
                            Text("按服务地址自动判断").tag("auto")
                            Text("官方 · 只验权").tag("official")
                            Text("中转站 · 逐模型识别").tag("relay")
                        }
                        if let item, draft.keyType != item.keyType {
                            Text("更改类型会清除旧核验和测速记录。官方地址只验权。").font(.caption).foregroundStyle(Palette.warn)
                        }
                    }
                    SecureField(item == nil ? "粘贴 API Key" : "留空保留原 Key", text: $draft.apiKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive().vaultField()
                }
                Section {
                    TextField("https://…", text: $draft.baseURL, axis: .vertical)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    let standard = ProviderInfo.defaultURL(draft.provider)
                    if !standard.isEmpty && draft.baseURL.isEmpty {
                        Button("填入官方地址") { draft.baseURL = standard }
                    }
                } header: { Text("服务地址") } footer: {
                    Text("可以稍后补填。更换域名需重新填写对应的钥匙。只填写你信任的 HTTPS 地址，不含密钥或查询参数。")
                }
                if (model.overview.server.build ?? 0) >= 11 && !draft.baseURL.isEmpty {
                    Section {
                        Toggle("这是我的账户，自动查余额", isOn: $draft.watch)
                        if item?.quota.vendor != nil && item?.baseURL == draft.baseURL || ProviderInfo.choices.contains(where: {
                            let address = ProviderInfo.defaultURL($0.id)
                            return !address.isEmpty && URL(string: address)?.host == URL(string: draft.baseURL)?.host
                        }) {
                            Text("官站只使用本站 API Key。云账单权限请在厂商控制台管理，不要在这里填写云密钥或登录令牌。")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else {
                            DisclosureGroup(item?.hasBalanceToken == true ? "本站管理令牌 · 已保存" : "中转站管理令牌 · 选填") {
                                if item?.hasBalanceToken == true {
                                    Toggle("移除令牌", isOn: $draft.removeToken)
                                }
                                if !draft.removeToken {
                                    SecureField("系统访问令牌（留空不修改）", text: $draft.balanceToken)
                                        .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive().vaultField()
                                    if !draft.hasTokenInput {
                                        Text("要修改读取接口、用户 ID 或换算设置，请重新输入管理令牌并完整填写设置。留空保留原设置。")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Group {
                                        TextField("本站用户 ID（按需填写）", text: $draft.balanceUser)
                                            .keyboardType(.numberPad).privacySensitive()
                                        Picker("读取接口", selection: $draft.balanceMode) {
                                            Text("个人资料 · Self").tag("self")
                                            Text("账单 · Billing").tag("dashboard")
                                        }
                                        if draft.balanceMode == "self" {
                                            Picker("额度单位", selection: $draft.balanceUnit) {
                                                Text("保留站点额度").tag("")
                                                Text("人民币").tag("CNY")
                                                Text("美元").tag("USD")
                                            }
                                            if !draft.balanceUnit.isEmpty {
                                                TextField("每 1 元或美元对应的站点额度", text: $draft.balanceScale)
                                                    .keyboardType(.numberPad)
                                            }
                                        }
                                    }.disabled(!draft.hasTokenInput)
                                }
                                Text("仅填此站本人账户的只读令牌，不填密码或会话。更换地址、服务商或密钥会清除旧令牌，旧余额历史将单独保留。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    } header: { Text("余额助手") } footer: {
                        Text("Mac 只向上方地址查询，不自动发消息或跑探针。令牌加密保存在 Mac，不会回显。")
                    }
                }
                Section("整理") {
                    TextField("标签，用逗号分隔", text: $tags)
                    TextField("备注，请勿写入密钥", text: $draft.note, axis: .vertical).lineLimit(2...6)
                    Toggle("设置到期日", isOn: Binding(get: { draft.expiresAt != nil }, set: { draft.expiresAt = $0 ? Date().addingTimeInterval(86400 * 30) : nil }))
                    if draft.expiresAt != nil {
                        DatePicker("到期日", selection: Binding(get: { draft.expiresAt ?? Date() }, set: { draft.expiresAt = $0 }), displayedComponents: .date)
                    }
                }
                if !error.isEmpty { Text(error).foregroundStyle(Palette.bad) }
            }
            .disabled(saving)
            .interactiveDismissDisabled(saving)
            .navigationTitle(item == nil ? "添加钥匙" : "编辑钥匙").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        draft.baseURL = draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !draft.baseURL.isEmpty {
                            guard let u = URLComponents(string: draft.baseURL), u.scheme == "https",
                                  u.host?.isEmpty == false, u.user == nil, u.password == nil, u.query == nil, u.fragment == nil
                            else { error = "请检查服务地址。"; return }
                        }
                        if draft.needsToken {
                            error = "修改余额设置请重新输入管理令牌。"; return
                        }
                        if !draft.removeToken && draft.hasTokenInput && draft.balanceMode == "self" &&
                            !draft.balanceUnit.isEmpty && !(1...10_000_000_000).contains(Int(draft.balanceScale) ?? 0) {
                            error = "请按本站说明填写正整数换算比例，或保留站点额度。"; return
                        }
                        if let item, item.baseURL != draft.baseURL || item.provider != draft.provider { confirming = true }
                        else { save() }
                    }.disabled(saving || !model.canAct || (draft.directoryID != nil && draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || draft.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                        (item == nil && draft.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
            .alert("确认更改服务商或地址？", isPresented: $confirming) {
                Button("确认并保存") { save() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将清除旧检测结果。新地址：" + (draft.baseURL.isEmpty ? "未填写" : draft.baseURL))
            }
        }.privacyCover(when: phase != .active || !model.loaded)
        .onChange(of: draft.baseURL) { _, _ in
            draft.balanceToken = ""; draft.balanceUser = ""
            draft.balanceUnit = ""; draft.balanceScale = ""; draft.balanceMode = "self"
        }
        .onChange(of: model.loaded) { _, loaded in if !loaded { dismiss() } }
    }
    @Environment(\.scenePhase) private var phase
    func save() {
        guard !saving else { return }
        saving = true
        draft.tags = tags.split { ",，".contains($0) }.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        Task {
            defer { saving = false }
            do { try await DeviceSecurity.authenticate() }
            catch { self.error = "未通过身份验证，未保存。"; return }
            if await model.save(draft, editing: item) != nil { draft.apiKey = ""; draft.balanceToken = ""; dismiss() }
            else { error = model.toast?.text ?? "没有保存，请检查 Mac 连接。" }
        }
    }
}

struct LocationForm: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var label = ""
    @State private var host = ""
    @State private var path = ""
    @State private var keyID = ""
    @State private var error = ""
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名称", text: $label)
                    TextField("机器别名", text: $host)
                    TextField("文件路径（以 / 开头）", text: $path)
                    Picker("关联钥匙", selection: $keyID) {
                        Text("不关联").tag("")
                        ForEach(model.keys) { item in Text(item.label).tag(item.id) }
                    }
                } footer: { Text(model.localOnly || model.isDemo ? "只记位置，不填写凭据内容。不会连接机器或读取文件。" : "使用 Mac 已信任的机器别名，填写以 /example-vault.age 结尾的绝对路径。仅同步 age 文本格式的加密包，不填写密钥。") }
                if !error.isEmpty { Text(error).foregroundStyle(Palette.bad) }
            }
            .autocorrectionDisabled().textInputAutocapitalization(.never)
            .navigationTitle("登记位置").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        Task {
                            if await model.addSource(label: label, host: host, path: path, itemID: keyID.isEmpty ? nil : keyID) {
                                dismiss()
                            } else { error = model.toast?.text ?? "未保存" }
                        }
                    }.disabled(label.isEmpty || host.isEmpty || !path.hasPrefix("/") || (!model.localOnly && !model.isDemo && !path.hasSuffix("/example-vault.age")) || model.isBusy("source:add") || !model.canAct)
                }
            }
        }.privacyCover(when: phase != .active || !model.loaded)
        .onChange(of: model.loaded) { _, loaded in if !loaded { dismiss() } }
    }
}

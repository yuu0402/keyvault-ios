import SwiftUI

extension View {
    /// What is typed here stays in this App: without a content type iOS takes the form for a sign-in,
    /// covers the screen with "save password?" and offers to copy the secret into its own keychain.
    func vaultField() -> some View { textContentType(.oneTimeCode) }
}

/// Add or change something kept on this phone.
struct LocalForm: View {
    let model: AppModel
    var item: KeyItem?
    @Environment(\.dismiss) private var dismiss
    @State private var kind = LocalItem.Kind.apiKey
    @State private var drafts: [LocalItem.Kind: LocalDraft] = [:]
    @State private var saving = false
    @State private var plan = ""

    private var draft: Binding<LocalDraft> {
        Binding(get: { drafts[kind] ?? LocalDraft() }, set: { drafts[kind] = $0 })
    }

    private var secretTitle: String {
        switch kind {
        case .apiKey: "API Key"
        case .password: "密码"
        case .token: "密钥 / Token"
        case .note: "内容"
        }
    }

    var body: some View {
        let d = draft
        return NavigationStack {
            Form {
                if item == nil {
                    Picker("类型", selection: $kind) {
                        ForEach(LocalItem.Kind.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented)
                    if kind == .apiKey {
                        Section {
                            TextField("把带 Key 和网址的一段话粘到这里", text: d.pasted, axis: .vertical).lineLimit(2...5)
                                .autocorrectionDisabled().textInputAutocapitalization(.never)
                                .accessibilityIdentifier("paste").vaultField()
                            Button("自动认出来") { d.wrappedValue.recognise() }.disabled(d.wrappedValue.pasted.isEmpty)
                        } header: { Text("自动整理") } footer: {
                            if !d.wrappedValue.found.isEmpty { Text(d.wrappedValue.found) }
                        }
                    }
                }
                if kind == .apiKey && !d.wrappedValue.rows.isEmpty {
                    ForEach(d.rows) { $row in
                        Section {
                            Text("尾号 " + String(row.key.suffix(4))).font(.body.monospaced())
                            TextField("接口地址", text: $row.url)
                                .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                                .onChange(of: row.url) { _, _ in row.confirmed = false }
                            if row.unclear && row.url.isEmpty {
                                Text("分不清对应哪个网址，请自己填。").font(.footnote).foregroundStyle(Palette.warn)
                            }
                            // Without an address there is nothing to check, only something to save.
                            Toggle(row.url.isEmpty ? "暂不填地址，仅保存" : "网址和这把对得上", isOn: $row.confirmed)
                        }
                    }
                } else {
                    Section {
                        TextField(kind == .note ? "标题（建议填，方便找）" : "名称（可不填）", text: d.name)
                            .accessibilityIdentifier("name")
                        if kind == .apiKey || kind == .password {
                            TextField(kind == .apiKey ? "接口地址，例如 https://api.deepseek.com/v1" : "网址（可不填）", text: d.url)
                                .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                                .accessibilityIdentifier("url")
                        }
                        if kind == .password {
                            TextField("用户名", text: d.username).autocorrectionDisabled().textInputAutocapitalization(.never)
                                .accessibilityIdentifier("username").vaultField()
                        }
                        if kind == .note {
                            TextField(secretTitle, text: d.secret, axis: .vertical).lineLimit(3...10)
                                .accessibilityIdentifier("secret")
                        } else {
                            SecureField(item == nil ? secretTitle : secretTitle + "（不改就留空）", text: d.secret)
                                .autocorrectionDisabled().textInputAutocapitalization(.never).accessibilityIdentifier("secret")
                                .vaultField()
                            TextField("备注（可不填）", text: d.note)
                        }
                        if kind == .apiKey {
                            Picker("套餐", selection: $plan) {
                                Text("未知").tag("")
                                Text("付费").tag("付费")
                                Text("免费").tag("免费")
                            }.accessibilityIdentifier("plan")
                        }
                    } footer: {
                        Text(item != nil && kind == .apiKey ? "改了接口地址或 Key，旧的查询结果作废，下次查之前会再问你。"
                             : "加密保存在这台手机里，保存时不联网。")
                    }
                    // A new kind is a new set of fields; nothing typed carries over.
                    .id(kind)
                }
            }
            .navigationTitle(item == nil ? "添加" : "修改").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(saving || !d.wrappedValue.ready(kind: kind, editing: item != nil))
                        .accessibilityIdentifier("save")
                }
            }
            .onAppear {
                guard let item else { return }
                kind = LocalItem.Kind(rawValue: item.kind.rawValue) ?? .apiKey
                var held = LocalDraft()
                held.name = item.label
                held.url = item.baseURL
                held.username = item.username
                if kind == .note { held.secret = item.note } else { held.note = item.note }
                drafts[kind] = held
                plan = ["付费", "免费"].first(where: item.tags.contains) ?? ""
            }
        }
    }

    private func save() {
        saving = true
        var bodies = draft.wrappedValue.bodies(kind: kind, editing: item)
        if kind == .apiKey && (item != nil || !plan.isEmpty) {
            let others = (item?.tags ?? []).filter { !["付费", "免费"].contains($0) }
            bodies = bodies.map { body in
                var body = body
                body["tags"] = others + (plan.isEmpty ? [] : [plan])
                return body
            }
        }
        Task {
            var done = true
            for body in bodies { done = await model.saveLocal(body, editing: item) != nil && done }
            saving = false
            if done { dismiss() }
        }
    }
}

/// A password, a token or a note, laid out like a key's page: who, the copy button, then one thing per row.
struct CredentialDetail: View {
    let model: AppModel
    let item: KeyItem
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured
    @State private var editing = false
    @State private var deleting = false
    @State private var shown: String?

    private var secretName: String { item.kind == .password ? "密码" : item.kind == .note ? "内容" : "密钥" }

    var body: some View {
        List {
            Section {
                VStack(spacing: 14) {
                    VStack(spacing: 6) {
                        CredentialIcon(item: item, size: 56)
                        Text(item.label).font(.title2.weight(.bold)).multilineTextAlignment(.center)
                        Text(LocalItem.Kind(rawValue: item.kind.rawValue)?.title ?? "账号").font(.subheadline).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity)
                    Button { Task { await model.copyKey(item) } } label: {
                        Label("复制" + secretName, systemImage: "doc.on.doc").font(.headline).frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canAct || model.readOnly(item))
                    .accessibilityIdentifier("copy-secret")
                    if model.readOnly(item) { Text(AppModel.needsMac).font(.footnote).foregroundStyle(Palette.warn) }
                }.padding(.vertical, 8)
            }
            Section {
                if !item.username.isEmpty { row("用户名", item.username) { model.copyUsername(item) } }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(secretName)
                        Spacer()
                        if shown == nil { Text("••••••••").foregroundStyle(.secondary) }
                        Button {
                            if shown != nil { shown = nil }
                            else if captured { model.show(.info, "正在录屏或投屏，先不显示") }
                            else { Task { shown = await model.secret(item) } }
                        } label: {
                            Image(systemName: shown == nil ? "eye" : "eye.slash").frame(width: 44, height: 44)
                        }.buttonStyle(.borderless).accessibilityLabel(shown == nil ? "显示" + secretName : "隐藏" + secretName)
                    }
                    // On its own line so the whole of it can be read; tapping it copies.
                    if let shown {
                        Text(shown).font(.body.monospaced()).frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true).contentShape(Rectangle())
                            .onTapGesture { Task { await model.copyKey(item) } }
                            .accessibilityIdentifier("secret-value")
                    }
                }
                if !item.baseURL.isEmpty { row("网址", item.baseURL) { model.copyAddress(item) } }
                if shown != nil { Text("30 秒后自动收起。").font(.caption).foregroundStyle(.secondary) }
                if !item.note.isEmpty && item.kind != .note { Text(item.note) }
            }
            if item.id.hasPrefix("local-") {
                Section {
                    Button("删除", role: .destructive) { deleting = true }.frame(maxWidth: .infinity)
                }
            }
        }
        .listStyle(.insetGrouped)
        .toolbar {
            if item.id.hasPrefix("local-") {
                ToolbarItem(placement: .topBarTrailing) { Button("修改") { editing = true } }
            }
        }
        .sheet(isPresented: $editing) { LocalForm(model: model, item: item) }
        .alert("删除「\(item.label)」？", isPresented: $deleting) {
            Button("确认删除", role: .destructive) { Task { _ = await model.delete(item) } }
            Button("取消", role: .cancel) {}
        } message: { Text("删掉就找不回来了。") }
        // A shown secret does not stay on screen once the page or the App is left.
        .onDisappear { shown = nil }
        .onChange(of: phase) { _, next in if next != .active { shown = nil } }
        .onChange(of: captured) { _, on in if on { shown = nil } }
        .task(id: shown) {
            guard shown != nil else { return }
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled { shown = nil }
        }
        .onChange(of: item.updatedAt) { _, _ in shown = nil }
    }

    private func row(_ title: String, _ value: String, copy: @escaping () -> Void) -> some View {
        Button(action: copy) {
            LabeledContent {
                HStack(spacing: 6) {
                    Text(value).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "doc.on.doc").font(.footnote)
                }
            } label: { Text(title).foregroundStyle(Color.primary) }
        }
    }
}

struct CredentialIcon: View {
    let item: KeyItem
    var size: CGFloat = 36

    var body: some View {
        Image(systemName: item.kind == .password || item.kind == .account ? "person.fill" : item.kind == .note ? "note.text" : "key.fill")
            .font(.system(size: size * 0.42)).foregroundStyle(Palette.accent)
            .frame(width: size, height: size)
            .background(Palette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Settings: the user's own backend, optional.
struct BackendSection: View {
    let model: AppModel
    @State private var address = ""
    @State private var token = ""
    @State private var code = ""
    @State private var forget = false
    @State private var connecting = false
    @State private var plan: Backup.Plan?
    @FocusState private var typing: Bool

    private var saved: Bool { model.paired && address == (model.backend?.text ?? "") }

    var body: some View {
        Section {
            LabeledContent("现在", value: model.connection.title)
            if let note = model.offlineNote { Text(note).foregroundStyle(Palette.warn) }
            if let problem = model.problem { Text(problem).foregroundStyle(Palette.warn) }
            TextField("后端地址（留空＝只用本机）", text: $address)
                .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                .accessibilityIdentifier("backend-address").focused($typing)
            SecureField(saved ? "令牌（已保存，不改就留空）" : "这个地址的令牌", text: $token)
                .autocorrectionDisabled().textInputAutocapitalization(.never).focused($typing).vaultField()
            // The keyboard must not stay over the buttons that follow.
            Button(connecting ? "正在连…" : "连接并保存") { typing = false; apply(address, token) }
                .disabled(address.isEmpty || connecting)
            if model.backend != nil {
                Button("重新连接") { Task { await model.reload() } }
                Button("断开并只用本机", role: .destructive) { forget = true }
                    .alert("断开后端，只用本机？", isPresented: $forget) {
                        Button("取消", role: .cancel) {}
                        Button("断开", role: .destructive) {
                            Task {
                                do { try await DeviceSecurity.authenticate(); apply("", "") }
                                catch { model.show(.failure, VaultFault.message(for: error)) }
                            }
                        }
                    } message: { Text("手机里自己添加的内容不受影响。以后再连要重新填令牌。") }
            }
        } header: { Text("连接后端与手动备份") } footer: {
            Text("填自己的服务器才会联网；不填就全部只在这台手机里。本机新增的内容不会自动上传。公网地址要用 https。")
        }
        .onAppear { address = model.host ?? "" }

        if model.backend != nil {
            // A new phone's first job is to get its things back, so that comes first.
            Section {
                SecureField("换手机时：粘贴恢复码", text: $code).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .vaultField().accessibilityIdentifier("recovery-field")
                Button("从后端取回") { Task { await model.restoreFromBackend(code: code); code = "" } }
                Button("取回上一版备份") { Task { await model.restoreFromBackend(code: code, previous: true); code = "" } }
            } footer: { Text("只补上缺的、换成更新的那份，不删本机任何东西。") }
            Section {
                Button("备份本机 \(model.ownItems.count) 条到后端…") { Task { plan = await model.backupPlan() } }
                    .disabled(model.ownItems.isEmpty)
                    .alert("备份到后端？", isPresented: Binding(get: { plan != nil }, set: { if !$0 { plan = nil } }),
                           presenting: plan) { held in
                        if held.allowed { Button("确认备份") { Task { await model.backupToBackend() } } }
                        Button("取消", role: .cancel) {}
                    } message: { held in Text(held.message) }
                if model.backupFailed {
                    Label("尚未确认备份成功，请重试。", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Palette.warn)
                        .accessibilityIdentifier("backup-failed")
                }
                // Appears the moment there is a code to save, on the page the backup was made from.
                if model.hasRecoveryCode {
                    Button("保存恢复码（复制后另存）", systemImage: "key.horizontal") { model.copyRecoveryCode() }
                        .fontWeight(.semibold).accessibilityIdentifier("save-recovery")
                }
            } footer: {
                Text(model.ownItems.isEmpty ? "本机还没有自己的条目，没东西可备份。"
                     : model.hasRecoveryCode ? "换手机要靠恢复码打开备份：复制后存到别处。光有恢复码不够，备份也要成功。"
                     : "备份先在手机上加密，后端只存密文。")
            }
            .onAppear { model.lookForRecoveryCode() }
        }
    }

    private func apply(_ address: String, _ token: String) {
        connecting = true
        Task {
            defer { connecting = false }
            do {
                try await model.setBackend(address: address, token: token)
                self.token = ""
                self.address = model.host ?? ""
            } catch { model.show(.failure, VaultFault.message(for: error)) }
        }
    }
}

/// Settings: where to ask whether there is a newer build.
struct UpdateSection: View {
    let model: AppModel
    @AppStorage("updateAddress") private var address = ""
    @Environment(\.openURL) private var openURL
    @FocusState private var typing: Bool

    var body: some View {
        Section {
            LabeledContent("手机版本", value: "\(AppModel.build)")
            TextField("更新地址（https，可不填）", text: $address)
                .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                .accessibilityIdentifier("update-address").focused($typing).submitLabel(.done)
            Button("检查更新") { typing = false; Task { await model.checkUpdate(manual: true) } }
                .onChange(of: address) { _, _ in model.resetUpdate() }
            if !model.updateNote.isEmpty { Text(model.updateNote).font(.footnote).foregroundStyle(.secondary) }
            if let update = model.update, let link = update.link {
                if let notes = update.notes, !notes.isEmpty { Text(notes).font(.footnote) }
                Button("打开下载页") { openURL(link) }
            }
        } header: { Text("检查更新") } footer: {
            Text("自签安装的 App 不能自己覆盖自己：这里只告诉你有没有新版、带你去下载，下载后照原来的方法安装。")
        }
    }
}

import SwiftUI
import Charts

struct Detail: View {
    let model: AppModel
    let id: String
    @State private var deleting = false
    @State private var editing = false
    @AppStorage("showDetails") private var showDetails = false
    @State private var checking = false
    @State private var selection = ""
    @State private var asking = false
    @State private var confirmingPlan = false
    @Environment(\.dismiss) var dismiss

    var body: some View {
        ScrollViewReader { scroll in page.onAppear {
            #if targetEnvironment(simulator)
            if model.launchScreen?.hasSuffix("-more") == true {
                Task { try? await Task.sleep(for: .seconds(1)); scroll.scrollTo("more", anchor: .top) }
            }
            #endif
        } }
    }

    @ViewBuilder private var page: some View {
        if let item = model.item(id), [.password, .token, .note].contains(item.kind) {
            CredentialDetail(model: model, item: item)
        } else if let item = model.item(id), item.isKey, !item.directoryEntry {
            keyPage(item)
        } else {
            linePage
        }
    }

    /// Who this is, whether it works, what is left, and the copy button. Everything else is one tap further.
    private func keyPage(_ item: KeyItem) -> some View {
        let state = item.state
        let others = model.keys.filter { $0.hostText == item.hostText && $0.id != item.id }.count
        return List {
            Section {
                VStack(spacing: 14) {
                    headline(item, state)
                    // A key that does not work can still be copied, just not as the thing to do.
                    if state.broken { copyButton(item).buttonStyle(.bordered) }
                    else { copyButton(item).buttonStyle(.borderedProminent) }
                }.padding(.vertical, 8)
            } footer: {
                if state.broken && item.hasMoney { Text("这笔钱现在用不了，没算进首页的“还剩”。") }
            }

            if state.broken { replacement(item) }
            if item.isPhoneOwn { phoneCheck(item) }

            Section {
                if !item.missingURL {
                    // The whole of what gets copied, path included.
                    copyRow("接口地址", item.baseURL.replacingOccurrences(of: "https://", with: "")) { model.copyAddress(item) }
                    Button { Task { await model.copyPair(item) } } label: {
                        Text(model.readOnly(item) ? AppModel.needsMac : "复制地址和 Key")
                    }.disabled(!model.canAct || model.readOnly(item))
                } else {
                    LabeledContent("接口地址", value: "未填")
                }
                if others > 0 && !item.missingURL {
                    NavigationLink(value: "site:" + item.hostText) { LabeledContent("这家另外 \(others) 把", value: "换一把") }
                }
            }

            Section {
                if item.quota.isAvailable || item.quota.history.count > 1 || item.quota.checkedAt != nil && !item.isPhoneOwn {
                    NavigationLink {
                        detailPage("余额和花费") {
                            if item.isRouter { moneyGuide(item) }
                            Balance(model: model, item: item)
                            Ledger(item: item)
                        }
                    } label: { LabeledContent("余额和花费", value: spent(item)) }
                }
                if hasModelPage(item) {
                    NavigationLink {
                        detailPage(item.isPhoneOwn ? "模型" : "模型和测试") {
                            if item.regionNote != nil || item.isDirect && !item.modelRecord.fails.isEmpty { modelRecord(item) }
                            if !item.isPhoneOwn { if item.isDirect { directCheck(item) } else { realTest(item) } }
                            if !item.isDirect { assessment(item) }
                            if item.models.isEmpty || !unlisted(item).isEmpty || showDetails && !item.isDirect {
                                Card { VStack(alignment: .leading, spacing: 14) { testButton(item); models(item) } }
                            }
                        }
                    } label: { LabeledContent(item.isPhoneOwn ? "模型" : "模型和测试", value: modelCount(item)) }
                }
                if !item.stabilityPlan.isEmpty && !item.isPhoneOwn || item.stability != nil || item.sizeLimit != nil {
                    NavigationLink {
                        detailPage("稳定性") { stabilityCard(item) }
                    } label: { LabeledContent("稳定性", value: item.stability.map(\.title) ?? "没测过") }
                }
                if !item.isDirect && !item.missingURL && item.speedWord != "没测过" { LabeledContent("反应", value: item.speedWord) }
            }

            if item.expiresAt != nil || item.quota.expiresAt != nil || !item.tags.isEmpty || !item.note.isEmpty {
                Section {
                    if let expiry = item.expiresAt ?? item.quota.expiresAt {
                        LabeledContent("到期日", value: expiry.formatted(date: .numeric, time: .omitted))
                    }
                    if !item.tags.isEmpty { LabeledContent("标签", value: item.tags.joined(separator: "，")) }
                    if !item.note.isEmpty { Text(item.note) }
                }
            }

            Section {
                Button("删除钥匙", role: .destructive) { deleting = true }.disabled(!model.canAct)
                    .frame(maxWidth: .infinity)
                    .alert("删除「\(item.displayName)」？", isPresented: $deleting) {
                        Button("确认删除", role: .destructive) { Task { _ = await model.delete(item) } }
                        Button("取消", role: .cancel) {}
                    } message: { Text("将永久删除这把钥匙和检测记录，无法撤销。") }
            }
        }
        .listStyle(.insetGrouped)
        // The phone's own keys are read again from here; a backend's are only re-read from the backend.
        .refreshable { await model.refreshAll() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { Button("修改") { editing = true }.disabled(!model.canAct) }
        }
        .sheet(isPresented: $editing) {
            if item.isPhoneOwn { LocalForm(model: model, item: item) }
            else { Editor(model: model, item: item) }
        }
    }

    /// The only way one of the phone's own keys goes on the network: the owner taps, reads where, and agrees.
    private func phoneCheck(_ item: KeyItem) -> some View {
        let hosts = LocalCheck.destinations(item.baseURL).joined(separator: " 和 ")
        let tail = String(item.maskedKey.suffix(4))
        return Section {
            Button { asking = true } label: {
                BusyLabel(title: "查余额和能不能用", symbol: "arrow.clockwise", busy: model.isBusy("usable:" + item.id))
            }
            .disabled(hosts.isEmpty || model.isBusy("usable:" + item.id)).accessibilityIdentifier("check-own")
            .confirmationDialog("把这把 Key 发到 \(hosts)？", isPresented: $asking, titleVisibility: .visible) {
                Button("发过去查一下") { Task { await model.authorizeAndCheck(item) } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("\(item.label) · 尾号 \(tail)\n只读余额和模型列表，不发对话、不计费。同意后，下拉刷新会照样再查这一把。")
            }
            if let at = item.usable?.at ?? item.quota.checkedAt { LabeledContent("上次查询", value: Ago.text(at)) }
            if item.pullAllowed {
                Toggle("下拉时自动再查", isOn: Binding(get: { true }, set: { if !$0 { model.stopPulling(item) } }))
                    .accessibilityIdentifier("pull-allowed")
            }
        } footer: {
            Text(hosts.isEmpty ? "接口地址要是 https 开头才能查。"
                 : item.pullAllowed ? "已允许下拉时查询，发给 \(hosts)。关掉就只在你点上面时才查。"
                 : "只有点了才联网，发给 \(hosts)。")
        }
    }

    /// Something else to take right now.
    @ViewBuilder private func replacement(_ item: KeyItem) -> some View {
        let found = Simple.alternatives(to: item, in: model.keys)
        if found.same != nil || found.other != nil {
            Section {
                if let same = found.same { alternative(same, "同一家的另一把") }
                if let other = found.other { alternative(other, "换一家") }
            } header: { Text("这把用不了，换一把") }
        }
    }

    private func alternative(_ item: KeyItem, _ kind: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            NavigationLink(value: item.id) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Simple.named(item)).font(.body.weight(.semibold))
                    Text(kind + " · " + item.hostText + (item.state.usable ? "" : " · " + item.state.word))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button(model.readOnly(item) ? AppModel.needsMac : "复制地址和 Key", systemImage: "doc.on.doc") {
                Task { await model.copyPair(item) }
            }.buttonStyle(.bordered).controlSize(.small).disabled(!model.canAct || model.readOnly(item))
        }.padding(.vertical, 2)
    }

    /// Queued, skipped and why, or what the last free read came to when it settled nothing.
    private func readingLine(_ item: KeyItem) -> String? {
        if model.readOnly(item) { return nil }  // the buttons say it, and the line below says from when
        guard !item.isPhoneOwn else { return item.listMissed ? "本次没拿到列表" : nil }
        if model.rechecking { return "Mac 正在排队重查" }
        if !item.watch { return "不自动查：这把的监控关着" }
        if item.missingURL { return "不自动查：没填网址" }
        let said = ["no_list": "本次没拿到列表", "unreachable": "这次没连上站点", "site_error": "站点这次出错了",
                    "queued_out": "这次要排队，没读到", "access": "这次没能验证", "temporary": "站点这次暂时连不上", "gateway": "这次被网关拦下了",
                    "unconfirmed": "这次没验证通过，下轮重查"]
        return item.lastTry.flatMap { said[$0.result] }
    }

    /// No row that leads to an empty page: there must be a list, a record, or something to press.
    private func hasModelPage(_ item: KeyItem) -> Bool {
        !item.missingURL && (!item.offered.isEmpty || item.usable != nil || item.testable && !model.localOnly)
    }

    /// The vendor's list minus what the test card above already shows.
    private func unlisted(_ item: KeyItem) -> [String] {
        guard !item.isDirect else { return item.models }
        let shown = Set(item.usable?.models.map(\.name) ?? [])
        return item.models.filter { !shown.contains($0) || item.fingerprint($0) != nil }
    }

    /// A tool that needs a model name needs it exactly, so a tap copies it (and picks it for the test).
    private func pick(_ name: String) {
        selection = name
        Haptics.select()
        model.copyModel(name)
    }

    private func copyButton(_ item: KeyItem) -> some View {
        Button { Task { await model.copyKey(item) } } label: {
            Label(model.readOnly(item) ? AppModel.needsMac : "复制 Key", systemImage: "doc.on.doc")
                .font(.headline).frame(maxWidth: .infinity, minHeight: 34)
        }
        .controlSize(.large).disabled(!model.canAct || model.readOnly(item)).accessibilityIdentifier("copy-key")
    }

    private func headline(_ item: KeyItem, _ state: KeyState) -> some View {
        VStack(spacing: 6) {
            BrandTile(item: item, size: 56)
            Text(item.displayName).font(.title2.weight(.bold)).multilineTextAlignment(.center)
            // Which of this vendor's keys it is, and what the account may use: two facts, one line.
            Text([item.maskedKey.isEmpty ? nil : "尾号 " + String(item.maskedKey.suffix(4)),
                  item.tier.tag.map { $0 + "账号" }]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Circle().fill(LightColor.of(state.kind)).frame(width: 8, height: 8)
                Text(state.why.isEmpty ? state.word : state.why).font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).accessibilityIdentifier("why")
            }
            Text(item.verifiedText).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .accessibilityIdentifier("verified-when")
            if let line = readingLine(item) {
                Text(line).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("read-line")
            }
            if let synced = model.syncedText, !item.isPhoneOwn {
                Text(synced).font(.footnote).foregroundStyle(Palette.warn).accessibilityIdentifier("synced")
            }
            // Which model answered, and when: each has its own seven days.
            if !item.isDirect && !item.answers(now: Standard.now).isEmpty {
                VStack(spacing: 2) {
                    ForEach(item.answers(now: Standard.now).prefix(4), id: \.name) { line in
                        Text(line.name + " · " + Ago.text(line.at, now: Standard.now) + "答过")
                    }
                }.font(.caption.monospaced()).foregroundStyle(.secondary).accessibilityIdentifier("answers")
            }
            if item.isKey && item.tier == .unknown {
                Button("确认套餐") { confirmingPlan = true }
                    .buttonStyle(.bordered).disabled(model.readOnly(item)).accessibilityIdentifier("confirm-plan")
                    .confirmationDialog("这个账号是付费还是免费？", isPresented: $confirmingPlan, titleVisibility: .visible) {
                        Button("付费账号") { Task { await model.setPlan(item, "付费") } }
                        Button("免费账号") { Task { await model.setPlan(item, "免费") } }
                        Button("取消", role: .cancel) {}
                    }
            }
            if item.money != nil || item.quota.isAvailable && item.quota.unlimited {
                Text(bigMoney(item)).font(.system(.largeTitle, design: .rounded, weight: .bold)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.5).padding(.top, 4)
                Text(item.isRouter ? "实际还能花" : "还剩").font(.footnote).foregroundStyle(.secondary)
                if let wallet = item.quota.otherWallet {
                    Text("另有 " + QuotaFormat.amount(wallet.remaining, unit: wallet.unit)).font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Text(bigMoney(item)).font(.footnote).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity)
    }

    private func copyRow(_ title: String, _ value: String, copy: @escaping () -> Void) -> some View {
        Button(action: copy) {
            LabeledContent {
                HStack(spacing: 6) {
                    Text(value).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "doc.on.doc").font(.footnote)
                }
            } label: { Text(title).foregroundStyle(Color.primary) }
        }.disabled(!model.canAct)
    }

    private func spent(_ item: KeyItem) -> String {
        let q = item.quota
        if let today = q.today, today >= 0.01 { return "今天花了 " + QuotaFormat.amount(today, unit: q.unit) }
        return ""
    }

    private func modelCount(_ item: KeyItem) -> String {
        let works = item.modelRecord.works.count
        // A key that is not proven today does not claim models work today.
        if works > 0 { return item.state.usable || item.state.kind == .limited ? "\(works) 个能用" : "曾用过 \(works) 个" }
        return item.offered.isEmpty ? "" : "列出 \(item.offered.count) 个"
    }

    private func detailPage(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        // A second-level page is not in a navigation path, so it drops the last page's message itself.
        Page(model: model) { content() }.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .onAppear { model.clearToast(olderThan: 0) }
    }

    /// Account and placeholder lines keep their short card.
    private var linePage: some View {
        Page(model: model) {
            if let item = model.item(id) {
                header(item)
                if item.directoryEntry {
                    Card {
                        VStack(alignment: .leading, spacing: 12) {
                            Label(item.loginOnly ? "登录账号" : "服务商线路", systemImage: "info.circle").font(.headline)
                            Text(item.loginOnly ? "此线路使用账号登录，不保存登录凭据。请到服务商账号页查看额度。" : "还没有关联钥匙。补上地址和 Key 后就能查额度和模型。")
                                .font(.subheadline).foregroundStyle(.secondary)
                            if !item.loginOnly && !item.baseURL.isEmpty {
                                Button(item.baseURL, systemImage: "doc.on.doc") { model.copyAddress(item) }.font(.footnote.monospaced())
                            }
                        }
                    }
                }
                Card { LabeledContent("最近使用", value: Ago.text(item.lastUsedAt)).font(.subheadline) }
            } else {
                EmptyNote(symbol: "key.slash", title: "已经移除", detail: "请返回列表。")
            }
        }
        .toolbar {
            if let item = model.item(id), item.directoryEntry, !item.loginOnly {
                Button("补上 Key") { editing = true }.disabled(!model.canAct)
            }
        }
        .sheet(isPresented: $editing) {
            if let item = model.item(id) { Editor(model: model, item: nil, route: item) }
        }
    }

    func header(_ item: KeyItem) -> some View {
        HStack(spacing: 12) {
            BrandTile(item: item, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayName).font(.title2.weight(.bold)).lineLimit(1).minimumScaleFactor(0.6)
                if item.isKey {
                    Text((item.isDirect ? "官方" : "中转站") + " · 尾号 " + String(item.maskedKey.suffix(4)))
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Text(item.headline(model.prefs).text).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }.padding(.horizontal, 4)
    }

    private func bigMoney(_ item: KeyItem) -> String {
        if let money = item.money {
            return money < 0 ? "欠费 " + QuotaFormat.amount(-money, unit: item.quota.unit)
                : QuotaFormat.amount(money, unit: item.quota.unit)
        }
        if item.quota.isAvailable && item.quota.unlimited { return "不限额" }
        if item.isPhoneOwn && item.quota.state == "unsupported" { return "本地模式查不了额度" }
        if item.quota.state == "pending" { return "待刷新" }
        if item.quota.stale { return "余额已过期" }
        if item.isPhoneOwn && item.quota.checkedAt == nil { return "还没查过余额" }
        return item.quota.state == "unknown" ? "余额没查到" : "查不到，上官网看"
    }

    /// OpenRouter reports several numbers; each gets one sentence on what it means.
    func moneyGuide(_ item: KeyItem) -> some View {
        let q = item.quota
        func explain(_ name: String) -> String {
            switch name {
            case Money.accountLine: "给这个账号充的钱还剩这么多，账号里所有 Key 一起花。"
            case "这把 Key 的上限还剩": "给这把 Key 设的最多能花多少。它只是封顶，不是钱。"
            case "今天免费模型还能用": "名字带 free 的模型每天能白用的次数，不花钱。"
            default: ""
            }
        }
        return Card {
            VStack(alignment: .leading, spacing: 14) {
                Text("这几个数是什么").font(.headline)
                if !q.details.contains(where: { $0.name == Money.accountLine }) {
                    Text(q.state == "pending" ? "这是旧记录，只有 Key 的上限，不是钱。等下一次查余额。"
                         : "账户里还剩多少钱这次没查到，下面的上限不是钱。")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Palette.warn)
                }
                Text("上面的“实际还能花”，是账户余额和这把 Key 上限里更少的那个。")
                    .font(.subheadline).foregroundStyle(.secondary)
                ForEach(q.details.indices, id: \.self) { i in
                    let line = q.details[i]
                    VStack(alignment: .leading, spacing: 3) {
                        LabeledContent(line.name, value: line.unit == "次" ? "\(Int(line.remaining)) 次"
                                       : QuotaFormat.amount(line.remaining, unit: line.unit))
                            .font(.subheadline.weight(.semibold)).monospacedDigit()
                        Text(explain(line.name)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !q.details.contains(where: { $0.name == "这把 Key 的上限还剩" }) && q.details.contains(where: { $0.name == Money.accountLine }) {
                    Text("这把 Key 没设上限，但账户里没钱就花不了。").font(.caption).foregroundStyle(.secondary)
                }
                if let used = q.used {
                    VStack(alignment: .leading, spacing: 3) {
                        LabeledContent("这把 Key 累计花了", value: QuotaFormat.amount(used, unit: q.unit))
                            .font(.subheadline.weight(.semibold)).monospacedDigit()
                        Text("从建这把 Key 起一共花掉的钱。").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    func modelRecord(_ item: KeyItem) -> some View {
        let record = item.modelRecord
        return Card {
            VStack(alignment: .leading, spacing: 10) {
                Text("哪些模型能用").font(.headline)
                if let note = item.regionNote { Text(note).font(.subheadline.weight(.semibold)).foregroundStyle(Palette.warn) }
                ForEach(record.works.prefix(8), id: \.self) { name in
                    Label { Text(name).font(.caption.monospaced()) } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.good)
                    }
                }
                ForEach(record.fails, id: \.name) { line in
                    Label {
                        HStack {
                            Text(line.name).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 6)
                            Text(line.why).font(.caption).foregroundStyle(.secondary).fixedSize()
                        }
                    } icon: { Image(systemName: "xmark.circle.fill").foregroundStyle(Palette.bad) }
                }
            }
        }
    }

    @ViewBuilder func testButton(_ item: KeyItem) -> some View {
        if !item.isDirect && showDetails {
            Button("测试", systemImage: "paperplane.fill") { model.openTest(item: item, model: selected(item)) }
                .font(.subheadline).disabled(!item.testable)
        }
    }

    func selected(_ item: KeyItem) -> String? {
        if !selection.isEmpty, item.models.contains(selection) || item.usable?.models.contains(where: { $0.name == selection }) == true { return selection }
        return item.bestModel ?? (item.models.contains(item.probe.model) ? item.probe.model : item.models.first)
    }

    /// Relays (and the aggregator) only, and only when tapped: the same small request several times.
    func stabilityCard(_ item: KeyItem) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("稳定性").font(.headline)
                    Spacer()
                    if let at = item.stability?.at { Text(Ago.text(at) + "测").font(.caption).foregroundStyle(.secondary) }
                }
                if let held = item.stability {
                    Text(Steady.line(held)).font(.subheadline.weight(.semibold)).foregroundStyle(Steadiness.color(held.grade))
                    StabilityList(models: held.models)
                } else {
                    Text("还没测过。单次能用不代表连续用不断。").font(.subheadline).foregroundStyle(.secondary)
                }
                if item.sizeLimit != nil {
                    Label(Steady.sizeWarning, systemImage: "doc.badge.ellipsis").font(.footnote)
                        .foregroundStyle(Palette.warn)
                }
                if item.testable && !model.localOnly && !item.stabilityPlan.isEmpty {
                    let running = model.isBusy("stability:" + item.id)
                    HStack {
                        Button { Task { await model.testStability(item) } } label: {
                            BusyLabel(title: "测稳定性", symbol: "waveform.path.ecg", busy: running)
                        }.font(.subheadline).disabled(!model.canAct || running)
                        Spacer()
                        if running { Button("停止") { model.stopStability = true }.font(.subheadline) }
                    }
                    if let progress = model.stabilityProgress[item.id] {
                        Text(progress).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text(Steady.cost(item.stabilityPlan)).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Official lines are not speed tested; only whether the vendor still takes the key.
    func directCheck(_ item: KeyItem) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("官方直连，不测速").font(.headline)
                    Spacer()
                    if let at = item.usable?.at { Text("查过 " + Ago.text(at)).font(.caption).foregroundStyle(.secondary) }
                }
                if item.state.broken {
                    Text(item.state.why).font(.subheadline).foregroundStyle(Palette.bad)
                } else if let at = item.usable?.history.compactMap({ Wire.date($0.at) }).max(), item.usable?.models.isEmpty == true {
                    Text("上次真发对话成功是" + Ago.text(at) + "。").font(.subheadline).foregroundStyle(.secondary)
                } else if item.state.why == "能读取模型列表" {
                    Text("用这把 Key 取到了模型列表。").font(.subheadline).foregroundStyle(.secondary)
                }
                if item.testable && !model.localOnly {
                    Button { Task { await model.retest(item) } } label: {
                        BusyLabel(title: "检查 Key 是否有效", symbol: "key", busy: model.isBusy("usable:" + item.id))
                    }.font(.subheadline).disabled(!model.canAct || model.isBusy("usable:" + item.id))
                    Text("只读一次模型列表，不发对话请求，不计费。").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    func realTest(_ item: KeyItem) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("实测").font(.headline)
                    Spacer()
                    if let at = item.usable?.at { Text(Ago.text(at)).font(.caption).foregroundStyle(.secondary) }
                }
                if let usable = item.usable {
                    if !usable.models.isEmpty { Text("点一下复制模型名。").font(.caption).foregroundStyle(.secondary) }
                    if !usable.ok {
                        Text(usable.title).font(.title3.weight(.semibold)).foregroundStyle(Palette.bad)
                        Text(usable.detail + (usable.action.isEmpty ? "" : " 建议：" + usable.action + "。"))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(usable.models, id: \.name) { line in
                        Button { pick(line.name) } label: {
                            HStack {
                                Text(line.name).font(.system(.subheadline, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                if selected(item) == line.name { Image(systemName: "checkmark").font(.caption.bold()) }
                                Spacer()
                                Text(HomeBoard.seconds(line.speed)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            }.frame(minHeight: 30).contentShape(Rectangle())
                        }.foregroundStyle(selected(item) == line.name ? Palette.accent : Color.primary)
                    }
                    if !usable.history.isEmpty {
                        DisclosureGroup("之前通过、本次未确认 \(usable.history.count) 个") {
                            ForEach(usable.history, id: \.name) { line in
                                LabeledContent(line.name, value: Wire.date(line.at).map { Ago.text($0) } ?? "更早")
                                    .font(.caption)
                            }
                        }.font(.footnote)
                    }
                    if let sent = usable.sent {
                        Text("上次试了 \(sent) 次。每次回复最多 \(Bench.testCap) 个输出单位（约几百字），花费很小。")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    if !usable.failed.isEmpty {
                        DisclosureGroup("没通过 \(usable.failed.count) 个") {
                            ForEach(usable.failed, id: \.name) { line in
                                LabeledContent(line.name, value: line.title).font(.caption)
                            }
                        }.font(.footnote)
                    }
                } else {
                    Text("还没有实测过。").font(.subheadline).foregroundStyle(.secondary)
                }
                if item.testable && !model.localOnly {
                    Button { Task { await model.retest(item) } } label: {
                        BusyLabel(title: "重新实测", symbol: "bolt", busy: model.isBusy("usable:" + item.id))
                    }.font(.subheadline).disabled(!model.canAct || model.isBusy("usable:" + item.id))
                    Text("最多试 \(Bench.probeModels) 个模型、发 \(Bench.probeModels) 次请求，可能花一点钱。").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder func assessment(_ item: KeyItem) -> some View {
        if item.testable && !item.missingURL && !model.localOnly && (model.overview.server.build ?? 0) >= 14 {
            Card {
                NavigationLink {
                    FingerprintView(model: model, initial: item.id)
                } label: {
                    HStack {
                        Label("核对模型身份", systemImage: "touchid").font(.headline)
                        Spacer()
                        Text(item.isRelay ? "中转站 · " + String(item.models.count) + " 个" : item.authorization?.badge ?? "官方验权")
                            .font(.subheadline)
                        Image(systemName: "chevron.right")
                    }
                }
            }
        }
    }

    func models(_ item: KeyItem) -> some View {
            VStack(alignment: .leading, spacing: 10) {
                Text(unlisted(item).count < item.models.count ? "另外列出、没实测的 · \(unlisted(item).count)" : "服务商列出的模型 · \(item.models.count)")
                    .font(.headline)
                if item.models.isEmpty { Text("尚未取得模型列表").font(.subheadline).foregroundStyle(.secondary) }
                else {
                    Text("点一下复制模型名。列出不代表一定能调用。").font(.caption).foregroundStyle(.secondary)
                    ForEach(unlisted(item), id: \.self) { name in
                        Button { pick(name) } label: {
                            HStack {
                                Text(name).font(.system(.subheadline, design: .monospaced)).multilineTextAlignment(.leading)
                                Spacer()
                                if let p = item.fingerprint(name) { Pill(text: p.badge, color: Verdict.color(p.verdict)) }
                                if selected(item) == name { Image(systemName: "checkmark.circle.fill") }
                            }.frame(minHeight: 34).contentShape(Rectangle())
                        }.foregroundStyle(selected(item) == name ? Palette.accent : Color.primary)
                    }
                }
            }
    }

}

struct Balance: View {
    let model: AppModel
    let item: KeyItem
    @State private var usage = false
    var body: some View {
        let q = item.quota
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(q.name ?? "剩余额度").font(.headline)
                    if model.isDemo { Text("示例").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Text(q.isAvailable ? (q.checkedAt == nil ? "暂无更新时间" : Ago.text(q.checkedAt) + "更新")
                         : q.lastSuccessAt.map { "上次查到是" + Ago.text($0) } ?? "")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let primary = item.duplicateOf {
                    Text(item.isExtraCopy ? "与「" + (model.item(primary)?.label ?? "同一线路") + "」重复，已跳过汇总和自动查询，请手动合并。" : "存在重复记录，仅本条参与汇总和自动查询。")
                        .font(.footnote).foregroundStyle(Palette.warn)
                }
                if q.stale, let at = q.lastSuccessAt {
                    Text("上次成功 " + at.formatted(date: .abbreviated, time: .shortened) + " · 已过期")
                        .font(.footnote).foregroundStyle(Palette.warn)
                }
                if q.isAvailable && !item.missingURL {
                    if q.otherWallet != nil {
                        Text((q.unit ?? "") + " 钱包 · 两币分别显示，历史仅含本钱包")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(alignment: .firstTextBaseline) {
                        Text(item.quotaBrief).font(.largeTitle.weight(.semibold)).monospacedDigit().minimumScaleFactor(0.7)
                        Spacer()
                        if let used = q.used { Text("已用 " + QuotaFormat.amount(used, unit: q.unit)).font(.footnote).foregroundStyle(.secondary) }
                    }
                    if let reset = q.resetAt {
                        LabeledContent("下次重置", value: reset.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                    }
                    if let expiry = q.expiresAt {
                        LabeledContent("额度到期", value: expiry.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                    }
                    ForEach(q.kind == "spendable" ? 0..<0 : q.details.indices, id: \.self) { index in
                        let detail = q.details[index]
                        VStack(alignment: .leading, spacing: 4) {
                            LabeledContent(q.otherWallet != nil ? detail.unit + " · " + detail.name : detail.name, value: QuotaFormat.amount(detail.remaining, unit: detail.unit))
                                .font(.subheadline.weight(.medium)).monospacedDigit()
                            if let used = detail.used {
                                Text("已用 " + QuotaFormat.amount(used, unit: detail.unit)).font(.caption).foregroundStyle(.secondary)
                            }
                            if let date = Wire.date(detail.expires_at) {
                                Text("到期 " + date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                            }
                            if let date = Wire.date(detail.reset_at) {
                                Text("重置 " + date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !q.reason.isEmpty { Text(q.reason).font(.footnote).foregroundStyle(Palette.warn) }
                    if !q.unlimited, let left = q.fractionLeft { QuotaBar(fraction: left, color: item.isLowQuota(model.prefs) ? Palette.warn : Palette.accent, height: 4) }
                } else {
                    Text(item.quotaBrief).font(.title3.bold())
                    if !q.reason.isEmpty { Text(q.reason).font(.subheadline).foregroundStyle(.secondary) }
                }
                if q.delta != nil {
                    Text(q.movement).font(.subheadline.weight(.medium)).monospacedDigit()
                    HStack {
                        Text("今日估耗 " + q.dailyText)
                        Spacer()
                        Text(q.runway)
                    }.font(.caption).foregroundStyle(.secondary)
                }
                if !item.testable && !item.missingURL && !model.localOnly && !item.isPhoneOwn {
                    Text("后端没有把这把列为可测试。点「修改」核对地址；不需要把 Key 发给任何人。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if item.testable && !item.missingURL && !model.localOnly && !item.isPhoneOwn {
                    if !item.watch {
                        Text("这把钥匙的自动刷新未开启。").font(.footnote).foregroundStyle(Palette.warn)
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { clock in
                        let next = q.nextManual(clock.date)
                        if let next {
                            let limited = (q.cooldownUntil ?? .distantPast) > clock.date
                            let waiting = (q.retryAt ?? .distantPast) > clock.date
                            Text((limited ? "人太多要排队" : waiting ? "暂缓重试" : "今日已手动查询") + " · 下次可查 " +
                                 next.formatted(date: .abbreviated, time: .standard))
                                .font(.caption).foregroundStyle(Palette.warn)
                        }
                        Button {
                            Task { await model.check(item, what: ["quota"]) }
                        } label: {
                            BusyLabel(title: "手动查余额 · 每日一次", symbol: "arrow.clockwise", busy: model.isBusy("check:" + item.id))
                        }.font(.subheadline).disabled(next != nil || !model.canAct || model.isBusy("check:" + item.id))
                    }
                }
                if q.history.count > 1 {
                    if q.history.compactMap(\.used).count > 1 {
                        Picker("走势", selection: $usage) {
                            Text("剩余额度").tag(false)
                            Text(q.kind == "allowance" ? "窗口已用" : "累计用量").tag(true)
                        }.pickerStyle(.segmented)
                    }
                    if q.history.compactMap({ usage ? $0.used : $0.remaining }).count > 1 {
                        Chart(q.history) { point in
                            if let value = usage ? point.used : point.remaining {
                                LineMark(x: .value("日期", point.at), y: .value(q.unit ?? "额度", value))
                                    .foregroundStyle(Palette.accent).lineStyle(StrokeStyle(lineWidth: 2.5))
                                    .interpolationMethod(.monotone)
                            }
                        }.chartYScale(domain: .automatic(includesZero: false)).chartXAxis {
                            AxisMarks(values: .automatic(desiredCount: 4)) { _ in AxisValueLabel(format: .dateTime.month(.defaultDigits).day()) }
                        }.frame(height: 115)
                    } else { Text("该指标暂无连续记录").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }
}

private struct Ledger: View {
    let item: KeyItem
    @State private var limit = 5
    var body: some View {
        let q = item.quota
        if !q.events.isEmpty || q.history.count > 1 {
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    if !q.events.isEmpty {
                        Text("状态变化").font(.headline)
                        ForEach(q.events.indices.reversed(), id: \.self) { i in
                            LabeledContent(q.events[i].text, value: Ago.text(Wire.date(q.events[i].at)))
                                .font(.caption)
                        }
                    }
                    if q.history.count > 1 {
                        Text("余额明细").font(.headline)
                        ForEach(q.history.indices.dropFirst().reversed().prefix(limit), id: \.self) { n in
                            let a = q.history[n - 1]
                            let b = q.history[n]
                            if let start = a.remaining, let end = b.remaining {
                                HStack {
                                    Text(b.at.formatted(.dateTime.month().day().hour().minute()))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(QuotaFormat.amount(end, unit: q.unit))
                                    if q.reset(between: a, and: b) {
                                        Text("重置").foregroundStyle(.secondary)
                                    } else {
                                        ChangeLabel(value: end - start, unit: q.unit)
                                    }
                                }.font(.caption.monospacedDigit())
                            }
                        }
                        if limit + 1 < q.history.count {
                            Button("查看更多") { limit += 24 }.font(.footnote)
                        }
                        Text("今日按后端当地查询时间归账，优先用累计用量差，否则只计余额下降。按近 7 天已采样时段估算，充值不算消费。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

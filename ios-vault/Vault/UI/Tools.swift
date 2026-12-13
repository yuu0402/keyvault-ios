import SwiftUI
import Charts

struct FingerprintView: View {
    let model: AppModel
    let initial: String?
    @State private var picked = ""
    @State private var expanded = ""
    @State private var manual = ""
    @State private var pending: [String] = []
    @State private var target: KeyItem?
    @Environment(\.scenePhase) private var phase

    private var choices: [KeyItem] {
        KeyOrder.sorted(model.keys.filter { $0.testable && !$0.missingURL && !$0.isDirect })
    }
    private var selected: KeyItem? {
        choices.first { $0.id == (picked.isEmpty ? initial : picked) } ?? choices.first { $0.isRelay } ?? choices.first
    }
    private var busy: Bool { model.isBusy("scan") }
    private var locked: Bool {
        busy || !model.canAct || model.localOnly || (model.overview.server.build ?? 0) < 16 || model.isBusy("race")
            || model.isBusy("check:" + (selected?.id ?? ""))
    }
    private func ask(_ item: KeyItem, _ names: [String]) {
        pending = item.isRelay ? Bench.fingerprintJobs(names, used: item.fingerprintToday) : names
        target = item
    }

    var body: some View {
        Page(model: model) {
            if let item = selected {
                chooser(item)
                if (model.overview.server.build ?? 0) < 16 {
                    Text("请先更新后端，再来核对。").foregroundStyle(Palette.warn)
                }
                if busy {
                    HStack {
                        ProgressView()
                        Text(model.scanning).lineLimit(1).font(.footnote)
                        Spacer()
                        Button("停止") { model.stopScan = true }
                    }
                }
                if item.isRelay { relay(item) } else { official(item) }
            } else {
                EmptyNote(symbol: "key", title: "还没有自己的钥匙", detail: "在「资产库」点右上角的 + 添加，不需要发给任何人。")
                Button("去资产库添加") { model.tab = .library }.buttonStyle(.borderedProminent)
            }
        }
        .navigationTitle("核对模型身份").navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if model.isDemo && model.launchScreen == "evidence" { expanded = "gpt-5" }
        }
        .onDisappear { model.stopScan = true }
        .onChange(of: phase) { _, next in if next == .background { model.stopScan = true } }
        .confirmationDialog("向本站发起调用？可能计费。",
            isPresented: Binding(get: { target != nil }, set: { if !$0 { target = nil } }),
            titleVisibility: .visible, presenting: target) { snapshot in
            Button(snapshot.isRelay ? "开始识别" : "只验权") {
                guard selected == snapshot, !pending.isEmpty else { return }
                let jobs = pending
                Task { await model.scan(snapshot, names: jobs) }
            }
        } message: { snapshot in
            Text(snapshot.hostText + " · " + snapshot.maskedKey + "\n" +
                 (!snapshot.isRelay ? "只问一次，很短，不核对身份。"
                  : pending.isEmpty ? "今天这把已经到上限（\(Bench.fingerprintModels) 个模型、\(Bench.fingerprintRequests) 次请求），明天再试。"
                  : "这次 \(pending.count) 个模型，最多发 \(pending.count * 2) 次请求，每次很短。\n" + pending.joined(separator: "、")))
        }
    }

    private func chooser(_ item: KeyItem) -> some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Menu {
                        ForEach([true, false], id: \.self) { relay in
                            Section(relay ? "中转站" : "官方") {
                                ForEach(choices.filter { $0.isRelay == relay }) { key in
                                    Button(key.displayName + " · " + key.maskedKey) {
                                        picked = key.id; manual = ""; expanded = ""
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack {
                            BrandTile(item: item, size: 40)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(item.displayName).font(.headline).foregroundStyle(Color.primary)
                                    Image(systemName: "chevron.up.chevron.down").font(.caption.bold())
                                }
                                Text(item.hostText + " · " + item.maskedKey).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.disabled(locked)
                    Spacer(minLength: 0)
                    Pill(text: item.isRelay ? "中转站" : "官方", color: Palette.accent)
                }
                Divider()
                HStack {
                    Text(item.quotaBrief).font(.footnote.weight(.medium)).lineLimit(1)
                    Spacer()
                    Button("刷新模型列表", systemImage: "arrow.clockwise") {
                        Task { await model.check(item, what: ["catalog"]) }
                    }.font(.footnote).disabled(locked)
                }
            }
        }
    }

    @ViewBuilder private func official(_ item: KeyItem) -> some View {
        let list = Bench.chats(item)
        let name = manual.trimmingCharacters(in: .whitespacesAndNewlines)
        Card {
            VStack(alignment: .leading, spacing: 14) {
                Label("官方钥匙 · 只验权", systemImage: "checkmark.shield").font(.headline)
                if let auth = item.authorization {
                    Text(auth.badge).font(.title.bold()).foregroundStyle(Verdict.color(auth.verdict))
                    Text(auth.summary).font(.subheadline)
                    Text(auth.model + " · " + Ago.text(auth.date)).font(.footnote.monospaced()).foregroundStyle(.secondary)
                    Divider()
                }
                Text("确认指定模型的调用权限，不出题、不核对身份。其他模型的权限可能不同。")
                    .font(.subheadline).foregroundStyle(.secondary)
                HStack {
                    TextField("自动选低价型号，或输入名称", text: $manual)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder)
                    Menu("模型", systemImage: "list.bullet") {
                        Button("自动选择") { manual = "" }
                        ForEach(list, id: \.self) { m in Button(m) { manual = m } }
                    }.labelStyle(.iconOnly)
                }
                Button { ask(item, [name]) } label: {
                    Text("验证调用权限").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).disabled(locked)
                Text("最多问 1 次，很短，可能花一点钱").font(.caption).foregroundStyle(.secondary)
            }
        }
        footnote
    }

    private var footnote: some View {
        Text((model.isDemo ? "离线示例  ·  " : "") + "类型按服务地址判断。")
            .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private func relay(_ item: KeyItem) -> some View {
        let chats = Bench.chats(item)
        let top = Bench.flagships(item)
        let chatSet = Set(chats)
        let hits = item.fingerprints.filter { $0.verdict == "match" }.count
        let weak = item.fingerprints.filter { ["downgraded", "swapped", "suspect"].contains($0.verdict) }.count
        let bad = item.fingerprints.filter { $0.verdict == "unavailable" }.count
        HStack(spacing: 10) {
            Button { ask(item, top) } label: {
                Label("一键测顶级模型", systemImage: "crown.fill").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).disabled(top.isEmpty || locked)
            Button("测前 \(Bench.fingerprintModels) 个") { ask(item, chats) }.buttonStyle(.bordered)
                .disabled(chats.isEmpty || locked)
        }.font(.subheadline.weight(.semibold)).controlSize(.large)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("吻合 \(hits)").foregroundStyle(Palette.good)
                Text("存疑 \(weak)").foregroundStyle(Palette.warn)
                Text("不可用 \(bad)").foregroundStyle(Palette.bad)
                Spacer()
                Text("旗舰 \(top.count) 款").foregroundStyle(.secondary)
            }.font(.subheadline.weight(.semibold))
            Text((model.isDemo ? "离线示例 · " : "") + "快速抽查 · 仅手动运行。“真”表示抽查吻合，不证明身份。点开查看依据或测单个模型。")
                .font(.caption).foregroundStyle(.secondary)
            if top.isEmpty && !chats.isEmpty {
                Text("列表中没有识别到旗舰型号，可手动选测。").font(.caption).foregroundStyle(.secondary)
            }
        }
        if item.catalog?.state == "partial" || item.catalog?.state == "unknown" {
            Text(item.catalog?.state == "partial" ? "站点列表不完整，仅检查已列出的型号。" : "列表刷新失败，当前显示上次的型号。")
                .font(.caption).foregroundStyle(Palette.warn)
        }
        if item.models.isEmpty {
            EmptyNote(symbol: "list.bullet", title: "暂无模型列表", detail: "请先刷新。仅向本站列出的对话模型发题。")
        }
        LazyVStack(spacing: 10) {
            ForEach(item.models, id: \.self) { name in
                modelCard(item, name, chatSet.contains(name), top.contains(name))
            }
        }
        footnote
    }

    private func ms(_ value: Int?) -> String { value.map { "\($0) ms" } ?? "—" }

    private func modelCard(_ item: KeyItem, _ name: String, _ chat: Bool, _ flagship: Bool) -> some View {
        let result = item.fingerprint(name)
        return Card(padding: 14) {
            VStack(alignment: .leading, spacing: 9) {
                Button {
                    withAnimation { expanded = expanded == name ? "" : name }
                    if expanded == name && result != nil && result?.evidence == nil {
                        Task { await model.evidence(item) }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(name).font(.subheadline.bold().monospaced()).lineLimit(2)
                            if flagship { Image(systemName: "crown.fill").font(.caption).foregroundStyle(Palette.accent).accessibilityLabel("旗舰") }
                            Spacer()
                            Pill(text: result?.badge ?? (chat ? "未识别" : "非对话"),
                                 color: Verdict.color(result?.verdict ?? ""))
                            Image(systemName: expanded == name ? "chevron.up" : "chevron.down").font(.caption).foregroundStyle(.secondary)
                        }
                        if let p = result {
                            HStack {
                                Label("反应 " + ms(p.first_ms), systemImage: "bolt")
                                Text("总耗时 " + ms(p.latency_ms))
                                Spacer()
                                Text(Ago.text(p.date))
                            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(p.summary).font(.footnote).foregroundStyle(p.risk ? Verdict.color(p.verdict) : Color.secondary)
                        } else if !chat {
                            Text("不适用文本探针，不发请求。").font(.caption).foregroundStyle(.secondary)
                        }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                if expanded == name && chat {
                    Divider()
                    if model.isBusy("evidence") { ProgressView() }
                    if let proof = result?.evidence {
                        ForEach(Array(proof.enumerated()), id: \.offset) { _, text in
                            Text("· " + text).font(.footnote).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    HStack {
                        Button(result == nil ? "测单个模型" : "重新测试") { ask(item, [name]) }
                        Spacer()
                    }.font(.subheadline).disabled(locked)
                }
            }
        }
    }
}

struct TestView: View {
    @Bindable var model: AppModel
    @State private var prompt = "你好，请用一句话介绍自己。"
    @State private var result: TestResult?
    @State private var inputRate = "1"
    @State private var outputRate = "4"
    @State private var limit = 6
    @State private var lanes = 2
    @State private var only = ""
    @State private var historyID = ""
    @State private var sortRisk = false
    @FocusState private var focused: Bool

    var choices: [KeyItem] { KeyOrder.sorted(model.keys.filter { $0.testable && !$0.missingURL && !$0.isDirect }) }
    var key: KeyItem? { choices.first { $0.id == model.testItemID } ?? choices.first }
    var name: String { (model.testModel ?? key.flatMap { $0.bestModel ?? Bench.chats($0).first } ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    var ranked: [BenchLine] { BenchLine.ranked(choices) }
    var running: Bool { model.isBusy("race") }
    var locked: Bool { !model.canAct || model.localOnly || model.isBusy("scan") || running || model.isBusy("test") }
    var jobs: [BenchTarget] { Bench.plan(choices, only: only.isEmpty ? nil : only, limit: limit) }

    var body: some View {
        NavigationStack {
            Page(model: model) {
                Picker("测试方式", selection: $model.benchPage) {
                    Text("单条").tag("test")
                    Text("全体测速").tag("race")
                    Text("历史").tag("history")
                    Text("帮我挑").tag("best")
                }.pickerStyle(.segmented)
                if let item = key {
                    switch model.benchPage {
                    case "race": race
                    case "history": history
                    case "best": best
                    default: single(item)
                    }
                } else {
                    EmptyNote(symbol: "key", title: "还没有可测试的钥匙",
                              detail: "这里只测个人中转站。官方直连看首页的额度即可。")
                    Button("前往钥匙") { model.tab = .keys }.buttonStyle(.borderedProminent)
                }
            }
            .navigationTitle("测试")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if model.isDemo { Pill(text: "离线示例", color: Palette.accent) }
                    else if running { ProgressView() }
                }
            }
            .onChange(of: model.testItemID) { _, _ in result = nil }
            .onChange(of: name) { _, _ in result = nil }
            .onChange(of: model.loaded) { _, loaded in if !loaded { result = nil; prompt = "" } }
            .task(id: model.loaded) {
                #if targetEnvironment(simulator)
                if model.loaded, model.isDemo, model.launchScreen == "test", let item = key, result == nil, !model.isBusy("test") { await run(item) }
                #endif
            }

        }
    }

    @ViewBuilder func single(_ item: KeyItem) -> some View {
        Card {
            VStack(spacing: 12) {
                Menu {
                    ForEach(choices) { candidate in
                        Button(candidate.displayName + " · " + candidate.maskedKey) {
                            model.testItemID = candidate.id
                            model.testModel = nil
                            result = nil
                        }
                    }
                } label: {
                    HStack {
                        BrandTile(item: item, size: 38)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.displayName).font(.headline).foregroundStyle(Color.primary)
                            Text(item.hostText + " · " + item.maskedKey).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                    }
                }
                Divider()
                HStack {
                    Image(systemName: "cpu").foregroundStyle(.secondary)
                    TextField("输入模型名称", text: Binding(get: { model.testModel ?? name }, set: { model.testModel = $0 }))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Menu("模型", systemImage: "list.bullet") {
                        ForEach(item.models, id: \.self) { id in Button(id) { model.testModel = id } }
                        Button("刷新模型列表") { Task { await model.check(item, what: ["models"]) } }
                            .disabled(locked)
                    }.labelStyle(.iconOnly)
                }
            }
        }.disabled(model.isBusy("test"))
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    preset("问候", "你好，请用一句话介绍自己。")
                    preset("短题", Bench.question)
                    preset("推理", "三只猫三分钟抓三只老鼠，六只猫六分钟抓几只？只给答案。")
                    Spacer()
                    Button("清空") { prompt = ""; focused = true }
                }.font(.subheadline)
                TextField("写自己的问题…", text: $prompt, axis: .vertical)
                    .focused($focused).lineLimit(1...7).onChange(of: prompt) { _, _ in result = nil }
                HStack {
                    Text("回复最多 \(Bench.cap(for: prompt)) 字左右 · 可能花钱").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        focused = false
                        Task { await run(item) }
                    } label: { BusyLabel(title: "发送", symbol: "paperplane.fill", busy: model.isBusy("test")) }
                        .buttonStyle(.borderedProminent)
                        .disabled(locked || name.isEmpty || prompt.unicodeScalars.count > 2000 || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        if let result { reply(result, item) }
        if !model.localOnly && (model.overview.server.build ?? 0) >= 14 {
            NavigationLink { FingerprintView(model: model, initial: item.id) } label: {
                Label("核对模型身份", systemImage: "touchid")
            }
        }
    }

    func preset(_ label: String, _ value: String) -> some View {
        Button(label) { prompt = value; focused = false }.buttonStyle(.bordered).controlSize(.small)
            .tint(prompt == value ? Palette.accent : .secondary)
    }

    func run(_ item: KeyItem) async {
        let selected = name, question = prompt
        result = nil
        let response = await model.test(itemID: item.id, model: selected, prompt: question)
        if key?.id == item.id, selected == name, question == prompt { result = response }
    }

    func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline.bold().monospacedDigit()).lineLimit(1).minimumScaleFactor(0.65)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    func ms(_ number: Int?) -> String { number.map { "\($0) ms" } ?? "—" }
    func cost(_ r: TestResult) -> String {
        guard let i = Double(inputRate), let o = Double(outputRate),
              let amount = Bench.cost(r, input: i, output: o) else { return "—" }
        return String(format: "$%.6f", amount)
    }

    func reply(_ r: TestResult, _ item: KeyItem) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(r.ok ? "收到回复" : "测试失败", systemImage: r.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.headline).foregroundStyle(r.ok ? Palette.good : Palette.bad)
                    Spacer()
                    copy(item)
                }
                HStack {
                    stat("反应", ms(r.firstMs))
                    stat("总耗时", ms(r.latencyMs))
                    stat("示例估算", cost(r))
                }
                Text(r.ok ? r.reply : r.message).lineSpacing(3).textSelection(.enabled)
                if r.ok {
                    Text("输入 \(r.inputTokens.map(String.init) ?? "—") · 输出 \(r.outputTokens.map(String.init) ?? "—") 字  ·  \(r.modelReported)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    if r.firstMs == nil { Text("这次是整段返回的，没有反应时间。").font(.caption) }
                    if ["length","max_tokens"].contains(r.finish) { Text("已达输出上限").foregroundStyle(Palette.warn) }
                    if !r.reason.isEmpty { Text(r.reason).font(.caption).foregroundStyle(Verdict.color(r.verdict)) }
                    DisclosureGroup("调整示例单价 · 美元 / 百万字") {
                        HStack {
                            Text("输入"); TextField("单价", text: $inputRate)
                            Text("输出"); TextField("单价", text: $outputRate)
                        }.keyboardType(.decimalPad).textFieldStyle(.roundedBorder)
                        Text("按本站价格填写，仅本次会话使用。不计缓存和倍率。")
                    }.font(.caption)
                }
            }
        }
    }

    func copy(_ item: KeyItem) -> some View {
        Menu {
            Button("复制地址", systemImage: "link") { model.copyAddress(item) }
            Button("复制钥匙", systemImage: "key") { Task { await model.copyKey(item) } }
            Button("复制地址和钥匙", systemImage: "doc.on.doc") { Task { await model.copyPair(item) } }
        } label: {
            Image(systemName: "doc.on.doc").frame(width: 30, height: 32)
        }.accessibilityLabel("复制地址或钥匙").disabled(!model.canAct)
    }

    struct Row: Identifiable {
        let line: BenchLine
        let ok: Bool
        let total: Int?
        let first: Int?
        let detail: String
        var id: String { line.id }
        let verdict: String
        var risk: Bool { ["suspect","swapped","downgraded","unavailable"].contains(verdict) }
    }

    var rows: [Row] {
        var values = [Row]()
        if model.plannedCount > 0 {
            for (job, r) in model.roundResults {
                guard let item = model.item(job.key), item.testable else { continue }
                let line = BenchLine(item: item, name: job.name)
                values.append(Row(line: line, ok: r.ok, total: r.latencyMs, first: r.firstMs,
                                  detail: r.ok ? r.reason : r.message,
                                  verdict: item.isRelay || line.verdict == "unavailable" ? line.verdict : r.verdict))
            }
        } else {
            for line in ranked {
                guard let p = line.points.last(where: { $0.kind == "short" || ($0.kind == "probe" && line.item.fingerprint(line.name) != nil) }) else { continue }
                values.append(Row(line: line, ok: p.ok, total: p.latency_ms, first: p.first_ms, detail: p.reason, verdict: line.verdict))
            }
        }
        return values.sorted {
            if $0.ok != $1.ok { return $0.ok }
            if sortRisk && $0.risk != $1.risk { return $0.risk }
            if $0.total != $1.total { return ($0.total ?? .max) < ($1.total ?? .max) }
            return $0.id < $1.id
        }
    }

    @ViewBuilder var race: some View {
        let list = rows
        let count = jobs.count
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Menu {
                        Button("全部钥匙 · 每把一个模型") { only = "" }
                        ForEach(choices) { item in
                            Button(item.displayName + " · 多模型") { only = item.id }
                        }
                    } label: {
                        Label(only.isEmpty ? "全部钥匙" : model.item(only)?.displayName ?? "重新选择", systemImage: "chevron.down.circle")
                            .font(.headline).lineLimit(1)
                    }.disabled(running)
                    Spacer()
                    if running {
                        Button("停止后续") { model.stopRound = true }.disabled(model.stopRound)
                    } else {
                        Button("一键测速", systemImage: "bolt.fill") {
                            let plan = jobs
                            Task { await model.race(plan, lanes: lanes) }
                        }.buttonStyle(.borderedProminent).disabled(locked || count == 0)
                    }
                }
                if running {
                    ProgressView(value: Double(model.roundResults.count), total: Double(max(1,model.plannedCount)))
                }
                DisclosureGroup("本轮 \(count) 条 · 并发 \(only.isEmpty ? lanes : 1) · 每条回复最多 \(Bench.testCap) 字左右") {
                    Stepper("每轮最多 \(limit) 条", value: $limit, in: 1...12)
                    Stepper("并发上限 \(lanes)", value: $lanes, in: 1...3)
                    ForEach(jobs) { job in
                        Text((model.item(job.key)?.displayName ?? "") + " · " + job.name).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.disabled(running).font(.subheadline)
                Text("每条只发一道算术题，不重试。优先未测或较早测的线路；同钥匙串行。可能计费。")
                    .font(.caption).foregroundStyle(.secondary)
                let missing = choices.filter { Bench.chats($0).isEmpty }
                if !missing.isEmpty {
                    Menu("跳过 \(missing.count) 把无对话型号的钥匙 · 刷新") {
                        ForEach(missing) { item in
                            Button(item.displayName) { Task { await model.check(item, what: ["models"]) } }
                        }
                    }.font(.caption).disabled(locked)
                }
            }
        }
        HStack {
            Text(model.plannedCount == 0 ? "最近测速" : "本轮 \(list.count)/\(model.plannedCount)").font(.headline)
            Text("\(list.filter(\.ok).count) 成功").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button(sortRisk ? "可疑优先" : "耗时优先", systemImage: "arrow.up.arrow.down") { sortRisk.toggle() }.font(.caption)
        }
        if list.isEmpty {
            EmptyNote(symbol: "speedometer", title: "等你开始测速", detail: "先在单条测试中刷新支持的模型。")
        } else {
            Card(padding: 12) {
                VStack(spacing: 10) {
                    ForEach(list) { row in
                        if row.id != list.first?.id { Divider() }
                        HStack(spacing: 7) {
                            Button { historyID = row.id; model.benchPage = "history" } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(row.line.item.displayName).font(.subheadline.weight(.semibold))
                                    Text(row.line.name).font(.caption).foregroundStyle(.secondary)
                                }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.plain)
                            VStack(alignment: .trailing, spacing: 3) {
                                Text(ms(row.total)).font(.subheadline.bold())
                                Text("反应 " + ms(row.first)).font(.caption2).foregroundStyle(.secondary)
                            }.monospacedDigit()
                            Pill(text: row.ok || row.verdict == "unavailable" ? Verdict.title(row.verdict) : "失败",
                                 color: row.ok ? Verdict.color(row.verdict) : Palette.bad)
                            copy(row.line.item)
                        }
                        if !row.ok || row.risk {
                            Text(row.ok && row.line.verdict == row.verdict ? row.line.reason : row.detail).font(.caption).foregroundStyle(Palette.warn)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder var history: some View {
        let lines = ranked
        if let line = lines.first(where: { $0.id == historyID }) ?? lines.first {
            let points = Array(line.points.filter { $0.kind != "probe" }.suffix(12))
            Card {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Menu {
                            ForEach(lines) { value in
                                Button(value.item.displayName + " · " + value.name) { historyID = value.id }
                            }
                        } label: {
                            Label(line.item.displayName + " · " + line.name, systemImage: "chevron.down.circle")
                                .font(.headline).lineLimit(2)
                        }
                        Spacer()
                        copy(line.item)
                    }
                    HStack {
                        stat("近 7 天成功率", line.samples.isEmpty ? "—" : "\(line.percent)%")
                        stat("耗时中位数", ms(line.median))
                        stat("有效样本", "\(line.samples.count) 次")
                    }
                    if !points.isEmpty {
                        Chart {
                            ForEach(points.indices, id: \.self) { i in
                                let point = points[i]
                                if point.ok, let total = point.latency_ms {
                                    LineMark(x: .value("次序", i), y: .value("毫秒", total))
                                        .foregroundStyle(Palette.accent).symbol(.circle)
                                    if let first = point.first_ms {
                                        PointMark(x: .value("次序", i), y: .value("毫秒", first))
                                            .foregroundStyle(Palette.good)
                                    }
                                } else {
                                    PointMark(x: .value("次序", i), y: .value("毫秒", 0))
                                        .foregroundStyle(Palette.bad).symbol(.cross)
                                }
                            }
                        }.chartXAxis(.hidden).frame(height: 122)
                        HStack {
                            Text("● 总耗时").foregroundStyle(Palette.accent)
                            Text("● 反应").foregroundStyle(Palette.good)
                            Text("× 失败").foregroundStyle(Palette.bad)
                            Spacer()
                            Text("最近 \(points.count) 次 →").foregroundStyle(.secondary)
                        }.font(.caption)
                    }
                    Text("统计取近 10 次短题，无短题时用单测。曲线包含两者，不含多题核验。").font(.caption).foregroundStyle(.secondary)
                }
            }
            SectionTitle(title: "逐次记录", trailing: "再测一次") { model.openTest(item: line.item, model: line.name) }
            Card {
                VStack(spacing: 12) {
                    ForEach(Array(line.points.indices.reversed()), id: \.self) { i in
                        let p = line.points[i]
                        if i != line.points.indices.last { Divider() }
                        DisclosureGroup {
                            Text(p.reason).frame(maxWidth: .infinity, alignment: .leading)
                            Text("反应 \(ms(p.first_ms)) · 输入 \(p.input_tokens.map(String.init) ?? "—") / 输出 \(p.output_tokens.map(String.init) ?? "—")")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            HStack {
                                Text(p.kind == "probe" ? "核验" : p.kind == "short" ? "短题" : "单测")
                                Text(p.date.formatted(.dateTime.month().day().hour().minute())).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Text(ms(p.latency_ms)).monospacedDigit()
                                Pill(text: p.ok || p.kind == "probe" ? Verdict.title(p.verdict) : "失败",
                                     color: p.ok || p.kind == "probe" ? Verdict.color(p.verdict) : Palette.bad)
                            }.font(.footnote)
                        }.font(.caption)
                    }
                }
            }
        } else {
            EmptyNote(symbol: "chart.xyaxis.line", title: "还没有历史", detail: "完成一次测试后，后端会加密保存指标，不保存问题和回复。")
        }
    }

    @ViewBuilder var best: some View {
        let lines = ranked
        if let top = lines.first(where: \.eligible) {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("建议默认线路", systemImage: "sparkles").font(.subheadline.weight(.semibold)).foregroundStyle(Palette.accent)
                        Spacer()
                        Text("\(top.score) 分").font(.headline.monospacedDigit()).foregroundStyle(Palette.accent)
                    }
                    Divider()
                    Text(top.item.displayName).font(.title3.weight(.semibold))
                    Text(top.name + "  ·  " + top.item.maskedKey).font(.subheadline.monospaced()).foregroundStyle(.secondary)
                    Text("成功率 \(top.percent)%  ·  中位 \(ms(top.median))  ·  \(top.samples.count) 次测速")
                        .font(.subheadline)
                    if !top.item.quota.isAvailable {
                        Text("余额未知，请在切换前核对额度").font(.caption).foregroundStyle(.secondary)
                    } else if top.item.quota.unlimited {
                        Text("密钥不限额，不代表账户无限额").font(.caption).foregroundStyle(.secondary)
                    } else if top.item.quota.otherWallet != nil {
                        Text(top.item.quotaBrief + " · " + (top.item.quota.detailSummary ?? "")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        } else {
            EmptyNote(symbol: "shield.lefthalf.filled", title: "暂无可靠推荐", detail: "中转站需近 7 天身份核对吻合，官方需短题成功。可疑、降级、不可用或过期均不推荐。")
            Button("去全体测速") { model.benchPage = "race" }.buttonStyle(.borderedProminent)
        }
        SectionTitle(title: "近 7 天 · 线路评分")
        Text("近 10 次短题（无短题时用身份核对的实测）成功率占 50 分，耗时中位数占 30 分（3 秒起为零），完整核验符合加 20 分，仅短题符合加 12 分。单测只作参考。")
            .font(.caption).foregroundStyle(.secondary)
        ForEach(lines) { line in
            Card(padding: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        BrandTile(item: line.item, model: line.name, size: 34)
                        Button { historyID = line.id; model.benchPage = "history" } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(line.item.displayName).font(.subheadline.bold())
                                Text(line.name).font(.caption).foregroundStyle(.secondary)
                            }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain)
                        Pill(text: line.item.fingerprint(line.name)?.badge ?? Verdict.title(line.verdict), color: Verdict.color(line.verdict))
                        Text("\(line.score)").font(.title3.bold().monospacedDigit())
                        copy(line.item)
                    }
                    ProgressView(value: Double(line.score), total: 100).tint(line.eligible ? Palette.accent : .secondary)
                    Text(line.eligible ? "\(line.percent)% 成功 · \(ms(line.median)) · \(line.reason)" : "不推荐 · " + line.reason)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct AlertsView: View {
    let model: AppModel
    @State private var important = false
    var body: some View {
        NavigationStack {
            Page(model: model) {
                let alerts = model.alerts.filter { !important || $0.severity != "info" }
                Picker("提醒范围", selection: $important) {
                    Text("全部 · \(model.alerts.count)").tag(false)
                    Text("需要处理 · \(model.alerts.filter { $0.severity != "info" }.count)").tag(true)
                }.pickerStyle(.segmented)
                if alerts.isEmpty {
                    EmptyNote(symbol: "checkmark.circle", title: "暂时没有提醒", detail: "额度、到期和检测状态有变化时，会显示在这里。")
                }
                ForEach(alerts) { alert in row(alert) }
            }
            .navigationTitle("提醒中心")
            .toolbar { Button("提醒设置", systemImage: "slider.horizontal.3") { model.tab = .settings } }
        }
    }
    func row(_ alert: VaultAlert) -> some View {
        let color = alert.severity == "critical" ? Palette.bad : alert.severity == "warn" ? Palette.warn : Palette.accent
        let icon = ["low_quota":"gauge.with.dots.needle.33percent", "expiring":"calendar.badge.clock",
                    "stale":"clock.arrow.circlepath", "missing_url":"link.badge.plus",
                    "swapped":"exclamationmark.shield.fill", "suspect":"questionmark.diamond.fill"][alert.kind] ?? "bell.fill"
        return Card {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon).foregroundStyle(color).font(.title3.weight(.medium))
                    .frame(width: 40, height: 40).background(color.opacity(0.13), in: Circle())
                VStack(alignment: .leading, spacing: 8) {
                    Button { if let id = alert.itemID { model.open(itemID: id) } } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(alert.title).font(.headline)
                            Text(alert.detail).font(.subheadline).foregroundStyle(.secondary)
                        }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain)
                    HStack {
                        Text(Ago.text(alert.at)).foregroundStyle(.secondary)
                        Spacer()
                        Button("忽略") { Task { await model.dismiss(alert) } }.disabled(!model.canAct)
                        if model.item(alert.itemID) != nil {
                            Button("查看") { if let id = alert.itemID { model.open(itemID: id) } }.bold().padding(.leading, 8)
                        }
                    }.font(.footnote).frame(minHeight: 28)
                }
            }
        }
    }
}

struct SettingsView: View {
    let model: AppModel
    @State private var token = ""
    @State private var forget = false
    @State private var addingLocation = false
    @AppStorage("requireOwnerUnlock") private var lockEnabled = false
    @AppStorage("showDetails") private var showDetails = false
    @Environment(\.scenePhase) private var lockPhase
    @State private var changingLock = false
    @State private var lockAttempt = UUID()
    @State private var removing: VaultSource?
    @AppStorage("keysStayOnPhone") private var keysStayOnPhone = false
    @State private var prefs = VaultPrefs()

    var body: some View {
        NavigationStack {
            Form { Group {
                if model.loaded && !model.phoneOnly && !model.localOnly && (model.overview.server.build ?? 0) >= 11 {
                    Section {
                        let watched = model.keys.filter(\.watch).count
                        if watched == 0 {
                            Label("暂无自动查询的钥匙", systemImage: "clock.arrow.circlepath")
                        } else {
                            Picker(selection: $prefs.refreshMinutes) {
                                ForEach([30, 60, 120, 240, 360, 720, 1440], id: \.self) { n in
                                    Text(n < 60 ? "每 30 分钟" : "每 \(n / 60) 小时").tag(n)
                                }
                            } label: { Label("自动查余额", systemImage: "clock.arrow.circlepath") }
                            LabeledContent("已开启", value: "\(watched) 把钥匙")
                        }
                        if prefs.refreshMinutes != model.prefs.refreshMinutes {
                            Button("保存刷新间隔") {
                                var updated = model.prefs
                                updated.refreshMinutes = prefs.refreshMinutes
                                Task { await model.save(prefs: updated) }
                            }.disabled(!model.canAct || model.isBusy("prefs"))
                        }
                    } header: { Text("余额助手") } footer: {
                        Text("由后端定时查询。不会自动发起付费测试。")
                    }
                }
                BackendSection(model: model)
                Section {
                    Toggle(isOn: Binding(get: { lockEnabled }, set: { desired in
                        guard !changingLock, desired != lockEnabled else { return }
                        changingLock = true
                        let id = lockAttempt
                        Task {
                            let verified = (try? await DeviceSecurity.authenticate()) != nil
                            guard lockAttempt == id else { return }
                            changingLock = false
                            guard verified, lockPhase != .background else {
                                model.show(.failure, "身份未确认，应用锁设置未更改")
                                return
                            }
                            lockEnabled = desired
                        }
                    })) {
                        Label("应用锁", systemImage: "faceid")
                    }.disabled(changingLock)
                    .onChange(of: lockPhase) { _, phase in
                        if phase == .background { lockAttempt = UUID(); changingLock = false }
                    }
                } header: { Text("隐私与安全") } footer: {
                    Text(model.isDemo ? "模拟器仅演示锁屏，不验证身份。" : "开启后，回到这个 App 要先用面容、指纹或设备密码解锁。")
                }
                Section {
                    Toggle(isOn: $keysStayOnPhone) { Label("Key 只在本机粘贴", systemImage: "iphone") }
                } header: { Text("复制") } footer: {
                    Text("关着时，复制的 Key 可以在你的电脑上粘贴，10 分钟后清掉。密码、备注和恢复码只在本机，2 分钟后清掉。")
                }
                if model.loaded {
                    // Thresholds, sync notes and server locations mean nothing without a server.
                    if showDetails && !model.phoneOnly {
                    Section("额度与筛选") {
                        Stepper("低额度阈值 \(prefs.lowQuotaPercent)%", value: $prefs.lowQuotaPercent, in: 0...100)
                        Stepper("\(prefs.staleDays) 天未使用", value: $prefs.staleDays, in: 1...3650)
                        if AppTab.remindersEnabled {
                            Stepper("到期前 \(prefs.expiryDays) 天", value: $prefs.expiryDays, in: 0...3650)
                            Toggle("后端通知", isOn: $prefs.macNotify)
                        }
                        Text(model.localOnly ? "仅本地模式，不访问服务商。" : "首页每分钟同步后端记录。核对模型身份只在手动点时运行，余额刷新不会触发。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("保存设置") {
                            let updated = prefs
                            Task { await model.save(prefs: updated) }
                        }.disabled(model.prefs == prefs || !model.canAct || model.isBusy("prefs"))
                    }
                    Section("VPS 凭据位置") {
                        Button("登记位置", systemImage: "plus") { addingLocation = true }.disabled(!model.canAct)
                        Text(model.localOnly || model.isDemo ? "仅保存位置说明，不连接服务器或读取文件。" : "只在手动操作时同步已登记的加密导出文件。").font(.footnote).foregroundStyle(.secondary)
                        ForEach(model.overview.sources) { source in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(source.label).bold()
                                Text(source.host + " · " + source.path).font(.caption.monospaced())
                                if let key = model.item(source.itemID) { Text(key.displayName).font(.subheadline) }
                                Text(source.detail).font(.footnote).foregroundStyle(.secondary)
                                if !model.localOnly && !model.isDemo {
                                    Text("上次同步 · " + Ago.text(source.syncedAt)).font(.caption)
                                    Button("立即同步", systemImage: "arrow.triangle.2.circlepath") {
                                        Task { await model.sync(source) }
                                    }.buttonStyle(.borderless).disabled(!model.canAct || model.isBusy("source:" + source.id))
                                }
                                Button("移除登记", role: .destructive) { removing = source }
                                    .buttonStyle(.borderless).disabled(!model.canAct)
                            }
                        }
                    }
                    }
                }
                UpdateSection(model: model)
                if !model.phoneOnly {
                    Section {
                        Toggle(isOn: $showDetails) { Label("显示详细数据", systemImage: "list.bullet.rectangle") }
                    } footer: {
                        Text("打开后底部多出“钥匙”和“测速”两页。平时不用开。")
                    }
                }
            }.listRowBackground(Palette.card) }
                .scrollContentBackground(.hidden).background(Palette.canvas)
                .navigationTitle("设置")
                .sheet(isPresented: $addingLocation) { LocationForm(model: model) }
                .alert("移除这条位置登记？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { source in
                    Button("确认移除", role: .destructive) { Task { await model.delete(source) } }
                    Button("取消", role: .cancel) {}
                }
                .onAppear { prefs = model.prefs }
                .onChange(of: model.prefs) { _, value in prefs = value }
        }
    }
}

import SwiftUI
import Charts

struct Page<Content: View>: View {
    let model: AppModel
    @ViewBuilder var content: Content
    var body: some View {
        ConnectionGate(model: model) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !model.canAct {
                        Button { Task { await model.reload() } } label: {
                            Label("上次同步的数据 · 点此重连", systemImage: "wifi.exclamationmark")
                        }.foregroundStyle(Palette.warn)
                    }
                    content
                }
                .padding(.horizontal, Metric.gutter).padding(.vertical, 10)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Palette.canvas)
            .refreshable { await model.reload() }
        }
    }
}

struct HomeView: View {
    @Bindable var model: AppModel
    @AppStorage("copyPick") private var picked = ""
    @State private var want = Simple.Want.all
    /// The key the tile is showing; it stays until it is gone or refused, whatever its light does.
    @State private var held = ""
    @State private var backup = ""

    var body: some View {
        NavigationStack(path: $model.homePath) {
            ConnectionGate(model: model) {
                let keys = model.keys
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        OfflineLine(model: model)
                        HStack(spacing: 10) {
                            moneyWidget("官方还剩", Wall.money(keys, official: true))
                            moneyWidget("中转站还剩", Wall.money(keys, official: false))
                        }
                        HStack(spacing: 10) {
                            copyTile(keys)
                            ringTile(keys)
                        }
                        group("官方", keys, official: true, hint: "长按图标直接复制")
                        group("中转站", keys, official: false, hint: nil)
                    }
                    .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 16)
                }
                .background(Palette.canvas)
                .refreshable { await model.refreshAll() }
                .onAppear {
                    #if targetEnvironment(simulator)
                    openLaunchScreen(keys)
                    #endif
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .destinations(model)
        }
    }

    #if targetEnvironment(simulator)
    /// Screenshots only: `--screen rest-official`, `open-<host part>`.
    private func openLaunchScreen(_ keys: [KeyItem]) {
        guard model.homePath.isEmpty, let screen = model.launchScreen else { return }
        if screen == "rest-official" { model.homePath = ["rest:official"] }
        if screen == "rest-relay" { model.homePath = ["rest:relay"] }
        if screen == "problems" { model.homePath = ["problems"] }
        if screen.hasPrefix("open-") {
            let part = String(screen.dropFirst(5)).replacingOccurrences(of: "-more", with: "")
            let tiles = [true, false].flatMap { official -> [Wall.Tile] in
                let group = Wall.group(keys, official: official)
                return group.shown + group.rest
            }
            if let tile = tiles.first(where: { $0.id.contains(part) }) { model.homePath = [tile.best.id] }
        }
    }
    #endif

    private func moneyWidget(_ title: String, _ money: BalanceSummary) -> some View {
        let amounts = money.amounts
        return VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).frame(height: 22)
            Text(amounts.first ?? "查不到").font(.system(size: amounts.isEmpty ? 24 : 32, weight: .bold))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
            Text(amounts.count > 1 ? "另有 " + amounts[1] : " ")
                .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading).frame(height: 108)
        .widget()
    }

    /// The key to take right now, and a way to take another.
    private func copyTile(_ keys: [KeyItem]) -> some View {
        // One list for the label, the menu and the copy: keys that work and serve the chosen kind.
        // Out of reach, a key this phone can actually copy comes first.
        let reachable = keys.filter { !model.readOnly($0) }
        let pool = Simple.candidates(reachable, want: want).isEmpty ? keys : reachable
        let all = Simple.candidates(pool, want: want)
        let backups = all.isEmpty ? Simple.backups(reachable, want: want) : []
        let item = Simple.shown(pool, want: want, picked: picked, held: held, backup: backup)
        let interrupted = Simple.interrupted(pool, want: want, picked: picked, held: held)
        let alternatives = all.filter { $0.state.usable && !model.readOnly($0) }
        let picks = Simple.recommend(pool, want: want, limit: 12)
        let spares = all.filter { $0.hostText == item?.hostText && $0.id != item?.id }
        let untried = Simple.untried(keys)
        return ZStack(alignment: .topTrailing) {
            Button {
                if let item { Task { await model.copyKey(item) } }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    if let item {
                        BrandTile(item: item, size: 40)
                            .background(.white, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .environment(\.colorScheme, .light)
                    } else {
                        Image(systemName: "doc.on.doc").font(.title)
                    }
                    Spacer(minLength: 4)
                    Text(interrupted != nil ? "等待切换" : (item.map(model.readOnly) ?? false) ? "只能看" : all.isEmpty ? (item == nil ? "暂无推荐" : "复制备用") : "复制 Key").font(.title2.weight(.bold))
                    Text((item ?? interrupted).map { $0.displayName + " · 尾号 " + $0.tail } ?? "没有已验证能用的")
                        .font(.subheadline.weight(.semibold)).lineLimit(1)
                        .minimumScaleFactor(0.7)
                    if all.isEmpty {
                        Text(item == nil ? (backups.isEmpty ? "请先验证" : "可手动选择备用项") : "没有已验证能用的")
                            .font(.caption.weight(.semibold)).accessibilityIdentifier("tile-why")
                    } else if interrupted != nil && !alternatives.isEmpty {
                        Text("这把刚才没验成，另有 \(alternatives.count) 把能用").font(.caption.weight(.semibold))
                            .minimumScaleFactor(0.7).accessibilityIdentifier("tile-why")
                    } else if let item, model.readOnly(item) {
                        Text(AppModel.needsMac).font(.caption.weight(.semibold)).accessibilityIdentifier("tile-why")
                    } else if let item, item.state.kind == .unverified {
                        // A try that confirmed nothing is no reason to give up on a key.
                        Text(item.state.tag == "没验证通过" ? "这次没验证通过，下轮重查" : "这把需要重验，换一把？").font(.caption.weight(.semibold)).lineLimit(1)
                            .minimumScaleFactor(0.7).accessibilityIdentifier("tile-why")
                    } else if let item, let why = Simple.note(item, want) {
                        Text((item.state.usable ? "" : "没有绿色的 · ") + why).font(.caption.weight(.semibold)).lineLimit(1)
                            .minimumScaleFactor(0.7).accessibilityIdentifier("tile-why")
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .foregroundStyle(.white)
                .background(Palette.accent, in: RoundedRectangle(cornerRadius: Metric.radius, style: .continuous))
            }
            .buttonStyle(PressStyle()).disabled(item.map(model.readOnly) ?? true || !model.canAct).accessibilityIdentifier("tile-copy")
            if interrupted != nil, let other = alternatives.first {
                Button("切换到能用的") { picked = other.id; held = other.id }
                    .font(.caption.bold()).buttonStyle(.borderedProminent).tint(.white).foregroundStyle(Palette.accent)
                    .padding(10).accessibilityIdentifier("tile-switch")
            } else {
            Menu {
                Picker("想用哪类", selection: $want) {
                    ForEach(Simple.Want.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.menu)
                if let item, !item.baseURL.isEmpty {
                    Button(model.readOnly(item) ? AppModel.needsMac : "复制地址和 Key", systemImage: "doc.on.doc.fill") {
                        Task { await model.copyPair(item) }
                    }.disabled(model.readOnly(item))
                }
                if !spares.isEmpty {
                    Section("这家的另一把") {
                        ForEach(spares.prefix(5)) { other in
                            Button(Simple.named(other) + (Simple.note(other, want).map { "（" + $0 + "）" } ?? "")) { picked = other.id }
                        }
                    }
                }
                if !backups.isEmpty {
                    Section("备用项（非推荐）") {
                        ForEach(backups) { other in
                            Button(Simple.named(other) + " · " + other.state.word) { backup = other.id }
                        }
                    }
                }
                if !picks.isEmpty {
                Section("换服务商") {
                    // The current site's line is the current key itself, so the tick is never on another of its keys.
                    ForEach(Simple.providerRows(picks, current: item)) { other in
                        Button { picked = other.id } label: {
                            // Here the vendor is the choice; the tail says which of its keys.
                            let name = other.displayName + " · 尾号 " + other.tail
                                + (Simple.note(other, want).map { "（" + $0 + "）" } ?? "")
                            if other.id == item?.id { Label(name, systemImage: "checkmark") }
                            else { Text(name) }
                        }
                    }
                }
                }
                ForEach([("最近没验成", untried.missed), ("过期，待重验（点开查看）", untried.stale), ("还没测过（点开查看）", untried.never)], id: \.0) { title, rows in
                    if !rows.isEmpty {
                        Section(title) {
                            ForEach(rows.prefix(4)) { other in
                                Button(other.displayName + " · 尾号 " + other.tail) { model.homePath.append(other.id) }
                            }
                        }
                    }
                }
            } label: {
                Text(backups.isEmpty ? "换一把" : "选备用").font(.footnote.weight(.bold)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.white.opacity(0.22), in: Capsule())
                    .padding(10)
            }
            }
        }
        .frame(height: 150)
        // What was copied before is not what the tile shows now.
        .onChange(of: picked) { _, _ in held = ""; model.clearToast(olderThan: 0) }
        .onChange(of: want) { _, _ in held = ""; backup = ""; model.clearToast(olderThan: 0) }
        .onChange(of: backups.map(\.id)) { _, ids in if !ids.contains(backup) { backup = "" } }
        .onChange(of: item.map { $0.id + "|" + $0.tail + "|" + $0.baseURL } ?? "", initial: true) { old, new in
            held = all.isEmpty ? "" : item?.id ?? interrupted?.id ?? ""
            if old != new { model.clearToast(olderThan: 0) }
        }
    }

    private func ringTile(_ keys: [KeyItem]) -> some View {
        let count = Wall.counts(keys)
        let total = max(1, count.usable + count.limited + count.untested + count.broken)
        return Button { model.homePath.append("problems") } label: {
            VStack(spacing: 8) {
                ZStack {
                    Circle().stroke(Palette.inset, lineWidth: 9)
                    Circle().trim(from: 0, to: Double(count.usable) / Double(total))
                        .stroke(Palette.good, style: StrokeStyle(lineWidth: 9)).rotationEffect(.degrees(-90))
                    Text("\(count.usable)").font(.system(size: 32, weight: .bold)).monospacedDigit()
                }.frame(width: 80, height: 80)
                VStack(spacing: 3) {
                    Text("把能用").font(.subheadline.weight(.semibold))
                    HStack(spacing: 4) {
                        if count.limited > 0 {
                            Circle().fill(ShelfBar.color(.limited)).frame(width: 6, height: 6)
                            Text("\(count.limited) 受限")
                        }
                        Circle().fill(Palette.bad).frame(width: 6, height: 6).padding(.leading, count.limited > 0 ? 4 : 0)
                        Text("\(count.broken) 不行")
                        if count.untested > 0 {
                            Circle().fill(Palette.idle).frame(width: 6, height: 6).padding(.leading, 4)
                            Text("\(count.untested) 未测出")
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                }.lineLimit(1).minimumScaleFactor(0.7)
            }
            .foregroundStyle(Color.primary)
            .frame(maxWidth: .infinity)
            .frame(height: 150)
            .widget()
        }.buttonStyle(PressStyle())
    }

    @ViewBuilder private func group(_ title: String, _ keys: [KeyItem], official: Bool, hint: String?) -> some View {
        let group = Wall.group(keys, official: official)
        if !group.shown.isEmpty || !group.rest.isEmpty {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if let hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
            }.padding(.horizontal, 6).padding(.top, 4)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(group.shown) { tile in wallTile(tile) }
                if !group.rest.isEmpty {
                    Button { model.homePath.append(official ? "rest:official" : "rest:relay") } label: {
                        VStack(spacing: 4) {
                            Text("另外 \(group.rest.count) 家").font(.subheadline.weight(.semibold))
                            let bad = group.rest.filter { $0.state.broken }.count
                            if bad > 0 { Text(bad == group.rest.count ? "现在都用不了" : "\(bad) 家用不了").font(.caption) }
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).frame(height: 86)
                        .widget()
                    }.buttonStyle(PressStyle())
                }
            }
        }
    }

    private func wallTile(_ tile: Wall.Tile) -> some View {
        let item = tile.best
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 2) {
                BrandTile(item: item, size: 36)
                Spacer(minLength: 0)
                if let tag = tile.state.tag {
                    StateTag(text: tag, kind: tile.state.kind)
                } else {
                    Circle().fill(LightColor.of(tile.state.kind)).frame(width: 9, height: 9).padding(3)
                }
            }
            Spacer(minLength: 2)
            Text(item.displayName).font(.footnote.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
            Text(item.tier.tag ?? " ").font(.system(size: 10, weight: .semibold))
                .foregroundStyle(item.tier == .paid ? Palette.accent : Color.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading).frame(height: 86)
        .widget()
        .contentShape(Rectangle())
        .onTapGesture { model.homePath.append(item.id) }
        .onLongPressGesture(minimumDuration: 0.4) {
            Haptics.tap()
            Task { await model.copyKey(item) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.displayName + "，" + tile.state.word + "，" + (item.tier.tag ?? ""))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.homePath.append(item.id) }
        .accessibilityAction(named: "复制 Key") { Task { await model.copyKey(item) } }
    }
}

/// The fixed line while the backend does not answer; tapping tries again.
struct OfflineLine: View {
    let model: AppModel
    var body: some View {
        // The phone's own things are on screen while the backend is still being asked.
        if model.connection == .checking && model.loaded {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("正在连后端…") }
                .font(.subheadline).foregroundStyle(.secondary)
        }
        if let note = model.offlineNote {
            Button(note + " · 重试", systemImage: "wifi.exclamationmark") { Task { await model.reload() } }
                .font(.subheadline).foregroundStyle(Palette.warn)
        }
    }
}

struct StateTag: View {
    let text: String
    let kind: KeyState.Kind
    var body: some View {
        Text(text).font(.system(size: 10, weight: .bold)).lineLimit(1).fixedSize()
            .padding(.horizontal, 5).padding(.vertical, 3)
            .foregroundStyle(LightColor.tag(kind))
            .background(LightColor.tag(kind).opacity(0.14), in: Capsule())
    }
}

/// One line per site on the folded pages: who, what is wrong or right, money, and a copy button.
struct TileRow: View {
    let model: AppModel
    let tile: Wall.Tile

    var body: some View {
        let item = tile.best
        HStack(spacing: 12) {
            BrandTile(item: item, size: 38)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.displayName).font(.body.weight(.semibold)).lineLimit(1)
                    if let tag = item.tier.tag {
                        Text(tag).font(.caption.weight(.semibold)).foregroundStyle(item.tier == .paid ? Palette.accent : Color.secondary)
                    }
                }
                HStack(spacing: 5) {
                    Circle().fill(LightColor.of(tile.state.kind)).frame(width: 8, height: 8)
                    Text(tile.state.why.isEmpty ? tile.state.word : tile.state.why)
                        .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            if tile.keys.count > 1 { Text("\(tile.keys.count) 把").font(.footnote).foregroundStyle(.secondary) }
            if !tile.state.broken {
                if model.readOnly(item) { Text("只能看").font(.caption).foregroundStyle(.secondary) }
                else {
                    Button("复制") { Task { await model.copyKey(item) } }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small).disabled(!model.canAct)
                }
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { model.homePath.append(item.missingURL || tile.keys.count == 1 || !tile.state.broken ? item.id : "site:" + item.hostText) }
    }
}

struct RestPage: View {
    let model: AppModel
    let official: Bool

    var body: some View {
        let rest = Wall.group(model.keys, official: official).rest
        List {
            ForEach(Shelf.Bucket.allCases) { bucket in
                let rows = rest.filter { Shelf.bucket($0.state) == bucket }
                if !rows.isEmpty {
                    Section(bucket.title) {
                        ForEach(rows) { TileRow(model: model, tile: $0) }
                    }.listRowBackground(Palette.card)
                }
            }
        }
        .scrollContentBackground(.hidden).background(Palette.canvas)
        .navigationTitle(official ? "其余官方" : "其余中转站").navigationBarTitleDisplayMode(.inline)
    }
}

struct ProblemPage: View {
    let model: AppModel

    var body: some View {
        let problems = Wall.problems(model.keys)
        List {
            let pending = Shelf.pending(model.keys)
            if problems.isEmpty { Text("未发现明确失效或欠费。").foregroundStyle(.secondary) }
            ForEach(problems) { TileRow(model: model, tile: $0).listRowBackground(Palette.card) }
            if pending.limited + pending.untested > 0 {
                Text("还有待确认的：受限 \(pending.limited) 把，未测出 \(pending.untested) 把，在资产库里看。")
                    .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("pending-count")
            }
        }
        .scrollContentBackground(.hidden).background(Palette.canvas)
        .navigationTitle("失效和欠费").navigationBarTitleDisplayMode(.inline)
    }
}

enum LightColor {
    /// Three states, three colours: proven, never asked, unusable.
    static func of(_ kind: KeyState.Kind) -> Color {
        switch kind {
        case .good: Palette.good
        case .limited, .stuck, .missing: Color(uiColor: .systemYellow)
        case .unverified: Palette.idle
        case .empty: Color(uiColor: .systemOrange)
        case .dead: Palette.bad
        }
    }
    /// A working key with a warning word wears orange text.
    static func tag(_ kind: KeyState.Kind) -> Color { [.good, .limited, .stuck, .missing].contains(kind) ? Palette.warn : of(kind) }
}

/// The keys of one site, each with one sentence.
struct SiteKeys: View {
    let model: AppModel
    let host: String

    var body: some View {
        let keys = model.keys.filter { $0.hostText == host }
        List(keys) { item in
            NavigationLink(value: item.id) {
                HStack(spacing: 12) {
                    BrandTile(item: item, size: 34)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("尾号 " + String(item.maskedKey.suffix(4)) + (item.tier.tag.map { " · " + $0 } ?? ""))
                            .font(.body.weight(.medium))
                        Text(item.state.why.isEmpty ? item.state.word : item.state.why)
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if let balance = HomeBoard.balance(item) { Text(balance).font(.subheadline.monospacedDigit()) }
                    if !item.state.broken {
                        Button { Task { await model.copyKey(item) } } label: {
                            Image(systemName: "doc.on.doc").frame(width: 44, height: 44)
                        }.buttonStyle(.borderless).disabled(!model.canAct)
                            .accessibilityLabel("复制尾号 " + String(item.maskedKey.suffix(4)))
                    }
                }.padding(.vertical, 3)
            }
            .swipeActions { Button("复制 Key") { Task { await model.copyKey(item) } }.tint(Palette.accent) }
            .listRowBackground(Palette.card)
        }
        .scrollContentBackground(.hidden).background(Palette.canvas)
        .navigationTitle(keys.first?.displayName ?? host).navigationBarTitleDisplayMode(.inline)
    }
}

extension View {
    /// Where a tap can lead, from either tab.
    func destinations(_ model: AppModel) -> some View {
        navigationDestination(for: String.self) { id in
            if id.hasPrefix("site:") {
                SiteKeys(model: model, host: String(id.dropFirst(5)))
            } else if id.hasPrefix("rest:") {
                RestPage(model: model, official: id == "rest:official")
            } else if id == "problems" {
                ProblemPage(model: model)
            } else if ["fingerprint", "permission", "evidence"].contains(id) {
                FingerprintView(model: model, initial: model.isDemo ? model.keys.first {
                    id == "permission" ? !$0.isRelay : !$0.fingerprints.isEmpty
                }?.id : nil)
            } else { Detail(model: model, id: id) }
        }
    }

    /// The flat rounded block the home and detail pages are built from.
    func widget() -> some View {
        background(Palette.card, in: RoundedRectangle(cornerRadius: Metric.radius, style: .continuous))
    }
}

enum Steadiness {
    static func color(_ grade: String) -> Color {
        switch grade {
        case "stable": Palette.good
        case "mostly", "limited", "flaky": Palette.warn
        case "down", "blocked": Palette.bad
        default: Palette.idle
        }
    }
}

/// Each tested model on its own line: how often it answered, and what stopped it.
struct StabilityList: View {
    let models: [KeyItem.Stability.Model]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(models, id: \.name) { m in
                HStack(spacing: 8) {
                    Circle().fill(Steadiness.color(m.grade)).frame(width: 7, height: 7)
                    Text(m.name).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    Text(m.grade == "blocked" ? m.title : "\(m.title) \(m.ok)/\(m.sent)" + (m.breaks > 0 ? " · 断 \(m.breaks)" : ""))
                        .font(.caption.weight(.medium).monospacedDigit()).foregroundStyle(Steadiness.color(m.grade))
                        .fixedSize()
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ChangeLabel: View {
    let value: Double
    let unit: String?
    var body: some View {
        Text((value > 0 ? "↑ +" : value < 0 ? "↓ −" : "持平 ") + QuotaFormat.change(abs(value), unit: unit))
            .font(.caption.weight(.semibold)).monospacedDigit()
            .foregroundStyle(value > 0 ? Palette.good : value < 0 ? Palette.bad : Color.secondary)
            .lineLimit(1).minimumScaleFactor(0.7)
    }
}

extension KeyItem.Quota {
    var detailSummary: String? {
        if let wallet = otherWallet {
            return wallet.unit + " 钱包 " + QuotaFormat.amount(wallet.remaining, unit: wallet.unit) +
                (platformAvailable == false ? " · 平台不可用" : " · 分币种计价")
        }
        if !details.isEmpty {
            return details.prefix(2).map {
                $0.name + " " + QuotaFormat.amount($0.remaining, unit: $0.unit)
            }.joined(separator: " · ")
        }
        if let used { return "已用 " + QuotaFormat.amount(used, unit: unit) }
        return nil
    }

    var dailyText: String { today.map { QuotaFormat.amount($0, unit: unit) } ?? "—" }
    var runway: String {
        if platformAvailable == false { return "平台不可用" }
        if exhausted { return "已用完" }
        if otherWallet != nil { return "多钱包 · 分币种" }
        guard let d = days else { return "用时待估" }
        if d < 1 { return "不足 1 天" }
        return "约可用 " + d.formatted(.number.precision(.fractionLength(0...1))) + " 天"
    }
    var movement: String {
        guard let delta, let remaining else { return "暂无可比数据" }
        let previous = QuotaFormat.amount(remaining - delta, unit: unit)
        let current = QuotaFormat.amount(remaining, unit: unit)
        let action = delta < 0 ? "少了 " : delta > 0 ? "多了 " : "持平"
        return previous + " → " + current + "  ·  " + action +
            (delta == 0 ? "" : QuotaFormat.change(abs(delta), unit: unit))
    }
}

private struct KeyRow: View {
    let model: AppModel
    let item: KeyItem
    var body: some View {
        let state = item.headline(model.prefs)
        NavigationLink(value: item.id) {
            HStack(spacing: 12) {
                BrandTile(item: item)
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.displayName).font(.body.weight(.medium)).lineLimit(2)
                    Text(item.baseURL.isEmpty ? item.providerTitle : item.maskedKey)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 5) {
                    if item.isKey { Text(item.quotaBrief).font(.subheadline.monospacedDigit()).lineLimit(2) }
                    Text(state.text).font(.caption).foregroundStyle(state.color)
                    if let risk = item.risks.first(where: { $0.verdict != "unavailable" || item.usable?.ok != true }) {
                        Text(risk.model + " · " + risk.badge).font(.caption2).lineLimit(1).foregroundStyle(Verdict.color(risk.verdict))
                    } else if item.isSuspicious && item.fingerprints.isEmpty && state.text != Verdict.title(item.probe.verdict) {
                        Text(Verdict.title(item.probe.verdict)).font(.caption).foregroundStyle(Verdict.color(item.probe.verdict))
                    }
                }
            }.padding(.vertical, 4)
        }
    }
}

struct KeysView: View {
    @Bindable var model: AppModel
    @State private var filtering = false
    var body: some View {
        NavigationStack(path: $model.keysPath) {
            ConnectionGate(model: model) {
                let items = KeyOrder.sorted(model.filter.apply(model.items.filter { $0.isKey || $0.kind == .account }, prefs: model.prefs))
                List {
                    if !model.canAct {
                        Button("上次同步的数据 · 点此重连") { Task { await model.reload() } }
                    }
                    Section {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                Chip(title: "全部", selected: model.filter.family == nil) { model.filter.family = nil }
                                ForEach(ModelFamily.families(in: model.keys), id: \.family.id) { pair in
                                    Chip(title: pair.family.title, image: Brand.of(family: pair.family.id), count: pair.keys,
                                         selected: pair.family.id == model.filter.family) {
                                        model.filter.family = model.filter.family == pair.family.id ? nil : pair.family.id
                                    }
                                }
                            }
                        }
                    }.listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    Section {
                        if items.isEmpty {
                            EmptyNote(symbol: "magnifyingglass", title: "没有匹配项", detail: "试试其他模型，或清空筛选条件。")
                        }
                    } header: {
                        HStack {
                            Text("\(items.count) 个结果")
                            Spacer()
                            if model.filter != KeyFilter() { Button("清空条件") { model.filter = KeyFilter() } }
                        }
                    }
                    ForEach([true, false], id: \.self) { official in
                        let group = items.filter { $0.isOfficialSite == official }
                        if !group.isEmpty {
                            Section("\(official ? "官方直连" : "个人中转站及其他") · \(group.count)") {
                                ForEach(group) { item in KeyRow(model: model, item: item).listRowBackground(Palette.card) }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped).listSectionSpacing(16)
                .scrollContentBackground(.hidden).background(Palette.canvas)
                .scrollDismissesKeyboard(.interactively)
                .refreshable { await model.reload() }
                .onAppear { if model.launchScreen == "filter" && model.isDemo { filtering = true } }
            }
            .navigationTitle("钥匙")
            .searchable(text: $model.filter.text, placement: .navigationBarDrawer(displayMode: .always), prompt: "名称、模型、地址或标签")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("筛选 \(model.filter.count)", systemImage: model.filter.isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle") { filtering = true }
                }

            }
            .navigationDestination(for: String.self) { Detail(model: model, id: $0) }
            .sheet(isPresented: $filtering) { Filters(model: model) }
        }
    }
}

struct Filters: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) var dismiss
    @Environment(\.scenePhase) var phase
    var body: some View {
        NavigationStack {
            Page(model: model) {
                SectionTitle(title: "模型系列")
                Flow {
                    ForEach(ModelFamily.families(in: model.keys), id: \.family.id) { pair in
                        Chip(title: pair.family.title, count: pair.keys, selected: model.filter.family == pair.family.id) {
                            model.filter.family = model.filter.family == pair.family.id ? nil : pair.family.id
                        }
                    }
                }
                SectionTitle(title: "状态")
                Flow {
                    ForEach(KeyStatus.allCases) { status in
                        Chip(title: status.title, count: model.count(status), selected: model.filter.statuses.contains(status)) {
                            toggle(status, in: &model.filter.statuses)
                        }
                    }
                }
                SectionTitle(title: "服务商")
                Flow {
                    ForEach(model.allProviders, id: \.self) { id in
                        Chip(title: ProviderInfo.title(id), selected: model.filter.providers.contains(id)) {
                            toggle(id, in: &model.filter.providers)
                        }
                    }
                }
                SectionTitle(title: "标签")
                Flow {
                    ForEach(model.allTags, id: \.self) { tag in
                        Chip(title: tag, selected: model.filter.tags.contains(tag)) { toggle(tag, in: &model.filter.tags) }
                    }
                }
            }
            .navigationTitle("筛选钥匙").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("重置") { model.filter = KeyFilter() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("查看 \(model.filter.apply(model.items, prefs: model.prefs).count) 项") { dismiss() }
                }
            }
        }.presentationDetents([.large]).presentationDragIndicator(.visible)
            .privacyCover(when: phase != .active || !model.loaded)
    }
    func toggle<T>(_ value: T, in set: inout Set<T>) {
        if !set.insert(value).inserted { set.remove(value) }
    }
}

/// 资产库: every key, grouped by site, officials and relays apart. Look and copy only; keys are filed by the Mac.
struct LibraryView: View {
    @Bindable var model: AppModel
    @State private var side = 0
    @State private var only: Shelf.Bucket?
    @State private var search = ""
    @State private var open: Set<String> = []
    @State private var adding = false
    @State private var inNotes = false

    private static let sides = ["全部", "官方", "中转站", "账号", "其它"]

    var body: some View {
        NavigationStack(path: $model.libraryPath) {
            ConnectionGate(model: model) {
                let keys = Shelf.keys(model.keys).filter { side == 0 || side < 3 && $0.isDirect == (side == 1) }
                let shown = Shelf.results(model.items, side: side, only: only, search: search, inNotes: inNotes)
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            OfflineLine(model: model)
                            if model.items.isEmpty {
                                welcome
                            } else {
                                if !search.isEmpty {
                                    // While searching, the answer matters, not the totals.
                                    Text("找到 \(shown.count) 条")
                                        .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 6)
                                    // Offered when nothing else turned up, or among the notes themselves.
                                    if (inNotes || side == 4 || shown.isEmpty)
                                        && (side == 0 || side == 4) && model.items.contains(where: { $0.kind == .note }) {
                                        Toggle("也搜备注正文（只在本机）", isOn: $inNotes).font(.subheadline).padding(.horizontal, 6)
                                    }
                                } else if side < 3 && (Shelf.keys(model.keys).count >= 4 || only != nil) {
                                    // With two or three keys the cards say it all; the totals and pills earn their place later.
                                    summary(keys)
                                }
                                if shown.isEmpty {
                                    Text(search.isEmpty ? "这一类还没有东西。" : "没有找到。")
                                        .font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 30)
                                }
                                section("官方", shown.official, official: true)
                                section("中转站", shown.relay, official: false)
                                list("账号", shown.logins)
                                list("其它", shown.others)
                            }
                        }
                        .padding(.horizontal, 16).padding(.bottom, 16)
                    }
                    .background(Palette.canvas)
                    .refreshable { await model.refreshAll() }
                    .onChange(of: side) { _, _ in only = nil; open = [] }
                    // A search looks everywhere, so a state filter does not stay behind it.
                    .onChange(of: search) { old, value in
                        if old.isEmpty && !value.isEmpty { only = nil }
                        if value.isEmpty { inNotes = false }
                    }
                    .onAppear {
                        #if targetEnvironment(simulator)
                        openLaunchScreen(scroll)
                        #endif
                    }
                }
            }
            .navigationTitle("资产库").navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: model.keys.isEmpty ? "名称、账号或网址" : "名称、尾号、账号或模型")
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("看哪一类", selection: $side) {
                            ForEach(Self.sides.indices, id: \.self) { Text(Self.sides[$0]).tag($0) }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(Self.sides[side]).fontWeight(.semibold)
                            Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                        }.fixedSize()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("添加", systemImage: "plus") { adding = true }
                        .disabled(model.isDemo).accessibilityIdentifier("add")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("刷新", systemImage: "arrow.clockwise") { Task { await model.refreshAll() } }
                        if model.keys.count >= 4 {
                            Button("全部展开", systemImage: "rectangle.expand.vertical") { open = Set(model.keys.map(\.hostText)).union(["缺网址"]) }
                            Button("全部收起", systemImage: "rectangle.compress.vertical") { open = []; only = nil }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("更多")
                }
            }
            .destinations(model)
            .sheet(isPresented: $adding) { LocalForm(model: model) }
        }
    }

    /// The first screen of a fresh install.
    private var welcome: some View {
        VStack(spacing: 14) {
            Image(systemName: "tray.full").font(.system(size: 52, weight: .light)).foregroundStyle(Palette.accent)
            Text("还没有东西").font(.title2.weight(.bold))
            Text("AI Key、账号密码、Token、备注都可以放进来，加密存在这台手机里。\n要和自己的服务器同步，到「设置」里填地址。")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("添加第一条") { adding = true }
                .buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("add-first")
        }
        .frame(maxWidth: .infinity).padding(.vertical, 70).padding(.horizontal, 12)
    }

    @ViewBuilder private func list(_ title: String, _ items: [KeyItem]) -> some View {
        if !items.isEmpty {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text("\(items.count) 条").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            }.padding(.horizontal, 6).padding(.top, 4)
            VStack(spacing: 0) {
                ForEach(items) { item in
                    if item.id != items.first?.id { Divider().padding(.leading, 62) }
                    HStack(spacing: 12) {
                        CredentialIcon(item: item)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.label).font(.body.weight(.semibold)).lineLimit(1)
                            Text([item.username, URL(string: item.baseURL)?.host ?? item.baseURL].filter { !$0.isEmpty }
                                .joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if item.kind != .account {
                            Button { Task { await model.copyKey(item) } } label: {
                                Image(systemName: "doc.on.doc").frame(width: 44, height: 44, alignment: .trailing).contentShape(Rectangle())
                            }.buttonStyle(.borderless).disabled(!model.canAct).accessibilityLabel("复制 " + item.label)
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .contentShape(Rectangle())
                    .onTapGesture { model.libraryPath.append(item.id) }
                }
            }.widget()
        }
    }

    #if targetEnvironment(simulator)
    /// Screenshots only: `--screen lib-open-<host part>`, `lib-<bucket>`, `lib-detail-<host part>`.
    private func openLaunchScreen(_ scroll: ScrollViewProxy) {
        guard let screen = model.launchScreen, screen.hasPrefix("lib-"), model.libraryPath.isEmpty else { return }
        let part = String(screen.dropFirst(4))
        if let bucket = Shelf.Bucket(rawValue: part) { only = bucket }
        let groups = Shelf.groups(model.keys, official: true) + Shelf.groups(model.keys, official: false)
        if part.hasPrefix("open-"), let group = groups.first(where: { $0.id.contains(part.dropFirst(5)) }) {
            open = [group.id]
            Task { try? await Task.sleep(for: .seconds(1)); scroll.scrollTo(group.id, anchor: .top) }
        }
        if part.hasPrefix("detail-"), let group = groups.first(where: { $0.id.contains(part.dropFirst(7)) }) {
            model.libraryPath = [group.rows[0].id]
        }
    }
    #endif

    private func summary(_ keys: [KeyItem]) -> some View {
        let counts = Shelf.counts(keys)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(counts[.good] ?? 0)").font(.system(size: 40, weight: .bold, design: .rounded))
                    .foregroundStyle(Palette.good).monospacedDigit()
                Text("能用 · 共 \(keys.count)").font(.subheadline).foregroundStyle(.secondary)
            }
            ShelfBar(counts: counts, height: 8)
            Flow {
                    // An empty bucket is nothing to tap. "失效" is apart from lack of money and from untested.
                    ForEach(Shelf.Bucket.allCases.filter { $0 == .good || $0 == only || (counts[$0] ?? 0) > 0 }) { bucket in
                        ShelfChip(title: bucket.title, count: counts[bucket] ?? 0, color: ShelfBar.color(bucket),
                                  on: only == bucket) {
                            only = only == bucket ? nil : bucket
                            open = []
                        }
                    }
            }
        }.padding(.horizontal, 4).padding(.top, 4)
    }

    @ViewBuilder private func section(_ title: String, _ groups: [Shelf.Group], official: Bool) -> some View {
        if !groups.isEmpty {
            // With a filter or a search the figure is for what is shown, and says so.
            let narrowed = only != nil || !search.isEmpty
            let money = Wall.money(narrowed ? groups.flatMap(\.rows) : model.keys, official: official).amounts
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text(money.isEmpty ? "" : (narrowed ? "这些还剩 " : "还剩 ") + money.joined(separator: " + "))
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).monospacedDigit()
            }.padding(.horizontal, 6).padding(.top, 4)
            ForEach(groups) { group in card(group).id(group.id) }
        }
    }

    private func card(_ group: Shelf.Group) -> some View {
        let best = group.all[0]
        // A filter or a search has already narrowed things down, so show what it found.
        let forced = only != nil || !search.isEmpty
        let expanded = open.contains(group.id) || forced
        let name = best.missingURL ? "缺网址的" : best.displayName
        // Only what is on screen and works; rows are already in best-first order.
        let pick = Shelf.best(of: expanded ? group.rows : group.all)
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    withAnimation { if open.remove(group.id) == nil { open.insert(group.id) } }
                } label: {
                    HStack(spacing: 10) {
                        BrandTile(item: best, size: 36)
                        Text(name).font(.body.weight(.semibold)).foregroundStyle(Color.primary).lineLimit(1)
                        Spacer(minLength: 4)
                        if forced { Text("匹配 \(group.rows.count) · 本站").font(.caption).foregroundStyle(.secondary) }
                        (Text("\(group.usable)").foregroundStyle(group.usable > 0 ? Palette.good : Color.secondary).fontWeight(.bold)
                         + Text(" / \(group.all.count)").foregroundStyle(Color.secondary)).font(.body).monospacedDigit()
                        // No arrow where there is nothing to fold.
                        if !forced {
                            Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary).frame(width: 14)
                        }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).allowsHitTesting(!forced)
                Menu {
                    if let pick {
                        Button(model.readOnly(pick) ? AppModel.needsMac
                               : "复制 " + Simple.named(pick) + (pick.state.usable ? "" : "（" + pick.state.word + "）"),
                               systemImage: "doc.on.doc") { Task { await model.copyKey(pick) } }
                            .disabled(!model.canAct || model.readOnly(pick))
                    }
                    if !best.missingURL {
                        Button("复制接口地址", systemImage: "link") { model.copyAddress(pick ?? group.rows[0]) }
                        Button("看这家全部", systemImage: "list.bullet") { model.libraryPath.append("site:" + best.hostText) }
                    }
                } label: {
                    Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel(name + " 更多")
            }
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 8)
            ShelfBar(counts: Shelf.counts(group.all), height: 5).padding(.horizontal, 14).padding(.bottom, 12)
            if expanded {
                ForEach(group.rows) { item in
                    Divider().padding(.leading, 14)
                    ShelfRow(model: model, item: item)
                }
            }
        }
        .widget()
    }
}

/// The coloured strip: how a set of keys splits into the buckets.
struct ShelfBar: View {
    let counts: [Shelf.Bucket: Int]
    let height: CGFloat

    static func color(_ bucket: Shelf.Bucket) -> Color {
        switch bucket {
        case .good: Palette.good
        case .limited: Color(uiColor: .systemYellow)
        case .arrears: Color(uiColor: .systemOrange)
        case .untested: Color(uiColor: .systemGray2)
        case .dead: Palette.bad
        }
    }

    var body: some View {
        let parts = Shelf.Bucket.allCases.filter { (counts[$0] ?? 0) > 0 }
        let total = max(1, counts.values.reduce(0, +))
        GeometryReader { geometry in
            let room = geometry.size.width - CGFloat(max(0, parts.count - 1)) * 3
            HStack(spacing: 3) {
                ForEach(parts) { part in
                    Capsule().fill(Self.color(part)).frame(width: max(height, room * CGFloat(counts[part] ?? 0) / CGFloat(total)))
                }
            }
        }
        .frame(height: height).accessibilityHidden(true)
    }
}

struct ShelfChip: View {
    let title: String
    let count: Int
    let color: Color
    let on: Bool
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.select()
            action()
        } label: {
            HStack(spacing: 5) {
                Circle().fill(on ? .white : color).frame(width: 6, height: 6)
                Text("\(title) \(count)").font(.subheadline.weight(.semibold)).monospacedDigit()
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .foregroundStyle(on ? .white : Color.primary)
            .background(on ? Palette.accent : Palette.card, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// One key: masked, its API address, its state and one sentence. The button copies the full key.
struct ShelfRow: View {
    let model: AppModel
    let item: KeyItem

    var body: some View {
        let state = item.state
        let bucket = Shelf.bucket(state)
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.maskedKey).font(.system(.body, design: .monospaced)).lineLimit(1)
                    if let tag = item.tier.tag {
                        Text(tag).font(.caption.weight(.semibold)).foregroundStyle(item.tier == .paid ? Palette.accent : Color.secondary)
                    }
                }
                if !item.missingURL && !item.label.isEmpty && item.label != item.hostText && item.label != item.displayName {
                    Text(item.label).font(.subheadline.weight(.medium)).lineLimit(1)
                }
                Text(item.missingURL ? item.label : item.baseURL.replacingOccurrences(of: "https://", with: ""))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                // The pill already says it works; only add what it does not.
                let extra = ([state.why] + [(item.money ?? 0) > 0 ? HomeBoard.balance(item).map { "剩 " + $0 } : nil].compactMap { $0 }
                    .filter { _ in state.tag != "快没钱" }).filter { !$0.isEmpty }.joined(separator: " · ")
                if !extra.isEmpty { Text(extra).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                Text(item.verifiedText).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 8) {
                HStack(spacing: 4) {
                    Circle().fill(ShelfBar.color(bucket)).frame(width: 7, height: 7)
                    Text(bucket.title).font(.caption.weight(.bold))
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(ShelfBar.color(bucket).opacity(0.14), in: Capsule())
                if model.readOnly(item) {
                    Text("只能看").font(.caption).foregroundStyle(.secondary).frame(height: 44)
                } else {
                    Button { Task { await model.copyKey(item) } } label: {
                        Image(systemName: "doc.on.doc").font(.body).frame(width: 44, height: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                    }.buttonStyle(.borderless).disabled(!model.canAct).accessibilityLabel("复制 Key")
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture { model.libraryPath.append(item.id) }
    }
}

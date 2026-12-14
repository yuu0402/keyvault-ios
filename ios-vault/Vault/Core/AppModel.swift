import CryptoKit
import Foundation
import Observation
import UIKit

enum VaultConnection: Equatable {
    case demo, local, unconfigured, unpaired, checking, connected, expired, offline

    var title: String {
        switch self {
        case .demo: "示例数据"
        case .local: "只存在本机"
        case .unconfigured: "打不开本机存储"
        case .unpaired: "后端还差令牌"
        case .checking: "正在连接后端"
        case .connected: "已连接后端"
        case .expired: "授权失效"
        case .offline: "连不上后端"
        }
    }
}

enum AppTab: Hashable {
    case home, library, keys, test, alerts, settings
    static let remindersEnabled = false
}

struct Toast: Equatable, Identifiable {
    enum Style { case success, failure, info }
    let id = UUID()
    let style: Style
    let text: String
}

enum Haptics {
    @MainActor static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    @MainActor static func warning() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
    @MainActor static func failure() { UINotificationFeedbackGenerator().notificationOccurred(.error) }
    @MainActor static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    @MainActor static func select() { UISelectionFeedbackGenerator().selectionChanged() }
}

@Observable @MainActor final class AppModel {
    @ObservationIgnored private var service: (any VaultService)?
    /// The phone's own encrypted items; always there, with or without a backend.
    @ObservationIgnored private let local: LocalVault?
    @ObservationIgnored private var remote: VaultTransport?

    /// The user's own backend, if one is set. Nothing is preset.
    private(set) var backend: BackendAddress?
    private(set) var update: UpdateInfo?
    private(set) var updateNote = ""
    var host: String? { backend?.text }
    private(set) var connection: VaultConnection
    private(set) var paired = false
    private(set) var overview = Overview()
    private(set) var loaded = false
    private(set) var refreshing = false
    private(set) var problem: String?
    private(set) var busy: Set<String> = []
    private(set) var toast: Toast?
    private(set) var lastLoadedAt: Date?

    var tab: AppTab = .library
    var libraryPath: [String] = []
    var filter = KeyFilter()
    var keysPath: [String] = []
    var homePath: [String] = []
    /// Preselection handed to the test tab from a key's detail page.
    var testItemID: String?
    var testModel: String?
    var benchPage = "test"
    private(set) var roundResults: [BenchTarget: TestResult] = [:]
    private(set) var plannedCount = 0
    var stopRound = false
    var stabilityProgress: [String: String] = [:]
    var stopStability = false
    var stopScan = false
    private(set) var scanning = ""

    @ObservationIgnored private var toastTimer: Task<Void, Never>?
    @ObservationIgnored private var toastAt = Date.distantPast
    @ObservationIgnored private var updateAsk = 0
    @ObservationIgnored private var lastSynced: Date?
    private(set) var rechecking = false
    @ObservationIgnored private var started = false
    @ObservationIgnored private var generation = UUID()
    /// Simulator screenshots only: `--screen <name>`.
    @ObservationIgnored let launchScreen: String?

    init() {
        let arguments = ProcessInfo.processInfo.arguments
        #if targetEnvironment(simulator)
        launchScreen = arguments.firstIndex(of: "--screen").flatMap {
            arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil
        }
        let env = ProcessInfo.processInfo.environment
        if env["VAULT_SIM_NEW_PHONE"] != nil {
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: "local-vault.bin"))
            try? PairingKeychain(host: "recovery-code").clear()
        }
        local = Self.localVault()
        if let port = env["VAULT_SIM_LIVE_PORT"].flatMap(Int.init), let token = env["VAULT_SIM_TOKEN"],
           let origin = VaultOrigin(loopbackPort: port), let local {
            // Contract test against the isolated `serve-dev` service on this Mac.
            backend = BackendAddress("127.0.0.1:\(port)")
            remote = VaultTransport(origin: origin, readToken: { token })
            service = HybridVault(local: local, remote: remote)
            connection = .checking
            paired = true
        } else if env["VAULT_SIM_LOCAL"] != nil, local != nil {
            // A fresh install: no backend until one is typed in.
            connection = .checking
            connectBackend()
        } else {
            SiteIcons.shared.enabled = false  // demo addresses are made up
            service = DemoService()
            connection = .demo
            paired = true
        }
        #else
        launchScreen = nil
        local = Self.localVault()
        connection = local == nil ? .unconfigured : .checking
        connectBackend()
        #endif
    }

    private static func localVault() -> LocalVault? {
        let folder = URL.applicationSupportDirectory
        #if targetEnvironment(simulator)
        // Unsigned simulator builds have no Keychain entitlement; a throwaway key file stands in.
        let file = folder.appending(path: "sim-local.key")
        if !FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.write(to: file)
        }
        guard let bytes = try? Data(contentsOf: file) else { return nil }
        let key: any SecretKeySource = FixedKey(value: SymmetricKey(data: bytes))
        #else
        let key: any SecretKeySource = KeychainKey(service: "com.example.keyvault.local-vault")
        #endif
        return LocalVault(store: LocalStore(file: folder.appending(path: "local-vault.bin"), key: key), checker: .live())
    }

    /// Reads the saved backend. A phone paired by an earlier version keeps working: its token's own
    /// Keychain entry names the address, so none has to be written into the App.
    private func connectBackend() {
        let defaults = UserDefaults.standard
        let moved = EarlierPairing.migrate(saved: defaults.string(forKey: "backendAddress"),
                                           done: defaults.bool(forKey: "backendMigrated"), look: PairingKeychain.earlier)
        if let address = moved.address { defaults.set(address, forKey: "backendAddress") }
        if moved.done { defaults.set(true, forKey: "backendMigrated") }
        backend = defaults.string(forKey: "backendAddress").flatMap(BackendAddress.init)
        if let backend {
            let store = PairingKeychain(host: backend.text)
            // Earlier versions filed the token under the bare host. It stays there, for going back.
            let old = PairingKeychain(host: backend.host)
            if (try? store.hasToken()) == false, let token = try? old.read() { try? store.save(token) }
            remote = VaultTransport(origin: VaultOrigin(backend), readToken: { try store.read() })
            paired = (try? store.hasToken()) ?? false
        } else {
            remote = nil
            paired = false
        }
        service = local.map { HybridVault(local: $0, remote: remote) }
    }

    /// Empty address: back to this phone only. A new backend replaces the old one only after it has answered.
    func setBackend(address text: String, token: String) async throws {
        guard busy.isEmpty else { throw VaultFault.unavailable }
        let defaults = UserDefaults.standard
        if text.trimmingCharacters(in: .whitespaces).isEmpty {
            if let backend {
                try PairingKeychain(host: backend.text).clear()
                try PairingKeychain(host: backend.host).clear()
            }
            defaults.removeObject(forKey: "backendAddress")
            defaults.set(true, forKey: "backendMigrated")
        } else {
            guard let address = BackendAddress(text) else {
                throw VaultFault.server(status: 400, message: "地址不对。公网地址要用 https；http 只能用在自己的内网。")
            }
            var token = token.trimmingCharacters(in: .whitespacesAndNewlines)
            let store = PairingKeychain(host: address.text)
            if token.isEmpty {
                guard (try store.hasToken()) else {
                    throw VaultFault.server(status: 401, message: "这个地址要填它自己的令牌。")
                }
                token = try store.read()
            }
            guard VaultOrigin.validToken(token) else { throw VaultFault.invalidToken }
            busy.insert("connect")
            defer { busy.remove("connect") }
            let given = token
            do { _ = try await VaultTransport(origin: VaultOrigin(address), readToken: { given }).overview() }
            catch {
                let why = VaultFault.message(for: error)
                throw VaultFault.server(status: 503, message: "没有连上，什么都没改。" + why)
            }
            try store.save(token)
            defaults.set(address.text, forKey: "backendAddress")
            defaults.set(true, forKey: "backendMigrated")
        }
        clear()
        connectBackend()
        Task { await reload() }
    }

    // MARK: Derived

    var localOnly: Bool { !isDemo && overview.server.localOnly }
    var isDemo: Bool { connection == .demo }
    // Label-only directory lines are not keys; the phone does not list them.
    var items: [KeyItem] { overview.items.filter { !$0.directoryEntry } }
    var keys: [KeyItem] { overview.items.filter(\.isKey) }
    var prefs: VaultPrefs { overview.settings }
    var alerts: [VaultAlert] { overview.alerts }
    var canAct: Bool {
        // Whatever the backend is doing, the phone's own items work.
        connection == .connected || connection == .demo || connection == .local
            || local != nil && (connection == .offline || connection == .checking && loaded)
    }
    var hasBackend: Bool { backend != nil || isDemo }

    func item(_ id: String?) -> KeyItem? {
        guard let id else { return nil }
        return overview.items.first { $0.id == id }
    }

    func isBusy(_ key: String) -> Bool { busy.contains(key) }

    /// No server of any kind: screens that only make sense with one stay away.
    var phoneOnly: Bool { !isDemo && backend == nil }
    var ownItems: [KeyItem] { overview.items.filter(\.isPhoneOwn) }

    /// The one line shown while the backend does not answer.
    var offlineNote: String? {
        guard connection == .offline else { return nil }
        let theirs = overview.items.count - ownItems.count
        if theirs > 0, let at = Standard.frozen {
            return "连不上 Mac，显示的是\(Ago.text(at))的状态。后端 \(theirs) 条只能看，本机 \(ownItems.count) 条可复制。"
        }
        return "连不上 Mac，仅显示本机 \(ownItems.count) 条"
    }

    /// "上次同步于 14:05", on a page whose facts are from then.
    var syncedText: String? {
        guard connection == .offline, let at = lastSynced else { return nil }
        return "上次同步于 " + at.formatted(date: Calendar.current.isDateInToday(at) ? .omitted : .abbreviated, time: .shortened)
    }

    static let needsMac = "连上 Mac 才能复制"

    /// A backend item cannot be fetched for copying while the backend is out of reach.
    func readOnly(_ item: KeyItem) -> Bool { connection == .offline && !item.isPhoneOwn }

    /// Out of reach, the backend's items keep the standing they had when last read; no 2-hour greying.
    private func holdStanding() {
        Standard.clock = Date()
        Standard.sortedAt = Standard.clock  // the only moment rows are put in order
        Standard.frozen = connection == .offline ? lastSynced : nil
    }

    /// Moves the one instant every screen reads, so a light that runs out changes without any request.
    private func keepTime() {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self else { return }
                Standard.clock = Date()
                self.overview = self.overview
            }
        }
    }

    func clearToast(olderThan seconds: TimeInterval) {
        guard toast != nil, Date().timeIntervalSince(toastAt) > seconds else { return }
        toastTimer?.cancel()
        toast = nil
    }

    var allTags: [String] { Array(Set(overview.items.flatMap(\.tags))).sorted() }
    var allProviders: [String] { Array(Set(overview.items.map(\.provider))).sorted() }

    func count(_ status: KeyStatus) -> Int {
        items.filter { $0.statuses(prefs).contains(status) }.count
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        applyLaunchScreen()
        keepTime()
        Task { await reload(); askForFreshCheck() }
    }

    func foreground() {
        guard started else { start(); return }
        // A pairing that could not be read at launch is looked for again.
        if backend == nil && !isDemo && local != nil && !UserDefaults.standard.bool(forKey: "backendMigrated") {
            connectBackend()
        }
        Task { await reload(quiet: true); askForFreshCheck() }
    }

    func background() {
        stopScan = true
        toastTimer?.cancel()
        toast = nil
    }

    // Defer application of a background snapshot, not the clock that changes a light in place.
    @ObservationIgnored private var deferredOverview: Task<Void, Never>?
    private var interacting: Bool {
        func active(_ view: UIView) -> Bool {
            guard !view.isHidden, view.alpha > 0, view.window != nil else { return false }
            if view.interactions.compactMap({ $0 as? UIContextMenuInteraction }).contains(where: { $0.menuAppearance != .unknown }) { return true }
            if let s = view as? UIScrollView, s.isDragging || s.isTracking || s.isDecelerating { return true }
            return view.subviews.contains(where: active)
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) where scene.activationState == .foregroundActive {
            // A menu may move key-window status to a presentation window.
            for window in scene.windows where !window.isHidden {
                if active(window) { return true }
            }
        }
        return false
    }

    func reload(quiet: Bool = false) async {
        guard let service else {
            problem = VaultFault.unconfigured.message
            return
        }
        guard !refreshing else { return }
        let epoch = generation
        refreshing = true
        if !loaded, !isDemo { connection = .checking }
        defer { if epoch == generation { refreshing = false } }
        let first = !loaded
        do {
            let hybrid = service as? HybridVault
            // Its own items are readable at once, even when there are none; a slow or dead backend stands behind them.
            var early = false
            if !loaded, let hybrid, hybrid.remote != nil, let mine = try? await hybrid.local.overview() {
                guard epoch == generation else { return }
                overview = mine
                loaded = true
                early = true
            }
            var fresh = try await service.overview()
            guard epoch == generation else { return }
            if hybrid?.remoteFailure != nil && !early {
                // Keep what was last read from the backend rather than making it vanish.
                fresh.items = overview.items.filter { !$0.isPhoneOwn } + fresh.items
            }
            // Never keep the refresh lock during a gesture. A newer result or an explicit pull wins.
            deferredOverview?.cancel()
            deferredOverview = nil
            if quiet && !first && hybrid?.remoteFailure == nil && interacting {
                deferredOverview = Task { [weak self] in
                    while self?.interacting == true {
                        do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                    }
                    guard let self, self.generation == epoch, !Task.isCancelled else { return }
                    self.deferredOverview = nil
                    await self.reload(quiet: true)
                }
                return
            }
            // Read once more with nothing to wait for before it is shown: a save made meanwhile is in it.
            if let hybrid, let mine = try? hybrid.local.store.items().map({ try $0.view() }) {
                fresh.items = fresh.items.filter { !$0.isPhoneOwn } + mine
            }
            overview = fresh
            #if targetEnvironment(simulator)
            if first, let pick = fresh.items.first(where: { $0.probe.verdict == "suspect" })
                ?? fresh.items.first(where: { $0.isKey && !$0.missingURL }) {
                if let screen = launchScreen, let key = fresh.items.first(where: { $0.quota.vendor == screen }) {
                    homePath = [key.id]
                }
                if let screen = launchScreen, ["fingerprint", "permission", "evidence"].contains(screen) {
                    homePath = [screen]
                }
                if launchScreen == "detail" {
                    homePath = [fresh.items.first(where: { $0.isKey && $0.isSuspicious && $0.quota.isAvailable })?.id ?? pick.id]
                }
                if launchScreen == "test" {
                    testItemID = pick.id
                    testModel = pick.bestModel ?? (pick.probe.model.isEmpty ? pick.models.first : pick.probe.model)
                }
            }
            #endif
            loaded = true
            problem = hybrid?.remoteFailure?.message
            lastLoadedAt = Date()
            if !isDemo {
                connection = hybrid?.remote == nil && hybrid != nil ? .local
                    : hybrid?.remoteFailure == nil ? .connected : .offline
                if connection == .connected { lastSynced = Date() }
            }
            holdStanding()
            #if targetEnvironment(simulator)
            runCopyScreen()
            #endif
        } catch {
            guard epoch == generation else { return }
            handle(error, quiet: quiet)
            if loaded && !isDemo && (error as? VaultFault) != .cancelled {
                connection = .offline
                problem = VaultFault.message(for: error)
                holdStanding()
            }
        }
    }

    private func clear() {
        deferredOverview?.cancel()
        deferredOverview = nil
        generation = UUID()
        refreshing = false
        filter = KeyFilter()
        roundResults.removeAll()
        plannedCount = 0
        stopRound = true
        testItemID = nil
        testModel = nil
        lastLoadedAt = nil
        stopScan = true
        toastTimer?.cancel()
        toast = nil
        overview = Overview()
        lastSynced = nil
        Standard.frozen = nil
        Standard.sortedAt = nil
        loaded = false
        keysPath = []
        homePath = []
        libraryPath = []
    }

    private func handle(_ error: Error, quiet: Bool = false) {
        let fault = error as? VaultFault ?? .unavailable
        if fault == .cancelled { return }
        switch fault {
        case .expired, .unpaired:
            if local != nil && !isDemo {
                overview.items.removeAll { !$0.isPhoneOwn }
                connection = .offline
            } else {
                clear()
                connection = fault == .expired ? .expired : .unpaired
            }
            problem = fault.message
        case .timedOut, .network, .serviceUnavailable, .accessIssue:
            if !isDemo { connection = .offline }
            problem = fault.message
        default:
            break
        }
        if !loaded && connection == .checking {
            connection = .offline
            problem = fault == .notFound ? "后端版本太旧，需要升级。" : fault.message
        }
        if !quiet { show(.failure, fault.message) }
    }

    // MARK: Feedback

    func show(_ style: Toast.Style, _ text: String) {
        toastAt = Date()
        toastTimer?.cancel()
        toast = Toast(style: style, text: text)
        switch style {
        case .success: Haptics.success()
        case .failure: Haptics.failure()
        case .info: Haptics.tap()
        }
        toastTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(style == .failure ? 4.5 : 2.6))
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    /// Runs one named operation; a second tap while it is running is ignored.
    @discardableResult
    private func perform(_ key: String, done: String? = nil, phoneOnly own: Bool = false,
                         _ work: (any VaultService) async throws -> Void) async -> Bool {
        // What stays on the phone does not wait for the backend to have been read.
        guard let service, own || canAct && loaded, !busy.contains(key) else { return false }
        busy.insert(key)
        defer { busy.remove(key) }
        do {
            try await work(service)
            if let done { show(.success, done) }
            return true
        } catch {
            handle(error)
            return false
        }
    }

    private func replace(_ item: KeyItem) {
        if let i = overview.items.firstIndex(where: { $0.id == item.id }) {
            overview.items[i] = item
        } else {
            overview.items.append(item)
        }
    }

    // MARK: Keys

    func save(_ draft: KeyDraft, editing old: KeyItem?) async -> KeyItem? {
        var saved: KeyItem?
        let epoch = generation
        let body = draft.body(comparedTo: old, linkDirectory: overview.server.directoryLinking)
        if let old, body.isEmpty { return old }
        await perform("save", done: old == nil ? "已添加" : "已保存") { service in
            let item: KeyItem
            if let old { item = try await service.update(id: old.id, body) }
            else { item = try await service.create(body) }
            guard self.loaded, self.generation == epoch else { throw VaultFault.cancelled }
            self.replace(item)
            if old != nil {
                self.roundResults = self.roundResults.filter { $0.key.key != item.id }
                if self.roundResults.isEmpty { self.plannedCount = 0 }
            }
            if let source = body["directory_id"] as? String {
                self.overview.items.removeAll { $0.id == source && $0.directoryEntry }
                self.homePath = self.homePath.map { $0 == source ? item.id : $0 }
                self.libraryPath = self.libraryPath.map { $0 == source ? item.id : $0 }
                self.keysPath = self.keysPath.map { $0 == source ? item.id : $0 }
            }
            saved = item
        }
        if let created = saved, !created.isPhoneOwn, created.testable, created.models.isEmpty, !localOnly,
           old == nil || old?.baseURL != created.baseURL || body["api_key"] != nil {
            // No paid requests: discover the new, user-entered key’s chat models.
            Task { await self.check(created, what: ["models"]) }
        } else if saved != nil { await reload(quiet: true) }
        return saved
    }

    func delete(_ item: KeyItem) async -> Bool {
        do { try await DeviceSecurity.authenticate() } catch {
            show(.failure, VaultFault.denied.message)
            return false
        }
        let ok = await perform("delete:\(item.id)", done: "已删除「\(item.label)」") { service in
            try await service.delete(id: item.id)
            self.keysPath.removeAll { $0 == item.id }
            self.homePath.removeAll { $0 == item.id }
            self.libraryPath.removeAll { $0 == item.id }
            self.overview.items.removeAll { $0.id == item.id }
            self.overview.alerts.removeAll { $0.itemID == item.id }
        }
        if ok { await reload(quiet: true) }
        return ok
    }

    func check(_ item: KeyItem, what: [String], model: String? = nil) async {
        await perform("check:\(item.id)") { service in
            let updated = try await service.check(id: item.id, what: what, model: model)
            self.replace(updated)
            self.show(.success, "已刷新")
        }
        await reload(quiet: true)
    }

    func checkAll() async {
        await perform("check-all", done: "已开始全部检测，过一会儿下拉刷新看结果") { service in
            try await service.checkAll()
        }
        await reload(quiet: true)
    }

    func test(itemID: String, model: String, prompt: String) async -> TestResult? {
        guard !localOnly, !isBusy("race"), item(itemID)?.testable == true else { return nil }
        let epoch = generation
        var result: TestResult?
        await perform("test") { service in
            result = try await service.test(id: itemID, model: model, prompt: prompt, maxTokens: Bench.cap(for: prompt))
            if result?.ok == true { Haptics.success() } else { Haptics.warning() }
        }
        guard epoch == generation else { return nil }
        await reload(quiet: true)
        return epoch == generation ? result : nil
    }

    func retest(_ key: KeyItem) async {
        guard !localOnly, !isDemo, key.testable else { return }
        let epoch = generation
        await perform("usable:" + key.id) { service in
            let result = try await service.check(id: key.id, what: ["usable"], model: nil)
            if epoch == self.generation { self.replace(result) }
        }
        if epoch == generation { await reload(quiet: true) }
    }

    /// Only on the owner's tap: one model after another, stoppable between models.
    func testStability(_ key: KeyItem) async {
        guard !localOnly, !isDemo, key.testable, !key.stabilityPlan.isEmpty, !isBusy("stability:" + key.id) else { return }
        let epoch = generation
        stopStability = false
        let plan = key.stabilityPlan
        defer { stabilityProgress[key.id] = nil }
        await perform("stability:" + key.id) { service in
            for (i, name) in plan.enumerated() {
                guard epoch == self.generation, !self.stopStability, !Task.isCancelled, self.canAct else { break }
                self.stabilityProgress[key.id] = "\(i + 1)/\(plan.count) · \(name)"
                let result = try await service.check(id: key.id, what: ["stability"], model: name)
                if epoch == self.generation { self.replace(result) }
            }
        }
        if epoch == generation { await reload(quiet: true) }
    }

    func evidence(_ key: KeyItem) async {
        let epoch = generation
        await perform("evidence") { service in
            let result = try await service.check(id: key.id, what: ["evidence"], model: nil)
            if epoch == self.generation && self.item(key.id) == key { self.replace(result) }
        }
    }

    func scan(_ selected: KeyItem, names: [String]) async {
        guard selected.testable, !localOnly, !isBusy("race"), !isBusy("scan"),
              item(selected.id) == selected, !names.isEmpty, Set(names).count == names.count,
              selected.isRelay ? Set(names).isSubset(of: Set(Bench.chats(selected))) : names.count == 1 else { return }
        let names = selected.isRelay ? Bench.fingerprintJobs(names, used: selected.fingerprintToday) : names
        guard !names.isEmpty else { show(.info, "今天这把已经到上限，明天再试"); return }
        stopScan = false
        let epoch = generation
        defer { scanning = "" }
        await perform("scan") { service in
            var current = selected
            for (i, name) in names.enumerated() {
                guard epoch == self.generation, !self.stopScan, !Task.isCancelled,
                      self.item(selected.id) == current else { break }
                self.scanning = "\(i+1)/\(names.count) · \(name)"
                let updated = try await service.check(id: current.id,
                    what: [current.isRelay ? "fingerprint" : "auth"], model: name.isEmpty ? nil : name)
                guard self.loaded, epoch == self.generation, self.item(selected.id) == current else { break }
                self.replace(updated)
                current = updated
                if let status = updated.fingerprint(name)?.status, [0,401,403,429].contains(status) {
                    if i+1 < names.count { self.show(.info, "连不上、没权限或要排队，已经停下") }
                    break
                }
            }
        }
        if epoch == generation { await reload(quiet: true) }
    }

    func race(_ jobs: [BenchTarget], lanes: Int) async {
        guard !localOnly, !jobs.isEmpty, !isBusy("test"), !isBusy("race"), !isBusy("scan"),
              jobs.count <= 12, Set(jobs).count == jobs.count,
              jobs.allSatisfy({ job in
                  guard let item = item(job.key), item.testable else { return false }
                  return Bench.offers(item, job.name)
              }) else { return }
        let epoch = generation
        stopRound = false
        plannedCount = jobs.count
        roundResults = [:]
        await perform("race") { service in
            // One in-flight POST per key so encrypted row revisions cannot collide.
            var pending = jobs
            while !pending.isEmpty, !self.stopRound, epoch == self.generation, self.canAct, !Task.isCancelled {
                let wave = Bench.wave(pending, lanes: lanes)
                pending.removeAll { wave.contains($0) }
                await withTaskGroup(of: (BenchTarget, TestResult).self) { group in
                    for job in wave {
                        group.addTask {
                            do {
                                let result = try await service.test(id: job.key, model: job.name,
                                                                   prompt: Bench.question, maxTokens: Bench.testCap)
                                return (job, result)
                            } catch {
                                var failure = TestResult()
                                failure.message = VaultFault.message(for: error)
                                return (job, failure)
                            }
                        }
                    }
                    for await (job, result) in group where epoch == self.generation {
                        self.roundResults[job] = result
                    }
                }
            }
        }
        if epoch == generation { await reload(quiet: true) }
    }

    // MARK: The phone's own items

    /// Adds or changes something stored on this phone. Saving never goes on the network.
    @discardableResult
    func saveLocal(_ body: [String: Any], editing old: KeyItem? = nil) async -> KeyItem? {
        var saved: KeyItem?
        await perform("save-local", done: old == nil ? "已保存在本机" : "已保存", phoneOnly: true) { service in
            let item: KeyItem
            if let old { item = try await service.update(id: old.id, body) } else { item = try await service.create(body) }
            self.replace(item)
            saved = item
        }
        return saved
    }

    /// The owner has just read where this key goes and said yes.
    func authorizeAndCheck(_ item: KeyItem) async {
        do { try local?.authorize(id: item.id) } catch { show(.failure, VaultFault.message(for: error)); return }
        await checkLocal(item.id)
    }

    /// The owner says whether this account pays; it is kept as the same mark the Mac uses.
    func setPlan(_ item: KeyItem, _ plan: String) async {
        let tags = item.tags.filter { !["付费", "免费"].contains($0) } + [plan]
        await perform("plan:" + item.id, done: "已记下：" + plan + "账号", phoneOnly: item.isPhoneOwn) { service in
            self.replace(try await service.update(id: item.id, ["tags": tags]))
        }
    }

    func stopPulling(_ item: KeyItem) {
        do { if let updated = try local?.revoke(id: item.id) { replace(updated) } }
        catch { show(.failure, VaultFault.message(for: error)) }
    }

    private func checkLocal(_ id: String) async {
        await perform("usable:" + id, phoneOnly: true) { service in
            self.replace(try await service.check(id: id, what: ["usable"], model: nil))
        }
    }

    /// On opening and on a pull: the backend reads every key again (free), and what it finds is picked up shortly.
    private func askForFreshCheck() {
        guard !isDemo, let remote else { return }
        Task {
            guard (try? await remote.verify()) != nil else { return }
            rechecking = true
            defer { rechecking = false }
            for wait in [20, 40] {
                try? await Task.sleep(for: .seconds(wait))
                await reload(quiet: true)
            }
        }
    }

    /// Pull to refresh, on either screen: read again, then ask again only for the keys already agreed to.
    func refreshAll() async {
        await reload()
        guard !isDemo else { return }
        askForFreshCheck()
        for id in (try? local?.authorized()) ?? [] { await checkLocal(id) }
    }

    // MARK: Updates

    /// Another address, or another try: whatever was found before no longer counts, and late answers are dropped.
    func resetUpdate() {
        updateAsk += 1
        update = nil
        updateNote = ""
    }

    /// Only reads the address the user gave; installing is left to the system.
    func checkUpdate(manual: Bool) async {
        resetUpdate()
        let ask = updateAsk
        let text = UserDefaults.standard.string(forKey: "updateAddress") ?? ""
        guard !text.isEmpty else { if manual { updateNote = "还没填更新地址" }; return }
        guard let url = UpdateInfo.source(text) else { updateNote = "更新地址要是 https 开头的网址"; return }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 15
        let answer = try? await URLSession.shared.data(for: request)
        guard ask == updateAsk else { return }
        guard let (data, response) = answer, (response as? HTTPURLResponse)?.statusCode == 200,
              let info = UpdateInfo.read(data, from: url) else {
            if manual { updateNote = "没读到版本信息，或下载地址和更新地址不是同一个网站" }
            return
        }
        if info.build > Self.build {
            update = info
            updateNote = "有新版本 " + info.version
        } else if manual {
            updateNote = "已经是最新版"
        }
    }

    static var build: Int { Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0 }

    // MARK: Backup to one's own backend

    private var recoveryStore: PairingKeychain { PairingKeychain(host: "recovery-code") }
    var recoveryCode: String? { try? recoveryStore.read() }
    private(set) var hasRecoveryCode = false
    private(set) var backupFailed = UserDefaults.standard.bool(forKey: "backupFailed")
    private func noteBackup(failed: Bool) {
        backupFailed = failed
        UserDefaults.standard.set(failed, forKey: "backupFailed")
    }
    func lookForRecoveryCode() { hasRecoveryCode = recoveryCode != nil }

    func copyRecoveryCode() {
        guard let code = recoveryCode else { show(.failure, "这台手机里读不到恢复码"); return }
        do { try DeviceSecurity.publish(code, as: .secret); show(.success, "恢复码已复制，存到别处；2 分钟后清掉") }
        catch { show(.failure, VaultFault.message(for: error)) }
    }

    /// What the backend holds now against what the phone would put there. Read before asking.
    func backupPlan() async -> Backup.Plan? {
        guard let remote, let local, busy.isEmpty else { show(.failure, "先填好后端"); return nil }
        busy.insert("backup")
        defer { busy.remove("backup") }
        do {
            let items = try local.store.items()
            let held = items.isEmpty ? RemoteBackup() : try await remote.backup()
            return Backup.plan(local: items, remote: held, code: recoveryCode)
        } catch {
            noteBackup(failed: true)
            show(.failure, VaultFault.message(for: error))
            return nil
        }
    }

    func backupToBackend() async {
        guard let remote, let local, busy.isEmpty else { show(.failure, "先填好后端"); return }
        busy.insert("backup")
        defer { busy.remove("backup") }
        do {
            let items = try local.store.items()
            guard !items.isEmpty else { return }
            let code = recoveryCode ?? Backup.newCode()
            try recoveryStore.save(code)
            hasRecoveryCode = true
            #if targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["VAULT_SIM_BACKUP_FAILS"] != nil { throw VaultFault.unavailable }
            #endif
            _ = try await remote.backup(["blob": try Backup.seal(items, code: code), "count": items.count])
            noteBackup(failed: false)
            show(.success, "已备份 \(items.count) 条，恢复码请另外保存好")
        } catch {
            noteBackup(failed: true)
            show(.failure, VaultFault.message(for: error))
        }
    }

    func restoreFromBackend(code: String, previous: Bool = false) async {
        guard let remote, let local, busy.isEmpty else { show(.failure, "先填好后端"); return }
        busy.insert("backup")
        defer { busy.remove("backup") }
        do {
            let code = code.isEmpty ? recoveryCode ?? "" : code.trimmingCharacters(in: .whitespacesAndNewlines)
            let held = try await remote.backup(previous ? ["previous": true] : [:])
            guard !held.blob.isEmpty else {
                throw VaultFault.server(status: 404, message: previous ? "后端没有上一版备份。" : "后端还没有备份。")
            }
            let items = try Backup.open(held.blob, code: code)
            let changed = try local.store.change { Backup.merge(items, into: &$0) }
            try recoveryStore.save(code)
            hasRecoveryCode = true
            show(.success, "取回了 \(changed) 条")
            await reload(quiet: true)
        } catch { show(.failure, VaultFault.message(for: error)) }
    }

    // MARK: Copy

    func copyAddress(_ item: KeyItem) {
        guard !item.baseURL.isEmpty else { show(.failure, "这把钥匙还没填地址"); return }
        do { try DeviceSecurity.publish(item.baseURL) } catch { show(.failure, VaultFault.message(for: error)); return }
        show(.success, "接口地址已复制")
    }

    /// Fetches the full secret and puts it on the clipboard. The owner's own phone:
    /// no extra unlock in the way, and every failure says so.
    private func copySecret(_ item: KeyItem, as kind: Clip.Kind, done: String,
                            make: @escaping (RevealedKey) throws -> String) async {
        guard item.kind != .account else { return }
        if readOnly(item) { show(.failure, Self.needsMac); return }
        let copied = await perform("copy:\(item.id)", phoneOnly: item.isPhoneOwn) { service in
            let revealed = try await service.reveal(id: item.id)
            try DeviceSecurity.publish(try make(revealed), as: kind)
        }
        if copied {
            Haptics.success()
            show(.success, done + firstTime(kind))
        }
    }

    /// How long a copy lasts is said the first time, not on every tap.
    private func firstTime(_ kind: Clip.Kind) -> String {
        let flag = "saidClipboard-\(kind)"
        guard !UserDefaults.standard.bool(forKey: flag) else { return "" }
        UserDefaults.standard.set(true, forKey: flag)
        return kind == .secret ? "，只能在本机粘贴，2 分钟后清掉" : "，10 分钟后自动清掉"
    }

    func copyKey(_ item: KeyItem) async {
        let what = item.kind == .password ? "密码" : item.kind == .note ? "内容" : "Key"
        let kind: Clip.Kind = item.kind == .apiKey ? .key : .secret
        let which = item.kind == .apiKey ? item.displayName + " 尾号 " + item.tail : item.displayName
        await copySecret(item, as: kind, done: "已复制 \(which) 的\(what)") { Clip.key($0) }
    }

    /// Only for showing on screen at the owner's request.
    func secret(_ item: KeyItem) async -> String? {
        if readOnly(item) { show(.failure, "连上 Mac 才能看"); return nil }
        var value: String?
        await perform("show:\(item.id)", phoneOnly: item.isPhoneOwn) { service in value = try await service.reveal(id: item.id).apiKey }
        return value
    }

    func copyModel(_ name: String) {
        do { try DeviceSecurity.publish(name) } catch { show(.failure, VaultFault.message(for: error)); return }
        show(.success, "已复制模型名")
    }

    func copyUsername(_ item: KeyItem) {
        do { try DeviceSecurity.publish(item.username) } catch { show(.failure, VaultFault.message(for: error)); return }
        show(.success, "用户名已复制")
    }

    func copyPair(_ item: KeyItem) async {
        await copySecret(item, as: .key, done: "已复制 \(item.displayName) 的地址和 Key") { revealed in
            guard revealed.baseURL == item.baseURL else {
                throw VaultFault.server(status: 409, message: "地址刚有变化，请下拉刷新后再复制。")
            }
            guard let text = Clip.config(revealed) else {
                throw VaultFault.server(status: 409, message: "这把钥匙还没填地址。")
            }
            return text
        }
    }

    // MARK: Alerts & settings

    func dismiss(_ alert: VaultAlert) async {
        let epoch = generation
        let before = overview.alerts
        overview.alerts.removeAll { $0.id == alert.id }
        let ok = await perform("dismiss:\(alert.id)") { service in
            self.overview.alerts = try await service.dismiss(alertID: alert.id)
        }
        if !ok && epoch == generation { overview.alerts = before }
    }

    func save(prefs: VaultPrefs) async {
        await perform("prefs", done: "设置已保存") { service in
            let (saved, alerts) = try await service.save(settings: prefs)
            self.overview.settings = saved
            self.overview.alerts = alerts
        }
    }

    // MARK: Sources

    func addSource(label: String, host: String, path: String, itemID: String?) async -> Bool {
        await perform("source:add", done: "已登记位置") { service in
            let source = try await service.addSource(label: label, host: host, path: path, itemID: itemID)
            self.overview.sources.append(source)
        }
    }

    func sync(_ source: VaultSource) async {
        await perform("source:\(source.id)") { service in
            let updated = try await service.syncSource(id: source.id)
            if let i = self.overview.sources.firstIndex(where: { $0.id == source.id }) {
                self.overview.sources[i] = updated
            }
            self.show(updated.state == "ok" ? .success : .failure,
                      updated.state == "ok" ? "已同步：\(updated.detail)" : updated.detail)
        }
    }

    func copyContent(of source: VaultSource) async {
        await perform("source:\(source.id)") { service in
            try await DeviceSecurity.authenticate()
            let content = try await service.revealSource(id: source.id)
            try DeviceSecurity.publish(content, as: .secret)
            self.show(.success, "内容已复制")
        }
    }

    func delete(_ source: VaultSource) async {
        await perform("source:\(source.id)", done: "已移除登记") { service in
            try await service.deleteSource(id: source.id)
            self.overview.sources.removeAll { $0.id == source.id }
        }
    }

    // MARK: Navigation helpers

    func showKeys(status: KeyStatus? = nil, family: String? = nil) {
        var next = KeyFilter()
        if let status { next.statuses = [status] }
        next.family = family
        filter = next
        keysPath = []
        tab = .keys
        Haptics.select()
    }

    func open(itemID: String) {
        guard item(itemID) != nil else { return }
        tab = .keys
        keysPath = [itemID]
    }

    func openTest(item: KeyItem, model: String?) {
        benchPage = "test"
        testItemID = item.id
        testModel = model
        tab = .test
    }

    #if targetEnvironment(simulator)
    private var copied = false
    /// Verification only: press one of the copy buttons so the clipboard can be read back.
    private func runCopyScreen() {
        if launchScreen == "relay-detail", homePath.isEmpty,
           let item = keys.first(where: { !$0.isDirect && $0.stability != nil })
            ?? keys.first(where: { $0.stability != nil }) {
            homePath = [item.id]
            return
        }
        guard !copied, let screen = launchScreen, ["copy", "copyconfig", "copyaddress"].contains(screen),
              let item = keys.first(where: { !$0.missingURL }) else { return }
        copied = true
        homePath = [item.id]
        Task {
            try? await Task.sleep(for: .seconds(1))
            switch screen {
            case "copy": await copyKey(item)
            case "copyconfig": await copyPair(item)
            default: copyAddress(item)
            }
        }
    }
    #endif

    private func applyLaunchScreen() {
        #if targetEnvironment(simulator)
        switch launchScreen {
        case "keys": tab = .keys
        case "filter": tab = .keys; filter.family = "glm"
        case "test", "race", "history", "best":
            benchPage = launchScreen ?? "test"
            tab = .test
        case "alerts" where AppTab.remindersEnabled: tab = .alerts
        case "settings": tab = .settings
        case .some(let screen) where !screen.hasPrefix("lib"): tab = .home  // the older shots are of the overview
        default: break
        }
        #endif
    }
}

import CryptoKit
import Foundation

// V35: the phone's own vault, with no backend. Every secret-shaped value is made at run time; no network.
@main struct LocalChecks {
    static func expect(_ ok: Bool, _ message: String = "", line: Int = #line) { precondition(ok, "line \(line) " + message) }
    /// Nothing secret-shaped is written in this file: it is made new on every run.
    static func made(_ prefix: String) -> String { prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "") }
    /// "Just now", for fixtures that are meant to count as recently verified.
    static let seen = ISO8601DateFormatter().string(from: Date())
    static func temp() -> URL { FileManager.default.temporaryDirectory.appending(path: "v34-" + UUID().uuidString + "/vault.bin") }

    final class Log: @unchecked Sendable { var urls: [String] = []; var methods: Set<String> = [] }

    static func checker(_ log: Log, _ replies: [String: (Int, String)]) -> LocalCheck {
        LocalCheck(fetch: { request in
            let url = request.url!.absoluteString
            log.urls.append(url)
            log.methods.insert(request.httpMethod ?? "GET")
            let reply = replies[url] ?? (404, "{}")
            return (reply.0, Data(reply.1.utf8))
        })
    }

    struct Down: VaultService {
        func overview() async throws -> Overview { throw VaultFault.network(-1004) }
        func create(_ body: [String: Any]) async throws -> KeyItem { throw VaultFault.unavailable }
        func update(id: String, _ body: [String: Any]) async throws -> KeyItem { throw VaultFault.unavailable }
        func delete(id: String) async throws { throw VaultFault.unavailable }
        func check(id: String, what: [String], model: String?) async throws -> KeyItem { throw VaultFault.unavailable }
        func test(id: String, model: String, prompt: String, maxTokens: Int) async throws -> TestResult { throw VaultFault.unavailable }
        func checkAll() async throws {}
        func dismiss(alertID: String) async throws -> [VaultAlert] { [] }
        func save(settings: VaultPrefs) async throws -> (VaultPrefs, [VaultAlert]) { (settings, []) }
        func addSource(label: String, host: String, path: String, itemID: String?) async throws -> VaultSource { throw VaultFault.unavailable }
        func syncSource(id: String) async throws -> VaultSource { throw VaultFault.unavailable }
        func revealSource(id: String) async throws -> String { throw VaultFault.unavailable }
        func deleteSource(id: String) async throws {}
        func reveal(id: String) async throws -> RevealedKey { throw VaultFault.unavailable }
    }

    static func main() async throws {
        // A backend is whatever the user types; plain HTTP never leaves one's own network.
        expect(BackendAddress("") == nil && BackendAddress("vault.example.com")?.text == "https://vault.example.com")
        let sharedHost = [100, 64, 0, 7].map(String.init).joined(separator: ".")
        expect(BackendAddress(sharedHost)?.scheme == "http")
        expect(BackendAddress("127.0.0.1:8876")?.text == "http://127.0.0.1:8876")
        expect(BackendAddress("127.0.0.2:80")?.scheme == "http" && BackendAddress("nas.local:9000")?.scheme == "http")
        for bad in ["http://vault.example.com", "http://8.8.8.8", "ftp://x.example", "https://example:@x.example", "https://x.example/path",
                    "https://x.example?query=1", "http://192.0.2.100", "http://192.0.2.7.evil.example"] {
            expect(BackendAddress(bad) == nil, bad)
        }
        let origin = VaultOrigin(BackendAddress("vault.example.com")!)
        expect(origin.isExactOrigin(try origin.url(["v2", "overview"])) && !origin.isExactOrigin(URL(string: "http://vault.example.com:443/v2")))
        print("PASS backend address rules")

        // Fresh install, no backend: add, read back, copy the full secret.
        let file = temp(), key = FixedKey(value: SymmetricKey(size: .bits256))
        let vault = LocalVault(store: LocalStore(file: file, key: key), checker: checker(Log(), [:]))
        let hybrid = HybridVault(local: vault, remote: nil)
        expect(try await hybrid.overview().items.isEmpty)
        let secret = made("pw-")
        let login = try await hybrid.create(["kind": "password", "label": "示例网站", "base_url": "https://site.example",
                                             "username": "demo-user", "api_key": secret])
        expect(login.id.hasPrefix("local-") && login.kind == .password && !login.isKey && login.username == "demo-user")
        let shown = try await hybrid.reveal(id: login.id)
        expect(!login.maskedKey.contains(secret) && Clip.key(shown) == secret)
        let note = try await hybrid.create(["kind": "note", "label": "备忘", "note": "一段要记的话", "api_key": "一段要记的话"])
        let token = try await hybrid.create(["kind": "token", "api_key": made("tk-")])
        expect(token.label == "密钥 / Token")
        expect(try await hybrid.overview().items.map(\.kind) == [.password, .note, .token])
        do { _ = try await hybrid.create(["kind": "token", "api_key": ""]); preconditionFailure("empty saved") } catch {}
        let raw = try Data(contentsOf: file)
        for word in [secret, "示例网站", "demo-user", "一段要记的话"] { expect(raw.range(of: Data(word.utf8)) == nil, "plain text on disk") }
        _ = try await hybrid.update(id: login.id, ["label": "改过名", "api_key": ""])
        expect(Clip.key(try await hybrid.reveal(id: login.id)) == secret, "an empty field keeps the old secret")
        try await hybrid.delete(id: note.id)
        expect(try await hybrid.overview().items.count == 2)
        let wrong = LocalStore(file: file, key: FixedKey(value: SymmetricKey(size: .bits256)))
        do { _ = try wrong.items(); preconditionFailure("opened with another key") } catch {}
        do { try wrong.change { $0.removeAll() }; preconditionFailure("overwrote what it could not read") } catch {}
        expect(try vault.store.items().count == 2)
        print("PASS local add, reveal, update, delete; encrypted on disk and never overwritten blindly")

        // Its own items stay usable when the backend is gone.
        let cut = HybridVault(local: vault, remote: Down())
        expect(try await cut.overview().items.count == 2 && cut.remoteFailure == .network(-1004))
        let empty = HybridVault(local: LocalVault(store: LocalStore(file: temp(), key: key), checker: checker(Log(), [:])), remote: Down())
        expect(try await empty.overview().items.isEmpty && empty.remoteFailure == .network(-1004), "an empty phone still opens")
        print("PASS backend down")

        // Free reads from the phone.
        let log = Log()
        func run(_ url: String, _ replies: [String: (Int, String)]) async throws -> KeyItem {
            var item = LocalItem()
            item.url = url
            item.secret = made("fk-")
            item.checked = try JSONSerialization.data(withJSONObject: await checker(log, replies).run(item))
            return try item.view()
        }
        let deep = try await run("https://api.deepseek.com/v1", [
            "https://api.deepseek.com/user/balance": (200, #"{"balance_infos":[{"currency":"CNY","total_balance":"8.5","topped_up_balance":"8.5","granted_balance":"0"}]}"#),
            "https://api.deepseek.com/v1/models": (200, #"{"data":[{"id":"deepseek-chat"}]}"#)])
        expect(deep.money == 8.5 && deep.state.kind == .good && deep.tier == .paid && !deep.testable, "the backend buttons never apply to the phone's own")
        let router = try await run("https://openrouter.ai/api/v1", [
            "https://openrouter.ai/api/v1/key": (200, #"{"data":{"usage":16,"limit":100,"limit_remaining":83.7,"creator_user_id":"u1"}}"#),
            "https://openrouter.ai/api/v1/credits": (200, #"{"data":{"total_credits":25,"total_usage":23.25}}"#),
            "https://openrouter.ai/api/v1/models": (200, #"{"data":[{"id":"qwen/q"}]}"#)])
        expect(router.money == 1.75 && router.quota.account != nil && router.state.kind == .good)
        let gone = try await run("https://api.openai.com/v1", ["https://api.openai.com/v1/models": (401, #"{"error":{"code":"invalid_api_key"}}"#)])
        expect(gone.state.kind == .dead)
        let blocked = try await run("https://api.anthropic.com", ["https://api.anthropic.com/v1/models": (403, #"{"error":{"type":"unsupported_country_region_territory"}}"#)])
        expect(blocked.state.kind == .limited && blocked.state.tag == "受限" && blocked.state.why.contains("地区"), "where the call came from is not about the key")
        let blank = try await run("https://dashscope.aliyuncs.com/compatible-mode/v1", ["https://dashscope.aliyuncs.com/compatible-mode/v1/models": (200, "{}")])
        expect(blank.state.kind == .unverified && blank.state.tag == "没验证通过" && blank.quota.display == "本地模式查不了额度", "no list is not a refusal")
        let relay = try await run("https://relay.example/v1", [
            "https://relay.example/v1/dashboard/billing/subscription": (200, #"{"hard_limit_usd":20}"#),
            "https://relay.example/v1/dashboard/billing/usage": (200, #"{"total_usage":500}"#)])
        expect(relay.money == 15 && relay.state.kind == .unverified && !relay.testable, "a relay needs a real request")
        let listed = try await run("https://relay.example/v1", ["https://relay.example/v1/models": (200, #"{"data":[{"id":"m-one"}]}"#)])
        expect(listed.usable?.listed == true && listed.models == ["m-one"] && listed.state.kind == .unverified, "listed is not proven")
        expect(!log.urls.contains { $0.contains("chat") || $0.contains("completions") } && log.methods == ["GET"])
        expect(log.urls.allSatisfy { $0.hasPrefix("https://") })
        let http = try await run("http://relay.example/v1", [:])
        expect(http.quota.display == "本地模式查不了额度")
        print("PASS free reads only: balances, refusals, and unknowns")

        let one = made("sk-"), two = made("sk-")
        let loginPrefix = ["sk", "ant", "oat01", ""].joined(separator: "-")
        let shared = Paste.recognise("中转站 https://api.relay.example/v1\nkey: \(one)\n备用 \(two)\nlogin \(made(loginPrefix))")
        expect(shared.map(\.url) == ["https://api.relay.example/v1", "https://api.relay.example/v1"])
        let routed = made("sk-or-v1-")
        expect(Paste.recognise(routed) == [.init(key: routed, url: "https://openrouter.ai/api/v1", provider: "openrouter")])
        expect(Paste.recognise("只是一句话").isEmpty)
        print("PASS pasted text is sorted out")

        let code = Backup.newCode()
        let mine = try vault.store.items()
        let blob = try Backup.seal(mine, code: code)
        expect(code.filter(\.isHexDigit).count == 64 && !blob.contains(secret))
        expect(try Backup.open(blob, code: code) == mine)
        for wrongCode in [Backup.newCode(), "1234"] {
            do { _ = try Backup.open(blob, code: wrongCode); preconditionFailure("opened") } catch {}
        }
        var phone = [mine[0]]
        expect(Backup.merge(mine, into: &phone) == 1 && phone.count == 2 && Backup.merge(mine, into: &phone) == 0)
        print("PASS backup is ciphertext and merges")

        let home = URL(string: "https://x.example/u.json")!
        func read(_ url: String) -> UpdateInfo? { UpdateInfo.read(Data(#"{"version":"1.1","build":40,"url":"\#(url)"}"#.utf8), from: home) }
        expect(read("https://x.example/d")?.build == 40 && read("itms-services://?action=download-manifest&url=https://x.example/m.plist") != nil)
        for bad in ["http://x.example/d", "javascript:1", "https://evil.example/d",
                    "itms-services://?action=download-manifest&url=https://evil.example/m.plist"] { expect(read(bad) == nil, bad) }
        expect(UpdateInfo.source("http://x.example/u.json") == nil && UpdateInfo.source(" https://x.example/u.json ") != nil)
        print("PASS update information")

        try await severe()
        try await second()
        try standard()
        try await reviewed()
        try third()
    }

    /// One counter-example for each thing the independent review called severe.
    static func severe() async throws {
        // 1. Saving sends nothing; a check needs the owner's yes; a new address asks again.
        let log = Log(), key = FixedKey(value: SymmetricKey(size: .bits256))
        let vault = LocalVault(store: LocalStore(file: temp(), key: key), checker: checker(log, [:]))
        let secret = made("sk-")
        let saved = try await vault.create(["kind": "api_key", "base_url": "https://relay-a.example/v1", "api_key": secret])
        expect(log.urls.isEmpty && !saved.testable)
        do { _ = try await vault.check(id: saved.id, what: ["usable"], model: nil); preconditionFailure("sent without consent") } catch {}
        expect(try log.urls.isEmpty && vault.authorized().isEmpty)
        try vault.authorize(id: saved.id)
        _ = try await vault.check(id: saved.id, what: ["usable"], model: nil)
        let allowed = LocalCheck.destinations("https://relay-a.example/v1")
        expect(allowed == ["relay-a.example"] && !log.urls.isEmpty && log.urls.allSatisfy { URL(string: $0)?.host == "relay-a.example" })
        expect(try vault.authorized() == [saved.id])
        _ = try await vault.update(id: saved.id, ["base_url": "https://relay-b.example/v1"])
        let moved = try await vault.overview().items[0]
        log.urls = []
        do { _ = try await vault.check(id: saved.id, what: ["usable"], model: nil); preconditionFailure("old consent reused") } catch {}
        expect(try log.urls.isEmpty && vault.authorized().isEmpty && moved.usable == nil && !moved.quota.isAvailable)
        expect(LocalCheck.destinations("https://api.deepseek.com/v1") == ["api.deepseek.com"])
        expect(LocalCheck.destinations("https://proxy.deepseek.com/v1") == ["api.deepseek.com", "proxy.deepseek.com"])
        expect(LocalCheck.destinations("https://edge.example:8443/v1") == ["edge.example:8443"])
        expect(LocalCheck.destinations("http://relay-a.example").isEmpty)

        // Two sites in one paste keep their own keys; an unclear one is left blank and must be confirmed.
        let a = made("sk-"), b = made("sk-")
        let blocks = Paste.recognise("站A https://a.example/v1\n\(a)\n\n站B https://b.example/v1\n\(b)")
        expect(blocks.map(\.url) == ["https://a.example/v1", "https://b.example/v1"])
        expect(Paste.recognise("\(a) https://a.example\n\(b) https://b.example").map(\.url) == ["https://a.example", "https://b.example"])
        expect(Paste.recognise("https://a.example/v1 \(a) https://b.example/v1 \(b)").map(\.url) == ["https://a.example/v1", "https://b.example/v1"])
        let muddle = Paste.recognise("https://a.example https://b.example\n\(a)\n\(b)")
        expect(muddle.map(\.url) == ["", ""] && muddle.allSatisfy(\.unclear))
        var draft = LocalDraft()
        draft.pasted = "站A https://a.example/v1\n\(a)\n\n站B https://b.example/v1\n\(b)"
        draft.recognise()
        expect(draft.pasted.isEmpty && !draft.ready(kind: .apiKey, editing: false))
        draft.rows[1].url = "https://c.example/v1"
        draft.rows[0].confirmed = true; draft.rows[1].confirmed = true
        let bodies = draft.bodies(kind: .apiKey, editing: nil)
        expect(draft.ready(kind: .apiKey, editing: false)
               && bodies.map { $0["base_url"] as? String } == ["https://a.example/v1", "https://c.example/v1"],
               "a hand-changed address is what gets saved")
        print("PASS severe 1: save never networks; consent, destinations and pairing")

        // 2. A password typed under one kind never reaches another.
        var drafts: [LocalItem.Kind: LocalDraft] = [:]
        let typed = made("pw-")
        drafts[.password, default: .init()].secret = typed
        drafts[.password, default: .init()].url = "https://site.example"
        for kind in [LocalItem.Kind.note, .apiKey, .token] {
            let held = drafts[kind] ?? LocalDraft()
            let body = held.bodies(kind: kind, editing: nil)[0]
            expect(held.secret.isEmpty && !body.values.contains { "\($0)".contains(typed) || "\($0)".contains("site.example") })
            expect(!held.ready(kind: kind, editing: false))
        }
        var mixed = LocalDraft()
        mixed.url = "https://left.example"; mixed.username = "left"; mixed.secret = typed
        expect(mixed.bodies(kind: .note, editing: nil)[0]["base_url"] == nil
               && mixed.bodies(kind: .token, editing: nil)[0]["username"] == nil)
        var wiped = LocalDraft()
        expect(!wiped.ready(kind: .note, editing: true))
        wiped.secret = "正文"
        expect(wiped.ready(kind: .note, editing: true))
        print("PASS severe 2: drafts stay apart")

        // 3. An empty phone cannot replace the backup, and the question says what is on both sides.
        let code = Backup.newCode()
        var mine = LocalItem(); mine.secret = made("pw-"); mine.consent = "relay-a.example"
        let held = RemoteBackup(blob: try Backup.seal([mine, mine], code: code), count: 2, at: "2026-12-13T12:00:00+00:00")
        expect(!Backup.plan(local: [], remote: held, code: code).allowed)
        let fewer = Backup.plan(local: [mine], remote: held, code: code)
        expect(fewer.allowed && fewer.message.contains("后端现有：2 条") && fewer.message.contains("本机：1 条")
               && fewer.message.contains("少 1 条") && fewer.message.contains("上一版"))
        expect(Backup.plan(local: [mine], remote: held, code: Backup.newCode()).message.contains("打不开"))
        expect(try Backup.open(held.blob, code: code).allSatisfy { $0.consent == nil }, "a new phone asks again")
        print("PASS severe 3: backup cannot be overwritten blindly")

        // 4. The menu copies only what is on screen and works.
        func row(_ n: Int, state: String) throws -> KeyItem {
            var item = LocalItem()
            item.name = "work-\(n)"; item.url = "https://same.example/v1"; item.secret = made("sk-")
            item.checked = Data((state == "good"
                ? #"{"usable":{"ok":true,"at":"\#(seen)","models":[{"name":"m","ms":100,"at":"\#(seen)"}]}}"#
                : #"{"usable":{"ok":false,"cause":"key_invalid","at":"\#(seen)"}}"#).utf8)
            return try item.view()
        }
        let many = try (1...44).map { try row($0, state: $0 == 33 ? "dead" : "good") }
        let searched = Shelf.groups(many, official: false, search: "work-33")
        expect(searched.count == 1 && searched[0].rows.map(\.label) == ["work-33"] && searched[0].all.count == 44)
        expect(Shelf.best(of: searched[0].rows) == nil, "a dead row is never offered, nor another in its place")
        let other = Shelf.groups(many, official: false, search: "work-41")[0]
        expect(Shelf.best(of: other.rows)?.label == "work-41")
        let tail = String(many[6].maskedKey.suffix(4))
        expect(Shelf.groups(many, official: false, search: tail)[0].rows.contains { $0.id == many[6].id })
        expect(Simple.named(many[6]).contains("work-7") && Simple.named(many[6]).hasSuffix(tail))
        let swap = Simple.alternatives(to: many[32], in: many)
        expect(swap.same != nil && swap.same?.id != many[32].id && swap.same?.state.usable == true && swap.other == nil)
        print("PASS severe 4: copy only what is shown and works")

        // 6 (and medium 8, 9). Short-lived local copies; a pairing that could not be read is looked for again.
        expect(Clip.policy(.secret, keysStayHere: false) == (120, true))
        expect(Clip.policy(.key, keysStayHere: false) == (600, false) && Clip.policy(.key, keysStayHere: true).localOnly)
        expect(EarlierPairing.migrate(saved: nil, done: false) { .unreadable } == (nil, false))
        expect(EarlierPairing.migrate(saved: nil, done: false) { .nothing } == (nil, false))
        expect(EarlierPairing.migrate(saved: nil, done: false) { .found("127.0.0.1") } == ("http://127.0.0.1:8876", true))
        expect(EarlierPairing.migrate(saved: nil, done: true) { .found("127.0.0.1") } == (nil, true))
        expect(Simple.trouble(try row(1, state: "dead")).contains("发给") == false)
        print("PASS clipboard rules and pairing migration")
    }

    /// A backend that answers slowly: something is added on the phone while it is being waited for.
    struct Slow: VaultService {
        let meanwhile: @Sendable () async throws -> Void
        func overview() async throws -> Overview { try await meanwhile(); return Overview() }
        func create(_ body: [String: Any]) async throws -> KeyItem { throw VaultFault.unavailable }
        func update(id: String, _ body: [String: Any]) async throws -> KeyItem { throw VaultFault.unavailable }
        func delete(id: String) async throws {}
        func check(id: String, what: [String], model: String?) async throws -> KeyItem { throw VaultFault.unavailable }
        func test(id: String, model: String, prompt: String, maxTokens: Int) async throws -> TestResult { throw VaultFault.unavailable }
        func checkAll() async throws {}
        func dismiss(alertID: String) async throws -> [VaultAlert] { [] }
        func save(settings: VaultPrefs) async throws -> (VaultPrefs, [VaultAlert]) { (settings, []) }
        func addSource(label: String, host: String, path: String, itemID: String?) async throws -> VaultSource { throw VaultFault.unavailable }
        func syncSource(id: String) async throws -> VaultSource { throw VaultFault.unavailable }
        func revealSource(id: String) async throws -> String { throw VaultFault.unavailable }
        func deleteSource(id: String) async throws {}
        func reveal(id: String) async throws -> RevealedKey { throw VaultFault.unavailable }
    }

    /// The second review's findings, one counter-example each.
    static func second() async throws {
        // Severe 1: what the tile names is what it copies, whatever was picked before the model was changed.
        let key = FixedKey(value: SymmetricKey(size: .bits256))
        let vault = LocalVault(store: LocalStore(file: temp(), key: key), checker: checker(Log(), [:]))
        func add(_ host: String, model: String?) async throws -> KeyItem {
            let made = try await vault.create(["kind": "api_key", "base_url": "https://\(host)/v1", "api_key": self.made("sk-")])
            try vault.store.change { items in
                let at = items.firstIndex { $0.id == made.id }!
                items[at].checked = Data((model.map {
                    #"{"usable":{"ok":true,"at":"\#(seen)","models":[{"name":"\#($0)","ms":100,"at":"\#(seen)"}]}}"#
                } ?? #"{"usable":{"ok":true,"listed":true,"at":"\#(seen)","models":[]}}"#).utf8)
            }
            return try await vault.overview().items.first { $0.id == made.id }!
        }
        let gpt = try await add("g.example", model: "gpt-5.4")
        let claude = try await add("c.example", model: "claude-sonnet-5")
        let spare = try await add("g.example", model: nil)  // same site, never tried
        let keys = [gpt, claude, spare]
        func copied(_ item: KeyItem) async throws -> String { String(try await vault.reveal(id: item.id).apiKey.suffix(4)) }
        for (want, picked) in [(Simple.Want.all, ""), (.gpt, gpt.id), (.claude, gpt.id), (.gpt, claude.id), (.all, spare.id)] {
            let shown = Simple.choice(keys, want: want, picked: picked)!
            expect(try await copied(shown) == shown.tail, "the tail on the tile is the one copied")
            expect(Simple.candidates(keys, want: want).contains { $0.id == shown.id } && shown.state.usable)
        }
        expect(Simple.choice(keys, want: .claude, picked: gpt.id)?.id == claude.id, "a picked GPT key does not survive asking for Claude")
        expect(Simple.choice([gpt, spare], want: .claude, picked: gpt.id) == nil, "nothing matches: nothing to copy")
        expect(Simple.choice(keys, want: .all, picked: spare.id)?.id != spare.id, "an untried key is never the one copied")
        expect(Simple.untried(keys).never.map(\.id) == [spare.id])
        print("PASS review 2, severe 1: the tile, its menu and the copy agree")

        // Severe 2: what was backed up opens on a phone that starts with nothing.
        _ = try await vault.create(["kind": "note", "label": "备忘", "note": "一句话", "api_key": UUID().uuidString])
        let code = Backup.newCode(), blob = try Backup.seal(try vault.store.items(), code: code)
        let fresh = LocalStore(file: temp(), key: FixedKey(value: SymmetricKey(size: .bits256)))
        expect(try fresh.items().isEmpty)
        _ = try fresh.change { Backup.merge(try Backup.open(blob, code: code), into: &$0) }
        expect(try fresh.items().count == 4 && fresh.items().map(\.secret) == vault.store.items().map(\.secret))
        print("PASS review 2, severe 2: a fresh phone gets everything back")

        // Medium 3: something added while the backend is slow is in the list it returns.
        let late = LocalVault(store: LocalStore(file: temp(), key: key), checker: checker(Log(), [:]))
        let slow = HybridVault(local: late, remote: Slow { _ = try await late.create(["kind": "token", "label": "新加的", "api_key": self.made("tk-")]) })
        expect(try await slow.overview().items.map(\.label) == ["新加的"])

        // Medium 4: a state filter hides logins from the rows and from the count alike.
        var login = LocalItem(); login.kind = .password; login.name = "site"; login.username = "someone"; login.secret = made("pw-")
        let mixed = try [login.view(), gpt]
        let filtered = Shelf.results(mixed, side: 0, only: .arrears, search: "someone", inNotes: false)
        expect(filtered.count == 0 && filtered.isEmpty)
        let open = Shelf.results(mixed, side: 0, only: nil, search: "someone", inNotes: false)
        expect(open.count == 1 && open.logins.count == 1 && open.official.isEmpty && open.relay.isEmpty)

        // Medium 2: the yes can be taken back.
        let asked = try await vault.create(["kind": "api_key", "base_url": "https://r.example/v1", "api_key": made("sk-")])
        try vault.authorize(id: asked.id)
        expect(try await vault.overview().items.first { $0.id == asked.id }?.pullAllowed == true)
        expect(try vault.revoke(id: asked.id).pullAllowed == false && !vault.authorized().contains(asked.id))
        print("PASS review 2, medium: slow backend, one count, consent can be withdrawn")
    }

    /// V37: green means "take it now and it works with a good model", and nothing less.
    static func standard() throws {
        let now = Date(), stamp = ISO8601DateFormatter()
        func ago(_ seconds: TimeInterval) -> String { stamp.string(from: now.addingTimeInterval(-seconds)) }
        /// A relay that answered with `models`; the Mac last saw its key accepted `seen` seconds ago.
        func relay(_ tail: String, models: [String], seen: TimeInterval = 60, answered: TimeInterval = 600,
                   extra: String = "", failed: String = "", host: String = "r.example") throws -> KeyItem {
            let lines = models.map { #"{"name":"\#($0)","ms":100,"at":"\#(ago(answered))"}"# }.joined(separator: ",")
            let text = #"{"id":"\#(tail)","kind":"api_key","label":"\#(tail)","base_url":"https://\#(host)/v1","masked_key":"sk-a…\#(tail)","alive":{"at":"\#(ago(seen))","ok":true},"usable":{"ok":true,"at":"\#(ago(seen > 7200 ? seen : answered))","models":[\#(lines)],"failed":[\#(failed)]}\#(extra)}"#
            return try JSONDecoder().decode(KeyItem.self, from: Data(text.utf8))
        }
        let fine = try relay("fine", models: ["claude-sonnet-5", "gpt-5.4"])
        expect(fine.state.kind == .good && fine.verifiedText.contains("上次对话成功"))

        // Seen too long ago: not green, whatever it did before.
        let stale = try relay("stal", models: ["claude-sonnet-5"], seen: 3 * 3600, answered: 3 * 3600)
        expect(stale.state.kind == .unverified && stale.state.tag == "过期" && Shelf.bucket(stale.state) == .untested)
        expect(try relay("mute", models: ["gpt-5.4"], answered: 8 * 86400).state.tag == "过期", "no real answer for a week")

        // Only old models: yellow, and it says which.
        let old = try relay("olds", models: ["gpt-4o", "glm-4.5-flash", "claude-3-5-sonnet-20241022"])
        expect(old.state.kind == .limited && old.state.tag == "只剩旧模型" && old.state.why.contains("gpt-4o"))
        expect(try relay("mixd", models: ["gpt-4o", "deepseek-v4-pro"]).state.kind == .good, "one current model is enough")
        for (name, isOld) in [("gpt-5", false), ("o3-mini", true), ("claude-opus-4-5-20251101", false), ("claude-sonnet-4-20250514", true),
                              ("deepseek-v3.2", false), ("deepseek-v3-0324", true), ("glm-5-3-flash-260828", false), ("qwen-72b-chat", true),
                              ("qwen3.8-max", false), ("doubao-seed-2-1-lite-260915", false), ("deepseek-chat", false), ("x/kimi-k2.6", false)] {
            expect(Standard.isOld(name) == isOld, name)
        }

        // A free account: yellow, from the mark the App already had.
        let free = try relay("free", models: ["gpt-5.4"], extra: #","tags":["免费"]"#)
        expect(free.state.kind == .limited && free.state.tag == "免费账号" && Shelf.bucket(free.state) == .limited)

        // A current model refused for money or queueing: part of the key is down.
        let part = try relay("part", models: ["deepseek-v4-pro"],
                             extra: #","quota":{"state":"available","unit":"CNY","remaining":50}"#, failed: #"{"name":"glm-5.3","cause":"arrears","title":"账户欠费"}"#)
        expect(part.state.kind == .limited && part.state.tag == "部分可用" && part.state.why.contains("glm-5.3"))

        // The newest free read refused the key: dead, though it answered before.
        let dead = try relay("dead", models: ["gpt-5.4"], extra: #","health":{"state":"error","detail":"Key 已失效","checked_at":"\#(ago(10))"}"#)
        expect(dead.state.kind == .dead)

        // The big number counts green only; the bar and the pills agree with it.
        let all = [fine, stale, old, free, part, dead]
        let buckets = Shelf.counts(all), wall = Wall.counts(all)
        expect(buckets[.good] == 1 && buckets[.limited] == 3 && buckets[.untested] == 1 && buckets[.dead] == 1)
        expect(wall.usable == buckets[.good] && wall.limited == buckets[.limited] && wall.untested == buckets[.untested]
               && wall.broken == (buckets[.dead] ?? 0) + (buckets[.arrears] ?? 0), "the overview and the pills agree")

        // Only green is recommended. An explicit backup choice is not persisted as the next recommendation.
        let other = try relay("free2", models: ["gpt-5.4"], extra: #","tags":["免费"]"#, host: "f.example")
        expect(Simple.candidates([fine, other, stale], want: .all).map(\.id) == ["fine"])
        expect(Shelf.best(of: [old, fine])?.id == "fine")
        let noneGreen = [other, stale, dead]
        expect(Simple.candidates(noneGreen, want: .all).isEmpty && Simple.recommend(noneGreen, want: .all).isEmpty)
        expect(Simple.shown(noneGreen, want: .all, picked: other.id, held: other.id) == nil)
        expect(Simple.shown(noneGreen, want: .all, picked: "", held: "", backup: other.id)?.id == other.id)
        expect(Simple.shown(noneGreen, want: .all, picked: "", held: "", backup: dead.id) == nil)
        let only = Simple.backups(noneGreen, want: .all)
        expect(!only.isEmpty && !only.contains { $0.id == "dead" } && only.allSatisfy { !$0.state.usable && $0.state.secondBest })

        // Review: the menu's tick is on the key in use, even when it is the site's second one.
        let second = try relay("sec2", models: ["gpt-5.4"])
        let rows = Simple.providerRows(Simple.recommend([fine, second], want: .all), current: second)
        expect(rows.map(\.id) == ["sec2"])
        print("PASS v37: stale, old-only, free and partly-down keys are not green; dead turns red; only green is offered first")
    }

    /// V38: each counter-example of the v37 review, on made-up records.
    static func reviewed() async throws {
        let now = Date(), stamp = ISO8601DateFormatter()
        func ago(_ seconds: TimeInterval) -> String { stamp.string(from: now.addingTimeInterval(-seconds)) }
        func item(_ tail: String, _ rest: String, alive: TimeInterval? = 60) throws -> KeyItem {
            try item(tail, "api.openai.com", rest, alive: alive)
        }
        func item(_ tail: String, _ host: String, _ rest: String, alive: TimeInterval? = 60) throws -> KeyItem {
            let standing = alive.map { #","alive":{"at":"\#(ago($0))","ok":true}"# } ?? ""
            let text = #"{"id":"\#(tail)","kind":"api_key","label":"\#(tail)","base_url":"https://\#(host)/v1","masked_key":"sk-a…\#(tail)"\#(standing)\#(rest)}"#
            return try JSONDecoder().decode(KeyItem.self, from: Data(text.utf8))
        }
        func models(_ names: String...) -> String { #","models":["# + names.map { "\"\($0)\"" }.joined(separator: ",") + "]" }
        func answered(_ names: [String], _ seconds: TimeInterval = 600, failed: String = "") -> String {
            let rows = names.map { #"{"name":"\#($0)","ms":100,"at":"\#(ago(seconds))"}"# }.joined(separator: ",")
            return #","usable":{"ok":true,"at":"\#(ago(seconds))","models":[\#(rows)],"failed":[\#(failed)]}"#
        }

        // Severe 1: the latest list says what there is; history only what was used.
        let retired = try item("hist", models("gpt-4o") + #","usable":{"ok":true,"listed":true,"at":"\#(ago(60))","models":[],"history":[{"name":"gpt-5","at":"\#(ago(600))"}]}"#)
        expect(retired.state.kind == .limited && retired.state.tag == "只剩旧模型", "history does not keep it green")
        let pictures = try item("pics", models("gpt-image-2", "bge-m3") + #","usable":{"ok":true,"listed":true,"at":"\#(ago(60))","models":[]}"#)
        expect(pictures.state.kind == .limited && pictures.state.why == "没查到可用的对话模型")
        let current = try item("good", models("gpt-5") + #","usable":{"ok":true,"listed":true,"at":"\#(ago(60))","models":[]}"#)
        expect(current.state.kind == .good && Simple.candidates([retired, current], want: .gpt).map(\.id) == ["good"])
        expect(!Simple.wanted(retired, .gpt).contains("gpt-5"))

        // Severe 2: three things kept apart. A refusal is undone by a later read; failures and history are not.
        let answers = models("gpt-5", "glm-5") + answered(["gpt-5"], failed: #"{"name":"glm-5","cause":"rate_limited","title":"t"}"#)
        let shut = try item("shut", "r.example", answers + #","alive":{"at":"\#(ago(5))","ok":false,"cause":"key_invalid"}"#, alive: nil)
        expect(shut.state.kind == .dead && shut.verifiedText.hasSuffix("被拒"))
        let back = try item("back", "r.example", answers, alive: 1)
        expect(back.state.kind == .limited && back.state.tag == "部分可用", "a list coming back does not wipe the failure")
        let gone = try item("gone", "r.example", models("gpt-4o") + #","usable":{"ok":false,"cause":"no_model","models":[],"failed":[],"history":[{"name":"gpt-5","at":"\#(ago(600))"}]}"#)
        expect(!gone.state.usable && !gone.state.broken && Simple.candidates([gone, current], want: .gpt).map(\.id) == ["good"])

        // Severe 3: only an outright refusal, with the site's own words.
        let bad: [String: Any] = ["error": ["code": "invalid_api_key"]]
        func refusal(_ status: Int, _ doc: [String: Any]) -> String? {
            let read = ReadVerdict.read(status, doc)
            return read.kind == .dead ? read.why : nil
        }
        expect(refusal(401, bad) == "key_invalid" && refusal(200, bad) == "key_invalid")
        for (status, doc) in [(401, [:]), (403, [:]), (429, bad), (503, bad), (500, bad), (0, [:]), (200, [:])] as [(Int, [String: Any])] {
            expect(refusal(status, doc) == nil, "\(status)")
        }
        let key = FixedKey(value: SymmetricKey(size: .bits256))
        final class Answer: @unchecked Sendable { var status = 200; var body = #"{"data":[{"id":"gpt-5"}]}"# }
        let answer = Answer()
        let vault = LocalVault(store: LocalStore(file: temp(), key: key), checker: LocalCheck(fetch: { _ in (answer.status, Data(answer.body.utf8)) }))
        let mine = try await vault.create(["kind": "api_key", "base_url": "https://api.openai.com/v1", "api_key": made("sk-")])
        try vault.authorize(id: mine.id)
        let first = try await vault.check(id: mine.id, what: ["usable"], model: nil)
        expect(first.state.kind == .good)
        for (status, body) in [(503, #"{"error":{"code":"invalid_api_key"}}"#), (401, "<html>proxy</html>"), (429, "{}"), (200, #"{"data":[]}"#)] {
            answer.status = status; answer.body = body
            let after = try await vault.check(id: mine.id, what: ["usable"], model: nil)
            // V40: only the first temporary failure keeps green.
            expect(after.catalog?.lastSuccessAt == first.catalog?.lastSuccessAt && after.listMissed && !after.state.broken
                   && (status == 503 ? after.state.kind == .good : after.state.tag == "没验证通过"),
                   "\(status) keeps the last good read and says this one got nothing")
        }
        answer.status = 401; answer.body = #"{"error":{"code":"invalid_api_key"}}"#
        expect(try await vault.check(id: mine.id, what: ["usable"], model: nil).state.kind == .dead)
        answer.status = 200; answer.body = #"{"data":[{"id":"gpt-4o"}]}"#
        let recovered = try await vault.check(id: mine.id, what: ["usable"], model: nil)
        expect(recovered.state.kind == .limited && recovered.state.tag == "只剩旧模型", "recovered, judged by today's list")

        // Medium 4: the family first, then versions; reasons on rows; stale and never-tried apart.
        let mixed = try item("oldg", "a.example", models("gpt-4o", "claude-opus-5") + answered(["gpt-4o", "claude-opus-5"]))
        let newer = try item("newg", "b.example", models("gpt-5") + answered(["gpt-5"]))
        expect(mixed.state.usable && newer.state.usable)
        expect(Simple.candidates([mixed, newer], want: .gpt).map(\.id) == ["newg"])
        expect(Simple.choice([mixed, newer], want: .gpt, picked: "oldg")?.id == "newg", "a key picked earlier does not survive")
        expect(Simple.note(mixed, .gpt) == "只有旧 GPT" && Simple.note(mixed, .claude) == nil)
        expect(Simple.candidates([mixed], want: .gpt).map(\.id) == ["oldg"], "with nothing better it is offered, and says so")
        let expired = try item("expd", "c.example", models("gpt-5") + answered(["gpt-5"], 9 * 86400))
        let never = try item("nevr", "d.example", "", alive: nil)
        let split = Simple.untried([expired, never])
        expect(split.stale.map(\.id) == ["expd"] && split.never.map(\.id) == ["nevr"])

        // Medium 5: versions as whole numbers, spellings unified, other uses left out.
        for name in ["chatgpt-4o-latest", "gpt4.1", "openai/GPT-4o-2024-11-20", "qwen-32b-chat", "claude-3-5-sonnet-20241022", "o3-mini"] {
            expect(Standard.era(name) == .old, name)
        }
        for name in ["glm-4.10", "gpt-5-latest", "claude-opus-4-5-20251101", "glm-5-3-flash-260828"] { expect(Standard.era(name) == .current, name) }
        for name in ["deepseek-chat", "gpt-oss-120b", "some-new-thing"] { expect(Standard.era(name) == .unknown, name) }
        for name in ["bge-m3", "cogview-3", "cosyvoice-v2", "text-embedding-3", "whisper-1"] { expect(Standard.era(name) == .notChat, name) }
        let padded = try item("padd", "e.example", models("gpt-4o", "bge-m3", "cogview-3") + answered(["gpt-4o"]))
        expect(padded.state.tag == "只剩旧模型")

        // Medium 6: the owner's mark first; packs and one refused model do not make an account free.
        let pack = #","quota":{"state":"available","unit":"CNY","remaining":0,"details":[{"name":"资源包","unit":"次","remaining":10}]}"#
        expect(try item("pack", "open.bigmodel.cn", models("glm-5") + pack).tier == .unknown)
        expect(try item("one", "r.example", answered(["gpt-5"], failed: #"{"name":"glm-5","cause":"quota_used","title":"t"}"#)).tier == .unknown)
        expect(try item("paid", "open.bigmodel.cn", pack + #","tags":["付费"]"#).tier == .paid)
        expect(Tier.free.sentence.contains("只能用免费模型") == false)
        let marked = try await vault.update(id: mine.id, ["tags": ["免费"]])
        expect(marked.tier == .free && marked.state.tag == "免费账号", "the phone's own key can be marked by hand")

        // Medium 8: a time in the future proves nothing; the edges; one instant; out of reach, nothing greys.
        let tomorrow = try item("futr", "r.example", models("gpt-5") + answered(["gpt-5"], -86400), alive: -86400)
        expect(tomorrow.verifiedAt(now: now) == nil && tomorrow.state(now: now).kind == .unverified)
        let edge = try item("edge", "r.example", models("gpt-5") + answered(["gpt-5"], 7200), alive: 7200)
        let at = Date(timeIntervalSince1970: (now.timeIntervalSince1970).rounded(.down))
        expect(edge.state(now: at).kind == .good && edge.state(now: at.addingTimeInterval(2)).kind == .unverified)
        Standard.clock = now.addingTimeInterval(3 * 3600)
        expect(current.state.kind == .unverified, "the clock moving on is enough, no request needed")
        Standard.frozen = now
        var local = LocalItem(); local.url = "https://api.openai.com/v1"; local.secret = made("sk-"); local.checked = Data("{}".utf8)
        expect(current.state.kind == .good && Standard.time(phoneOwn: true) == Standard.clock, "only the backend's items are held")
        Standard.clock = nil; Standard.frozen = nil

        // Medium 9: one sorting everywhere.
        let free = try item("free", "f.example", models("gpt-5") + answered(["gpt-5"]) + #","tags":["免费"]"#)
        let onlyPending = [free, retired, expired]
        let ring = Wall.counts(onlyPending), pills = Shelf.counts(onlyPending)
        expect(ring.usable == 0 && ring.broken == 0 && Wall.problems(onlyPending).isEmpty)
        expect(Shelf.pending(onlyPending) == (2, 1) && ring.limited == pills[.limited] && ring.untested == pills[.untested])
        let queued = try item("wait", "g.example", #","usable":{"ok":false,"cause":"rate_limited","models":[],"failed":[{"name":"m","cause":"rate_limited","title":"t"}]}"#)
        expect(Shelf.bucket(queued.state) == .limited && Wall.problems([queued]).isEmpty, "queueing is limited, not a problem")
        var twin = current; twin.id = "twin"; twin.duplicateOf = "good"
        expect(twin.isExtraCopy && !Simple.candidates([current, twin], want: .all).contains { $0.id == "twin" })

        // Minor 10: what was read and what answered are said separately.
        expect(newer.verifiedText.contains("确认钥匙"))
        expect(newer.verifiedText.contains("上次对话成功："))
        print("PASS v38: the review's counter-examples")
    }

    /// V39: each counter-example of the v38 review that the shared table does not cover.
    static func third() throws {
        let now = Date(), stamp = ISO8601DateFormatter(), day = 86400.0
        func ago(_ seconds: TimeInterval) -> String { stamp.string(from: now.addingTimeInterval(-seconds)) }
        func item(_ tail: String, _ host: String, _ rest: String) throws -> KeyItem {
            let text = #"{"id":"\#(tail)","kind":"api_key","label":"\#(tail)","base_url":"https://\#(host)/v1","masked_key":"sk-a…\#(tail)"\#(rest)}"#
            return try JSONDecoder().decode(KeyItem.self, from: Data(text.utf8))
        }
        let alive = #","alive":{"at":"\#(ago(60))","ok":true}"#
        func models(_ names: [String]) -> String { #","models":["# + names.map { "\"\($0)\"" }.joined(separator: ",") + "]" }
        func answered(_ pairs: [(String, TimeInterval)]) -> String {
            let rows = pairs.map { #"{"name":"\#($0.0)","ms":100,"at":"\#(ago($0.1))"}"# }.joined(separator: ",")
            return #","usable":{"ok":true,"models":[\#(rows)]}"#
        }

        // B: seven days are counted per model, among what is listed now.
        let mixed = try item("mixx", "r.example", alive + models(["gpt-5", "claude-sonnet-5"]) + answered([("gpt-5", 10 * day), ("claude-sonnet-5", 300)]))
        expect(mixed.state.kind == .good && mixed.fresh(now: now) == ["claude-sonnet-5"])
        expect(Simple.candidates([mixed], want: .gpt).isEmpty, "a GPT that last answered ten days ago is not offered")
        expect(Simple.candidates([mixed], want: .claude).map(\.id) == ["mixx"])
        expect(mixed.answers(now: now).map(\.name) == ["claude-sonnet-5", "gpt-5"], "the page can say which answered when")
        let older = try item("oldr", "r.example", alive + models(["gpt-4o", "gpt-5"]) + answered([("gpt-4o", 300), ("gpt-5", 10 * day)]))
        expect(older.state.kind == .limited && older.state.tag == "只剩旧模型", older.state.why)
        let vectors = try item("vect", "r.example", alive + models(["gpt-5", "bge-m3"]) + answered([("bge-m3", 300), ("gpt-5", 10 * day)]))
        expect(vectors.state.kind == .unverified && vectors.state.tag == "过期" && vectors.state.why.contains("待重验：gpt-5"), vectors.state.why)

        // D: a failure of a model that is no longer listed says nothing today.
        let moved = try item("movd", "r.example", alive + models(["gpt-4o"])
            + #","usable":{"ok":false,"cause":"rate_limited","models":[],"failed":[{"name":"glm-5","cause":"rate_limited","title":"t"}],"history":[{"name":"gpt-5","at":"\#(ago(day))"}]}"#)
        expect(!moved.state.broken && moved.state.tag == "只剩旧模型", "\(moved.state.kind) \(moved.state.why)")

        // Rule 5: only old ones and a name nobody knows: a new model to be confirmed.
        let alias = try item("alia", "api.openai.com", alive + models(["gpt-4o", "brand-new-one"]) + #","usable":{"ok":true,"listed":true,"at":"\#(ago(60))","models":[]}"#)
        expect(alias.state.kind == .limited && alias.state.tag == "新型号待确认", alias.state.why)
        let unknownOnly = try item("unkn", "api.openai.com", alive + models(["deepseek-chat"]) + #","usable":{"ok":true,"listed":true,"at":"\#(ago(60))","models":[]}"#)
        expect(unknownOnly.state.kind == .good)

        // E: nothing paid in is not nothing to use; no sign of the plan asks only at vendors known for a free tier.
        func quota(_ left: Double, _ details: String) -> String {
            #","quota":{"state":"available","unit":"USD","remaining":\#(left),"checked_at":"\#(ago(60))","details":[\#(details)]}"#
        }
        let listedOK = #","usable":{"ok":true,"listed":true,"at":"\#(ago(60))","models":[]}"#
        let neverPaid = try item("never", "openrouter.ai", alive + models(["openai/gpt-5"]) + listedOK
            + #","quota":{"state":"available","kind":"spendable","unit":"USD","remaining":0,"checked_at":"\#(ago(60))","details":[{"name":"账户里剩的充值","unit":"USD","remaining":0,"total":0},{"name":"今天免费模型还能用","unit":"次","remaining":50}]}"#)
        expect(neverPaid.state.kind == .limited && neverPaid.state.why == "付费余额为 0，免费额度可用（今天还有 50 次）", neverPaid.state.why)
        let marked = try item("mkfr", "api.deepseek.com", alive + models(["deepseek-v4"]) + listedOK + quota(0, "") + #","tags":["免费"]"#)
        expect(marked.state.kind == .limited && marked.state.why.hasPrefix("付费余额为 0，免费额度待确认"), marked.state.why)
        let gift = try item("gift", "api.deepseek.com", alive + models(["deepseek-v4"]) + listedOK
            + quota(5, #"{"name":"充值余额","unit":"CNY","remaining":0},{"name":"有效赠金","unit":"CNY","remaining":5}"#))
        expect(gift.tier == .unknown && gift.state.kind == .good, "no payment record is not never paid, and not a free-tier vendor")
        let pack = try item("pack", "api.deepseek.com", alive + models(["deepseek-v4"]) + listedOK + quota(0, #"{"name":"资源包","unit":"次","remaining":10}"#))
        expect(pack.state.tag == "剩次数" && pack.state.why == "付费余额为 0，还有 10 次", pack.state.why)
        for host in ["open.bigmodel.cn", "api.siliconflow.cn", "openrouter.ai"] {
            let asked = try item("askk", host, alive + models(["glm-5"]) + listedOK)
            expect(asked.state.kind == .limited && asked.state.tag == "套餐未知", "\(host): \(asked.state.why)")
            let paid = try item("paid", host, alive + models(["glm-5"]) + listedOK + #","tags":["付费"]"#)
            expect(paid.state.kind == .good, "confirmed paid, judged as usual")
        }

        // F: out of reach the colour holds, the words keep real time.
        let held = try item("held", "api.openai.com", alive + models(["gpt-5"]) + listedOK)
        Standard.frozen = now
        Standard.clock = now.addingTimeInterval(10 * day)
        expect(held.state.kind == .good && held.verifiedText.contains("10 天前"), held.verifiedText)
        Standard.frozen = nil
        expect(held.state.kind == .unverified)
        Standard.clock = nil

        // G: a light running out moves no row and does not swap the tile's key.
        let soon = try item("soon", "s.example", #","alive":{"at":"\#(ago(7190))","ok":true}"# + models(["gpt-5"]) + answered([("gpt-5", 7190)]) + #","quota":{"state":"available","unit":"CNY","remaining":9,"checked_at":"\#(ago(7190))"}"#)
        let later = try item("late", "s.example", #","alive":{"at":"\#(ago(100))","ok":true}"# + models(["gpt-5"]) + answered([("gpt-5", 100)]))
        Standard.sortedAt = now; Standard.clock = now
        let order = Shelf.groups([soon, later], official: false)[0].rows.map(\.id)
        let chosen = Simple.shown([soon, later], want: .all, picked: "", held: "")!
        Standard.clock = now.addingTimeInterval(30)
        expect(soon.state.kind == .unverified && Shelf.groups([soon, later], official: false)[0].rows.map(\.id) == order, "rows stay put")
        expect(Simple.shown([soon, later], want: .all, picked: "", held: chosen.id)?.id == chosen.id, "the key on the tile stays")
        let refused = try item("soon", "s.example", #","alive":{"at":"\#(ago(5))","ok":false,"cause":"key_invalid"}"# + models(["gpt-5"]) + answered([("gpt-5", 100)]))
        expect(Simple.shown([refused, later], want: .all, picked: "", held: "soon") == nil, "show a switch action instead of silently replacing a dead one")
        Standard.sortedAt = nil; Standard.clock = nil

        // 8 and 10: a time still to come is a clock problem; each source is named.
        let ahead = try item("ahed", "r.example", #","alive":{"at":"\#(ago(-day))","ok":true}"#)
        expect(ahead.verifiedText == "设备时间不一致")
        let balanceOnly = try item("balo", "r.example", #","quota":{"state":"available","unit":"CNY","remaining":9,"checked_at":"\#(ago(120))"}"#)
        expect(balanceOnly.verifiedText.hasPrefix("上次查余额："), balanceOnly.verifiedText)
        let oldRecord = try item("oldc", "r.example", #","health":{"state":"ok","detail":"","checked_at":"\#(ago(120))"}"#)
        expect(oldRecord.verifiedText.hasPrefix("旧记录，检查方式不详"), oldRecord.verifiedText)
        expect(Ago.text(now.addingTimeInterval(day)) == "设备时间不一致")
        print("PASS v39: per-model week, listed failures only, money apart from plan, honest times, rows that stay put")
    }
}

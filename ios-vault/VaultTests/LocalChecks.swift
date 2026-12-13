import CryptoKit
import Foundation

// V35: the phone's own vault, with no backend. Every secret-shaped value is made at run time; no network.
@main struct LocalChecks {
    static func expect(_ ok: Bool, _ message: String = "", line: Int = #line) { precondition(ok, "line \(line) " + message) }
    /// Nothing secret-shaped is written in this file: it is made new on every run.
    static func made(_ prefix: String) -> String { prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "") }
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
        expect(blocked.state.kind == .stuck && blocked.state.why.contains("地区"))
        let blank = try await run("https://dashscope.aliyuncs.com/compatible-mode/v1", ["https://dashscope.aliyuncs.com/compatible-mode/v1/models": (200, "{}")])
        expect(blank.state.kind == .stuck && blank.state.tag == "没验过" && blank.quota.display == "本地模式查不了额度")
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

        let one = made("sk-"), two = made("sk-"), three = made("sk-")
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
                ? #"{"usable":{"ok":true,"at":"2026-12-13T12:00:00+00:00","models":[{"name":"m","ms":100}]}}"#
                : #"{"usable":{"ok":false,"cause":"key_invalid","at":"2026-12-13T12:00:00+00:00"}}"#).utf8)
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
                    #"{"usable":{"ok":true,"at":"2026-12-13T12:00:00+00:00","models":[{"name":"\#($0)","ms":100}]}}"#
                } ?? #"{"usable":{"ok":true,"listed":true,"at":"2026-12-13T12:00:00+00:00","models":[]}}"#).utf8)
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
        expect(Simple.untried(keys).map(\.id) == [spare.id])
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
}

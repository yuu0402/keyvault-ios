import Foundation

@main struct Checks {
    static func main() throws {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        let batch = try JSONDecoder().decode(Overview.self, from: data)
        precondition(batch.server.version == "7" && !batch.server.localOnly)
        let routes = batch.items.filter(\.directoryEntry)
        precondition(routes.count == 2 && routes.allSatisfy { !$0.isKey && $0.maskedKey.isEmpty })
        precondition(routes.filter(\.loginOnly).count == 1)
        precondition(batch.items.filter(\.isKey).count == 7)
        var f = KeyFilter()
        f.statuses = [.directory]
        precondition(f.apply(batch.items,prefs:batch.settings) == routes)
        f.providers = ["openai"]
        f.text = "cpa"
        let selected = f.apply(batch.items,prefs:batch.settings)
        precondition(selected.count == 1 && selected[0].baseURL == "https://relay.example/v1")
        let draft = KeyDraft(selected[0])
        precondition(draft.apiKey.isEmpty && draft.label == "Local")
        precondition(batch.server.directoryLinking)
        precondition(draft.body(comparedTo: nil)["directory_id"] == nil)
        precondition(draft.body(comparedTo: nil, linkDirectory: true)["directory_id"] as? String == selected[0].id)
        precondition(KeyDraft(routes.first(where: { $0.loginOnly })!).directoryID == nil)
        precondition(KeyDraft(batch.items.first(where: { $0.isKey })!).directoryID == nil)
        f.family = "gpt"
        precondition(f.apply(batch.items,prefs:batch.settings).isEmpty)
        f = KeyFilter()
        f.statuses = [.noBalance]
        precondition(!f.apply(batch.items,prefs:batch.settings).isEmpty)
        precondition(f.apply(batch.items,prefs:batch.settings).allSatisfy(\.isKey))
        let fault = VaultTransport.fault(status:429,data:Data(#"{"message":"这些项目今天已检查，明天再试。"}"#.utf8),retryAfter:nil)
        precondition(fault == .server(status:429,message:"今日已检查，沿用上次结果，明天再试。"))
        precondition(batch.server.build == 26)
        let quota = try JSONDecoder().decode(KeyItem.Quota.self, from: Data(#"{"vendor":"glm","state":"available","remaining":0,"unit":"CNY","details":[{"name":"资源包","unit":"token","remaining":32,"expires_at":"2030-01-02T00:00:00Z"}]}"#.utf8))
        precondition(quota.remaining == 0 && quota.used == nil && quota.vendor == "glm")
        precondition(quota.details.first?.remaining == 32 && Wire.date(quota.details.first?.expires_at) != nil)
        for provider in ["glm","qwen","deepseek","moonshot","minimax","ark","spark","qianfan","hunyuan"] {
            precondition(ProviderInfo.defaultURL(provider).hasPrefix("https://"))
        }
        let legacy = try JSONDecoder().decode(Overview.self, from: Data(#"{"server":{"version":"7"},"items":[]}"#.utf8))
        precondition(legacy.server.build == nil)
        var lock = UnlockState()
        precondition(!lock.open)
        let old = lock.epoch
        lock.accept(old)
        precondition(lock.open)
        lock.lock()
        lock.accept(old)
        precondition(!lock.open)
        lock.accept(lock.epoch)
        precondition(lock.open)
        var sample = batch.items.first(where: { $0.isKey && !$0.missingURL })!
        sample.quota = KeyItem.Quota()
        sample.quota.state = "available"
        sample.quota.remaining = 0.1
        sample.quota.unit = "USD"
        var b = sample
        b.quota.remaining = 0.2
        var c = sample
        c.quota.unit = "cny"
        c.quota.remaining = 0
        var wrong = sample
        wrong.quota.unit = "tokens"
        var infinite = sample
        infinite.quota.unlimited = true
        var stale = sample
        stale.quota.state = "unsupported"
        var noURL = sample
        noURL.baseURL = ""
        var malformed = sample
        malformed.quota.remaining = .nan
        var directory = routes[0]
        directory.quota = sample.quota
        let summary = BalanceSummary([sample, b, c, wrong, infinite, stale, noURL, malformed, directory])
        precondition(summary.keys.count == 8)
        precondition(summary.included == 3)
        precondition(summary.totals == ["CNY": 0, "USD": Decimal(string: "0.3")!])
        precondition(summary.amounts.count == 2)
        precondition(summary.providers == [sample.provider])
        precondition(BalanceSummary([wrong, infinite, stale, noURL, directory]).amounts.isEmpty)

        var usd = sample
        usd.probe.verdict = "match"
        usd.id = "usd"; usd.isRelay = true; usd.baseURL = "https://A.example:443/api"
        usd.quota.remaining = 51.23; usd.quota.total = 60
        var cny = usd
        cny.id = "cny"; cny.baseURL = "https://a.example/v1"
        cny.quota.unit = "cny"; cny.quota.remaining = 0.99; cny.quota.total = nil
        var empty = usd
        empty.id = "empty"; empty.baseURL = "https://a.example:8443"; empty.quota.remaining = 0
        var suspect = usd
        suspect.id = "suspect"; suspect.probe.verdict = "swapped"
        suspect.baseURL = "https://b.example"
        var direct = usd
        direct.id = "official"; direct.isRelay = false
        direct.quota.remaining = 7
        let ordered = QuotaOrder.sorted([usd, direct, suspect, empty, cny, directory], prefs: VaultPrefs())
        precondition(ordered.map(\.id) == ["empty","official","cny","suspect","usd"])
        let groups = RelayBalance.groups(ordered)
        precondition(groups.map(\.id) == ["a.example:8443","a.example","b.example"])
        precondition(groups[0].summary.totals == ["USD":0])
        precondition(groups[0].summary.amount("CNY") == nil)
        precondition(groups[1].summary.keys.map(\.id) == ["cny","usd"])
        precondition(groups[1].summary.totals == ["CNY":Decimal(string: "0.99")!, "USD":Decimal(string:"51.23")!])
        precondition(!noURL.isLowQuota(VaultPrefs()) && !directory.isLowQuota(VaultPrefs()))
        precondition(ordered[3].isSuspicious)
        precondition(RelayBalance.groups([noURL, directory, direct]).isEmpty)
        let time = Date()
        usd.quota.history = (0...7).map { i in
            .init(at: Calendar.current.date(byAdding: .day, value: -i, to: time)!, remaining: Double(i), used: nil)
        }.reversed().map { $0 }
        precondition(BalanceSummary([usd]).series("USD").count == 7)
        precondition(BalanceSummary([usd, direct]).series("USD").isEmpty)
        precondition(batch.settings.refreshMinutes == 60)
        var edit = KeyDraft(usd)
        precondition(edit.body(comparedTo: usd).isEmpty)
        edit.balanceToken = UUID().uuidString
        precondition(edit.body(comparedTo: usd)["balance_token"] as? String == edit.balanceToken)
        edit.removeToken = true
        precondition(edit.body(comparedTo: usd)["balance_token"] is NSNull)
        var line = KeyItem(id: "mine")
        line.baseURL = "https://example.invalid"
        line.models = ["img-image", "gpt-large", "gpt-mini", "audio-model", "embedding"]
        precondition(Bench.plan([line], only: nil, limit: 5).isEmpty)
        line.testable = true
        precondition(Bench.plan([line], only: nil, limit: 1).map(\.name) == ["gpt-mini"])
        precondition(Bench.plan([line], only: "mine", limit: 3).map(\.name) == ["gpt-large","gpt-mini"])
        let many = (0..<20).map { index -> KeyItem in var copy = line; copy.id = String(index); return copy }
        let queue = Bench.plan(many, only: nil, limit: 40)
        precondition(queue.count == 12 && Bench.wave(queue, lanes: 100).count == 3)
        precondition(Bench.wave(queue, lanes: 1).count == 1)
        precondition(Bench.wave(Bench.plan([line],only: "mine",limit: 10),lanes: 3).count == 1)
        let anchor = Date()
        func point(_ offset: Int, _ ok: Bool, _ ms: Int, _ v: String, kind: String = "short") -> RunPoint {
            RunPoint(at: Wire.string(anchor.addingTimeInterval(Double(offset)))!, model: "gpt-mini",
                     kind: kind, ok: ok, verdict: v, reason: "fixture", latency_ms: ms)
        }
        line.runs = [point(-6,true,100,"match"), point(-5,true,500,"match")]
        func grade() -> BenchLine { BenchLine(item:line,name:"gpt-mini",now:anchor) }
        precondition(grade().eligible && grade().median == 300 && grade().score == 89)
        precondition(!BenchLine(item:line,name:"gpt-large").eligible)
        line.runs += [point(-4,true,100,"swapped",kind:"probe"), point(-3,true,300,"match")]
        precondition(!grade().eligible && grade().verdict == "swapped")
        line.runs.append(point(-2,true,100,"match",kind:"probe"))
        precondition(grade().eligible && grade().score == 97)
        line.runs.append(point(-1,false,14000,"insufficient"))
        precondition(!grade().eligible && grade().percent == 75 && grade().median == 300)
        line.runs = [point(-700000,true,100,"match")]
        precondition(!grade().eligible && grade().samples.isEmpty)
        let result = try JSONDecoder().decode(TestResult.self,from:Data(#"{"ok":true,"first_ms":30,"input_tokens":12,"output_tokens":3}"#.utf8))
        precondition(result.firstMs == 30 && Bench.cost(result,input:1,output:4) == 0.000024)
        precondition(Bench.cost(TestResult(),input:1,output:4) == nil)
        var relay = line
        relay.isRelay = true
        relay.runs = [point(-1,true,80,"match")]
        precondition(!BenchLine(item: relay, name: "gpt-mini").eligible)
        let payload = #"{"model":"gpt-mini","verdict":"downgraded","candidate":"gpt-nano","summary":"低档","checked_at":"2026-01-01T00:00:00Z","evidence":["能力题"],"latency_ms":985,"first_ms":82}"#
        var proof = try JSONDecoder().decode(Fingerprint.self, from: Data(payload.utf8))
        proof.checked_at = Wire.string(anchor)!
        relay.fingerprints = [proof]
        precondition(relay.isSuspicious && relay.risks.first?.candidate == "gpt-nano")
        precondition(BenchLine.ranked([relay]).first?.verdict == "downgraded")
        precondition(!BenchLine.ranked([relay])[0].eligible)
        relay.fingerprints[0].verdict = "unavailable"
        precondition(!BenchLine.ranked([relay])[0].eligible)
        relay.runs = []
        relay.fingerprints[0].verdict = "match"
        precondition(BenchLine.ranked([relay])[0].eligible && BenchLine.ranked([relay])[0].median == 985)
        relay.models = ["gpt-5-pro","gpt-5.10","openai/gpt-5.10-pro","gpt-5.9","gpt-6-mini",
                        "claude-opus-4-6","anthropic/claude-opus-4-8","claude-sonnet-5","gemini-3.1-pro-preview",
                        "gemini-3-flash","gemini-3-pro-image","deepseek-chat","deepseek-v4-pro","glm-5-air",
                        "glm-5.1","glm-5.2-flash","qwen-max","qwen3-max","tts","unknown"]
        let flagships = ["openai/gpt-5.10-pro","anthropic/claude-opus-4-8","gemini-3.1-pro-preview",
                         "deepseek-v4-pro","glm-5.1","qwen3-max"]
        precondition(Bench.flagships(relay) == flagships)
        relay.models.reverse()
        precondition(Bench.flagships(relay) == flagships)
        relay.isRelay = false
        precondition(Bench.flagships(relay).isEmpty)
        relay.isRelay = true
        relay.models = ["gpt-5-mini","deepseek-chat","glm-5-air","chat","gemini-3-flash","claude-haiku-4"]
        precondition(Bench.flagships(relay).isEmpty)
        print("PASS: flagship catalog, numeric sorting, provider aliases, official and cheap exclusions")
        var updated = KeyDraft(relay)
        updated.keyType = "official"
        precondition(updated.body(comparedTo: relay)["key_type"] as? String == "official")
        print("PASS: v17 identity, manual classification, downgrade and outage block recommendation, standalone fingerprint speed.")
        print("PASS: personal scope, model filter, caps, serial per key, rating, stale, adverse signals, tokens, cost.")
        print("PASS: Swift contract, lock, currency separation, unknown vs zero, low balance priority, relay grouping, suspect flags.")
    }
}

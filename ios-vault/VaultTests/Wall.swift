import Foundation
import CoreGraphics
import ImageIO

// V32: the review's counter-examples against the home wall, states and money. Synthetic data only.
@main struct WallChecks {
    static func key(_ id: String, _ host: String, _ json: String = "") throws -> KeyItem {
        // Green needs a recent verification; these fixtures are all "just seen".
        let seen = json.contains("\"alive\"") ? "" : #","alive":{"at":"\#(seen)","ok":true}"#
        let text = #"{"id":"\#(id)","kind":"api_key","label":"\#(host)","base_url":"https://\#(host)/v1","masked_key":"sk-a…\#(id)"\#(json)\#(seen)}"#
        return try JSONDecoder().decode(KeyItem.self, from: freshened(text))
    }
    static let seen = ISO8601DateFormatter().string(from: Date())
    static func money(_ left: Double, _ unit: String = "CNY", kind: String = "balance", extra: String = "") -> String {
        #","quota":{"state":"available","unit":"\#(unit)","remaining":\#(left),"kind":"\#(kind)"\#(extra)}"#
    }
    /// An OpenRouter reading in the current shape: it carries the account line.
    static func router(_ left: Double, _ wallet: Double, account: String? = "x", by: String = "account",
                       at: String = "2026-12-13T08:00:00+00:00") -> String {
        money(left, "USD", kind: "spendable", extra: #","limited_by":"\#(by)","checked_at":"\#(at)","details":[{"name":"账户里剩的充值","unit":"USD","remaining":\#(wallet),"total":25}]"#
              + (account.map { #","account":"\#($0)""# } ?? ""))
    }
    static let ok = #","usable":{"ok":true,"models":[{"name":"glm-5","first_ms":400,"at":"\#(seen)"}]}"#
    static let listed = #","usable":{"ok":true,"models":[]}"#
    static func failed(_ cause: String) -> String { #","usable":{"ok":false,"cause":"\#(cause)","models":[]}"# }
    static let steady = #","stability":{"grade":"stable","rank":0,"ok":5,"sent":5,"models":[{"name":"glm-5","ok":5,"sent":5,"grade":"stable","at":"\#(seen)"}]}"#
    static func state(_ host: String, _ json: String) -> KeyState { try! key("z", host, json).state }

    static func png(_ side: Int) -> Data {
        let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let out = NSMutableData()
        let target = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(target, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(target))
        return out as Data
    }

    static func main() throws {
        // 6: equal balances prove nothing; a stable identity or the owner's mark does.
        let a = try key("a", "api.deepseek.com", money(8.16) + ok)
        let b = try key("b", "api.deepseek.com", money(8.16) + ok)
        precondition(BalanceSummary([a, b]).totals["CNY"] == Decimal(string: "16.32")!)
        precondition(Money.maybeShared(a, among: [a, b]) && !Money.maybeShared(a, among: [a]))
        let marked = try ["c", "d"].map { try key($0, "api.deepseek.com", money(8.16) + ok + #","tags":["同账号:甲"]"#) }
        precondition(BalanceSummary(marked).totals["CNY"] == Decimal(string: "8.16")! && !Money.maybeShared(marked[0], among: marked))
        print("PASS identity decides what counts once")

        // One account, newest reading wins; caps never add up past it; unnamed accounts are not merged.
        let old = try key("o", "openrouter.ai", router(9, 9, at: "2026-12-12T08:00:00+00:00") + ok)
        let new = try key("n", "openrouter.ai", router(2, 2) + ok)
        precondition(BalanceSummary([old, new]).totals["USD"] == 2 && BalanceSummary([new, old]).totals["USD"] == 2)
        let c1 = try key("e", "openrouter.ai", router(4, 6, by: "key") + ok), c2 = try key("f", "openrouter.ai", router(4, 6, by: "key") + ok)
        precondition(BalanceSummary([c1, c2]).totals["USD"] == 6)
        let u1 = try key("g", "openrouter.ai", router(2, 2, account: nil) + ok), u2 = try key("h", "openrouter.ai", router(2, 2, account: nil) + ok)
        precondition(BalanceSummary([u1, u2]).totals["USD"] == 4 && Money.maybeShared(u1, among: [u1, u2]))
        print("PASS account snapshots, caps and unnamed accounts")

        // 4: an old record shows the key's cap, which is not money.
        let stale = try key("s", "openrouter.ai", money(83.74, "USD") + ok)
        precondition(stale.money == nil && stale.quota.display == "待刷新" && BalanceSummary([stale]).totals.isEmpty)
        precondition(Wall.money([stale], official: true).totals.isEmpty)
        print("PASS old records say to refresh and count nothing")

        // 5: green only for what a real request showed.
        // Official keys have two states: a real model list came back, or unusable. Never grey.
        let verified = #","usable":{"ok":true,"listed":true,"models":[]},"models":["deepseek-v4"]"#
        precondition(state("api.deepseek.com", money(8) + verified).kind == .good && state("api.deepseek.com", money(8) + verified).why == "能读取模型列表")
        precondition(state("api.deepseek.com", verified).kind == .good && state("api.perplexity.ai", failed("region")).kind == .limited)
        // A vendor with no model to name is not green, and not condemned either.
        precondition(state("api.deepseek.com", money(8) + listed).kind == .limited && state("api.deepseek.com", money(8) + listed).tag == "没查到对话模型")
        precondition(state("api.deepseek.com", "").kind == .limited)
        precondition(state("relay.example", money(8) + verified).kind == .unverified, "a relay needs a real request")
        precondition(state("relay.example", "").kind == .unverified && state("relay.example", "").tag == "没测过")
        precondition(state("api.deepseek.com", #","usable":{"ok":true,"models":[],"history":[{"name":"deepseek-v4","at":"2026-12-01T00:00:00+00:00"}]}"#).kind == .good)
        precondition(state("relay.example", #","usable":{"ok":true,"models":[],"history":[{"name":"deepseek-v4"}]}"#).kind == .unverified)
        precondition(state("relay.example", money(5, extra: #","platform_available":false"#) + ok + steady).kind == .limited)
        precondition(state("relay.example", ok + steady + #","expires_at":"2020-01-01T00:00:00Z""#).word == "过期了")
        precondition(state("relay.example", ok + #","stability":{"grade":"blocked","models":[]}"#).kind == .stuck)
        // The newest refusal wins over an old success, unless a later balance read proves the key again.
        for cause in ["rate_limited", "key_invalid"] {
            precondition(state("api.deepseek.com", failed(cause)).broken, cause)
        }
        let refusedThenRead = money(8, extra: #","checked_at":"2026-12-13T09:00:00+00:00""#)
            + #","usable":{"ok":false,"cause":"key_invalid","at":"2026-12-13T08:00:00+00:00","history":[{"name":"m","at":"2026-12-01T00:00:00+00:00"}]}"#
        precondition(state("api.deepseek.com", refusedThenRead).kind != .dead)
        let readThenRefused = money(8, extra: #","checked_at":"2026-12-13T07:00:00+00:00""#)
            + #","usable":{"ok":false,"cause":"key_invalid","at":"2026-12-13T08:00:00+00:00","models":[]}"#
        precondition(state("api.deepseek.com", readThenRefused).kind == .dead)
        // 8: a size refusal is not a verdict.
        precondition(!state("relay.example", failed("too_large")).broken)
        print("PASS three states: proven, unproven, unusable")

        precondition(state("relay.example", money(50) + failed("region")).tag == "受限")
        precondition(state("relay.example", money(-0.02, "USD") + failed("arrears")).kind == .empty)
        precondition(state("relay.example", failed("revoked")).tag == "失效")
        precondition(state("openrouter.ai", router(0.03, 0.03) + ok).tag == "快没钱")
        precondition(state("openrouter.ai", router(0, 6, by: "key") + ok).tag == "上限用完")
        precondition(state("openrouter.ai", router(-2, -2) + ok).tag == "欠费")
        let pack = state("open.bigmodel.cn", money(0, extra: #","details":[{"name":"资源包","unit":"次","remaining":100}]"#) + ok)
        precondition(pack.kind == .limited && pack.tag == "套餐未知", "a known free-tier vendor with no sign either way asks the owner")
        precondition(state("open.bigmodel.cn", money(0, extra: #","details":[{"name":"资源包","unit":"次","remaining":100}]"#) + ok + #","tags":["免费"]"#).tag == "免费账号", "the owner's mark does")
        print("PASS money reasons, key cap apart from account debt")

        // 11: any positive figure is money; a known zero is not the same as unknown.
        let dust = try key("t", "api.deepseek.com", money(0.003) + ok)
        precondition(dust.hasMoney && dust.state.kind == .good)
        let nothing = try key("u", "api.deepseek.com", money(0) + ok)
        precondition(Wall.money([nothing], official: true).totals == ["CNY": 0])
        let silent = try key("v", "api.deepseek.com", ok)
        precondition(Wall.money([silent], official: true).totals.isEmpty)
        print("PASS tiny balances and known zero")

        // The wall: stuck money is shown but not added; counts in three parts.
        let fine = try key("fine", "relay.example", money(20) + ok + steady)
        let held = try key("held", "held.example", money(50) + failed("rate_limited"))
        let grey = try key("grey", "grey.example", money(3))
        let dead = try key("dead", "dead.example", failed("key_invalid"))
        let debt = try key("debt", "debt.example", money(-1) + failed("arrears"))
        let everyone = [fine, held, grey, dead, debt]
        precondition(Wall.money(everyone, official: false).totals == ["CNY": 23])
        precondition({ let c = Wall.counts(everyone); return (c.usable, c.limited, c.untested, c.broken) == (1, 1, 1, 2) }())
        let group = Wall.group(everyone, official: false)
        precondition(group.shown.map(\.id) == ["relay.example", "grey.example", "held.example"])
        precondition(Set(group.rest.map(\.id)) == ["dead.example", "debt.example"])
        precondition(Wall.problems(everyone).count == 2, "failed and out of money only, as the ring and pills count them")
        precondition(Simple.recommend(everyone, want: .all, limit: 12).map(\.id) == ["fine"], "grey is never offered")
        let verifiedOnly = try key("vo", "api.deepseek.com", money(5) + #","usable":{"ok":true,"listed":true,"models":[]}"#)
        precondition(!verifiedOnly.state.usable && Simple.recommend([verifiedOnly], want: .all).isEmpty,
                     "listed without a model is not a recommendation")
        let withModels = try key("vm", "api.deepseek.com", money(5) + #","models":["deepseek-chat"],"usable":{"ok":true,"listed":true,"models":[]}"#)
        precondition(withModels.state.usable && Simple.recommend([withModels], want: .all).map(\.id) == ["vm"],
                     "a verified vendor with a usable list is recommended")
        precondition(Simple.recommend([verifiedOnly], want: .claude).isEmpty)
        print("PASS wall totals, counts and recommendations")

        // Paid and free.
        func tier(_ host: String, _ json: String) -> Tier { try! key("z", host, json).tier }
        precondition(tier("api.deepseek.com", money(8, extra: #","details":[{"name":"充值余额","unit":"CNY","remaining":8}]"#) + ok) == .paid)
        precondition(tier("openrouter.ai", router(0.03, 0.03)) == .paid)
        precondition(tier("discovery-api.intern-ai.org.cn", ok + #","tags":["付费"]"#) == .paid)
        precondition(tier("relay.example", money(20) + ok + #","tags":["免费"]"#) == .free)
        print("PASS paid and free")

        // 2: the phone stops at six models and thirty requests a day, per key.
        let names = (0..<16).map { "m\($0)" }
        precondition(Bench.fingerprintJobs(names, used: nil) == Array(names.prefix(6)))
        precondition(Bench.fingerprintJobs(names, used: .init(models: Array(names.prefix(6)), requests: 12)) == Array(names.prefix(6)))
        precondition(Bench.fingerprintJobs(["x"], used: .init(models: Array(names.prefix(6)), requests: 12)).isEmpty)
        precondition(Bench.fingerprintJobs(names, used: .init(models: ["m0"], requests: 28)) == ["m0"])
        precondition(Bench.fingerprintJobs(names, used: .init(models: ["m0"], requests: 30)).isEmpty)
        precondition(Bench.probeModels == 6 && Clip.policy(.key, keysStayHere: false).lifetime == 600)
        print("PASS fingerprint and retest caps, clipboard lifetime")

        // 10: a site icon is checked and re-encoded.
        let small = IconData.clean(png(64))!
        precondition(small.starts(with: [0x89, 0x50, 0x4e, 0x47]))
        let big = CGImageSourceCreateWithData(IconData.clean(png(512))! as CFData, nil)!
        precondition((CGImageSourceCopyPropertiesAtIndex(big, 0, nil) as! [CFString: Any])[kCGImagePropertyPixelWidth] as! Int == 128)
        precondition(IconData.clean(png(8)) == nil && IconData.clean(png(2000)) == nil)
        precondition(IconData.clean(Data("<html>not a picture</html>".utf8)) == nil)
        precondition(IconData.clean(png(64) + Data(count: IconData.maxBytes)) == nil)
        print("PASS icon limits")

        // V33: the library puts every key in exactly one bucket and keeps the two sides apart.
        let broke = try key("broke", "relay.example", money(0) + ok + #","tags":["付费"]"#)
        let copyOf = try key("twin", "relay.example", ok + #","duplicate_of":"fine""#)
        let shelf = [fine, held, grey, dead, debt, broke, copyOf, try key("ds", "api.deepseek.com", money(3) + ok + #","models":["deepseek-v4"],"tags":["备用"]"#)]
        let all = Shelf.keys(shelf)
        precondition(all.count == 7 && Shelf.counts(all).values.reduce(0, +) == all.count)
        precondition(Shelf.counts(all) == [.good: 2, .limited: 1, .untested: 1, .dead: 1, .arrears: 2])
        let relays = Shelf.groups(shelf, official: false)
        precondition(relays.first?.id == "relay.example" && relays[0].usable == 1 && relays[0].all.count == 2)
        precondition(Shelf.groups(shelf, official: true).map(\.id) == ["api.deepseek.com"])
        precondition(Shelf.groups(shelf, official: false, only: .arrears).map(\.id) == ["debt.example", "relay.example"].sorted(by: { _, _ in false }) ||
                     Set(Shelf.groups(shelf, official: false, only: .arrears).map(\.id)) == ["debt.example", "relay.example"])
        precondition(Shelf.groups(shelf, official: false, only: .arrears).first { $0.id == "relay.example" }!.rows.map(\.id) == ["broke"])
        for word in ["deepseek", "DeepSeek-V4", "备用"] {
            precondition(Shelf.groups(shelf, official: true, search: word).count == 1, word)
        }
        precondition(Shelf.groups(shelf, official: true, search: "nothing").isEmpty)
        var homeless = fine
        homeless.id = "nourl"; homeless.baseURL = ""
        precondition(Shelf.bucket(homeless.state) == .limited, "no address is not 'untested'")
        print("PASS library buckets, groups, filter and search")

        let or = try key("or", "openrouter.ai", router(2, 2) + #","usable":{"ok":true,"models":[{"name":"deepseek/deepseek-v4"}],"failed":[{"name":"anthropic/claude-haiku","cause":"region","title":"当前地区不可用"},{"name":"openai/gpt-5","cause":"region","title":"当前地区不可用"}]}"#)
        precondition(or.regionNote == "Claude、GPT 在这个地区用不了；DeepSeek 这些能用。", or.regionNote ?? "nil")
        print("PASS region sentence")
    }
}

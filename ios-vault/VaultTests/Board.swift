import Foundation

@main struct Board {
    static func key(_ id: String, _ host: String, _ json: String) throws -> KeyItem {
        let text = #"{"id":"\#(id)","kind":"api_key","label":"\#(host)","base_url":"https://\#(host)/v1","masked_key":"sk-a…\#(id)"\#(json)}"#
        return try JSONDecoder().decode(KeyItem.self, from: Data(text.utf8))
    }
    static func main() throws {
        let slow = try key("slow", "a.example", #","usable":{"ok":true,"title":"能用","models":[{"name":"claude-haiku","first_ms":900},{"name":"glm-5","first_ms":1500}]},"quota":{"state":"available","unit":"CNY","remaining":1649.04}"#)
        let fast = try key("fast", "b.example", #","usable":{"ok":true,"models":[{"name":"deepseek-v4","first_ms":150},{"name":"MiniMax-M3","first_ms":700}]},"quota":{"state":"available","unlimited":true,"unit":"CNY"}"#)
        let twin = try key("twin", "a.example", #","usable":{"ok":true,"models":[{"name":"Sage-S2","ms":400}]}"#)
        let dead = try key("dead", "c.example", #","usable":{"ok":false,"title":"Key 已失效","detail":"站点不认这把 Key。","action":"换 Key","cause":"key_invalid"}"#)
        let fresh = try key("new", "d.example", "")
        let all = [slow, fast, dead, fresh, twin]

        let working = HomeBoard.working(all)
        precondition(working.map(\.item.id) == ["fast", "twin", "slow"])
        precondition(working[2].model?.name == "claude-haiku")
        precondition(HomeBoard.working(all, family: "glm").map { $0.model!.name } == ["glm-5"])
        precondition(HomeBoard.working(all, family: "claude").map(\.item.id) == ["slow"])
        precondition(HomeBoard.working(all, family: "other").map(\.item.id) == ["twin"])
        precondition(HomeBoard.working(all, family: "gpt").isEmpty)
        print("PASS tiers: fastest first, per-model filter picks that model")

        let odd = try key("odd", "e.example", #","usable":{"ok":true,"models":[{"name":"house-special","ms":10},{"name":"qwen-x","ms":500}]}"#)
        precondition(HomeBoard.working([odd])[0].model?.name == "qwen-x" && odd.bestModel == "qwen-x")
        let broke = try key("broke", "f.example", #","usable":{"ok":true,"models":[{"name":"glm-x","ms":5}]},"is_relay":true,"fingerprints":[{"model":"glm-x","verdict":"unavailable","engine":"veridrop"}]"#)
        precondition(!broke.isDoubtful)
        precondition(HomeBoard.broken(all).map(\.item.id) == ["dead"])
        precondition(HomeBoard.untested(all).map(\.id) == ["new"])
        precondition(HomeBoard.broken(all)[0].item.usable?.action == "换 Key")
        print("PASS unusable and untested are separate from working")

        let sites = HomeBoard.sites(working)
        precondition(sites.map(\.id) == ["b.example", "a.example"])
        precondition(sites[1].lines.map(\.item.id) == ["twin", "slow"])
        print("PASS same site grouped, ordered by its fastest key")

        let chips = HomeBoard.families(all)
        precondition(chips.map(\.id) == ["claude", "glm", "deepseek", "minimax", "other"])
        precondition(chips.allSatisfy { $0.keys == 1 })
        precondition(HomeBoard.seconds(150) == "0.15 秒" && HomeBoard.seconds(1500) == "1.5 秒" && HomeBoard.seconds(nil) == "")
        precondition(HomeBoard.balance(slow) == "¥1,649.04" && HomeBoard.balance(fast) == nil && HomeBoard.balance(dead) == nil)
        precondition(fast.bestModel == "deepseek-v4" && fresh.bestModel == nil)
        print("PASS chips, speed text, balance only when known, best model")
        precondition(Brand.of(host: "api.deepseek.com") == "deepseek" && Brand.of(host: "dashscope.aliyuncs.com") == "bailian")
        precondition(Brand.of(host: "discovery-api.intern-ai.org.cn") == "internlm" && Brand.of(host: "node68.example") == nil)
        precondition(Brand.of(model: "anthropic/claude-haiku") == "claude" && Brand.of(model: "openai/gpt-4o") == "openai")
        precondition(Brand.of(model: "glm-5") == "zhipu" && Brand.of(model: "MiniMax-M3") == "minimax" && Brand.of(model: "Agents-A1") == nil)
        precondition(Brand.pick(slow, model: "glm-5") == "zhipu" && Brand.pick(slow) == "claude")
        precondition(Brand.pick(dead) == nil && Brand.letter(host: "kite.example") == "K" && Brand.letter(host: "sample.example") == "S")
        print("PASS vendor icon choice and lettered fallback")

        // 1: one set of limits for what is shown and what is sent.
        precondition(Bench.cap(for: Bench.question) == 512 && Bench.cap(for: "hi") == 1024 && Bench.probeModels == 6)
        // 7: the measured model beats a cheaper-sounding or first-listed one, everywhere a default is picked.
        let proven = try key("p", "p.example", #","testable":true,"models":["gpt-nano","glm-5"],"usable":{"ok":true,"models":[{"name":"glm-5","ms":900},{"name":"sonar","ms":950}]}"#)
        precondition(proven.bestModel == "glm-5" && Bench.plan([proven], only: nil, limit: 12).map(\.name) == ["glm-5"])
        precondition(Bench.plan([proven], only: "p", limit: 12).map(\.name) == ["glm-5","gpt-nano"])
        precondition(Bench.offers(proven, "sonar") && !Bench.offers(proven, "unknown"))
        // 8: the last key of a filtered family failing returns the screen to "all".
        precondition(HomeBoard.activeFamily("glm", all) == "glm" && HomeBoard.activeFamily("gpt", all) == nil)
        let gone = try key("slow", "a.example", #","usable":{"ok":false,"models":[]}"#)
        precondition(HomeBoard.activeFamily("glm", [gone, fresh]) == nil)
        // 4 and minor: history is not a working model; Sonar is its own family.
        let past = try key("h", "h.example", #","usable":{"ok":false,"title":"限流中","cause":"rate_limited","models":[],"history":[{"name":"glm-5","ms":9}],"sent":2}"#)
        precondition(past.bestModel == nil && HomeBoard.working([past]).isEmpty && past.usable?.history.first?.name == "glm-5")
        precondition(ModelFamily.of("perplexity/sonar")?.id == "sonar" && ModelFamily.of("sonar-pro")?.title == "Sonar")
        print("PASS limits, measured default, filter reset, history, Sonar")

        // Official by domain list; everything else is a private relay.
        for host in ["api.openai.com","api.anthropic.com","api.deepseek.com","dashscope.aliyuncs.com","open.bigmodel.cn",
                     "ark.cn-beijing.volces.com","api.perplexity.ai","api.groq.com","discovery-api.intern-ai.org.cn",
                     "openrouter.ai","ws-1.cn-beijing.maas.aliyuncs.com"] {
            precondition(Station.isOfficial(host: host), host)
        }
        for host in ["api.relay.example","edge.example","free.example","node59.example","node74.example","node73.example",
                     "route.example","node135.example","sample.example","demo.example","cloud.example",
                     "node52.example","node22.example","node57.example","node91.example","node105.example"] {
            precondition(!Station.isOfficial(host: host), host)
        }
        print("PASS official and private relay classification")
        let names = ["api.deepseek.com":"DeepSeek 官方","api.openai.com":"OpenAI 官方","open.bigmodel.cn":"智谱 官方",
                     "dashscope.aliyuncs.com":"阿里百炼","ark.cn-beijing.volces.com":"字节方舟","discovery-api.intern-ai.org.cn":"书生",
                     "api.perplexity.ai":"Perplexity","api.relay.example":"relay","edge.example":"edge","free.example":"free",
                     "route.example":"route","sample.example":"sample","demo.example":"demo",
                     "cloud.example":"cloud","relay.example":"relay","192.0.2.1":"192.0.2.1","localhost":"localhost"]
        for (host, name) in names { precondition(Station.name(host: host) == name, host + " -> " + Station.name(host: host)) }
        let named = try key("n", "api.relay.example", "")
        precondition(named.displayName == "relay" && !named.isOfficialSite)
        var noAddress = KeyItem(id: "z"); noAddress.label = "缺地址的钥匙"
        precondition(noAddress.displayName == "缺地址的钥匙")
        var search = KeyFilter(); search.text = "阿里百炼"
        let qwen = try key("q", "dashscope.aliyuncs.com", "")
        precondition(search.apply([qwen], prefs: VaultPrefs()).count == 1)
        print("PASS clean names by domain, fallback to the domain word, searchable")

        // Copying hands over the full text, never the masked form.
        let secret = UUID().uuidString + UUID().uuidString
        let shown = try JSONDecoder().decode(RevealedKey.self, from: Data(#"{"api_key":"\#(secret)","base_url":"https://api.relay.example/v1"}"#.utf8))
        precondition(Clip.key(shown) == secret)
        precondition(Clip.config(shown) == "https://api.relay.example/v1\n" + secret)
        let blank = try JSONDecoder().decode(RevealedKey.self, from: Data(#"{"api_key":"\#(secret)","base_url":""}"#.utf8))
        precondition(Clip.key(blank) == secret && Clip.config(blank) == nil)
        print("PASS full key in key copies; configuration is address then key")

        // v25: official lines are money lines; only relays are judged by speed.
        let deep = try key("ds", "api.deepseek.com", #","testable":true,"models":["deepseek-v4"],"usable":{"ok":true,"models":[{"name":"deepseek-v4","ms":200}]},"quota":{"state":"available","unit":"CNY","remaining":8.3}"#)
        let router = try key("or", "openrouter.ai", #","quota":{"state":"available","unit":"USD","remaining":86.8,"used":13.2,"total":100,"kind":"spendable","details":[{"name":"账户里剩的充值","unit":"USD","remaining":90,"total":100}]}"#)
        let openai = try key("oa", "api.openai.com", #","models":["gpt-5"],"quota":{"state":"unsupported","display":"官方不提供余额"}"#)
        let badkey = try key("bad", "dashscope.aliyuncs.com", #","models":["qwen-x"],"usable":{"ok":false,"cause":"key_invalid","title":"Key 已失效","models":[]},"quota":{"state":"unsupported","display":"需阿里云账号"}"#)
        let owing = try key("owe", "api.anthropic.com", #","models":["claude-x"],"usable":{"ok":false,"cause":"arrears","title":"账户欠费","models":[]},"quota":{"state":"unsupported","display":"官方不提供余额"}"#)
        let relay = try key("rl", "api.relay.example", #","usable":{"ok":true,"models":[{"name":"glm-5","ms":500}]},"quota":{"state":"available","unit":"CNY","remaining":100}"#)
        let lost = try key("lo", "node73.example", #","usable":{"ok":false,"cause":"key_invalid","title":"Key 已失效","models":[]}"#)
        let mixed = [deep, router, openai, badkey, owing, relay, lost]

        precondition(HomeBoard.working(mixed).map(\.item.id) == ["rl"])
        precondition(HomeBoard.broken(mixed).map(\.item.id) == ["lo"])
        precondition(HomeBoard.untested(mixed).isEmpty)
        precondition(deep.isDirect && router.isDirect && !relay.isDirect && !lost.isDirect)
        print("PASS speed tiers and unusable list are for relays only")

        let official = HomeBoard.direct(mixed)
        precondition(official.map(\.item.id) == ["or", "ds", "oa", "owe", "bad"])
        precondition(official.allSatisfy { $0.model == nil })
        precondition(official.map(\.item.directState) == [.fine, .fine, .fine, .topUp, .dead])
        precondition(openai.directNote == "官方不提供余额 · 需上官网查")
        precondition(badkey.directNote == "Key 失效，建议换" && owing.directNote == "账户欠费，需充值后再看")
        // A balance that reads proves the key, whatever an old test said.
        let healed = try key("he", "api.deepseek.com", #","usable":{"ok":false,"cause":"key_invalid","models":[]},"quota":{"state":"available","unit":"CNY","remaining":1}"#)
        precondition(healed.directState == .fine)
        print("PASS official lines: trusted unless refused or empty, honest when there is no balance")

        let cny = HomeBoard.money(mixed, unit: "CNY"), usd = HomeBoard.money(mixed, unit: "USD")
        precondition(cny == HomeBoard.Money(remaining: "¥8.30", used: nil, total: nil), "relay money is not official money")
        precondition(usd == HomeBoard.Money(remaining: "$86.80", used: "$13.20", total: "$100.00"))
        let uncapped = try key("un", "openrouter.ai", #","quota":{"state":"available","unit":"USD","unlimited":true,"used":10,"kind":"spendable","details":[{"name":"账户里剩的充值","unit":"USD","remaining":90,"total":100}]}"#)
        precondition(HomeBoard.money(mixed + [uncapped], unit: "USD") == usd, "an uncapped account does not enter used / total")
        precondition(HomeBoard.money([uncapped], unit: "USD") == HomeBoard.Money(remaining: nil, used: "$10.00", total: nil))
        print("PASS official totals: remaining, used and total where the vendor gives them")

        precondition(HomeBoard.direct(mixed, family: "gpt").map(\.item.id) == ["oa"])
        precondition(HomeBoard.direct(mixed, family: "qwen").isEmpty, "a refused key offers nothing")
        precondition(HomeBoard.working(mixed, family: "glm").map(\.item.id) == ["rl"])
        precondition(Set(HomeBoard.families(mixed).map(\.id)) == ["claude", "gpt", "glm", "deepseek"])
        print("PASS model filter: official by what it offers, relay by what answered")

        // v26: lines that hold up come first; a fast line that drops does not.
        func held(_ id: String, _ host: String, _ rank: Int, _ grade: String, ms: Int, extra: String = "") throws -> KeyItem {
            try key(id, host, #","usable":{"ok":true,"models":[{"name":"glm-5","ms":\#(ms)},{"name":"qwen-x","ms":\#(ms + 100)}]},"stability":{"grade":"\#(grade)","title":"t","rank":\#(rank),"ok":5,"sent":5,"models":[{"name":"glm-5","ok":1,"sent":5,"grade":"flaky"},{"name":"qwen-x","ok":5,"sent":5,"grade":"stable"}]}\#(extra)"#)
        }
        let fastDrops = try held("drop", "a.example", 3, "flaky", ms: 100)
        let slowSteady = try held("good", "b.example", 0, "stable", ms: 900)
        let almost = try held("most", "c.example", 1, "mostly", ms: 500)
        let unknown = try key("new", "d.example", #","usable":{"ok":true,"models":[{"name":"glm-5","ms":50}]}"#)
        let down = try held("down", "e.example", 4, "down", ms: 10)
        let all26 = [fastDrops, slowSteady, almost, unknown, down]
        precondition(HomeBoard.working(all26).map(\.item.id) == ["good", "most", "new", "drop", "down"])
        // With a model chosen, that model's own record ranks, and the steady model represents the key.
        precondition(HomeBoard.working([fastDrops])[0].model?.name == "qwen-x")
        precondition(HomeBoard.working([fastDrops, unknown], family: "glm").map(\.item.id) == ["new", "drop"])
        print("PASS steady before fast-but-dropping, per model under a filter")
        precondition(Steady.runs == 5)
        precondition(Steady.cost(["a", "b", "c"]) == "会挑 3 个模型，每个连着问 5 次很短的话，一共最多 15 次，会花一点钱。")
        let text = try held("x", "f.example", 3, "flaky", ms: 1, extra: #","stability_plan":["glm-5"],"size_limit":{"at":"2030-01-01T00:00:00+00:00","model":"glm-5"}"#)
        precondition(Steady.line(text.stability!) == "t 5/5" && text.stabilityPlan == ["glm-5"] && text.sizeLimit?.model == "glm-5")
        precondition(Steady.sizeWarning.contains("一次发太多内容会被拒") && unknown.sizeLimit == nil && unknown.stabilityPlan.isEmpty)
        print("PASS cost is stated before spending, size limit is its own mark")

        // v27: one light, one recommendation, one to-do list, in everyday words.
        func stab(_ grade: String, _ rank: Int) -> String { #","stability":{"grade":"\#(grade)","rank":\#(rank),"models":[]}"# }
        func usableJSON(_ name: String, _ ms: Int) -> String { #","usable":{"ok":true,"models":[{"name":"\#(name)","ms":\#(ms)}]}"# }
        let fine = try key("g", "good.example", usableJSON("glm-5", 400) + stab("stable", 0))
        let drops = try key("y", "drop.example", usableJSON("gpt-5", 400) + stab("flaky", 3))
        let queued = try key("q", "queue.example", usableJSON("gpt-5", 400) + stab("limited", 3))
        let slowOne = try key("s", "slow.example", usableJSON("glm-5", 9000) + stab("stable", 0))
        let big = try key("b", "big.example", usableJSON("glm-5", 400) + stab("stable", 0) + #","size_limit":{"at":"x","model":"glm-5"}"#)
        let unsure = try key("u", "new.example", usableJSON("claude-x", 400))
        let goneDown = try key("n", "down.example", usableJSON("glm-5", 400) + stab("down", 4))
        let deadKey = try key("d", "dead.example", #","usable":{"ok":false,"cause":"key_invalid","models":[]}"#)
        let poor = try key("p", "poor.example", #","usable":{"ok":false,"cause":"arrears","models":[]}"#)
        let wait = try key("w", "wait.example", #","usable":{"ok":false,"cause":"rate_limited","models":[]}"#)
        func light(_ i: KeyItem) -> Simple.Light { Simple.verdict(i).light }
        precondition(light(fine) == .green && Simple.verdict(fine).why == "反应快")
        precondition([drops, queued, slowOne, big, unsure].map(light) == [.yellow, .yellow, .yellow, .yellow, .yellow])
        precondition([drops, queued, slowOne, big, unsure].map { Simple.verdict($0).why }
                     == ["容易断", "人多要排队", "反应慢", "一次发太多会被拒", "还没测稳不稳"])
        precondition([goneDown, deadKey, poor, wait].map(light) == [.red, .red, .red, .red])
        precondition([goneDown, deadKey, poor, wait].map(Simple.trouble)
                     == ["老是连不上，换一家", "key 失效，换一把", "欠费了，充值", "等一会儿就好"])
        print("PASS one traffic light per relay key, with one plain reason")

        let rich = try key("ds", "api.deepseek.com", #","usable":{"ok":true,"models":[],"history":[{"name":"deepseek-v4","at":"2026-12-01T00:00:00+00:00"}]},"quota":{"state":"available","unit":"CNY","remaining":8.3}"#)
        let empty = try key("zp", "open.bigmodel.cn", #","usable":{"ok":true,"models":[],"history":[{"name":"glm-4","at":"2026-12-01T00:00:00+00:00"}]},"quota":{"state":"available","unit":"CNY","remaining":0}"#)
        let blind = try key("px", "api.perplexity.ai", #","usable":{"ok":true,"models":[],"history":[{"name":"anthropic/claude-haiku","at":"2026-12-01T00:00:00+00:00"}]},"quota":{"state":"unsupported","display":"官方不提供余额"}"#)
        let owes = try key("an", "api.anthropic.com", #","usable":{"ok":false,"cause":"arrears","models":[]},"models":["claude-x"]"#)
        let aggregator = try key("or", "openrouter.ai", #","usable":{"ok":true,"models":[],"history":[{"name":"openai/gpt-4o","at":"2026-12-01T00:00:00+00:00"},{"name":"qwen/qwen4","at":"2026-12-01T00:00:00+00:00"}]},"stability":{"grade":"stable","rank":0,"models":[{"name":"openai/gpt-4o","ok":0,"sent":1,"grade":"blocked"}]},"quota":{"state":"available","unit":"USD","remaining":84,"kind":"spendable","details":[{"name":"账户里剩的充值","unit":"USD","remaining":84,"total":100}]}"#)
        let everyone = [fine, drops, queued, slowOne, big, unsure, goneDown, deadKey, poor, wait, rich, empty, blind, owes, aggregator]
        precondition(Simple.recommend(everyone, want: .all).map(\.id) == ["ds", "or", "g"], "a vendor first, then the aggregator and good relays")
        precondition(Simple.recommend(everyone, want: .domestic).map(\.id) == ["ds", "or", "g"])
        precondition(Simple.recommend(everyone, want: .claude).map(\.id) == ["px", "u"], "an account in debt is never recommended")
        precondition(!Simple.recommend(everyone, want: .gpt).contains { $0.id == "or" }, "region-blocked is not recommended")
        precondition(Simple.recommend([deadKey, owes, empty], want: .all).isEmpty)
        print("PASS up to three recommendations per wish, never one that cannot work")

        let twinA = try key("a1", "api.deepseek.com", #","quota":{"state":"available","unit":"CNY","remaining":1}"#)
        let vendors = Simple.vendors([twinA, rich, blind, empty, owes])
        precondition(vendors.map(\.id) == ["api.deepseek.com", "api.perplexity.ai"] && vendors[0].best.id == "ds"
                     && vendors[0].keys.count == 2)
        precondition(Simple.relays(everyone).map(\.best.id).first == "g")
        precondition(!Simple.relays(everyone).contains { ["d", "p", "w", "n"].contains($0.best.id) })
        precondition(Set(Simple.todo(everyone).map(\.id)) == ["n", "d", "p", "w", "zp", "an"])
        precondition(Simple.trouble(owes) == "欠费了，充值" && Simple.trouble(empty) == "欠费了，充值")
        let dead2 = try key("d2", "dead.example", #","usable":{"ok":false,"cause":"revoked","models":[]}"#)
        let chores = Simple.chores([deadKey, dead2, poor])
        precondition(chores.map { $0.keys.count } == [2, 1] || chores.map { $0.keys.count } == [1, 2])
        precondition(Set(chores.map(\.what)) == ["key 失效，换一把", "欠费了，充值"])
        print("PASS one row per site, the rest gathered into one to-do list")

        precondition(Plain.text("限流频繁") == "人太多要排队" && Plain.text("站点上游欠费") == "站点那边欠费")
        precondition(Plain.text("请求太大") == "一次发太多内容会被拒" && Plain.text("HTTP 429 限流") == "人太多 排队")
        precondition(Plain.text("剩 ¥1429.41") == "剩 ¥1429.41")
        let told = try key("t", "t.example", #","usable":{"ok":false,"title":"限流中","detail":"上游限流","models":[]},"quota":{"state":"unknown","display":"查询限流","reason":"上游限流，冷却后可重试。"}"#)
        precondition(told.usable?.title == "人太多要排队" && !told.quota.reason.contains("上游") && !told.quota.display.contains("限流"))
        print("PASS server wording arrives in everyday words, numbers untouched")
    }
}

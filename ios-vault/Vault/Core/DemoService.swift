#if targetEnvironment(simulator)
import Foundation

/// In-memory sample vault for the simulator. Nothing here is a real credential or endpoint.
actor DemoService: VaultService {
    private var state: Overview

    init() { state = Self.sample() }

    private static func day(_ offset: Double) -> Date { Date().addingTimeInterval(offset * 86_400) }

    private static func history(_ values: [Double], total: Double) -> [KeyItem.QuotaPoint] {
        values.enumerated().map { index, value in
            .init(at: day(Double(index - values.count + 1) - 37 / 1440), remaining: value, used: total - value)
        }
    }

    private static func quota(_ remaining: Double, _ total: Double, unit: String, symbol: String,
                              trend: [Double]) -> KeyItem.Quota {
        var q = KeyItem.Quota()
        q.state = "available"
        q.kind = "balance"
        q.unit = unit
        q.remaining = remaining
        q.total = total
        q.used = total - remaining
        q.percentLeft = remaining / total * 100
        q.display = "剩 \(symbol)\(String(format: "%.2f", remaining)) / 共 \(symbol)\(String(format: "%.0f", total))"
        q.checkedAt = day(-40 / 1440)
        q.delta = remaining - (trend.last ?? remaining)
        q.today = max(0, -(q.delta ?? 0))
        if let start = trend.first, start > remaining { q.days = remaining * Double(trend.count) / (start - remaining) }
        q.history = history(trend + [remaining], total: total)
        return q
    }

    private static func unsupported(_ reason: String) -> KeyItem.Quota {
        var q = KeyItem.Quota()
        q.state = "unsupported"
        q.display = "不支持查询"
        q.reason = reason
        q.checkedAt = day(-0.08)
        return q
    }

    private static func probe(_ verdict: String, _ summary: String, model: String,
                              _ evidence: [(String, String, String)], latency: Int = 1180) -> KeyItem.Probe {
        var p = KeyItem.Probe()
        p.verdict = verdict
        p.summary = summary
        p.model = model
        p.checkedAt = day(-0.08)
        p.score = verdict == "match" ? 100 : verdict == "suspect" ? 55 : 20
        p.evidence = evidence.map { .init(name: $0.0, result: $0.1, detail: $0.2) }
        p.inputTokens = 66
        p.outputTokens = 12
        p.latencyMs = latency
        p.history = (0..<6).map { .init(at: day(Double(-$0)), verdict: $0 > 3 && verdict != "match" ? "match" : verdict) }
        return p
    }

    private static let passing: [(String, String, String)] = [
        ("固定算术题", "pass", "答案 7，正确"),
        ("分档能力题", "pass", "推理题答对，符合这一档模型的水平"),
        ("知识截止", "pass", "知道 2025 年初的事件，和官方截止时间一致"),
        ("回包结构和型号", "pass", "3 个完整回包，型号字段一致"),
        ("用量与本地估算", "pass", "token 计数和本地估算相差 4%"),
    ]

    static func sample() -> Overview {
        var o = Overview()
        o.server.version = "7"; o.server.build = 17
        o.server.lastDailyRun = day(-0.08)

        var a = KeyItem(id: "00000000000000000000000000000001")
        a.label = "Claude 官方主力"; a.provider = "anthropic"; a.protocolName = "anthropic"
        a.baseURL = "https://api.anthropic.com"; a.maskedKey = "sk-a…Qm7A"
        a.tags = ["主力", "官方"]; a.note = "工作用，别给别人"
        a.createdAt = day(-64); a.lastUsedAt = day(-0.02)
        a.models = ["claude-opus-4-5", "claude-sonnet-4-5", "claude-haiku-4-5", "claude-opus-4-1", "claude-sonnet-4"]
        a.health = .init(state: "ok", detail: "服务商有回应", checkedAt: day(-0.08))
        a.quota = unsupported("Anthropic 官方不给普通 key 开余额接口，请到 Console 查看。")
        a.probe = probe("match", "5 项抽查全部相符。", model: "claude-sonnet-4-5", passing)
        a.authorization = Fingerprint(model: "claude-haiku-4-5", verdict: "verified",
            summary: "服务商接受了此模型的最小调用", checked_at: Wire.string(day(-0.01))!)
        a.inUse = .init(claude: true, codex: false)

        var b = KeyItem(id: "00000000000000000000000000000002")
        b.label = "星河中转"; b.provider = "new-api"; b.protocolName = "openai"; b.isRelay = true
        b.baseURL = "https://relay.example.invalid/v1"; b.maskedKey = "sk-x…9f2C"
        b.tags = ["中转", "便宜"]; b.createdAt = day(-31); b.lastUsedAt = day(-1.2)
        b.models = ["gpt-5", "gemini-3-pro", "claude-opus-4-6", "deepseek-v4-pro", "glm-5", "gpt-5-mini"]
        b.health = .init(state: "ok", detail: "服务商有回应", checkedAt: day(-0.08))
        b.quota = quota(36.4, 50, unit: "USD", symbol: "$", trend: [50, 48.2, 47.9, 45.1, 43, 41.6, 40.2, 38.8])
        b.probe = probe("match", "5 项抽查全部相符。", model: "gpt-5", passing, latency: 940)
        let stamp = Wire.string(day(-0.01))!
        // Offline, replayed with the vendored detectors on synthetic replies.
        let replay = #"""
        [{"model":"gpt-5","engine":"Veridrop ef4c075","checked_at":"2026-12-12T17:57:46+00:00","evidence":["Veridrop 快测 · 70/100 · 模型一致性 40、协议规范性 100","请求 gpt-5 · 两次回报 gpt-5-mini / gpt-5-mini","claude-detector · 推理题通过","仅核对短探针；型号可被改写，未验证长上下文或思维签名。"],"first_ms":115,"latency_ms":650,"status":200,"candidate":"gpt-5-mini","verdict":"downgraded","summary":"两次回报 gpt-5-mini，疑似换型或降级"},{"model":"gemini-3-pro","engine":"Veridrop ef4c075","checked_at":"2026-12-12T17:57:47+00:00","evidence":["Veridrop 快测 · 100/100 · 模型响应形状 100、协议规范性 100","请求 gemini-3-pro · 两次回报 gemini-3-pro / gemini-3-pro","claude-detector · 推理题通过","仅核对短探针；型号可被改写，未验证长上下文或思维签名。"],"first_ms":115,"latency_ms":653,"status":200,"verdict":"match","summary":"Veridrop 100 分 · 型号吻合，推理题通过"},{"model":"claude-opus-4-6","engine":"Veridrop ef4c075","checked_at":"2026-12-12T17:57:48+00:00","evidence":["Veridrop 快测 · 100/100 · 模型一致性 100、身份一致性 100","请求 claude-opus-4-6 · 两次回报 claude-opus-4-6 / claude-opus-4-6","仅核对短探针；型号可被改写，未验证长上下文或思维签名。"],"first_ms":115,"latency_ms":650,"status":200,"verdict":"match","summary":"Veridrop 100 分 · 型号与身份吻合"},{"model":"deepseek-v4-pro","engine":"Veridrop ef4c075","checked_at":"2026-12-12T17:57:49+00:00","evidence":["Veridrop · 第 1 次调用 · HTTP 404"],"first_ms":null,"latency_ms":126,"status":404,"verdict":"unavailable","summary":"Veridrop · 第 1 次调用 · HTTP 404"},{"model":"glm-5","engine":"Veridrop ef4c075","checked_at":"2026-12-12T17:57:49+00:00","evidence":["Veridrop 快测 · 100/100 · 模型一致性 100、协议规范性 100","请求 glm-5 · 两次回报 glm-5 / glm-5","claude-detector · 推理题未通过","仅核对短探针；型号可被改写，未验证长上下文或思维签名。"],"first_ms":115,"latency_ms":649,"status":200,"verdict":"insufficient","summary":"型号吻合，claude-detector 推理题未通过"},{"model":"gpt-5-mini","engine":"Veridrop ef4c075","checked_at":"2026-12-12T17:57:50+00:00","evidence":["Veridrop 快测 · 100/100 · 模型一致性 100、协议规范性 100","请求 gpt-5-mini · 两次回报 gpt-5-mini / gpt-5-mini","claude-detector · 推理题通过","仅核对短探针；型号可被改写，未验证长上下文或思维签名。"],"first_ms":115,"latency_ms":650,"status":200,"verdict":"match","summary":"Veridrop 100 分 · 型号吻合，推理题通过"}]
        """#
        b.fingerprints = (try? JSONDecoder().decode([Fingerprint].self, from: Data(replay.utf8))) ?? []
        for i in b.fingerprints.indices { b.fingerprints[i].checked_at = stamp }
        b.inUse = .init(claude: false, codex: true)

        var c = KeyItem(id: "00000000000000000000000000000003")
        c.label = "智谱 GLM"; c.provider = "glm"; c.protocolName = "openai"
        c.baseURL = "https://open.bigmodel.cn/api/paas/v4"; c.maskedKey = "8f1c…Zk0e"
        c.tags = ["国产"]; c.createdAt = day(-20); c.lastUsedAt = day(-3)
        c.expiresAt = day(9)
        c.models = ["glm-4.6", "glm-4.5-air", "glm-4.5-flash", "glm-4v-plus"]
        c.health = .init(state: "ok", detail: "服务商有回应", checkedAt: day(-0.08))
        c.quota = quota(8.8, 50, unit: "CNY", symbol: "¥", trend: [31, 27.5, 22, 21.4, 15, 14.9, 11.2, 10.71])
        c.quota.checkedAt = Date().addingTimeInterval(-37 * 60)
        c.quota.history[c.quota.history.count - 1].at = c.quota.checkedAt!
        c.probe = probe("match", "5 项抽查全部相符。", model: "glm-4.6", passing, latency: 760)

        var d = KeyItem(id: "00000000000000000000000000000004")
        d.label = "云雀中转"; d.provider = "new-api"; d.protocolName = "anthropic"; d.isRelay = true
        d.baseURL = "https://lark.example.invalid"; d.maskedKey = "sk-l…T3wd"
        d.tags = ["中转"]; d.createdAt = day(-12); d.lastUsedAt = day(-6)
        d.models = ["claude-opus-4-5", "claude-sonnet-4-5"]
        d.health = .init(state: "ok", detail: "服务商有回应", checkedAt: day(-0.08))
        d.quota = quota(18.75, 30, unit: "USD", symbol: "$", trend: [30, 29, 27.4, 25, 23.3, 21.9, 20, 14.2])
        d.probe = probe("swapped", "要的是 Opus，回来的像小模型：能力题答错，token 计数对不上。",
                        model: "claude-opus-4-5", [
            ("固定算术题", "pass", "答案 7，正确"),
            ("分档能力题", "fail", "Opus 应该答对的推理题答错了"),
            ("知识截止", "fail", "不知道 2025 年的事件，像是更旧的模型"),
            ("回包结构和型号", "warn", "型号字段写的是 claude-opus-4-5，但回包缺少官方字段"),
            ("用量与本地估算", "fail", "输入 token 比本地估算少 38%"),
        ], latency: 420)

        var e = KeyItem(id: "00000000000000000000000000000005")
        e.label = "DeepSeek"; e.provider = "deepseek"; e.protocolName = "openai"
        e.baseURL = "https://api.deepseek.com/v1"; e.maskedKey = "sk-d…81bb"
        e.tags = ["国产", "备用"]; e.createdAt = day(-90); e.lastUsedAt = day(-47)
        e.models = ["deepseek-chat", "deepseek-reasoner"]
        e.health = .init(state: "ok", detail: "服务商有回应", checkedAt: day(-0.08))
        e.quota = quota(92.3, 100, unit: "CNY", symbol: "¥", trend: [92.3, 92.3, 92.3, 92.3, 92.3, 92.3, 92.3, 92.3])
        e.probe = probe("match", "5 项抽查全部相符。", model: "deepseek-chat", passing, latency: 1320)

        var f = KeyItem(id: "00000000000000000000000000000006")
        f.label = "OpenAI 备用"; f.provider = "openai"; f.protocolName = "openai"
        f.baseURL = ""; f.maskedKey = "sk-p…Xa1Q"
        f.tags = ["备用"]; f.createdAt = day(-5)
        f.health = .init(state: "missing_url", detail: "还没填地址，补上以后才能检测", checkedAt: nil)
        f.quota.state = "unknown"; f.quota.reason = "还没填地址"
        f.probe.verdict = "insufficient"; f.probe.summary = "还没填地址，没法检测。"

        var g = KeyItem(id: "00000000000000000000000000000007")
        g.label = "青柠中转"; g.provider = "new-api"; g.protocolName = "openai"; g.isRelay = true
        g.baseURL = "https://lime.example.invalid/v1"; g.maskedKey = "sk-q…0Lp8"
        g.tags = ["中转"]; g.createdAt = day(-40); g.lastUsedAt = day(-9)
        g.models = ["gpt-5", "gpt-4.1", "gemini-2.5-pro", "grok-4"]
        g.health = .init(state: "ok", detail: "服务商有回应", checkedAt: day(-0.08))
        g.quota = unsupported("这个站点没提供能识别的额度信息，请到站点后台查看。")
        g.probe = probe("suspect", "大部分相符，但 token 计数偏高，建议再观察几天。", model: "gpt-5", [
            ("固定算术题", "pass", "答案 7，正确"),
            ("分档能力题", "pass", "推理题答对"),
            ("知识截止", "pass", "和官方截止时间一致"),
            ("回包结构和型号", "pass", "型号字段一致"),
            ("用量与本地估算", "warn", "输入 token 比本地估算多 22%，可能多计费"),
        ], latency: 2140)

        var h = KeyItem(id: "00000000000000000000000000000008")
        h.kind = .account; h.label = "Claude 订阅"; h.provider = "anthropic"; h.protocolName = "anthropic"
        h.createdAt = day(-64)
        h.accountStatus = .init(state: "signed_in")
        h.quota = unsupported("订阅账号不提供额度接口。")

        o.items = [a, b, c, d, e, f, g, h]
        o.alerts = [
            .init(id: "swapped:4", kind: "swapped", severity: "critical", itemID: d.id,
                  title: "「云雀中转」疑似偷换模型", detail: "要的是 claude-opus-4-5，5 项抽查有 3 项对不上。", at: day(-0.08)),
            .init(id: "low_quota:3", kind: "low_quota", severity: "warn", itemID: c.id,
                  title: "「智谱 GLM」额度只剩 18%", detail: "剩 ¥8.80 / 共 ¥50，低于你设的 20%。", at: day(-0.08)),
            .init(id: "expiring:3", kind: "expiring", severity: "warn", itemID: c.id,
                  title: "「智谱 GLM」9 天后到期", detail: "到期以后这把钥匙就不能用了。", at: day(-0.3)),
            .init(id: "missing_url:6", kind: "missing_url", severity: "info", itemID: f.id,
                  title: "「OpenAI 备用」还没填地址", detail: "补上地址以后才能查额度和检测。", at: day(-1)),
            .init(id: "stale:5", kind: "stale", severity: "info", itemID: e.id,
                  title: "「DeepSeek」47 天没用了", detail: "不用的钥匙可以考虑删掉，省得泄漏。", at: day(-2)),
        ]

        var s1 = VaultSource(id: "10000000000000000000000000000001")
        s1.label = "东京节点的中转 key"; s1.host = "tokyo-relay"; s1.path = "/opt/relay/.env"
        s1.state = "ok"; s1.detail = "内容没有变化"; s1.syncedAt = day(-0.08); s1.changedAt = day(-6)
        s1.size = 412; s1.fingerprint = "9c41be07a2d1"; s1.itemID = b.id
        var s2 = VaultSource(id: "10000000000000000000000000000002")
        s2.label = "新加坡机器的 token"; s2.host = "sg-box"; s2.path = "/home/app/config/token.txt"
        s2.state = "error"; s2.detail = "连不上这台机器，保留了上一次的内容"; s2.syncedAt = day(-2); s2.changedAt = day(-15)
        s2.size = 96; s2.fingerprint = "51d07fe3c9aa"
        o.sources = [s1, s2]
        o.hosts = ["tokyo-relay", "sg-box", "hk-edge"]
        for n in o.items.indices where o.items[n].isKey && !o.items[n].missingURL { o.items[n].watch = true }
        for i in o.items.indices where o.items[i].watch {
            var item = o.items[i]
            item.testable = true
            let base = [710, 362, 1050, 510, 1580, 0, 826][i]
            let name = item.probe.model
            for (j, jitter) in [210, 30, 161, 43, 200, 90, 120, 0].enumerated() {
                let ok = !(i == 4 && j == 7 || i == 2 && j == 3)
                item.runs.append(RunPoint(at: Wire.string(day(-Double(8-j)/14))!, model: name,
                    kind: "short", ok: ok, verdict: ok ? item.probe.verdict : "insufficient",
                    reason: ok ? item.probe.summary : "未收到回复", latency_ms: ok ? base+jitter : 8000,
                    first_ms: ok ? base/2+jitter : nil, input_tokens: 22, output_tokens: 2))
            }
            item.runs.append(RunPoint(at: Wire.string(day(-0.03))!, model: name, kind: "probe", ok: true,
                                      verdict: item.probe.verdict, reason: item.probe.summary))
            o.items[i] = item
        }
        // Preview snapshots follow the same "one primary + non-additive details" contract.
        func wallet(_ vendor: String, _ amount: Double, _ prior: Double) -> KeyItem.Quota {
            var q = KeyItem.Quota()
            q.state = "available"; q.vendor = vendor; q.name = "账户可用"; q.kind = "balance"
            q.unit = "CNY"; q.remaining = amount; q.checkedAt = day(-0.02)
            q.delta = amount - prior; q.today = prior - amount
            if prior > amount { q.days = amount / (prior - amount) }
            q.history = (0...6).map { n in
                .init(at: day(Double(n - 6) - 0.02), remaining: amount + Double(6 - n) * (prior - amount), used: nil)
            }
            return q
        }
        o.items[2].quota = wallet("glm", 68.80, 70.20)
        o.items[2].quota.used = 31.20
        o.items[2].quota.details = [.init(name: "资源包", unit: "token", remaining: 826400, used: 173600,
                                          total: 1000000, expires_at: Wire.string(day(9)))]
        o.items[2].expiresAt = nil
        o.alerts.removeAll { $0.itemID == c.id }
        o.items[4].quota = wallet("deepseek", 92.30, 94.10)
        o.items[4].quota.details = [.init(name: "充值余额", unit: "CNY", remaining: 82.3),
                                     .init(name: "有效赠金", unit: "CNY", remaining: 10)]
        var kimi = KeyItem(id: "00000000000000000000000000000009")
        kimi.provider = "moonshot"; kimi.label = "Kimi"; kimi.maskedKey = "sk-k…demo"
        kimi.baseURL = ProviderInfo.defaultURL(kimi.provider); kimi.watch = true; kimi.testable = true
        kimi.quota = wallet("moonshot", 47.52, 48.10)
        kimi.quota.details = [.init(name: "现金余额", unit: "CNY", remaining: 42.52),
                              .init(name: "代金券", unit: "CNY", remaining: 5)]
        var ali = KeyItem(id: "00000000000000000000000000000010")
        ali.provider = "qwen"; ali.label = "百炼 · OpenClaw"; ali.maskedKey = "sk-q…demo"
        ali.baseURL = ProviderInfo.defaultURL(ali.provider); ali.watch = true; ali.testable = true
        ali.quota = unsupported("需阿里云账号/管理令牌及账单读取权限。普通百炼 Key 不能查云账户余额；用量见百炼控制台的用量统计与免费额度页。")
        ali.quota.vendor = "qwen"; ali.quota.display = "需阿里云账号"
        var mini = KeyItem(id: "00000000000000000000000000000011")
        mini.provider = "minimax"; mini.label = "MiniMax"; mini.maskedKey = "sk-c…demo"
        mini.baseURL = ProviderInfo.defaultURL(mini.provider); mini.watch = true; mini.testable = true
        mini.quota = quota(365, 500, unit: "次", symbol: "", trend: [412])
        mini.quota.vendor = "minimax"; mini.quota.name = "5 小时"; mini.quota.kind = "allowance"
        mini.quota.resetAt = day(0.08); mini.quota.days = nil
        mini.quota.details = [.init(name: "每周", unit: "%", remaining: 71, used: 29, total: 100, reset_at: Wire.string(day(3)))]
        o.items += [kimi, ali, mini]
        return o
    }

    private func pause(_ seconds: Double = 0.6) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    private func index(_ id: String) throws -> Int {
        guard let i = state.items.firstIndex(where: { $0.id == id }) else { throw VaultFault.notFound }
        return i
    }

    func overview() async throws -> Overview { state }

    private func apply(_ body: [String: Any], to item: inout KeyItem) {
        if let v = body["label"] as? String { item.label = v }
        if let v = body["provider"] as? String {
            item.provider = v
            item.protocolName = v == "anthropic" ? "anthropic" : "openai"
        }
        if let v = body["base_url"] as? String {
            item.baseURL = v
            item.health = v.isEmpty ? .init(state: "missing_url", detail: "还没填地址") : .init(state: "unknown", detail: "还没检测")
        }
        if let v = body["api_key"] as? String, v.count >= 8 {
            item.maskedKey = String(v.prefix(4)) + "…" + String(v.suffix(4))
        }
        item.testable = item.isKey && !item.missingURL
        if let v = body["key_type"] as? String {
            item.keyType = v; item.isRelay = v == "relay" || (v == "auto" && item.provider == "new-api")
            item.fingerprints = []; item.authorization = nil; item.runs = []
        }
        if let v = body["watch"] as? Bool { item.watch = v }
        if body.keys.contains("balance_token") { item.hasBalanceToken = body["balance_token"] is String }
        if let v = body["tags"] as? [String] { item.tags = v }
        if let v = body["note"] as? String { item.note = v }
        if body.keys.contains("expires_at") { item.expiresAt = Wire.date(body["expires_at"] as? String) }
        item.updatedAt = Date()
    }

    func create(_ body: [String: Any]) async throws -> KeyItem {
        await pause()
        var item = KeyItem(id: String(format: "%032x", Int.random(in: 100...999_999)))
        item.createdAt = Date()
        apply(body, to: &item)
        state.items.append(item)
        return item
    }

    func update(id: String, _ body: [String: Any]) async throws -> KeyItem {
        await pause()
        let i = try index(id)
        apply(body, to: &state.items[i])
        state.alerts.removeAll { $0.kind == "missing_url" && $0.itemID == id && !state.items[i].baseURL.isEmpty }
        return state.items[i]
    }

    func delete(id: String) async throws {
        await pause()
        state.items.remove(at: try index(id))
        state.alerts.removeAll { $0.itemID == id }
    }

    func check(id: String, what: [String], model: String?) async throws -> KeyItem {
        await pause(1.4)
        let i = try index(id)
        guard !state.items[i].baseURL.isEmpty else {
            throw VaultFault.server(status: 409, message: "这把钥匙还没填地址，先补上地址再检测。")
        }
        state.items[i].health = .init(state: "ok", detail: "服务商有回应", checkedAt: Date())
        state.items[i].quota.checkedAt = Date()
        if what.contains("fingerprint"), let model {
            if let n = state.items[i].fingerprints.firstIndex(where: { $0.model == model }) {
                state.items[i].fingerprints[n].checked_at = Wire.string(Date())!
            } else {
                state.items[i].fingerprints.append(Fingerprint(model: model, verdict: "insufficient",
                    summary: "离线示例，无真实指纹", checked_at: Wire.string(Date())!))
            }
        } else if what.contains("auth") {
            state.items[i].authorization = Fingerprint(model: model ?? state.items[i].models.first ?? "",
                verdict: "verified", summary: "离线示例：服务商接受最小调用", checked_at: Wire.string(Date())!)
        }
        if what.contains("probe") {
            state.items[i].probe.checkedAt = Date()
            if state.items[i].probe.verdict == "unchecked" || state.items[i].probe.verdict == "insufficient" {
                state.items[i].probe = Self.probe("match", "5 项抽查全部相符。",
                                                  model: model ?? state.items[i].models.first ?? "", Self.passing)
            }
        }
        if state.items[i].quota.state == "unchecked" || state.items[i].quota.state == "unknown" {
            state.items[i].quota = Self.unsupported("这个站点没提供能识别的额度信息，请到站点后台查看。")
        }
        return state.items[i]
    }

    func test(id: String, model: String, prompt: String, maxTokens: Int) async throws -> TestResult {
        await pause(1.1)
        let i = try index(id)
        var r = TestResult()
        r.ok = true
        r.reply = "你好！我是 \(model)。这是模拟器里的示例回复：连接正常，可以开始用了。"
        r.modelReported = model
        r.latencyMs = Int.random(in: 640...1480)
        r.inputTokens = max(4, prompt.count / 2)
        r.outputTokens = 28
        r.firstMs = 286
        r.finish = "stop"
        let short = prompt == Bench.question && maxTokens == 24
        if short { r.reply = "7"; r.outputTokens = 1 }
        let p = state.items[i].probe
        r.verdict = short ? (model == p.model ? p.verdict : "match") : "insufficient"
        r.reason = short ? "示例短题核验" : "自定义问题只测连通性"
        state.items[i].runs.append(RunPoint(at: Wire.string(Date())!, model: model, kind: short ? "short" : "single",
            ok: true, verdict: r.verdict, reason: r.reason, latency_ms: r.latencyMs,
            first_ms: r.firstMs, input_tokens: r.inputTokens, output_tokens: r.outputTokens))
        return r
    }


    func checkAll() async throws {
        await pause(1.2)
        state.server.lastDailyRun = Date()
        for i in state.items.indices where !state.items[i].baseURL.isEmpty {
            state.items[i].health.checkedAt = Date()
            state.items[i].quota.checkedAt = Date()
            state.items[i].probe.checkedAt = Date()
        }
    }

    func dismiss(alertID: String) async throws -> [VaultAlert] {
        state.alerts.removeAll { $0.id == alertID }
        return state.alerts
    }

    func save(settings: VaultPrefs) async throws -> (VaultPrefs, [VaultAlert]) {
        state.settings = settings
        return (settings, state.alerts)
    }

    func addSource(label: String, host: String, path: String, itemID: String?) async throws -> VaultSource {
        await pause(1.2)
        var s = VaultSource(id: String(format: "%032x", Int.random(in: 100...999_999)))
        s.label = label; s.host = host; s.path = path; s.itemID = itemID
        s.state = "never"; s.detail = "仅登记位置"
        s.size = 128; s.fingerprint = "a1b2c3d4e5f6"
        state.sources.append(s)
        return s
    }

    func syncSource(id: String) async throws -> VaultSource {
        await pause(1.2)
        guard let i = state.sources.firstIndex(where: { $0.id == id }) else { throw VaultFault.notFound }
        state.sources[i].state = "ok"
        state.sources[i].detail = "内容没有变化"
        state.sources[i].syncedAt = Date()
        return state.sources[i]
    }

    func revealSource(id: String) async throws -> String {
        "RELAY_TOKEN=<demo-only>\nRELAY_URL=https://relay.example.invalid"
    }

    func deleteSource(id: String) async throws {
        state.sources.removeAll { $0.id == id }
    }

    func reveal(id: String) async throws -> RevealedKey {
        let i = try index(id)
        return RevealedKey(apiKey: "<demo-only>", baseURL: state.items[i].baseURL)
    }
}
#endif

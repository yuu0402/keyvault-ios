import Foundation
import ImageIO

// Pure presentation logic: no UIKit, so it runs in the offline test binary too.

// A late biometric reply must not open a new foreground session.
struct UnlockState {
    private(set) var epoch = UUID()
    private(set) var open = false
    mutating func lock() { epoch = UUID(); open = false }
    mutating func accept(_ attempt: UUID) {
        if attempt == epoch { open = true }
    }
}

struct BalanceSummary {
    let keys: [KeyItem]
    let included: Int
    let totals: [String: Decimal]

    init(_ items: [KeyItem]) {
        keys = items.filter(\.isKey)
        var amounts = [String: Decimal]()
        var accepted = 0
        func decimal(_ n: Double) -> Decimal? {
            guard n.isFinite, let value = Decimal(string: String(n), locale: Locale(identifier: "en_US_POSIX")),
                  !value.isNaN else { return nil }
            return value
        }
        let counted = keys.filter { Money.counts($0) && ["USD", "CNY"].contains($0.quota.unit?.uppercased() ?? "")
            && decimal($0.quota.remaining ?? .nan) != nil }
        // Keys proven to share an account make one wallet; anything unproven is its own.
        for pairs in Dictionary(grouping: counted.enumerated(), by: { Money.account($0.element) ?? "#\($0.offset)" }).values {
            let group = pairs.map(\.element)
            // The newest successful reading speaks for the account.
            let latest = group.max { Money.readAt($0) < Money.readAt($1) }!
            let q = latest.quota
            var left = q.remaining!
            if group.count > 1, let wallet = q.details.first(where: { $0.name == Money.accountLine }) {
                // Each key may be capped, and together they can never spend more than the account holds.
                let caps = group.reduce(0.0) { $0 + max(0, $1.quota.remaining ?? 0) }
                left = wallet.remaining < 0 ? wallet.remaining : min(wallet.remaining, caps)
            }
            let unit = q.unit!.uppercased()
            guard let value = decimal(left) else { continue }
            let sum = (amounts[unit] ?? 0) + value
            guard !sum.isNaN else { continue }
            amounts[unit] = sum
            // A second DeepSeek wallet is additive; grants and cash are not.
            if let wallet = q.otherWallet, ["USD", "CNY"].contains(wallet.unit), let more = decimal(wallet.remaining) {
                amounts[wallet.unit, default: 0] += more
            }
            accepted += 1
        }
        totals = amounts
        included = accepted
    }

    func amount(_ unit: String) -> String? {
        guard let amount = totals[unit] else { return nil }
        if amount != 0 && abs(amount) < Decimal(string: "0.01")! {
            return QuotaFormat.amount(NSDecimalNumber(decimal: amount).doubleValue, unit: unit)
        }
        return (unit == "CNY" ? "¥" : "$") + amount.formatted(.number.precision(.fractionLength(2)))
    }

    /// Use the last observation per day. Don't plot missing keys as zero.
    func series(_ currency: String, now: Date = Date()) -> [KeyItem.QuotaPoint] {
        let calendar = Calendar.current
        // There is no time series for a secondary wallet. Do not draw a partial sum.
        if keys.contains(where: { key in
            !key.isExtraCopy && key.quota.vendor == "deepseek" && key.quota.isAvailable &&
            key.quota.details.contains { $0.name == "账户可用" && $0.unit == currency }
        }) { return [] }
        let members = keys.filter { !$0.isExtraCopy && !$0.missingURL && $0.quota.isAvailable && !$0.quota.unlimited &&
            $0.quota.remaining != nil && $0.quota.unit?.uppercased() == currency }
        guard !members.isEmpty else { return [] }
        return (-6...0).compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: offset, to: now) else { return nil }
            var sum = 0.0
            for key in members {
                guard let value = key.quota.history.last(where: { calendar.isDate($0.at, inSameDayAs: day) })?.remaining
                else { return nil }
                sum += value
            }
            return .init(at: calendar.startOfDay(for: day), remaining: sum, used: nil)
        }
    }

    var amounts: [String] { ["CNY", "USD"].compactMap(amount) }

    var providers: [String] {
        Set(keys.map(\.provider)).sorted { (ProviderInfo.title($0), $0) < (ProviderInfo.title($1), $1) }
    }
}

// Order by risk, not by face value: comparing yuan with dollars or tokens is misleading.
enum QuotaOrder {
    static func sorted(_ items: [KeyItem], prefs: VaultPrefs) -> [KeyItem] {
        func rank(_ key: KeyItem) -> Int {
            if key.isLowQuota(prefs) { return key.quota.exhausted ? 0 : 1 }
            if key.isSuspicious { return 2 }
            return !key.missingURL && key.quota.isAvailable ? 3 : 4
        }
        return items.filter(\.isKey).sorted {
            let a = rank($0), b = rank($1)
            if a != b { return a < b }
            let left = $0.quota.fractionLeft ?? 2, right = $1.quota.fractionLeft ?? 2
            if a != 4 && left != right { return left < right }
            return ($0.label, $0.id) < ($1.label, $1.id)
        }
    }
}

struct RelayBalance: Identifiable {
    let id: String
    let summary: BalanceSummary

    // Input is already in quota order. Keep that order both across and within sites.
    static func groups(_ ordered: [KeyItem]) -> [RelayBalance] {
        var sites = [String: [KeyItem]](), order = [String]()
        for key in ordered where key.isKey && key.isRelay && !key.missingURL {
            guard let url = URL(string: key.baseURL), let host = url.host?.lowercased(), !host.isEmpty else { continue }
            let port = url.port.flatMap { $0 == 443 ? nil : ":\($0)" } ?? ""
            let site = host + port
            if sites[site] == nil { order.append(site) }
            sites[site, default: []].append(key)
        }
        return order.map { RelayBalance(id: $0, summary: BalanceSummary(sites[$0] ?? [])) }
    }
}

enum KeyStatus: String, CaseIterable, Identifiable {
    case usable, lowQuota, suspicious, broken, missingURL, stale, directory, noBalance
    var id: String { rawValue }
    var title: String {
        switch self {
        case .usable: "已连通"
        case .lowQuota: "额度告急"
        case .suspicious: "可疑"
        case .broken: "失效"
        case .missingURL: "地址待补"
        case .directory: "服务商目录"
        case .noBalance: "需授权或未开放"
        case .stale: "很久没用"
        }
    }
}

struct ModelFamily: Identifiable, Hashable {
    let id: String
    let title: String

    private static let table: [(String, String, [String])] = [
        ("claude", "Claude", ["claude"]),
        ("gpt", "GPT", ["gpt", "chatgpt", "codex", "o1", "o3", "o4", "davinci"]),
        ("gemini", "Gemini", ["gemini", "gemma"]),
        ("glm", "GLM", ["glm", "zhipu", "chatglm", "cogview"]),
        ("deepseek", "DeepSeek", ["deepseek"]),
        ("qwen", "通义千问", ["qwen", "qwq", "qvq", "tongyi"]),
        ("kimi", "Kimi", ["kimi", "moonshot"]),
        ("grok", "Grok", ["grok"]),
        ("doubao", "豆包", ["doubao", "skylark"]),
        ("minimax", "MiniMax", ["minimax", "abab"]),
        ("llama", "Llama", ["llama"]),
        ("mistral", "Mistral", ["mistral", "mixtral", "codestral", "pixtral"]),
        ("sonar", "Sonar", ["sonar"]),
    ]

    /// The family a model name belongs to, or nil for names we don't group.
    static func of(_ model: String) -> ModelFamily? {
        var parts = (model.lowercased().split(separator: "/").last ?? "").split(separator: ":")
        while parts.count > 1, let suffix = parts.last,
              ["free", "beta", "online", "nitro", "floor", "extended", "thinking"].contains(suffix) {
            parts.removeLast()
        }
        guard let name = parts.last else { return nil }
        let leaf = String(name)
        for (id, title, prefixes) in table {
            for prefix in prefixes where leaf.hasPrefix(prefix) {
                // "o1"/"o3" must be whole tokens, not the start of another word.
                if prefix.count == 2, leaf.hasPrefix(prefix) {
                    let rest = leaf.dropFirst(2)
                    if let next = rest.first, next.isLetter { continue }
                }
                return ModelFamily(id: id, title: title)
            }
        }
        return nil
    }

    static func families(in items: [KeyItem]) -> [(family: ModelFamily, keys: Int)] {
        var counts: [String: (ModelFamily, Int)] = [:]
        for item in items {
            for family in Set(item.models.compactMap(of)) {
                counts[family.id, default: (family, 0)].1 += 1
            }
        }
        let order = table.map(\.0)
        return counts.values
            .sorted { (order.firstIndex(of: $0.0.id) ?? 99) < (order.firstIndex(of: $1.0.id) ?? 99) }
            .map { (family: $0.0, keys: $0.1) }
    }
}

extension KeyItem.Quota {
    var otherWallet: KeyItem.QuotaDetail? {
        guard vendor == "deepseek" else { return nil }
        return details.first { $0.name == "账户可用" && $0.unit != unit && ["CNY", "USD"].contains($0.unit) }
    }
    var exhausted: Bool {
        guard isAvailable, !unlimited, let remaining else { return false }
        return remaining <= 0 && (otherWallet?.remaining ?? 0) <= 0
    }
    func nextManual(_ now: Date) -> Date? {
        [cooldownUntil, manualAfter, retryAt].compactMap { $0 }.filter { $0 > now }.max()
    }
    func reset(between a: KeyItem.QuotaPoint, and b: KeyItem.QuotaPoint) -> Bool {
        guard kind == "allowance" else { return false }
        if let end = a.resetAt, end <= b.at || (b.resetAt != nil && b.resetAt != end) { return true }
        if let x = a.remaining, let y = b.remaining { return y > x }
        return false
    }
}

extension KeyItem {
    var isExtraCopy: Bool { duplicateOf != nil && duplicateOf != id }
    func unavailableReason(now: Date = Date()) -> String? {
        if !isKey || missingURL { return "地址待补" }
        if isBroken { return "钥匙失效" }
        if (expiresAt ?? .distantFuture) <= now { return "钥匙已过期" }
        if (quota.expiresAt ?? .distantFuture) <= now { return "套餐已过期" }
        if quota.platformAvailable == false { return "平台标记不可用" }
        if quota.exhausted { return "已用完" }
        return nil
    }

    var isKey: Bool { kind == .apiKey }
    var missingURL: Bool { isKey && (baseURL.isEmpty || health.state == "missing_url") }
    var isBroken: Bool { isKey && health.state == "error" }
    var isSuspicious: Bool { !risks.isEmpty || (isRelay && fingerprints.isEmpty && ["suspect","swapped"].contains(probe.verdict)) }

    func isLowQuota(_ prefs: VaultPrefs) -> Bool {
        guard isKey, !missingURL, quota.isAvailable, !quota.unlimited else { return false }
        if let wallet = quota.otherWallet, let r = quota.remaining { return r < 1 && wallet.remaining < 1 }
        if let r = quota.remaining, r <= 0 || (r < 1 && ["USD", "CNY"].contains(quota.unit?.uppercased() ?? "")) { return true }
        guard let left = quota.fractionLeft else { return false }
        return left * 100 < Double(prefs.lowQuotaPercent)
    }

    func isStale(_ prefs: VaultPrefs, now: Date = Date()) -> Bool {
        guard isKey, let reference = lastUsedAt ?? createdAt else { return false }
        return now.timeIntervalSince(reference) >= Double(prefs.staleDays) * 86_400
    }

    /// "Usable" means the provider answered for this key and nothing says it is broken.
    var isUsable: Bool {
        health.state == "ok" && unavailableReason() == nil
    }

    func statuses(_ prefs: VaultPrefs, now: Date = Date()) -> Set<KeyStatus> {
        var out: Set<KeyStatus> = []
        if isUsable { out.insert(.usable) }
        if isLowQuota(prefs) { out.insert(.lowQuota) }
        if isSuspicious { out.insert(.suspicious) }
        if isBroken { out.insert(.broken) }
        if missingURL { out.insert(.missingURL) }
        if directoryEntry { out.insert(.directory) }
        if isKey && !missingURL && quota.state == "unsupported" { out.insert(.noBalance) }
        if isStale(prefs, now: now) { out.insert(.stale) }
        return out
    }

    var providerTitle: String { ProviderInfo.title(provider) }

    var hostText: String {
        URL(string: baseURL)?.host ?? (baseURL.isEmpty ? "还没填地址" : baseURL)
    }
}

enum ProviderInfo {
    static let choices: [(id: String, title: String)] = [
        ("anthropic", "Anthropic"), ("openai", "OpenAI"), ("new-api", "中转站（new-api / one-api）"),
        ("glm", "智谱 GLM"), ("deepseek", "DeepSeek"), ("gemini", "Gemini"), ("moonshot", "Kimi / Moonshot"),
        ("qwen", "阿里百炼 / 通义"), ("minimax", "MiniMax"), ("qianfan", "百度千帆"),
        ("spark", "讯飞星火"), ("ark", "火山方舟 / 豆包"), ("hunyuan", "腾讯混元"),
        ("openrouter", "OpenRouter"), ("other", "其他"),
    ]

    static func title(_ id: String) -> String {
        switch id {
        case "anthropic": "Anthropic"
        case "openai": "OpenAI"
        case "new-api": "中转站"
        case "glm": "智谱 GLM"
        case "deepseek": "DeepSeek"
        case "gemini": "Gemini"
        case "moonshot": "Kimi"
        case "qwen": "阿里百炼"
        case "minimax": "MiniMax"
        case "qianfan": "百度千帆"
        case "spark": "讯飞星火"
        case "ark": "火山方舟"
        case "hunyuan": "腾讯混元"
        case "openrouter": "OpenRouter"
        case "codex": "Codex 账号"
        default: "其他"
        }
    }

    static func defaultURL(_ id: String) -> String {
        switch id {
        case "anthropic": "https://api.anthropic.com"
        case "openai": "https://api.openai.com/v1"
        case "glm": "https://open.bigmodel.cn/api/paas/v4"
        case "deepseek": "https://api.deepseek.com/v1"
        case "moonshot": "https://api.moonshot.cn/v1"
        case "qwen": "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case "minimax": "https://api.minimaxi.com/v1"
        case "qianfan": "https://qianfan.baidubce.com/v2"
        case "spark": "https://spark-api-open.xf-yun.com/v1"
        case "ark": "https://ark.cn-beijing.volces.com/api/v3"
        case "hunyuan": "https://api.hunyuan.cloud.tencent.com/v1"
        case "openrouter": "https://openrouter.ai/api/v1"
        default: ""
        }
    }
}

struct KeyFilter: Equatable {
    var text = ""
    var providers: Set<String> = []
    var statuses: Set<KeyStatus> = []
    var tags: Set<String> = []
    var family: String?

    var isActive: Bool { !providers.isEmpty || !statuses.isEmpty || !tags.isEmpty || family != nil }
    var count: Int { providers.count + statuses.count + tags.count + (family == nil ? 0 : 1) }

    func apply(_ items: [KeyItem], prefs: VaultPrefs, now: Date = Date()) -> [KeyItem] {
        let needle = text.trimmingCharacters(in: .whitespaces).lowercased()
        return items.filter { item in
            if !providers.isEmpty, !providers.contains(item.provider) { return false }
            if !tags.isEmpty, tags.isDisjoint(with: item.tags) { return false }
            if !statuses.isEmpty, statuses.isDisjoint(with: item.statuses(prefs, now: now)) { return false }
            if let family, !item.models.contains(where: { ModelFamily.of($0)?.id == family }) { return false }
            if needle.isEmpty { return true }
            return item.label.lowercased().contains(needle)
                || item.displayName.lowercased().contains(needle)
                || item.providerTitle.lowercased().contains(needle)
                || item.baseURL.lowercased().contains(needle)
                || item.note.lowercased().contains(needle)
                || item.tags.contains { $0.lowercased().contains(needle) }
                || item.models.contains { $0.lowercased().contains(needle) }
        }
    }
}

enum KeyOrder {
    /// Lines in use first, then healthy keys, then by name: the order a person scans for "what do I use".
    static func sorted(_ items: [KeyItem]) -> [KeyItem] {
        func rank(_ item: KeyItem) -> Int {
            if item.inUse.any { return 0 }
            if item.kind == .account { return 4 }
            if item.missingURL || item.isBroken { return 3 }
            return item.isUsable ? 1 : 2
        }
        return items.sorted {
            let (a, b) = (rank($0), rank($1))
            return a != b ? a < b : $0.label.localizedStandardCompare($1.label) == .orderedAscending
        }
    }
}

enum Ago {
    static func text(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "从未" }
        let seconds = now.timeIntervalSince(date)
        if seconds < -300 { return "设备时间不一致" }
        if seconds < 90 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) 小时前" }
        if seconds < 86_400 * 60 { return "\(Int(seconds / 86_400)) 天前" }
        return "\(Int(seconds / (86_400 * 30))) 个月前"
    }
}


struct BenchTarget: Identifiable, Hashable {
    let key: String
    let name: String
    var id: String { key + "/" + name }
}

enum Bench {
    static let question = "Reply only with the integer: (17*9-13)/20."
    // What the screens state and what is sent are the same numbers.
    static let testCap = 512
    static let customCap = 1024
    /// Mirrors the Mac's probe: at most this many models, each asked once, each capped at testCap.
    static let probeModels = 6
    /// Fingerprinting limits for one key, the same on the Mac: models, and requests (two per model) per day.
    static let fingerprintModels = 6
    static let fingerprintRequests = 30
    /// The models one tap may still send today.
    static func fingerprintJobs(_ names: [String], used: KeyItem.FingerprintDay?) -> [String] {
        var asked = Set(used?.models ?? [])
        var requests = used?.requests ?? 0
        var jobs: [String] = []
        for name in names where jobs.count < fingerprintModels && requests + 2 <= fingerprintRequests {
            guard asked.contains(name) || asked.count < fingerprintModels else { continue }
            asked.insert(name)
            jobs.append(name)
            requests += 2
        }
        return jobs
    }
    static func cap(for prompt: String) -> Int { prompt == question ? testCap : customCap }
    /// Listed chat models, plus any the key really answered for even if the site does not list it.
    static func offers(_ item: KeyItem, _ name: String) -> Bool {
        chats(item).contains(name) || item.usable?.models.contains { $0.name == name } == true
    }
    static func chats(_ item: KeyItem) -> [String] {
        item.models.filter {
            $0.range(of: "audio|embedding|image|tts|whisper|moderation|realtime|video|transcri|rerank|research|dall-e|sora|imagen|veo-|music|speech",
                     options: [.regularExpression, .caseInsensitive]) == nil
        }
    }
    /// Select from the chosen relay's catalog only. One highest advertised version
    /// per line, not an alias expansion or a claim about market price.
    static func flagships(_ item: KeyItem) -> [String] {
        guard item.isRelay && item.testable else { return [] }
        let patterns = [
            #"^gpt-(?:[5-9]|[1-9]\d+)(?:[.-]\d+)*(?:-pro|-chat|-codex)?$"#,
            #"^claude-(?:\d+(?:[.-]\d+)*-)?opus(?:[.-]\d+)*$"#,
            #"^gemini-(?:\d+(?:[.-]\d+)*-)?pro$"#,
            #"^deepseek-(?:v[4-9][\d.]*-)?pro$"#,
            #"^glm-(?:[5-9][\d.]*|4\.[5-9]\d*)(?:-plus|-pro)?$"#,
            #"^qwen[\d.]*-max$"#,
            #"^kimi-k[2-9][\d.]*(?:-thinking)?$"#
        ]
        var selected: [Int: ([Int], String)] = [:]
        for original in chats(item) {
            let id = String(original.lowercased().split(separator: "/").last ?? "")
                .replacingOccurrences(of: #"(-(?:preview|latest|thinking|\d{4}-?\d{2}-?\d{2}|\d{2}-\d{2}))+$"#,
                                      with: "", options: .regularExpression)
            guard let line = patterns.firstIndex(where: { id.range(of: $0, options: .regularExpression) != nil }) else { continue }
            var rank = id.split(whereSeparator: { !$0.isNumber }).prefix(4).compactMap { Int($0) }
            while rank.count < 4 { rank.append(0) }
            rank.append(id.contains("-pro") ? 2 : id.hasSuffix("-codex") || id.hasSuffix("-chat") ? 0 : 1)
            if let old = selected[line] {
                if rank.lexicographicallyPrecedes(old.0) || (rank == old.0 && old.1.count <= original.count) { continue }
            }
            selected[line] = (rank, original)
        }
        return patterns.indices.compactMap { selected[$0]?.1 }
    }

    static func plan(_ items: [KeyItem], only: String?, limit: Int) -> [BenchTarget] {
        var jobs = [BenchTarget]()
        for item in items where item.testable && item.isKey && !item.missingURL && (only == nil || item.id == only) {
            let names = chats(item)
            let cheap = names.first { $0.range(of: "mini|haiku|nano|flash|lite", options: [.regularExpression,.caseInsensitive]) != nil }
            let preferred = cheap ?? names.first
            let best = item.bestModel  // what really answered beats what merely sounds cheap
            let chosen = only == nil ? [best ?? preferred].compactMap { $0 }
                : (best.map { [$0] } ?? []) + names.filter { $0 != best }
            jobs += chosen.map { BenchTarget(key: item.id, name: $0) }
        }
        let latest = Dictionary(grouping: items.flatMap { item in
            item.runs.filter { $0.kind == "short" }.map { (BenchTarget(key: item.id, name: $0.model), $0.date) }
        }, by: { $0.0 }).mapValues { $0.map { $0.1 }.max() ?? .distantPast }
        return Array(jobs.sorted { (latest[$0] ?? .distantPast) < (latest[$1] ?? .distantPast) }
            .prefix(max(0,min(12,limit))))
    }

    static func wave(_ pending: [BenchTarget], lanes: Int) -> [BenchTarget] {
        var seen = Set<String>()
        return Array(pending.filter { seen.insert($0.key).inserted }.prefix(min(3,max(1,lanes))))
    }

    static func cost(_ r: TestResult, input: Double, output: Double) -> Double? {
        guard let i = r.inputTokens, let o = r.outputTokens, i >= 0, o >= 0,
              input.isFinite, output.isFinite, input >= 0, output >= 0 else { return nil }
        let total = (Double(i) * input + Double(o) * output) / 1_000_000
        return total.isFinite ? total : nil
    }
}

struct BenchLine: Identifiable {
    let item: KeyItem
    let name: String
    let points: [RunPoint]
    let samples: [RunPoint]
    let verdict: String
    let reason: String
    let median: Int?
    let percent: Int
    let score: Int
    let eligible: Bool
    var id: String { BenchTarget(key: item.id, name: name).id }

    init(item: KeyItem, name: String, now: Date = Date()) {
        self.item = item
        self.name = name
        let fp = item.fingerprint(name)
        var all = item.runs.filter { $0.model == name }
        if let fp, !all.contains(where: { $0.kind == "probe" && $0.at == fp.checked_at }) {
            all.append(RunPoint(at: fp.checked_at, model: name, kind: "probe", ok: fp.verdict != "unavailable",
                                verdict: fp.verdict, reason: fp.summary, latency_ms: fp.latency_ms, first_ms: fp.first_ms))
            all.sort { $0.date < $1.date }
        }
        points = all
        var fresh = all.filter { (-60...604800).contains(now.timeIntervalSince($0.date)) }
        let p = item.probe
        if p.model == name, let at = p.checkedAt, (-60...604800).contains(now.timeIntervalSince(at)),
           !fresh.contains(where: { $0.kind == "probe" && $0.date >= at }) {
            fresh.insert(RunPoint(at: Wire.string(at) ?? "", model: name, kind: "probe",
                                  ok: true, verdict: p.verdict, reason: p.summary), at: 0)
        }
        let shorts = Array(fresh.filter { $0.kind == "short" }.suffix(10))
        let measured = fresh.filter { $0.kind == "probe" && $0.latency_ms != nil && fp != nil }
        let recent = !shorts.isEmpty ? shorts : !measured.isEmpty ? Array(measured.suffix(10)) :
            Array(fresh.filter { $0.kind == "single" }.suffix(10))
        samples = recent
        let ok = recent.filter(\.ok)
        let times = ok.compactMap(\.latency_ms).sorted()
        let mid = times.count / 2
        let ms = times.isEmpty ? nil : (times[(times.count-1)/2] + times[mid]) / 2
        median = ms
        let rate = Double(ok.count) / Double(max(1,recent.count))
        percent = Int((100 * rate).rounded())
        // A good one-question result never clears a stronger adverse finding.
        let full = fresh.last { $0.kind == "probe" && ["match","suspect","swapped"].contains($0.verdict) }
        let risk = fresh.last { ["suspect","swapped"].contains($0.verdict) }
        let evidence: RunPoint?
        if let risk, full == nil || risk.date >= (full?.date ?? .distantPast) { evidence = risk }
        else { evidence = full ?? fresh.last { $0.kind == "short" && $0.ok } }
        let current = fp?.date.map { (-60...604800).contains(now.timeIntervalSince($0)) } ?? false
        let auth = item.authorization
        let denied = auth?.verdict == "invalid" || (auth?.verdict == "denied" && auth?.model == name)
        let flag = denied ? "unavailable" : fp?.verdict ?? (item.isRelay ? "insufficient" : evidence?.verdict ?? "insufficient")
        verdict = flag
        let unavailable = item.unavailableReason(now: now)
        if let unavailable { reason = unavailable }
        else if denied { reason = auth?.summary ?? "验权失败" }
        else if let fp, fp.risk || fp.verdict != "match" { reason = fp.summary }
        else if item.isRelay && !current { reason = "近 7 天没核对过模型身份，请重新核对" }
        else if let last = fresh.last(where: { $0.kind != "probe" || fp != nil }), !last.ok {
            reason = last.reason
        } else if rate < 0.8 && !recent.isEmpty {
            reason = "成功率不足 80% · " + (evidence?.reason ?? "")
        } else { reason = fp?.summary ?? evidence?.reason ?? "需要短题测速或核对模型身份" }
        let quality = flag == "match" ? (full == nil && fp == nil ? 12.0 : 20.0) : 0
        let speed = 30 * max(0, 1 - Double(ms ?? 3000) / 3000)
        score = Int((50 * rate + speed + quality).rounded())
        let latest = fresh.last(where: { $0.kind != "probe" || fp != nil })
        eligible = flag == "match" && (item.isRelay ? current : !shorts.isEmpty) && recent.last?.ok == true &&
            latest?.ok == true && rate >= 0.8 && ms != nil &&
            unavailable == nil &&
            (item.models.isEmpty || item.models.contains(name))
    }

    static func ranked(_ items: [KeyItem]) -> [BenchLine] {
        items.filter(\.testable).flatMap { item in
            Set(item.runs.map(\.model) + item.fingerprints.map(\.model)).map { BenchLine(item: item, name: $0) }
        }.sorted {
            if $0.eligible != $1.eligible { return $0.eligible }
            return $0.score != $1.score ? $0.score > $1.score : $0.id < $1.id
        }
    }
}

enum QuotaFormat {
    static func change(_ value: Double, unit: String?) -> String {
        let text = amount(value, unit: unit)
        return unit == "%" ? String(text.dropLast()) + " 个百分点" : text
    }
    static func amount(_ value: Double, unit: String?) -> String {
        guard value.isFinite else { return "—" }
        let small = value != 0 && abs(value) < 0.000000001
        let number = small ? String(format: "%.3g", value) : value.formatted(.number.precision(.fractionLength(2...9)))
        let count = small ? number : value.formatted(.number.precision(.fractionLength(0...4)))
        // Money reads in cents; only sub-cent amounts keep their digits.
        let money = abs(value) >= 0.01 ? value.formatted(.number.precision(.fractionLength(2))) : number
        switch unit?.uppercased() {
        case "USD": return "$" + money
        case "CNY": return "¥" + money
        case "%": return count + "%"
        case "TOKEN", "TOKENS": return count + " token"
        case "次", "积分": return count + " " + (unit ?? "")
        case .some(let code) where !code.isEmpty: return number + " " + (unit ?? code)
        default: return number
        }
    }
}


/// The home screen: what works right now, what does not and why.
enum HomeBoard {
    struct Line: Identifiable, Hashable {
        let item: KeyItem
        let model: KeyItem.Usable.Model?
        var id: String { item.id }
    }
    /// Keys of one site, fastest first.
    struct Site: Identifiable, Hashable {
        let id: String
        let lines: [Line]
    }

    /// Working keys, fastest first. With a family, only keys that really answered for it.
    static func working(_ items: [KeyItem], family: String? = nil) -> [Line] {
        items.compactMap { item -> Line? in
            guard item.isKey, !item.isDirect, let usable = item.usable, usable.ok else { return nil }
            let models = usable.models.filter { family == nil || familyID($0.name) == family }
            guard let best = representative(models, stability: item.stability) else { return nil }
            return Line(item: item, model: best)
        }.sorted {
            // Lines that hold up come before fast lines that drop.
            (steadiness($0, family: family), $0.model?.speed ?? .max, $0.item.label, $0.item.maskedKey)
                < (steadiness($1, family: family), $1.model?.speed ?? .max, $1.item.label, $1.item.maskedKey)
        }
    }

    /// With a family, that model's own record counts; otherwise the key's overall verdict.
    static func steadiness(_ line: Line, family: String?) -> Int {
        if family != nil, let tried = line.item.stability?.models.first(where: { $0.name == line.model?.name }) {
            return Steady.rank(tried.grade)
        }
        guard let overall = line.item.stability else { return Steady.untested }
        return overall.rank
    }

    static func broken(_ items: [KeyItem]) -> [Line] {
        items.filter { $0.isKey && !$0.isDirect && $0.usable?.ok == false }
            .sorted { ($0.usable?.title ?? "", $0.hostText, $0.maskedKey) < ($1.usable?.title ?? "", $1.hostText, $1.maskedKey) }
            .map { Line(item: $0, model: nil) }
    }

    static func untested(_ items: [KeyItem]) -> [KeyItem] {
        items.filter { $0.isKey && !$0.isDirect && $0.usable == nil }
    }

    /// Group by site while keeping the order: a site sits where its first line sits.
    static func sites(_ lines: [Line]) -> [Site] {
        var order: [String] = []
        var groups: [String: [Line]] = [:]
        for line in lines {
            let host = line.item.missingURL ? line.item.id : line.item.hostText
            if groups[host] == nil { order.append(host) }
            groups[host, default: []].append(line)
        }
        return order.map { Site(id: $0, lines: groups[$0] ?? []) }
    }

    /// The fastest well-known model; a site's own oddly named one only when there is nothing else.
    static func representative(_ models: [KeyItem.Usable.Model],
                               stability: KeyItem.Stability? = nil) -> KeyItem.Usable.Model? {
        let known = models.filter { ModelFamily.of($0.name) != nil }
        func rank(_ name: String) -> Int { Steady.rank(stability?.models.first { $0.name == name }?.grade) }
        return (known.isEmpty ? models : known).min {
            (rank($0.name), $0.speed ?? .max, $0.name) < (rank($1.name), $1.speed ?? .max, $1.name)
        }
    }

    /// A filter for a family no key answers for any more falls back to "all".
    static func activeFamily(_ selected: String?, _ items: [KeyItem]) -> String? {
        families(items).contains { $0.id == selected } ? selected : nil
    }

    static func familyID(_ model: String) -> String { ModelFamily.of(model)?.id ?? "other" }

    /// Official lines: every one of them, never judged by speed. Money first, trouble last.
    /// With a family, those that offer it and whose key still works.
    static func direct(_ items: [KeyItem], family: String? = nil) -> [Line] {
        items.compactMap { item -> Line? in
            guard item.isDirect else { return nil }
            guard let family else { return Line(item: item, model: nil) }
            guard item.directState != .dead, let name = item.offered.first(where: { familyID($0) == family }) else { return nil }
            return Line(item: item, model: KeyItem.Usable.Model(name: name))
        }.sorted {
            let a = $0.item, b = $1.item
            return (a.directState.rank, balance(a) == nil ? 1 : 0, -(a.quota.remaining ?? 0), a.displayName, a.maskedKey)
                < (b.directState.rank, balance(b) == nil ? 1 : 0, -(b.quota.remaining ?? 0), b.displayName, b.maskedKey)
        }
    }

    /// Money across official accounts, per currency. Totals only cover accounts that report one.
    struct Money: Equatable { var remaining: String?; var used: String?; var total: String? }
    static func money(_ items: [KeyItem], unit: String) -> Money {
        let accounts = items.filter { $0.isDirect && !$0.isExtraCopy && $0.directState != .dead
            && $0.quota.isAvailable && !$0.quota.stale && $0.quota.unit == unit }
        func sum(_ values: [Double]) -> String? {
            values.isEmpty ? nil : QuotaFormat.amount(values.reduce(0, +), unit: unit)
        }
        // "已用 / 总额" must describe the same accounts, or the pair misleads.
        let capped = accounts.filter { $0.quota.total != nil }
        let spent = capped.isEmpty ? accounts.compactMap(\.quota.used).filter { $0 > 0 } : capped.compactMap(\.quota.used)
        return Money(remaining: sum(accounts.filter { !$0.quota.unlimited }.compactMap(\.quota.remaining)),
                     used: sum(spent), total: sum(capped.compactMap(\.quota.total)))
    }

    /// Chips: relays count only what really answered; official lines count what they offer.
    static func families(_ items: [KeyItem]) -> [(id: String, title: String, keys: Int)] {
        var counts: [String: Int] = [:]
        var titles: [String: String] = ["other": "其他"]
        for item in items where item.isKey {
            let names: [String]
            if item.isDirect { names = item.directState == .dead ? [] : item.offered }
            else { names = item.usable?.ok == true ? item.usable?.models.map(\.name) ?? [] : [] }
            var seen: Set<String> = []
            for name in names {
                let family = ModelFamily.of(name)
                seen.insert(family?.id ?? "other")
                if let family { titles[family.id] = family.title }
            }
            for id in seen { counts[id, default: 0] += 1 }
        }
        let order = ["claude", "gpt", "gemini", "glm", "deepseek", "qwen", "kimi", "grok", "doubao", "minimax", "llama", "mistral", "sonar", "other"]
        return order.compactMap { id in counts[id].map { (id, titles[id] ?? id, $0) } }
    }

    /// "0.24 秒"; nothing when never timed.
    static func seconds(_ ms: Int?) -> String {
        guard let ms else { return "" }
        return (Double(ms) / 1000).formatted(.number.precision(.fractionLength(ms < 995 ? 2 : 1))) + " 秒"
    }

    /// A balance only when there is a real number to show.
    static func balance(_ item: KeyItem) -> String? {
        let q = item.quota
        guard q.isAvailable, !q.stale, !q.unlimited, let left = q.remaining else { return nil }
        return left < 0 ? "欠费 " + QuotaFormat.amount(-left, unit: q.unit) : QuotaFormat.amount(left, unit: q.unit)
    }
}

extension KeyItem {
    /// A real doubt about the model's identity. A check that never connected is not one.
    var isDoubtful: Bool {
        isSuspicious && (risks.isEmpty || risks.contains { $0.verdict != "unavailable" })
    }

    /// The model to test or copy by default: the fastest that really answered.
    var bestModel: String? {
        usable.flatMap { HomeBoard.representative($0.models)?.name }
    }
}

/// Which vendor's icon stands for a row. Appearance only.
enum Brand {
    private static let hosts: [(String, String)] = [
        ("openai.com", "openai"), ("anthropic.com", "claude"), ("googleapis.com", "gemini"), ("deepseek.com", "deepseek"),
        ("bigmodel.cn", "zhipu"), ("z.ai", "zhipu"), ("moonshot.cn", "kimi"), ("moonshot.ai", "kimi"), ("kimi.com", "kimi"),
        ("kimi.ai", "kimi"), ("aliyuncs.com", "bailian"), ("volces.com", "doubao"), ("volcengineapi.com", "doubao"),
        ("x.ai", "grok"), ("mistral.ai", "mistral"), ("perplexity.ai", "perplexity"), ("hunyuan.cloud.tencent.com", "hunyuan"),
        ("tencent.com", "hunyuan"), ("minimaxi.com", "minimax"), ("minimax.io", "minimax"), ("nvidia.com", "nvidia"),
        ("openrouter.ai", "openrouter"), ("intern-ai.org.cn", "internlm"),
    ]
    private static let models: [(String, [String])] = [
        ("claude", ["claude"]), ("openai", ["gpt", "chatgpt", "codex", "o1-", "o3", "o4-"]), ("gemini", ["gemini", "gemma"]),
        ("deepseek", ["deepseek"]), ("zhipu", ["glm", "chatglm"]), ("qwen", ["qwen", "qwq", "tongyi"]),
        ("kimi", ["kimi", "moonshot"]), ("grok", ["grok"]), ("doubao", ["doubao"]), ("minimax", ["minimax", "abab"]),
        ("meta", ["llama"]), ("mistral", ["mistral", "mixtral", "codestral", "pixtral"]), ("hunyuan", ["hunyuan"]),
        ("nvidia", ["nemotron"]), ("perplexity", ["sonar"]), ("internlm", ["intern", "sage"]),
    ]

    static func of(host: String) -> String? {
        let host = host.lowercased()
        return hosts.first { host == $0.0 || host.hasSuffix("." + $0.0) }?.1
    }

    static func of(model: String) -> String? {
        let leaf: String = model.lowercased().components(separatedBy: "/").last ?? ""
        for (brand, prefixes) in models {
            for prefix in prefixes where leaf.hasPrefix(prefix) { return brand }
        }
        return nil
    }

    /// The vendor's own site wins; a relay is shown by the model the row is about.
    static func pick(_ item: KeyItem, model: String? = nil) -> String? {
        if let vendor = of(host: item.hostText) { return vendor }
        if let name = model ?? item.bestModel, let brand = of(model: name) { return brand }
        let listed = Set(item.models.compactMap { of(model: $0) })
        return models.map(\.0).first { listed.contains($0) }
    }

    /// Icon for a model-family filter chip.
    static func of(family id: String) -> String? { families[id] }

    private static let families: [String: String] = [
        "claude": "claude", "gpt": "openai", "gemini": "gemini", "glm": "zhipu", "deepseek": "deepseek", "qwen": "qwen",
        "kimi": "kimi", "grok": "grok", "doubao": "doubao", "minimax": "minimax", "llama": "meta", "mistral": "mistral",
        "sonar": "perplexity",
    ]

    /// Letter for a site with no known vendor: the first letter of its own name.
    static func letter(host: String) -> String {
        var parts = host.split(separator: ".").map(String.init)
        while parts.count > 2, ["api", "www", "llm", "sub", "sub2", "new-api"].contains(parts[0]) { parts.removeFirst() }
        return String(parts.first?.first ?? "•").uppercased()
    }
}

/// Official vendor or somebody's relay, and a short name for either. Decided by domain alone:
/// only the listed domains are official, so a newly imported relay sorts itself.
enum Station {
    /// domain (itself and its subdomains) -> the name shown
    private static let official: [(String, String)] = [
        ("openai.com", "OpenAI 官方"), ("anthropic.com", "Anthropic 官方"), ("deepseek.com", "DeepSeek 官方"),
        ("bigmodel.cn", "智谱 官方"), ("z.ai", "智谱 官方"), ("dashscope.aliyuncs.com", "阿里百炼"),
        ("dashscope-intl.aliyuncs.com", "阿里百炼"), ("dashscope-us.aliyuncs.com", "阿里百炼"), ("maas.aliyuncs.com", "阿里百炼"),
        ("volces.com", "字节方舟"), ("volcengineapi.com", "字节方舟"), ("intern-ai.org.cn", "书生"),
        ("perplexity.ai", "Perplexity"), ("groq.com", "Groq"), ("openrouter.ai", "OpenRouter"),
        ("generativelanguage.googleapis.com", "Google Gemini"), ("moonshot.cn", "Kimi 官方"), ("moonshot.ai", "Kimi 官方"),
        ("kimi.com", "Kimi 官方"), ("kimi.ai", "Kimi 官方"), ("minimaxi.com", "MiniMax 官方"), ("minimax.io", "MiniMax 官方"),
        ("minimax.chat", "MiniMax 官方"), ("x.ai", "xAI 官方"), ("mistral.ai", "Mistral 官方"), ("siliconflow.cn", "硅基流动"),
        ("siliconflow.com", "硅基流动"), ("qianfan.baidubce.com", "百度千帆"), ("aip.baidubce.com", "百度千帆"),
        ("xf-yun.com", "讯飞星火"), ("hunyuan.cloud.tencent.com", "腾讯混元"), ("tokenhub.tencent.com", "腾讯混元"),
        ("integrate.api.nvidia.com", "NVIDIA"),
    ]
    /// Host prefixes that say nothing about whose site it is.
    private static let noise: Set<String> = ["www", "api", "llm", "sub", "sub2", "new-api", "newapi", "gateway", "openai"]

    static func vendor(host: String) -> String? {
        let host = host.lowercased()
        return official.first { host == $0.0 || host.hasSuffix("." + $0.0) }?.1
    }

    static func isOfficial(host: String) -> Bool { vendor(host: host) != nil }

    /// The vendor name, or the relay name derived from its domain.
    static func name(host: String) -> String {
        if let vendor = vendor(host: host) { return vendor }
        var parts = host.lowercased().split(separator: ".").map(String.init)
        if parts.allSatisfy({ Int($0) != nil }) { return host }
        while parts.count > 2, noise.contains(parts[0]) { parts.removeFirst() }
        guard parts.count >= 2 else { return host }
        parts.removeLast()
        if parts.count >= 2, ["com", "net", "org", "co"].contains(parts[parts.count - 1]) { parts.removeLast() }
        return parts.last ?? host
    }
}

extension KeyItem {
    var isOfficialSite: Bool { Station.isOfficial(host: hostText) }
    var isRouter: Bool { hostText.hasSuffix("openrouter.ai") }
    /// An official line with an address. It is shown by its money, never speed tested.
    var isDirect: Bool { isKey && !baseURL.isEmpty && isOfficialSite }

    enum DirectState: Equatable {
        case fine, topUp, dead
        var rank: Int { self == .fine ? 0 : self == .topUp ? 1 : 2 }
    }
    /// Official lines are trusted until the vendor refuses the key or the account is empty.
    var directState: DirectState {
        let answered = quota.isAvailable && !quota.stale  // a balance that reads proves the key
        if !answered && (health.state == "error" || ["revoked", "paused", "paused_resume", "key_invalid"].contains(usable?.cause ?? "")) {
            return .dead
        }
        if quota.exhausted || !answered && ["arrears", "quota_used"].contains(usable?.cause ?? "") { return .topUp }
        return .fine
    }
    /// What the line says about money when there is no number to show.
    var directNote: String {
        switch directState {
        case .dead: return "Key 失效，建议换"
        case .topUp where !quota.isAvailable: return "账户欠费，需充值后再看"
        default: break
        }
        if quota.state == "unchecked" { return "还没查余额" }
        let title = quota.display.isEmpty ? "查不到余额" : quota.display
        return title + " · 需上官网查"
    }
    /// Model names this line is known to offer.
    var offered: [String] {
        var seen = Set<String>()
        return ((usable?.models ?? []).map(\.name) + (usable?.history ?? []).map(\.name) + models).filter { seen.insert($0).inserted }
    }
    /// The last four, which is all a screen needs to tell two keys of one site apart.
    var tail: String { String(maskedKey.suffix(4)) }
    /// The clean name every screen uses. A key without an address keeps the label it came with.
    var displayName: String {
        guard isKey, !baseURL.isEmpty else { return label }
        return Station.name(host: hostText)
    }
}

/// What a copy button puts on the clipboard: always the full text, never a masked one.
enum Clip {
    enum Kind: Equatable { case plain, key, secret }
    /// Keys: long enough to paste on another device. Passwords and recovery codes: this phone, briefly.
    static func policy(_ kind: Kind, keysStayHere: Bool) -> (lifetime: TimeInterval, localOnly: Bool) {
        switch kind {
        case .plain: (600, false)
        case .key: (600, keysStayHere)
        case .secret: (120, true)
        }
    }
    static func key(_ revealed: RevealedKey) -> String { revealed.apiKey }

    /// The "configuration" is just the two things to paste elsewhere: the address, then the key.
    static func config(_ revealed: RevealedKey) -> String? {
        revealed.baseURL.isEmpty ? nil : revealed.baseURL + "\n" + revealed.apiKey
    }
}

/// How a repeated test reads. Lower ranks sort first; never tested sits between good and bad.
enum Steady {
    static let runs = 5  // mirrors the Mac: requests per model per test
    static let untested = 2
    static func rank(_ grade: String?) -> Int {
        switch grade {
        case "stable": 0
        case "mostly": 1
        case "limited", "flaky": 3
        case "down": 4
        default: untested
        }
    }
    /// "稳定 15/15 · 2 个模型受限"
    static func line(_ s: KeyItem.Stability) -> String {
        var parts = [s.sent > 0 ? "\(s.title) \(s.ok)/\(s.sent)" : s.title]
        if s.breaks > 0 { parts.append("中途断 \(s.breaks) 次") }
        if s.blocked > 0 { parts.append("\(s.blocked) 个模型受限") }
        return parts.joined(separator: " · ")
    }
    static let sizeWarning = "一次发太多内容会被拒：长对话、多图请换一家或开新对话"
    /// What one tap will spend, said before it is spent.
    static func cost(_ plan: [String]) -> String {
        "会挑 \(plan.count) 个模型，每个连着问 \(runs) 次很短的话，一共最多 \(plan.count * runs) 次，会花一点钱。"
    }
}

/// Everyday words for what the Mac reports. Applied where its text is read, so no screen shows jargon.
enum Plain {
    private static let words: [(String, String)] = [
        ("站点上游欠费", "站点那边欠费"), ("上游限流", "人太多要排队"), ("限流频繁", "人太多要排队"), ("限流中", "人太多要排队"),
        ("限流", "排队"), ("上游账户", "站点那边的账户"), ("上游", "站点那边"), ("首字", "反应"),
        ("请求太大", "一次发太多内容会被拒"), ("对单次请求大小有限制", "一次发太多内容会被拒"), ("当前地区不可用", "这个地区用不了"),
        ("HTTP 429", "人太多"), ("HTTP 413", "内容太多"), ("（413）", ""), ("输出 token", "字"), ("token", "字"),
    ]
    static func text(_ raw: String) -> String {
        words.reduce(raw) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }
}

/// The home screen for someone who only wants to know: which one now, how much money, what needs doing.
enum Simple {
    enum Light: Int, Comparable {
        case green, yellow, red
        static func < (a: Light, b: Light) -> Bool { a.rawValue < b.rawValue }
        var label: String { self == .green ? "好用" : self == .yellow ? "凑合" : "别用" }
    }
    struct Verdict: Equatable { var light: Light; var why: String }

    /// Speed, steadiness, queueing, size limits and doubts folded into one light for a relay key.
    static func verdict(_ item: KeyItem) -> Verdict {
        if item.missingURL { return Verdict(light: .red, why: "缺网址") }
        if item.isBroken && item.usable == nil { return Verdict(light: .red, why: "用不了") }
        guard let usable = item.usable else { return Verdict(light: .yellow, why: "还没测过") }
        if !usable.ok { return Verdict(light: .red, why: trouble(item)) }
        let held = item.stability
        if held?.grade == "down" { return Verdict(light: .red, why: "老是连不上") }
        if item.sizeLimit != nil { return Verdict(light: .yellow, why: "一次发太多会被拒") }
        if item.isDoubtful { return Verdict(light: .yellow, why: "模型可能被换过") }
        switch held?.grade {
        case "flaky": return Verdict(light: .yellow, why: "容易断")
        case "limited": return Verdict(light: .yellow, why: "人多要排队")
        case nil, "unknown", "blocked": return Verdict(light: .yellow, why: "还没测稳不稳")
        default: break
        }
        let speed = HomeBoard.representative(usable.models, stability: held)?.speed
        if let speed, speed > 3000 { return Verdict(light: .yellow, why: "反应慢") }
        return Verdict(light: .green, why: (speed ?? .max) < 1000 ? "反应快" : "")
    }

    /// One sentence on what to do about a key that cannot be used.
    static func trouble(_ item: KeyItem) -> String {
        if item.missingURL { return "缺网址，点「修改」补上" }
        if item.isDirect && item.directState == .dead { return "key 失效，换一把" }
        if item.isDirect && item.directState == .topUp { return "欠费了，充值" }
        switch item.usable?.cause ?? "" {
        case "revoked", "key_invalid": return "key 失效，换一把"
        case "group_revoked": return "分组权限受限"
        case "arrears": return "欠费了，充值"
        case "quota_used": return "可用额度不足"
        case "rate_limited", "timeout", "server", "network": return "等一会儿就好"
        case "region": return "这个地区用不了"
        case "upstream_broke": return "站点那边欠费，等一等"
        default: return item.stability?.grade == "down" ? "老是连不上，换一家" : "用不了，点开看原因"
        }
    }

    enum Want: String, CaseIterable, Identifiable {
        case all, claude, gpt, domestic
        var id: String { rawValue }
        var title: String { self == .all ? "都行" : self == .claude ? "Claude" : self == .gpt ? "GPT" : "国产" }
        func matches(_ model: String) -> Bool {
            let family = ModelFamily.of(model)?.id
            switch self {
            case .all: return true
            case .claude: return family == "claude"
            case .gpt: return family == "gpt"
            case .domestic: return ["glm", "deepseek", "qwen", "kimi", "doubao", "minimax"].contains(family ?? "")
            }
        }
    }

    /// The model this key would be recommended for, or nil if it should not be.
    /// What this key has of the wanted family, leaving out what is known to be failing.
    static func wanted(_ item: KeyItem, _ want: Want) -> [String] {
        let held = item.stability?.models ?? []
        let failed = Set((item.usable?.failed ?? []).map(\.name))
        return item.onOffer.filter { name in
            Standard.isChat(name) && want.matches(name) && !failed.contains(name)
                && !held.contains { $0.name == name && ["blocked", "flaky", "limited", "down"].contains($0.grade) }
        }
    }

    /// True when all it has of the wanted family is old.
    static func onlyOld(_ item: KeyItem, _ want: Want) -> Bool {
        let names = wanted(item, want)
        return !names.isEmpty && names.allSatisfy(Standard.isOld)
    }

    /// Why a row in a menu is not simply good to take.
    static func note(_ item: KeyItem, _ want: Want) -> String? {
        if item.state.tag == "待复查" { return item.state.why }
        if !item.state.usable { return item.state.word }
        return want != .all && onlyOld(item, want) ? "只有旧 " + want.title : nil
    }

    private static func offer(_ item: KeyItem, _ want: Want) -> (model: String, tier: Int)? {
        let names = wanted(item, want)
        // Its newest first, so the model named is never an old one while a current one is there.
        let pick = names.first { Standard.era($0) == .current } ?? names.first { !Standard.isOld($0) } ?? names.first
        if item.isDirect {
            guard item.directState == .fine else { return nil }
            let money = item.quota.isAvailable && !item.quota.unlimited ? item.quota.remaining : nil
            if let money, money <= 0 { return nil }
            // A key proven only by its list has no model to name; it still serves "anything".
            guard let model = pick ?? (item.onOffer.isEmpty && want == .all ? "" : nil) else { return nil }
            // A vendor's own service first; the aggregator ranks with good relays, its reach depends on region.
            let aggregator = item.hostText.hasSuffix("openrouter.ai")
            // Almost empty goes last: it may stop in the middle of a job.
            if item.state.tag == "快没钱" { return (model, 4) }
            return (model, money != nil || item.quota.unlimited ? (aggregator ? 1 : 0) : 2)
        }
        let light = verdict(item).light
        guard light != .red, item.usable?.ok == true else { return nil }
        let usable = (item.usable?.models ?? []).filter { names.contains($0.name) && !Standard.isOld($0.name) }
        guard let model = HomeBoard.representative(usable, stability: item.stability)?.name ?? pick else { return nil }
        return (model, light == .green ? 1 : 3)
    }

    /// Every key that works and serves what is wanted, best first. The home tile, its menu and the copy all use this.
    static func candidates(_ items: [KeyItem], want: Want) -> [KeyItem] {
        let keys = items.filter { $0.isKey && !$0.missingURL && !$0.isExtraCopy }
        let found = ranked(keys.filter { $0.state.usable }, want: want)
        // With a current model of that family to be had, a key that only has old ones is not offered.
        let fresh = found.filter { !onlyOld($0, want) }
        return fresh.isEmpty ? found : fresh
    }

    /// Only an explicit, current selection may promote a fallback to a copy target.
    static func backups(_ items: [KeyItem], want: Want) -> [KeyItem] {
        ranked(items.filter { $0.isKey && !$0.missingURL && !$0.isExtraCopy && $0.state.secondBest }, want: want)
    }

    private static func ranked(_ items: [KeyItem], want: Want) -> [KeyItem] {
        items.compactMap { item -> (KeyItem, Int, Int, Int)? in
            guard let pick = offer(item, want) else { return nil }
            let speed = item.usable?.models.first { $0.name == pick.model }?.speed ?? 0
            return (item, pick.tier, item.stability?.rank ?? Steady.untested, speed)
        }.sorted {
            // A free account cannot reach the premium models, so it waits behind the others.
            let a = $0.0.tier == .free ? 1 : 0, b = $1.0.tier == .free ? 1 : 0
            if a != b { return a < b }
            let x = ($0.1, $0.2, -($0.0.quota.remaining ?? 0), $0.3), y = ($1.1, $1.2, -($1.0.quota.remaining ?? 0), $1.3)
            if x != y { return x < y }
            return ($0.0.displayName, $0.0.maskedKey) < ($1.0.displayName, $1.0.maskedKey)
        }.map(\.0)
    }

    /// One per site, the best of each.
    static func recommend(_ items: [KeyItem], want: Want, limit: Int = 3) -> [KeyItem] {
        var seen = Set<String>()
        return Array(candidates(items, want: want).filter { seen.insert($0.hostText).inserted }.prefix(limit))
    }

    /// One line per site in the menu, the current site's being the current key itself, so its tick can't point elsewhere.
    static func providerRows(_ picks: [KeyItem], current: KeyItem?) -> [KeyItem] {
        picks.map { pick in pick.hostText == current?.hostText ? current ?? pick : pick }
    }

    /// What the tile shows and copies: the picked key while it still qualifies, else the best one, else nothing.
    static func choice(_ items: [KeyItem], want: Want, picked: String) -> KeyItem? {
        let all = candidates(items, want: want)
        return all.first { $0.id == picked } ?? all.first
    }

    /// A missing copy target with alternatives means "ask to switch", never silently replace a rejected key.
    static func interrupted(_ items: [KeyItem], want: Want, picked: String, held: String) -> KeyItem? {
        let id = picked.isEmpty ? held : picked
        guard let old = items.first(where: { $0.id == id }), !old.state.usable,
              old.state.tag != "过期", old.lastTry != nil || old.state.broken || old.state.kind == .limited,
              candidates(items, want: want).contains(where: { $0.id != id && $0.state.usable }) else { return nil }
        return old
    }

    static func shown(_ items: [KeyItem], want: Want, picked: String, held: String, backup: String = "") -> KeyItem? {
        if candidates(items, want: want).isEmpty {
            guard !backup.isEmpty else { return nil }
            return backups(items, want: want).first { $0.id == backup }
        }
        if interrupted(items, want: want, picked: picked, held: held) != nil { return nil }
        if let now = items.first(where: { $0.id == held }), !now.state.broken, picked.isEmpty || picked == held,
           want == .all || !wanted(now, want).isEmpty || now.state.tag == "过期" { return now }
        return choice(items, want: want, picked: picked)
    }

    static func untried(_ items: [KeyItem]) -> (stale: [KeyItem], never: [KeyItem], missed: [KeyItem]) {
        let open = items.filter { $0.isKey && !$0.missingURL && !$0.isExtraCopy && $0.state.kind == .unverified }
        return (open.filter { $0.state.tag == "过期" },
                open.filter { $0.state.tag != "过期" && $0.state.tag != "没验证通过" },
                open.filter { $0.state.tag == "没验证通过" })
    }

    /// Other keys of the same site that can be taken instead, proven ones first. A key that failed is left out.
    static func siblings(of item: KeyItem, in keys: [KeyItem]) -> [KeyItem] {
        keys.filter { $0.isKey && !$0.missingURL && $0.hostText == item.hostText && $0.id != item.id && !$0.state.broken }
            .sorted { ($0.state.kind.rawValue, -($0.money ?? 0), $0.maskedKey) < ($1.state.kind.rawValue, -($1.money ?? 0), $1.maskedKey) }
    }

    /// For a key that will not do: one more of the same site first, then one from somewhere else.
    static func alternatives(to item: KeyItem, in keys: [KeyItem]) -> (same: KeyItem?, other: KeyItem?) {
        let elsewhere = keys.filter { $0.hostText != item.hostText }
        let other = recommend(elsewhere, want: .all, limit: 1).first
            ?? elsewhere.first { $0.isKey && !$0.missingURL && $0.state.kind == .unverified }
        return (siblings(of: item, in: keys).first, other)
    }

    /// What a row or a menu calls one particular key: its own name if it has one, and the last four.
    static func named(_ item: KeyItem) -> String {
        let name = item.label.isEmpty || item.label == item.hostText ? item.displayName : item.label
        return name + " · 尾号 " + item.tail
    }

    /// One row per site; `best` stands for it.
    struct SiteRow: Identifiable, Equatable {
        let id: String
        let best: KeyItem
        let keys: [KeyItem]
    }

    private static func rows(_ items: [KeyItem], better: (KeyItem, KeyItem) -> Bool) -> [SiteRow] {
        Dictionary(grouping: items, by: \.hostText).compactMap { host, keys in
            let sorted = keys.sorted(by: better)
            return sorted.first.map { SiteRow(id: host, best: $0, keys: sorted) }
        }.sorted { better($0.best, $1.best) }
    }

    /// Vendors with at least one key that still works.
    static func vendors(_ items: [KeyItem]) -> [SiteRow] {
        func money(_ item: KeyItem) -> Double? { HomeBoard.balance(item) == nil ? nil : item.quota.remaining }
        return rows(items.filter { $0.isDirect && $0.directState == .fine }) {
            (money($0) == nil ? 1 : 0, -(money($0) ?? 0), $0.displayName, $0.maskedKey)
                < (money($1) == nil ? 1 : 0, -(money($1) ?? 0), $1.displayName, $1.maskedKey)
        }
    }

    /// Relays with at least one key worth trying.
    static func relays(_ items: [KeyItem]) -> [SiteRow] {
        rows(items.filter { $0.isKey && !$0.isDirect && !$0.missingURL && verdict($0).light != .red }) {
            let a = verdict($0).light, b = verdict($1).light
            return (a, $0.stability?.rank ?? Steady.untested, $0.bestSpeed, $0.displayName, $0.maskedKey)
                < (b, $1.stability?.rank ?? Steady.untested, $1.bestSpeed, $1.displayName, $1.maskedKey)
        }
    }

    /// Keys of one site with the same thing to do, as one line.
    struct Chore: Identifiable, Equatable {
        let id: String
        let what: String
        let keys: [KeyItem]
    }
    static func chores(_ items: [KeyItem]) -> [Chore] {
        var order: [String] = []
        var groups: [String: [KeyItem]] = [:]
        for item in todo(items) {
            let id = (item.missingURL ? "" : item.hostText) + "|" + trouble(item)
            if groups[id] == nil { order.append(id) }
            groups[id, default: []].append(item)
        }
        return order.compactMap { id in groups[id].map { Chore(id: id, what: trouble($0[0]), keys: $0) } }
    }

    /// Everything that wants the owner's attention.
    static func todo(_ items: [KeyItem]) -> [KeyItem] {
        items.filter { item in
            guard item.isKey else { return false }
            if item.missingURL { return true }
            return item.isDirect ? item.directState != .fine : verdict(item).light == .red
        }.sorted { (trouble($0), $0.displayName, $0.maskedKey) < (trouble($1), $1.displayName, $1.maskedKey) }
    }
}

extension KeyItem {
    var bestSpeed: Int { HomeBoard.representative(usable?.models ?? [], stability: stability)?.speed ?? .max }
}

/// Which keys share one wallet, and whose figures count.
enum Money {
    static let accountLine = "账户里剩的充值"
    static let groupTag = "同账号:"

    /// A stable identity: the owner's own mark, else the account the vendor names. Equal balances prove nothing.
    static func account(_ item: KeyItem) -> String? {
        if let tag = item.tags.first(where: { $0.hasPrefix(groupTag) }) { return "tag|" + tag }
        return item.quota.account.map { item.hostText + "|" + $0 }
    }

    static func counts(_ item: KeyItem) -> Bool {
        let q = item.quota
        return !item.isExtraCopy && !item.missingURL && q.isAvailable && !q.stale && !q.unlimited && q.remaining != nil
    }

    static func readAt(_ item: KeyItem) -> Date { item.quota.lastSuccessAt ?? item.quota.checkedAt ?? .distantPast }

    /// Nothing tells these two apart, so the total may hold the same money twice; say so.
    static func maybeShared(_ item: KeyItem, among keys: [KeyItem]) -> Bool {
        func unnamed(_ k: KeyItem) -> Bool { counts(k) && k.hasMoney && account(k) == nil }
        return unnamed(item) && keys.contains { $0.id != item.id && $0.hostText == item.hostText && unnamed($0) }
    }
}

/// What one free read may conclude: the same lists and the same order as `read_verdict` on the Mac.
/// Both are held to `mac-vault/tests/verdicts.json`.
enum ReadVerdict {
    enum Kind: String, Decodable { case ok, empty, dead, paused, arrears, limited, unconfirmed }
    struct Read: Equatable { var kind: Kind; var why: String }
    struct Rule: Decodable { let kind: Kind; let why: String; let codes: Set<String>; let match: String; let title: String? }
    struct Rules: Decodable {
        let fields, codes, success, good, account, negative: [String]
        let resume, noResume, deny, conflict, punctuation, otherUse, modelObject, referent, metadata, universal: String
        let neutralTails: [String]
        let rules, scopes: [Rule]
    }
    // Generated by mac-vault/tests/sync_verdicts.py. Never edit the JSON here.
    static let rawRules = ##"{"fields":["message","msg","detail","error_msg","error_description","status_msg","reason","error","description","details","error_message","messages","title"],"codes":["code","type","reason","status","status_code","error_code"],"success":["success","ok","isValid","valid","is_valid","authenticated"],"good":["success","ok","200","0","true"],"account":["usage"],"resume":"(?:请|可以|可|你能|您能)(?:自行|自己)?(?:登录|前往|到|在)?(?:站点)?(?:控制台|后台)(?:手动|重新)?(?:恢复|启用|激活)|\\b(?:you (?:can|may)|please) (?:reactivate|resume|re-?enable)\\b.{0,48}\\b(?:console|dashboard)\\b","rules":[{"kind":"unconfirmed","why":"site_error","codes":["500","502","503","504","server_error","service_unavailable"],"match":"maintenance|维护|升级中|正在升级|过载|繁忙|overload|service (?:is )?(?:busy|temporarily unavailable|unavailable|not available)|gateway|upstream|上游|proxy timeout|暂停服务|temporarily unavailable"},{"kind":"unconfirmed","why":"queued_out","codes":["429","rate_limit_exceeded","rate_limit_error","1302","1305"],"match":"rate[ _]limit|too many requests|限流|过于频繁|访问量过大"},{"kind":"limited","why":"quota_daily","codes":["daily_quota_exceeded","daily_limit_exceeded"],"match":"(?:daily|per day|today|今日|每天|当日|每日|今天|免费日).{0,18}(?:次数|额度|quota|limit|requests)|(?:次数|额度).{0,8}(?:当日|今日)|(?:per.day|daily).{0,12}(?:exhausted|exceeded)"},{"kind":"limited","why":"quota_model","codes":["model_quota_exceeded","model_quota_exhausted"],"match":"(?:model|模型).{0,14}(?:quota|额度|次数|限额)"},{"kind":"limited","why":"source","codes":["ip_not_allowed","unsupported_country","unsupported_country_region_territory","ip_restricted","region_disabled"],"match":"(?<![a-z])ip(?![a-z])|白名单|whitelist|country|region|territory|origin|来源|地区|区域|国家|风控|risk control|waf|cloudflare|captcha|unusual activity|来源地址|出口地址|allowlist|geographical|(?:请求|访问)来源|来源地|所在区域|(?:not allowed|denied) from (?:this |your )?location"},{"kind":"limited","why":"group","codes":["group_not_allowed","group_disabled","project_not_found","project_disabled","organization_disabled","account_disabled","account_suspended","permission_denied"],"match":"分组|项目|组织|权限策略|访问策略|账户.{0,5}(?:禁用|停用|暂停)|账号.{0,5}(?:禁用|停用|暂停)|\\b(?:group|project|organi[sz]ation|audience)\\b|account (?:has been |is )?(?:disabled|suspended)|access policy|permission to access this resource|账户权限|组织策略|(?:account|organization) (?:was |has been |is )?(?:deactivated|paused|locked)|用户组|工作区|workspace|tenant|租户|组织权限|账号(?:被|已被)?冻结"},{"kind":"limited","why":"model","codes":["model_not_allowed","model_access_denied","model_not_found","model_disabled","model_not_available"],"match":"(?:model(?: id)?|模型(?: id)?|渠道).{0,16}(?:invalid|disabled|revoked|not found|denied|权限|未开通|不允许|撤回|停用|禁用|暂停|不存在|错误|错了|无效)|(?:access|permission|权限).{0,15}(?:模型|model)|model is invalid|model.{0,8}(?:not allowed|not available|unavailable|suspended)|模型.{0,8}(?:无权限|下架|受限)|(?:(?:key|token) (?:is )?(?:invalid|denied|disabled|revoked|unavailable)|invalid (?:api[ _-]?)?(?:key|token)|access denied) (?:for|on|to) (?:the |this |selected ){0,2}model\\b|(?:不能|无权|不允许)(?:访问|调用|使用)(?:该|此|当前)?模型|\\b(?:model|channel)(?: (?:access|permission|permissions|id|availability))?(?: (?:for|bound to|linked to) (?:your |the |this )?(?:api[ -]?)?(?:key|token))? (?:has been |was |is )?(?:disabled|suspended|revoked|not found|not allowed|denied|unavailable|disallowed|deactivated)\\b|(?:模型|渠道)(?:访问权限|使用权限|权限)?(?:已经|已|被|已被)?(?:回收|取消|删除|收回|撤销)|(?:for|on|to) (?:access to )?(?:this |the |selected |requested )?(?:model|channel)\\b.{0,10}\\bonly\\b"},{"kind":"limited","why":"quota_used","codes":["insufficient_quota","insufficient_user_quota","api_key_quota_exhausted","quota_exceeded"],"match":"quota (?:is )?(?:exhausted|exceeded)|tokens are used up|(?:额度|限额|次数)(?:已)?(?:不足|用尽|耗尽|用完)"},{"kind":"arrears","why":"arrears","codes":["insufficient_balance","arrearage","accountoverdueerror","1113","billing_error","insufficient_credits"],"match":"insufficient[ _](?:account )?(?:balance|credits?)|not enough credits?|credit balance (?:is )?(?:too low|exhausted)|余额(?:已)?(?:不足|耗尽|用尽|用完)|欠费|arrearage|overdue|past due|payment required|billing is suspended"},{"kind":"paused","why":"paused","codes":["api_key_disabled","api_key_suspended","api_key_paused","key_disabled","key_suspended","token_disabled","token_suspended","api_key_deactivated","key_paused","token_paused","token_deactivated"],"match":"(?:(?<![a-z0-9_])(?:(?:x[-_ ])?api[ _-]?)?key(?![a-z0-9_])|(?<![a-z0-9_])(?:access[ _-])?token(?![a-z0-9_])|密钥|令牌|钥匙)(?:\\s*[:：]?\\s*[(（]?(?:尾号\\s*[a-z0-9_-]{4}|[*•…]+[a-z0-9_-]*|sk-[a-z0-9_-]+|([a-z0-9_-]*[0-9][a-z0-9_-]*))[)）]?)?\\s*(?:(?:in the request |provided )?(?:is |was |has (?:been )?|已(?:经)?(?:被)?|被)?\\s*)(?:禁用|停用了|(?:暂时)?停用|被封禁|暂停|冻结|(?:disabled|deactivated|suspended|paused|frozen)\\b)|(?:密钥|令牌|钥匙)状态(?:为|是|[:：])(?:已)?(?:禁用|停用|暂停)"},{"kind":"dead","why":"key_invalid","codes":["invalid_api_key","invalidapikey","api_key_invalid","api_key_expired","api_key_revoked","api_key_deleted","api_key_not_found","invalid_token","token_expired","expired_token","key_revoked","token_revoked","token_deleted","2049","key_expired","key_deleted","key_invalid","api_key_not_valid"],"match":"(?:(?<![a-z0-9_])(?:(?:x[-_ ])?api[ _-]?)?key(?![a-z0-9_])|(?<![a-z0-9_])(?:access[ _-])?token(?![a-z0-9_])|密钥|令牌|钥匙)(?:\\s*[:：]?\\s*[(（]?(?:尾号\\s*[a-z0-9_-]{4}|[*•…]+[a-z0-9_-]*|sk-[a-z0-9_-]+|([a-z0-9_-]*[0-9][a-z0-9_-]*))[)）]?)?\\s*(?:(?:in the request |provided )?(?:is |was |has (?:been )?|已(?:经)?(?:被)?|被)?\\s*)(?:永久撤销|无效|失效|不正确|错误|过期|撤销|撤消|吊销|作废|不存在|删除|(?:no longer valid|invalid|incorrect|not valid|expired|deleted|revoked|not found|does not exist)\\b)|(?:\\b(?:invalid|incorrect|expired|revoked|no such)[ _-]+|无效的?\\s*(?:api\\s*)?)(?:(?<![a-z0-9_])(?:(?:x[-_ ])?api[ _-]?)?key(?![a-z0-9_])|(?<![a-z0-9_])(?:access[ _-])?token(?![a-z0-9_])|密钥|令牌|钥匙)(?!\\s*(?:count|limit|budget|usage|number|length|type|format))|invalid_api_key|凭据(?:已|已经)(?:失效|作废|撤销)"}],"negative":["failed","failure","has_error"],"scopes":[{"kind":"limited","why":"scope_catalog","title":"列出模型的权限受限","codes":["models_list_denied","list_models_forbidden"],"match":"\\b(?:list(?:ing)? (?:the )?models|model(?:s)? (?:list|catalog(?:ue)?|endpoint)|models?\\.list)\\b|/models\\b|(?:获取|读取|列出|列举|查看)模型|模型(?:列表|目录)"},{"kind":"limited","why":"scope_image","title":"图像生成功能受限","codes":["image_generation_disabled"],"match":"\\b(?:image generation|images? endpoint|generat(?:e|ing) images?)\\b|/images/generations\\b|(?:图片|图像|绘图|画图|文生图)(?:生成|功能|接口)|生成(?:图片|图像)"},{"kind":"limited","why":"scope_write","title":"写入操作受限","codes":[],"match":"写入时|执行写入|写入操作|\\b(?:for writes?|when writing)\\b"},{"kind":"limited","why":"scope_post","title":"POST 请求受限","codes":[],"match":"\\b(?:on|for|using) post\\b"},{"kind":"limited","why":"scope_audio","title":"音频功能受限","codes":[],"match":"访问音频|音频转写|\\b(?:in|on|for) (?:the )?audio (?:mode|service)\\b"},{"kind":"limited","why":"scope_query","title":"查询操作受限","codes":[],"match":"查询时|执行查询|查询操作|\\bon get\\b"},{"kind":"limited","why":"scope_endpoint","title":"当前接口受限","codes":["endpoint_not_allowed","endpoint_disabled"],"match":"\\b(?:endpoints?|routes?|(?:this|requested) api(?![ _-]?(?:key|token))|api method)\\b|(?:for |on |to |调用|访问|针对|仅限)(?:get |post )?/[\\w/-]+|接口|端点|路由|(?:get|post|put|patch|delete) /[\\w/-]+|/[a-z0-9._-]+/[\\w./-]+|\\bapi version\\b"},{"kind":"limited","why":"scope_permission","title":"当前授权范围或权限不足","codes":["insufficient_scope","missing_scope","invalid_scope","insufficient_permissions","missing_permissions"],"match":"\\b(?:scopes?|permissions?)\\b|授权范围|权限范围|缺少.{0,12}权限|(?:访问|操作|读写|读取|写入)权限|(?:无|没有|不足的|不具备)(?:相关|相应|此|该|所需)权限|\\b(?:roles?|privileges?|read[ -]?only|write access|read access|access required)\\b|只读|角色|需要.{0,10}权限"},{"kind":"limited","why":"scope_operation","title":"当前操作或资源受限","codes":["operation_not_permitted","resource_access_denied"],"match":"\\b(?:operations?|actions?|resources?|methods?|tasks?)\\b|操作|资源|请求方法"},{"kind":"limited","why":"scope_feature","title":"当前功能受限","codes":["feature_disabled"],"match":"\\b(?:features?|capabilit(?:y|ies)|embeddings?|chat completions?|audio transcription|fine[ -]tuning|file uploads?)\\b|功能|语音转写|文件上传|向量化|对话补全|\\b(?:for|on|to) (?:the |this )?(?:chat|image editing|search|audio|video|streaming|completions|batch|inference|downloads?)\\b|(?:已禁用|已停用|暂停了?)(?:聊天|对话|搜索|视频|流式输出|批处理|推理|下载)|语音识别|语音合成|音频转码|文件下载|联网搜索|流式输出|\\b(?:tts|streaming|text-to-speech|audio api|image api)\\b"}],"deny":"invalid|disabled|suspended|revoked|not valid|expired|paused|deactivated|forbidden|denied|not (?:allowed|authorized|permitted)|missing|insufficient|no permission|cannot|not enabled|restricted|不可用|失效|无效|禁用|暂停|停用|不允许|无权|未授权|未开通|拒绝|受限|缺少|不足|没有权限|撤销|过期","conflict":"\\b(?:globally|entire (?:api )?key|all (?:endpoints|operations|scopes|requests))\\b|整把|全局|所有(?:接口|操作|功能)|\\bendpoint (?:is )?disabled\\b","noResume":"不|无法|未能|禁止|仅限|管理员|联系支持|客服|无权|勿|没有|难以|\\b(?:no|not|never|only|cannot|admin(?:istrator)?s?|support|unable|can['’]t|mustn['’]t|don['’]t)\\b|未开放|不得|仅.{0,6}(?:站长|所有者|运维)|\\b(?:restricted to|disabled recovery|prohibited|forbidden)\\b","punctuation":"[\\s.,，。:：;；!?！？、…'\"“”‘’()（）\\[\\]{}]+","neutralTails":["(?:for|across) all (?:requests|services|endpoints)","permanently|until further notice|by (?:its|your|the) (?:administrator|owner)(?: today)?","or expired|provided(?: sk-[a-z0-9_-]+)?","(?:please )?(?:contact support|generate another one|rotate it|renew the api key|pass a valid api key)","(?:it may be reactivated|(?:please |you can(?:not)? |only (?:an administrator can|administrators may) )(?:resume|reactivate|re-enable) it in the (?:dashboard|console)(?: only after support approval)?)","(?:请|需|必须)?(?:重新创建|重新生成|换一把|换新|更换|联系管理员)|不能继续使用|所有接口均不可用|请重新申请|请联系平台","(?:使用 ?)?(?:(?:您|你|用户|仅管理员|只有管理员)?(?:请勿|请|暂时无法|无法|不可以|不能|不可|禁止|可以|可)(?:自行)?(?:到|在)?(?:控制台|后台)?(?:重新)?(?:恢复|启用)(?:使用)?(?: 无法自行恢复)?)?"],"otherUse":"其他|其它|其余|不受影响|仍(?:然)?可|照常|只读|(?:仅|只)(?!有?管理员)|\\bread[ -]?only\\b|\\bonly\\b(?! (?:an administrator|administrators|after support approval))|\\bfor\\s+(?!all (?:requests|services|endpoints)\\b)|\\b(?:other|still|remains?)\\b.{0,30}\\b(?:valid|available|enabled|works?|unaffected|usable)\\b|(?:requires?|missing|insufficient).{0,48}\\b(?:access|permissions?|roles?|scopes?|privileges?)\\b|(?:仅限|限定|仅对|针对|在此|在该|对于|仅在)|\\b(?:when|while|within|except|restricted to|limited to)\\b|(?:另|其他|其它).{0,12}(?:可|正常)|(?:可用|正常|不受影响)的|(?:接口|功能|模型|路径)受限|(?:读写|写入|读取)权限|(?:\\b(?:read|write) access\\b)|\\b(?:requires?|needs?)\\b.{0,32}\\b(?:authorization|permissions?|roles?|scopes?|access)\\b","modelObject":"模型|系列|\\bmodels?\\b|(?:^|\\s)[a-z][a-z0-9._-]*[-_.][a-z0-9._-]*[0-9][a-z0-9._-]*(?:\\s|$)","universal":"(?:for|across) all (?:requests|services|endpoints)\\b|所有接口均不可用","referent":"(?:(?:authentication fails?|认证失败)(?: |$))?(?:(?:this|your|the(?: supplied| provided)?|此|这把|该|本|您的|你的|您提供的|您使用的)(?: |$))?(?:api)?","metadata":"(?<![\\w/-])(?:(?:http(?: status)?[ :：]*)?[45]\\d{2}|request[ _-]?id[ :：]+[a-z0-9_-]{4,80})(?![\\w/-])","neutralReasons":["所有请求、服务或端点：全称，不限定部分请求。","时长或执行停用的人：没有缩小适用对象。","过期或所提供的钥匙：另一种整把拒绝或同一凭据的指称。","联系支持或换发：只说明后续行动。","恢复方式及其审批条件：只限制恢复，不表示仍有可用用途。","换发、全局不可用或联系管理员；请重新申请是换发提示，请联系平台是求助提示。","暂停使用、是否能恢复及操作人：只影响恢复提示。"]}"##
    static let config = try! JSONDecoder().decode(Rules.self, from: Data(rawRules.utf8))
    static let patterns = config.rules.map { ($0, try! NSRegularExpression(pattern: $0.match)) }

    static let scopes = config.scopes.map { ($0, try! NSRegularExpression(pattern: $0.match)) }
    static let scopeTitles = Dictionary(uniqueKeysWithValues: config.scopes.map { ($0.why, $0.title!) })

    static let punctuation = try! NSRegularExpression(pattern: config.punctuation)
    static let neutral = try! NSRegularExpression(pattern: "^(?:" + config.neutralTails.joined(separator: "|") + ")$")
    static let otherUse = try! NSRegularExpression(pattern: config.otherUse)
    static let referent = try! NSRegularExpression(pattern: "^(?:" + config.referent + ")$")
    static let metadata = try! NSRegularExpression(pattern: config.metadata)
    static let modelObject = try! NSRegularExpression(pattern: config.modelObject)

    static func withoutMetadata(_ word: String) -> String {
        metadata.stringByReplacingMatches(in: word, range: NSRange(word.startIndex..., in: word), withTemplate: " ")
    }

    // Every fragment must be accounted for, including other fields and the subject's prefix.
    static func wholeKey(_ words: [String], _ predicate: NSRegularExpression) -> Bool {
        func clean(_ fragment: String) -> String {
            let s = withoutMetadata(fragment)
            return punctuation.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s),
                                                         withTemplate: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var seen = false
        for word in words {
            let range = NSRange(word.startIndex..., in: word)
            if otherUse.firstMatch(in: word, range: range) != nil { return false }
            let hit = predicate.firstMatch(in: word, range: range)
            if let hit {
                // Group 1 is an ambiguous bare identifier, not a known credential suffix.
                guard !seen, hit.range(at: 1).location == NSNotFound else { return false }
                let prefix = clean((word as NSString).substring(to: hit.range.location))
                guard referent.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)) != nil else { return false }
                seen = true
            }
            let rest = clean(hit.map { (word as NSString).substring(from: NSMaxRange($0.range)) } ?? word)
            if !rest.isEmpty && !(hit == nil && rest == "error") && neutral.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)) == nil { return false }
        }
        return seen
    }

    static func said(_ document: [String: Any]) -> ([String], Set<String>, Bool) {
        var words: [String] = [], codes: Set<String> = [], bad = false
        func string(_ x: Any?) -> String? {
            if let n = x as? NSNumber {
                return CFGetTypeID(n) == CFBooleanGetTypeID() ? String(n.boolValue) : n.stringValue
            }
            return (x as? String)?.lowercased()
        }
        func visit(_ x: Any, _ depth: Int) {
            guard depth <= 12 else { bad = true; words.append("<truncated>"); return }
            if let entries = x as? [Any] {
                for entry in entries { visit(entry, depth + 1) }
                return
            }
            if let text = x as? String { words.append(text.lowercased()) }
            guard let d = x as? [String: Any] else { return }
            words += config.fields.compactMap { (d[$0] as? String)?.lowercased() }
            codes.formUnion(config.codes.compactMap { string(d[$0]) })
            for key in ["code", "status", "status_code", "error_code"] + config.success {
                guard let v = d[key], !(v is NSNull) else { continue }
                let allowed = config.success.contains(key) ? ["true","ok","success","200"] : config.good
                if !allowed.contains(string(v) ?? "") { bad = true }
            }
            if config.negative.contains(where: { ["true","1","yes"].contains(string(d[$0]) ?? "") }) { bad = true }
            for key in ["error", "error_msg", "errors", "error_description"] {
                guard let v = d[key], !(v is NSNull) else { continue }
                if (v as? [Any])?.isEmpty == true || (v as? [String: Any])?.isEmpty == true ||
                    (v as? String) == "" || (v as? NSNumber)?.doubleValue == 0 { continue }
                bad = true
            }
            for k in ["data", "base_resp"] {
                if let inner = d[k] as? [String: Any] { visit(inner, depth + 1) }
            }
            for key in config.fields {
                if let inner = d[key], inner is [String: Any] || inner is [Any] { visit(inner, depth + 1) }
            }
            if let entries = d["errors"] { visit(entries, depth + 1) }
        }
        visit(document, 0)
        return (words, codes, bad)
    }

    static func rows(_ d: [String: Any]) -> [[Any]] {
        ["data", "models"].compactMap { d[$0] as? [Any] }
    }
    static func names(_ d: [String: Any]) -> [String] {
        (rows(d).first { !$0.isEmpty } ?? []).compactMap { raw -> String? in
            guard let row = raw as? [String: Any] else { return nil }
            for k in ["id", "name"] {
                if let value = (row[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty { return value }
            }
            return nil
        }
    }
    static func read(_ status: Int, _ document: [String: Any], account: Bool = false) -> Read {
        func none(_ why: String) -> Read { Read(kind: .unconfirmed, why: why) }
        if status == 0 { return none("unreachable") }
        if [408,502,503,504].contains(status) { return none("temporary") }
        if status >= 500 { return none("site_error") }
        if status == 429 { return none("queued_out") }
        let (words, codes, bad) = said(document)
        func mentions(_ regex: String) -> Bool {
            words.contains { $0.range(of: regex, options: .regularExpression) != nil }
        }
        func scoped(_ fatal: Bool) -> Read? {
            let denied = fatal || mentions(config.deny)
            for (scope, pattern) in scopes {
                func matches(_ text: String) -> Bool {
                    pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
                }
                guard !codes.isDisjoint(with: scope.codes) || (denied && words.contains(where: matches)) else { continue }
                if mentions(config.conflict) { return none("unconfirmed") }
                for (rule, _) in patterns where rule.kind == .dead || rule.kind == .paused {
                    if !codes.isDisjoint(with: rule.codes) { return none("unconfirmed") }
                }
                return Read(kind: .limited, why: scope.why)
            }
            return nil
        }
        for structured in [true, false] {
            for (r, pattern) in patterns {
                let hit = structured ? !codes.isDisjoint(with: r.codes) : words.contains {
                    pattern.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
                }
                if hit {
                    let fatal = r.kind == .paused || r.kind == .dead
                    let byText = fatal && !structured
                    let whole = byText && wholeKey(words, pattern)
                    if fatal || r.why == "group" || r.why == "model" {
                        if let restriction = scoped(fatal),
                           !(whole && codes.isEmpty && mentions(config.universal)) {
                            return restriction
                        }
                        if byText && !whole {
                            if words.contains(where: { word in
                                let text = withoutMetadata(word)
                                return modelObject.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
                            }) { return Read(kind: .limited, why: "model") }
                            return none("unconfirmed")
                        }
                    }
                    let resume = r.kind == .paused && mentions(config.resume) && !mentions(config.noResume)
                    return Read(kind: r.kind, why: resume ? "paused_resume" : r.why)
                }
            }
        }
        if let restriction = scoped(false) { return restriction }
        guard status == 200, !bad else { return none(document.isEmpty ? "gateway" : "unconfirmed") }
        if account {
            if let data = document["data"] as? [String: Any], config.account.contains(where: {
                guard let n = data[$0] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return false }
                return n.doubleValue >= 0 && n.doubleValue < 1e18
            }) { return Read(kind: .ok, why: "") }
        } else {
            if !names(document).isEmpty { return Read(kind: .ok, why: "") }
            let lists = rows(document)
            if !lists.isEmpty && lists.allSatisfy({ $0.isEmpty }) { return Read(kind: .empty, why: "no_list") }
        }
        return none("unconfirmed")
    }
}

/// Vendors known for a free tier that lasts: with no sign either way, the owner is asked which this account is.
/// Edit the list here.
enum FreeTier {
    static let vendors = ["bigmodel.cn", "z.ai", "openrouter.ai", "siliconflow.cn", "siliconflow.com"]
    static func known(_ host: String) -> Bool { vendors.contains { host == $0 || host.hasSuffix("." + $0) } }
}

/// What a green light means, all in one place.
enum Standard {
    /// The Mac reads every key again every half hour; this long without a good read and green is withdrawn.
    static let verifiedFor: TimeInterval = 2 * 3600
    /// How long a relay's real answer keeps counting. Free reads cannot show that a relay still answers.
    static let answeredFor: TimeInterval = 7 * 86400
    /// A record dated further ahead than this is not evidence of anything.
    static let skew: TimeInterval = 300

    /// One instant for a whole screen, moved on by the App; nil means the real clock.
    nonisolated(unsafe) static var clock: Date?
    /// Set while the backend is out of reach: its items keep the standing they had when last read.
    nonisolated(unsafe) static var frozen: Date?
    static func time(phoneOwn: Bool) -> Date { (phoneOwn ? nil : frozen) ?? clock ?? Date() }
    /// When the rows on screen were last put in order; colours change after it, places do not.
    nonisolated(unsafe) static var sortedAt: Date?
    static func sortTime(phoneOwn: Bool) -> Date { sortedAt ?? time(phoneOwn: phoneOwn) }
    /// The real time, for "how long ago": freezing holds colours, never the clock in the words.
    static var now: Date { clock ?? Date() }

    /// The oldest version of each family still counted as current: today's main generation and the one before.
    static let oldest: [(family: String, major: Int, minor: Int, pattern: String)] = [
        ("Claude", 4, 5, #"^claude-(?:[a-z]+-)?(\d{1,2})(?:[-.](\d{1,2})(?![0-9]))?"#),
        ("GPT", 5, 0, #"^gpt-(\d{1,2})(?:\.(\d{1,2}))?"#),
        ("Gemini", 3, 0, #"^gemini-(\d{1,2})(?:\.(\d{1,2}))?"#),
        ("DeepSeek", 3, 2, #"^deepseek-v(\d{1,2})(?:[.-](\d{1,2})(?![0-9]))?"#),
        ("GLM", 4, 7, #"^glm-(\d{1,2})(?:[.-](\d{1,2})(?![0-9]))?"#),
        ("Qwen", 3, 5, #"^qwen-?(\d{1,2})(?:\.(\d{1,2}))?(?![0-9])"#),
        ("Kimi", 2, 5, #"^kimi-k(\d{1,2})(?:\.(\d{1,2}))?"#),
        ("豆包", 2, 0, #"^doubao(?:-seed)?-(\d)[-.](\d)(?![0-9])"#),
        ("MiniMax", 2, 5, #"^minimax-m(\d{1,2})(?:\.(\d{1,2}))?"#),
        ("Grok", 4, 0, #"^grok-(\d{1,2})(?:\.(\d{1,2}))?"#),
        ("混元", 3, 0, #"^hy(\d{1,2})"#),
        ("Step", 3, 5, #"^step-(\d{1,2})(?:\.(\d{1,2}))?"#),
    ]
    /// Old names that carry no version number.
    static let retired = ["o1", "o3", "o4", "moonshot-v1", "claude-instant", "glm-z1"]

    /// Four answers: "unknown" is not held against a key, and is never called new either.
    enum Era: Equatable { case current, old, unknown, notChat }

    /// One spelling for a model: no vendor prefix, route suffix or release date.
    static func plain(_ name: String) -> String {
        var n = name.lowercased().split(separator: "/").last.map(String.init) ?? ""
        n = n.split(separator: ":").first.map(String.init) ?? n
        for (pattern, with) in [(#"^chatgpt-"#, "gpt-"), (#"^(gpt|claude|glm|gemini)(\d)"#, "$1-$2"),
                                (#"-(\d{8}|\d{4}-\d{2}-\d{2}|\d{6}|\d{4})$"#, "")] {
            n = n.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
        }
        return n
    }

    /// Pictures, sound, video and vectors are not what a key is taken for.
    private static let otherUses = "audio|embed|bge|image|tts|asr|whisper|moderation|realtime|video|transcri|rerank|cogview|cogvideo|cosyvoice|sensevoice|paraformer|wanx|wan2|flux|diffusion|sdxl|kolors|vidu|kling|hailuo|seedance|seedream|seed3d|hitem3d|happyhorse|dreamina|ocr|speech|music|banana|sora|veo-|dall"

    static func isChat(_ name: String) -> Bool {
        name.range(of: otherUses, options: [.regularExpression, .caseInsensitive]) == nil
    }

    static func era(_ name: String) -> Era {
        guard isChat(name) else { return .notChat }
        let n = plain(name)
        if retired.contains(where: { n == $0 || n.hasPrefix($0 + "-") }) { return .old }
        // A bare size where a version belongs is the first generation: "qwen-32b-chat".
        if n.range(of: #"^qwen-?\d+(\.\d+)?b(-|$)"#, options: .regularExpression) != nil { return .old }
        for rule in oldest {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern),
                  let match = regex.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) else { continue }
            func part(_ i: Int) -> Int? {
                i < match.numberOfRanges ? Range(match.range(at: i), in: n).flatMap { Int(n[$0]) } : nil
            }
            guard let major = part(1) else { break }
            return (major, part(2) ?? 0) < (rule.major, rule.minor) ? .old : .current
        }
        return .unknown
    }

    static func isOld(_ name: String) -> Bool { era(name) == .old }

    /// The names, when every chat model among them is old; empty otherwise.
    static func onlyOld(_ names: [String]) -> [String] {
        let chat = names.filter(isChat)
        return !chat.isEmpty && chat.allSatisfy(isOld) ? chat : []
    }

    static func few(_ names: [String]) -> String {
        names.prefix(3).joined(separator: "、") + (names.count > 3 ? " 等 \(names.count) 个" : "")
    }
}

extension KeyItem {
    /// A recorded time, unless it lies in the future.
    private func real(_ date: Date?, _ now: Date) -> Date? {
        date.flatMap { $0 <= now.addingTimeInterval(Standard.skew) ? $0 : nil }
    }

    /// The last time the site was seen to take this key, by any read or request.
    func verifiedAt(now: Date) -> Date? {
        if let attempt = lastTry, attempt.misses > 0 || attempt.proof != nil {
            return real(attempt.proof, now)
        }
        var seen: [Date?] = []
        if let alive, alive.ok { seen.append(alive.at) }
        if let usable, usable.ok { seen.append(usable.at) }
        // A management token reads the balance without the key, so it proves nothing about the key.
        if !hasBalanceToken, !isRouter, quota.isAvailable { seen.append(quota.lastSuccessAt ?? quota.checkedAt) }
        if health.state == "ok" { seen.append(health.checkedAt) }
        return seen.compactMap { real($0, now) }.max()
    }
    var verifiedAt: Date? { verifiedAt(now: Standard.time(phoneOwn: isPhoneOwn)) }

    /// Every chat model that has answered and is still listed, with when it last did.
    func answers(now: Date) -> [(name: String, at: Date)] {
        let listed = Set(models)
        var latest: [String: Date] = [:]
        let written = (usable?.models ?? []).map { ($0.name, $0.at) }
            + (stability?.models ?? []).filter { $0.ok > 0 }.map { ($0.name, $0.at) }
        for (name, text) in written where (listed.isEmpty || listed.contains(name)) && Standard.isChat(name) {
            guard let at = real(Wire.date(text), now) else { continue }
            latest[name] = max(at, latest[name] ?? .distantPast)
        }
        return latest.map { (name: $0.key, at: $0.value) }.sorted { ($1.at, $0.name) < ($0.at, $1.name) }
    }

    /// Those that answered within the week: each model has its own seven days.
    func fresh(now: Date) -> [String] {
        answers(now: now).filter { now.timeIntervalSince($0.at) <= Standard.answeredFor }.map(\.name)
    }

    /// What answered a real request and is still offered. History says what was used, not what there is.
    var proven: [String] { answers(now: Standard.time(phoneOwn: isPhoneOwn)).map(\.name) }

    /// The models that can be taken today: a vendor's list, or what answered on a relay within the week.
    var onOffer: [String] { isDirect && !models.isEmpty ? models : fresh(now: Standard.time(phoneOwn: isPhoneOwn)) }

    /// The last real answer from a model that is still offered.
    func answeredAt(now: Date) -> Date? { answers(now: now).first?.at }
    var answeredAt: Date? { answeredAt(now: Standard.time(phoneOwn: isPhoneOwn)) }

    /// The last successful read of the model list.
    var listReadAt: Date? { catalog?.lastSuccessAt ?? (alive?.ok == true ? alive?.at : nil) }
    /// The newest try got no list, so what is shown is from an earlier one.
    var listMissed: Bool {
        if let lastTry, ["no_list", "unreachable", "temporary", "site_error", "queued_out", "access", "gateway", "unconfirmed"].contains(lastTry.result) { return true }
        guard let tried = catalog?.lastAttemptAt else { return false }
        return catalog?.lastSuccessAt.map { $0 < tried } ?? true
    }

    /// What was seen, when and by what means: a confirmed key, an updated list and a conversation are three things.
    var verifiedText: String {
        let now = Standard.now
        let recorded = [alive?.at, catalog?.lastSuccessAt, quota.lastSuccessAt ?? quota.checkedAt, usable?.at, health.checkedAt]
        if recorded.contains(where: { ($0 ?? .distantPast) > now.addingTimeInterval(Standard.skew) }) { return "设备时间不一致" }
        if let alive, !alive.ok { return Ago.text(alive.at, now: now) + "被拒" }
        var parts: [String] = []
        if let at = alive?.at { parts.append(Ago.text(at, now: now) + "确认钥匙") }
        if let at = catalog?.lastSuccessAt, alive?.at.map({ abs($0.timeIntervalSince(at)) > 60 }) ?? true {
            parts.append(Ago.text(at, now: now) + "更新列表")
        }
        if parts.isEmpty, quota.isAvailable, !hasBalanceToken, let at = quota.lastSuccessAt ?? quota.checkedAt {
            parts.append("上次查余额：" + Ago.text(at, now: now))
        }
        if parts.isEmpty, let at = verifiedAt(now: now) { parts.append("旧记录，检查方式不详（" + Ago.text(at, now: now) + "）") }
        if let at = answeredAt(now: now) { parts.append("上次对话成功：" + Ago.text(at, now: now)) }
        return parts.isEmpty ? "还没验过" : parts.joined(separator: " · ")
    }

    /// The newest try confirmed nothing: why, in the owner's words; nil when the last word was a good one.
    func unconfirmed(now: Date) -> String? {
        let said = ["unreachable": "连不上站点", "temporary": "站点暂时连不上", "site_error": "站点出错了",
                    "queued_out": "要排队", "no_list": "站点返回空目录", "gateway": "中间网关拦下了",
                    "access": "站点没能验证", "unconfirmed": "回复不能确认钥匙"]
        guard let lastTry, let why = said[lastTry.result], let tried = real(lastTry.at, now) else { return nil }
        if grace(now: now) { return nil }
        return lastTry.misses > 0 || tried >= (verifiedAt(now: now) ?? .distantPast) ? why : nil
    }

    func grace(now: Date) -> Bool {
        guard let lastTry, lastTry.grace, lastTry.misses == 1, ["temporary", "unreachable"].contains(lastTry.result),
              let at = real(lastTry.proof, now), now.timeIntervalSince(at) <= Standard.verifiedFor else { return false }
        return true // all other requirements for green are still checked below
    }

    /// Current, old and unknown among these: whether that is good enough for green.
    private func grade(_ names: [String], answering: Bool) -> KeyState? {
        let eras = names.map { ($0, Standard.era($0)) }
        if eras.contains(where: { $0.1 == .current }) { return nil }
        let old = eras.filter { $0.1 == .old }.map(\.0)
        if old.isEmpty { return nil }
        if eras.contains(where: { $0.1 == .unknown }) {
            return KeyState(kind: .limited, tag: "新型号待确认", why: "新型号待确认：只认得出旧的 " + Standard.few(old))
        }
        return KeyState(kind: .limited, tag: "只剩旧模型", why: (answering ? "能答话的只有旧模型：" : "只剩旧模型：") + Standard.few(old))
    }

    /// What the latest full list alone already settles.
    func catalogShortfall() -> KeyState? {
        guard !models.isEmpty else { return nil }
        let chat = models.filter(Standard.isChat)
        if chat.isEmpty { return KeyState(kind: .limited, tag: "没查到对话模型", why: "没查到可用的对话模型") }
        return grade(chat, answering: false)
    }

    /// Why a key that has worked still does not get a green light; nil when it does.
    func shortfall(now: Date) -> KeyState? {
        if let why = unconfirmed(now: now) {
            return KeyState(kind: .unverified, tag: "没验证通过", why: "这次没验证通过（" + why + "），下轮重查")
        }
        guard let seen = verifiedAt(now: now), now.timeIntervalSince(seen) <= Standard.verifiedFor else {
            return KeyState(kind: .unverified, tag: "过期", why: verifiedAt(now: now).map { "上次验过是" + Ago.text($0, now: Standard.now) + "，太久了，等重新验" }
                            ?? "还没有验证记录，等下一次验")
        }
        if tier == .free { return KeyState(kind: .limited, tag: "免费账号", why: "免费账号：可能限速、限模型") }
        if let lacking = catalogShortfall() { return lacking }
        if models.isEmpty && proven.filter(Standard.isChat).isEmpty {
            return KeyState(kind: .limited, tag: "没查到对话模型", why: "没查到可用的对话模型")
        }
        if !isDirect {
            let recent = fresh(now: now)
            if recent.isEmpty {
                let last = answers(now: now).first
                return KeyState(kind: .unverified, tag: "过期", why: last.map { "待重验：" + $0.name + " 上次答过是 " + Ago.text($0.at, now: Standard.now) }
                                ?? "现在列出的模型还没有对话成功过")
            }
            if let lacking = grade(recent, answering: true) { return lacking }
        } else if models.isEmpty, let lacking = grade(proven, answering: false) {
            return lacking
        }
        let listed = Set(models)
        let down = (usable?.failed ?? []).filter {
            ["arrears", "quota_used", "upstream_broke", "rate_limited"].contains($0.cause) && (listed.isEmpty || listed.contains($0.name))
                && Standard.isChat($0.name) && !Standard.isOld($0.name) && $0.name != "models"
        }.map(\.name)
        if !down.isEmpty {
            return KeyState(kind: .limited, tag: "部分可用", why: "有些模型现在用不了（欠费或要排队）：" + Standard.few(down))
        }
        if tier == .unknown && FreeTier.known(hostText) {
            return KeyState(kind: .limited, tag: "套餐未知", why: "套餐未知")
        }
        return nil
    }
}

/// Can this key be used, as far as anyone has actually seen.
struct KeyState: Equatable {
    enum Kind: Int, Comparable {
        /// Good to take now; works with a catch; not shown to work lately; cannot be used.
        case good, limited, unverified, stuck, empty, dead, missing
        static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }
    var kind: Kind
    /// The small label on a home tile; nil means a coloured dot is enough.
    var tag: String?
    var why = ""
    var usable: Bool { kind == .good }
    /// Worth offering only when nothing is green: it works with a catch, or it worked and needs checking again.
    var secondBest: Bool { kind == .limited || kind == .unverified && (tag == "过期" || tag == "没验证通过") }
    var broken: Bool { kind > .unverified }
    var word: String {
        switch kind {
        case .good: tag ?? "能用"
        case .limited: tag ?? "受限"
        case .unverified: tag ?? "没测过"
        case .stuck: "用不了"
        case .empty: tag ?? "没钱了"
        case .dead: tag ?? "失效"
        case .missing: "缺网址"
        }
    }
}

extension KeyItem {
    /// Nothing paid in, on an account known to be free: what there is to use is said separately.
    var freeState: KeyState {
        let daily = quota.details.first { $0.name == "今天免费模型还能用" && $0.remaining > 0 }
        return KeyState(kind: .limited, tag: "免费账号", why: "付费余额为 0，免费额度" + (daily.map { "可用（今天还有 \(Int($0.remaining)) 次）" } ?? "待确认"))
    }

    /// "还有 10 次", with no claim about how it was come by.
    var packText: String {
        quota.details.filter { ["次", "积分", "tokens"].contains($0.unit) && $0.remaining > 0 }
            .map { "\(Int($0.remaining)) " + $0.unit }.joined(separator: "、")
    }

    /// Money left to spend in the main currency; nil when nobody can say.
    var money: Double? {
        let q = quota
        guard q.isAvailable, !q.stale, !q.unlimited, let left = q.remaining else { return nil }
        return left
    }
    var hasMoney: Bool { max(money ?? 0, quota.otherWallet?.remaining ?? 0) > 0 }
    /// Call or token packs that still work when the wallet is empty.
    private var hasPack: Bool {
        quota.details.contains { ["次", "积分", "tokens"].contains($0.unit) && $0.remaining > 0 }
    }
    /// A real request has answered for this key at some point, and no later check took that back.
    var chatted: Bool {
        if authorization?.verdict == "verified" { return true }
        if stability?.models.contains(where: { $0.ok > 0 }) == true { return true }
        guard let usable, usable.ok else { return false }
        return !usable.models.isEmpty || usable.history.contains { $0.at != nil }
    }

    var state: KeyState { state(now: Standard.time(phoneOwn: isPhoneOwn)) }
    /// For ordering rows only, so a light running out does not move a row under the finger.
    var sortState: KeyState { state(now: Standard.sortTime(phoneOwn: isPhoneOwn)) }

    /// Order matters: switched off, expired, the latest refusal, repeated failures, and only then money and proof.
    func state(now: Date) -> KeyState {
        if missingURL { return KeyState(kind: .missing, tag: "缺网址", why: "缺网址，补上才能用") }
        if let alive, !alive.ok, let reason = alive.cause {
            if ["paused", "paused_resume"].contains(reason) {
                return KeyState(kind: .dead, tag: "已暂停", why: "站点已暂停这把钥匙" + (reason == "paused_resume" ? "，可到控制台恢复" : ""))
            }
            if ["key_invalid", "revoked"].contains(reason) {
                return KeyState(kind: .dead, tag: "失效", why: "Key 失效了，换一把")
            }
        }
        if quota.platformAvailable == false { return KeyState(kind: .limited, tag: "停用", why: "站点暂停了账户服务") }
        if [expiresAt, quota.expiresAt].compactMap({ $0 }).contains(where: { $0 <= now }) {
            return KeyState(kind: .dead, tag: "过期了", why: "已经过期，换一把")
        }
        let restrictions = ["source": "来源 IP、地区或风控限制", "group": "账户、项目或分组权限受限",
                            "model": "模型权限受限或型号不可用", "quota_model": "模型额度用完了",
                            "quota_daily": "今天的次数用完了", "quota_used": "可用额度不足"]
        if let result = lastTry?.result, let why = ReadVerdict.scopeTitles[result] ?? restrictions[result] {
            return KeyState(kind: .limited, tag: "受限", why: why)
        }
        if lastTry?.result == "refused", alive?.cause == "arrears" {
            return KeyState(kind: .empty, tag: "欠费", why: "站点提示余额不足或欠费")
        }
        if let why = unconfirmed(now: now) {
            return KeyState(kind: .unverified, tag: "没验证通过", why: "这次没验证通过（" + why + "），下轮重查")
        }
        // Only a later payment reading can resolve a billing refusal.
        func overtaken(_ at: Date?) -> Bool {
            guard quota.isAvailable, !quota.stale else { return false }
            guard let at else { return true }
            return (quota.lastSuccessAt ?? quota.checkedAt).map { $0 > at } ?? false
        }
        let keyCauses = ["revoked", "key_invalid"], moneyCauses = ["arrears", "quota_used"]
        var cause: String?
        // A size refusal is about one request; a model gone from the list is the list's business, not a refusal.
        let gone = !models.isEmpty && !(usable?.failed.isEmpty ?? true)
            && !["revoked", "key_invalid"].contains(usable?.cause ?? "") && !(usable?.failed ?? []).contains { models.contains($0.name) }
        if let usable, !usable.ok, !gone, usable.cause != "too_large", usable.cause != "no_model" || !usable.failed.isEmpty {
            let named = usable.cause ?? "bad_request"
            let outdated = overtaken(usable.at) && (keyCauses.contains(named) || moneyCauses.contains(named) && hasMoney)
            if !outdated { cause = named }
        }
        // What a free read concluded about the key is kept apart from what requests showed, and wins when newer.
        if cause == nil, let alive, !alive.ok, let at = alive.at, at <= now.addingTimeInterval(Standard.skew),
           at >= (verifiedAt(now: now) ?? .distantPast) { cause = alive.cause ?? "key_invalid" }
        if cause == nil && health.state == "error" && !overtaken(health.checkedAt)
            && (usable?.ok != true || (health.checkedAt ?? .distantPast) > (usable?.at ?? .distantPast)) {
            cause = "key_invalid"
        }
        if let cause {
            if let why = ReadVerdict.scopeTitles[cause] { return KeyState(kind: .limited, tag: "受限", why: why) }
            if cause == "group_revoked" || cause == "region" || cause == "quota_used" {
                return KeyState(kind: .limited, tag: "受限", why: cause == "group_revoked" ? "分组权限受限" : cause == "region" ? "地区受限" : "可用额度不足")
            }
            if ["paused", "paused_resume"].contains(cause) {
                return KeyState(kind: .dead, tag: "已暂停", why: "站点已暂停这把钥匙" + (cause == "paused_resume" ? "，可到控制台恢复" : ""))
            }
            if keyCauses.contains(cause) {
                return KeyState(kind: .dead, tag: "失效", why: "Key 失效了，换一把")
            }
            if moneyCauses.contains(cause) && !hasMoney {
                if tier == .free && (money ?? 0) >= 0 { return freeState }
                return KeyState(kind: .empty, tag: "没钱了", why: "没钱了，充值以后才能用")
            }
            let reason = switch cause {
            case "region": "这个地区用不了"
            case "upstream_broke": "站点那边没钱"
            case "rate_limited": "人太多要排队"
            case "timeout", "server", "network": "站点现在连不上"
            case "group_revoked": "站点停了这个分组"
            case "arrears", "quota_used": "付费请求被拒"
            default: "站点拒绝请求"
            }
            return hasMoney ? KeyState(kind: .stuck, tag: "有钱用不了", why: "有钱但用不了：" + reason)
                : KeyState(kind: .stuck, tag: "用不了", why: reason)
        }
        if stability?.grade == "down" || stability?.grade == "blocked" {
            return KeyState(kind: .stuck, tag: hasMoney ? "有钱用不了" : "用不了",
                            why: stability?.grade == "down" ? "连着试了几次都连不上" : "试过的模型全都受限")
        }
        if let left = money, !hasMoney {
            let held = quota.details.first { $0.name == Money.accountLine }?.remaining ?? 0
            if quota.limitedBy == "key" && held > 0 {
                return KeyState(kind: .empty, tag: "上限用完", why: "这把 Key 的上限用完了，账户里还有钱")
            }
            if left < 0 {
                return KeyState(kind: .empty, tag: "欠费",
                                why: "账户欠费 " + QuotaFormat.amount(-left, unit: quota.unit) + "，充值以后才能用")
            }
            if tier == .free { return freeState }
            if tier == .unknown && !hasPack {
                return KeyState(kind: .limited, tag: "套餐未知", why: "付费余额为 0，免费额度待确认")
            }
            if !hasPack { return KeyState(kind: .empty, tag: "没钱了", why: "付费余额为 0，充值以后才能用") }
        }
        // Never worked yet and the last try confirmed nothing: say that, not that it was never tried.
        if !chatted, listReadAt == nil, let why = unconfirmed(now: now) {
            return KeyState(kind: .unverified, tag: "没验证通过", why: "这次没验证通过（" + why + "），下轮重查")
        }
        if !chatted && isDirect && listReadAt == nil && usable?.listed != true {
            // No list is not a refusal: say so, and wait for the next read.
            return KeyState(kind: .unverified, tag: listMissed ? "没拿到列表" : "没测过",
                            why: listMissed ? "本次没拿到模型列表，下次再读" : "还没读到过模型列表")
        }
        if !chatted && !isDirect {
            // The list alone can already say there is nothing worth taking.
            if listReadAt != nil, verifiedAt(now: now) != nil, let lacking = catalogShortfall() { return lacking }
            return usable?.ok == true || quota.isAvailable && !quota.stale
                ? KeyState(kind: .unverified, tag: "只验过", why: "只验过钥匙或余额，还没发过对话")
                : KeyState(kind: .unverified, tag: "没测过", why: "还没测过能不能用")
        }
        if let catch_ = shortfall(now: now) { return catch_ }
        if grace(now: now), let at = lastTry?.proof {
            return KeyState(kind: .good, tag: "待复查", why: "刚才一次没读成，上次确认在" + Ago.text(at, now: Standard.now))
        }
        // It works; a short word warns about what may still get in the way.
        if money != nil && !hasMoney && hasPack { return KeyState(kind: .good, tag: "剩次数", why: "付费余额为 0，还有 " + packText) }
        if hasMoney, let left = money, left < 1, ["USD", "CNY"].contains(quota.unit ?? ""),
           (quota.otherWallet?.remaining ?? 0) < 1 {
            return KeyState(kind: .good, tag: "快没钱",
                            why: "只剩 " + QuotaFormat.amount(left, unit: quota.unit) + "，付费模型随时会停")
        }
        if sizeLimit != nil { return KeyState(kind: .good, tag: "太长会拒", why: "一次发太多内容会被拒") }
        if isDoubtful { return KeyState(kind: .good, tag: "型号存疑", why: "模型可能被换过") }
        if stability?.grade == "flaky" { return KeyState(kind: .good, tag: "容易断", why: "连着用时容易断") }
        if stability?.grade == "limited" { return KeyState(kind: .good, tag: "要排队", why: "人多要排队") }
        if !isDirect, let speed = HomeBoard.representative(usable?.models ?? [], stability: stability)?.speed, speed > 3000 {
            return KeyState(kind: .good, tag: "反应慢", why: "反应偏慢")
        }
        return KeyState(kind: .good, tag: nil, why: chatted ? "" : "能读取模型列表")
    }

    /// "很快" rather than a number of seconds.
    var speedWord: String {
        if isDirect && !hostText.hasSuffix("openrouter.ai") { return "官方不测" }
        guard let speed = HomeBoard.representative(usable?.models ?? [], stability: stability)?.speed else { return "没测过" }
        return speed < 1000 ? "很快" : speed <= 3000 ? "还行" : "偏慢"
    }

    /// Which models answered and which did not, from checks already made. Nothing is asked here.
    var modelRecord: (works: [String], fails: [(name: String, why: String)]) {
        var fails: [(name: String, why: String)] = []
        for m in stability?.models ?? [] where ["blocked", "down"].contains(m.grade) { fails.append((m.name, m.title)) }
        for f in usable?.failed ?? [] where !fails.contains(where: { $0.name == f.name }) { fails.append((f.name, f.title)) }
        let bad = Set(fails.map(\.name))
        var seen = Set<String>()
        let works = ((usable?.ok == true ? usable?.models.map(\.name) ?? [] : [])
            + (stability?.models.filter { $0.ok > 0 }.map(\.name) ?? [])).filter { !bad.contains($0) && seen.insert($0).inserted }
        return (works, fails)
    }

    /// One sentence about vendors that are closed to this region behind an aggregator.
    var regionNote: String? {
        let blocked = (stability?.models.filter { $0.cause == "region" }.map(\.name) ?? [])
            + (usable?.failed.filter { $0.cause == "region" }.map(\.name) ?? [])
        func titles(_ names: [String]) -> [String] {
            var seen = Set<String>()
            return names.compactMap { ModelFamily.of($0)?.title }.filter { seen.insert($0).inserted }
        }
        let closed = titles(blocked)
        guard !closed.isEmpty else { return nil }
        let open = titles(modelRecord.works).filter { !closed.contains($0) }.prefix(3)
        return closed.joined(separator: "、") + " 在这个地区用不了" +
            (open.isEmpty ? "。" : "；" + open.joined(separator: "、") + " 这些能用。")
    }
}

/// The home wall: official vendors and relays apart, one tile per site, usable ones first and the rest folded.
enum Wall {
    static let perGroup = 6

    struct Tile: Identifiable, Equatable {
        let id: String
        let best: KeyItem
        let keys: [KeyItem]
        let state: KeyState
    }

    private static func tiles(_ items: [KeyItem]) -> [Tile] {
        func order(_ a: KeyItem, _ b: KeyItem) -> Bool {
            (a.sortState.kind.rawValue, a.tier.rawValue, -(a.money ?? 0), a.bestSpeed, a.displayName, a.maskedKey)
                < (b.sortState.kind.rawValue, b.tier.rawValue, -(b.money ?? 0), b.bestSpeed, b.displayName, b.maskedKey)
        }
        return Dictionary(grouping: items, by: { $0.missingURL ? $0.id : $0.hostText }).compactMap { id, keys -> Tile? in
            let sorted = keys.sorted(by: order)
            return sorted.first.map { Tile(id: id, best: $0, keys: sorted, state: $0.state) }
        }.sorted { order($0.best, $1.best) }
    }

    static func members(_ items: [KeyItem], official: Bool) -> [KeyItem] {
        items.filter { $0.isKey && $0.isDirect == official }
    }

    /// `shown` fits two rows; when anything is left over the last place is kept for "另外 N 家".
    static func group(_ items: [KeyItem], official: Bool) -> (shown: [Tile], rest: [Tile]) {
        let all = tiles(members(items, official: official))
        let front = all.filter { !$0.best.sortState.broken || $0.best.sortState.kind == .stuck && $0.best.hasMoney }
        let room = all.count > front.count || front.count > perGroup ? perGroup - 1 : perGroup
        let shown = Array(front.prefix(room))
        let taken = Set(shown.map(\.id))
        return (shown, all.filter { !taken.contains($0.id) })
    }

    /// What this group can spend, per currency. Money that cannot be spent and debts are left out;
    /// a balance known to be zero stays, so that zero does not read as unknown.
    static func money(_ items: [KeyItem], official: Bool) -> BalanceSummary {
        BalanceSummary(members(items, official: official).filter {
            ($0.money ?? 0) >= 0 && !($0.state.broken && $0.hasMoney)
        })
    }

    static func counts(_ items: [KeyItem]) -> (usable: Int, limited: Int, untested: Int, broken: Int) {
        // The same sorting as the library's pills, so the two screens never disagree.
        let by = Shelf.counts(items.filter { $0.isKey && !$0.isExtraCopy })
        return (by[.good] ?? 0, by[.limited] ?? 0, by[.untested] ?? 0, (by[.arrears] ?? 0) + (by[.dead] ?? 0))
    }

    /// Unusable keys, one line per site and reason.
    static func problems(_ items: [KeyItem]) -> [Tile] {
        // What the pills and the ring call failed or out of money, and nothing else.
        let bad = items.filter { $0.isKey && !$0.isExtraCopy && [.dead, .arrears].contains(Shelf.bucket($0.state)) }
        return Dictionary(grouping: bad, by: { ($0.missingURL ? $0.id : $0.hostText) + "|" + $0.state.why }).map { id, keys in
            let sorted = keys.sorted { $0.maskedKey < $1.maskedKey }
            return Tile(id: id, best: sorted[0], keys: sorted, state: sorted[0].state)
        }.sorted { ($0.state.kind.rawValue, $0.best.displayName, $0.id) < ($1.state.kind.rawValue, $1.best.displayName, $1.id) }
    }
}

/// A paid account can reach the premium models; a free one only the free ones.
enum Tier: Int, Comparable {
    case paid, unknown, free
    static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }
    var tag: String? { self == .paid ? "付费" : self == .free ? "免费" : nil }
    var sentence: String {
        switch self {
        case .paid: "付费账号：可以用高级模型"
        case .free: "免费账号：可能限速、限模型"
        case .unknown: "付费还是免费查不出来"
        }
    }
}

extension KeyItem {
    /// The owner's own mark wins. Otherwise only evidence counts: money that was paid in, or models refused for lack of it.
    var tier: Tier {
        if tags.contains("付费") { return .paid }
        if tags.contains("免费") { return .free }
        let q = quota
        if isRouter {
            guard let bought = q.details.first(where: { $0.name == Money.accountLine })?.total else { return .unknown }
            return bought > 0 ? .paid : .free
        }
        if let paidIn = q.details.first(where: { $0.name == "充值余额" }) {
            if paidIn.remaining > 0 { return .paid }
            if q.details.contains(where: { $0.name == "有效赠金" && $0.remaining > 0 }) { return .unknown }
        }
        // A call pack is what is left to use, and one refused model is one model: neither says the account is free.
        if hasMoney { return .paid }
        return .unknown
    }
}

/// A stranger's favicon is untrusted input: bounded, a known format, sane dimensions, and re-encoded.
enum IconData {
    static let maxBytes = 600_000
    static let maxSide = 1024
    private static let types: Set<String> = ["public.png", "public.jpeg", "com.compuserve.gif", "com.microsoft.ico", "org.webmproject.webp"]

    /// A small PNG of the picture, or nil if it is not one worth showing.
    static func clean(_ data: Data) -> Data? {
        guard data.count <= maxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?, types.contains(type),
              CGImageSourceGetCount(source) > 0 else { return nil }
        // Every frame of an .ico has its own size; take the largest that is in bounds.
        let frames = (0..<min(CGImageSourceGetCount(source), 16)).compactMap { i -> (Int, Int)? in
            guard let p = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any],
                  let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
                  w >= 16, h >= 16, w <= maxSide, h <= maxSide else { return nil }
            return (i, w)
        }
        guard let best = frames.max(by: { $0.1 < $1.1 }),
              let image = CGImageSourceCreateThumbnailAtIndex(source, best.0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 128] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, nil)
        return CGImageDestinationFinalize(target) ? out as Data : nil
    }
}

/// The library page: every key on the shelf, by site, officials and relays apart.
enum Shelf {
    enum Bucket: String, CaseIterable, Identifiable {
        case good, limited, arrears, untested, dead
        var id: String { rawValue }
        var title: String {
            switch self {
            case .good: "能用"
            case .limited: "受限"
            case .arrears: "欠费"
            case .untested: "未测出"
            case .dead: "失效"
            }
        }
    }

    static func bucket(_ state: KeyState) -> Bucket {
        switch state.kind {
        case .good: .good
        // Grey is only for a relay nobody has tested; a key with no address simply cannot be used.
        case .limited, .stuck, .missing: .limited
        case .empty: .arrears
        case .unverified: .untested
        case .dead: .dead
        }
    }

    static func keys(_ items: [KeyItem]) -> [KeyItem] { items.filter { $0.isKey && !$0.isExtraCopy } }

    /// Keys with nothing proven wrong that still want looking at.
    static func pending(_ items: [KeyItem]) -> (limited: Int, untested: Int) {
        let by = counts(keys(items))
        return (by[.limited] ?? 0, by[.untested] ?? 0)
    }

    static func counts(_ keys: [KeyItem]) -> [Bucket: Int] {
        keys.reduce(into: [:]) { $0[bucket($1.state), default: 0] += 1 }
    }

    /// What the library shows for one category, filter and search. The count and the rows come from this alone.
    struct Results {
        var official: [Group] = []
        var relay: [Group] = []
        var logins: [KeyItem] = []
        var others: [KeyItem] = []
        var count: Int { (official + relay).reduce(0) { $0 + $1.rows.count } + logins.count + others.count }
        var isEmpty: Bool { count == 0 }
    }

    /// `side`: 0 everything, 1 official, 2 relays, 3 logins, 4 other. A state filter is about keys only.
    static func results(_ items: [KeyItem], side: Int, only: Bucket?, search: String, inNotes: Bool) -> Results {
        var out = Results()
        if side == 0 || side == 1 { out.official = groups(items.filter(\.isKey), official: true, only: only, search: search) }
        if side == 0 || side == 2 { out.relay = groups(items.filter(\.isKey), official: false, only: only, search: search) }
        guard only == nil else { return out }
        // Passwords and tokens are never searched; a note's text only when asked.
        func found(_ kinds: [KeyItem.Kind]) -> [KeyItem] {
            items.filter { item in
                kinds.contains(item.kind) && (search.isEmpty
                    || ([item.label, item.username, item.baseURL] + item.tags).contains { $0.localizedCaseInsensitiveContains(search) }
                    || inNotes && item.kind == .note && item.note.localizedCaseInsensitiveContains(search))
            }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        }
        if side == 0 || side == 3 { out.logins = found([.password, .account]) }
        if side == 0 || side == 4 { out.others = found([.token, .note]) }
        return out
    }

    /// The key a group's menu may offer to copy: the first of the rows on screen that works, or none.
    static func best(of rows: [KeyItem]) -> KeyItem? {
        rows.first { $0.state.usable } ?? rows.first { $0.state.secondBest }
    }

    /// Platform name, model name or tag.
    static func matches(_ item: KeyItem, _ search: String) -> Bool {
        let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
        if needle.isEmpty { return true }
        return ([item.displayName, item.hostText, item.label, String(item.maskedKey.suffix(4))] + item.tags + item.offered)
            .contains { $0.lowercased().contains(needle) }
    }

    struct Group: Identifiable, Equatable {
        let id: String
        /// Every key of the site, for the count and the bar.
        let all: [KeyItem]
        /// The rows the current filter and search leave.
        let rows: [KeyItem]
        var usable: Int { all.filter { $0.state.usable }.count }
        var sortedUsable: Int { all.filter { $0.sortState.usable }.count }
    }

    static func groups(_ items: [KeyItem], official: Bool, only: Bucket? = nil, search: String = "") -> [Group] {
        let side = keys(items).filter { $0.isDirect == official }
        return Dictionary(grouping: side, by: { $0.missingURL ? "缺网址" : $0.hostText }).compactMap { id, members -> Group? in
            let sorted = members.sorted {
                ($0.sortState.kind.rawValue, -($0.money ?? 0), $0.maskedKey) < ($1.sortState.kind.rawValue, -($1.money ?? 0), $1.maskedKey)
            }
            let rows = sorted.filter { (only == nil || bucket($0.state) == only) && matches($0, search) }
            return rows.isEmpty ? nil : Group(id: id, all: sorted, rows: rows)
        }.sorted { (-$0.sortedUsable, -$0.all.count, $0.id) < (-$1.sortedUsable, -$1.all.count, $1.id) }
    }
}

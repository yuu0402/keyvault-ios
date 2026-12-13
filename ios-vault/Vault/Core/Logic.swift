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
        if seconds < 0 {
            let days = Int((-seconds / 86_400).rounded(.up))
            return days <= 1 ? "明天内" : "\(days) 天后"
        }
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
        if !answered && (health.state == "error" || ["revoked", "group_revoked", "key_invalid"].contains(usable?.cause ?? "")) {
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
        case "revoked", "group_revoked", "key_invalid": return "key 失效，换一把"
        case "arrears", "quota_used": return "欠费了，充值"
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
    private static func offer(_ item: KeyItem, _ want: Want) -> (model: String, tier: Int)? {
        guard item.state.usable else { return nil }
        let held = item.stability?.models ?? []
        func bad(_ name: String) -> Bool {
            held.contains { $0.name == name && ["blocked", "flaky", "limited", "down"].contains($0.grade) }
        }
        if item.isDirect {
            guard item.directState == .fine else { return nil }
            let money = item.quota.isAvailable && !item.quota.unlimited ? item.quota.remaining : nil
            if let money, money <= 0 { return nil }
            var names = (item.usable?.models ?? []).map(\.name) + (item.usable?.history ?? []).map(\.name)
            names += held.filter { $0.ok > 0 }.map(\.name)
            if names.isEmpty { names = item.models }
            // A vendor key proven by its model list alone has no model to name; it still serves "anything".
            guard let model = names.first(where: { want.matches($0) && !bad($0) }) ?? (names.isEmpty && want == .all ? "" : nil)
            else { return nil }
            // A vendor's own service first; the aggregator ranks with good relays, its reach depends on region.
            let aggregator = item.hostText.hasSuffix("openrouter.ai")
            // Almost empty goes last: it may stop in the middle of a job.
            if item.state.tag == "快没钱" { return (model, 4) }
            return (model, money != nil || item.quota.unlimited ? (aggregator ? 1 : 0) : 2)
        }
        let light = verdict(item).light
        guard light != .red, item.usable?.ok == true else { return nil }
        let names = (item.usable?.models ?? []).filter { want.matches($0.name) && !bad($0.name) }
        guard let model = HomeBoard.representative(names, stability: item.stability)?.name else { return nil }
        return (model, light == .green ? 1 : 3)
    }

    /// Every key that works and serves what is wanted, best first. The home tile, its menu and the copy all use this.
    static func candidates(_ items: [KeyItem], want: Want) -> [KeyItem] {
        items.filter { $0.isKey && !$0.missingURL }.compactMap { item -> (KeyItem, Int, Int, Int)? in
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

    /// What the tile shows and copies: the picked key while it still qualifies, else the best one, else nothing.
    static func choice(_ items: [KeyItem], want: Want, picked: String) -> KeyItem? {
        let all = candidates(items, want: want)
        return all.first { $0.id == picked } ?? all.first
    }

    /// Keys nobody has tried: listed apart, to open and look at, never to copy from the tile.
    static func untried(_ items: [KeyItem]) -> [KeyItem] {
        items.filter { $0.isKey && !$0.missingURL && $0.state.kind == .unverified }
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

/// Can this key be used, as far as anyone has actually seen.
struct KeyState: Equatable {
    enum Kind: Int, Comparable {
        /// A real request answered; never asked (at most the key was checked); cannot be used.
        case good, unverified, stuck, empty, dead, missing
        static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }
    var kind: Kind
    /// The small label on a home tile; nil means a coloured dot is enough.
    var tag: String?
    var why = ""
    var usable: Bool { kind == .good }
    var broken: Bool { kind > .unverified }
    var word: String {
        switch kind {
        case .good: tag ?? "能用"
        case .unverified: tag ?? "没测过"
        case .stuck: "用不了"
        case .empty: tag ?? "没钱了"
        case .dead: tag ?? "失效"
        case .missing: "缺网址"
        }
    }
}

extension KeyItem {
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

    var state: KeyState { state(now: Date()) }

    /// Order matters: switched off, expired, the latest refusal, repeated failures, and only then money and proof.
    func state(now: Date) -> KeyState {
        if missingURL { return KeyState(kind: .missing, tag: "缺网址", why: "缺网址，补上才能用") }
        if quota.platformAvailable == false { return KeyState(kind: .stuck, tag: "停用", why: "站点把它停用了") }
        if [expiresAt, quota.expiresAt].compactMap({ $0 }).contains(where: { $0 <= now }) {
            return KeyState(kind: .dead, tag: "过期了", why: "已经过期，换一把")
        }
        // A balance read after a refusal proves the key (or the top-up) again.
        func overtaken(_ at: Date?) -> Bool {
            guard quota.isAvailable, !quota.stale else { return false }
            guard let at else { return true }
            return (quota.lastSuccessAt ?? quota.checkedAt).map { $0 > at } ?? false
        }
        let keyCauses = ["revoked", "key_invalid"], moneyCauses = ["arrears", "quota_used"]
        var cause: String?
        if let usable, !usable.ok, usable.cause != "too_large" {  // a size refusal is about one request
            let named = usable.cause ?? "bad_request"
            let outdated = overtaken(usable.at) && (keyCauses.contains(named) || moneyCauses.contains(named) && hasMoney)
            if !outdated { cause = named }
        }
        if cause == nil && health.state == "error" && !overtaken(health.checkedAt)
            && (usable?.ok != true || (health.checkedAt ?? .distantPast) > (usable?.at ?? .distantPast)) {
            cause = "key_invalid"
        }
        if let cause {
            if keyCauses.contains(cause) || cause == "group_revoked" && !hasMoney {
                return KeyState(kind: .dead, tag: "失效", why: "Key 失效了，换一把")
            }
            if moneyCauses.contains(cause) && !hasMoney {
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
            if !hasPack { return KeyState(kind: .empty, tag: "没钱了", why: "没钱了，充值以后才能用") }
        }
        if !chatted && isDirect {
            // A vendor key is never grey: either a real model list came back for it, or it cannot be used.
            guard usable?.ok == true, usable?.listed == true else {
                return KeyState(kind: .stuck, tag: "没验过", why: "还没拿到过模型列表，下次查余额时会再验")
            }
        }
        if !chatted && !isDirect {
            return usable?.ok == true || quota.isAvailable && !quota.stale
                ? KeyState(kind: .unverified, tag: "只验过", why: "只验过钥匙或余额，还没发过对话")
                : KeyState(kind: .unverified, tag: "没测过", why: "还没测过能不能用")
        }
        // It works; a short word warns about what may still get in the way.
        if money != nil && !hasMoney && hasPack { return KeyState(kind: .good, tag: "剩次数", why: "钱花完了，只剩赠送的次数") }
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
            (a.state.kind.rawValue, a.tier.rawValue, -(a.money ?? 0), a.bestSpeed, a.displayName, a.maskedKey)
                < (b.state.kind.rawValue, b.tier.rawValue, -(b.money ?? 0), b.bestSpeed, b.displayName, b.maskedKey)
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
        let front = all.filter { !$0.state.broken || $0.state.kind == .stuck && $0.best.hasMoney }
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

    static func counts(_ items: [KeyItem]) -> (usable: Int, untested: Int, broken: Int) {
        let states = items.filter { $0.isKey && !$0.isExtraCopy }.map(\.state)
        return (states.filter(\.usable).count, states.filter { $0.kind == .unverified }.count, states.filter(\.broken).count)
    }

    /// Unusable keys, one line per site and reason.
    static func problems(_ items: [KeyItem]) -> [Tile] {
        let bad = items.filter { $0.isKey && !$0.isExtraCopy && $0.state.broken }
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
        case .free: "免费账号：只能用免费模型"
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
            if q.details.contains(where: { $0.name == "有效赠金" && $0.remaining > 0 }) { return .free }
        }
        if money != nil && !hasMoney && q.details.contains(where: { ["次", "积分", "tokens"].contains($0.unit) && $0.remaining > 0 }) {
            return .free
        }
        if hasMoney { return .paid }
        if usable?.ok == true && usable?.failed.contains(where: { ["arrears", "quota_used"].contains($0.cause) }) == true {
            return .free
        }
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
        case .stuck, .missing: .limited
        case .empty: .arrears
        case .unverified: .untested
        case .dead: .dead
        }
    }

    static func keys(_ items: [KeyItem]) -> [KeyItem] { items.filter { $0.isKey && !$0.isExtraCopy } }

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
    static func best(of rows: [KeyItem]) -> KeyItem? { rows.first { $0.state.usable } }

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
    }

    static func groups(_ items: [KeyItem], official: Bool, only: Bucket? = nil, search: String = "") -> [Group] {
        let side = keys(items).filter { $0.isDirect == official }
        return Dictionary(grouping: side, by: { $0.missingURL ? "缺网址" : $0.hostText }).compactMap { id, members -> Group? in
            let sorted = members.sorted {
                ($0.state.kind.rawValue, -($0.money ?? 0), $0.maskedKey) < ($1.state.kind.rawValue, -($1.money ?? 0), $1.maskedKey)
            }
            let rows = sorted.filter { (only == nil || bucket($0.state) == only) && matches($0, search) }
            return rows.isEmpty ? nil : Group(id: id, all: sorted, rows: rows)
        }.sorted { (-$0.usable, -$0.all.count, $0.id) < (-$1.usable, -$1.all.count, $1.id) }
    }
}

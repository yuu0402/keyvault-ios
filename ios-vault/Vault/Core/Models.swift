import Foundation

// Wire models for docs/key-vault-v5-api.md. Decoding is lenient on optional fields
// so an older or newer Mac service never blanks the whole screen.

enum Wire {
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let isoFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func date(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return iso.date(from: raw) ?? isoFraction.date(from: raw)
    }

    static func string(_ date: Date?) -> String? { date.map { iso.string(from: $0) } }
}

extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, _ fallback: T) -> T {
        ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
    }

    func optional<T: Decodable>(_ key: Key) -> T? {
        (try? decodeIfPresent(T.self, forKey: key)) ?? nil
    }

    func date(_ key: Key) -> Date? { Wire.date(optional(key)) }

    func number(_ key: Key) -> Double? {
        if let v: Double = optional(key) { return v.isFinite ? v : nil }
        return nil
    }
}

struct KeyItem: Decodable, Identifiable, Hashable {
    enum Kind: String, Decodable { case apiKey = "api_key", account, password, token, note }

    struct Health: Decodable, Hashable {
        var state = "unknown"
        var detail = ""
        var checkedAt: Date?
        enum CodingKeys: String, CodingKey { case state, detail, checkedAt = "checked_at" }
        init() {}
        init(state: String, detail: String = "", checkedAt: Date? = nil) {
            self.state = state; self.detail = detail; self.checkedAt = checkedAt
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            state = c.value(.state, "unknown")
            detail = Plain.text(c.value(.detail, ""))
            checkedAt = c.date(.checkedAt)
        }
    }

    struct QuotaPoint: Decodable, Hashable, Identifiable {
        var at: Date
        var remaining: Double?
        var used: Double?
        var resetAt: Date?
        var id: Date { at }
        enum CodingKeys: String, CodingKey { case at, remaining, used, resetAt = "reset_at" }
        init(at: Date, remaining: Double?, used: Double?) { self.at = at; self.remaining = remaining; self.used = used }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            guard let at = c.date(.at) else {
                throw DecodingError.dataCorruptedError(forKey: .at, in: c, debugDescription: "date")
            }
            self.at = at
            resetAt = c.date(.resetAt)
            remaining = c.number(.remaining)
            used = c.number(.used)
        }
    }

    struct BalanceEvent: Decodable, Hashable {
        var at: String
        var text: String
    }

    struct QuotaDetail: Decodable, Hashable {
        var name: String
        var unit: String
        var remaining: Double
        var used: Double?
        var total: Double?
        var reset_at: String?
        var expires_at: String?
    }

    struct Quota: Decodable, Hashable {
        var vendor: String?
        var name: String?
        var resetAt: Date?
        var platformAvailable: Bool?
        /// The Mac's name for the account behind the key, when the vendor says it.
        var account: String?
        var limitedBy: String?
        var lastSuccessAt: Date?
        var cooldownUntil: Date?
        var manualAfter: Date?
        var retryAt: Date?
        var stale = false
        var details: [QuotaDetail] = []
        var state = "unchecked"
        var display = ""
        var kind: String?
        var unit: String?
        var remaining: Double?
        var used: Double?
        var total: Double?
        var unlimited = false
        var percentLeft: Double?
        var checkedAt: Date?
        var expiresAt: Date?
        var reason = ""
        var delta: Double?
        var today: Double?
        var days: Double?
        var events: [BalanceEvent] = []
        var history: [QuotaPoint] = []
        enum CodingKeys: String, CodingKey {
            case vendor, name, details, resetAt = "reset_at"
            case platformAvailable = "platform_available", lastSuccessAt = "last_success_at"
            case cooldownUntil = "cooldown_until", manualAfter = "manual_after", retryAt = "retry_at", stale
            case delta, today, days, events, account
            case limitedBy = "limited_by"
            case state, display, kind, unit, remaining, used, total, unlimited, reason, history
            case percentLeft = "percent_left", checkedAt = "checked_at", expiresAt = "expires_at"
        }
        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            state = c.value(.state, "unchecked")
            display = Plain.text(c.value(.display, ""))
            kind = c.optional(.kind)
            unit = c.optional(.unit)
            remaining = c.number(.remaining)
            used = c.number(.used)
            total = c.number(.total)
            unlimited = c.value(.unlimited, false)
            percentLeft = c.number(.percentLeft)
            checkedAt = c.date(.checkedAt)
            expiresAt = c.date(.expiresAt)
            reason = Plain.text(c.value(.reason, ""))
            vendor = c.optional(.vendor)
            stale = c.value(.stale, false)
            platformAvailable = c.optional(.platformAvailable)
            lastSuccessAt = c.date(.lastSuccessAt)
            cooldownUntil = c.date(.cooldownUntil)
            manualAfter = c.date(.manualAfter)
            retryAt = c.date(.retryAt)
            name = c.optional(.name)
            resetAt = c.date(.resetAt)
            details = (c.optional(.details) as [Lossy<QuotaDetail>]?)?.compactMap(\.value) ?? []
            account = c.optional(.account); limitedBy = c.optional(.limitedBy)
            delta = c.number(.delta); today = c.number(.today); days = c.number(.days)
            events = c.value(.events, [])
            history = (c.optional(.history) as [Lossy<QuotaPoint>]?)?.compactMap(\.value) ?? []
        }

        var isAvailable: Bool { state == "available" }

        /// 0...1 when the service reports enough to draw a meter.
        var fractionLeft: Double? {
            if unlimited { return 1 }
            if let p = percentLeft { return min(1, max(0, p / 100)) }
            if let r = remaining, let t = total, t > 0 { return min(1, max(0, r / t)) }
            return nil
        }
    }

    struct Evidence: Decodable, Hashable, Identifiable {
        var name = ""
        var result = "skip"
        var detail = ""
        var id: String { name + result + detail }
        init(name: String, result: String, detail: String) { self.name = name; self.result = result; self.detail = detail }
        enum CodingKeys: String, CodingKey { case name, result, detail }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.value(.name, "")
            result = c.value(.result, "skip")
            detail = c.value(.detail, "")
        }
    }

    struct ProbeEvent: Decodable, Hashable, Identifiable {
        var at: Date
        var verdict: String
        var id: Date { at }
        enum CodingKeys: String, CodingKey { case at, verdict }
        init(at: Date, verdict: String) { self.at = at; self.verdict = verdict }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            guard let at = c.date(.at) else {
                throw DecodingError.dataCorruptedError(forKey: .at, in: c, debugDescription: "date")
            }
            self.at = at
            verdict = c.value(.verdict, "unchecked")
        }
    }

    struct Probe: Decodable, Hashable {
        var verdict = "unchecked"
        var summary = ""
        var model = ""
        var checkedAt: Date?
        var score: Double?
        var evidence: [Evidence] = []
        var inputTokens: Int?
        var outputTokens: Int?
        var latencyMs: Int?
        var history: [ProbeEvent] = []
        enum CodingKeys: String, CodingKey {
            case verdict, summary, model, score, evidence, history
            case checkedAt = "checked_at", inputTokens = "input_tokens"
            case outputTokens = "output_tokens", latencyMs = "latency_ms"
        }
        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            verdict = c.value(.verdict, "unchecked")
            summary = c.value(.summary, "")
            model = c.value(.model, "")
            checkedAt = c.date(.checkedAt)
            score = c.number(.score)
            evidence = (c.optional(.evidence) as [Lossy<Evidence>]?)?.compactMap(\.value) ?? []
            inputTokens = c.optional(.inputTokens)
            outputTokens = c.optional(.outputTokens)
            latencyMs = c.optional(.latencyMs)
            history = (c.optional(.history) as [Lossy<ProbeEvent>]?)?.compactMap(\.value) ?? []
        }
    }

    struct InUse: Decodable, Hashable {
        var claude = false
        var codex = false
        enum CodingKeys: String, CodingKey { case claude, codex }
        init() {}
        init(claude: Bool, codex: Bool) { self.claude = claude; self.codex = codex }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            claude = c.value(.claude, false)
            codex = c.value(.codex, false)
        }
        var any: Bool { claude || codex }
    }

    struct AccountStatus: Decodable, Hashable {
        var state = "unknown"
        enum CodingKeys: String, CodingKey { case state }
        init(state: String) { self.state = state }
        init(from decoder: Decoder) throws {
            state = try decoder.container(keyedBy: CodingKeys.self).value(.state, "unknown")
        }
        var caption: String {
            switch state {
            case "signed_in": "Mac 上已登录"
            case "signed_out": "Mac 上未登录"
            default: "登录状态未确认"
            }
        }
    }

    var id: String
    var kind: Kind = .apiKey
    var label = ""
    var username = ""
    var provider = "other"
    var protocolName = "openai"
    var baseURL = ""
    var maskedKey = ""
    var tags: [String] = []
    var note = ""
    var createdAt: Date?
    var updatedAt: Date?
    var lastUsedAt: Date?
    var expiresAt: Date?
    var testable = false
    /// One of the phone's own keys the owner lets a pull ask about again.
    var pullAllowed = false
    var keyType = "auto"
    var fingerprints: [Fingerprint] = []
    var authorization: Fingerprint?
    var risks: [Fingerprint] {
        let flagged = fingerprints.filter { $0.risk }
        return flagged.filter { $0.verdict != "unavailable" } + flagged.filter { $0.verdict == "unavailable" }
    }
    func fingerprint(_ name: String) -> Fingerprint? { fingerprints.first { $0.model == name } }
    struct Usable: Decodable, Hashable {
        struct Model: Decodable, Hashable {
            var name: String
            var firstMs: Int?
            var ms: Int?
            var at: String?
            enum CodingKeys: String, CodingKey { case name, ms, at, firstMs = "first_ms" }
            var speed: Int? { firstMs ?? ms }
        }
        struct Failure: Decodable, Hashable {
            var name = ""
            var title = ""
            var cause = ""
            enum CodingKeys: String, CodingKey { case name, title, cause }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                name = c.value(.name, "")
                title = Plain.text(c.value(.title, ""))
                cause = c.value(.cause, "")
            }
        }
        var ok = false
        /// A vendor returned a real model list for this key.
        var listed: Bool?
        var title = ""
        var detail = ""
        var action = ""
        var cause: String?
        var at: Date?
        var models: [Model] = []
        var failed: [Failure] = []
        /// Models that answered an earlier check but were not confirmed by the latest one.
        var history: [Model] = []
        var sent: Int?
        enum CodingKeys: String, CodingKey { case ok, title, detail, action, cause, at, models, failed, history, sent, listed }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            ok = c.value(.ok, false)
            listed = c.optional(.listed)
            title = Plain.text(c.value(.title, ""))
            detail = Plain.text(c.value(.detail, ""))
            action = Plain.text(c.value(.action, ""))
            cause = c.optional(.cause)
            at = c.date(.at)
            models = c.value(.models, [])
            failed = c.value(.failed, [])
            history = c.value(.history, [])
            sent = c.optional(.sent)
        }
    }
    /// The Mac's last free read that settled whether the site still takes this key.
    struct Alive: Decodable, Hashable {
        var at: Date?
        var ok = false
        var cause: String?
        enum CodingKeys: String, CodingKey { case at, ok, cause }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            at = c.date(.at)
            ok = c.value(.ok, false)
            cause = c.optional(.cause)
        }
    }
    var alive: Alive?
    /// What the last free read came to, conclusive or not.
    struct LastTry: Decodable, Hashable {
        var at: Date?
        var result = ""
        var proof: Date?
        var misses = 0
        var grace = false
        enum CodingKeys: String, CodingKey { case at, result, proof, misses, grace }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            at = c.date(.at)
            result = c.value(.result, "")
            proof = c.date(.proof)
            misses = c.value(.misses, 0)
            grace = c.value(.grace, false)
        }
    }
    var lastTry: LastTry?
    struct Route: Decodable, Hashable { var path: String; var style: String }
    struct Routes: Decodable, Hashable { var plain: Route; var named: Route }
    var routes: Routes?
    var usable: Usable?
    /// Repeated small requests per model: one answer does not show whether a line holds up.
    struct Stability: Decodable, Hashable {
        struct Model: Decodable, Hashable {
            var name = ""
            var ok = 0
            var sent = 0
            var breaks = 0
            var grade = ""
            var title = ""
            var firstMs: Int?
            var at: String?
            var cause = ""
            enum CodingKeys: String, CodingKey { case name, ok, sent, breaks, grade, title, at, cause, firstMs = "first_ms" }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                name = c.value(.name, "")
                ok = c.value(.ok, 0)
                sent = c.value(.sent, 0)
                breaks = c.value(.breaks, 0)
                grade = c.value(.grade, "")
                title = Plain.text(c.value(.title, ""))
                firstMs = c.optional(.firstMs)
                at = c.optional(.at)
                cause = c.value(.cause, "")
            }
        }
        var grade = ""
        var title = ""
        var rank = 2
        var ok = 0
        var sent = 0
        var breaks = 0
        var blocked = 0
        var at: Date?
        var models: [Model] = []
        enum CodingKeys: String, CodingKey { case grade, title, rank, ok, sent, breaks, blocked, at, models }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            grade = c.value(.grade, "")
            title = Plain.text(c.value(.title, ""))
            rank = c.value(.rank, 2)
            ok = c.value(.ok, 0)
            sent = c.value(.sent, 0)
            breaks = c.value(.breaks, 0)
            blocked = c.value(.blocked, 0)
            at = c.date(.at)
            models = c.value(.models, [])
        }
    }
    var stability: Stability?
    /// An ordinary request was refused as too large (413).
    struct SizeLimit: Decodable, Hashable { var at = ""; var model = "" }
    var sizeLimit: SizeLimit?
    /// What a stability test would ask, decided by the Mac. Empty: nothing to test.
    var stabilityPlan: [String] = []
    struct FingerprintDay: Decodable, Hashable { var models: [String] = []; var requests = 0 }
    var fingerprintToday: FingerprintDay?
    var runs: [RunPoint] = []
    var apiBase: String?
    var duplicateOf: String?
    var watchRequested: Bool?
    var watch = false
    var hasBalanceToken = false
    var isRelay = false
    var directoryEntry = false
    var loginOnly = false
    /// How complete the model list is, when it was last read and when last tried.
    struct Catalog: Decodable, Hashable {
        var state: String
        var lastSuccessAt: Date?
        var lastAttemptAt: Date?
        enum CodingKeys: String, CodingKey { case state, lastSuccessAt = "last_success_at", lastAttemptAt = "last_attempt_at" }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            state = c.value(.state, "")
            lastSuccessAt = c.date(.lastSuccessAt)
            lastAttemptAt = c.date(.lastAttemptAt)
        }
    }
    var catalog: Catalog?
    var models: [String] = []
    var health = Health()
    var quota = Quota()
    var probe = Probe()
    var inUse = InUse()
    var accountStatus: AccountStatus?

    enum CodingKeys: String, CodingKey {
        case id, kind, label, provider, tags, note, models, health, quota, probe
        case protocolName = "protocol", baseURL = "base_url", maskedKey = "masked_key"
        case createdAt = "created_at", updatedAt = "updated_at", lastUsedAt = "last_used_at"
        case catalog = "models_status"
        case username
        case fingerprints, authorization, keyType = "key_type"
        case runs, testable, pullAllowed = "pull_allowed", alive, lastTry = "last_try", usable, routes, stability, fingerprintToday = "fingerprint_today", stabilityPlan = "stability_plan", sizeLimit = "size_limit"
        case apiBase = "api_base", duplicateOf = "duplicate_of", watchRequested = "watch_requested"
        case watch, hasBalanceToken = "has_balance_token"
        case expiresAt = "expires_at", isRelay = "is_relay", inUse = "in_use"
        case accountStatus = "account_status"
        case directoryEntry = "directory_entry", loginOnly = "login_only"
    }

    init(id: String) { self.id = id }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = c.value(.kind, .apiKey)
        label = c.value(.label, "")
        username = c.value(.username, "")
        provider = c.value(.provider, "other")
        protocolName = c.value(.protocolName, provider == "anthropic" ? "anthropic" : "openai")
        baseURL = c.value(.baseURL, "")
        maskedKey = c.value(.maskedKey, "")
        tags = c.value(.tags, [])
        note = c.value(.note, "")
        createdAt = c.date(.createdAt)
        updatedAt = c.date(.updatedAt)
        lastUsedAt = c.date(.lastUsedAt)
        expiresAt = c.date(.expiresAt)
        testable = c.value(.testable, false)
        pullAllowed = c.value(.pullAllowed, false)
        alive = c.optional(.alive)
        lastTry = c.optional(.lastTry)
        usable = c.optional(.usable)
        routes = c.optional(.routes)
        stability = c.optional(.stability)
        stabilityPlan = c.value(.stabilityPlan, [])
        sizeLimit = c.optional(.sizeLimit)
        keyType = c.value(.keyType, "auto")
        fingerprints = c.value(.fingerprints, [])
        authorization = c.optional(.authorization)
        runs = (c.optional(.runs) as [Lossy<RunPoint>]?)?.compactMap(\.value) ?? []
        apiBase = c.optional(.apiBase)
        duplicateOf = c.optional(.duplicateOf)
        watchRequested = c.optional(.watchRequested)
        watch = c.value(.watch, false)
        hasBalanceToken = c.value(.hasBalanceToken, false)
        isRelay = c.value(.isRelay, false)
        directoryEntry = c.value(.directoryEntry, false)
        loginOnly = c.value(.loginOnly, false)
        models = c.value(.models, [])
        catalog = c.optional(.catalog)
        health = c.value(.health, Health())
        quota = c.value(.quota, Quota())
        if URL(string: baseURL)?.host?.hasSuffix("openrouter.ai") == true && quota.state == "available"
            && !(quota.kind == "spendable" && quota.details.contains { $0.name == Money.accountLine }) {
            quota = Quota()
            quota.state = "pending"
            quota.display = "待刷新"
        }
        fingerprintToday = c.optional(.fingerprintToday)
        probe = c.value(.probe, Probe())
        inUse = c.value(.inUse, InUse())
        accountStatus = c.optional(.accountStatus)
    }
}

/// Decodes one array element without failing the whole array.
struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

struct VaultAlert: Decodable, Identifiable, Hashable {
    var id: String
    var kind = ""
    var severity = "info"
    var itemID: String?
    var sourceID: String?
    var title = ""
    var detail = ""
    var at: Date?
    enum CodingKeys: String, CodingKey {
        case id, kind, severity, title, detail, at
        case itemID = "item_id", sourceID = "source_id"
    }
    init(id: String, kind: String, severity: String, itemID: String?, title: String, detail: String, at: Date?) {
        self.id = id; self.kind = kind; self.severity = severity; self.itemID = itemID
        self.title = title; self.detail = detail; self.at = at
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = c.value(.kind, "")
        severity = c.value(.severity, "info")
        itemID = c.optional(.itemID)
        sourceID = c.optional(.sourceID)
        title = c.value(.title, "")
        detail = c.value(.detail, "")
        at = c.date(.at)
    }
}

struct VaultSource: Decodable, Identifiable, Hashable {
    var id: String
    var label = ""
    var host = ""
    var path = ""
    var state = "never"
    var detail = ""
    var syncedAt: Date?
    var changedAt: Date?
    var size: Int?
    var fingerprint = ""
    var itemID: String?
    enum CodingKeys: String, CodingKey {
        case id, label, host, path, state, detail, size, fingerprint
        case syncedAt = "synced_at", changedAt = "changed_at", itemID = "item_id"
    }
    init(id: String) { self.id = id }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = c.value(.label, "")
        host = c.value(.host, "")
        path = c.value(.path, "")
        state = c.value(.state, "never")
        detail = c.value(.detail, "")
        syncedAt = c.date(.syncedAt)
        changedAt = c.date(.changedAt)
        size = c.optional(.size)
        fingerprint = c.value(.fingerprint, "")
        itemID = c.optional(.itemID)
    }
}

struct VaultPrefs: Decodable, Hashable {
    var refreshMinutes = 60
    var lowQuotaPercent = 20
    var staleDays = 30
    var expiryDays = 14
    var macNotify = true
    var dailyCheck = true
    var dailyHour = 9
    enum CodingKeys: String, CodingKey {
        case refreshMinutes = "refresh_minutes"
        case lowQuotaPercent = "low_quota_percent", staleDays = "stale_days", expiryDays = "expiry_days"
        case macNotify = "mac_notify", dailyCheck = "daily_check", dailyHour = "daily_hour"
    }
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        refreshMinutes = c.value(.refreshMinutes, 60)
        lowQuotaPercent = c.value(.lowQuotaPercent, 20)
        staleDays = c.value(.staleDays, 30)
        expiryDays = c.value(.expiryDays, 14)
        macNotify = c.value(.macNotify, true)
        dailyCheck = c.value(.dailyCheck, true)
        dailyHour = c.value(.dailyHour, 9)
    }
    var body: [String: Any] {
        ["refresh_minutes": refreshMinutes, "low_quota_percent": lowQuotaPercent, "stale_days": staleDays, "expiry_days": expiryDays,
         "mac_notify": macNotify, "daily_check": dailyCheck, "daily_hour": dailyHour]
    }
}

struct Overview: Decodable {
    struct Server: Decodable {
        var version = ""
        var build: Int?
        var localOnly = false
        var lastDailyRun: Date?
        var directoryLinking = false
        enum CodingKeys: String, CodingKey { case localOnly = "local_only", version, build, lastDailyRun = "last_daily_run", directoryLinking = "directory_linking" }
        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            localOnly = c.value(.localOnly, false)
            version = c.value(.version, "")
            build = c.optional(.build)
            lastDailyRun = c.date(.lastDailyRun)
            directoryLinking = c.value(.directoryLinking, false)
        }
    }
    var server = Server()
    var items: [KeyItem] = []
    var alerts: [VaultAlert] = []
    var sources: [VaultSource] = []
    var settings = VaultPrefs()
    var hosts: [String] = []
    enum CodingKeys: String, CodingKey { case server, items, alerts, sources, settings, hosts }
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        server = c.value(.server, Server())
        // The key list itself is required: without it this is not a v5 service.
        items = try c.decode([Lossy<KeyItem>].self, forKey: .items).compactMap(\.value)
        alerts = (c.optional(.alerts) as [Lossy<VaultAlert>]?)?.compactMap(\.value) ?? []
        sources = (c.optional(.sources) as [Lossy<VaultSource>]?)?.compactMap(\.value) ?? []
        settings = c.value(.settings, VaultPrefs())
        hosts = c.value(.hosts, [])
    }
}

struct RevealedKey: Decodable {
    let apiKey: String
    let baseURL: String
    enum CodingKeys: String, CodingKey { case apiKey = "api_key", baseURL = "base_url" }
}

struct RunPoint: Hashable, Decodable {
    var at: String
    var model: String
    var kind: String
    var ok: Bool
    var verdict: String
    var reason: String
    var latency_ms: Int?
    var first_ms: Int?
    var input_tokens: Int?
    var output_tokens: Int?
    var date: Date { Wire.date(at) ?? .distantPast }
}

struct TestResult: Decodable, Hashable {
    var ok = false
    var reply = ""
    var message = ""
    var firstMs: Int?
    var verdict = "insufficient"
    var reason = ""
    var modelReported = ""
    var latencyMs: Int?
    var inputTokens: Int?
    var outputTokens: Int?
    var finish = ""
    enum CodingKeys: String, CodingKey {
        case ok, reply, message, finish, verdict, reason, firstMs = "first_ms"
        case modelReported = "model_reported", latencyMs = "latency_ms"
        case inputTokens = "input_tokens", outputTokens = "output_tokens"
    }
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.value(.ok, false)
        reply = c.value(.reply, "")
        message = c.value(.message, "")
        firstMs = c.optional(.firstMs)
        verdict = c.value(.verdict, "insufficient")
        reason = Plain.text(c.value(.reason, ""))
        modelReported = c.value(.modelReported, "")
        latencyMs = c.optional(.latencyMs)
        inputTokens = c.optional(.inputTokens)
        outputTokens = c.optional(.outputTokens)
        finish = c.value(.finish, "")
    }
}

struct Fingerprint: Decodable, Hashable {
    var model: String
    var verdict: String
    var summary: String
    var checked_at: String
    var evidence: [String]?
    var candidate: String?
    var latency_ms: Int?
    var first_ms: Int?
    var status: Int?
    var date: Date? { Wire.date(checked_at) }
    var risk: Bool { ["suspect", "swapped", "downgraded", "unavailable"].contains(verdict) }
    var badge: String { verdict == "match" ? "真 · 吻合" : verdict == "downgraded" ? "疑似降级" :
        verdict == "unavailable" ? "不可用" : verdict == "verified" ? "已验权 ✓" :
        verdict == "invalid" ? "无效" : verdict == "denied" ? "无权限" :
        verdict == "swapped" ? "疑似冒充" : verdict == "suspect" ? "可疑" : verdict == "unknown" ? "未确认" : "证据不足" }
}

struct KeyDraft: Equatable {
    var keyType = "auto"
    var directoryID: String?
    var label = ""
    var provider = "anthropic"
    var baseURL = ""
    var apiKey = ""
    var watch = true
    var balanceToken = ""
    var balanceUser = ""
    var balanceMode = "self"
    var balanceUnit = ""
    var balanceScale = ""
    var removeToken = false
    var tags: [String] = []
    var note = ""
    var expiresAt: Date?

    init() {}
    init(_ item: KeyItem) {
        keyType = item.keyType
        watch = item.directoryEntry || (item.watchRequested ?? item.watch)
        directoryID = item.directoryEntry && !item.loginOnly ? item.id : nil
        label = item.label; provider = item.provider; baseURL = item.baseURL
        tags = item.tags; note = item.note; expiresAt = item.expiresAt
    }

    var hasTokenInput: Bool { !balanceToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var needsToken: Bool {
        !removeToken && !hasTokenInput && (balanceMode != "self" || !balanceUnit.isEmpty ||
            !balanceUser.isEmpty || !balanceScale.isEmpty)
    }

    /// Body for create: every field. Body for update: only what changed.
    func body(comparedTo old: KeyItem?, linkDirectory: Bool = false) -> [String: Any] {
        var out: [String: Any] = [:]
        let url = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if keyType != (old?.keyType ?? "auto") { out["key_type"] = keyType }
        if !url.isEmpty && (old?.baseURL.isEmpty == true || (old?.watchRequested ?? old?.watch) != watch) {
            out["watch"] = watch
        }
        if removeToken {
            out["balance_token"] = NSNull()
        } else if !balanceToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out["balance_token"] = balanceToken.trimmingCharacters(in: .whitespacesAndNewlines)
            out["balance_mode"] = balanceMode
            if balanceMode == "self", !balanceUnit.isEmpty {
                out["balance_unit"] = balanceUnit
                out["balance_scale"] = Int(balanceScale) ?? 0
            }
            if !balanceUser.isEmpty { out["balance_user"] = balanceUser }
        }
        guard let old else {
            out.merge(["kind": "api_key", "label": name, "provider": provider, "base_url": url,
                   "api_key": key, "tags": tags, "note": note]) { _, new in new }
            out["expires_at"] = Wire.string(expiresAt) ?? NSNull()
            if linkDirectory, let directoryID { out["directory_id"] = directoryID }
            return out
        }
        if name != old.label { out["label"] = name }
        if provider != old.provider { out["provider"] = provider }
        if url != old.baseURL { out["base_url"] = url }
        if !key.isEmpty { out["api_key"] = key }
        if tags != old.tags { out["tags"] = tags }
        if note != old.note { out["note"] = note }
        if expiresAt != old.expiresAt { out["expires_at"] = Wire.string(expiresAt) ?? NSNull() }
        return out
    }
}

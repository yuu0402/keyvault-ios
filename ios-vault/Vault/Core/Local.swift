import CryptoKit
import Foundation
import Security

// The part that works with no backend at all: credentials the owner types in, kept encrypted on this phone.

// MARK: - A backend the user chooses

/// The address of one's own sync server. Nothing is preset; public addresses must use HTTPS.
struct BackendAddress: Equatable {
    let scheme: String
    let host: String
    let port: Int

    init?(_ text: String) {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return nil }
        if !raw.contains("://") {
            let bare = raw.split(separator: "/").first.map(String.init) ?? raw
            raw = (Self.isPrivate(bare.split(separator: ":").first.map(String.init) ?? bare) ? "http://" : "https://") + raw
        }
        guard let parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return nil }
        // Plain HTTP only where the traffic stays on one's own network or tunnel.
        guard scheme == "https" || Self.isPrivate(host) else { return nil }
        let port = parts.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(port) else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = port
    }

    var text: String { scheme + "://" + host + (port == (scheme == "https" ? 443 : 80) ? "" : ":\(port)") }

    /// Loopback, home networks, link-local names and Tailscale's own range.
    static func isPrivate(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") { return true }
        let n = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard n.count == 4, host.split(separator: ".", omittingEmptySubsequences: false).count == 4 else { return false }
        return n[0] == 10 || n[0] == 127 || n[0] == 192 && n[1] == 168 || n[0] == 172 && (16...31).contains(n[1])
            || n[0] == 100 && (64...127).contains(n[1]) || n[0] == 169 && n[1] == 254
    }
}

// MARK: - Encrypted local store

/// One credential as stored on the phone. The secret never leaves this file except to the clipboard,
/// to the vendor it belongs to, or to the owner's own backup.
struct LocalItem: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case apiKey = "api_key", password, token, note
        var id: String { rawValue }
        var title: String {
            switch self {
            case .apiKey: "AI Key"
            case .password: "账号密码"
            case .token: "密钥 / Token"
            case .note: "备注"
            }
        }
    }

    var id = "local-" + UUID().uuidString.lowercased()
    var kind = Kind.apiKey
    var name = ""
    var provider = "other"
    var url = ""
    var username = ""
    var secret = ""
    var note = ""
    var tags: [String] = []
    var createdAt = Date()
    var updatedAt = Date()
    /// What the last free check saw, in the same shape the backend sends it.
    var checked: Data?
    /// The address the owner agreed to send this key to. Nothing leaves the phone without it.
    var consent: String?

    var masked: String {
        secret.count >= 12 ? "••••…" + secret.suffix(4) : secret.isEmpty ? "" : "••••"
    }

    /// The item as the screens read it, whether it came from a backend or from this phone.
    func view() throws -> KeyItem {
        let stamp = ISO8601DateFormatter()
        var out: [String: Any] = [:]
        if let checked, let seen = try? JSONSerialization.jsonObject(with: checked) as? [String: Any] { out = seen }
        out.merge([
            "id": id, "kind": kind.rawValue, "label": name, "provider": provider, "base_url": url,
            "username": username, "masked_key": masked, "note": kind == .note ? secret : note, "tags": tags,
            "created_at": stamp.string(from: createdAt), "updated_at": stamp.string(from: updatedAt),
        ]) { _, new in new }
        if kind == .apiKey {
            if out["health"] == nil { out["health"] = ["state": url.isEmpty ? "missing_url" : "unknown"] }
            // The backend's test buttons never apply: a phone's own key is read only through its own, confirmed, action.
            out["testable"] = false
            out["pull_allowed"] = consent != nil && consent == LocalCheck.destinations(url).joined(separator: ",")
            out["is_relay"] = !Station.isOfficial(host: URL(string: url)?.host ?? "")
        }
        return try JSONDecoder().decode(KeyItem.self, from: JSONSerialization.data(withJSONObject: out))
    }
}

protocol SecretKeySource: Sendable {
    func key() throws -> SymmetricKey
}

struct FixedKey: SecretKeySource {
    let value: SymmetricKey
    func key() throws -> SymmetricKey { value }
}

/// A random key that lives in this device's Keychain and nowhere else.
struct KeychainKey: SecretKeySource {
    let service: String

    func key() throws -> SymmetricKey {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: "v1", kSecAttrSynchronizable as String: false,
                                    kSecUseDataProtectionKeychain as String: true]
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &found)
        if status == errSecSuccess, let data = found as? Data, data.count == 32 { return SymmetricKey(data: data) }
        guard status == errSecItemNotFound else { throw VaultFault.keychain }
        let fresh = SymmetricKey(size: .bits256)
        query[kSecValueData as String] = fresh.withUnsafeBytes { Data($0) }
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw VaultFault.keychain }
        return fresh
    }
}

/// AES-GCM over the whole list. A file that cannot be read is reported, never replaced.
final class LocalStore: @unchecked Sendable {
    let file: URL
    private let source: any SecretKeySource
    private let lock = NSLock()

    init(file: URL, key: any SecretKeySource) {
        self.file = file
        source = key
    }

    private func read() throws -> [LocalItem] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        do {
            let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
            return try JSONDecoder().decode([LocalItem].self, from: AES.GCM.open(box, using: source.key()))
        } catch {
            throw VaultFault.server(status: 500, message: "本机保存的内容读不出来，为免覆盖，什么都没改。")
        }
    }

    func items() throws -> [LocalItem] { try lock.withLock { try read() } }

    /// Reads, changes and writes under one lock, so two writers cannot drop each other's item.
    @discardableResult
    func change<T>(_ work: (inout [LocalItem]) throws -> T) throws -> T {
        try lock.withLock {
            var items = try read()
            let result = try work(&items)
            let sealed = try AES.GCM.seal(JSONEncoder().encode(items), using: source.key())
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var options: Data.WritingOptions = [.atomic]
            #if os(iOS)
            options.insert(.completeFileProtection)
            #endif
            try sealed.combined!.write(to: file, options: options)
            return result
        }
    }
}

// MARK: - Backup to one's own backend

/// The backend only ever holds ciphertext; the recovery code that opens it stays with the owner.
enum Backup {
    static let maxLength = 48_000

    static func newCode() -> String {
        let hex = SymmetricKey(size: .bits256).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        return stride(from: 0, to: hex.count, by: 8).map { String(hex.dropFirst($0).prefix(8)) }.joined(separator: "-")
    }

    private static func key(_ code: String) throws -> SymmetricKey {
        let hex = code.lowercased().filter(\.isHexDigit)
        guard hex.count == 64 else { throw VaultFault.server(status: 400, message: "恢复码不对，应是 64 位字母和数字。") }
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return SymmetricKey(data: bytes)
    }

    static func seal(_ items: [LocalItem], code: String) throws -> String {
        // Check results are cheap to redo and would bloat the copy.
        // Consent stays behind too: a new phone asks again.
        let bare = items.map { item in var copy = item; copy.checked = nil; copy.consent = nil; return copy }
        let blob = try AES.GCM.seal(JSONEncoder().encode(bare), using: key(code)).combined!.base64EncodedString()
        guard blob.count <= maxLength else {
            throw VaultFault.server(status: 413, message: "本机条目太多，超过一次备份的大小。")
        }
        return blob
    }

    static func open(_ blob: String, code: String) throws -> [LocalItem] {
        do {
            guard let data = Data(base64Encoded: blob) else { throw VaultFault.badResponse }
            return try JSONDecoder().decode([LocalItem].self, from: AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key(code)))
        } catch let fault as VaultFault {
            throw fault
        } catch {
            throw VaultFault.server(status: 400, message: "恢复码和这份备份对不上。")
        }
    }

    /// Adds what is missing and keeps whichever copy of an item was changed last.
    static func merge(_ incoming: [LocalItem], into items: inout [LocalItem]) -> Int {
        var changed = 0
        for item in incoming where item.id.hasPrefix("local-") {
            if let at = items.firstIndex(where: { $0.id == item.id }) {
                if item.updatedAt > items[at].updatedAt { items[at] = item; changed += 1 }
            } else {
                items.append(item)
                changed += 1
            }
        }
        return changed
    }
}

/// What the backend holds: the newest copy, and the one it replaced.
struct RemoteBackup: Decodable, Equatable {
    var blob = ""
    var count: Int?
    var at: String?
    var previousCount: Int?
    var previousAt: String?
    var hasPrevious = false

    enum CodingKeys: String, CodingKey {
        case blob, count, at, previousCount = "previous_count", previousAt = "previous_at", hasPrevious = "has_previous"
    }
    init() {}
    init(blob: String, count: Int?, at: String?) { self.blob = blob; self.count = count; self.at = at }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        blob = try c.decode(String.self, forKey: .blob)
        count = try? c.decode(Int.self, forKey: .count)
        at = try? c.decode(String.self, forKey: .at)
        previousCount = try? c.decode(Int.self, forKey: .previousCount)
        previousAt = try? c.decode(String.self, forKey: .previousAt)
        hasPrevious = (try? c.decode(Bool.self, forKey: .hasPrevious)) ?? false
    }
}

extension Backup {
    /// What the confirmation says before anything on the backend is replaced.
    struct Plan: Equatable {
        var allowed: Bool
        var message: String
    }

    static func when(_ text: String?) -> String {
        guard let text, let date = ISO8601DateFormatter().date(from: text) else { return "时间不明" }
        return date.formatted(date: .numeric, time: .shortened)
    }

    static func plan(local: [LocalItem], remote: RemoteBackup, code: String?) -> Plan {
        // An empty phone has nothing to keep, only something to lose.
        guard !local.isEmpty else {
            return Plan(allowed: false, message: "本机一条都没有，不能备份（免得盖掉后端那份）。换了手机请用「从后端取回」。")
        }
        let newest = local.map(\.updatedAt).max() ?? Date()
        let mine = "本机：\(local.count) 条，最后修改 " + newest.formatted(date: .numeric, time: .shortened)
        guard !remote.blob.isEmpty else { return Plan(allowed: true, message: "后端还没有备份。\n" + mine) }
        var lines = ["后端现有：" + (remote.count.map { "\($0) 条" } ?? "条数不明") + "，备份于 " + when(remote.at), mine,
                     "备份后，后端现有这份降为「上一版」（只留一版）。"]
        if code.flatMap({ try? open(remote.blob, code: $0) }) == nil {
            lines.append("注意：这台手机打不开后端现有的备份（恢复码不同）。换了手机请先「从后端取回」。")
        } else if let count = remote.count, local.count < count {
            lines.append("注意：本机比后端少 \(count - local.count) 条。")
        }
        return Plan(allowed: true, message: lines.joined(separator: "\n"))
    }
}

/// Where a key was sent by an earlier version that had the address built in.
enum EarlierPairing: Equatable {
    case found(String), nothing, unreadable

    /// Only a pairing actually read is marked done; anything else is looked for again next time.
    static func migrate(saved: String?, done: Bool, look: () -> EarlierPairing) -> (address: String?, done: Bool) {
        guard saved == nil, !done else { return (saved, done) }
        guard case .found(let host) = look(), let address = BackendAddress(host + ":8876") else { return (nil, false) }
        return (address.text, true)
    }
}

// MARK: - Sorting out pasted text

/// Finds keys and the address in whatever was pasted, so nothing has to be typed field by field.
enum Paste {
    struct Found: Equatable {
        var key: String
        var url: String
        var provider: String
        /// Several addresses and no way to tell which is this key's: left empty for the owner to fill in.
        var unclear = false
    }

    private static let keyPattern = #"(?<![A-Za-z0-9_\-])(?:sk-|sk_|fm_|AIza|xai-|gsk_|nvapi-|pplx-)[A-Za-z0-9_\-]{16,}"#
    private static let urlPattern = #"https?://[A-Za-z0-9.\-]+(?::\d+)?(?:/[A-Za-z0-9._~/\-]*)?|(?<![A-Za-z0-9@.\-])api\.[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)+(?:/[A-Za-z0-9._~/\-]*)?"#

    private static func matches(_ pattern: String, _ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    private static func addresses(_ text: String) -> [String] {
        matches(urlPattern, text).map { $0.contains("://") ? $0 : "https://" + $0 }
    }

    /// A login token is not an API key.
    private static func keys(_ text: String) -> [String] {
        matches(keyPattern, text).filter { !$0.hasPrefix("sk-ant-oat") && !$0.hasPrefix("sk-ant-ort") }
    }

    /// Which address each key belongs to, when the text leaves no doubt. Empty means it cannot be told.
    private static func pair(_ text: String) -> [String: String] {
        let everywhere = Set(addresses(text))
        var out: [String: String] = [:]
        if everywhere.count == 1, let only = everywhere.first {
            for key in keys(text) { out[key] = only }
            return out
        }
        // One block per site, separated by blank lines.
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        for block in lines.split(separator: "") {
            let here = block.joined(separator: "\n")
            let found = Set(addresses(here))
            if found.count == 1, let only = found.first {
                for key in keys(here) { out[key] = only }
                continue
            }
            // Or the two on the same line.
            for line in block {
                let found = Set(addresses(line)), named = keys(line)
                if found.count == 1, named.count == 1 { out[named[0]] = found.first! }
            }
        }
        // Or a strict list: address, key, address, key.
        let order = (addresses(text).map { (true, $0) } + keys(text).map { (false, $0) })
            .compactMap { isAddress, value -> (Int, Bool, String)? in
                let written = isAddress && !text.contains(value) ? String(value.dropFirst("https://".count)) : value
                return text.range(of: written).map { (text.distance(from: text.startIndex, to: $0.lowerBound), isAddress, value) }
            }.sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) }
        if out.isEmpty, order.count % 2 == 0, order.indices.allSatisfy({ order[$0].0 == ($0 % 2 == 0) }) {
            for i in stride(from: 0, to: order.count, by: 2) { out[order[i + 1].1] = order[i].1 }
        }
        return out
    }

    static func recognise(_ text: String) -> [Found] {
        var seen = Set<String>()
        let found = keys(text).filter { seen.insert($0).inserted }
        let paired = pair(text)
        let anyAddress = !addresses(text).isEmpty
        return found.map { key in
            let guessed: String = if key.hasPrefix("sk-ant-") { "anthropic" } else if key.hasPrefix("sk-or-") { "openrouter" }
                else if key.hasPrefix("AIza") { "gemini" } else { "other" }
            let url = paired[key] ?? (anyAddress ? "" : ProviderInfo.defaultURL(guessed))
            let host = URL(string: url)?.host ?? ""
            let provider = ProviderInfo.choices.map(\.id).first {
                !ProviderInfo.defaultURL($0).isEmpty && URL(string: ProviderInfo.defaultURL($0))?.host == host
            } ?? guessed
            return Found(key: key, url: url, provider: provider, unclear: url.isEmpty && anyAddress)
        }
    }
}

// MARK: - What the add sheet holds

/// One draft per kind, so what was typed for a password can never surface in a note or a key.
struct LocalDraft: Equatable {
    /// Several keys from one paste: each shows its own address and is confirmed on its own.
    struct Row: Identifiable, Equatable {
        var id = UUID()
        var key: String
        var url: String
        var provider: String
        var unclear: Bool
        var confirmed = false
    }

    var name = ""
    var url = ""
    var username = ""
    var secret = ""
    var note = ""
    var pasted = ""
    var found = ""
    var rows: [Row] = []

    /// Sorts the pasted text into the fields, once. The text itself is then thrown away.
    mutating func recognise() {
        let keys = Paste.recognise(pasted)
        guard let first = keys.first else { found = "没认出 Key。可以直接在下面手动填。"; return }
        pasted = ""
        if keys.count == 1 {
            secret = first.key
            url = first.url
            rows = []
            found = first.unclear ? "认出 Key 了，但文字里有几个网址，分不清是哪个。请自己填。" : "认出来了，看一下下面填得对不对。"
        } else {
            secret = ""
            url = ""
            rows = keys.map { Row(key: $0.key, url: $0.url, provider: $0.provider, unclear: $0.unclear) }
            found = "认出 \(keys.count) 把。逐把打勾后保存：有网址的核对一下，没网址的可以先存着。"
        }
    }

    func ready(kind: LocalItem.Kind, editing: Bool) -> Bool {
        if kind == .apiKey && !rows.isEmpty { return rows.allSatisfy(\.confirmed) }
        // A note being changed shows its text, so an empty box means it was wiped by hand.
        if kind == .note { return !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return editing || !secret.isEmpty
    }

    /// What gets saved: only the fields this kind shows.
    func bodies(kind: LocalItem.Kind, editing: KeyItem?) -> [[String: Any]] {
        func provider(_ key: String, _ url: String) -> String {
            Paste.recognise(key + " " + url).first?.provider ?? "other"
        }
        if kind == .apiKey && !rows.isEmpty {
            return rows.map { ["kind": kind.rawValue, "base_url": $0.url, "api_key": $0.key,
                               "provider": provider($0.key, $0.url)] }
        }
        var body: [String: Any] = ["kind": kind.rawValue, "label": name, "api_key": secret]
        switch kind {
        case .apiKey:
            body["base_url"] = url
            body["note"] = note
            // An edit keeps the recognised vendor unless the key or the address changed.
            if editing == nil || !secret.isEmpty || url != editing?.baseURL { body["provider"] = provider(secret, url) }
        case .password:
            body["base_url"] = url
            body["username"] = username
            body["note"] = note
        case .token:
            body["note"] = note
        case .note:
            body["note"] = secret
        }
        return [body]
    }
}

// MARK: - Checking a key from the phone (free reads only)

/// Balance and key verification straight from the phone, for when there is no backend.
/// Every request is a GET to the key's own site: no model is ever asked and nothing is billed.
struct LocalCheck: Sendable {
    typealias Fetch = @Sendable (URLRequest) async throws -> (Int, Data)
    var fetch: Fetch
    var now: @Sendable () -> Date = { Date() }

    static func live() -> LocalCheck {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        return LocalCheck(fetch: { request in
            let (data, response) = try await session.data(for: request)
            guard data.count <= 2_000_000 else { return (200, Data()) }
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        })
    }

    static func under(_ host: String, _ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }

    /// Every host a check of this address sends the key to, as shown to the owner beforehand.
    static func destinations(_ url: String) -> [String] {
        guard let parts = URL(string: url), parts.scheme == "https", let host = parts.host?.lowercased() else { return [] }
        let own = host + (parts.port.map { ":\($0)" } ?? "")
        let first = under(host, "deepseek.com") ? "api.deepseek.com" : under(host, "openrouter.ai") ? "openrouter.ai" : own
        // A vendor's model list is read at the address itself.
        return first == own ? [own] : [first, own]
    }

    private func get(_ url: String, _ item: LocalItem) async -> (status: Int, doc: [String: Any]) {
        guard let target = URL(string: url), target.scheme == "https" else { return (0, [:]) }
        var request = URLRequest(url: target)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if target.host?.hasSuffix("anthropic.com") == true {
            request.setValue(item.secret, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else {
            request.setValue("Bearer " + item.secret, forHTTPHeaderField: "Authorization")
        }
        guard let (status, data) = try? await fetch(request) else { return (0, [:]) }
        return (status, (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
    }

    private static func number(_ value: Any?) -> Double? {
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue.isFinite ? n.doubleValue : nil }
        if let s = value as? String { return Double(s).flatMap { $0.isFinite ? $0 : nil } }
        return nil
    }

    private static let titles = ["region": "这个地区用不了", "key_invalid": "Key 已失效", "arrears": "账户欠费",
                                 "denied": "站点拒绝", "rate_limited": "人太多要排队"]

    /// The fields to lay over the item: `usable`, `quota`, `models`, `health`. Nothing it could not learn.
    func run(_ item: LocalItem) async -> [String: Any] {
        let stamp = ISO8601DateFormatter().string(from: now())
        var base = item.url
        while base.hasSuffix("/") { base.removeLast() }
        guard item.kind == .apiKey, let parts = URL(string: base), parts.scheme == "https", let host = parts.host else {
            return ["quota": ["state": "unsupported", "display": "本地模式查不了额度"]]
        }
        let root = "https://" + host + (parts.port.map { ":\($0)" } ?? "")
        let official = Station.isOfficial(host: host)
        var out: [String: Any] = [:]
        var account: ReadVerdict.Read?
        var refusal: ReadVerdict.Read?
        func balance(_ status: Int, _ doc: [String: Any]) -> Bool {
            let read = ReadVerdict.read(status, doc)
            if [.dead, .paused, .limited, .arrears].contains(read.kind) { refusal = read }
            return status == 200 && !ReadVerdict.said(doc).2 && refusal == nil
        }

        func quota(_ unit: String, _ remaining: Double, _ extra: [String: Any] = [:]) -> [String: Any] {
            ["state": "available", "unit": unit, "remaining": remaining, "kind": "balance",
             "checked_at": stamp, "last_success_at": stamp].merging(extra) { _, new in new }
        }
        let missed: [String: Any] = ["state": "unknown", "display": "余额没查到", "checked_at": stamp]
        var silent = false

        if Self.under(host, "deepseek.com") {
            let (status, doc) = await get("https://api.deepseek.com/user/balance", item)
            let valid = balance(status, doc)
            let wallets = (doc["balance_infos"] as? [[String: Any]] ?? []).compactMap { w -> (String, Double, Double, Double)? in
                guard let unit = w["currency"] as? String, let total = Self.number(w["total_balance"]) else { return nil }
                return (unit, total, Self.number(w["topped_up_balance"]) ?? 0, Self.number(w["granted_balance"]) ?? 0)
            }.sorted { ($0.0 == "CNY" ? 0 : 1) < ($1.0 == "CNY" ? 0 : 1) }
            if valid, let first = wallets.first {
                out["quota"] = quota(first.0, first.1, ["vendor": "deepseek", "details": [
                    ["name": "充值余额", "unit": first.0, "remaining": first.2],
                    ["name": "有效赠金", "unit": first.0, "remaining": first.3]]])
            } else { out["quota"] = missed }
        } else if Self.under(host, "moonshot.cn") || Self.under(host, "moonshot.ai") {
            let (status, doc) = await get(root + "/v1/users/me/balance", item)
            if balance(status, doc), let left = Self.number((doc["data"] as? [String: Any])?["available_balance"]) {
                out["quota"] = quota(host.hasSuffix(".cn") ? "CNY" : "USD", left)
            } else { out["quota"] = missed }
        } else if Self.under(host, "openrouter.ai") {
            let (status, doc) = await get("https://openrouter.ai/api/v1/key", item)
            account = ReadVerdict.read(status, doc, account: true)
            let data = doc["data"] as? [String: Any] ?? [:]
            let accepted = account?.kind == .ok
            let (creditStatus, creditDoc) = accepted ? await get("https://openrouter.ai/api/v1/credits", item) : (0, [:])
            let credit = creditDoc["data"] as? [String: Any] ?? [:]
            if creditStatus == 200, !ReadVerdict.said(creditDoc).2,
               let bought = Self.number(credit["total_credits"]), let spent = Self.number(credit["total_usage"]),
               bought >= 0, spent >= 0 {
                let account = bought - spent
                let cap = Self.number(data["limit_remaining"])
                var details: [[String: Any]] = [["name": Money.accountLine, "unit": "USD", "remaining": account, "total": bought]]
                if let cap { details.append(["name": "这把 Key 的上限还剩", "unit": "USD", "remaining": max(0, cap)]) }
                let held = account > 0 ? min(account, max(0, cap ?? account)) : account
                var extra: [String: Any] = ["kind": "spendable", "details": details,
                                            "limited_by": held < account ? "key" : "account"]
                if let owner = data["creator_user_id"] as? String {
                    extra["account"] = SHA256.hash(data: Data(("openrouter:" + owner).utf8)).prefix(6)
                        .map { String(format: "%02x", $0) }.joined()
                }
                if let used = Self.number(data["usage"]) { extra["used"] = used }
                out["quota"] = quota("USD", held, extra)
            } else { out["quota"] = missed }
        } else if official {
            out["quota"] = ["state": "unsupported", "display": "本地模式查不了额度", "checked_at": stamp]
        } else {
            // The billing endpoints most relays copy from the original API.
            let (status, doc) = await get(root + "/v1/dashboard/billing/subscription", item)
            let limit = Self.number(doc["hard_limit_usd"])
            let valid = status == 200 && !ReadVerdict.said(doc).2
            if valid, let limit, limit >= 100_000_000 {
                out["quota"] = ["state": "available", "unit": "USD", "unlimited": true, "checked_at": stamp]
            } else if valid, let limit, limit >= 0 {
                let (usageStatus, usage) = await get(root + "/v1/dashboard/billing/usage", item)
                if usageStatus == 200, !ReadVerdict.said(usage).2, let cents = Self.number(usage["total_usage"]), cents >= 0 {
                    out["quota"] = quota("USD", limit - cents / 100, ["total": limit, "used": cents / 100])
                } else { out["quota"] = missed }
            } else {
                // No answer at all is a miss to retry, not a site without the endpoint.
                silent = status == 0
                out["quota"] = status == 0 ? missed : ["state": "unsupported", "display": "本地模式查不了额度", "checked_at": stamp]
            }
        }

        var api = base
        if api == root { api += account == nil ? "/v1" : "/api/v1" }
        let (status, doc) = silent ? (0, [String: Any]()) : await get(api + "/models", item)
        var list = ReadVerdict.read(status, doc)
        if list.kind == .ok {
            let names = ReadVerdict.names(doc).filter { !$0.contains(item.secret) && $0.count <= 256 }
            if names.isEmpty { list = .init(kind: .unconfirmed, why: "unconfirmed") }
            else {
                out["models"] = Array(names.prefix(200))
                out["models_status"] = ["last_success_at": stamp, "last_attempt_at": stamp]
            }
        }
        // A public list has no say in the account verdict, in either direction.
        let decision = account ?? ([.dead, .paused].contains(list.kind) ? list : refusal ?? list)
        let prior = try? item.view()
        var result = decision.why
        switch decision.kind {
        case .ok:
            result = "ok"
            out["alive"] = ["at": stamp, "ok": true]
            if prior?.chatted != true {
                out["usable"] = ["ok": true, "listed": out["models"] != nil, "at": stamp,
                                 "title": official ? "能用" : "能读取模型列表",
                                 "models": [Any](), "history": [Any](), "failed": [Any]()]
            }
            out["health"] = ["state": "ok", "checked_at": stamp]
        case .dead, .paused, .arrears:
            if decision.kind != .arrears || prior?.state.kind != .dead {
                out["alive"] = ["at": stamp, "ok": false, "cause": decision.why]
                out["health"] = ["state": decision.kind == .arrears ? "unknown" : "error", "checked_at": stamp]
                result = "refused"
            }
        default: break
        }
        let misses = result == "ok" ? 0 : (prior?.lastTry?.misses ?? 0) + 1
        let grace = misses == 1 && ["temporary", "unreachable"].contains(result) && prior?.state.usable == true
        var attempt: [String: Any] = ["at": stamp, "result": result, "misses": misses, "grace": grace]
        if result == "ok" { attempt["proof"] = stamp }
        else if let proof = prior?.lastTry?.proof ?? prior?.verifiedAt {
            attempt["proof"] = ISO8601DateFormatter().string(from: proof)
        }
        out["last_try"] = attempt
        return out
    }
}

extension KeyItem {
    var isPhoneOwn: Bool { id.hasPrefix("local-") }
}

// MARK: - The local vault, as the screens see any vault

final class LocalVault: VaultService, @unchecked Sendable {
    let store: LocalStore
    private let checker: LocalCheck

    init(store: LocalStore, checker: LocalCheck) {
        self.store = store
        self.checker = checker
    }

    private static let needsBackend = VaultFault.server(status: 409, message: "这项要连上自己的后端才能用。")

    func overview() async throws -> Overview {
        var overview = Overview()
        overview.items = try store.items().map { try $0.view() }
        return overview
    }

    /// Accepts the same field names the backend does, plus `username` and the other kinds.
    static func apply(_ body: [String: Any], to item: inout LocalItem) {
        if let v = body["kind"] as? String, let kind = LocalItem.Kind(rawValue: v) { item.kind = kind }
        if let v = body["label"] as? String { item.name = v }
        if let v = body["provider"] as? String { item.provider = v }
        if let v = body["base_url"] as? String {
            let url = v.trimmingCharacters(in: .whitespacesAndNewlines)
            // What was read at the old address says nothing about the new one, and the owner is asked again.
            if url != item.url { item.checked = nil; item.consent = nil }
            item.url = url
        }
        if let v = body["username"] as? String { item.username = v }
        if let v = body["api_key"] as? String, !v.isEmpty, v != item.secret { item.secret = v; item.checked = nil; item.consent = nil }
        if let v = body["note"] as? String { item.note = v }
        if let v = body["tags"] as? [String] { item.tags = v }
        item.updatedAt = Date()
    }

    func create(_ body: [String: Any]) async throws -> KeyItem {
        var item = LocalItem()
        Self.apply(body, to: &item)
        guard !item.secret.isEmpty || item.kind == .note && !item.note.isEmpty else {
            throw VaultFault.server(status: 400, message: "内容是空的，没有保存。")
        }
        if item.kind == .note && item.secret.isEmpty { item.secret = item.note }
        if item.name.isEmpty { item.name = URL(string: item.url)?.host ?? item.kind.title }
        try store.change { $0.append(item) }
        return try item.view()
    }

    func update(id: String, _ body: [String: Any]) async throws -> KeyItem {
        try store.change { items in
            guard let at = items.firstIndex(where: { $0.id == id }) else { throw VaultFault.notFound }
            Self.apply(body, to: &items[at])
            return try items[at].view()
        }
    }

    func delete(id: String) async throws {
        try store.change { items in items.removeAll { $0.id == id } }
    }

    func reveal(id: String) async throws -> RevealedKey {
        guard let item = try store.items().first(where: { $0.id == id }) else { throw VaultFault.notFound }
        return RevealedKey(apiKey: item.secret, baseURL: item.url)
    }

    static func merged(_ old: Data?, _ new: [String: Any]) -> [String: Any] {
        var out = old.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        var fresh = new
        // A balance that could not be read does not replace one that was.
        if (fresh["quota"] as? [String: Any])?["state"] as? String == "unknown",
           (out["quota"] as? [String: Any])?["state"] as? String == "available" { fresh["quota"] = nil }
        // A later good read takes back an earlier refusal of the key.
        if (fresh["alive"] as? [String: Any])?["ok"] as? Bool == true {
            if (out["usable"] as? [String: Any])?["ok"] as? Bool == false { out["usable"] = nil }
            if fresh["health"] == nil { out["health"] = nil }
        }
        out.merge(fresh) { _, new in new }
        return out
    }

    private static func stamp(_ item: LocalItem) -> String { LocalCheck.destinations(item.url).joined(separator: ",") }

    /// Records that the owner saw where this key would go and agreed.
    func authorize(id: String) throws {
        try store.change { items in
            guard let at = items.firstIndex(where: { $0.id == id }) else { throw VaultFault.notFound }
            items[at].consent = Self.stamp(items[at])
        }
    }

    /// Takes the yes back: a pull no longer asks for this key.
    @discardableResult
    func revoke(id: String) throws -> KeyItem {
        try store.change { items in
            guard let at = items.firstIndex(where: { $0.id == id }) else { throw VaultFault.notFound }
            items[at].consent = nil
            return try items[at].view()
        }
    }

    /// The keys the owner has agreed to, which a pull-to-refresh may read again.
    func authorized() throws -> [String] {
        try store.items().filter { $0.kind == .apiKey && !Self.stamp($0).isEmpty && $0.consent == Self.stamp($0) }.map(\.id)
    }

    func check(id: String, what: [String], model: String?) async throws -> KeyItem {
        guard let item = try store.items().first(where: { $0.id == id }) else { throw VaultFault.notFound }
        guard item.kind == .apiKey else { throw Self.needsBackend }
        guard !Self.stamp(item).isEmpty, item.consent == Self.stamp(item) else {
            throw VaultFault.server(status: 409, message: "要先在这把 Key 的页面点「查余额和能不能用」，看过发到哪里。")
        }
        let seen = await checker.run(item)
        return try store.change { items in
            guard let at = items.firstIndex(where: { $0.id == id }) else { throw VaultFault.notFound }
            guard items[at].secret == item.secret && items[at].url == item.url else { return try items[at].view() }
            items[at].checked = try JSONSerialization.data(withJSONObject: Self.merged(items[at].checked, seen))
            return try items[at].view()
        }
    }

    func test(id: String, model: String, prompt: String, maxTokens: Int) async throws -> TestResult { throw Self.needsBackend }
    func checkAll() async throws { throw Self.needsBackend }
    func dismiss(alertID: String) async throws -> [VaultAlert] { [] }
    func save(settings: VaultPrefs) async throws -> (VaultPrefs, [VaultAlert]) { (settings, []) }
    func addSource(label: String, host: String, path: String, itemID: String?) async throws -> VaultSource { throw Self.needsBackend }
    func syncSource(id: String) async throws -> VaultSource { throw Self.needsBackend }
    func revealSource(id: String) async throws -> String { throw Self.needsBackend }
    func deleteSource(id: String) async throws { throw Self.needsBackend }
}

/// The phone's own items, plus the user's backend when one is set. The phone's own never depend on it.
final class HybridVault: VaultService, @unchecked Sendable {
    let local: LocalVault
    let remote: (any VaultService)?
    private let lock = NSLock()
    private var failure: VaultFault?

    init(local: LocalVault, remote: (any VaultService)?) {
        self.local = local
        self.remote = remote
    }

    /// Why the last read of the backend failed; nil when it worked or there is none.
    var remoteFailure: VaultFault? { lock.withLock { failure } }

    private func target(_ id: String) throws -> any VaultService {
        if id.hasPrefix("local-") { return local }
        guard let remote else { throw VaultFault.notFound }
        return remote
    }

    private func backend() throws -> any VaultService {
        guard let remote else { throw VaultFault.server(status: 409, message: "这项要连上自己的后端才能用。") }
        return remote
    }

    func overview() async throws -> Overview {
        guard let remote else { return try await local.overview() }
        var theirs = Overview()
        var fault: VaultFault?
        do { theirs = try await remote.overview() }
        catch { fault = error as? VaultFault ?? .unavailable }
        lock.withLock { failure = fault }
        if fault == .cancelled { throw VaultFault.cancelled }
        // The phone's own items never wait on the backend, even when there are none yet.
        let mine = try await local.overview()
        if fault != nil { return mine }
        theirs.items += mine.items
        return theirs
    }

    func create(_ body: [String: Any]) async throws -> KeyItem { try await local.create(body) }
    func update(id: String, _ body: [String: Any]) async throws -> KeyItem { try await target(id).update(id: id, body) }
    func delete(id: String) async throws { try await target(id).delete(id: id) }
    func reveal(id: String) async throws -> RevealedKey { try await target(id).reveal(id: id) }
    func check(id: String, what: [String], model: String?) async throws -> KeyItem {
        try await target(id).check(id: id, what: what, model: model)
    }
    func test(id: String, model: String, prompt: String, maxTokens: Int) async throws -> TestResult {
        try await target(id).test(id: id, model: model, prompt: prompt, maxTokens: maxTokens)
    }
    func checkAll() async throws { try await backend().checkAll() }
    func dismiss(alertID: String) async throws -> [VaultAlert] { try await backend().dismiss(alertID: alertID) }
    func save(settings: VaultPrefs) async throws -> (VaultPrefs, [VaultAlert]) { try await backend().save(settings: settings) }
    func addSource(label: String, host: String, path: String, itemID: String?) async throws -> VaultSource {
        try await backend().addSource(label: label, host: host, path: path, itemID: itemID)
    }
    func syncSource(id: String) async throws -> VaultSource { try await backend().syncSource(id: id) }
    func revealSource(id: String) async throws -> String { try await backend().revealSource(id: id) }
    func deleteSource(id: String) async throws { try await backend().deleteSource(id: id) }
}

// MARK: - Updates

/// What the update address answers: {"version":"1.0","build":35,"url":"https://…","notes":"…"}.
struct UpdateInfo: Decodable, Equatable {
    var version: String
    var build: Int
    var url: String
    var notes: String?

    /// A download page, or Apple's own over-the-air install link. Nothing else gets opened.
    var link: URL? {
        guard let link = URL(string: url), let scheme = link.scheme?.lowercased(), ["https", "itms-services"].contains(scheme)
        else { return nil }
        return link
    }

    /// The web address actually fetched: for an install link, the manifest it names.
    var target: URL? {
        guard let link else { return nil }
        if link.scheme?.lowercased() == "https" { return link }
        let manifest = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "url" }?.value
        return manifest.flatMap(URL.init).flatMap { $0.scheme == "https" ? $0 : nil }
    }

    /// Only a download on the same site as the address the owner typed is offered.
    static func read(_ data: Data, from source: URL) -> UpdateInfo? {
        guard data.count <= 16_384, let info = try? JSONDecoder().decode(UpdateInfo.self, from: data),
              info.build > 0, let host = info.target?.host?.lowercased(), host == source.host?.lowercased() else { return nil }
        return info
    }

    static func source(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return url
    }
}

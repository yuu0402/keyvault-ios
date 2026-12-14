import Foundation

enum VaultFault: Error, Equatable {
    case unconfigured, unpaired, denied, badResponse, invalidToken
    case unavailable, cancelled, keychain
    case expired, accessIssue, notFound, serviceUnavailable, timedOut
    case rateLimited(seconds: Int), network(Int), http(Int)
    /// The Mac explained the failure in plain language.
    case server(status: Int, message: String)

    var message: String {
        switch self {
        case .unconfigured: "后端地址不对，请到「设置」里重新填"
        case .unpaired: "还没填后端令牌，请到「设置」里填写"
        case .denied: "没有通过身份验证，什么都没做"
        case .badResponse: "后端返回的内容看不懂，可能后端版本太旧"
        case .invalidToken: "令牌格式不对，没有保存"
        case .unavailable: "暂时不可用，请稍后再试"
        case .cancelled: "已取消"
        case .keychain: "读不到手机里保存的密钥"
        case .expired: "后端不认这个令牌了（401）。可以重试或到设置里换一个"
        case .accessIssue: "后端拒绝了这次连接（403）"
        case .notFound: "找不到这一项，可能已经被删除"
        case .serviceUnavailable: "后端暂时不可用（503）"
        case .timedOut: "连接超时。请确认网络通、后端开着"
        case let .http(code): "后端返回了错误（HTTP \(code)）"
        case let .network(code): Self.networkMessage(code)
        case let .rateLimited(seconds): "点得太快了，请 \(seconds) 秒后再试"
        case let .server(_, message): message
        }
    }

    private static func networkMessage(_ code: Int) -> String {
        switch code {
        case -1003: "找不到后端"
        case -1004: "连不上后端，服务可能没在运行"
        case -1005: "连接中断了"
        case -1009: "没有网络"
        case -1022: "系统拦截了连接"
        default: "网络请求失败（代码 \(code)）"
        }
    }

    static func message(for error: Error) -> String {
        (error as? Self)?.message ?? Self.unavailable.message
    }
}

struct VaultOrigin: Sendable {
    let scheme: String
    let host: String
    let port: Int

    /// The user's own backend; nothing is preset.
    init(_ address: BackendAddress) {
        scheme = address.scheme
        host = address.host
        port = address.port
    }

    #if targetEnvironment(simulator)
    /// Simulator-only loopback origin for contract tests against `serve-dev`.
    init?(loopbackPort: Int) {
        guard (1024...65535).contains(loopbackPort) else { return nil }
        scheme = "http"
        host = "127.0.0.1"
        port = loopbackPort
    }
    #endif

    static func validToken(_ value: String) -> Bool {
        (1...4096).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || [45, 46, 95, 126, 43, 47, 61].contains($0)
        }
    }

    func isExactOrigin(_ url: URL?) -> Bool {
        guard let url, url.scheme == scheme, url.host == host, (url.port ?? (scheme == "https" ? 443 : 80)) == port,
              url.user == nil, url.password == nil, url.fragment == nil else { return false }
        return true
    }

    /// `segments` are literal path parts; each is percent-encoded so IDs can never change the route.
    func url(_ segments: [String]) throws -> URL {
        var safe = CharacterSet.alphanumerics
        safe.formUnion(CharacterSet(charactersIn: "-._~"))
        var path = ""
        for part in segments {
            guard !part.isEmpty, part != ".", part != "..", part.utf8.count <= 256,
                  let encoded = part.addingPercentEncoding(withAllowedCharacters: safe)
            else { throw VaultFault.badResponse }
            path += "/" + encoded
        }
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        parts.port = port
        parts.percentEncodedPath = path
        guard let url = parts.url, isExactOrigin(url) else { throw VaultFault.unconfigured }
        return url
    }
}

protocol VaultService: Sendable {
    func overview() async throws -> Overview
    func create(_ body: [String: Any]) async throws -> KeyItem
    func update(id: String, _ body: [String: Any]) async throws -> KeyItem
    func delete(id: String) async throws
    func check(id: String, what: [String], model: String?) async throws -> KeyItem
    func test(id: String, model: String, prompt: String, maxTokens: Int) async throws -> TestResult
    func checkAll() async throws
    func dismiss(alertID: String) async throws -> [VaultAlert]
    func save(settings: VaultPrefs) async throws -> (VaultPrefs, [VaultAlert])
    func addSource(label: String, host: String, path: String, itemID: String?) async throws -> VaultSource
    func syncSource(id: String) async throws -> VaultSource
    func revealSource(id: String) async throws -> String
    func deleteSource(id: String) async throws
    func reveal(id: String) async throws -> RevealedKey
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class VaultTransport: VaultService, @unchecked Sendable {
    private struct ItemBox: Decodable { let item: KeyItem }
    private struct AlertsBox: Decodable {
        let alerts: [VaultAlert]
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            alerts = try c.decode([Lossy<VaultAlert>].self, forKey: .alerts).compactMap(\.value)
        }
        enum CodingKeys: String, CodingKey { case alerts }
    }
    private struct PrefsBox: Decodable { let settings: VaultPrefs; let alerts: [Lossy<VaultAlert>]? }
    private struct SourceBox: Decodable { let source: VaultSource }
    private struct ContentBox: Decodable { let content: String }
    private struct Empty: Decodable { init(from decoder: Decoder) throws {} }
    private struct ErrorBody: Decodable { let message: String? }

    static let limit = 2 * 1024 * 1024
    private let origin: VaultOrigin
    private let delegate = NoRedirect()
    private let session: URLSession
    private let readToken: @Sendable () throws -> String

    init(origin: VaultOrigin, readToken: @escaping @Sendable () throws -> String) {
        self.origin = origin
        self.readToken = readToken
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 75
        config.timeoutIntervalForResource = 90
        config.waitsForConnectivity = false
        config.connectionProxyDictionary = [:]
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    static func fault(status: Int, data: Data, retryAfter: String?) -> VaultFault {
        let explained = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.message?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch status {
        case 401: return .expired
        case 403: return .accessIssue
        case 503: return .serviceUnavailable
        case 504: return .timedOut
        case 429:
            if explained == "这些项目今天已检查，明天再试。" {
                return .server(status: status, message: "今日已检查，沿用上次结果，明天再试。")
            }
            if explained == "今天已经检测过这把钥匙，明天再试。" {
                return .server(status: status, message: "今日已核验。仍可单独刷新模型和额度。")
            }
            let seconds = retryAfter.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 30
            return .rateLimited(seconds: max(1, min(3600, seconds)))
        default: break
        }
        if let explained, !explained.isEmpty, explained.count <= 300 {
            return .server(status: status, message: explained)
        }
        switch status {
        case 404: return .notFound
        default: return .http(status)
        }
    }

    private func send<T: Decodable>(_ method: String, _ segments: [String], body: [String: Any]? = nil,
                                    quick: Bool = false) async throws -> T {
        try Task.checkCancellation()
        let url = try origin.url(segments)
        let token = try readToken()
        guard VaultOrigin.validToken(token) else { throw VaultFault.unpaired }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.timeoutInterval = quick ? 15 : 75
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if method == "POST" {
            let payload = try JSONSerialization.data(withJSONObject: body ?? [:])
            guard payload.count <= 64 * 1024 else { throw VaultFault.badResponse }
            request.httpBody = payload
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, response) = try await session.data(for: request, delegate: delegate)
            guard let http = response as? HTTPURLResponse, origin.isExactOrigin(http.url), http.url == url,
                  data.count <= Self.limit else { throw VaultFault.badResponse }
            guard (200...299).contains(http.statusCode) else {
                throw Self.fault(status: http.statusCode, data: data,
                                 retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
            }
            try Task.checkCancellation()
            guard let decoded = try? JSONDecoder().decode(T.self, from: data) else { throw VaultFault.badResponse }
            return decoded
        } catch {
            if Task.isCancelled { throw VaultFault.cancelled }
            if let fault = error as? VaultFault { throw fault }
            if let url = error as? URLError {
                if url.code == .cancelled { throw VaultFault.cancelled }
                if url.code == .timedOut { throw VaultFault.timedOut }
                throw VaultFault.network(url.code.rawValue)
            }
            throw VaultFault.unavailable
        }
    }

    func overview() async throws -> Overview { try await send("GET", ["v2", "overview"], quick: true) }

    func create(_ body: [String: Any]) async throws -> KeyItem {
        (try await send("POST", ["v2", "items"], body: body) as ItemBox).item
    }

    func update(id: String, _ body: [String: Any]) async throws -> KeyItem {
        (try await send("POST", ["v2", "items", id, "update"], body: body) as ItemBox).item
    }

    func delete(id: String) async throws {
        let _: Empty = try await send("POST", ["v2", "items", id, "delete"], body: ["confirm": id])
    }

    func check(id: String, what: [String], model: String?) async throws -> KeyItem {
        var body: [String: Any] = ["what": what]
        if let model { body["model"] = model }
        return (try await send("POST", ["v2", "items", id, "check"], body: body) as ItemBox).item
    }

    func test(id: String, model: String, prompt: String, maxTokens: Int) async throws -> TestResult {
        try await send("POST", ["v2", "items", id, "test"],
                       body: ["model": model, "prompt": prompt, "max_tokens": maxTokens])
    }


    func checkAll() async throws {
        let _: Empty = try await send("POST", ["v2", "check-all"])
    }

    func dismiss(alertID: String) async throws -> [VaultAlert] {
        (try await send("POST", ["v2", "alerts", alertID, "dismiss"]) as AlertsBox).alerts
    }

    func save(settings: VaultPrefs) async throws -> (VaultPrefs, [VaultAlert]) {
        let box: PrefsBox = try await send("POST", ["v2", "settings"], body: settings.body)
        return (box.settings, box.alerts?.compactMap(\.value) ?? [])
    }

    func addSource(label: String, host: String, path: String, itemID: String?) async throws -> VaultSource {
        let body: [String: Any] = ["label": label, "host": host, "path": path, "item_id": itemID ?? NSNull()]
        return (try await send("POST", ["v2", "sources"], body: body) as SourceBox).source
    }

    func syncSource(id: String) async throws -> VaultSource {
        (try await send("POST", ["v2", "sources", id, "sync"]) as SourceBox).source
    }

    func revealSource(id: String) async throws -> String {
        (try await send("POST", ["v2", "sources", id, "reveal"]) as ContentBox).content
    }

    func deleteSource(id: String) async throws {
        let _: Empty = try await send("POST", ["v2", "sources", id, "delete"], body: ["confirm": id])
    }

    /// Asks the backend for a fresh round of its free reads. No model is asked.
    func verify() async throws {
        let _: Empty = try await send("POST", ["v2", "verify"])
    }

    /// Stores the phone's encrypted backup on the backend, or (with no "blob") reads it.
    func backup(_ body: [String: Any] = [:]) async throws -> RemoteBackup {
        try await send("POST", ["v2", "backup"], body: body)
    }

    func reveal(id: String) async throws -> RevealedKey {
        // v1 route: POST without a body, unchanged since v4.
        try Task.checkCancellation()
        let url = try origin.url(["v1", "items", id, "reveal"])
        let token = try readToken()
        guard VaultOrigin.validToken(token) else { throw VaultFault.unpaired }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await session.data(for: request, delegate: delegate)
            guard let http = response as? HTTPURLResponse, origin.isExactOrigin(http.url), data.count <= 16_384
            else { throw VaultFault.badResponse }
            guard http.statusCode == 200 else {
                throw Self.fault(status: http.statusCode, data: data,
                                 retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
            }
            guard let decoded = try? JSONDecoder().decode(RevealedKey.self, from: data),
                  (1...8192).contains(decoded.apiKey.utf8.count) else { throw VaultFault.badResponse }
            return decoded
        } catch {
            if let fault = error as? VaultFault { throw fault }
            if let url = error as? URLError {
                throw url.code == .timedOut ? VaultFault.timedOut : VaultFault.network(url.code.rawValue)
            }
            throw VaultFault.unavailable
        }
    }
}

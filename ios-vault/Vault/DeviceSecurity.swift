import Foundation
import LocalAuthentication
import UIKit

@MainActor enum DeviceSecurity {
    static func authenticate() async throws {
        #if targetEnvironment(simulator)
        return  // Sample data only; the simulator has no enrolled owner to verify.
        #else
        let context = LAContext()
        defer { context.invalidate() }
        context.localizedCancelTitle = "取消"
        context.touchIDAuthenticationAllowableReuseDuration = 0
        let policy: LAPolicy = .deviceOwnerAuthentication
        guard context.canEvaluatePolicy(policy, error: nil) else { throw VaultFault.denied }
        let allowed = try? await withTaskCancellationHandler {
            try await context.evaluatePolicy(policy, localizedReason: "确认是你本人在操作钥匙库。")
        } onCancel: {
            context.invalidate()
        }
        guard allowed == true else { throw VaultFault.denied }
        #endif
    }

    /// The whole text, expiring. A key may follow the owner to another device unless they say otherwise;
    /// a password or a recovery code stays on this phone and goes sooner.
    /// A reply that arrives after the App was left must not land in somebody else's paste.
    static func publish(_ value: String, as kind: Clip.Kind = .plain) throws {
        guard UIApplication.shared.applicationState == .active else {
            throw VaultFault.server(status: 409, message: "请回到钥匙库再点一次复制。")
        }
        let policy = Clip.policy(kind, keysStayHere: UserDefaults.standard.bool(forKey: "keysStayOnPhone"))
        UIPasteboard.general.setItems([["public.utf8-plain-text": value]],
                                      options: [.expirationDate: Date().addingTimeInterval(policy.lifetime),
                                                .localOnly: policy.localOnly])
    }
}

import Security

struct PairingKeychain: Sendable {
    let host: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.example.keyvault.device-pairing.v1",
         kSecAttrAccount as String: host,
         kSecAttrSynchronizable as String: false,
         kSecUseDataProtectionKeychain as String: true]
    }

    /// Which host an earlier version's token on this phone belongs to. "Could not look" is not "nothing there".
    static func earlier() -> EarlierPairing {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.example.keyvault.device-pairing.v1",
            kSecAttrSynchronizable as String: false, kSecUseDataProtectionKeychain as String: true,
            kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return .nothing }
        guard status == errSecSuccess, let rows = found as? [[String: Any]] else { return .unreadable }
        return rows.compactMap { $0[kSecAttrAccount as String] as? String }
            .first { $0 != "recovery-code" && !$0.contains("://") }.map(EarlierPairing.found) ?? .nothing
    }

    func hasToken() throws -> Bool {
        var lookup = query
        lookup[kSecReturnAttributes as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound { return false }
        throw VaultFault.keychain
    }

    func read() throws -> String {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { throw VaultFault.unpaired }
        guard status == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8) else { throw VaultFault.keychain }
        return token
    }

    func save(_ token: String) throws {
        guard VaultOrigin.validToken(token) else { throw VaultFault.invalidToken }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw VaultFault.keychain }
        let item = query.merging(attributes) { _, current in current }
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw VaultFault.keychain }
    }

    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw VaultFault.keychain }
    }
}

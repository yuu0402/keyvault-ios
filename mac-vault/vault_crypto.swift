import CryptoKit
import Darwin
import Foundation
import Security

private enum Failure: Error { case invalid }
private let limit = 4 * 1024 * 1024
private let service = "com.example.keyvault.master"

private func keychainKey(account: String, create: Bool) throws -> SymmetricKey {
    // Use the user's default file-based Keychain (no app entitlement required).
    // Do not broadcast a search across configured keychains or permit an unlock prompt.
    guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else {
        throw Failure.invalid
    }
    var selected: SecKeychain?
    guard SecKeychainCopyDefault(&selected) == errSecSuccess, let keychain = selected else {
        throw Failure.invalid
    }
    let identity: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account
    ]
    if create {
        let key = SymmetricKey(size: .bits256)
        var add = identity
        add[kSecUseKeychain as String] = keychain
        add[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else {
            throw Failure.invalid
        }
        return key
    }
    var query = identity
    query[kSecMatchSearchList as String] = [keychain]
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    query[kSecReturnData as String] = true
    var result: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
          let data = result as? Data, data.count == 32 else {
        throw Failure.invalid
    }
    return SymmetricKey(data: data)
}

private func seal(_ data: Data, key: SymmetricKey, aad: Data) throws -> Data {
    guard let result = try AES.GCM.seal(data, using: key, authenticating: aad).combined
    else { throw Failure.invalid }
    return result
}

private func openBox(_ data: Data, key: SymmetricKey, aad: Data) throws -> Data {
    try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: aad)
}

private func isPipe(_ fd: Int32) -> Bool {
    var info = stat()
    return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFIFO
}

private func run() throws {
    guard CommandLine.arguments.count == 2 else { throw Failure.invalid }
    let action = CommandLine.arguments[1]
    if action == "self-test" {
        // Self-contained known-plaintext test; cannot provision or retrieve any key.
        let key = SymmetricKey(size: .bits256)
        let message = Data("synthetic".utf8)
        let aad = Data("test namespace".utf8)
        let encrypted = try seal(message, key: key, aad: aad)
        let opened = try openBox(encrypted, key: key, aad: aad)
        let encryptedAgain = try seal(message, key: key, aad: aad)
        var changed = encrypted
        changed[changed.count - 1] ^= 1
        guard opened == message, encrypted != message,
              encryptedAgain != encrypted,
              (try? openBox(changed, key: key, aad: aad)) == nil,
              (try? openBox(encrypted, key: key, aad: Data())) == nil else {
            throw Failure.invalid
        }
        print("CryptoKit self-test: round trip, fresh nonce, tag and AAD checks OK; no Keychain access")
        return
    }
    guard ["init", "seal", "open"].contains(action),
          isPipe(STDIN_FILENO), isPipe(STDOUT_FILENO) else { throw Failure.invalid }
    let ceiling = limit + 36 + (action == "open" ? 28 : 0)
    var input = Data()
    while input.count <= ceiling {
        let size = min(65536, ceiling + 1 - input.count)
        guard let part = try FileHandle.standardInput.read(upToCount: size), !part.isEmpty
        else { break }
        input.append(part)
    }
    guard input.count >= 36, input.starts(with: Data("MV1:".utf8)),
          input.count <= ceiling else {
        throw Failure.invalid
    }
    let accountBytes = input.dropFirst(4).prefix(32)
    guard accountBytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
          let account = String(data: accountBytes, encoding: .ascii) else {
        throw Failure.invalid
    }
    let key = try keychainKey(account: account, create: action == "init")
    let aad = input.prefix(36)
    let data = input.dropFirst(36)
    let output = try action == "open" ? openBox(data, key: key, aad: aad) :
        seal(data, key: key, aad: aad)
    try FileHandle.standardOutput.write(contentsOf: output)
}

do {
    var coreLimit = rlimit(rlim_cur: 0, rlim_max: 0)
    guard setrlimit(RLIMIT_CORE, &coreLimit) == 0 else { throw Failure.invalid }
    try run()
} catch {
    exit(1)
}

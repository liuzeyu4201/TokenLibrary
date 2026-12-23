import Foundation
#if os(macOS)
import Security
#endif

/// A local account is provisioned only by the owner on the server Mac.
/// Keychain reads are deferred until an existing library session cannot be used.
public struct HomeLogin: Sendable {
    public let server: URL
    public let username: String
    public let readPassword: @Sendable () async throws -> String
    public static let signedOutKey = "homeLogin.signedOut"

    public static func current() -> HomeLogin? {
        #if os(macOS)
        guard let home = HomeServer.bundled, let service = home.localAccountService,
              let server = URL(string: home.address), home.permits(server),
              let username = UserDefaults.standard.string(forKey: service), !username.isEmpty else { return nil }
        return HomeLogin(server: server, username: username) {
            try await Task.detached(priority: .userInitiated) {
                var request = query(service: service, username: username)
                request[kSecReturnData as String] = true
                request[kSecMatchLimit as String] = kSecMatchLimitOne
                var value: CFTypeRef?
                let status = SecItemCopyMatching(request as CFDictionary, &value)
                guard status == errSecSuccess, let data = value as? Data,
                      let password = String(data: data, encoding: .utf8), !password.isEmpty else {
                    throw SessionVaultError.status(status)
                }
                return password
            }.value
        }
        #else
        return nil
        #endif
    }

    #if os(macOS)
    private static func query(service: String, username: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: username]
    }

    /// Invoked by the local reset command via an anonymous pipe. No password in
    /// arguments, preferences, app resources or log messages.
    public static func provision(_ data: Data) throws {
        struct Input: Decodable { let server, username, password: String }
        let input = try JSONDecoder().decode(Input.self, from: data)
        guard let home = HomeServer.bundled, let service = home.localAccountService,
              input.server == home.address, !input.username.isEmpty,
              input.password.utf8.count >= 32 else { throw SyncFailure.invalidAddress }
        let item = query(service: service, username: input.username)
        let values: [String: Any] = [
            kSecAttrLabel as String: "TokenLibrary 家庭图书馆 · " + home.address,
            kSecValueData as String: Data(input.password.utf8)
        ]
        var status = SecItemUpdate(item as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SessionVaultError.status(status) }
        UserDefaults.standard.set(input.username, forKey: service)
        UserDefaults.standard.removeObject(forKey: signedOutKey)
    }
    #endif
}

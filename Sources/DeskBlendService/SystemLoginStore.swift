import Foundation
import LoginKit
import Security

/// This component runs exclusively in the system launchd domain. Bind every
/// operation to the system keychain, never an interactive user's search list.
struct SystemLoginStore: LoginRecordStore {
    private let record: [String: String]
    init(policy: LoginPolicy) {
        record = [
            kSecAttrService as String: policy.serviceName + ".v1",
            kSecAttrAccount as String: PersonalPaths.account
        ]
    }

    private func query(add: Bool = false) throws -> [String: Any] {
        guard geteuid() == 0 else { throw IdentityError.invalid }
        var keychain: SecKeychain?
        let status = SecKeychainOpen("/Library/Keychains/System.keychain", &keychain)
        guard status == errSecSuccess, let keychain else { throw IdentityError.keychain(status) }
        var attributes: [String: Any] = record
        attributes[kSecClass as String] = kSecClassGenericPassword
        if add { attributes[kSecUseKeychain as String] = keychain }
        else { attributes[kSecMatchSearchList as String] = [keychain] }
        return attributes
    }
    func read() throws -> LoginMaterial? {
        var attributes = try query()
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, data.count <= 2048 else {
            throw IdentityError.keychain(status)
        }
        return try JSONDecoder().decode(LoginMaterial.self, from: data)
    }
    func write(_ value: LoginMaterial?) throws {
        guard let value else {
            let code = SecItemDelete(try query() as CFDictionary)
            guard code == errSecSuccess || code == errSecItemNotFound else { throw IdentityError.keychain(code) }
            return
        }
        let bytes = try JSONEncoder().encode(value)
        let attr = [kSecValueData as String: bytes]
        var status = SecItemUpdate(try query() as CFDictionary, attr as CFDictionary)
        if status == errSecItemNotFound {
            var item = try query(add: true)
            item[kSecValueData as String] = bytes
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw IdentityError.keychain(status) }
    }
}

import CryptoKit
import Foundation
import LoginKit
import Security

typealias IdentityError = LoginKit.IdentityError
typealias DeviceIdentity = LoginKit.DeviceIdentity

struct TrustedPeer: Codable, Equatable, Sendable {
    let pin: String
    let name: String
    var access: AccessGrant?
}

protocol PeerStore {
    var pendingRemoval: Bool { get set }
    var pendingLoginCleanup: Bool { get set }
    func read() throws -> TrustedPeer?
    func save(_ peer: TrustedPeer?) throws
}

/// Entries live in the Mac login keychain. No secrets or trust records in
/// defaults, configuration files, Bonjour advertisements or the application.
struct LocalVault: PeerStore {
    private let service: String
    init() { service = "local.deskblend.DeskBlend.v1" }
    // Persist only a deletion intent outside Keychain. A locked Keychain
    // must not let a previous grant come back on the next application start.
    var pendingRemoval: Bool {
        get { UserDefaults.standard.bool(forKey: service + ".pendingRemoval") }
        set { UserDefaults.standard.set(newValue, forKey: service + ".pendingRemoval") }
    }
    var pendingLoginCleanup: Bool {
        get { UserDefaults.standard.bool(forKey: service + ".pendingLoginCleanup") }
        set { UserDefaults.standard.set(newValue, forKey: service + ".pendingLoginCleanup") }
    }
    #if DEBUG
    /// A unique namespace for an explicit, one-shot storage integration test.
    private init(scratchID: UUID) { service = "local.deskblend.isolated." + scratchID.uuidString }

    static func checkIsolatedStorage() throws {
        let vault = LocalVault(scratchID: UUID())
        do {
            let one = try vault.identity()
            let two = try vault.identity()
            guard one.pin == two.pin, try vault.read() == nil else { throw IdentityError.invalid }
            let peer = TrustedPeer(pin: one.pin, name: "Temporary")
            try vault.save(peer)
            guard try vault.read() == peer else { throw IdentityError.invalid }
            let changed = TrustedPeer(pin: one.pin, name: "Updated")
            try vault.save(changed)
            guard try vault.read() == changed else { throw IdentityError.invalid }
        } catch {
            try vault.save(nil)
            try vault.write(nil, to: "P256", replace: false)
            throw error
        }
        try vault.save(nil)
        try vault.write(nil, to: "P256", replace: false)
        guard try vault.read() == nil, try vault.load("P256") == nil else { throw IdentityError.invalid }
    }
    #endif
    private func query(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: name, kSecAttrSynchronizable as String: false]
    }
    private func load(_ name: String) throws -> Data? {
        var q = query(name)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw IdentityError.keychain(status) }
        guard let data = item as? Data else { throw IdentityError.invalid }
        return data
    }
    private func write(_ value: Data?, to name: String, replace: Bool) throws {
        var q = query(name)
        guard let value else {
            let status = SecItemDelete(q as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw IdentityError.keychain(status) }
            return
        }
        let attributes: [String: Any] = [kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        if replace {
            let status = SecItemUpdate(q as CFDictionary, attributes as CFDictionary)
            if status == errSecSuccess { return }
            guard status == errSecItemNotFound else { throw IdentityError.keychain(status) }
        }
        q.merge(attributes, uniquingKeysWith: { _, current in current })
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw IdentityError.keychain(status) }
    }
    func identity() throws -> DeviceIdentity {
        if let raw = try load("P256") {
            return try DeviceIdentity(key: P256.Signing.PrivateKey(rawRepresentation: raw))
        }
        let key = P256.Signing.PrivateKey()
        try write(key.rawRepresentation, to: "P256", replace: false)
        return try DeviceIdentity(key: key)
    }
    func read() throws -> TrustedPeer? {
        guard let data = try load("TrustedPeer") else { return nil }
        let peer = try JSONDecoder().decode(TrustedPeer.self, from: data)
        guard peer.pin.count == 64, peer.pin.allSatisfy(\.isHexDigit) else { throw IdentityError.invalid }
        return peer
    }
    func save(_ peer: TrustedPeer?) throws {
        try write(try peer.map { try JSONEncoder().encode($0) }, to: "TrustedPeer", replace: true)
    }
}

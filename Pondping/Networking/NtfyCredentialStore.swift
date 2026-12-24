//
//  NtfyCredentialStore.swift
//  Pondping
//

import Foundation
import Security

/// How Pondping signs in to an ntfy server (#3). ntfy accepts either form on
/// every endpoint.
nonisolated enum NtfyCredentials: Sendable, Hashable, Codable {
    case basic(username: String, password: String)
    /// An access token (`tk_…`) created in the ntfy web app or with
    /// `ntfy token add`.
    case token(String)

    /// The `Authorization` header value. Basic auth is UTF-8, as the server's
    /// `util.BasicAuth` and ntfy-ios's `BasicUser.toHeader` both encode it.
    var authorizationHeader: String {
        switch self {
        case .basic(let username, let password):
            "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        case .token(let token):
            "Bearer " + token
        }
    }
}

/// Where server credentials live. The Keychain in the app and the
/// Notification Service Extension; an in-memory double in tests and UI-test
/// launches.
nonisolated protocol NtfyCredentialStoring: Sendable {
    func load(for server: NtfyServerURL) throws -> NtfyCredentials?
    func save(_ credentials: NtfyCredentials, for server: NtfyServerURL) throws
    /// By the address as stored, so a server whose address `NtfyServerURL` now
    /// refuses doesn't leave its sign-in behind when it's removed (#121).
    func clear(address: String) throws
}

nonisolated extension NtfyCredentialStoring {
    func clear(for server: NtfyServerURL) throws { try clear(address: server.string) }
}

nonisolated enum CredentialStoreError: Error, Equatable {
    case keychain(OSStatus)
    case corruptEntry
}

/// The store a UI-test launch gets instead of the Keychain.
///
/// Copied from Pondscroll. The Keychain is device state, not app state: it
/// outlives an install and every launch on a simulator shares it, so a UI test
/// reading it would pass or fail on whether anyone had ever signed in on that
/// simulator.
nonisolated final class EphemeralCredentialStore: NtfyCredentialStoring, @unchecked Sendable {

    private let lock = NSLock()
    private var stored: [String: NtfyCredentials] = [:]

    init() {}

    func load(for server: NtfyServerURL) throws -> NtfyCredentials? {
        lock.withLock { stored[server.string] }
    }

    func save(_ credentials: NtfyCredentials, for server: NtfyServerURL) throws {
        lock.withLock { stored[server.string] = credentials }
    }

    func clear(address: String) throws {
        lock.withLock { stored[address] = nil }
    }
}

/// Keychain-backed credentials, one generic-password item per server, adapted
/// from Pondscroll's `KeychainCredentialStore` (#3).
///
/// Three things differ from Pondscroll, all for the Notification Service
/// Extension (#12), which runs in its own process and has to authenticate
/// its poll for the message a push announced:
///
/// - **An explicit access group**, the one in `Pondping.entitlements`. Without
///   it, items land in the app's default group, which the extension can't read.
///   The extension must list the same group.
/// - **`AfterFirstUnlockThisDeviceOnly`**, not `WhenUnlocked`. Pushes mostly
///   arrive while the phone is locked, and a `WhenUnlocked` item reads as
///   `errSecInteractionNotAllowed` then, so the notification would show no
///   content. `ThisDeviceOnly` keeps it out of backups that can move to another
///   device. There's no iCloud scope at all: local-only by decision (#20).
/// - **The data protection keychain on macOS.** The file-based macOS keychain
///   ignores access groups. iOS only has the data protection keychain anyway.
///
/// The item's account is the normalised server URL, so the typed spelling of
/// an address can't create a second entry for the same server.
nonisolated struct KeychainCredentialStore: NtfyCredentialStoring {

    /// `$(AppIdentifierPrefix)ca.pickysysadmin.Pondping`, expanded. The
    /// prefix is the team ID, and the entitlement has no runtime API to read
    /// it back, so it's written out here. Keep it in step with the
    /// entitlements file.
    static let sharedAccessGroup = "8WB2PKB5YF.ca.pickysysadmin.Pondping"

    private let service: String
    private let accessGroup: String?

    /// `accessGroup: nil` uses the process's default group. Only tests pass
    /// it, to run without the entitlement.
    init(
        service: String = "ca.pickysysadmin.Pondping.ntfy",
        accessGroup: String? = KeychainCredentialStore.sharedAccessGroup
    ) {
        self.service = service
        self.accessGroup = accessGroup
    }

    private func baseQuery(for server: NtfyServerURL) -> [String: Any] { baseQuery(address: server.string) }

    private func baseQuery(address: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: address,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    func load(for server: NtfyServerURL) throws -> NtfyCredentials? {
        var query = baseQuery(for: server)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw CredentialStoreError.keychain(status)
        }
        guard let credentials = try? JSONDecoder().decode(NtfyCredentials.self, from: data) else {
            throw CredentialStoreError.corruptEntry
        }
        return credentials
    }

    func save(_ credentials: NtfyCredentials, for server: NtfyServerURL) throws {
        let data = try JSONEncoder().encode(credentials)

        // Update in place if an entry exists. SecItemAdd would fail with
        // errSecDuplicateItem otherwise.
        let updateStatus = SecItemUpdate(
            baseQuery(for: server) as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw CredentialStoreError.keychain(updateStatus)
        }

        var insert = baseQuery(for: server)
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(insert as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw CredentialStoreError.keychain(addStatus)
        }
    }

    func clear(address: String) throws {
        let status = SecItemDelete(baseQuery(address: address) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status)
        }
    }

    /// Deletes every item under this store's service. Only the live UI tests'
    /// own service is ever cleared this way (#6). The app's real service is
    /// cleared one server at a time.
    func clearAll() throws {
        var query = baseQuery(for: NtfyServer.ntfySH)
        query.removeValue(forKey: kSecAttrAccount as String)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status)
        }
    }
}

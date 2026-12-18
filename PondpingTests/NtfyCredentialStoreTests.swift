//
//  NtfyCredentialStoreTests.swift
//  PondpingTests
//

import Foundation
import Security
import Testing
@testable import Pondping

/// Credentials per server, in the shared Keychain group (#3). Adapted from
/// Pondscroll's `CredentialStoreTests`.
@Suite("ntfy credential storage", .serialized)
struct NtfyCredentialStoreTests {

    private let basic = NtfyCredentials.basic(username: "phil", password: "mypass")
    private let token = NtfyCredentials.token("tk_AgQdq7mVBoFD37zQVN29RhuMzNIz2")

    /// A unique server per test, so a failed test can't poison the next one.
    private func makeServer() -> NtfyServerURL {
        try! NtfyServerURL("https://\(UUID().uuidString.lowercased()).test.invalid")
    }

    private func makeStore() -> KeychainCredentialStore {
        KeychainCredentialStore(service: "ca.pickysysadmin.Pondping.tests")
    }

    /// The unit tests run hosted in the app, which has the keychain group, so
    /// these should really round-trip. If a configuration ever runs them
    /// without the entitlement, that one status is accepted rather than
    /// failing on something the code can't control.
    private func skipIfUnentitled(_ error: any Error) throws {
        guard case CredentialStoreError.keychain(let status) = error else { throw error }
        try #require(
            status == errSecMissingEntitlement || status == errSecNotAvailable,
            "Unexpected keychain status \(status)"
        )
    }

    @Test("Saving then loading returns the same credentials, for both kinds")
    func roundTrip() throws {
        let store = makeStore()
        for credentials in [basic, token] {
            let server = makeServer()
            do {
                try store.save(credentials, for: server)
            } catch {
                try skipIfUnentitled(error)
                return
            }
            defer { try? store.clear(for: server) }
            #expect(try store.load(for: server) == credentials)
        }
    }

    // THREAT-MODEL I23
    @Test("An item is stored in the shared access group, readable only after first unlock and never migrated")
    func storedAttributes() throws {
        let store = makeStore()
        let server = makeServer()
        do {
            try store.save(token, for: server)
        } catch {
            try skipIfUnentitled(error)
            return
        }
        defer { try? store.clear(for: server) }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ca.pickysysadmin.Pondping.tests",
            kSecAttrAccount as String: server.string,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        #expect(SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess)
        let attributes = try #require(result as? [String: Any])
        #expect(attributes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #expect(attributes[kSecAttrAccessGroup as String] as? String == KeychainCredentialStore.sharedAccessGroup)
    }

    @Test("Saving twice updates in place, and servers don't share entries")
    func updateInPlace() throws {
        let store = makeStore()
        let one = makeServer()
        let two = makeServer()
        do {
            try store.save(basic, for: one)
        } catch {
            try skipIfUnentitled(error)
            return
        }
        defer {
            try? store.clear(for: one)
            try? store.clear(for: two)
        }

        try store.save(token, for: one)
        #expect(try store.load(for: one) == token)
        #expect(try store.load(for: two) == nil)
    }

    @Test("Clearing removes the entry, and clearing again is harmless")
    func clearIsIdempotent() throws {
        let store = makeStore()
        let server = makeServer()
        do {
            try store.save(basic, for: server)
        } catch {
            try skipIfUnentitled(error)
            return
        }
        try store.clear(for: server)
        #expect(try store.load(for: server) == nil)
        try store.clear(for: server)
    }

    @Test("Clearing all removes every server's entry under its own service, and no other service's")
    func clearAllIsScopedToItsService() throws {
        // Its own service, so clearing all can't touch the other tests' items.
        let store = KeychainCredentialStore(service: "ca.pickysysadmin.Pondping.tests.clearAll")
        let other = makeStore()
        let first = makeServer()
        let second = makeServer()
        let bystander = makeServer()
        do {
            try store.save(basic, for: first)
            try store.save(.token("tk_two"), for: second)
            try other.save(basic, for: bystander)
        } catch {
            try skipIfUnentitled(error)
            return
        }
        defer { try? other.clear(for: bystander) }

        try store.clearAll()

        #expect(try store.load(for: first) == nil)
        #expect(try store.load(for: second) == nil)
        #expect(try other.load(for: bystander) == basic)
        try store.clearAll()
    }

    @Test("Loading a server that was never saved returns nil, not an error")
    func missingEntryLoadsAsNil() throws {
        do {
            #expect(try makeStore().load(for: makeServer()) == nil)
        } catch {
            try skipIfUnentitled(error)
        }
    }

    @Test("The ephemeral store keeps entries per server in memory")
    func ephemeral() throws {
        let store = EphemeralCredentialStore()
        let one = makeServer()
        try store.save(basic, for: one)
        #expect(try store.load(for: one) == basic)
        #expect(try store.load(for: makeServer()) == nil)
        try store.clear(for: one)
        #expect(try store.load(for: one) == nil)
    }

    @Test("The shared access group matches the entitlement's expansion")
    func accessGroup() {
        // $(AppIdentifierPrefix) is the team ID plus a dot.
        #expect(KeychainCredentialStore.sharedAccessGroup == "8WB2PKB5YF.ca.pickysysadmin.Pondping")
    }
}

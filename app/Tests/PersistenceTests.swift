import Foundation
import Security
import XCTest
import BsnsSSHCore
@testable import BsnsSSH

@MainActor
final class PersistenceTests: XCTestCase {
    func testHostImportRetriesFailedReadWithoutReplacingExistingHosts() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("hosts.json")
        let existing = SavedHost(label: "Existing", host: "old.example", port: 22, user: "ssh")
        let config = SSHConfigParser.parse("Host new\n  HostName new.example\n  ProxyJump bastion")
        let original = try JSONEncoder().encode([existing])

        // Stand in for a store that cannot be read at startup. An import must
        // fail until the real contents become readable, rather than clearing them.
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let store = HostStore(url: url)
        XCTAssertThrowsError(try store.importConfig(config))
        XCTAssertTrue(store.hosts.isEmpty)
        try FileManager.default.removeItem(at: url)
        try original.write(to: url)

        XCTAssertEqual(try store.importConfig(config), 1)
        let reopened = HostStore(url: url)
        XCTAssertEqual(reopened.hosts.first, existing)
        XCTAssertEqual(reopened.hosts.last?.host, "new.example")
        XCTAssertEqual(reopened.hosts.last?.jump, "bastion")
        XCTAssertEqual(reopened.hosts.last?.user, "")
    }

    func testFailedConfigWriteDoesNotPublishAnImportedHost() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let parent = directory.appendingPathComponent("store")
        let url = parent.appendingPathComponent("hosts.json")
        let store = HostStore(url: url)
        let config = SSHConfigParser.parse("Host new.example")
        try Data().write(to: parent) // Block creation of the directory for the write.
        XCTAssertThrowsError(try store.importConfig(config))
        XCTAssertTrue(store.hosts.isEmpty)
        try FileManager.default.removeItem(at: parent)

        XCTAssertEqual(try store.importConfig(config), 1)
        XCTAssertEqual(HostStore(url: url).hosts.first?.host, "new.example")
    }

    func testKnownHostsImportSurvivesReopeningTheStore() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("known_hosts.json")
        let key = try FileKey.generate(algorithm: .ed25519, comment: "import test")
        let source = "example.test ssh-ed25519 \(key.publicKey.blob.base64EncodedString())"
        let store = KnownHostsStore(url: url)
        XCTAssertEqual(try store.importEntries(KnownHostsParser.parse(source)), 1)
        XCTAssertEqual(KnownHostsStore(url: url).knownHosts.allEntries["example.test"]?.blob, key.publicKey.blob)
    }

    func testAgentRetriesAfterKeychainUnavailable() async throws {
        let key = try FileKey.generate(algorithm: .ed25519, comment: "retry test")
        let store = AgentStore()
        do {
            try await store.loadIfNeeded { throw KeyStore.StoreError.keychainRead(errSecInteractionNotAllowed) }
            XCTFail("An unavailable Keychain is not a successful empty read")
        } catch KeyStore.StoreError.keychainRead(errSecInteractionNotAllowed) {}
        XCTAssertTrue(store.identities.isEmpty)

        try await store.loadIfNeeded { [key] }
        XCTAssertEqual(store.identities.map(\.blob), [key.publicKey.blob])
        try await store.loadIfNeeded { XCTFail("Successful loads should not be repeated"); return [] }
    }

    func testImportedSoftwareKeyIsSavedBeforeSuccessAndCanBeReloaded() async throws {
        let key = try FileKey.generate(algorithm: .ed25519, comment: "persistence test")
        defer { KeyStore.delete(key.id) }
        let store = AgentStore()
        let added = try await store.importKey(key)
        XCTAssertTrue(added)

        let reopened = AgentStore()
        try await reopened.loadIfNeeded()
        XCTAssertTrue(reopened.identities.contains { $0.blob == key.publicKey.blob })
        let duplicate = try await reopened.importKey(key)
        XCTAssertFalse(duplicate)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}

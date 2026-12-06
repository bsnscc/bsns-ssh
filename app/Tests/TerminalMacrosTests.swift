import Foundation
import XCTest
import BsnsSSHCore
@testable import BsnsSSH

@MainActor
final class TerminalMacrosTests: XCTestCase {
    // iOS 1.2 stored this shape as a JSON string in input.macros and as an
    // array under macros in a config bundle. The UUID and order are meaningful.
    private static let legacyJSON = """
    [{"id":"05EF7F04-FD40-4BC8-B1FD-84082A333827","name":"QA macro","sequence":"echo Space hello Enter","favorite":true,"host":"QA.Example"},{"id":"7B77ECF5-BF32-4DF5-A95A-694431D2B5E6","name":"tmux windows","sequence":"C-b w"}]
    """

    func testReadsLegacyPreferencesWithoutMigration() throws {
        let macros = TerminalMacros.decode(Self.legacyJSON)
        XCTAssertEqual(TerminalMacros.key, "input.macros")
        XCTAssertEqual(macros.map(\.name), ["QA macro", "tmux windows"])
        let scoped = try XCTUnwrap(macros.first)
        XCTAssertEqual(scoped.id.uuidString, "05EF7F04-FD40-4BC8-B1FD-84082A333827")
        XCTAssertEqual(scoped.favorite, true)
        XCTAssertTrue(scoped.applies(to: "qa.example"))
        XCTAssertFalse(scoped.applies(to: "other.example"))
        XCTAssertEqual(scoped.bytes, Array("echo hello\r".utf8))
        XCTAssertNil(macros.last?.favorite)
        XCTAssertEqual(macros.last?.bytes, [0x02, 0x77])
        XCTAssertEqual(TerminalMacros.decode(try TerminalMacros.encode(macros)), macros)
    }

    func testDeletingAllDoesNotBringBackTheStarterMacro() {
        XCTAssertEqual(TerminalMacros.decode("").map(\.name), ["tmux windows"])
        XCTAssertEqual(TerminalMacros.decode("[]"), [])
    }

    func testMacroOnlySendsRawBytesToAConnectedMatchingHost() async {
        let session = TerminalSession(spec: .init(host: "qa.example", port: 22, user: "qa",
                                                 agent: Agent(), knownHosts: KnownHosts()), title: "QA")
        let transport = RecordingTransport()
        let scoped = TerminalMacro(name: "tmux chooser", sequence: "C-b w", host: "QA.Example")
        session.runMacro(scoped)
        session.adopt(transport)
        for _ in 0..<20 where session.status != .connected {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.status, .connected)
        XCTAssertTrue(transport.writes.isEmpty, "Adopting a connection must never run macros")
        session.runMacro(TerminalMacro(name: "other host", sequence: "Enter", host: "other.example"))
        session.runMacro(TerminalMacro(name: "empty", sequence: " "))
        XCTAssertTrue(transport.writes.isEmpty)
        session.runMacro(scoped)
        XCTAssertEqual(transport.writes, [[0x02, 0x77]])
    }

    func testLegacyBundleRoundTripAndExplicitReplacement() async throws {
        let suite = "cc.bsns.ssh.macro-test.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let hosts = HostStore(url: directory.appendingPathComponent("hosts.json"))
        let known = KnownHostsStore(url: directory.appendingPathComponent("known_hosts.json"))
        let agent = AgentStore()
        let snippets = SnippetStore()
        let expected = TerminalMacros.decode(Self.legacyJSON)
        let legacy = Data("{\"version\":1,\"hosts\":[],\"macros\":\(Self.legacyJSON)}".utf8)
        var bundle = try ConfigService.decode(legacy, passphrase: nil)
        XCTAssertEqual(bundle.macros, expected)
        var selection = ConfigService.ImportSelection(hosts: false, settings: false, securityKeys: false)

        try await ConfigService.apply(bundle, selection: selection, hosts: hosts, knownHosts: known,
                                      agent: agent, snippets: snippets, macroDefaults: defaults)
        XCTAssertNil(defaults.string(forKey: TerminalMacros.key))
        selection.macros = true
        try await ConfigService.apply(bundle, selection: selection, hosts: hosts, knownHosts: known,
                                      agent: agent, snippets: snippets, macroDefaults: defaults)
        XCTAssertEqual(TerminalMacros.saved(in: defaults), expected)

        let export = try ConfigService.export(hosts: hosts, knownHosts: known, agent: agent, snippets: snippets,
                                             includeKeys: false, passphrase: nil, macroDefaults: defaults)
        XCTAssertEqual(try ConfigService.decode(export, passphrase: nil).macros, expected)

        bundle.macros = nil
        try await ConfigService.apply(bundle, selection: selection, hosts: hosts, knownHosts: known,
                                      agent: agent, snippets: snippets, macroDefaults: defaults)
        XCTAssertEqual(TerminalMacros.saved(in: defaults), expected)
        bundle.macros = []
        try await ConfigService.apply(bundle, selection: selection, hosts: hosts, knownHosts: known,
                                      agent: agent, snippets: snippets, macroDefaults: defaults)
        XCTAssertEqual(TerminalMacros.saved(in: defaults), [])
    }

    private final class RecordingTransport: TerminalTransport {
        var onOutput: (@Sendable (ArraySlice<UInt8>) -> Void)?
        var onClosed: (@Sendable (String?) -> Void)?
        private(set) var writes: [[UInt8]] = []

        func write(_ bytes: ArraySlice<UInt8>) { writes.append(Array(bytes)) }
        func resize(cols: Int32, rows: Int32) {}
        func disconnect() {}
    }
}

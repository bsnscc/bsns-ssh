import Foundation
import Observation
import BsnsSSHCore

/// A saved connection target. Optional fields decode as nil from older
/// `hosts.json` files (written before per-host mosh / jump / groups).
/// `jump` is a ProxyJump spec ("user@bastion[:port]"); `group` is a folder label.
struct SavedHost: Codable, Identifiable, Hashable {
    var id = UUID()
    var label: String
    var host: String
    var port: Int
    var user: String
    var useMosh: Bool?
    var jump: String?
    var group: String?
    /// Fingerprint of the key to authenticate with (SSHKeyFormat fingerprint).
    /// Decodes as nil from older saved hosts — those fall back to the first key.
    var keyID: String?
    /// Optional tmux session to attach on connect (mosh): the server runs
    /// `tmux new-session -A -s <name>`, so the session lives server-side and every
    /// (re)connect — roam recovery or relaunch after an iOS kill — re-attaches the
    /// same window instead of spawning a fresh shell. Decodes as nil from older
    /// saved hosts.
    var tmuxSession: String?
    /// Other addresses for the same machine (a LAN name, a tailnet name). The
    /// connection goes to whichever answers; `host` stays its name. Decodes as
    /// nil from older saved hosts.
    var routes: [String]?
}

/// A missing file is a new store. Protected or corrupt files must be retried,
/// never interpreted as an empty store and overwritten by the next import.
private func loadConfig<Value: Decodable>(from url: URL, empty: Value) throws -> Value {
    let data: Data
    do { data = try Data(contentsOf: url) }
    catch let error as CocoaError where error.code == .fileReadNoSuchFile { return empty }
    return try JSONDecoder().decode(Value.self, from: data)
}

private func writeConfig<Value: Encodable>(_ value: Value, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(value).write(to: url, options: .atomic)
}

/// Saved hosts, persisted to a JSON file (host configs aren't secret).
@MainActor
@Observable
final class HostStore {
    private(set) var hosts: [SavedHost] = []
    private let url: URL
    private var loaded = false

    init(url: URL = AppPaths.support.appendingPathComponent("hosts.json"), loadImmediately: Bool = true) {
        self.url = url
        if loadImmediately { try? loadIfNeeded() }
    }

    func loadIfNeeded() throws {
        guard !loaded else { return }
        hosts = try loadConfig(from: url, empty: [])
        loaded = true
        publishRoutes()
    }

    private func publishRoutes() {
        for host in hosts { RouteBook.shared.set(host.routes ?? [], for: host.host) }
    }

    /// Identity of a saved host: the same `user@host:port` triple is the "same"
    /// host. Saving it again overwrites the entry and keeps the same row ID.
    private func identity(_ h: SavedHost) -> String { "\(h.user)@\(h.host):\(h.port)" }

    func add(_ host: SavedHost) {
        do { try merge([host]) }
        catch { DiagLog.log("storage", "host save failed: \(error.localizedDescription)") }
    }

    func remove(_ host: SavedHost) {
        do {
            try loadIfNeeded()
            try save(hosts.filter { $0.id != host.id })
        } catch { DiagLog.log("storage", "host removal failed: \(error.localizedDescription)") }
    }

    /// Merge imported/pulled hosts, updating matches and appending the rest.
    func merge(_ incoming: [SavedHost]) throws {
        guard !incoming.isEmpty else { return }
        try loadIfNeeded()
        var updated = hosts
        for h in incoming {
            if let i = updated.firstIndex(where: { identity($0) == identity(h) }) {
                var replacement = h
                replacement.id = updated[i].id
                updated[i] = replacement
            } else {
                updated.append(h)
            }
        }
        try save(updated)
    }

    /// Import `ssh_config` Host blocks (carrying ProxyJump), counting new hosts.
    func importConfig(_ configHosts: [SSHConfigHost]) throws -> Int {
        try loadIfNeeded()
        let before = hosts.count
        try merge(configHosts.map {
            SavedHost(label: $0.alias == $0.hostName ? "" : $0.alias,
                      host: $0.hostName, port: $0.port, user: $0.user ?? "",
                      jump: $0.proxyJump)
        })
        return hosts.count - before
    }

    private func save(_ updated: [SavedHost]) throws {
        guard updated != hosts else { return }
        try writeConfig(updated, to: url)
        hosts = updated
        publishRoutes()
    }
}

/// Persisted known_hosts (the stored host keys are public, so a plain file is
/// fine). The TOFU prompt + trust decision live in the UI.
@MainActor
@Observable
final class KnownHostsStore {
    private(set) var knownHosts = KnownHosts()
    private let url: URL
    private var loaded = false

    init(url: URL = AppPaths.support.appendingPathComponent("known_hosts.json"), loadImmediately: Bool = true) {
        self.url = url
        if loadImmediately { try? loadIfNeeded() }
    }

    func loadIfNeeded() throws {
        guard !loaded else { return }
        knownHosts = try loadConfig(from: url, empty: KnownHosts())
        loaded = true
    }

    func trust(host: String, port: UInt16, key: HostKey) {
        do {
            try loadIfNeeded()
            var updated = knownHosts
            updated.trust(host: host, port: port, key: key)
            try save(updated)
        } catch { DiagLog.log("storage", "host trust save failed: \(error.localizedDescription)") }
    }

    func forget(_ identifier: String) {
        do {
            try loadIfNeeded()
            var updated = knownHosts
            updated.forget(identifier)
            try save(updated)
        } catch { DiagLog.log("storage", "host trust removal failed: \(error.localizedDescription)") }
    }

    /// Union imported trusted hosts into ours (existing entries win on conflict).
    func merge(_ incoming: KnownHosts) throws {
        guard !incoming.allEntries.isEmpty else { return }
        try loadIfNeeded()
        try save(KnownHosts(entries: incoming.allEntries.merging(knownHosts.allEntries) { _, mine in mine }))
    }

    /// Trust host keys parsed from a `known_hosts` file (existing entries win).
    func importEntries(_ imported: [KnownHostImport]) throws -> Int {
        try loadIfNeeded()
        var entries = knownHosts.allEntries
        let before = entries.count
        for e in imported where entries[e.identifier] == nil {
            var dec = SSHDecoder(e.blob)
            let keyType = (try? dec.readStringUTF8()) ?? "ssh-unknown"
            entries[e.identifier] = HostKey(keyType: keyType, blob: e.blob)
        }
        try save(KnownHosts(entries: entries))
        return entries.count - before
    }

    private func save(_ updated: KnownHosts) throws {
        guard updated.allEntries != knownHosts.allEntries else { return }
        try writeConfig(updated, to: url)
        knownHosts = updated
    }
}

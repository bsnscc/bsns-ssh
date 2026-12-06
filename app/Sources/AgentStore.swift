import Foundation
import Observation
import BsnsSSHCore

/// App-level holder for the agent and its visible identities. The agent is the
/// heart — every key the UI shows or uses lives here. Keys are persisted in the
/// Keychain and reloaded into the agent on launch.
@MainActor
@Observable
final class AgentStore {
    let agent = Agent()
    private(set) var identities: [SSHPublicKey] = []
    /// Fingerprints of hardware-backed keys, and the subset that are YubiKeys.
    private(set) var hardwareKeyIDs: Set<String> = []
    private(set) var yubiKeyIDs: Set<String> = []
    private(set) var securityKeyIDs: Set<String> = []
    /// Automation keys (fingerprint → the hosts each may sign in to).
    private(set) var peerKeyHosts: [String: [String]] = [:]
    @ObservationIgnored private var didLoad = false
    @ObservationIgnored private var loadTask: Task<Void, Error>?

    /// Whether this device can create Secure Enclave keys (false on the simulator).
    var enclaveAvailable: Bool { SecureEnclaveKey.isAvailable }

    init() {
        #if os(macOS)
        Task {
            do { try await loadIfNeeded() }
            catch { DiagLog.log("keystore", "startup load failed: \(error.localizedDescription)") }
        }
        #endif
    }

    func loadIfNeeded(using load: @escaping () throws -> [any KeyBackend] = KeyStore.loadPersistedKeys) async throws {
        if let loadTask { return try await loadTask.value }
        guard !didLoad else { return }
        let task = Task {
            #if os(macOS)
            await Keychain.migrateIfNeeded()
            #endif
            for key in try load() {
                await agent.add(key)
                if key.requiresUserPresence { hardwareKeyIDs.insert(key.id.rawValue) }
                if let scoped = key as? ScopedKey {
                    hardwareKeyIDs.insert(key.id.rawValue)
                    peerKeyHosts[key.id.rawValue] = scoped.allowedHosts.sorted()
                }
                #if os(iOS)
                if key is YubiKeyPIVKey { yubiKeyIDs.insert(key.id.rawValue) }
                if key is WebAuthnSecurityKey || key is Fido2SecurityKey { securityKeyIDs.insert(key.id.rawValue) }
                #endif
            }
            await refresh()
            didLoad = true
        }
        loadTask = task
        defer { loadTask = nil }
        try await task.value
    }

    #if os(iOS)
    /// Enroll a YubiKey: read its PIV public key and add it as an identity.
    func enrollYubiKey(pin: String, managementKeyHex: String? = nil) async throws {
        let blob = try await YubiKeyCoordinator.shared.enroll(pin: pin, managementKeyHex: managementKeyHex)
        let key = YubiKeyPIVKey.make(publicBlob: blob, slot: YubiKeyCoordinator.slot, comment: "YubiKey")
        try KeyStore.saveYubiKey(key)
        await agent.add(key)
        hardwareKeyIDs.insert(key.id.rawValue)
        yubiKeyIDs.insert(key.id.rawValue)
        await refresh()
    }
    #endif

    func isYubiKey(_ identity: SSHPublicKey) -> Bool {
        yubiKeyIDs.contains(SSHKeyFormat.fingerprint(ofPublicKeyBlob: identity.blob))
    }

    func isSecurityKey(_ identity: SSHPublicKey) -> Bool {
        securityKeyIDs.contains(SSHKeyFormat.fingerprint(ofPublicKeyBlob: identity.blob))
    }

    #if os(iOS)
    /// Enroll a portable OpenSSH FIDO2 resident credential. The private key stays
    /// on the token; iOS stores only the public blob + credential id needed to ask
    /// that token for assertions later.
    func enrollSecurityKey(name: String, pin: String) async throws {
        let result = try await Fido2Coordinator.shared.enroll(pin: pin, name: name)
        let key = Fido2SecurityKey.make(publicBlob: result.publicBlob,
                                        credentialID: result.credentialID,
                                        application: result.application,
                                        comment: name.isEmpty ? "FIDO2 security key" : name)
        try KeyStore.saveFido2(key)
        await agent.add(key)
        hardwareKeyIDs.insert(key.id.rawValue)
        securityKeyIDs.insert(key.id.rawValue)
        await refresh()
    }

    /// Enroll a security-key credential through Apple's WebAuthn prompt. This
    /// works with iOS-managed USB-C/NFC security-key transports, but the
    /// resulting authorized_keys line is tied to the WebAuthn relying-party
    /// domain rather than the portable OpenSSH `ssh:bsns` application string.
    func enrollAppleSecurityKey(name: String) async throws {
        let result = try await WebAuthnCoordinator.shared.enroll(name: name)
        let key = WebAuthnSecurityKey.make(publicBlob: result.publicBlob,
                                           credentialID: result.credentialID,
                                           comment: name.isEmpty ? "iOS security key" : name)
        try KeyStore.saveWebAuthn(key)
        await agent.add(key)
        hardwareKeyIDs.insert(key.id.rawValue)
        securityKeyIDs.insert(key.id.rawValue)
        await refresh()
    }

    /// Import existing portable bsns.SSH resident credentials from a token. This
    /// is the cross-phone path: Android can create the credential, iOS can import
    /// it, and both advertise the same authorized_keys line.
    @discardableResult
    func importSecurityKeys(pin: String) async throws -> Int {
        let results = try await Fido2Coordinator.shared.importResident(pin: pin)
        var existing = Set(identities.map { SSHKeyFormat.fingerprint(ofPublicKeyBlob: $0.blob) })
        var imported = 0
        for result in results {
            let fingerprint = SSHKeyFormat.fingerprint(ofPublicKeyBlob: result.publicBlob)
            guard !existing.contains(fingerprint) else { continue }
            let key = Fido2SecurityKey.make(publicBlob: result.publicBlob,
                                            credentialID: result.credentialID,
                                            application: result.application,
                                            comment: "FIDO2 security key")
            try KeyStore.saveFido2(key)
            await agent.add(key)
            hardwareKeyIDs.insert(key.id.rawValue)
            securityKeyIDs.insert(key.id.rawValue)
            existing.insert(fingerprint)
            imported += 1
        }
        await refresh()
        return imported
    }
    #endif

    func refresh() async {
        identities = await agent.identities()
    }

    func generateKey(_ algorithm: KeyAlgorithm) async {
        guard let key = try? FileKey.generate(algorithm: algorithm, comment: "generated on device") else {
            return
        }
        // Persist before adopting it in-memory: if the Keychain write fails, don't
        // hand the agent a key that won't survive relaunch (it would silently vanish).
        do { try KeyStore.save(key) }
        catch { DiagLog.log("keystore", "generate save failed: \(error.localizedDescription)"); return }
        await agent.add(key)
        await refresh()
    }

    /// Create a non-extractable P-256 key in the Secure Enclave (Face ID per use).
    func generateEnclaveKey() async throws {
        let key = try SecureEnclaveKey.generate(comment: "Secure Enclave key")
        try KeyStore.saveEnclave(key)
        await agent.add(key)
        hardwareKeyIDs.insert(key.id.rawValue)
        await refresh()
    }

    /// Create a key for automation between the user's own machines: in the
    /// Secure Enclave and non-extractable like any other, but it signs without
    /// asking — and only for logins to `hosts`.
    func generatePeerKey(hosts: [String]) async throws {
        let key = try SecureEnclaveKey.generate(comment: "Automation key", unattended: true)
        try KeyStore.savePeer(key, hosts: hosts)
        let scoped = ScopedKey(key, allowedHosts: hosts)
        await agent.add(scoped)
        hardwareKeyIDs.insert(key.id.rawValue)
        peerKeyHosts[key.id.rawValue] = scoped.allowedHosts.sorted()
        await refresh()
    }

    /// Change which hosts an automation key may sign in to.
    func setPeerKeyHosts(_ hosts: [String], for identity: SSHPublicKey) async throws {
        let id = SSHKeyFormat.fingerprint(ofPublicKeyBlob: identity.blob)
        guard let scoped = KeyStore.loadAll().first(where: { $0.id.rawValue == id }) as? ScopedKey,
              let key = scoped.base as? SecureEnclaveKey else { return }
        try KeyStore.savePeer(key, hosts: hosts)
        let updated = ScopedKey(key, allowedHosts: hosts)
        await agent.add(updated)
        peerKeyHosts[id] = updated.allowedHosts.sorted()
    }

    /// The hosts an automation key is limited to; nil for any other key.
    func peerHosts(of identity: SSHPublicKey) -> [String]? {
        peerKeyHosts[SSHKeyFormat.fingerprint(ofPublicKeyBlob: identity.blob)]
    }

    /// Add a key that isn't stored here — one held by a paired device — to the
    /// agent for this run.
    func adopt(remote key: any KeyBackend) async {
        await agent.add(key)
        hardwareKeyIDs.insert(key.id.rawValue)
        await refresh()
    }

    /// Take a key out of the agent without touching stored keys.
    func release(_ id: KeyID) async {
        await agent.remove(id)
        hardwareKeyIDs.remove(id.rawValue)
        await refresh()
    }

    func isHardware(_ identity: SSHPublicKey) -> Bool {
        hardwareKeyIDs.contains(SSHKeyFormat.fingerprint(ofPublicKeyBlob: identity.blob))
    }

    /// Software keys currently held (for export).
    func exportableKeys() -> [FileKey] { KeyStore.loadFileKeys() }

    #if os(iOS)
    /// Security-key metadata currently held. This contains no private key
    /// material; it is the public blob plus the credential handle needed to ask
    /// the same hardware key to sign on another iOS device.
    func exportableSecurityKeyMetadata() -> [ExportedSecurityKey] {
        KeyStore.loadAll().compactMap { key in
            if let webauthn = key as? WebAuthnSecurityKey {
                return ExportedSecurityKey(kind: "webauthn",
                                           publicBlob: webauthn.publicKey.blob,
                                           credentialID: webauthn.credentialID,
                                           application: webauthn.application,
                                           comment: webauthn.publicKey.comment)
            }
            if let fido = key as? Fido2SecurityKey {
                return ExportedSecurityKey(kind: "fido2",
                                           publicBlob: fido.publicKey.blob,
                                           credentialID: fido.credentialID,
                                           application: fido.application,
                                           comment: fido.publicKey.comment)
            }
            return nil
        }
    }
    #endif

    #if !os(iOS)
    /// Security keys aren't usable here; their records are carried so that
    /// config sync passes them on unchanged (see `KeyStore`).
    func exportableSecurityKeyMetadata() -> [ExportedSecurityKey] { KeyStore.loadSecurityKeyMetadata() }

    @discardableResult
    func importSecurityKeyMetadata(_ metadata: ExportedSecurityKey) async throws -> Bool {
        guard !metadata.credentialID.isEmpty, !metadata.publicBlob.isEmpty else { return false }
        let known = Set(KeyStore.loadSecurityKeyMetadata().map(\.publicBlob))
        guard !known.contains(metadata.publicBlob) else { return false }
        try KeyStore.saveSecurityKeyMetadata(metadata)
        return true
    }
    #endif

    /// Import a software key from a config bundle, skipping duplicates.
    func importKey(_ key: FileKey) async throws -> Bool {
        try await loadIfNeeded()
        guard !identities.contains(where: { $0.blob == key.publicKey.blob }) else { return false }
        // Persist before adopting it in-memory (see generateKey): a failed write
        // must not leave a phantom key the agent uses but the Keychain doesn't hold.
        try KeyStore.save(key)
        await agent.add(key)
        await refresh()
        return true
    }

    #if os(iOS)
    /// Import hardware security-key metadata from a config bundle, skipping
    /// duplicates. The physical key is still required for every signature.
    @discardableResult
    func importSecurityKeyMetadata(_ metadata: ExportedSecurityKey) async throws -> Bool {
        guard metadata.credentialID.isEmpty == false,
              Self.isPlausibleSecurityKeyBlob(metadata.publicBlob) else { return false }
        try await loadIfNeeded()
        guard !identities.contains(where: { $0.blob == metadata.publicBlob }) else { return false }

        switch metadata.kind {
        case "webauthn":
            let key = WebAuthnSecurityKey.make(publicBlob: metadata.publicBlob,
                                               credentialID: metadata.credentialID,
                                               application: metadata.application ?? WebAuthnCoordinator.relyingPartyID,
                                               comment: metadata.comment.isEmpty ? "iOS security key" : metadata.comment)
            try KeyStore.saveWebAuthn(key)
            await agent.add(key)
            hardwareKeyIDs.insert(key.id.rawValue)
            securityKeyIDs.insert(key.id.rawValue)
        case "fido2":
            let key = Fido2SecurityKey.make(publicBlob: metadata.publicBlob,
                                            credentialID: metadata.credentialID,
                                            application: metadata.application ?? Fido2Coordinator.application,
                                            comment: metadata.comment.isEmpty ? "FIDO2 security key" : metadata.comment)
            try KeyStore.saveFido2(key)
            await agent.add(key)
            hardwareKeyIDs.insert(key.id.rawValue)
            securityKeyIDs.insert(key.id.rawValue)
        default:
            return false
        }
        await refresh()
        return true
    }
    #endif

    func deleteKey(_ identity: SSHPublicKey) async {
        let id = KeyID(SSHKeyFormat.fingerprint(ofPublicKeyBlob: identity.blob))
        KeyStore.delete(id)
        await agent.remove(id)
        hardwareKeyIDs.remove(id.rawValue)
        peerKeyHosts[id.rawValue] = nil
        yubiKeyIDs.remove(id.rawValue)
        securityKeyIDs.remove(id.rawValue)
        await refresh()
    }

    #if os(iOS)
    private static func isPlausibleSecurityKeyBlob(_ blob: Data) -> Bool {
        guard blob.count >= 4 else { return false }
        let bytes = [UInt8](blob)
        let len = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) |
            (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
        guard len > 0, len <= 128, blob.count >= 4 + Int(len) else { return false }
        let algorithm = String(decoding: bytes[4 ..< 4 + Int(len)], as: UTF8.self)
        return algorithm == KeyAlgorithm.ecdsaSK.rawValue
    }
    #endif
}

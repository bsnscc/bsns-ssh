import Foundation
import Security
import BsnsSSHCore

/// Persists FileKey material in the iOS Keychain — hardware-protected at rest,
/// device-bound, available while unlocked. (Secure Enclave / hardware-token
/// keys never pass through here; they're non-extractable by construction.)
enum KeyStore {
    private static let service = "cc.bsns.ssh.keys"

    enum StoreError: Error, LocalizedError {
        case encodeFailed
        case keychain(OSStatus)
        case keychainRead(OSStatus)

        var errorDescription: String? {
            switch self {
            case .encodeFailed: return "Couldn't encode the key for storage."
            case .keychain(let status):
                let detail = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
                return "Couldn't save the key to the Keychain: \(detail)."
            case .keychainRead(let status):
                let detail = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
                return "Couldn't read saved keys from the Keychain: \(detail)."
            }
        }
    }

    private struct Stored: Codable {
        let algorithm: String
        let material: Data        // software: raw private key; enclave: wrapped key data; hardware: public blob
        let comment: String
        var kind: String?          // nil/"file" = software; "enclave"; "yubikey"; "fido2"; legacy "webauthn"
        var slot: UInt8?           // yubikey: PIV slot
        var credentialID: Data?    // fido2/webauthn: FIDO credential id (material holds the public blob)
        var application: String?   // fido2/webauthn: OpenSSH application / WebAuthn rpId
        var allowedHosts: [String]? // enclave-peer: the only hosts the key may sign in to
    }

    static func save(_ key: FileKey) throws {
        try persist(account: key.id.rawValue, Stored(
            algorithm: key.algorithm.rawValue,
            material: key.exportPrivateKeyMaterial(),
            comment: key.publicKey.comment, kind: "file"))
    }

    static func saveEnclave(_ key: SecureEnclaveKey) throws {
        try persist(account: key.id.rawValue, Stored(
            algorithm: key.algorithm.rawValue,
            material: key.keyData,
            comment: key.publicKey.comment, kind: "enclave"))
    }

    /// An unattended Secure Enclave key and the hosts it is limited to. Saving it
    /// again replaces the host list.
    static func savePeer(_ key: SecureEnclaveKey, hosts: [String]) throws {
        try persist(account: key.id.rawValue, Stored(
            algorithm: key.algorithm.rawValue,
            material: key.keyData,
            comment: key.publicKey.comment, kind: "enclave-peer", allowedHosts: hosts))
    }

    #if os(iOS)
    static func saveYubiKey(_ key: YubiKeyPIVKey) throws {
        try persist(account: key.id.rawValue, Stored(
            algorithm: key.algorithm.rawValue,
            material: key.publicKey.blob,
            comment: key.publicKey.comment, kind: "yubikey", slot: key.slot))
    }

    static func saveWebAuthn(_ key: WebAuthnSecurityKey) throws {
        try persist(account: key.id.rawValue, Stored(
            algorithm: key.algorithm.rawValue,
            material: key.publicKey.blob,
            comment: key.publicKey.comment, kind: "webauthn",
            credentialID: key.credentialID, application: key.application))
    }

    static func saveFido2(_ key: Fido2SecurityKey) throws {
        try persist(account: key.id.rawValue, Stored(
            algorithm: key.algorithm.rawValue,
            material: key.publicKey.blob,
            comment: key.publicKey.comment, kind: "fido2",
            credentialID: key.credentialID, application: key.application))
    }
    #endif

    #if !os(iOS)
    /// Hardware security-key records can't be used on this platform, but they
    /// arrive through config sync and must leave through it again intact —
    /// otherwise syncing from here would drop them from the shared bundle.
    static func saveSecurityKeyMetadata(_ metadata: ExportedSecurityKey) throws {
        try persist(account: SSHKeyFormat.fingerprint(ofPublicKeyBlob: metadata.publicBlob), Stored(
            algorithm: KeyAlgorithm.ecdsaSK.rawValue, material: metadata.publicBlob, comment: metadata.comment,
            kind: metadata.kind, credentialID: metadata.credentialID, application: metadata.application))
    }

    static func loadSecurityKeyMetadata() -> [ExportedSecurityKey] {
        let query: [String: Any] = [
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(Keychain.scoped(query) as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let data = item[kSecValueData as String] as? Data,
                  let stored = try? JSONDecoder().decode(Stored.self, from: data),
                  let kind = stored.kind, kind == "fido2" || kind == "webauthn",
                  let credentialID = stored.credentialID else { return nil }
            return ExportedSecurityKey(kind: kind, publicBlob: stored.material, credentialID: credentialID,
                                       application: stored.application, comment: stored.comment)
        }
    }
    #endif

    /// Persist a record without ever destroying the existing one before the new
    /// write lands: UPDATE in place, and only ADD if there's nothing there yet.
    /// A failed encode or any non-success OSStatus throws, so a caller can never
    /// believe a save succeeded when the Keychain still holds the old (or no) value.
    private static func persist(account: String, _ stored: Stored) throws {
        guard let payload = try? JSONEncoder().encode(stored) else { throw StoreError.encodeFailed }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // WhenUnlocked (not AfterFirstUnlock): key material is only readable while
        // the device is unlocked, never device-locked or from a background launch.
        let attrs: [String: Any] = [
            kSecValueData as String: payload,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(Keychain.scoped(query) as CFDictionary, attrs as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound { throw StoreError.keychain(updateStatus) }
        // Nothing to update — add it. No delete-then-add: a record is never lost.
        let addStatus = SecItemAdd(Keychain.scoped(query.merging(attrs) { _, new in new }) as CFDictionary, nil)
        if addStatus != errSecSuccess { throw StoreError.keychain(addStatus) }
    }

    /// All persisted keys as their backends (software + enclave).
    static func loadAll() -> [any KeyBackend] { (try? loadPersistedKeys()) ?? [] }

    /// An inaccessible Keychain is not an empty one. Callers initializing the
    /// agent must be able to retry rather than caching an empty result.
    static func loadPersistedKeys() throws -> [any KeyBackend] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(Keychain.scoped(query) as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw StoreError.keychainRead(status) }
        guard let items = result as? [[String: Any]] else { throw StoreError.keychainRead(errSecDecode) }

        return items.compactMap { item -> (any KeyBackend)? in
            guard let data = item[kSecValueData as String] as? Data,
                  let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
            if stored.kind == "enclave" {
                return try? SecureEnclaveKey.from(keyData: stored.material, comment: stored.comment)
            }
            if stored.kind == "enclave-peer" {
                // Never loaded bare: without its host list it signs for nothing.
                guard let key = try? SecureEnclaveKey.from(keyData: stored.material, comment: stored.comment,
                                                           unattended: true) else { return nil }
                return ScopedKey(key, allowedHosts: stored.allowedHosts ?? [])
            }
            #if os(iOS)
            if stored.kind == "yubikey" {
                return YubiKeyPIVKey.make(publicBlob: stored.material, slot: stored.slot ?? 0x9a, comment: stored.comment)
            }
            if stored.kind == "webauthn" {
                return WebAuthnSecurityKey.make(publicBlob: stored.material,
                                                credentialID: stored.credentialID ?? Data(),
                                                application: stored.application ?? WebAuthnCoordinator.relyingPartyID,
                                                comment: stored.comment)
            }
            if stored.kind == "fido2" {
                return Fido2SecurityKey.make(publicBlob: stored.material,
                                             credentialID: stored.credentialID ?? Data(),
                                             application: stored.application ?? Fido2Coordinator.application,
                                             comment: stored.comment)
            }
            #else
            // Hardware-token records belong to the iOS app; a software key is the
            // only other kind this platform loads.
            guard stored.kind == nil || stored.kind == "file" else { return nil }
            #endif
            guard let algorithm = KeyAlgorithm(rawValue: stored.algorithm) else { return nil }
            return try? FileKey.from(algorithm: algorithm, privateKeyMaterial: stored.material, comment: stored.comment)
        }
    }

    /// Only the exportable software keys.
    static func loadFileKeys() -> [FileKey] { loadAll().compactMap { $0 as? FileKey } }

    static func delete(_ id: KeyID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.rawValue,
        ]
        SecItemDelete(Keychain.scoped(query) as CFDictionary)
    }
}

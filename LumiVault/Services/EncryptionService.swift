import Foundation
import CryptoKit
import CommonCrypto
import SwiftUI

// MARK: - Environment Key

private struct EncryptionServiceKey: EnvironmentKey {
    static let defaultValue: EncryptionService = EncryptionService()
}

extension EnvironmentValues {
    var encryptionService: EncryptionService {
        get { self[EncryptionServiceKey.self] }
        set { self[EncryptionServiceKey.self] = newValue }
    }
}

actor EncryptionService {
    /// The key new files are encrypted with (this Mac's own).
    private(set) var cachedKey: SymmetricKey?
    private(set) var cachedKeyId: String?
    /// Every unlocked key by id, the current one included. A photo is decrypted
    /// with the key its record names: another Mac's, or this one's before a
    /// passphrase change. With one key, those photos could not be opened.
    private(set) var keys: [String: SymmetricKey] = [:]

    private static let pbkdf2Iterations: UInt32 = 600_000
    // Internal (not private): SyncedSettings reads/writes these keys directly so the
    // salt and keyId can travel to other Macs via settings.json.
    nonisolated static let saltDefaultsKey = "encryption.salt"
    nonisolated static let keyIdDefaultsKey = "encryption.keyId"
    /// Every key identity known on this Mac (its own and other Macs'), as JSON.
    nonisolated static let identitiesDefaultsKey = "encryption.identities"
    private static let infoString = "LumiVault-file-encryption-v1"

    var isKeyAvailable: Bool { cachedKey != nil }

    /// This Mac's key and every unlocked key, read together: an import decides
    /// its stages from one read, so a lock between separate reads can't leave a
    /// stage wired with no key to run it.
    var keySnapshot: (key: SymmetricKey?, keyId: String?, keys: [String: SymmetricKey]) {
        (cachedKey, cachedKeyId, keys)
    }

    // MARK: - Key Derivation

    nonisolated func deriveKey(passphrase: String, salt: Data) -> (key: SymmetricKey, keyId: String) {
        // PBKDF2 with SHA-256 for password stretching
        var derivedBytes = [UInt8](repeating: 0, count: 32)
        let passphraseData = Array(passphrase.utf8)

        let status = salt.withUnsafeBytes { saltBuffer in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2),
                passphraseData, passphraseData.count,
                saltBuffer.bindMemory(to: UInt8.self).baseAddress!, salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                Self.pbkdf2Iterations,
                &derivedBytes, 32
            )
        }

        // On failure derivedBytes would stay all-zero — a fixed, attacker-known key.
        // Our parameters are constant and valid, so this cannot fail in practice; trap
        // loudly rather than ever proceed with a broken key if that invariant is violated.
        precondition(status == CCCryptorStatus(kCCSuccess), "PBKDF2 key derivation failed (status \(status))")

        let key = SymmetricKey(data: derivedBytes)

        // Key ID = first 16 hex chars of SHA-256(derived key)
        let keyHash = SHA256.hash(data: derivedBytes)
        let keyId = keyHash.prefix(8).map { String(format: "%02x", $0) }.joined()

        return (key, keyId)
    }

    /// Make `key` the one new files are encrypted with (and unlock it).
    func setKey(_ key: SymmetricKey, keyId: String) {
        cachedKey = key
        cachedKeyId = keyId
        keys[keyId] = key
    }

    /// Unlock a key for decrypting only (another Mac's, or an earlier one).
    func addKey(_ key: SymmetricKey, keyId: String) {
        keys[keyId] = key
    }

    func clearKey() {
        cachedKey = nil
        cachedKeyId = nil
        keys = [:]
    }

    var unlockedKeyIds: Set<String> { Set(keys.keys) }

    /// The key a record names, or the current one for a record that names none
    /// (encrypted before key ids were recorded).
    func key(forKeyId keyId: String?) throws -> SymmetricKey {
        if let keyId {
            guard let key = keys[keyId] else { throw EncryptionError.keyNotUnlocked(keyId) }
            return key
        }
        guard let key = cachedKey else { throw EncryptionError.noKey }
        return key
    }

    /// Unlock every key among `identities` that `passphrase` derives (this Mac's,
    /// earlier ones, other Macs'), making `ownKeyId` — this Mac's — the one new
    /// files are encrypted with; the others decrypt only.
    ///
    /// `adoptingIfNoOwn` (setting up a Mac with no key of its own yet): one of
    /// those unlocked becomes its own — every identity is published, so photos
    /// encrypted with it open on the other Macs too. Never otherwise: this Mac's
    /// key is merely locked after every launch, and an old or another Mac's
    /// passphrase typed first silently replaced it (undoing a passphrase change).
    /// Switching keys is `makeCurrent`, asked for explicitly.
    @discardableResult
    func unlock(
        passphrase: String, among identities: [EncryptionIdentity], ownKeyId: String?,
        adoptingIfNoOwn: Bool = false
    ) -> (unlocked: Set<String>, adoptedOwn: EncryptionIdentity?) {
        let matches = keys(unlockedBy: passphrase, among: identities)
        for match in matches {
            if match.keyId == ownKeyId {
                setKey(match.key, keyId: match.keyId)
            } else {
                addKey(match.key, keyId: match.keyId)
            }
        }
        var adopted: EncryptionIdentity?
        if adoptingIfNoOwn, cachedKey == nil, let pick = matches.min(by: { $0.keyId < $1.keyId }),
           let identity = identities.first(where: { $0.keyId == pick.keyId }) {
            setKey(pick.key, keyId: pick.keyId)
            adopted = identity
        }
        return (Set(matches.map(\.keyId)), adopted)
    }

    /// Encrypt new files with an unlocked key (the user chose to): false if it
    /// isn't unlocked.
    @discardableResult
    func makeCurrent(keyId: String) -> Bool {
        guard let key = keys[keyId] else { return false }
        cachedKey = key
        cachedKeyId = keyId
        return true
    }

    /// Make `identity` this Mac's own key (the one new files use).
    nonisolated static func adoptOwnIdentity(_ identity: EncryptionIdentity, defaults: UserDefaults = .standard) {
        guard let salt = Data(base64Encoded: identity.salt) else { return }
        defaults.set(salt, forKey: saltDefaultsKey)
        defaults.set(identity.keyId, forKey: keyIdDefaultsKey)
    }

    /// The keys `passphrase` unlocks among `identities`: each salt is derived
    /// once (PBKDF2 is slow on purpose), and a key counts only if its id is one
    /// of the identities for that salt.
    nonisolated func keys(
        unlockedBy passphrase: String, among identities: [EncryptionIdentity]
    ) -> [(keyId: String, key: SymmetricKey)] {
        var bySalt: [String: Set<String>] = [:]
        for identity in identities { bySalt[identity.salt, default: []].insert(identity.keyId) }
        return bySalt.keys.sorted().compactMap { saltB64 in
            guard let salt = Data(base64Encoded: saltB64), !salt.isEmpty else { return nil }
            let (key, keyId) = deriveKey(passphrase: passphrase, salt: salt)
            return bySalt[saltB64]?.contains(keyId) == true ? (keyId, key) : nil
        }
    }

    // MARK: - Salt Management

    nonisolated static func getOrCreateSalt() -> Data {
        if let existing = UserDefaults.standard.data(forKey: saltDefaultsKey) {
            return existing
        }
        var salt = Data(count: 32)
        salt.withUnsafeMutableBytes { buffer in
            _ = SecRandomCopyBytes(kSecRandomDefault, 32, buffer.baseAddress!)
        }
        UserDefaults.standard.set(salt, forKey: saltDefaultsKey)
        return salt
    }

    nonisolated static func storedKeyId() -> String? {
        UserDefaults.standard.string(forKey: keyIdDefaultsKey)
    }

    nonisolated static func storeKeyId(_ keyId: String) {
        UserDefaults.standard.set(keyId, forKey: keyIdDefaultsKey)
    }

    /// Every key identity this Mac knows: those remembered (its own earlier keys,
    /// other Macs'), and its current one.
    nonisolated static func knownIdentities(defaults: UserDefaults = .standard) -> [EncryptionIdentity] {
        var identities = Set<EncryptionIdentity>()
        if let data = defaults.data(forKey: identitiesDefaultsKey),
           let stored = try? JSONDecoder().decode([EncryptionIdentity].self, from: data) {
            identities.formUnion(stored)
        }
        if let keyId = defaults.string(forKey: keyIdDefaultsKey), let salt = defaults.data(forKey: saltDefaultsKey) {
            identities.insert(EncryptionIdentity(keyId: keyId, salt: salt.base64EncodedString()))
        }
        return identities.sorted { ($0.keyId, $0.salt) < ($1.keyId, $1.salt) }
    }

    /// Add identities to those this Mac knows. Never removes one: a photo may
    /// still be encrypted with any of them.
    nonisolated static func rememberIdentities(_ new: [EncryptionIdentity], defaults: UserDefaults = .standard) {
        let all = Set(knownIdentities(defaults: defaults)).union(new)
        guard !all.isEmpty else { return }
        let sorted = all.sorted { ($0.keyId, $0.salt) < ($1.keyId, $1.salt) }
        guard let data = try? JSONEncoder().encode(sorted),
              data != defaults.data(forKey: identitiesDefaultsKey) else { return }
        defaults.set(data, forKey: identitiesDefaultsKey)
    }

    // MARK: - Encrypt / Decrypt Data

    func encrypt(data: Data, associatedData: Data? = nil) throws -> (ciphertext: Data, nonce: AES.GCM.Nonce) {
        guard let key = cachedKey else { throw EncryptionError.noKey }

        let nonce = AES.GCM.Nonce()
        let sealedBox: AES.GCM.SealedBox
        if let ad = associatedData {
            sealedBox = try AES.GCM.seal(data, using: key, nonce: nonce, authenticating: ad)
        } else {
            sealedBox = try AES.GCM.seal(data, using: key, nonce: nonce)
        }

        // Combined = nonce (12) + ciphertext + tag (16)
        // We store nonce separately, so return ciphertext + tag
        guard let combined = sealedBox.combined else {
            throw EncryptionError.sealFailed
        }
        // Strip the 12-byte nonce prefix from combined representation
        let ciphertextAndTag = combined.dropFirst(12)
        return (Data(ciphertextAndTag), nonce)
    }

    func decrypt(ciphertext: Data, nonce: Data, associatedData: Data? = nil, keyId: String? = nil) throws -> Data {
        let key = try key(forKeyId: keyId)

        // Reconstruct combined: nonce + ciphertext + tag
        let combined = nonce + ciphertext
        let sealedBox = try AES.GCM.SealedBox(combined: combined)

        if let ad = associatedData {
            return try AES.GCM.open(sealedBox, using: key, authenticating: ad)
        } else {
            return try AES.GCM.open(sealedBox, using: key)
        }
    }

    // MARK: - File-Level Encrypt / Decrypt

    func encryptFile(at source: URL, to destination: URL, sha256: String) throws -> (nonce: Data, encryptedSize: Int64) {
        let rawData = try Data(contentsOf: source)
        let associatedData = Data(sha256.utf8)

        let (ciphertext, nonce) = try encrypt(data: rawData, associatedData: associatedData)
        try ciphertext.write(to: destination, options: .atomic)

        return (Data(nonce), Int64(ciphertext.count))
    }

    /// Encrypt without actor hop — caller must pass the key. Safe for concurrent use.
    /// `nonce`: an archived photo's recorded nonce, to reproduce its stored bytes
    /// exactly — the same key, nonce, plaintext and associated data (its sha256)
    /// give the same ciphertext, so reusing a nonce for the same photo reveals
    /// nothing new. Never pass one for different bytes. Nil: a fresh nonce.
    nonisolated static func encryptFileWithKey(
        at source: URL, to destination: URL, sha256: String, key: SymmetricKey, nonce nonceData: Data? = nil
    ) throws -> (nonce: Data, encryptedSize: Int64) {
        let rawData = try Data(contentsOf: source)
        let associatedData = Data(sha256.utf8)
        let nonce = try nonceData.map(AES.GCM.Nonce.init(data:)) ?? AES.GCM.Nonce()
        let sealedBox = try AES.GCM.seal(rawData, using: key, nonce: nonce, authenticating: associatedData)
        guard let combined = sealedBox.combined else {
            throw EncryptionError.sealFailed
        }
        // `combined` is nonce(12) + ciphertext + tag; the nonce is stored
        // separately. `dropFirst` already returns a `Data` slice, so write it
        // directly — wrapping it in `Data(...)` would force a full-file copy.
        let ciphertextAndTag = combined.dropFirst(12)
        try ciphertextAndTag.write(to: destination, options: .atomic)
        return (Data(nonce), Int64(ciphertextAndTag.count))
    }

    func decryptFile(at source: URL, to destination: URL, nonce: Data, sha256: String, keyId: String?) throws {
        let ciphertext = try Data(contentsOf: source)
        let associatedData = Data(sha256.utf8)

        let plaintext = try decrypt(ciphertext: ciphertext, nonce: nonce, associatedData: associatedData, keyId: keyId)
        try plaintext.write(to: destination, options: .atomic)
    }

    /// Decrypt file data in memory (for display without temp file), with the key
    /// the record names (`keyId`, its `encryptionKeyId`).
    func decryptData(_ ciphertext: Data, nonce: Data, sha256: String, keyId: String?) throws -> Data {
        let associatedData = Data(sha256.utf8)
        return try decrypt(ciphertext: ciphertext, nonce: nonce, associatedData: associatedData, keyId: keyId)
    }

    /// Verify GCM tag integrity without actor hop. Returns true if the ciphertext
    /// authenticates successfully (tag + AAD match), proving the file is intact.
    nonisolated static func verifyGCMIntegrity(
        at url: URL, nonce: Data, sha256: String, key: SymmetricKey
    ) throws -> Bool {
        try verifyGCMIntegrity(of: Data(contentsOf: url), nonce: nonce, sha256: sha256, key: key)
    }

    /// Whether `ciphertext` decrypts with `key` and `nonce` for the photo `sha256`
    /// — the GCM tag proves it intact and sealed for this photo. False for bytes
    /// too short to be a sealed photo, too.
    nonisolated static func verifyGCMIntegrity(
        of ciphertext: Data, nonce: Data, sha256: String, key: SymmetricKey
    ) throws -> Bool {
        guard ciphertext.count >= 16 else { return false }
        let associatedData = Data(sha256.utf8)
        let sealedBox = try AES.GCM.SealedBox(combined: nonce + ciphertext)
        do {
            _ = try AES.GCM.open(sealedBox, using: key, authenticating: associatedData)
            return true
        } catch CryptoKitError.authenticationFailure {
            return false
        }
    }

    /// The unlocked keys, to hand to work off this actor (the integrity scan).
    func keyring() -> EncryptionKeyring {
        EncryptionKeyring(byId: keys, current: cachedKey)
    }

    // MARK: - Errors

    enum EncryptionError: Error, LocalizedError {
        case noKey
        case keyNotUnlocked(String)
        case sealFailed
        case decryptionFailed

        var errorDescription: String? {
            switch self {
            case .noKey:
                "No encryption key available. Set up a passphrase in Settings > Encryption."
            case .keyNotUnlocked(let keyId):
                "This photo is encrypted with a key that isn't unlocked on this Mac (key ID \(keyId)). "
                    + "Unlock it in Settings > Encryption with the passphrase it was encrypted with."
            case .sealFailed:
                "Encryption failed. The file could not be sealed."
            case .decryptionFailed:
                "Decryption failed. The passphrase may be incorrect or the file may be corrupted."
            }
        }
    }
}

/// A snapshot of the unlocked keys: the key a record names, or the current one
/// for a record that names none.
nonisolated struct EncryptionKeyring: Sendable {
    let byId: [String: SymmetricKey]
    let current: SymmetricKey?

    static let empty = EncryptionKeyring(byId: [:], current: nil)

    func key(for keyId: String?) -> SymmetricKey? {
        keyId.map { byId[$0] } ?? current
    }

    /// Whether `data` is `snapshot`'s photo sealed with its key and nonce; nil
    /// when that can't be told here (not encrypted, no nonce, key not unlocked).
    func verifies(_ data: Data, for snapshot: ImageSnapshot) -> Bool? {
        guard snapshot.isEncrypted, let nonce = snapshot.encryptionNonce,
              let key = key(for: snapshot.encryptionKeyId) else { return nil }
        return (try? EncryptionService.verifyGCMIntegrity(of: data, nonce: nonce, sha256: snapshot.sha256, key: key)) ?? false
    }
}

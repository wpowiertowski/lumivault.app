import Testing
import Foundation
@testable import LumiVault
import CryptoKit

private typealias CryptoKitKey = SymmetricKey

// MARK: - SettingsSyncService Tests
//
// Exercises the settings.json pull-apply-push cycle against a temp directory and an
// isolated UserDefaults suite, using the test-only initializer that bypasses
// NSFileCoordinator and the iCloud ubiquity container.

@Suite
@MainActor
struct SettingsSyncServiceTests {

    // MARK: - Helpers

    func makeDefaults() -> (suiteName: String, defaults: UserDefaults) {
        let name = "lumivault-settings-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (name, defaults)
    }

    func makeSyncURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("lumivault-settings-sync-\(UUID().uuidString)")
            .appendingPathComponent("settings.json")
    }

    func writeRemote(_ settings: SyncedSettings, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(settings).write(to: url, options: .atomic)
    }

    func readRemote(_ url: URL) throws -> SyncedSettings {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SyncedSettings.self, from: try Data(contentsOf: url))
    }

    // MARK: - Push

    @Test func pushWritesLocalPreferencesToDocument() async throws {
        let syncURL = makeSyncURL()
        defer { try? FileManager.default.removeItem(at: syncURL.deletingLastPathComponent()) }
        let (suiteName, defaults) = makeDefaults()

        defaults.set(0.7, forKey: "importJpegQuality")
        defaults.set(true, forKey: "importGeneratePAR2")
        defaults.set("my-bucket", forKey: "b2BucketName")

        let service = SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteName)
        try await service.sync(localVolumes: [])

        let doc = try readRemote(syncURL)
        #expect(doc.importJpegQuality == 0.7)
        #expect(doc.importGeneratePAR2 == true)
        #expect(doc.b2BucketName == "my-bucket")
        // Keys never touched locally stay absent rather than pushing defaults.
        #expect(doc.importDetectNearDuplicates == nil)
    }

    @Test func captureNormalizesVolumeOrderSoRepeatedSyncsSettle() async throws {
        // [VolumeIdentity] compares order-sensitively in contentEquals, and
        // volume fetch order is unspecified. Unsorted input made every sync
        // pass see "changed" content and rewrite settings.json — re-triggering
        // the metadata query in an endless single-Mac loop.
        let (_, defaults) = makeDefaults()
        let v1 = VolumeIdentity(volumeID: "vol-a", label: "Archive A")
        let v2 = VolumeIdentity(volumeID: "vol-b", label: "Archive B")

        let first = SyncedSettings.capture(
            defaults: defaults, localVolumes: [v1, v2], deviceID: "dev-1", remote: nil
        )
        let reordered = SyncedSettings.capture(
            defaults: defaults, localVolumes: [v2, v1], deviceID: "dev-1", remote: first
        )

        #expect(reordered.contentEquals(first))
    }

    @Test func repeatedSyncWithReorderedVolumesDoesNotRewriteDocument() async throws {
        let syncURL = makeSyncURL()
        defer { try? FileManager.default.removeItem(at: syncURL.deletingLastPathComponent()) }
        let (suiteName, _) = makeDefaults()

        let v1 = VolumeIdentity(volumeID: "vol-a", label: "Archive A")
        let v2 = VolumeIdentity(volumeID: "vol-b", label: "Archive B")

        let service = SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteName)
        try await service.sync(localVolumes: [v1, v2])
        let dateAfterFirst = try FileManager.default
            .attributesOfItem(atPath: syncURL.path)[.modificationDate] as? Date

        // Same volumes, opposite order — must be a no-op, not a rewrite.
        try await service.sync(localVolumes: [v2, v1])
        let dateAfterSecond = try FileManager.default
            .attributesOfItem(atPath: syncURL.path)[.modificationDate] as? Date

        #expect(dateAfterFirst == dateAfterSecond)
    }

    // MARK: - Pull / apply

    @Test func pullAppliesNewerRemoteToDefaults() async throws {
        let syncURL = makeSyncURL()
        defer { try? FileManager.default.removeItem(at: syncURL.deletingLastPathComponent()) }
        let (suiteName, defaults) = makeDefaults()

        var remote = SyncedSettings(version: 1, lastUpdated: .now)
        remote.importJpegQuality = 0.5
        remote.b2Enabled = true
        try writeRemote(remote, to: syncURL)

        let service = SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteName)
        try await service.sync(localVolumes: [])

        #expect(defaults.double(forKey: "importJpegQuality") == 0.5)
        #expect(defaults.bool(forKey: "b2Enabled") == true)
    }

    @Test func secondSyncIsANoOp() async throws {
        let syncURL = makeSyncURL()
        defer { try? FileManager.default.removeItem(at: syncURL.deletingLastPathComponent()) }
        let (suiteName, defaults) = makeDefaults()
        defaults.set(0.9, forKey: "importJpegQuality")

        let service = SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteName)
        try await service.sync(localVolumes: [])
        let firstWrite = try Data(contentsOf: syncURL)

        try await service.sync(localVolumes: [])
        let secondWrite = try Data(contentsOf: syncURL)

        // No local change between syncs → the document must not be rewritten
        // (no push ping-pong between Macs).
        #expect(firstWrite == secondWrite)
    }

    // MARK: - Encryption identity

    @Test func adoptsRemoteEncryptionIdentityWhenNoLocalKey() async throws {
        let syncURL = makeSyncURL()
        defer { try? FileManager.default.removeItem(at: syncURL.deletingLastPathComponent()) }
        let (suiteName, defaults) = makeDefaults()

        let salt = Data((0..<32).map { UInt8($0) })
        var remote = SyncedSettings(version: 1, lastUpdated: .now)
        remote.encryptionSalt = salt.base64EncodedString()
        remote.encryptionKeyId = "aabbccdd00112233"
        try writeRemote(remote, to: syncURL)

        let service = SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteName)
        try await service.sync(localVolumes: [])

        #expect(defaults.data(forKey: EncryptionService.saltDefaultsKey) == salt)
        #expect(defaults.string(forKey: EncryptionService.keyIdDefaultsKey) == "aabbccdd00112233")
    }

    @Test func neverOverwritesExistingLocalKeyAndKeepsRemoteIdentityInDocument() async throws {
        let syncURL = makeSyncURL()
        defer { try? FileManager.default.removeItem(at: syncURL.deletingLastPathComponent()) }
        let (suiteName, defaults) = makeDefaults()

        // This device already has its own (divergent) key.
        let localSalt = Data(repeating: 0x22, count: 32)
        defaults.set(localSalt, forKey: EncryptionService.saltDefaultsKey)
        defaults.set("localkey00000000", forKey: EncryptionService.keyIdDefaultsKey)

        var remote = SyncedSettings(version: 1, lastUpdated: .now)
        remote.encryptionSalt = Data(repeating: 0x11, count: 32).base64EncodedString()
        remote.encryptionKeyId = "remotekey0000000"
        try writeRemote(remote, to: syncURL)

        let service = SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteName)
        try await service.sync(localVolumes: [])

        // Local key untouched…
        #expect(defaults.data(forKey: EncryptionService.saltDefaultsKey) == localSalt)
        #expect(defaults.string(forKey: EncryptionService.keyIdDefaultsKey) == "localkey00000000")
        // …and the shared document still carries the first writer's identity.
        let doc = try readRemote(syncURL)
        #expect(doc.encryptionKeyId == "remotekey0000000")
    }

    // MARK: - Encryption across Macs

    /// A Mac's encryption set-up as the Encryption settings make it: a salt, the
    /// key it derives, and the identity remembered.
    private func setUpKey(_ passphrase: String, salt: Data, on defaults: UserDefaults,
                          with service: EncryptionService) -> (key: CryptoKitKey, keyId: String) {
        let (key, keyId) = service.deriveKey(passphrase: passphrase, salt: salt)
        defaults.set(salt, forKey: EncryptionService.saltDefaultsKey)
        defaults.set(keyId, forKey: EncryptionService.keyIdDefaultsKey)
        EncryptionService.rememberIdentities([EncryptionIdentity(keyId: keyId, salt: salt.base64EncodedString())],
                                             defaults: defaults)
        return (key, keyId)
    }

    /// A photo encrypted with `key`: its ciphertext and nonce.
    private func encryptPhoto(_ plaintext: Data, sha256: String, key: CryptoKitKey) throws -> (Data, Data) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lumivault-enc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("photo.jpg")
        let sealed = dir.appendingPathComponent("photo.jpg.enc")
        try plaintext.write(to: source)
        let (nonce, _) = try EncryptionService.encryptFileWithKey(at: source, to: sealed, sha256: sha256, key: key)
        return (try Data(contentsOf: sealed), nonce)
    }

    /// Unlock on a Mac what `passphrase` opens among the keys it knows, as Settings does.
    private func unlock(_ passphrase: String, on defaults: UserDefaults, into service: EncryptionService,
                        settingUp: Bool = false) async -> Set<String> {
        let result = await service.unlock(passphrase: passphrase, among: EncryptionService.knownIdentities(defaults: defaults),
                                          ownKeyId: defaults.string(forKey: EncryptionService.keyIdDefaultsKey),
                                          adoptingIfNoOwn: settingUp)
        if let adopted = result.adoptedOwn { EncryptionService.adoptOwnIdentity(adopted, defaults: defaults) }
        return result.unlocked
    }

    /// Set up on one Mac, a photo encrypted there opens on another once settings
    /// sync — the same passphrase derives the same key from the shared salt.
    @Test func aPhotoEncryptedOnOneMacDecryptsOnAnother() async throws {
        let syncURL = makeSyncURL()
        defer { try? FileManager.default.removeItem(at: syncURL.deletingLastPathComponent()) }
        let (suiteA, macA) = makeDefaults()
        let (suiteB, macB) = makeDefaults()
        let encA = EncryptionService(), encB = EncryptionService()

        let (keyA, idA) = setUpKey("correct horse", salt: Data(repeating: 0xA1, count: 32), on: macA, with: encA)
        try await SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteA).sync(localVolumes: [])
        let plaintext = Data("a photo's bytes".utf8)
        let (ciphertext, nonce) = try encryptPhoto(plaintext, sha256: "sha-a", key: keyA)

        try await SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteB).sync(localVolumes: [])
        #expect(await unlock("wrong horse", on: macB, into: encB).isEmpty, "a wrong passphrase unlocked a key")
        #expect(await unlock("correct horse", on: macB, into: encB) == [idA])
        #expect(try await encB.decryptData(ciphertext, nonce: nonce, sha256: "sha-a", keyId: idA) == plaintext)
    }

    /// Each Mac set up its own key before it saw the other's: two salts, so the
    /// same passphrase derived two keys, and neither Mac knew the other's salt —
    /// each one's photos opened nowhere else. Settings now carry every key's
    /// identity, so the passphrase unlocks both keys on both Macs.
    @Test func macsThatSetUpTheirOwnKeysOpenEachOthersPhotos() async throws {
        let syncURL = makeSyncURL()
        defer { try? FileManager.default.removeItem(at: syncURL.deletingLastPathComponent()) }
        let (suiteA, macA) = makeDefaults()
        let (suiteB, macB) = makeDefaults()
        let encA = EncryptionService(), encB = EncryptionService()

        let (keyA, idA) = setUpKey("correct horse", salt: Data(repeating: 0xA1, count: 32), on: macA, with: encA)
        let (keyB, idB) = setUpKey("correct horse", salt: Data(repeating: 0xB2, count: 32), on: macB, with: encB)
        #expect(idA != idB)
        let fromA = try encryptPhoto(Data("from A".utf8), sha256: "sha-a", key: keyA)
        let fromB = try encryptPhoto(Data("from B".utf8), sha256: "sha-b", key: keyB)

        for suite in [suiteA, suiteB, suiteA] {
            try await SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suite).sync(localVolumes: [])
        }
        #expect(await unlock("correct horse", on: macA, into: encA) == [idA, idB])
        #expect(await unlock("correct horse", on: macB, into: encB) == [idA, idB])
        #expect(try await encA.decryptData(fromB.0, nonce: fromB.1, sha256: "sha-b", keyId: idB) == Data("from B".utf8))
        #expect(try await encB.decryptData(fromA.0, nonce: fromA.1, sha256: "sha-a", keyId: idA) == Data("from A".utf8))
        // Each Mac still encrypts new photos with its own key.
        #expect(await encA.cachedKeyId == idA)
        #expect(await encB.cachedKeyId == idB)
    }

    /// A passphrase change makes a new key; photos encrypted before keep the old
    /// one. Both stay openable, on this Mac and the others.
    @Test func photosFromBeforeAndAfterAPassphraseChangeOpenEverywhere() async throws {
        let syncURL = makeSyncURL()
        defer { try? FileManager.default.removeItem(at: syncURL.deletingLastPathComponent()) }
        let (suiteA, macA) = makeDefaults()
        let (suiteB, macB) = makeDefaults()
        let encA = EncryptionService(), encB = EncryptionService()
        let salt = Data(repeating: 0xA1, count: 32)

        let (oldKey, oldId) = setUpKey("old phrase", salt: salt, on: macA, with: encA)
        try await SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteA).sync(localVolumes: [])
        try await SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteB).sync(localVolumes: [])
        let before = try encryptPhoto(Data("before".utf8), sha256: "sha-1", key: oldKey)

        let (newKey, newId) = setUpKey("new phrase", salt: salt, on: macA, with: encA)   // the change
        try await SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteA).sync(localVolumes: [])
        let after = try encryptPhoto(Data("after".utf8), sha256: "sha-2", key: newKey)

        try await SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteB).sync(localVolumes: [])
        #expect(await unlock("new phrase", on: macB, into: encB) == [newId])
        // B's own key is the old one: the new opens for viewing, and B switches to it
        // only when asked (silently, an old passphrase typed first undid a change).
        #expect(await encB.cachedKeyId == nil)
        #expect(await encB.makeCurrent(keyId: newId))
        #expect(await encB.cachedKeyId == newId)
        #expect(await unlock("old phrase", on: macB, into: encB) == [oldId])

        // On Mac A after a relaunch, the old passphrase typed first doesn't make the
        // old key A's own again.
        let relaunchedA = EncryptionService()
        #expect(await unlock("old phrase", on: macA, into: relaunchedA) == [oldId])
        #expect(await relaunchedA.cachedKeyId == nil)
        #expect(macA.string(forKey: EncryptionService.keyIdDefaultsKey) == newId)

        // A new Mac set up with the new passphrase takes the new key as its own.
        let (suiteC, macC) = makeDefaults()
        let encC = EncryptionService()
        try await SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteC).sync(localVolumes: [])
        #expect(await unlock("new phrase", on: macC, into: encC, settingUp: true) == [newId])
        #expect(await encC.cachedKeyId == newId)
        #expect(macC.string(forKey: EncryptionService.keyIdDefaultsKey) == newId)
        #expect(try await encB.decryptData(after.0, nonce: after.1, sha256: "sha-2", keyId: newId) == Data("after".utf8))
        #expect(try await encB.decryptData(before.0, nonce: before.1, sha256: "sha-1", keyId: oldId) == Data("before".utf8))
    }

    /// A photo whose key isn't unlocked says which key it needs — decrypting with
    /// the current key instead failed as "unable to load".
    @Test func aPhotoWhoseKeyIsntUnlockedNamesIt() async throws {
        let service = EncryptionService()
        let (key, keyId) = service.deriveKey(passphrase: "p", salt: Data(repeating: 1, count: 32))
        await service.setKey(key, keyId: keyId)
        let (ciphertext, nonce) = try encryptPhoto(Data("x".utf8), sha256: "s", key: key)
        #expect(try await service.decryptData(ciphertext, nonce: nonce, sha256: "s", keyId: nil) == Data("x".utf8))
        await #expect(throws: EncryptionService.EncryptionError.self) {
            _ = try await service.decryptData(ciphertext, nonce: nonce, sha256: "s", keyId: "someone-else")
        }
    }

    // MARK: - Volume identities

    @Test func volumeSlotsMergePerHost() async throws {
        let syncURL = makeSyncURL()
        defer { try? FileManager.default.removeItem(at: syncURL.deletingLastPathComponent()) }
        let (suiteName, defaults) = makeDefaults()
        defaults.set("device-me", forKey: SyncedSettings.deviceIDDefaultsKey)

        let otherVolume = VolumeIdentity(volumeID: "vol-other", label: "Backup A")
        var remote = SyncedSettings(version: 1, lastUpdated: .now)
        remote.volumesByHost = ["device-other": [otherVolume]]
        try writeRemote(remote, to: syncURL)

        let myVolume = VolumeIdentity(volumeID: "vol-mine", label: "Backup B")
        let service = SettingsSyncService(syncURL: syncURL, defaultsSuiteName: suiteName)
        try await service.sync(localVolumes: [myVolume])

        // Document holds both hosts' slots.
        let doc = try readRemote(syncURL)
        #expect(doc.volumesByHost?["device-other"] == [otherVolume])
        #expect(doc.volumesByHost?["device-me"] == [myVolume])

        // The other Mac's volume is exposed locally for the "Locate…" UI.
        #expect(SyncedSettings.knownRemoteVolumes(defaults: defaults) == [otherVolume])
    }
}

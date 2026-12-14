import SwiftUI
import SwiftData

struct EncryptionSettingsView: View {
    @Environment(\.encryptionService) private var encryptionService
    @Environment(SyncCoordinator.self) private var syncCoordinator
    @Environment(\.modelContext) private var modelContext
    /// Keys this library's photos are encrypted with that aren't unlocked here.
    @State private var lockedKeyIds: [String] = []
    /// Of those, the ones whose salt hasn't reached this Mac (their Mac hasn't
    /// synced settings): no passphrase can unlock them yet.
    @State private var unknownKeyIds: [String] = []
    /// Unlocked for viewing, though this Mac encrypts with another (locked) key:
    /// offered as the key for new photos, never switched to silently.
    @State private var switchableKeyId: String?
    @State private var anyKeyUnlocked = false
    @State private var isWorking = false
    @AppStorage("encryptionEnabled") private var encryptionEnabled = false
    @State private var passphrase = ""
    @State private var confirmPassphrase = ""
    @State private var isKeyLoaded = false
    @State private var storedKeyId: String?
    @State private var showingChangePassphrase = false
    @State private var errorMessage: String?
    @State private var successMessage: String?

    var body: some View {
        Form {
            Section("Status") {
                HStack(spacing: 8) {
                    Image(systemName: isKeyLoaded ? "lock.fill" : "lock.open")
                        .foregroundStyle(isKeyLoaded ? .green : .secondary)
                    Text(isKeyLoaded ? "Encryption key loaded" : "No encryption key")
                        .font(Constants.Design.monoBody)
                }

                if let keyId = storedKeyId {
                    HStack {
                        Text("Key ID")
                            .font(Constants.Design.monoCaption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(keyId)
                            .font(Constants.Design.monoCaption)
                            .textSelection(.enabled)
                    }
                }
            }

            if storedKeyId != nil {
                Section("Default") {
                    Toggle("Encrypt imports by default", isOn: $encryptionEnabled)
                        .accessibilityIdentifier("encryption.defaultToggle")
                    Text(encryptionEnabled
                         ? "Every import, album updates included, is encrypted and needs the key unlocked: while it's "
                            + "locked, imports are refused. A Photos import can turn encryption off for that import "
                            + "while the key is unlocked."
                         : "Imports are stored unencrypted and don't need the key. Adding photos to an album whose "
                            + "photos are encrypted asks first whether to encrypt them.")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.secondary)
                    Text("This setting syncs to your other Macs.")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.tertiary)
                }
            }

            if isKeyLoaded, !lockedKeyIds.isEmpty {
                Section("Other Keys") {
                    Text("Some photos are encrypted with keys that aren't unlocked on this Mac — another Mac's, or "
                         + "this one's before a passphrase change: \(lockedKeyIds.joined(separator: ", ")). Enter the "
                         + "passphrase they were encrypted with to open them here.")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.secondary)
                    SecureField("Passphrase", text: $passphrase)
                        .font(Constants.Design.monoBody)
                    Button("Unlock") { unlockKey(otherKeys: true) }
                        .disabled(passphrase.isEmpty || isWorking)
                    if !unknownKeyIds.isEmpty {
                        Text("This Mac doesn't know \(unknownKeyIds.joined(separator: ", ")) yet: turn on iCloud "
                             + "sync on the Mac that uses it and let it sync settings, then unlock it here.")
                            .font(Constants.Design.monoCaption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if storedKeyId == nil {
                Section("Set Up Encryption") {
                    SecureField("Passphrase", text: $passphrase)
                        .font(Constants.Design.monoBody)
                        .accessibilityIdentifier("encryption.passphrase")
                    SecureField("Confirm Passphrase", text: $confirmPassphrase)
                        .font(Constants.Design.monoBody)
                        .accessibilityIdentifier("encryption.confirmPassphrase")

                    Button("Create Encryption Key") {
                        createKey()
                    }
                    .disabled(passphrase.isEmpty || passphrase != confirmPassphrase || isWorking)
                    .accessibilityIdentifier("encryption.createKey")
                }
            } else {
                Section("Unlock") {
                    if !isKeyLoaded {
                        SecureField("Passphrase", text: $passphrase)
                            .font(Constants.Design.monoBody)
                            .accessibilityIdentifier("encryption.unlockPassphrase")

                        if let candidate = switchableKeyId, let own = storedKeyId {
                            Text("This passphrase opens key \(candidate) for viewing. This Mac encrypts new photos "
                                 + "with key \(own), which is still locked: unlock it with its passphrase, or use "
                                 + "\(candidate) for new photos instead.")
                                .font(Constants.Design.monoCaption)
                                .foregroundStyle(.secondary)
                            Button("Use \(candidate) for New Photos") { useForNewPhotos(candidate) }
                        }
                        HStack {
                            Button("Unlock") { unlockKey(otherKeys: false) }
                                .disabled(passphrase.isEmpty || isWorking)
                                .accessibilityIdentifier("encryption.unlock")
                            // Also locks keys opened for viewing while this Mac's own stays locked.
                            Button("Lock") { lockKey() }
                                .disabled(!anyKeyUnlocked)
                        }
                    } else {
                        Button("Lock Key") { lockKey() }
                    }
                }

                Section("Change Passphrase") {
                    Button("Change Passphrase...") {
                        showingChangePassphrase = true
                    }
                }
            }

            Section {
                Text("Files are encrypted with AES-256-GCM using a key derived from your passphrase via PBKDF2 (600,000 iterations). If you lose your passphrase, encrypted files are permanently unrecoverable. Thumbnails and catalog metadata remain accessible without the key.")
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.secondary)
            }

            if let error = errorMessage {
                Section {
                    Text(error)
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.red)
                }
            }

            if let success = successMessage {
                Section {
                    Label(success, systemImage: "checkmark.circle.fill")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.green)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingChangePassphrase) {
            ChangePassphraseSheet(encryptionService: encryptionService) {
                refreshState()
            }
        }
        .task { refreshState() }
    }

    private func createKey() {
        errorMessage = nil
        successMessage = nil

        guard passphrase == confirmPassphrase else {
            errorMessage = "Passphrases do not match."
            return
        }

        let entered = passphrase
        isWorking = true
        Task {
            defer { isWorking = false }
            // Another Mac may already have a key: take the shared one (its salt) first,
            // so the same passphrase derives the same key. Set up before it arrived,
            // this Mac made its own salt — and a key no other Mac could derive.
            await syncCoordinator.syncSettings()
            if let shared = EncryptionService.storedKeyId() {
                // Any shared key will do (the one first set up, or one set by a
                // passphrase change on another Mac): it becomes this Mac's own.
                let unlocked = await unlock(with: entered, adoptingIfNoOwn: true)
                if !unlocked.isEmpty {
                    // Joining the other Macs' key keeps their encryption default (just
                    // synced): set here, it turned a default they'd switched off back on.
                    passphrase = ""
                    confirmPassphrase = ""
                    successMessage = "Your other Macs' encryption key is unlocked here too."
                } else {
                    errorMessage = "Your other Macs already use an encryption key (key ID \(shared)), and this "
                        + "passphrase doesn't unlock it or any other key they use. Enter a passphrase set up on them."
                }
                refreshState()
                return
            }

            let salt = EncryptionService.getOrCreateSalt()
            let service = encryptionService
            let (key, keyId) = await Task.detached { service.deriveKey(passphrase: entered, salt: salt) }.value
            await encryptionService.setKey(key, keyId: keyId)
            EncryptionService.storeKeyId(keyId)
            EncryptionService.rememberIdentities([EncryptionIdentity(keyId: keyId, salt: salt.base64EncodedString())])
            encryptionEnabled = true
            passphrase = ""
            confirmPassphrase = ""
            successMessage = "Encryption key created."
            refreshState()
            await syncCoordinator.syncSettings()   // publish it for the other Macs
        }
    }

    /// Unlock every known key (this Mac's, earlier ones, other Macs') that
    /// `passphrase` derives, making this Mac's own the one new files use.
    /// Returns the ids unlocked.
    private func unlock(with passphrase: String, adoptingIfNoOwn: Bool = false) async -> Set<String> {
        let result = await encryptionService.unlock(passphrase: passphrase, among: EncryptionService.knownIdentities(),
                                                    ownKeyId: EncryptionService.storedKeyId(),
                                                    adoptingIfNoOwn: adoptingIfNoOwn)
        if let adopted = result.adoptedOwn {
            // Not the encryption default: that's the user's, synced from the other Macs.
            EncryptionService.adoptOwnIdentity(adopted)
        }
        return result.unlocked
    }

    /// `otherKeys`: from the Other Keys section, unlocking keys photos need.
    private func unlockKey(otherKeys: Bool) {
        errorMessage = nil
        successMessage = nil
        switchableKeyId = nil
        let entered = passphrase
        let wanted = Set(lockedKeyIds)
        isWorking = true
        Task {
            defer { isWorking = false }
            let unlocked = await unlock(with: entered)
            let own = EncryptionService.storedKeyId()
            if unlocked.isEmpty {
                errorMessage = "Incorrect passphrase. It doesn't unlock any key this Mac knows."
            } else if otherKeys, !wanted.isEmpty, unlocked.isDisjoint(with: wanted) {
                errorMessage = "This passphrase doesn't unlock any of the locked keys."
            } else if !otherKeys, let own, !unlocked.contains(own), await !encryptionService.isKeyAvailable {
                // Opened other keys, not this Mac's: offer the switch, don't make it.
                passphrase = ""
                switchableKeyId = unlocked.sorted().first
            } else {
                passphrase = ""
                successMessage = unlocked.count == 1
                    ? "Key \(unlocked.first ?? "") unlocked."
                    : "Keys \(unlocked.sorted().joined(separator: ", ")) unlocked."
            }
            refreshState()
        }
    }

    private func useForNewPhotos(_ keyId: String) {
        guard let identity = EncryptionService.knownIdentities().first(where: { $0.keyId == keyId }) else { return }
        Task {
            guard await encryptionService.makeCurrent(keyId: keyId) else { return }
            // Which key new photos use; whether they're encrypted is the default's call.
            EncryptionService.adoptOwnIdentity(identity)
            switchableKeyId = nil
            successMessage = "New photos are encrypted with key \(keyId)."
            refreshState()
        }
    }

    private func lockKey() {
        switchableKeyId = nil
        Task {
            await encryptionService.clearKey()
            successMessage = nil
            refreshState()
        }
    }

    private func refreshState() {
        storedKeyId = EncryptionService.storedKeyId()
        let used = Self.keyIdsInUse(modelContext)
        let known = Set(EncryptionService.knownIdentities().map(\.keyId))
        Task {
            isKeyLoaded = await encryptionService.isKeyAvailable
            let unlockedIds = await encryptionService.unlockedKeyIds
            anyKeyUnlocked = !unlockedIds.isEmpty
            if let candidate = switchableKeyId, !unlockedIds.contains(candidate) { switchableKeyId = nil }
            lockedKeyIds = used.subtracting(unlockedIds).sorted()
            unknownKeyIds = lockedKeyIds.filter { !known.contains($0) }
        }
    }

    /// The keys this library's encrypted photos name (fetching only that field:
    /// the library can be large).
    static func keyIdsInUse(_ context: ModelContext) -> Set<String> {
        var descriptor = FetchDescriptor<ImageRecord>(predicate: #Predicate { $0.isEncrypted })
        descriptor.propertiesToFetch = [\.encryptionKeyId]
        return Set(((try? context.fetch(descriptor)) ?? []).compactMap(\.encryptionKeyId))
    }
}

// MARK: - Change Passphrase Sheet

private struct ChangePassphraseSheet: View {
    let encryptionService: EncryptionService
    @Environment(SyncCoordinator.self) private var syncCoordinator
    let onComplete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var currentPassphrase = ""
    @State private var newPassphrase = ""
    @State private var confirmPassphrase = ""
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 16) {
            Text("Change Passphrase")
                .font(Constants.Design.monoHeadline)

            Form {
                SecureField("Current Passphrase", text: $currentPassphrase)
                    .font(Constants.Design.monoBody)
                SecureField("New Passphrase", text: $newPassphrase)
                    .font(Constants.Design.monoBody)
                SecureField("Confirm New Passphrase", text: $confirmPassphrase)
                    .font(Constants.Design.monoBody)
            }
            .formStyle(.grouped)

            if let error = errorMessage {
                Text(error)
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.red)
            }

            Text("Changing the passphrase creates a new encryption key for new files. Files encrypted earlier keep the old key: unlocking with the old passphrase opens them, here and on your other Macs.")
                .font(Constants.Design.monoCaption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            HStack {
                Button("Cancel") { dismiss() }
                Button("Change") { changePassphrase() }
                    .disabled(currentPassphrase.isEmpty || newPassphrase.isEmpty || newPassphrase != confirmPassphrase)
            }
        }
        .padding()
        .frame(width: 400, height: 350)
    }

    private func changePassphrase() {
        errorMessage = nil

        let salt = EncryptionService.getOrCreateSalt()

        // Verify current passphrase
        let (currentKey, currentKeyId) = encryptionService.deriveKey(passphrase: currentPassphrase, salt: salt)
        guard currentKeyId == EncryptionService.storedKeyId() else {
            errorMessage = "Current passphrase is incorrect."
            return
        }

        // Derive new key
        let newSalt = EncryptionService.getOrCreateSalt()
        let (newKey, newKeyId) = encryptionService.deriveKey(passphrase: newPassphrase, salt: newSalt)

        Task {
            // The old key stays unlocked and known: photos encrypted with it still
            // name it, and with only the new key they could no longer be opened.
            await encryptionService.addKey(currentKey, keyId: currentKeyId)
            await encryptionService.setKey(newKey, keyId: newKeyId)
            EncryptionService.rememberIdentities([
                EncryptionIdentity(keyId: currentKeyId, salt: salt.base64EncodedString()),
                EncryptionIdentity(keyId: newKeyId, salt: newSalt.base64EncodedString()),
            ])
            EncryptionService.storeKeyId(newKeyId)
            onComplete()
            dismiss()
            await syncCoordinator.syncSettings()   // other Macs learn the new key
        }
    }
}

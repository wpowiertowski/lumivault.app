import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct ImportSheet: View {
    let album: AlbumRecord
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @Environment(\.modelContext) private var modelContext
    @Environment(SyncCoordinator.self) private var syncCoordinator
    @Environment(\.encryptionService) private var encryptionService
    @Query private var volumes: [VolumeRecord]
    @AppStorage("b2Enabled") private var b2Enabled = false
    @AppStorage("encryptionEnabled") private var encryptionEnabled = false
    /// Asking how to store files added to an encrypted album, with encryption off.
    @State private var askingEncryption = false
    /// Why the last import was refused before it started (key locked, or the album
    /// turned encrypted while it waited): shown with the chosen files.
    @State private var refusal: String?
    /// Read when the sheet opens and whenever its window comes back to the front
    /// (the key is unlocked in the Settings window); the import checks again.
    @State private var keyUnlocked: Bool?

    @State private var selectedURLs: [URL] = []
    @State private var isProcessing = false
    @State private var didComplete = false
    @State private var progress = PhotosImportProgress()
    @State private var isDragTargeted = false
    @State private var importTask: Task<Void, Never>?

    private let catalogService = CatalogService()

    /// Only while B2 uploads are turned on: turned off, saved credentials don't count.
    private var b2Credentials: B2Credentials? {
        b2Enabled ? B2Credentials.load() : nil
    }

    /// Encryption on by default: these files are encrypted, and wait for the key.
    /// (`encryptionEnabled` is read so the view updates when the setting changes.)
    private var encryptsByDefault: Bool {
        encryptionEnabled && ImportSettings.encryptsByDefault
    }

    /// The album's encryption (nil while it holds no photos, or once a sync has
    /// deleted it: reading a deleted model traps). Read when the sheet opens and
    /// after a refusal, not on every render or focus change: it reads all the
    /// album's photos.
    @State private var albumEncryption: Bool?

    private func refreshAlbumEncryption() {
        albumEncryption = album.isLive ? album.photosEncryption : nil
    }

    private func refreshAlbumAndKeyState() async {
        refreshAlbumEncryption()
        keyUnlocked = await encryptionService.isKeyAvailable
    }

    private var encryptionDecision: ImportSettings.EncryptionDecision {
        ImportSettings.encryptionDecision(importEncrypts: encryptsByDefault, albumEncrypted: albumEncryption)
    }

    @State private var storageWarningAcknowledged = false

    /// Whether B2 uploads or a connected volume can take the files (nil until read).
    /// Read when the sheet opens, when its window comes back to the front, and when
    /// the B2 switch or the volumes change, not on every render: it reads the
    /// Keychain and resolves every volume's bookmark.
    @State private var hasStorage: Bool?

    /// Only before an import: once one runs, the warning isn't shown again.
    private func refreshStorage() {
        guard !isProcessing && !didComplete else { return }
        hasStorage = StorageResolver.hasArchiveStorage(
            b2Enabled: b2Enabled, b2CredentialsSaved: B2Credentials.load() != nil, volumes: volumes)
    }

    /// Not while storage is still being read (nothing is shown then, so neither the
    /// drop zone nor the warning flashes).
    private var showingStorageWarning: Bool {
        hasStorage == false && !storageWarningAcknowledged
    }

    var body: some View {
        VStack(spacing: 20) {
            Text("Import Photos")
                .font(Constants.Design.monoTitle3)

            if hasStorage == nil {
                Spacer()
            } else if showingStorageWarning {
                ContentUnavailableView {
                    Label("No Archive Storage Configured", systemImage: "externaldrive.trianglebadge.exclamationmark")
                } description: {
                    Text("LumiVault archives photos to external volumes and Backblaze B2, but no volume is connected and B2 uploads aren't set up or turned on. Add them in Settings first — or continue without them, and your photos will be stored in the library at ~/Pictures/LumiVault until you add archive storage.")
                } actions: {
                    Button("Open Settings...") {
                        dismiss()
                        openSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Continue Without Archive Storage") {
                        storageWarningAcknowledged = true
                    }
                }
            } else if didComplete {
                completeView
            } else if isProcessing {
                progressView
            } else {
                dropZone
                if let refusal {
                    Text(refusal)
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.orange)
                }
                Group {
                    switch encryptionDecision {
                    case .encrypt where keyUnlocked == false:
                        Text("Encryption is on, but the key is locked: unlock it in Settings > Encryption to import.")
                    case .encrypt:
                        Text("These files are encrypted.")
                    case .ask:
                        Text("This album is encrypted: you'll be asked how to store these files.")
                    case .plaintext:
                        Text("Encryption is off, so these files are stored unencrypted.")
                    }
                }
                .font(Constants.Design.monoCaption)
                .foregroundStyle(.secondary)
            }

            HStack {
                Button(isProcessing ? "Cancel" : "Close") {
                    if isProcessing {
                        importTask?.cancel()
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("import.cancel")

                Spacer()

                if hasStorage != nil && !showingStorageWarning && !isProcessing && !didComplete {
                    Button("Choose Files...") { chooseFiles() }
                        .accessibilityIdentifier("import.chooseFiles")

                    Button("Import \(selectedURLs.count) Files") {
                        // Read now: the sheet's first read may not have run yet, and
                        // an encrypted album would then be added to without asking.
                        refreshAlbumEncryption()
                        switch encryptionDecision {
                        case .ask: askingEncryption = true
                        case .encrypt, .plaintext: startImport(answer: nil)
                        }
                    }
                        .keyboardShortcut(.defaultAction)
                        .disabled(selectedURLs.isEmpty || (encryptsByDefault && keyUnlocked == false))
                        .accessibilityIdentifier("import.importButton")
                }

                if didComplete {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 480, height: 360)
        .confirmationDialog("This album is encrypted", isPresented: $askingEncryption) {
            Button("Encrypt New Files") { startImport(answer: true) }
            Button("Add Unencrypted") { startImport(answer: false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Encryption is off by default, but this album's photos are encrypted. Encrypt the new files too "
                 + "(the key must be unlocked), or add them unencrypted?")
        }
        .task {
            refreshStorage()
            await refreshAlbumAndKeyState()
        }
        .onChange(of: b2Enabled) { refreshStorage() }
        // A drive connected or ejected while the sheet is open.
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            refreshStorage()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            refreshStorage()
        }
        .onChange(of: volumes.map(\.volumeID)) { refreshStorage() }
        // Any window coming to the front may be the user back from unlocking the key
        // or connecting a drive: re-read both. The album isn't re-read here.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshStorage()
            Task {
                keyUnlocked = await encryptionService.isKeyAvailable
                // Unlocked: a locked-key refusal no longer applies.
                if keyUnlocked == true,
                   refusal == PipelinedImportCoordinator.EncryptionKeyLockedError().localizedDescription {
                    refusal = nil
                }
            }
        }
    }

    private var dropZone: some View {
        RoundedRectangle(cornerRadius: 12)
            .strokeBorder(
                isDragTargeted ? Constants.Design.accentColor : Color.secondary.opacity(0.3),
                style: StrokeStyle(lineWidth: 2, dash: [8])
            )
            .background {
                RoundedRectangle(cornerRadius: 12)
                    .fill(isDragTargeted ? Constants.Design.accentColor.opacity(0.05) : .clear)
            }
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(selectedURLs.isEmpty ? "Drop photos or videos here" : "\(selectedURLs.count) files selected")
                        .font(Constants.Design.monoBody)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("import.dropZone")
            .dropDestination(for: URL.self) { urls, _ in
                selectedURLs = urls.filter { Self.isImportableFile($0) }
                return !selectedURLs.isEmpty
            } isTargeted: { targeted in
                isDragTargeted = targeted
            }
    }

    private var progressView: some View {
        VStack(spacing: 16) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(progress.displayLabel)
                    .font(Constants.Design.monoHeadline)
                    .accessibilityIdentifier("import.phaseLabel")
            }

            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    ProgressView(value: progress.fraction)
                    Text("\(Int(progress.fraction * 100))%")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.secondary)
                        .frame(width: 32, alignment: .trailing)
                }

                HStack {
                    if !progress.currentFilename.isEmpty {
                        Text(progress.currentFilename)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 4)
                    if progress.totalFiles > 0 {
                        Text("\(progress.filesCataloged)/\(progress.totalFiles)")
                            .foregroundStyle(.quaternary)
                    }
                }
                .font(Constants.Design.monoCaption2)
                .frame(height: 16)
            }

            HStack(spacing: 24) {
                ImportStat(label: "Hashed", value: progress.filesHashed)
                ImportStat(label: "Duplicates", value: progress.filesDeduplicated)
                if progress.filesProtected > 0 {
                    ImportStat(label: "PAR2", value: progress.filesProtected)
                }
                if progress.filesCopied > 0 {
                    ImportStat(label: "Copied", value: progress.filesCopied)
                }
                if progress.filesUploaded > 0 {
                    ImportStat(label: "Uploaded", value: progress.filesUploaded)
                }
            }
            .font(Constants.Design.monoCaption)
        }
    }

    private var completeView: some View {
        let hasErrors = !progress.errors.isEmpty
        return VStack(spacing: 12) {
            Image(systemName: hasErrors ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 36))
                .foregroundStyle(hasErrors ? .orange : .green)

            Text(hasErrors ? "Import Completed with Issues" : "Import Complete")
                .font(Constants.Design.monoHeadline)

            VStack(spacing: 2) {
                Text("\(progress.filesCataloged) items added")
                if progress.filesDeduplicated > 0 {
                    Text("\(progress.filesDeduplicated) duplicates skipped")
                }
            }
            .font(Constants.Design.monoCaption)
            .foregroundStyle(.secondary)

            if hasErrors {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(progress.errors.enumerated()), id: \.offset) { _, error in
                            Text(error)
                                .font(Constants.Design.monoCaption)
                                .foregroundStyle(.red)
                        }
                    }
                }
                .frame(maxHeight: 80)
            }
        }
    }

    /// Accepts the image extensions the pipeline has always handled, plus
    /// anything conforming to `UTType.movie` (mov, mp4, m4v, ...).
    static func isImportableFile(_ url: URL) -> Bool {
        let imageTypes: Set<String> = ["jpg", "jpeg", "heic", "png", "tiff", "raw", "cr2", "cr3", "nef", "arw", "dng"]
        let ext = url.pathExtension.lowercased()
        if imageTypes.contains(ext) { return true }
        return UTType(filenameExtension: ext)?.conforms(to: .movie) ?? false
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.image, .rawImage, .movie]

        if panel.runModal() == .OK {
            selectedURLs = panel.urls
        }
    }

    /// `answer`: whether to encrypt, when asked about an encrypted album (nil if not
    /// asked). Decided after the catalog wait (`ImportSettings.encryptsAdditions`):
    /// a sync may have changed the album or the default meanwhile. The pipeline
    /// refuses an import that is to encrypt while the key is locked.
    private func startImport(answer: Bool?) {
        refusal = nil
        isProcessing = true

        let creds = b2Credentials
        let volumeIDs = StorageResolver.connectedVolumeIDs(volumes)
        var importSettings = ImportSettings(
            albumName: album.name,
            year: album.year,
            month: album.month,
            day: album.day
        )
        importSettings.generatePAR2 = true
        importSettings.detectNearDuplicates = true
        importSettings.applyArchiveDefaults(b2Enabled: b2Enabled, b2Credentials: creds)
        importSettings.targetVolumeIDs = volumeIDs
        importSettings.imageFormat = .original
        importSettings.maxDimension = .original

        nonisolated(unsafe) let ctx = modelContext
        let urls = selectedURLs
        importTask = Task { @MainActor in
            // Saves, through the coordinator, to the catalog file it loads it from (and
            // never recreates one that went missing mid-import).
            let coordinator = PipelinedImportCoordinator(
                catalogService: catalogService,
                encryptionService: encryptionService,
                catalogURL: syncCoordinator.catalogURL,
                saveCatalog: { [syncCoordinator] in try await syncCoordinator.saveCatalog(from: $0) }
            )

            do {
                // One catalog session: waits for launch and for any sync, restore
                // or other import, loads catalog.json (refusing to start from an
                // empty catalog when one exists), and holds off the others until
                // this import has saved.
                try await syncCoordinator.performCatalogImport(into: catalogService, onWait: {
                    progress.waitingForCatalog = true
                }) {
                    progress.waitingForCatalog = false
                    let target = AlbumRecord.existing(name: importSettings.albumName, year: importSettings.year,
                                                      month: importSettings.month, day: importSettings.day, in: ctx)
                    guard let encrypt = ImportSettings.encryptsAdditions(
                        importEncrypts: ImportSettings.encryptsByDefault,
                        albumEncrypted: target?.photosEncryption, answer: answer
                    ) else { throw PipelinedImportCoordinator.AlbumNowEncryptedError() }
                    var settings = importSettings
                    settings.encryptFiles = encrypt
                    try await coordinator.importFiles(
                        urls: urls,
                        settings: settings,
                        modelContext: ctx,
                        progress: progress
                    )
                }
                // After the session: the push takes it itself. In its own task, so
                // a Cancel pressed while it waits does not drop the distribution of
                // what was already imported.
                await Task { await syncCoordinator.pushAfterLocalChange() }.value
            } catch is CancellationError {
                // Thrown only when nothing was archived (a cancel after some files
                // returns normally and pushes above), so there is nothing to push.
                progress.phase = .failed
                progress.errors.append("Import cancelled")
            } catch let error as PipelinedImportCoordinator.AlbumNowEncryptedError {
                refusal = error.localizedDescription
                progress = PhotosImportProgress()
                await refreshAlbumAndKeyState()
                isProcessing = false
                return
            } catch let error as PipelinedImportCoordinator.EncryptionKeyLockedError {
                // Refused before any work: back to the chosen files, saying why, so
                // the import can be retried once the key is unlocked.
                refusal = error.localizedDescription
                progress = PhotosImportProgress()
                // The album may have changed during the wait: read both again, so
                // the hint and the button say why.
                await refreshAlbumAndKeyState()
                isProcessing = false
                return
            } catch {
                progress.phase = .failed
                progress.errors.append("Import failed: \(error.localizedDescription)")
            }

            // Also when the wait ended without running the import (cancelled or
            // refused), so the label does not keep saying it is waiting.
            progress.waitingForCatalog = false
            isProcessing = false
            didComplete = true
        }
    }
}

private struct ImportStat: View {
    let label: String
    let value: Int

    var body: some View {
        VStack(spacing: 2) {
            Text("\(value)")
                .fontWeight(.medium)
            Text(label)
                .foregroundStyle(.secondary)
        }
    }
}

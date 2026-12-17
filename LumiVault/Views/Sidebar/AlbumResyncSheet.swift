import SwiftUI
import SwiftData
import Photos
import os

struct AlbumResyncSheet: View {
    let album: AlbumRecord
    let delta: AlbumDelta
    /// The detail-pane selection, so a removal can drop it before deleting the
    /// backing record (see `startResync`).
    @Binding var selectedImage: ImageRecord?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.encryptionService) private var encryptionService
    @Environment(\.thumbnailService) private var thumbnailService
    @Environment(PhotosLibraryMonitor.self) private var photosMonitor
    @Environment(SyncCoordinator.self) private var syncCoordinator
    @Query private var volumes: [VolumeRecord]
    @AppStorage("b2Enabled") private var b2Enabled = false
    @AppStorage("encryptionEnabled") private var encryptionEnabled = false

    @State private var includeAdditions = true
    @State private var includeRemovals = true
    @State private var isResyncing = false
    @State private var resyncTask: Task<Void, Never>?
    @State private var progress = PhotosImportProgress()
    @State private var didComplete = false

    private let catalogService = CatalogService()

    private var hasAdditions: Bool { !delta.added.isEmpty }

    /// Whether the album's photos are encrypted (without the ones this resync
    /// removes; nil until read, or when it holds none), and whether the key is
    /// unlocked: for the notice and the question about the additions.
    @State private var albumEncrypted: Bool?
    @State private var keyUnlocked: Bool?
    /// Asking how to store additions to an encrypted album, with encryption off.
    @State private var askingEncryption = false

    /// (`encryptionEnabled` is read so the view updates when the setting changes.)
    private var encryptsByDefault: Bool {
        encryptionEnabled && ImportSettings.encryptsByDefault
    }

    /// Without the photos this resync removes, when it removes them.
    private func refreshAlbumEncryption() {
        if album.isLive {
            albumEncrypted = album.photosEncryption(excluding: includeRemovals ? delta.removed : [])
        }
    }

    private var encryptionDecision: ImportSettings.EncryptionDecision {
        ImportSettings.encryptionDecision(importEncrypts: encryptsByDefault, albumEncrypted: albumEncrypted)
    }
    private var hasRemovals: Bool { !delta.removed.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: 560, height: 480)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Sync \"\(album.name)\"")
                .font(Constants.Design.monoTitle3)
            Text("Compared with the source album in Apple Photos")
                .font(Constants.Design.monoCaption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }

    @ViewBuilder
    private var content: some View {
        if isResyncing || didComplete {
            progressView
        } else if delta.albumMissing {
            missingAlbumView
        } else if !hasAdditions && !hasRemovals {
            ContentUnavailableView(
                "Already in sync",
                systemImage: "checkmark.circle",
                description: Text("No additions or removals detected.")
            )
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if hasAdditions {
                        additionsSection
                    }
                    if hasRemovals {
                        removalsSection
                    }
                    if !delta.untrackable.isEmpty {
                        untrackableNote
                    }
                }
                .padding()
            }
        }
    }

    private var additionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $includeAdditions) {
                Text("Add \(delta.added.count) new \(delta.added.count == 1 ? "item" : "items")")
                    .font(Constants.Design.monoHeadline)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(delta.added.prefix(40), id: \.localIdentifier) { asset in
                        PHAssetThumbnail(asset: asset)
                    }
                    if delta.added.count > 40 {
                        Text("+\(delta.added.count - 40) more")
                            .font(Constants.Design.monoCaption)
                            .foregroundStyle(.secondary)
                            .frame(width: 60)
                    }
                }
            }
            .frame(height: 64)
            Group {
                switch encryptionDecision {
                case .encrypt where keyUnlocked == false:
                    Text("Encryption is on, but the key is locked: unlock it in Settings > Encryption to add them.")
                case .encrypt:
                    Text("New items are encrypted.")
                case .ask:
                    Text("This album is encrypted: you'll be asked how to store new items.")
                case .plaintext:
                    Text("Encryption is off, so new items are stored unencrypted.")
                }
            }
            .font(Constants.Design.monoCaption2)
            .foregroundStyle(.secondary)
        }
        // Back from unlocking the key in Settings: re-read it.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            Task { keyUnlocked = await encryptionService.isKeyAvailable }
        }
        .task(id: includeRemovals) {
            refreshAlbumEncryption()
            keyUnlocked = await encryptionService.isKeyAvailable
        }
    }

    private var removalsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $includeRemovals) {
                Text("Remove \(delta.removed.count) \(delta.removed.count == 1 ? "item" : "items") no longer in Photos")
                    .font(Constants.Design.monoHeadline)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(delta.removed.prefix(40), id: \.persistentModelID) { image in
                        ImageRecordThumbnail(sha256: image.sha256)
                    }
                    if delta.removed.count > 40 {
                        Text("+\(delta.removed.count - 40) more")
                            .font(Constants.Design.monoCaption)
                            .foregroundStyle(.secondary)
                            .frame(width: 60)
                    }
                }
            }
            .frame(height: 64)
            Text("Removed items will be deleted from all configured external volumes and Backblaze B2.")
                .font(Constants.Design.monoCaption2)
                .foregroundStyle(.tertiary)
        }
    }

    private var untrackableNote: some View {
        HStack(spacing: 8) {
            Image(systemName: "questionmark.circle")
                .foregroundStyle(.secondary)
            Text("\(delta.untrackable.count) item\(delta.untrackable.count == 1 ? "" : "s") imported before sync was available — can't detect deletions for those.")
                .font(Constants.Design.monoCaption2)
                .foregroundStyle(.secondary)
        }
    }

    private var missingAlbumView: some View {
        ContentUnavailableView {
            Label("Album not found in Photos", systemImage: "exclamationmark.triangle")
        } description: {
            Text("The source album has been deleted or renamed. Sync cannot proceed without it.")
        }
    }

    @ViewBuilder
    private var progressView: some View {
        VStack(spacing: 16) {
            if didComplete {
                Image(systemName: progress.errors.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(progress.errors.isEmpty ? .green : .orange)
                Text(progress.errors.isEmpty ? "Sync Complete" : "Sync Completed with Issues")
                    .font(Constants.Design.monoHeadline)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(progress.displayLabel)
                        .font(Constants.Design.monoHeadline)
                }
                ProgressView(value: progress.fraction)
                    .padding(.horizontal, 40)
            }

            if !progress.errors.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(progress.errors.enumerated()), id: \.offset) { _, err in
                            Text(err)
                                .font(Constants.Design.monoCaption)
                                .foregroundStyle(.red)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                }
                .frame(maxHeight: 140)
            }
        }
        .padding()
    }

    private var footer: some View {
        HStack {
            Button("Cancel") {
                resyncTask?.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            Spacer()
            if didComplete {
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            } else if !isResyncing && !delta.albumMissing && (hasAdditions || hasRemovals) {
                Button("Apply") {
                    // Read now: the first read may not have run yet, and an encrypted
                    // album would then be refused after the wait, with nobody asked.
                    refreshAlbumEncryption()
                    if includeAdditions && hasAdditions && encryptionDecision == .ask {
                        askingEncryption = true
                    } else {
                        startResync(answer: nil)
                    }
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!includeAdditions && !includeRemovals
                              || (includeAdditions && hasAdditions && encryptsByDefault && keyUnlocked == false))
                    .confirmationDialog("This album is encrypted", isPresented: $askingEncryption) {
                        Button("Encrypt New Items") { startResync(answer: true) }
                        Button("Add Unencrypted") { startResync(answer: false) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Encryption is off by default, but this album's photos are encrypted. Encrypt the new "
                             + "items too (the key must be unlocked), or add them unencrypted?")
                    }
            }
        }
        .padding()
    }

    /// `answer`: whether to encrypt the additions, when asked about an encrypted
    /// album (nil if not asked). Decided after the catalog wait
    /// (`ImportSettings.encryptsAdditions`), and refused before any removal while
    /// the key is locked.
    private func startResync(answer: Bool?) {
        isResyncing = true
        // Defer full library rechecks while the resync pipeline runs; the
        // targeted recheck below refreshes this album once it finishes.
        photosMonitor.pause()

        // If the detail pane is showing a photo we're about to remove, drop the
        // selection now — synchronously, before the async delete+save below.
        // Deleting a SwiftData @Model that a live view still references is a hard
        // crash ("this model instance was invalidated because its backing data
        // could no longer be found"). Clearing here lets SwiftUI tear down
        // PhotoDetailView ahead of the deletion, mirroring the per-image and
        // per-album delete flows, which clear their selection the same way.
        if includeRemovals, let selected = selectedImage,
           delta.removed.contains(where: { $0.persistentModelID == selected.persistentModelID }) {
            selectedImage = nil
        }

        nonisolated(unsafe) let ctx = modelContext
        let appliedDelta = AlbumDelta(
            added: includeAdditions ? delta.added : [],
            removed: includeRemovals ? delta.removed : [],
            untrackable: delta.untrackable,
            albumMissing: delta.albumMissing
        )
        nonisolated(unsafe) let resolvedAlbum = album

        // Resolve currently-connected volumes. Needed for BOTH additions — the
        // import pipeline mirrors new files to these via settings.targetVolumeIDs
        // — and removals, which delete the dropped files from them. Resolving only
        // when there were removals left an additions-only resync with an empty
        // targetVolumeIDs, so added/duplicate photos reached B2 but never the
        // external drives.
        var mountedVolumes: [(volumeID: String, mountURL: URL)] = []
        for vol in volumes {
            if let url = try? BookmarkResolver.resolveAndAccess(vol.bookmarkData) {
                mountedVolumes.append((vol.volumeID, url))
            }
        }
        let b2Credentials = B2Credentials.load()

        // Build settings — destinations match what's in the AlbumRecord today.
        var settings = ImportSettings(
            albumName: resolvedAlbum.name,
            year: resolvedAlbum.year,
            month: resolvedAlbum.month,
            day: resolvedAlbum.day
        )
        settings.targetVolumeIDs = mountedVolumes.map(\.volumeID)
        // Additions upload only while B2 uploads are on. Removals still delete from
        // B2 with the saved credentials (`capturedCreds`), B2 uploads on or off: left
        // there, the files would be orphaned in the bucket. Encryption is decided
        // below, after the catalog wait.
        settings.applyArchiveDefaults(b2Enabled: b2Enabled, b2Credentials: b2Credentials)
        // Format, size, PAR2 and near-duplicates as a Photos import of the album would.
        settings.applyImportDefaults()

        // The library is always a removal target (so deleted files don't linger), but it is NOT
        // added to settings.targetVolumeIDs above — runImportPipeline puts additions there itself
        // when they have no other destination.
        let capturedMounted = [StorageResolver.libraryMounted()] + mountedVolumes
        let capturedCreds = b2Credentials

        resyncTask = Task { @MainActor in
            // Saves, through the coordinator, to the catalog file it loads it from (and
            // never recreates one that went missing mid-import).
            let coordinator = PipelinedImportCoordinator(
                catalogService: catalogService,
                encryptionService: encryptionService,
                catalogURL: syncCoordinator.catalogURL,
                saveCatalog: { [syncCoordinator] in try await syncCoordinator.saveCatalog(from: $0) }
            )

            // Set once the resync itself starts; refused or cancelled before
            // then, it changed nothing and there is nothing to push.
            var resyncStarted = false
            do {
                // One catalog session: waits for launch and for any sync, restore
                // or import, loads catalog.json (refusing to start from an empty
                // catalog when one exists), and holds off the others until this
                // resync has saved.
                try await syncCoordinator.performCatalogImport(into: catalogService, onWait: {
                    progress.waitingForCatalog = true
                }) {
                    progress.waitingForCatalog = false
                    // Re-check what was captured before the wait: a sync that ran
                    // ahead of this resync may have removed the album (a peer's
                    // deletion) or some of the photos it would remove, and reading
                    // a deleted model traps.
                    guard resolvedAlbum.isLive else { throw AlbumRemovedError() }
                    // Decided now (a sync may have changed the album or the default while
                    // this waited), and refused here, before `resyncStarted`: it changed
                    // nothing and there is nothing to push.
                    let keyUnlocked = await encryptionService.isKeyAvailable
                    var resyncSettings = settings
                    if !appliedDelta.added.isEmpty {
                        guard let encrypt = ImportSettings.encryptsAdditions(
                            importEncrypts: ImportSettings.encryptsByDefault,
                            albumEncrypted: resolvedAlbum.photosEncryption(excluding: appliedDelta.removed.filter(\.isLive)),
                            answer: answer
                        ) else { throw PipelinedImportCoordinator.AlbumNowEncryptedError() }
                        resyncSettings.encryptFiles = encrypt
                    }
                    if resyncSettings.encryptFiles, !keyUnlocked, !appliedDelta.added.isEmpty {
                        throw PipelinedImportCoordinator.EncryptionKeyLockedError()
                    }
                    let liveDelta = AlbumDelta(
                        added: appliedDelta.added,
                        removed: appliedDelta.removed.filter(\.isLive),
                        untrackable: appliedDelta.untrackable.filter(\.isLive),
                        albumMissing: appliedDelta.albumMissing
                    )
                    resyncStarted = true
                    try await coordinator.resyncAlbum(
                        albumRecord: resolvedAlbum,
                        delta: liveDelta,
                        settings: resyncSettings,
                        modelContext: ctx,
                        progress: progress,
                        mountedVolumes: capturedMounted,
                        b2Credentials: capturedCreds
                    )
                }
            } catch is CancellationError {
                progress.errors.append("Sync cancelled")
                progress.phase = .failed
            } catch {
                progress.errors.append("Sync failed: \(error.localizedDescription)")
                progress.phase = .failed
            }

            progress.waitingForCatalog = false

            for (_, url) in capturedMounted {
                url.stopAccessingSecurityScopedResource()
            }

            // Reload before distributing: the resync mutated its own CatalogService
            // instance and wrote the updated catalog to disk. syncCoordinator's
            // in-memory catalog is a *separate* instance and is now stale (still
            // holds the removed images), so pushing without reloading would
            // re-upload them to iCloud/volumes/B2 and resurrect the deletions.
            //
            // In its own task: a cancelled resync's task is cancelled too, and the
            // push would give up waiting for the session — leaving iCloud, volumes
            // and B2 listing files the resync already removed.
            if resyncStarted {
                await Task { await syncCoordinator.pushAfterLocalChange(reloadFromDisk: true) }.value
            }
            photosMonitor.resume()
            // The album may be gone (a peer's deletion applied while this waited —
            // AlbumRemovedError); its delta and recheck then read a deleted model.
            if resolvedAlbum.isLive {
                photosMonitor.clearDelta(for: resolvedAlbum)
                await photosMonitor.recheck(album: resolvedAlbum)
            }

            isResyncing = false
            didComplete = true
        }
    }
}

// MARK: - Thumbnails

private struct PHAssetThumbnail: View {
    let asset: PHAsset
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .task {
            image = await loadThumbnail()
        }
    }

    private func loadThumbnail() async -> NSImage? {
        // PHImageManager.requestImage may invoke its handler multiple times
        // (degraded preview, iCloud progress, then final). The continuation
        // must resume exactly once — pick the first non-degraded delivery.
        await withCheckedContinuation { (continuation: CheckedContinuation<NSImage?, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let opts = PHImageRequestOptions()
            opts.deliveryMode = .highQualityFormat
            opts.isNetworkAccessAllowed = true
            opts.isSynchronous = false
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 112, height: 112),
                contentMode: .aspectFill,
                options: opts
            ) { img, info in
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if isDegraded { return }
                let shouldResume = resumed.withLock { state -> Bool in
                    guard !state else { return false }
                    state = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: img)
                }
            }
        }
    }
}

private struct ImageRecordThumbnail: View {
    let sha256: String
    @Environment(\.thumbnailService) private var thumbnailService
    @State private var thumbnail: NSImage?

    var body: some View {
        Group {
            if let thumbnail {
                Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .task {
            thumbnail = await thumbnailService.thumbnail(for: sha256, size: .list)
        }
    }
}

/// The album went away (another Mac deleted it, and a sync applied that) while
/// its resync waited for the catalog. Nothing was changed.
private struct AlbumRemovedError: LocalizedError {
    var errorDescription: String? {
        "The album was removed while this sync waited for other catalog work, so nothing was changed."
    }
}

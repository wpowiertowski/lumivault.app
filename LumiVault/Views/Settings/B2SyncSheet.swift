import SwiftUI
import SwiftData

struct B2SyncSheet: View {
    let credentials: B2Credentials
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(SyncCoordinator.self) private var syncCoordinator
    @Query private var images: [ImageRecord]
    @Query private var volumes: [VolumeRecord]

    @State private var phase: SyncPhase = .ready
    @State private var totalImages = 0
    @State private var processedImages = 0
    @State private var uploadedCount = 0
    @State private var skippedCount = 0
    @State private var alreadyInB2Count = 0
    @State private var errors: [String] = []
    /// Why the uploaded files' IDs were not recorded in catalog.json, if they were not.
    @State private var catalogError: String?
    /// Waiting for an import, sync or restore to finish before recording the IDs.
    @State private var waitingForCatalog = false
    /// The running sync. Cancel stops it, cutting off the upload in flight (B2
    /// keeps nothing partial, and a later run finds whatever did finish); what was
    /// already uploaded is still recorded. The sheet closes on Cancel, so a failure
    /// to record those IDs is not shown — the next run records them.
    @State private var syncTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Image(systemName: "cloud.fill")
                    .foregroundStyle(Constants.Design.accentColor)
                Text("Sync Volumes to B2")
                    .font(Constants.Design.monoHeadline)
            }
            .padding(.top)

            Divider()

            switch phase {
            case .ready:
                readyView
            case .syncing:
                syncingView
            case .complete:
                completeView
            }

            Divider()

            HStack {
                if phase == .complete {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") {
                        syncTask?.cancel()
                        dismiss()
                    }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Start Sync") { startSync() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(phase == .syncing || pendingImages.isEmpty || syncCoordinator.isCatalogPaused)
                }
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
        .frame(width: 400, height: catalogError == nil ? 320 : 420)
    }

    private var pendingImages: [ImageRecord] {
        images.filter { image in
            image.b2FileId == nil
                && !image.albums.isEmpty
                && !image.storageLocations.isEmpty
        }
    }

    private var readyView: some View {
        VStack(spacing: 12) {
            Spacer()
            if pendingImages.isEmpty {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 32))
                    .foregroundStyle(.green)
                Text("All images are already in B2")
                    .font(Constants.Design.monoBody)
                    .foregroundStyle(.secondary)
            } else if syncCoordinator.isCatalogPaused {
                // Uploads would work, but their B2 IDs could not be recorded.
                Text(SyncCoordinator.catalogUnavailableMessage)
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            } else {
                Text("\(pendingImages.count) images not yet in B2")
                    .font(Constants.Design.monoBody)
                    .foregroundStyle(.secondary)
                Text("Files will be read from external volumes\nand uploaded to your B2 bucket.")
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            Spacer()
        }
    }

    private var syncingView: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView(value: fraction)
                .padding(.horizontal, 32)
            Text(waitingForCatalog
                 ? "Waiting for other catalog work to finish..."
                 : "Uploading \(processedImages)/\(totalImages)")
                .font(Constants.Design.monoBody)
                .foregroundStyle(.secondary)
            HStack(spacing: 20) {
                B2SyncStat(label: "Uploaded", value: uploadedCount)
                B2SyncStat(label: "In B2", value: alreadyInB2Count)
                B2SyncStat(label: "Skipped", value: skippedCount)
            }
            Spacer()
        }
    }

    private var completeView: some View {
        VStack(spacing: 12) {
            Spacer()
            // Not a success when the uploads could not be recorded in catalog.json.
            Image(systemName: catalogError == nil ? "checkmark.circle" : "exclamationmark.triangle")
                .font(.system(size: 32))
                .foregroundStyle(catalogError == nil ? .green : .orange)
            Text(catalogError == nil ? "Sync Complete" : "Uploaded, Not Recorded")
                .font(Constants.Design.monoHeadline)
            HStack(spacing: 20) {
                B2SyncStat(label: "Uploaded", value: uploadedCount)
                B2SyncStat(label: "In B2", value: alreadyInB2Count)
                B2SyncStat(label: "Skipped", value: skippedCount)
            }
            if !errors.isEmpty {
                Text("\(errors.count) errors")
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.red)
            }
            if let catalogError {
                Text(catalogError)
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal)
            }
            Spacer()
        }
    }

    private var fraction: Double {
        guard totalImages > 0 else { return 0 }
        return Double(processedImages) / Double(totalImages)
    }

    private func startSync() {
        let pending = pendingImages
        phase = .syncing
        totalImages = pending.count
        processedImages = 0
        uploadedCount = 0
        skippedCount = 0
        alreadyInB2Count = 0
        errors = []
        catalogError = nil

        // Resolve volume bookmarks, plus the local library as a source for files that live
        // only in ~/Pictures/LumiVault (the primary copy).
        var resolvedVolumes: [String: URL] = [:]
        for volume in volumes {
            if let url = try? BookmarkResolver.resolveAndAccess(volume.bookmarkData) {
                resolvedVolumes[volume.volumeID] = url
            }
        }
        resolvedVolumes[Constants.Storage.libraryVolumeID] = Constants.Paths.libraryURL

        let b2Service = B2Service()

        syncTask = Task { @MainActor in
            defer {
                for (volumeID, url) in resolvedVolumes where volumeID != Constants.Storage.libraryVolumeID {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            // Recorded together at the end, in SwiftData and catalog.json at once:
            // set on the records alone, as before, the IDs never reached the
            // catalog, and the next hydration from it erased them again.
            var fileIds: [UploadedId] = []

            for image in pending {
                // Cancelled: stop before the next upload. Cancel used to only close
                // the sheet, and the uploads (and now the catalog edit) ran on.
                if Task.isCancelled { break }
                // Captured before the uploads began: a sync may have deleted the
                // record since (a peer's deletion), and reading a deleted model traps.
                guard image.isLive, let album = image.primaryAlbum else {
                    skippedCount += 1
                    processedImages += 1
                    continue
                }
                // Read before the network calls below: a sync can delete the
                // record while they run, and reading it then traps.
                let sha256 = image.sha256
                let isEncrypted = image.isEncrypted
                let nonce = image.encryptionNonce
                let size = image.sizeBytes
                let albumPath = "\(album.year)/\(album.month)/\(album.day)/\(album.name)"
                let recordedId = image.b2FileId

                let remotePath = "\(album.year)/\(album.month)/\(album.day)/\(album.name)/\(image.filename)"

                // Find the file on a volume
                var sourceURL: URL?
                for loc in image.storageLocations {
                    if let volURL = resolvedVolumes[loc.volumeID] {
                        let candidate = volURL.appendingPathComponent(loc.relativePath)
                        if FileManager.default.fileExists(atPath: candidate.path) {
                            sourceURL = candidate
                            break
                        }
                    }
                }

                guard let source = sourceURL else {
                    skippedCount += 1
                    processedImages += 1
                    continue
                }

                do {
                    let atPath = try await b2Service.fileAtPath(
                        fileName: remotePath,
                        bucketId: credentials.bucketId,
                        credentials: credentials
                    )

                    // Adopt what is already at the path only when it is plainly this
                    // photo: unencrypted, and the same size. An encrypted one there
                    // may be another import's bytes under another nonce than this
                    // record's, and an unencrypted photo must not take another Mac's
                    // ciphertext (16 bytes longer) as its own. Otherwise upload,
                    // replacing it with this record's bytes.
                    if let listing = atPath, !isEncrypted, listing.contentLength == size {
                        fileIds.append(UploadedId(image: image, sha256: sha256, albumPath: albumPath, fileId: listing.fileId,
                                                  replacing: recordedId, isEncrypted: isEncrypted, nonce: nonce))
                        alreadyInB2Count += 1
                    } else {
                        let fileId = try await b2Service.uploadImage(
                            fileURL: source,
                            remotePath: remotePath,
                            sha256: sha256,
                            credentials: credentials
                        )
                        fileIds.append(UploadedId(image: image, sha256: sha256, albumPath: albumPath, fileId: fileId,
                                                  replacing: recordedId, isEncrypted: isEncrypted, nonce: nonce))
                        uploadedCount += 1
                    }
                } catch {
                    errors.append(error.localizedDescription)
                    skippedCount += 1
                }

                processedImages += 1
            }

            // In its own task: a cancelled sync still records what it uploaded.
            await Task { await recordFileIds(fileIds) }.value
            phase = .complete
        }
    }

    /// A B2 file this sync uploaded or adopted, with the encryption its record had
    /// then — the bytes in B2 are what that encryption describes.
    private struct UploadedId {
        let image: ImageRecord
        let sha256: String
        /// The album whose path the file is at (the photo's primary album).
        let albumPath: String
        let fileId: String
        /// The id the record had, if any — dead or not, it's not this file.
        let replacing: String?
        let isEncrypted: Bool
        let nonce: Data?
    }

    /// Record B2 fileIds in SwiftData and catalog.json in one catalog session, then
    /// distribute the catalog. A record deleted while the uploads ran is skipped, and
    /// so is one whose encryption changed (a sync merged another Mac's re-import):
    /// its id, stamped, would pair that Mac's encryption with these bytes everywhere.
    private func recordFileIds(_ fileIds: [UploadedId]) async {
        guard !fileIds.isEmpty else { return }
        do {
            catalogError = try await syncCoordinator.performCatalogEdit(onWait: {
                waitingForCatalog = true
            }) { editor in
                waitingForCatalog = false
                let live = fileIds.filter {
                    $0.image.isLive && $0.image.isEncrypted == $0.isEncrypted && $0.image.encryptionNonce == $0.nonce
                }
                let updates = live.map {
                    B2FileIdUpdate(sha256: $0.sha256, albumPath: $0.albumPath, fileId: $0.fileId, replacing: $0.replacing)
                }
                let error = await SyncCoordinator.catalogNotUpdated(after: "The files are in B2") {
                    try await editor.recordB2FileIds(updates)
                }
                // The records only once catalog.json has the IDs: ahead of it, they
                // disagreed with the catalog, and the sheet called those photos
                // uploaded until the next hydration erased the IDs again.
                if error == nil {
                    for uploaded in live { uploaded.image.b2FileId = uploaded.fileId }
                    try? modelContext.save()
                }
                return error
            }
        } catch {
            // Paused while the uploads ran: the files are in B2, unrecorded.
            catalogError = "The files are in B2, but catalog.json was not updated. \(error.localizedDescription)"
        }
        waitingForCatalog = false
        // Not distributed when the save failed: it would disagree with the catalog on disk.
        if catalogError == nil {
            await syncCoordinator.pushAfterLocalChange(reloadFromDisk: false)
        }
    }

    private enum SyncPhase {
        case ready, syncing, complete
    }
}

private struct B2SyncStat: View {
    let label: String
    let value: Int

    var body: some View {
        VStack(spacing: 2) {
            Text("\(value)")
                .font(Constants.Design.monoTitle3)
            Text(label)
                .font(Constants.Design.monoCaption)
                .foregroundStyle(.secondary)
        }
    }
}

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
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Start Sync") { startSync() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(phase == .syncing || pendingImages.isEmpty)
                }
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
        .frame(width: 400, height: 320)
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
            Text("Uploading \(processedImages)/\(totalImages)")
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
            Image(systemName: "checkmark.circle")
                .font(.system(size: 32))
                .foregroundStyle(.green)
            Text("Sync Complete")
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

        Task { @MainActor in
            defer {
                for (volumeID, url) in resolvedVolumes where volumeID != Constants.Storage.libraryVolumeID {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            // Per album (its path → sha256 → fileId): the upload went to the primary
            // album's path, and only that album's entry gets the id.
            var recordedIds: [String: [String: String]] = [:]
            for image in pending {
                guard let album = image.primaryAlbum else {
                    skippedCount += 1
                    processedImages += 1
                    continue
                }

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
                    let alreadyExists = try await b2Service.fileExists(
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
                    var adoptable: B2FileListing?
                    if alreadyExists && !image.isEncrypted {
                        let size = image.sizeBytes
                        adoptable = try await b2Service.listAllFiles(
                            bucketId: credentials.bucketId,
                            credentials: credentials,
                            prefix: remotePath
                        ).first { $0.fileName == remotePath && $0.contentLength == size }
                    }
                    if let listing = adoptable {
                        image.b2FileId = listing.fileId
                        recordedIds["\(album.year)/\(album.month)/\(album.day)/\(album.name)", default: [:]][image.sha256] = listing.fileId
                        alreadyInB2Count += 1
                    } else {
                        let fileId = try await b2Service.uploadImage(
                            fileURL: source,
                            remotePath: remotePath,
                            sha256: image.sha256,
                            credentials: credentials
                        )
                        image.b2FileId = fileId
                        recordedIds["\(album.year)/\(album.month)/\(album.day)/\(album.name)", default: [:]][image.sha256] = fileId
                        uploadedCount += 1
                    }
                } catch {
                    errors.append(error.localizedDescription)
                    skippedCount += 1
                }

                processedImages += 1
            }

            try? modelContext.save()
            // In catalog.json too (stamped), with one save: set on the records
            // alone, the next hydration from the catalog erased them, and every
            // B2 Sync uploaded those photos again.
            do {
                try await syncCoordinator.updateImageB2FileIds(recordedIds)
            } catch {
                errors.append("The files are in B2, but their ids were not saved to catalog.json: \(error.localizedDescription)")
            }
            await syncCoordinator.pushAfterLocalChange()
            phase = .complete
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

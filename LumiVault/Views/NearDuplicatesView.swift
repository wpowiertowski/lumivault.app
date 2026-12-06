import SwiftUI
import SwiftData

struct NearDuplicatesView: View {
    @Query private var allImages: [ImageRecord]
    @Query private var volumes: [VolumeRecord]
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(SyncCoordinator.self) private var syncCoordinator
    @Environment(\.thumbnailService) private var thumbnailService
    @AppStorage("importNearDuplicateThreshold") private var nearDuplicateThreshold = Constants.Dedup.nearDuplicateThreshold

    @State private var groups: [NearDuplicateGroup] = []
    @State private var isScanning = false
    @State private var scanComplete = false
    /// The running scan. Cancelled when the sheet closes or a new scan starts, so
    /// closing mid-scan and scanning again never runs two O(n²) passes at once.
    @State private var scanTask: Task<Void, Never>?
    /// The threshold the current (or running) scan uses. The header shows it
    /// rather than the live setting, which can change after the scan started.
    @State private var scannedThreshold: Int?

    @State private var pendingDelete: PendingDelete?
    @State private var showingDeleteConfirmation = false
    @State private var showingDeletionProgress = false
    @State private var deletionProgress = DeletionProgress()

    private struct PendingDelete: Equatable {
        let groupID: NearDuplicateGroup.ID
        let sha256: String
        let filename: String
        /// The album the scan showed this photo in — the copy the user chose to delete.
        let albumID: PersistentIdentifier?
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDisappear { scanTask?.cancel() }
        .alert("Delete Photo", isPresented: $showingDeleteConfirmation) {
            Button("Delete", role: .destructive) { deleteImage() }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            if let pending = pendingDelete {
                Text("Delete \"\(pending.filename)\"? The file will be removed from all external volumes and B2.")
            }
        }
        .sheet(isPresented: $showingDeletionProgress) {
            AlbumDeletionSheet(progress: deletionProgress)
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Near-Duplicate Detection")
                    .font(Constants.Design.monoHeadline)
                Text("Images with perceptual hash distance < \(scannedThreshold ?? nearDuplicateThreshold)")
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if isScanning {
                ProgressView()
                    .controlSize(.small)
            }

            Button("Scan Library") { scan() }
                .disabled(isScanning)

            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding()
    }

    @ViewBuilder
    private var content: some View {
        if !scanComplete {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "eye.trianglebadge.exclamationmark")
                    .font(.system(size: 36))
                    .foregroundStyle(.tertiary)
                Text("Click Scan Library to find visually similar images")
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        } else if groups.isEmpty {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 36))
                    .foregroundStyle(.green)
                Text("No near-duplicates found")
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(groups) { group in
                        NearDuplicateGroupRow(
                            group: group,
                            onDelete: { member in
                                pendingDelete = PendingDelete(
                                    groupID: group.id,
                                    sha256: member.sha256,
                                    filename: member.filename,
                                    albumID: member.albumID
                                )
                                showingDeleteConfirmation = true
                            },
                            onDismiss: {
                                groups.removeAll { $0.id == group.id }
                            }
                        )
                    }
                }
                .padding()
            }
        }
    }

    private func scan() {
        isScanning = true
        groups = []
        scanComplete = false

        // Snapshot on the main actor (SwiftData records are main-bound), cluster
        // off it. Clustering is O(n²) over the library; run inline it froze the UI
        // for the whole scan — `Task {}` here inherits the main actor.
        let items = clusteringItems(allImages)
        let threshold = nearDuplicateThreshold
        scannedThreshold = threshold
        scanTask?.cancel()
        scanTask = Task {
            // A detached task does not inherit cancellation, so forward it.
            let clustering = Task.detached(priority: .userInitiated) {
                NearDuplicateClustering.groups(from: items, threshold: threshold)
            }
            let result = await withTaskCancellationHandler {
                await clustering.value
            } onCancel: {
                clustering.cancel()
            }
            guard !Task.isCancelled else { return }
            groups = result
            scanComplete = true
            isScanning = false
        }
    }

    private func deleteImage() {
        guard let pending = pendingDelete,
              let image = allImages.first(where: { $0.sha256 == pending.sha256 }) else {
            pendingDelete = nil
            return
        }

        let progress = DeletionProgress()
        self.deletionProgress = progress
        showingDeletionProgress = true
        let groupID = pending.groupID
        let albumID = pending.albumID
        // No album copy to delete: say so now, not after waiting for other
        // catalog work to finish.
        guard albumID != nil else {
            progress.errors = ["The photo is not filed in any album, so there is no album copy to delete."]
            progress.phase = .refused
            pendingDelete = nil
            return
        }

        let deletion = Task {
            // One catalog session from the first file deleted to the records removed;
            // waits (the sheet says so) and refuses, before anything is deleted, while
            // catalog changes are paused. The album and inputs are read inside it:
            // while it waited the photo may have been removed or refiled.
            let outcome: (result: DeletionService.DeletionResult, sha256: String, recordDeleted: Bool, catalogError: String?)?
            do {
                outcome = try await syncCoordinator.performCatalogEdit(onWait: {
                    progress.phase = .waitingForCatalog
                }) { editor in
                    // Cancelled while waiting (the sheet's Cancel): nothing touched yet.
                    try Task.checkCancellation()
                    // Started: no more Cancel — from here the delete runs to the end.
                    progress.cancelWaiting = nil
                    progress.phase = .removingFromVolumes
                    // The album the scan showed, not whatever is primary now: while
                    // this waited the photo may have been refiled, and deleting the
                    // other album's copy is not what the user asked for.
                    guard image.isLive,
                          let album = image.albums.first(where: { $0.persistentModelID == albumID }) else {
                        return nil
                    }
                    let sha256 = image.sha256
                    let input = DeletionService.ImageDeletionInput(
                        sha256: sha256,
                        filename: image.filename,
                        par2Filename: image.par2Filename,
                        b2FileId: image.b2FileId,
                        storageLocations: image.storageLocations,
                        albumPath: "\(album.year)/\(album.month)/\(album.day)/\(album.name)"
                    )
                    let mountedVolumes = PhotoGridView.accessMountedVolumes(volumes)
                    // Its file at this album's path is another photo's when that one has its
                    // name here (it was added without one, see `holdsAnotherPhoto`): kept.
                    let result: DeletionService.DeletionResult
                    if album.holdsAnotherPhoto(named: input.filename, besides: image) {
                        result = DeletionService.DeletionResult()
                    } else {
                        result = await Task { await DeletionService().deleteImageFiles(
                            images: [input],
                            mountedVolumes: [StorageResolver.libraryMounted()] + mountedVolumes,
                            b2Credentials: B2Credentials.load(),
                            progress: progress,
                            entireAlbum: false
                        ) }.value  // runs to completion once started
                    }
                    for (_, url) in mountedVolumes {
                        url.stopAccessingSecurityScopedResource()
                    }

                    progress.phase = .updatingCatalog
                    // The files are gone whatever happens here, so a failed catalog
                    // save is reported, not thrown. The record stays, matching
                    // catalog.json (which still lists the photo), so the delete can
                    // be repeated: dropped, the next reload brought the entry back.
                    // Also in other albums: an entry of theirs may have recorded the file
                    // just deleted (one id per photo, before), relinked first.
                    if image.isLive, image.albums.count > 1 {
                        await editor.stageRelinks(of: [image], deletedB2FileIds: result.deletedB2FileIds,
                                                  excludingAlbum: input.albumPath)
                    }
                    let catalogError = await SyncCoordinator.catalogNotUpdated(then: SyncCoordinator.deleteCanBeRepeated) {
                        try await editor.removeImage(sha256: sha256, albumName: album.name,
                                                     year: album.year, month: album.month, day: album.day)
                    }
                    if catalogError != nil { return (result, sha256, false, catalogError) }

                    // Only the scanned album's copy was deleted — catalog entry and files — so
                    // an image filed under other albums has to survive here, along with the
                    // sha-keyed thumbnail those albums render from. Deleting the record
                    // outright meant the next hydration re-created it from the catalog
                    // entries that are still there, thumbnail-less and with no storage
                    // locations: the "deleted" near-duplicate came back looking broken.
                    let recordDeleted = image.removeFromAlbum(album, context: modelContext)
                    // Still in other albums, it may have kept this album's B2 file id,
                    // deleted just now: it takes its next album's.
                    if !recordDeleted { await editor.refreshLibraryB2FileIds(of: [image]) }
                    try? modelContext.save()
                    return (result, sha256, recordDeleted, catalogError)
                }
            } catch {
                progress.errors = [error is CancellationError
                    ? "Cancelled while waiting for other catalog work — nothing was deleted."
                    : error.localizedDescription]
                progress.phase = .refused
                pendingDelete = nil
                return
            }
            guard let outcome else {
                progress.errors = ["The photo is no longer in the album the scan showed, so nothing was deleted. Scan again to see where it is now."]
                progress.phase = .refused
                pendingDelete = nil
                return
            }

            if outcome.recordDeleted {
                await thumbnailService.removeThumbnails(for: outcome.sha256)
            }

            // Still listed when the catalog was not updated (see above).
            if outcome.catalogError == nil, let idx = groups.firstIndex(where: { $0.id == groupID }) {
                groups[idx].members.removeAll { $0.sha256 == outcome.sha256 }
                if groups[idx].members.count < 2 {
                    groups.remove(at: idx)
                }
            }

            progress.phase = .complete
            progress.errors = outcome.result.errors + [outcome.catalogError].compactMap { $0 }
            pendingDelete = nil
            // Not distributed: it would disagree with the catalog on disk.
            if outcome.catalogError != nil { return }

            // In its own task: a Cancel that arrived as the delete started must
            // not drop distributing what was deleted.
            await Task { await syncCoordinator.pushAfterLocalChange(reloadFromDisk: false) }.value
        }
        progress.cancelWaiting = { deletion.cancel() }
    }

    private func clusteringItems(_ images: [ImageRecord]) -> [NearDuplicateClustering.Item] {
        images.compactMap { image -> NearDuplicateClustering.Item? in
            guard let hash = image.perceptualHash else { return nil }
            return NearDuplicateClustering.Item(
                sha256: image.sha256,
                filename: image.filename,
                sizeBytes: image.sizeBytes,
                albumName: image.primaryAlbum?.name ?? "Unknown",
                hash: hash,
                albumID: image.primaryAlbum?.persistentModelID
            )
        }
    }
}

// MARK: - Clustering

/// Pure, view-independent near-duplicate clustering, extracted so the grouping logic
/// can be unit-tested without SwiftData / a live view.
nonisolated enum NearDuplicateClustering {
    struct Item: Sendable {
        let sha256: String
        let filename: String
        let sizeBytes: Int64
        let albumName: String
        let hash: Data
        /// The album named by `albumName`, so a delete acts on that copy.
        var albumID: PersistentIdentifier? = nil
    }

    static func groups(from items: [Item], threshold: Int) -> [NearDuplicateGroup] {
        var grouped = Set<String>()
        var result: [NearDuplicateGroup] = []

        // Unpack each 8-byte hash once. Distances are then a XOR + popcount on
        // integers instead of two `Data.withUnsafeBytes` loads per comparison,
        // which mattered at O(n²). `distance` agrees with
        // `PerceptualHash.hammingDistance` for every input, including malformed
        // (non-8-byte) hashes, which are always 64 apart.
        let words: [UInt64?] = items.map { item in
            guard item.hash.count == 8 else { return nil }
            return item.hash.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        }
        func distance(_ i: Int, _ j: Int) -> Int {
            guard let a = words[i], let b = words[j] else { return 64 }
            return (a ^ b).nonzeroBitCount
        }

        for i in 0..<items.count {
            // Cooperative cancellation: a cancelled scan's result is discarded,
            // so stop instead of finishing an O(n²) pass nobody will see.
            if Task.isCancelled { return [] }
            let anchor = items[i]
            if grouped.contains(anchor.sha256) { continue }

            // Grow the cluster transitively: a candidate joins if it is within the
            // threshold of ANY current member, not just the anchor. This captures chains
            // like A≈B, B≈C where A≉C, which an anchor-only comparison would drop.
            var memberIndices: [Int] = [i]
            var members: [NearDuplicateGroup.Member] = [
                NearDuplicateGroup.Member(
                    sha256: anchor.sha256,
                    filename: anchor.filename,
                    sizeBytes: anchor.sizeBytes,
                    albumName: anchor.albumName,
                    distanceToFirst: 0,
                    albumID: anchor.albumID
                )
            ]

            var addedMember = true
            while addedMember {
                addedMember = false
                for j in (i + 1)..<items.count {
                    // Also inside a cluster: growing one large cluster is itself
                    // O(n²), so a check per anchor alone let it run to the end.
                    if j & 0xFF == 0, Task.isCancelled { return [] }
                    let candidate = items[j]
                    if grouped.contains(candidate.sha256) { continue }
                    guard memberIndices.contains(where: { distance($0, j) < threshold }) else { continue }

                    members.append(NearDuplicateGroup.Member(
                        sha256: candidate.sha256,
                        filename: candidate.filename,
                        sizeBytes: candidate.sizeBytes,
                        albumName: candidate.albumName,
                        distanceToFirst: distance(i, j),
                        albumID: candidate.albumID
                    ))
                    memberIndices.append(j)
                    grouped.insert(candidate.sha256)
                    addedMember = true
                }
            }

            if members.count >= 2 {
                grouped.insert(anchor.sha256)
                result.append(NearDuplicateGroup(members: members))
            }
        }

        return result
    }
}

// MARK: - Models

nonisolated struct NearDuplicateGroup: Identifiable, Sendable {
    let id = UUID()
    var members: [Member]

    struct Member: Identifiable, Sendable {
        let id = UUID()
        let sha256: String
        let filename: String
        let sizeBytes: Int64
        let albumName: String
        let distanceToFirst: Int
        var albumID: PersistentIdentifier? = nil
    }
}

// MARK: - Group Row

private struct NearDuplicateGroupRow: View {
    let group: NearDuplicateGroup
    let onDelete: (NearDuplicateGroup.Member) -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(group.members.count) similar images")
                    .font(Constants.Design.monoCaption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Dismiss") { onDismiss() }
                    .buttonStyle(.plain)
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                ForEach(group.members) { member in
                    NearDuplicateMemberCard(
                        member: member,
                        onDelete: { onDelete(member) }
                    )
                }
            }

            Divider()
        }
    }
}

private struct NearDuplicateMemberCard: View {
    let member: NearDuplicateGroup.Member
    let onDelete: () -> Void
    @Environment(\.thumbnailService) private var thumbnailService
    @State private var thumbnail: NSImage?
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle()
                            .fill(.quaternary)
                            .overlay {
                                Image(systemName: "photo")
                                    .font(.title3)
                                    .foregroundStyle(.tertiary)
                            }
                    }
                }
                .frame(width: 120, height: 120)
                .clipShape(RoundedRectangle(cornerRadius: 6))

                if isHovered {
                    Button(action: onDelete) {
                        Image(systemName: "trash.circle.fill")
                            .font(.title2)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .red)
                    }
                    .buttonStyle(.plain)
                    .padding(6)
                    .help("Delete this photo from all volumes and B2")
                }
            }
            .frame(width: 120, height: 120)

            Text(member.filename)
                .font(Constants.Design.monoCaption)
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(spacing: 4) {
                Text(member.albumName)
                    .foregroundStyle(.secondary)
                if member.distanceToFirst > 0 {
                    Text("d=\(member.distanceToFirst)")
                        .foregroundStyle(.orange)
                }
            }
            .font(Constants.Design.monoCaption2)

            Text(ByteCountFormatter.string(fromByteCount: member.sizeBytes, countStyle: .file))
                .font(Constants.Design.monoCaption2)
                .foregroundStyle(.tertiary)
        }
        .frame(width: 120)
        .onHover { isHovered = $0 }
        .task {
            thumbnail = await thumbnailService.thumbnail(for: member.sha256, size: .grid)
        }
    }
}

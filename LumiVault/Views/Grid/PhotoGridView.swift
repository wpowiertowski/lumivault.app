import SwiftUI
import SwiftData

struct PhotoGridView: View {
    let album: AlbumRecord
    @Binding var selectedImage: ImageRecord?
    @Query private var volumes: [VolumeRecord]
    @Environment(\.modelContext) private var modelContext
    @State private var imageToDelete: ImageRecord?
    @State private var showingDeleteConfirmation = false
    @State private var showingDeletionProgress = false
    @State private var deletionProgress = DeletionProgress()
    @State private var imageToVerify: ImageRecord?
    @State private var showingIntegritySheet = false
    @Environment(SyncCoordinator.self) private var syncCoordinator
    @Environment(\.thumbnailService) private var thumbnailService
    @State private var order = GridOrderCache()

    private let columns = [
        GridItem(.adaptive(minimum: 140, maximum: 200), spacing: 4)
    ]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(order.ordered(album.images), id: \.persistentModelID) { image in
                    PhotoGridItem(image: image, isSelected: selectedImage?.sha256 == image.sha256, volumes: volumes)
                        .onTapGesture {
                            selectedImage = image
                        }
                        .contextMenu {
                            Button {
                                imageToVerify = image
                                showingIntegritySheet = true
                            } label: {
                                Label("Verify & Repair", systemImage: "checkmark.shield")
                            }
                            Divider()
                            Button(role: .destructive) {
                                imageToDelete = image
                                showingDeleteConfirmation = true
                            } label: {
                                Label("Delete Photo", systemImage: "trash")
                            }
                        }
                }
            }
            .padding(8)
        }
        .accessibilityIdentifier("grid.container")
        .navigationTitle(album.name)
        .navigationSubtitle("\(album.images.count) photos")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                ImportButton(album: album)
            }
        }
        .alert("Delete Photo", isPresented: $showingDeleteConfirmation) {
            Button("Delete", role: .destructive) { deleteImage() }
            Button("Cancel", role: .cancel) { imageToDelete = nil }
        } message: {
            if let image = imageToDelete {
                Text("Delete \"\(image.filename)\"? The file will be removed from all external volumes and B2.")
            }
        }
        .sheet(isPresented: $showingDeletionProgress) {
            AlbumDeletionSheet(progress: deletionProgress)
        }
        .sheet(isPresented: $showingIntegritySheet) {
            if let image = imageToVerify {
                IntegritySheet(title: image.filename, images: [image])
            }
        }
        .onChange(of: showingIntegritySheet) {
            if !showingIntegritySheet { imageToVerify = nil }
        }
    }

    private func deleteImage() {
        guard let image = imageToDelete else { return }
        let progress = DeletionProgress()
        self.deletionProgress = progress
        showingDeletionProgress = true

        let deletion = Task {
            // One catalog session from the first file deleted to the records removed.
            // It waits for any import, sync or restore in progress (the sheet says
            // so) and refuses, before anything is deleted, while catalog changes are
            // paused. Everything it acts on is read inside it: while it waited, the
            // photo may have been removed or the album changed.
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
                    guard image.isLive, album.isLive, image.albums.contains(where: { $0 === album }) else {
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
                    let mountedVolumes = Self.accessMountedVolumes(volumes)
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

                    // Remove from SwiftData. Only this album's copy was deleted — its
                    // catalog entry and its files — so an image also filed elsewhere has
                    // to survive, and its shared, sha-keyed thumbnail with it.
                    if selectedImage?.sha256 == sha256 {
                        selectedImage = nil
                    }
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
                imageToDelete = nil
                return
            }
            guard let outcome else {
                progress.errors = ["The photo was already removed from this album."]
                progress.phase = .refused
                imageToDelete = nil
                return
            }

            if outcome.recordDeleted {
                await thumbnailService.removeThumbnails(for: outcome.sha256)
            }
            progress.phase = .complete
            progress.errors = outcome.result.errors + [outcome.catalogError].compactMap { $0 }
            imageToDelete = nil
            // Not distributed: it would disagree with the catalog on disk.
            if outcome.catalogError != nil { return }

            // Distribute updated catalog in background (iCloud, volumes, B2).
            // Skip reload — in-memory catalog was already updated by the edit.
            // In its own task: a Cancel that arrived as the delete started must
            // not drop distributing what was deleted.
            await Task { await syncCoordinator.pushAfterLocalChange(reloadFromDisk: false) }.value
        }
        progress.cancelWaiting = { deletion.cancel() }
    }

    /// Resolve and start accessing every registered volume that is reachable.
    /// Callers stop accessing each returned URL when done.
    static func accessMountedVolumes(_ volumes: [VolumeRecord]) -> [(volumeID: String, mountURL: URL)] {
        volumes.compactMap { vol in
            (try? BookmarkResolver.resolveAndAccess(vol.bookmarkData)).map { (vol.volumeID, $0) }
        }
    }
}

private struct ImportButton: View {
    let album: AlbumRecord
    @State private var showingImport = false

    var body: some View {
        Button {
            showingImport.toggle()
        } label: {
            Label("Import", systemImage: "plus")
        }
        .accessibilityIdentifier("grid.import")
        .sheet(isPresented: $showingImport) {
            ImportSheet(album: album)
        }
    }
}

/// Memoizes the grid's order. This body re-evaluates on every selection
/// click (it reads `selectedImage` to mark the selected tile), and each pass used
/// to re-sort the whole album, reading `addedAt` through SwiftData O(n log n)
/// times. The sort now reruns only when the album's members or their dates
/// change.
///
/// The key includes each member's `addedAt`, not just its identity: keyed on
/// membership alone, a date changed by a later sync would leave the grid in the
/// old order (and, since nothing in the body read `addedAt`, never re-render).
/// Reading it here is O(n), still well under the sort it replaces. The order's
/// other keys, filename and sha256, are left out of it because neither changes
/// once a record exists; anything that starts renaming records must add them.
///
/// A plain class held in `@State`: it is a cache, not view state, so mutating it
/// during `body` must not (and does not) trigger another update.
final class GridOrderCache {
    private var key: [PersistentIdentifier: Date] = [:]
    private var cached: [ImageRecord] = []

    /// One record's sort keys, read from SwiftData once rather than on each of
    /// the sort's O(n log n) comparisons.
    struct SortKey {
        let addedAt: Date
        let filename: String
        let sha256: String
    }

    /// Date order. Photos imported together share an `addedAt` — every photo of an
    /// album hydrated from another Mac's catalog carries the album's. `sorted` is
    /// stable, so a same-date run kept the order of its input: the album's
    /// relationship array, which SwiftData returns in no defined order. The run
    /// reshuffled whenever the album changed. Ties go by filename
    /// as Finder orders it (numbers by value, case ignored, so "Photo 2" precedes
    /// "Photo 10" and a "~sha8" collision rename sits by its original): a stable,
    /// readable order, not a claim about capture order. Like Finder's, it follows
    /// the Mac's language settings, so accented or non-Latin names can order
    /// differently on Macs set up for different languages. sha256, which is
    /// unique, settles names Finder calls equal.
    static func gridOrder(_ a: SortKey, _ b: SortKey) -> Bool {
        if a.addedAt != b.addedAt { return a.addedAt < b.addedAt }
        switch a.filename.localizedStandardCompare(b.filename) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return a.sha256 < b.sha256
        }
    }

    func ordered(_ images: [ImageRecord]) -> [ImageRecord] {
        let current = Dictionary(images.map { ($0.persistentModelID, $0.addedAt) }, uniquingKeysWith: { first, _ in first })
        if current != key || cached.count != images.count {
            key = current
            cached = images
                .map { (key: SortKey(addedAt: $0.addedAt, filename: $0.filename, sha256: $0.sha256), image: $0) }
                .sorted { Self.gridOrder($0.key, $1.key) }
                .map(\.image)
        }
        return cached
    }
}

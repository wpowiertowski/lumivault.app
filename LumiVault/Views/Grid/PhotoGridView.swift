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

        let input = DeletionService.ImageDeletionInput(
            sha256: image.sha256,
            filename: image.filename,
            par2Filename: image.par2Filename,
            b2FileId: image.b2FileId,
            storageLocations: image.storageLocations,
            albumPath: "\(album.year)/\(album.month)/\(album.day)/\(album.name)"
        )

        let albumName = album.name
        let year = album.year
        let month = album.month
        let day = album.day
        let sha256 = image.sha256

        let b2Credentials = B2Credentials.load()

        var mountedVolumes: [(volumeID: String, mountURL: URL)] = []
        for vol in volumes {
            if let url = try? BookmarkResolver.resolveAndAccess(vol.bookmarkData) {
                mountedVolumes.append((vol.volumeID, url))
            }
        }

        Task {
            let service = DeletionService()
            let result = await service.deleteImageFiles(
                images: [input],
                mountedVolumes: [StorageResolver.libraryMounted()] + mountedVolumes,
                b2Credentials: b2Credentials,
                progress: progress,
                entireAlbum: false
            )

            for (_, url) in mountedVolumes {
                url.stopAccessingSecurityScopedResource()
            }

            // Update catalog
            await MainActor.run { progress.phase = .updatingCatalog }
            await syncCoordinator.removeImageFromCatalog(sha256: sha256, albumName: albumName, year: year, month: month, day: day)

            // Remove from SwiftData. Only this album's copy was deleted — its
            // catalog entry and its files — so an image also filed elsewhere has to
            // survive, and its shared, sha-keyed thumbnail with it.
            if selectedImage?.sha256 == sha256 {
                selectedImage = nil
            }
            let recordDeleted = image.removeFromAlbum(album, context: modelContext)
            try? modelContext.save()

            if recordDeleted {
                await thumbnailService.removeThumbnails(for: sha256)
            }

            await MainActor.run {
                progress.phase = .complete
                progress.errors = result.errors
            }

            imageToDelete = nil

            // Distribute updated catalog in background (iCloud, volumes, B2).
            // Skip reload — in-memory catalog was already updated by removeImageFromCatalog.
            await syncCoordinator.pushAfterLocalChange(reloadFromDisk: false)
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

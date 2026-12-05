import SwiftUI
import SwiftData

struct SidebarView: View {
    @Binding var selectedAlbum: AlbumRecord?
    @Binding var selectedImage: ImageRecord?
    @Query(sort: \AlbumRecord.year, order: .reverse) private var albums: [AlbumRecord]
    @Query private var volumes: [VolumeRecord]
    @Environment(\.modelContext) private var modelContext
    @State private var searchText = ""
    @State private var albumToDelete: AlbumRecord?
    @State private var showingDeleteConfirmation = false
    @State private var showingDeletionProgress = false
    @State private var deletionProgress = DeletionProgress()
    @State private var albumToVerify: AlbumRecord?
    @State private var showingIntegritySheet = false
    @State private var albumToExport: AlbumRecord?
    @State private var exportDestination: URL?
    @State private var showingExportSheet = false
    @Environment(SyncCoordinator.self) private var syncCoordinator
    @Environment(PhotosLibraryMonitor.self) private var photosMonitor
    @Environment(\.thumbnailService) private var thumbnailService
    @State private var albumToResync: AlbumRecord?
    @State private var resyncDelta: AlbumDelta?

    private var filteredAlbums: [AlbumRecord] {
        if searchText.isEmpty { return albums }
        return albums.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    private var albumsByYear: [String: [AlbumRecord]] {
        Dictionary(grouping: filteredAlbums, by: \.year)
    }

    private var sortedYears: [String] {
        albumsByYear.keys.sorted(by: >)
    }

    private func sortedAlbums(for year: String) -> [AlbumRecord] {
        (albumsByYear[year] ?? []).sorted {
            if $0.month != $1.month { return $0.month > $1.month }
            if $0.day != $1.day { return $0.day > $1.day }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedDescending
        }
    }

    var body: some View {
        Group {
            if albums.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 32))
                        .foregroundStyle(.tertiary)
                    Text("No albums yet")
                        .font(Constants.Design.monoHeadline)
                        .foregroundStyle(.secondary)
                    Text("Import albums from your\nPhotos library to get started.")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                List(selection: $selectedAlbum) {
                    ForEach(sortedYears, id: \.self) { year in
                        Section(year) {
                            ForEach(sortedAlbums(for: year), id: \.persistentModelID) { album in
                                NavigationLink(value: album) {
                                    AlbumRow(
                                        album: album,
                                        hasPendingSync: photosMonitor.deltas[album.persistentModelID]?.isEmpty == false,
                                        onBadgeTap: { openResync(for: album) }
                                    )
                                }
                                .accessibilityIdentifier("sidebar.album.\(album.name)")
                                .contextMenu {
                                    Button {
                                        exportAlbum(album)
                                    } label: {
                                        Label("Export Album…", systemImage: "square.and.arrow.up")
                                    }
                                    Button {
                                        albumToVerify = album
                                        showingIntegritySheet = true
                                    } label: {
                                        Label("Verify & Repair", systemImage: "checkmark.shield")
                                    }
                                    if album.photosAlbumLocalIdentifier != nil {
                                        Button {
                                            checkAndOpenResync(for: album)
                                        } label: {
                                            Label("Check for Updates", systemImage: "arrow.triangle.2.circlepath")
                                        }
                                    }
                                    Divider()
                                    Button(role: .destructive) {
                                        albumToDelete = album
                                        showingDeleteConfirmation = true
                                    } label: {
                                        Label("Delete Album", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }
                .searchable(text: $searchText, prompt: "Search albums")
                .accessibilityIdentifier("sidebar.albumList")
            }
        }
        .navigationTitle("Library")
        .alert("Delete Album", isPresented: $showingDeleteConfirmation) {
            Button("Delete", role: .destructive) { deleteAlbum() }
            Button("Cancel", role: .cancel) { albumToDelete = nil }
        } message: {
            if let album = albumToDelete {
                Text("Delete \"\(album.name)\" and its \(album.images.count) photos? Files will be removed from all external volumes and B2.")
            }
        }
        .sheet(isPresented: $showingDeletionProgress) {
            AlbumDeletionSheet(progress: deletionProgress)
        }
        .sheet(isPresented: $showingIntegritySheet) {
            if let album = albumToVerify {
                IntegritySheet(title: album.name, images: album.images)
            }
        }
        .onChange(of: showingIntegritySheet) {
            if !showingIntegritySheet { albumToVerify = nil }
        }
        .sheet(isPresented: $showingExportSheet) {
            if let album = albumToExport, let dest = exportDestination {
                AlbumExportSheet(album: album, destinationURL: dest)
            }
        }
        .onChange(of: showingExportSheet) {
            if !showingExportSheet {
                albumToExport = nil
                exportDestination = nil
            }
        }
        .sheet(item: $albumToResync) { album in
            if let delta = resyncDelta {
                AlbumResyncSheet(album: album, delta: delta, selectedImage: $selectedImage)
            }
        }
        .onChange(of: albumToResync) { _, new in
            if new == nil { resyncDelta = nil }
        }
    }

    private func openResync(for album: AlbumRecord) {
        guard let delta = photosMonitor.deltas[album.persistentModelID] else { return }
        resyncDelta = delta
        albumToResync = album
    }

    private func checkAndOpenResync(for album: AlbumRecord) {
        Task {
            let delta = await photosMonitor.recheck(album: album)
            resyncDelta = delta
            albumToResync = album
        }
    }

    private func exportAlbum(_ album: AlbumRecord) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.message = "Choose a destination for \"\(album.name)\""
        panel.prompt = "Export"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        albumToExport = album
        exportDestination = url
        showingExportSheet = true
    }

    private func deleteAlbum() {
        guard let album = albumToDelete else { return }
        let progress = DeletionProgress()
        self.deletionProgress = progress
        showingDeletionProgress = true

        let deletion = Task {
            // One catalog session from the first file deleted to the records removed.
            // It waits for any import, resync, sync or restore in progress (the sheet
            // says so) and refuses, before anything is deleted, while catalog changes
            // are paused. The album's images are read inside it: a resync that held
            // the session may have added photos, and files captured before the wait
            // would leave those orphaned on every volume and B2.
            let outcome: (result: DeletionService.DeletionResult, deletedSHAs: [String], catalogError: String?)?
            do {
                outcome = try await syncCoordinator.performCatalogEdit(onWait: {
                    progress.phase = .waitingForCatalog
                }) { editor in
                    // Cancelled while waiting (the sheet's Cancel): nothing touched yet.
                    try Task.checkCancellation()
                    // Started: no more Cancel — from here the delete runs to the end.
                    progress.cancelWaiting = nil
                    progress.phase = .removingFromVolumes
                    guard album.isLive else { return nil }
                    let albumPath = "\(album.year)/\(album.month)/\(album.day)/\(album.name)"
                    let imageInputs = album.images.map { image in
                        DeletionService.ImageDeletionInput(
                            sha256: image.sha256,
                            filename: image.filename,
                            par2Filename: image.par2Filename,
                            b2FileId: image.b2FileId,
                            storageLocations: image.storageLocations,
                            albumPath: albumPath
                        )
                    }
                    let mountedVolumes = PhotoGridView.accessMountedVolumes(volumes)
                    let result = await Task { await DeletionService().deleteImageFiles(
                        images: imageInputs,
                        mountedVolumes: [StorageResolver.libraryMounted()] + mountedVolumes,
                        b2Credentials: B2Credentials.load(),
                        progress: progress
                    ) }.value  // runs to completion once started
                    for (_, url) in mountedVolumes {
                        url.stopAccessingSecurityScopedResource()
                    }

                    progress.phase = .updatingCatalog
                    // The files are gone whatever happens here, so a failed catalog
                    // save is reported, not thrown. The album stays, matching
                    // catalog.json (which still lists it), so the delete can be
                    // repeated: dropped, the next reload brought the entry back.
                    // Photos also in other albums: an entry of theirs may have recorded
                    // a file just deleted (one id per photo, before), relinked first.
                    let alsoElsewhere = album.images.filter { $0.isLive && $0.albums.count > 1 }
                    await editor.stageRelinks(of: alsoElsewhere, deletedB2FileIds: result.deletedB2FileIds,
                                              excludingAlbum: albumPath)
                    let catalogError = await SyncCoordinator.catalogNotUpdated(then: SyncCoordinator.deleteCanBeRepeated) {
                        try await editor.removeAlbum(name: album.name, year: album.year, month: album.month, day: album.day)
                    }
                    if catalogError != nil { return (result, [], catalogError) }

                    // Remove from SwiftData. The album/image relationship is many-to-many
                    // with a nullify rule, so deleting the album only drops memberships —
                    // it no longer cascades. An image filed in another album must survive
                    // that album's deletion; one this was the last album for is now an
                    // orphan with no way back into the UI, so delete it explicitly.
                    //
                    // Survivors also need the deleted album's traces pruned: its storage
                    // locations point at files that no longer exist, and its thumbnail is
                    // shared, keyed by sha256 — tearing that down for every image in the
                    // album left the surviving album showing a placeholder for a photo that
                    // is perfectly intact, and reconciliation reporting it missing.
                    if selectedAlbum?.persistentModelID == album.persistentModelID {
                        selectedAlbum = nil
                    }
                    var deletedSHAs: [String] = []
                    var survivors: [ImageRecord] = []
                    for image in album.images {
                        if image.removeFromAlbum(album, context: modelContext) {
                            deletedSHAs.append(image.sha256)
                        } else {
                            survivors.append(image)
                        }
                    }
                    modelContext.delete(album)
                    // A photo still in other albums may have kept this album's B2 file
                    // id, deleted just now: it takes its next album's.
                    await editor.refreshLibraryB2FileIds(of: survivors)
                    try? modelContext.save()
                    return (result, deletedSHAs, catalogError)
                }
            } catch {
                progress.errors = [error is CancellationError
                    ? "Cancelled while waiting for other catalog work — nothing was deleted."
                    : error.localizedDescription]
                progress.phase = .refused
                albumToDelete = nil
                return
            }
            guard let outcome else {
                progress.errors = ["The album was already removed."]
                progress.phase = .refused
                albumToDelete = nil
                return
            }

            let thumbSvc = thumbnailService
            for sha in outcome.deletedSHAs {
                await thumbSvc.removeThumbnails(for: sha)
            }
            progress.phase = .complete
            progress.errors = outcome.result.errors + [outcome.catalogError].compactMap { $0 }
            albumToDelete = nil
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
}

private struct AlbumRow: View {
    let album: AlbumRecord
    var hasPendingSync: Bool = false
    var onBadgeTap: () -> Void = {}

    var body: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(album.name)
                    .font(Constants.Design.monoBody)
                    .lineLimit(1)
                Text("\(album.dateLabel) — \(album.images.count) photos")
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if hasPendingSync {
                Button(action: onBadgeTap) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .yellow)
                        .imageScale(.medium)
                }
                .buttonStyle(.plain)
                .help("Photos album has updates — click to review")
            }
        }
        .padding(.vertical, 2)
    }
}


import SwiftUI
import Photos

/// Raw values are persisted under `AlbumPickerDefaults.sortOrder` and double as the
/// segmented-control labels, so renaming a case resets a stored preference to `.name`
/// rather than migrating it.
private enum AlbumSortOrder: String, CaseIterable {
    case name = "Name"
    case date = "Date"
    case count = "Count"
}

/// What the picker's asset counts depend on: recount when any of them changes.
private struct CountInputs: Equatable {
    let albumCount: Int
    let trackedIds: Set<String>
    /// The import scope: the counts must cover the assets `importableCount`
    /// compares them with, or turning videos off left an album with missing
    /// photos synced (its videos still counted).
    let includeVideos: Bool
}

private enum AlbumPickerDefaults {
    static let sortOrder = "albumPicker.sortOrder"
    static let sortAscending = "albumPicker.sortAscending"
}

enum AlbumSyncStatus {
    /// Every Photos asset in the album is accounted for in the catalog.
    case synced
    /// Album exists in catalog but some Photos assets aren't imported yet
    /// (or were removed from Photos).
    case needsUpdate(catalogCount: Int)
    /// Album not found in catalog.
    case notSynced

    /// `target`: the assets an import of the album would ingest. `imported`: how
    /// many of them the catalog tracks by asset id. `catalogCount`: the catalog's
    /// image count under the album's title, for albums imported before asset ids
    /// were tracked. The title count undercounts an album holding byte-identical
    /// copies (they share one image), so it is consulted only when no asset is
    /// tracked: an album whose every asset is tracked is synced whatever it says.
    static func status(target: Int, imported: Int, catalogCount: Int?) -> AlbumSyncStatus {
        // imported ≤ target always, so equality means fully synced.
        if imported > 0 {
            return imported >= target ? .synced : .needsUpdate(catalogCount: imported)
        }
        guard let catalogCount else { return .notSynced }
        return catalogCount >= target ? .synced : .needsUpdate(catalogCount: catalogCount)
    }
}

struct PhotosAlbumPicker: View {
    @Binding var selectedAlbumIds: Set<String>
    /// Legacy title → aggregate catalog image count, used only for albums with
    /// no id-tracked assets (imported before asset-id tracking existed).
    let catalogAlbumCounts: [String: Int]
    /// Every Photos asset id tracked anywhere in the catalog. Intersected with
    /// each album's live asset ids to count how many are already imported —
    /// correct even when byte-identical duplicates dedup across albums.
    let globalTrackedIds: Set<String>
    @State private var albums: [PhotosAlbum] = []
    /// Photos-album localIdentifier → number of its current assets already
    /// tracked in the catalog. Recomputed when the albums load and whenever the
    /// tracked ids change; `syncStatus` reads it.
    @State private var importedCounts: [String: Int] = [:]
    @State private var searchText = ""
    @AppStorage(AlbumPickerDefaults.sortOrder) private var sortOrder: AlbumSortOrder = .name
    @AppStorage(AlbumPickerDefaults.sortAscending) private var sortAscending = true
    // A view's `@State` initial value is evaluated on every init, not just the first.
    @State private var authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    /// Set once the albums are fetched; until then the list shows a spinner —
    /// also before the fetch starts, which would otherwise flash "No Albums".
    @State private var albumsLoaded = false
    @AppStorage(ImportSettings.includeVideosDefaultsKey) private var includeVideosDefault = true

    /// Assets in the current import scope — what an import of this album would
    /// actually ingest. Sync comparisons must use this, not `assetCount`, or
    /// tracked videos would read as phantom extra imports.
    private func importableCount(for album: PhotosAlbum) -> Int {
        album.assetCount + (includeVideosDefault ? album.videoCount : 0)
    }

    private var filteredAlbums: [PhotosAlbum] {
        let filtered = searchText.isEmpty
            ? albums
            : albums.filter { $0.title.localizedCaseInsensitiveContains(searchText) }

        return filtered.sorted { a, b in
            let result: Bool
            switch sortOrder {
            case .name:
                result = a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
            case .date:
                result = (a.startDate ?? .distantPast) < (b.startDate ?? .distantPast)
            case .count:
                result = importableCount(for: a) < importableCount(for: b)
            }
            return sortAscending ? result : !result
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            switch authStatus {
            case .authorized, .limited:
                albumList
            case .notDetermined:
                requestAccessView
            case .denied, .restricted:
                deniedView
            @unknown default:
                requestAccessView
            }
        }
        .task(id: isAuthorized) {
            if isAuthorized && !albumsLoaded { await loadAlbums() }
        }
        // Rerun when the tracked ids change, not just once: the sheet reads them
        // from the store after this view appears, so a count made on appear used
        // an empty set, and every album fell back to its title count — an album
        // with byte-identical copies stayed "needs update" however often it was
        // imported. The only place counts are made: a superseded count still runs
        // to the end (PhotoKit can't be interrupted), but its result is dropped.
        .task(id: CountInputs(
            albumCount: albums.count, trackedIds: globalTrackedIds, includeVideos: includeVideosDefault
        )) {
            guard !albums.isEmpty else { return }
            // Nothing tracked counts zero everywhere: skip walking every album
            // (Recents is the whole library) for it — the ids usually arrive a
            // moment after the albums, and that count couldn't be stopped.
            guard !globalTrackedIds.isEmpty else {
                importedCounts = [:]
                return
            }
            let counts = await PhotosImportService().importedAssetCounts(
                albumIds: albums.map(\.id), trackedIds: globalTrackedIds,
                includeVideos: includeVideosDefault
            )
            // Superseded by newer ids while counting: their task sets the counts.
            guard !Task.isCancelled else { return }
            importedCounts = counts
        }
    }

    private var albumList: some View {
        VStack(spacing: 0) {
            if !albumsLoaded {
                ProgressView("Loading albums...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if albums.isEmpty {
                ContentUnavailableView {
                    Label("No Albums", systemImage: "photo.on.rectangle")
                } description: {
                    Text("No photo albums found in your Photos library.")
                }
            } else {
                HStack(spacing: 8) {
                    // Its own label, outside the segments' width cap: as the picker's
                    // label it shared those 200 points and wrapped onto two lines.
                    Text("Sort")
                        .font(Constants.Design.monoBody)
                        .fixedSize()
                        .accessibilityHidden(true)   // the picker reads as "Sort" already
                    Picker("Sort", selection: $sortOrder) {
                        ForEach(AlbumSortOrder.allCases, id: \.self) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 200)
                    .accessibilityIdentifier("albums.sortPicker")

                    Button {
                        sortAscending.toggle()
                    } label: {
                        Image(systemName: sortAscending ? "arrow.up" : "arrow.down")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help(sortAscending ? "Ascending" : "Descending")
                    .accessibilityIdentifier("albums.sortDirection")

                    Spacer()

                    Text("\(filteredAlbums.count) albums")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                List(filteredAlbums, selection: $selectedAlbumIds) { album in
                    AlbumPickerRow(album: album, syncStatus: syncStatus(for: album))
                        .tag(album.id)
                }
                .searchable(text: $searchText, prompt: "Search albums")
                .accessibilityIdentifier("albums.list")
            }
        }
    }

    private var requestAccessView: some View {
        ContentUnavailableView {
            Label("Photos Access Required", systemImage: "photo.on.rectangle.angled")
        } description: {
            Text("LumiVault needs access to your Photos library to import albums.")
        } actions: {
            Button("Grant Access") {
                Task {
                    let service = PhotosImportService()
                    // The albums and their counts load in the tasks keyed on it.
                    authStatus = await service.requestAuthorization()
                }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("albums.grantAccess")
        }
    }

    private var deniedView: some View {
        ContentUnavailableView {
            Label("Photos Access Denied", systemImage: "lock.shield")
        } description: {
            Text("Open System Settings > Privacy & Security > Photos to grant LumiVault access.")
        } actions: {
            Button("Open System Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")!)
            }
        }
    }

    private var isAuthorized: Bool {
        authStatus == .authorized || authStatus == .limited
    }

    private func loadAlbums() async {
        albums = await PhotosImportService().fetchAlbums()
        albumsLoaded = true
    }

    private func syncStatus(for album: PhotosAlbum) -> AlbumSyncStatus {
        .status(
            target: importableCount(for: album),
            imported: importedCounts[album.id] ?? 0,
            catalogCount: catalogAlbumCounts[album.title]
        )
    }
}

private struct AlbumPickerRow: View {
    let album: PhotosAlbum
    let syncStatus: AlbumSyncStatus

    private var statusColor: Color {
        switch syncStatus {
        case .synced: .green
        case .needsUpdate: .yellow
        case .notSynced: .gray
        }
    }

    private var statusIcon: String {
        switch syncStatus {
        case .synced: "checkmark.circle.fill"
        case .needsUpdate: "arrow.triangle.2.circlepath.circle.fill"
        case .notSynced: "circle"
        }
    }

    private var albumCountLabel: String {
        var label = "\(album.assetCount) photo\(album.assetCount == 1 ? "" : "s")"
        if album.videoCount > 0 {
            label += " · \(album.videoCount) video\(album.videoCount == 1 ? "" : "s")"
        }
        return label
    }

    private var statusHelp: String {
        switch syncStatus {
        case .synced:
            "Synced — \(albumCountLabel) in album and catalog"
        case .needsUpdate(let catalogCount):
            "Needs update — album has \(albumCountLabel), catalog has \(catalogCount)"
        case .notSynced:
            "Not synced — album not found in catalog"
        }
    }

    var body: some View {
        HStack {
            Image(systemName: statusIcon)
                .foregroundStyle(statusColor)
                .frame(width: 24)
                .help(statusHelp)

            VStack(alignment: .leading, spacing: 2) {
                Text(album.title)
                    .font(Constants.Design.monoBody)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Text(albumCountLabel)
                    if case .needsUpdate(let catalogCount) = syncStatus {
                        Text("(\(catalogCount) in catalog)")
                            .foregroundStyle(.yellow)
                    }
                    if let start = album.startDate {
                        Text(start, format: .dateTime.year().month())
                    }
                }
                .font(Constants.Design.monoCaption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

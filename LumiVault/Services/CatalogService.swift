import Foundation

/// A B2 file id to record: the file at `albumPath/filename` (album path
/// `year/month/day/album`), and the dead id it replaces, if any.
nonisolated struct B2FileIdUpdate: Sendable, Hashable {
    let sha256: String
    let albumPath: String
    let fileId: String
    var replacing: String?
}

actor CatalogService {
    private var catalog: Catalog

    init() {
        self.catalog = Catalog(version: 1, lastUpdated: .now, years: [:])
    }

    // MARK: - Load / Save

    /// Decodes on this actor's executor. `Catalog` is nonisolated, so there is no
    /// reason to hop to the main actor — doing so blocked the UI for the whole
    /// decode of a multi-MB catalog on launch, after every sync and on each import.
    func load(from url: URL) async throws {
        catalog = try Catalog.load(from: url)
    }

    /// Persist the catalog plus its .sha256/.par2 sidecars. Runs on this
    /// actor's executor — Catalog is nonisolated, so the JSON encode, hashing,
    /// and PAR2 generation stay off the main thread. `lastUpdated` is NOT
    /// bumped here: every mutating operation already bumps it, and bumping on
    /// save made each sync produce "new" content, fueling a cross-Mac
    /// push ping-pong that hung the UI on every iCloud round-trip.
    func save(to url: URL) async throws {
        try catalog.save(to: url)
    }

    /// Persist `newCatalog` and make it the in-memory catalog, as one step on this
    /// actor — so the write is ordered with every other save through this service.
    /// The in-memory catalog changes only if the save succeeds.
    func replace(with newCatalog: Catalog, savingTo url: URL) throws {
        try newCatalog.save(to: url)
        catalog = newCatalog
    }

    func currentCatalog() -> Catalog {
        catalog
    }

    /// Forget the in-memory catalog without saving anything — for starting over
    /// where no catalog.json exists.
    func clear() {
        catalog = Catalog(version: 1, lastUpdated: .now, years: [:])
    }

    // MARK: - Album Operations

    func addImage(_ image: CatalogImage, toAlbum name: String, year: String, month: String, day: String) {
        var yearEntry = catalog.years[year] ?? CatalogYear(months: [:])
        var monthEntry = yearEntry.months[month] ?? CatalogMonth(days: [:])
        var dayEntry = monthEntry.days[day] ?? CatalogDay(albums: [:])
        var album = dayEntry.albums[name] ?? CatalogAlbum(addedAt: .now, images: [])

        // Stamp the add time so a re-import can out-date a prior deletion tombstone.
        var image = image
        if image.addedAt == nil { image.addedAt = .now }

        if !album.images.contains(where: { $0.sha256 == image.sha256 }) {
            album.images.append(image)
        }

        dayEntry.albums[name] = album
        monthEntry.days[day] = dayEntry
        yearEntry.months[month] = monthEntry
        catalog.years[year] = yearEntry

        // Re-adding revives the album and this image, so clear their tombstones.
        let albumKey = "\(year)/\(month)/\(day)/\(name)"
        clearTombstones { $0.albumKey == albumKey && ($0.sha256 == nil || $0.sha256 == image.sha256) }

        catalog.lastUpdated = .now
    }

    // MARK: - Query

    /// Aggregate image counts per album name across all year/month/day entries.
    func albumImageCounts() -> [String: Int] {
        var counts: [String: Int] = [:]
        for year in catalog.years.values {
            for month in year.months.values {
                for day in month.days.values {
                    for (name, album) in day.albums {
                        counts[name, default: 0] += album.images.count
                    }
                }
            }
        }
        return counts
    }

    // MARK: - Remove Operations

    func removeAlbum(name: String, year: String, month: String, day: String) {
        catalog.removeAlbum(year: year, month: month, day: day, album: name)
        // Tombstone the whole album so a peer's merge can't resurrect it. The
        // album marker subsumes any per-image tombstones under the same path.
        let albumKey = "\(year)/\(month)/\(day)/\(name)"
        clearTombstones { $0.albumKey == albumKey }
        recordTombstone(CatalogTombstone(
            year: year, month: month, day: day, album: name, sha256: nil, deletedAt: .now
        ))
        catalog.lastUpdated = .now
    }

    func removeImage(sha256: String, fromAlbum name: String, year: String, month: String, day: String) {
        catalog.removeImage(sha256: sha256, year: year, month: month, day: day, album: name)
        // Tombstone this specific image so a peer's merge can't resurrect it.
        let albumKey = "\(year)/\(month)/\(day)/\(name)"
        clearTombstones { $0.albumKey == albumKey && $0.sha256 == sha256 }
        recordTombstone(CatalogTombstone(
            year: year, month: month, day: day, album: name, sha256: sha256, deletedAt: .now
        ))
        catalog.lastUpdated = .now
    }

    // MARK: - Tombstones

    private func recordTombstone(_ tombstone: CatalogTombstone) {
        var deletions = catalog.deletions ?? []
        deletions.append(tombstone)
        catalog.deletions = deletions
    }

    private func clearTombstones(where shouldRemove: (CatalogTombstone) -> Bool) {
        guard catalog.deletions != nil else { return }
        catalog.deletions?.removeAll(where: shouldRemove)
        if catalog.deletions?.isEmpty == true { catalog.deletions = nil }
    }

    /// Record B2 file ids — each in the entry of the album whose path holds the
    /// file — in one pass over the catalog (B2 Sync can record thousands).
    ///
    /// Other entries holding `replacing` (a dead id a heal replaced) take the new,
    /// live id too — a copy of the same bytes. Cleared instead, the first merge
    /// with a copy that hadn't seen the heal brought the dead id back (a newer
    /// entry with no id borrows the older one's). When no entry is at the album
    /// path (an album the catalog doesn't list), entries with no id take it, so
    /// it's recorded somewhere.
    ///
    /// Each change stamps the entry's `updatedAt`, so this version wins when a
    /// merge meets a copy still holding the old id; an unchanged id is left alone.
    /// Until each entry recorded its own album's file, one id went into every
    /// entry, and deleting the album holding that file broke the others.
    func recordB2FileIds(_ updates: [B2FileIdUpdate]) {
        guard !updates.isEmpty else { return }
        // Keyed by photo and album: a photo can have an update for each of several
        // albums (a delete relinking them each to its own file).
        func key(_ sha: String, _ album: String) -> String { sha + "\u{0}" + album }
        let exact = Dictionary(updates.map { (key($0.sha256, $0.albumPath), $0) }, uniquingKeysWith: { _, last in last })
        let bySHA = Dictionary(grouping: updates, by: \.sha256)
        var hasEntry = Set<String>()
        forEachEntry { album, image in
            let k = key(image.sha256, album)
            if exact[k] != nil { hasEntry.insert(k) }
        }
        let now = Date.now
        var didChange = false
        mutateEntries { album, image in
            let newId: String
            if let update = exact[key(image.sha256, album)] {
                newId = update.fileId
            } else if let others = bySHA[image.sha256] {
                // An entry with no update of its own: one holding a replaced (dead)
                // id takes a live one; with none, one whose album the catalog
                // doesn't list records it.
                if let update = others.first(where: { $0.replacing != nil && image.b2FileId == $0.replacing }) {
                    newId = update.fileId
                } else if image.b2FileId == nil,
                          let update = others.first(where: { !hasEntry.contains(key($0.sha256, $0.albumPath)) }) {
                    newId = update.fileId
                } else {
                    return
                }
            } else {
                return
            }
            guard image.b2FileId != newId else { return }
            image.b2FileId = newId
            image.updatedAt = now
            didChange = true
        }
        if didChange { catalog.lastUpdated = .now }
    }

    private func forEachEntry(_ body: (String, CatalogImage) -> Void) {
        for (y, year) in catalog.years {
            for (m, month) in year.months {
                for (d, day) in month.days {
                    for (name, album) in day.albums {
                        for image in album.images { body("\(y)/\(m)/\(d)/\(name)", image) }
                    }
                }
            }
        }
    }

    /// Apply `body` to every entry, writing back only the albums it changed.
    private func mutateEntries(_ body: (String, inout CatalogImage) -> Void) {
        for (year, var yearEntry) in catalog.years {
            for (month, var monthEntry) in yearEntry.months {
                for (day, var dayEntry) in monthEntry.days {
                    for (albumName, var album) in dayEntry.albums {
                        let key = "\(year)/\(month)/\(day)/\(albumName)"
                        let before = album.images
                        for index in album.images.indices { body(key, &album.images[index]) }
                        guard album.images != before else { continue }
                        dayEntry.albums[albumName] = album
                        monthEntry.days[day] = dayEntry
                        yearEntry.months[month] = monthEntry
                        catalog.years[year] = yearEntry
                    }
                }
            }
        }
    }

    // MARK: - Merge (iCloud Sync)

    func merge(remote: Catalog) -> Catalog {
        var merged = catalog

        for (year, remoteYear) in remote.years {
            var localYear = merged.years[year] ?? CatalogYear(months: [:])

            for (month, remoteMonth) in remoteYear.months {
                var localMonth = localYear.months[month] ?? CatalogMonth(days: [:])

                for (day, remoteDay) in remoteMonth.days {
                    var localDay = localMonth.days[day] ?? CatalogDay(albums: [:])

                    for (albumName, remoteAlbum) in remoteDay.albums {
                        // Drop tampered remote entries whose path keys/filenames would
                        // traverse out of the album directory once joined into a path.
                        guard PathComponentValidation.isSafeAlbum(
                            year: year, month: month, day: day, albumName: albumName
                        ) else { continue }
                        let safeImages = remoteAlbum.images.filter {
                            PathComponentValidation.isSafe($0.filename)
                                && ($0.par2Filename.isEmpty
                                    || PathComponentValidation.isSafe($0.par2Filename))
                        }

                        if var localAlbum = localDay.albums[albumName] {
                            // Union images by SHA-256. For an image present on both
                            // sides, reconcile field-by-field with a commutative rule
                            // so both Macs converge on identical content (otherwise a
                            // differing field — e.g. a healed b2FileId — ping-pongs
                            // forever). Sort by sha256 so the merged array is canonical
                            // regardless of which side contributed which image.
                            var imagesBySHA = Dictionary(
                                localAlbum.images.map { ($0.sha256, $0) },
                                uniquingKeysWith: { $0.reconciled(with: $1) }
                            )
                            for image in safeImages {
                                if let existing = imagesBySHA[image.sha256] {
                                    imagesBySHA[image.sha256] = existing.reconciled(with: image)
                                } else {
                                    imagesBySHA[image.sha256] = image
                                }
                            }
                            localAlbum.images = imagesBySHA.values.sorted { $0.sha256 < $1.sha256 }
                            localAlbum.addedAt = max(localAlbum.addedAt, remoteAlbum.addedAt)
                            localDay.albums[albumName] = localAlbum
                        } else {
                            var sanitizedAlbum = remoteAlbum
                            sanitizedAlbum.images = safeImages.sorted { $0.sha256 < $1.sha256 }
                            localDay.albums[albumName] = sanitizedAlbum
                        }
                    }

                    localMonth.days[day] = localDay
                }

                localYear.months[month] = localMonth
            }

            merged.years[year] = localYear
        }

        merged.deletions = Self.applyTombstones(
            local: catalog.deletions, remote: remote.deletions, to: &merged
        )
        merged.lastUpdated = max(catalog.lastUpdated, remote.lastUpdated)
        catalog = merged
        return merged
    }

    /// Union the two tombstone lists (latest `deletedAt` per target wins), then
    /// apply them to `catalog`: an item older than its tombstone is removed; an
    /// item re-added more recently supersedes and drops the tombstone. Returns
    /// the surviving tombstones (nil when none), so a catalog with no deletions
    /// stays in the legacy on-disk shape.
    private static func applyTombstones(
        local: [CatalogTombstone]?,
        remote: [CatalogTombstone]?,
        to catalog: inout Catalog
    ) -> [CatalogTombstone]? {
        // Union by target, keeping the most recent deletion.
        var latest: [String: CatalogTombstone] = [:]
        for tombstone in (local ?? []) + (remote ?? []) {
            let key = "\(tombstone.albumKey)\u{0}\(tombstone.sha256 ?? "")"
            if let existing = latest[key], existing.deletedAt >= tombstone.deletedAt { continue }
            latest[key] = tombstone
        }

        var surviving: [CatalogTombstone] = []
        for tombstone in latest.values {
            if let sha = tombstone.sha256 {
                let itemTime = catalog.imageAddedAt(
                    sha256: sha, year: tombstone.year, month: tombstone.month,
                    day: tombstone.day, album: tombstone.album
                )
                if let itemTime, itemTime > tombstone.deletedAt {
                    continue  // re-added after the deletion → tombstone superseded
                }
                catalog.removeImage(
                    sha256: sha, year: tombstone.year, month: tombstone.month,
                    day: tombstone.day, album: tombstone.album
                )
            } else {
                let itemTime = catalog.albumAddedAt(
                    year: tombstone.year, month: tombstone.month,
                    day: tombstone.day, album: tombstone.album
                )
                if let itemTime, itemTime > tombstone.deletedAt {
                    continue  // album re-created after the deletion → superseded
                }
                catalog.removeAlbum(
                    year: tombstone.year, month: tombstone.month,
                    day: tombstone.day, album: tombstone.album
                )
            }
            surviving.append(tombstone)
        }
        return surviving.isEmpty ? nil : surviving
    }
}

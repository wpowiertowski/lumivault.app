import Foundation
import SwiftData

@Observable
final class DeletionProgress: @unchecked Sendable {
    var phase: DeletionPhase = .idle
    var totalItems: Int = 0
    var processedItems: Int = 0
    var errors: [String] = []
    /// Set by a delete while it waits for the catalog session: cancels that wait
    /// (and with it the delete — nothing has been touched yet). Once deletion
    /// starts, the sheet no longer offers it.
    @ObservationIgnored var cancelWaiting: (() -> Void)?

    var fraction: Double {
        guard totalItems > 0 else { return 0 }
        return Double(processedItems) / Double(totalItems)
    }
}

enum DeletionPhase: String, Sendable {
    case idle = "Idle"
    case waitingForCatalog = "Waiting for other catalog work to finish"
    /// Nothing was deleted (catalog changes paused, or the item had already gone).
    case refused = "Not deleted"
    case removingFromVolumes = "Removing from volumes"
    case removingFromB2 = "Removing from B2"
    case updatingCatalog = "Updating catalog"
    case complete = "Complete"
}

actor DeletionService {
    private let b2Service: B2Service

    init(b2Service: B2Service = B2Service()) {
        self.b2Service = b2Service
    }

    struct ImageDeletionInput: Sendable {
        let sha256: String
        let filename: String
        let par2Filename: String
        let b2FileId: String?
        let storageLocations: [StorageLocation]
        let albumPath: String
    }

    struct DeletionResult: Sendable {
        var volumeFilesRemoved: Int = 0
        var b2FilesRemoved: Int = 0
        /// The B2 file ids deleted: another album's catalog entry for the same photo
        /// may record one (catalogs written before each entry recorded its own
        /// album's file), and is relinked after the delete.
        var deletedB2FileIds: Set<String> = []
        var errors: [String] = []

        nonisolated init(volumeFilesRemoved: Int = 0, b2FilesRemoved: Int = 0, errors: [String] = []) {
            self.volumeFilesRemoved = volumeFilesRemoved
            self.b2FilesRemoved = b2FilesRemoved
            self.errors = errors
        }
    }

    /// Delete image files from all external volumes and B2.
    ///
    /// - `entireAlbum = true` (default): removes the album directory (`year/month/day/albumName`)
    ///   directly, then prunes empty ancestors. B2: lists all objects under the album prefix.
    /// - `entireAlbum = false`: removes only the specific files listed in `images` by
    ///   `albumPath/filename` (and their PAR2 companions). B2: deletes by specific file name.
    func deleteImageFiles(
        images: [ImageDeletionInput],
        mountedVolumes: [(volumeID: String, mountURL: URL)],
        b2Credentials: B2Credentials?,
        progress: DeletionProgress,
        entireAlbum: Bool = true
    ) async -> DeletionResult {
        // The local library is included in `mountedVolumes` by the production callers (deletion /
        // resync flows) via `StorageResolver.libraryMounted()`, so this service stays a pure
        // function of its inputs and unit tests never touch the real `~/Pictures/LumiVault`.
        var result = DeletionResult()
        let fm = FileManager.default

        // All images in a deletion batch share the same albumPath.
        guard let albumPath = images.first?.albumPath else { return result }

        // Phase 1: Remove from each mounted volume
        await MainActor.run {
            progress.phase = .removingFromVolumes
            progress.totalItems = mountedVolumes.count + (b2Credentials != nil ? 1 : 0)
        }

        for (_, mountURL) in mountedVolumes {
            let albumDir = mountURL.appendingPathComponent(albumPath, isDirectory: true)

            // Defense in depth: refuse to delete anything outside the volume root.
            // `removeItem(at: albumDir)` below is recursive, so a traversing albumPath
            // that slipped past catalog ingestion must not be acted on.
            guard albumDir.isDescendant(of: mountURL), albumDir != mountURL else {
                result.errors.append("Refused to delete: album path resolves outside the volume (\(albumPath)).")
                await MainActor.run { progress.processedItems += 1 }
                continue
            }

            if entireAlbum {
                // Remove the entire album directory
                do {
                    if fm.fileExists(atPath: albumDir.path) {
                        let contents = try fm.contentsOfDirectory(atPath: albumDir.path)
                        try fm.removeItem(at: albumDir)
                        result.volumeFilesRemoved += contents.count
                    }
                    Self.removeEmptyAncestors(
                        from: albumDir.deletingLastPathComponent(),
                        stopAt: mountURL,
                        fileManager: fm
                    )
                } catch {
                    result.errors.append("Volume remove failed: \(albumPath) — \(error.localizedDescription)")
                }
            } else {
                // Remove only specific files
                for image in images {
                    let filePath = albumDir.appendingPathComponent(image.filename)
                    guard filePath.isDescendant(of: albumDir) else {
                        result.errors.append("Refused to delete \(image.filename): resolves outside the album directory.")
                        continue
                    }
                    if fm.fileExists(atPath: filePath.path) {
                        do {
                            try fm.removeItem(at: filePath)
                            result.volumeFilesRemoved += 1
                        } catch {
                            result.errors.append("Volume remove failed: \(image.filename) — \(error.localizedDescription)")
                        }
                    }
                    // Also remove all PAR2 companions (index + volume files). Derive the
                    // index name from the image filename when the record's par2Filename is
                    // empty — a re-synced "second copy" record never had its par2Filename
                    // populated (the PAR2 stage skips duplicates), which would otherwise
                    // orphan `<filename>.par2`/`.vol*.par2` on the volume after deletion.
                    let par2Index = image.par2Filename.isEmpty ? image.filename + ".par2" : image.par2Filename
                    let par2Files = RedundancyService.companionFiles(forIndex: par2Index, in: albumDir)
                    for par2File in par2Files {
                        try? fm.removeItem(at: par2File)
                    }
                }
                // Prune empty directories after individual file removal
                Self.removeEmptyAncestors(
                    from: albumDir,
                    stopAt: mountURL,
                    fileManager: fm
                )
            }

            await MainActor.run { progress.processedItems += 1 }
        }

        // Phase 2: Remove from B2
        if let credentials = b2Credentials {
            await MainActor.run { progress.phase = .removingFromB2 }

            if entireAlbum {
                // List and delete all objects under the album prefix
                do {
                    let listings = try await b2Service.listAllFiles(
                        bucketId: credentials.bucketId,
                        credentials: credentials,
                        prefix: albumPath + "/"
                    )
                    for listing in listings {
                        try await b2Service.deleteFile(
                            fileId: listing.fileId,
                            fileName: listing.fileName,
                            credentials: credentials
                        )
                        result.b2FilesRemoved += 1
                        result.deletedB2FileIds.insert(listing.fileId)
                    }
                } catch {
                    result.errors.append("B2 delete failed: \(albumPath) — \(error.localizedDescription)")
                }
            } else {
                // Delete specific files. List by the file name as a prefix, but only delete
                // the object whose name matches EXACTLY — a B2 prefix query also returns any
                // object whose name merely starts with this one (e.g. its own `.par2`
                // companions or an unrelated file with an extended name).
                for image in images {
                    let exactName = albumPath + "/" + image.filename
                    do {
                        let listings = try await b2Service.listAllFiles(
                            bucketId: credentials.bucketId,
                            credentials: credentials,
                            prefix: exactName
                        )
                        for listing in listings where listing.fileName == exactName {
                            try await b2Service.deleteFile(
                                fileId: listing.fileId,
                                fileName: listing.fileName,
                                credentials: credentials
                            )
                            result.b2FilesRemoved += 1
                            result.deletedB2FileIds.insert(listing.fileId)
                        }
                    } catch {
                        result.errors.append("B2 delete failed: \(image.filename) — \(error.localizedDescription)")
                    }
                    // Also delete all PAR2 companions (index + volume files) from B2.
                    // Derive the base name from the image filename when par2Filename is
                    // empty (re-synced "second copy" records carry no par2Filename), so the
                    // companions don't linger in the bucket after the image is deleted.
                    do {
                        let indexName = image.par2Filename.isEmpty ? image.filename + ".par2" : image.par2Filename
                        // Use base name (without .par2 extension) as prefix to match
                        // both the index file (.par2) and volume files (.vol0+N.par2)
                        let baseName = String(indexName.dropLast(5)) // remove ".par2"
                        let par2Prefix = albumPath + "/" + baseName
                        if let listings = try? await b2Service.listAllFiles(
                            bucketId: credentials.bucketId,
                            credentials: credentials,
                            prefix: par2Prefix
                        ) {
                            for listing in listings {
                                let name = listing.fileName.split(separator: "/").last.map(String.init) ?? listing.fileName
                                let isIndex = name == indexName
                                let isVol = name.hasPrefix(baseName + ".vol") && name.hasSuffix(".par2")
                                guard isIndex || isVol else { continue }
                                try? await b2Service.deleteFile(
                                    fileId: listing.fileId,
                                    fileName: listing.fileName,
                                    credentials: credentials
                                )
                                result.b2FilesRemoved += 1
                                result.deletedB2FileIds.insert(listing.fileId)
                            }
                        }
                    }
                }
            }

            await MainActor.run { progress.processedItems += 1 }
        }

        return result
    }

    /// Walk from `directory` up to (but not including) `root`, removing each directory that is empty.
    /// Stops as soon as a non-empty directory is encountered or `root` is reached.
    private static nonisolated func removeEmptyAncestors(
        from directory: URL,
        stopAt root: URL,
        fileManager fm: FileManager
    ) {
        var current = directory.standardizedFileURL
        let stop = root.standardizedFileURL

        while current != stop, current.path.hasPrefix(stop.path) {
            guard let contents = try? fm.contentsOfDirectory(atPath: current.path),
                  contents.isEmpty else { break }
            try? fm.removeItem(at: current)
            current = current.deletingLastPathComponent().standardizedFileURL
        }
    }
}

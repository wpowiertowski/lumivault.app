import Foundation

enum ImageFormat: String, Sendable, CaseIterable {
    case original = "Original"
    case jpeg = "JPEG"
    case heic = "HEIC"
}

enum MaxDimension: Sendable, Hashable {
    case original
    case capped(Int)

    var label: String {
        switch self {
        case .original: "Original"
        case .capped(let px): "\(px)px"
        }
    }

    static let presets: [MaxDimension] = [
        .original, .capped(4096), .capped(3072), .capped(2048), .capped(1600), .capped(1024)
    ]
}

struct ImportSettings: Sendable {
    /// UserDefaults key for the Import Defaults toggle. Shared with
    /// `PhotosLibraryMonitor` so sidebar sync badges always count the same
    /// media-type scope the import pipeline will actually ingest.
    nonisolated static let includeVideosDefaultsKey = "importIncludeVideos"

    /// The user's Import Defaults value for `includeVideos`.
    nonisolated static var includeVideosDefault: Bool {
        UserDefaults.standard.object(forKey: includeVideosDefaultsKey) == nil
            || UserDefaults.standard.bool(forKey: includeVideosDefaultsKey)
    }

    var albumName: String
    var year: String
    var month: String
    var day: String
    var generatePAR2: Bool = true
    var includeVideos: Bool = true
    var detectNearDuplicates: Bool = true
    var nearDuplicateThreshold: Int = Constants.Dedup.nearDuplicateThreshold
    var encryptFiles: Bool = false
    var uploadToB2: Bool = false
    var targetVolumeIDs: [String] = []
    var b2Credentials: B2Credentials?
    var imageFormat: ImageFormat = .original
    var jpegQuality: Double = 0.85
    var maxDimension: MaxDimension = .original

    /// The user's Import Defaults (Settings > Import Defaults) for format, quality,
    /// size, PAR2 and near-duplicates: what the Photos import's form starts from,
    /// and what an album re-sync, which has no form, uses. Not `includeVideos`: a
    /// re-sync adds what the album holds, or skipped videos would be offered again
    /// on every check.
    mutating func applyImportDefaults(from defaults: UserDefaults = .standard) {
        imageFormat = defaults.string(forKey: "importFormat").flatMap(ImageFormat.init(rawValue:)) ?? .original
        jpegQuality = defaults.object(forKey: "importJpegQuality") as? Double ?? 0.85
        let maxPx = defaults.integer(forKey: "importMaxDimension")
        maxDimension = maxPx > 0 ? .capped(maxPx) : .original
        generatePAR2 = defaults.object(forKey: "importGeneratePAR2") as? Bool ?? true
        detectNearDuplicates = defaults.object(forKey: "importDetectNearDuplicates") as? Bool ?? true
        nearDuplicateThreshold = defaults.object(forKey: "importNearDuplicateThreshold") as? Int
            ?? Constants.Dedup.nearDuplicateThreshold
    }

    /// For imports with no settings form (files you drag in, photos an album
    /// re-sync adds): upload only while B2 uploads are turned on, as the Photos
    /// import's form does, not whenever credentials are saved. Their encryption
    /// follows the encryption default (`encryptionDecision`).
    mutating func applyArchiveDefaults(b2Enabled: Bool, b2Credentials: B2Credentials?) {
        uploadToB2 = b2Enabled && b2Credentials != nil
        self.b2Credentials = uploadToB2 ? b2Credentials : nil
    }

    /// Whether encryption is on by default (Settings > Encryption): every import
    /// is then encrypted, album updates included, and refused while the key is
    /// locked; the Photos import can turn it off for one import while the key is
    /// unlocked. Off, imports are stored unencrypted.
    nonisolated static var encryptsByDefault: Bool {
        UserDefaults.standard.bool(forKey: "encryptionEnabled") && EncryptionService.storedKeyId() != nil
    }

    enum EncryptionDecision: Equatable {
        case encrypt
        case plaintext
        /// Ask: this import is unencrypted, but the album's photos are encrypted.
        case ask
    }

    /// How photos added to an album are stored. An import that encrypts (the
    /// default, or the Photos import's switch) encrypts them, whatever the album
    /// holds. One that doesn't stores them unencrypted, except in an album whose
    /// photos are encrypted (`AlbumRecord.photosEncryption`): there it asks first,
    /// rather than mix the album without a word.
    nonisolated static func encryptionDecision(importEncrypts: Bool, albumEncrypted: Bool?) -> EncryptionDecision {
        if importEncrypts { return .encrypt }
        return albumEncrypted == true ? .ask : .plaintext
    }

    /// Decided again after the catalog wait, when a sync may have changed the
    /// album or the default: whether to encrypt photos added to it, given this
    /// import's encryption (the default or the switch, read now), whether the
    /// album's photos are encrypted now, and the answer if the user was asked
    /// (nil if not). Nil means refuse: the album holds encrypted photos and nobody
    /// was asked. Decided only before the wait, an album a sync turned encrypted
    /// meanwhile got plaintext added without a word.
    nonisolated static func encryptsAdditions(importEncrypts: Bool, albumEncrypted: Bool?, answer: Bool?) -> Bool? {
        if importEncrypts || answer == true { return true }
        if albumEncrypted == true, answer == nil { return nil }
        return false
    }
}

enum PipelineHealth: Sendable, Equatable {
    case normal
    case slow(SlowReason)

    enum SlowReason: Sendable, Equatable {
        case photosDownload(filename: String, attempt: Int, maxAttempts: Int, secondsUntilRetry: Int)
        case b2Retrying(attempt: Int)
        case b2Upload(filename: String)
        case photosServiceDegraded

        var message: String {
            switch self {
            case .photosDownload(let filename, let attempt, let maxAttempts, let secondsUntilRetry):
                "Waiting on iCloud download for \(filename) — attempt \(attempt + 1)/\(maxAttempts), retry in \(secondsUntilRetry)s."
            case .b2Retrying(let attempt):
                "B2 upload is slow — retrying (attempt \(attempt))."
            case .b2Upload(let filename):
                "Uploading \(filename) is taking longer than usual."
            case .photosServiceDegraded:
                "Photos services are responding slowly — import will continue."
            }
        }
    }
}

@Observable
final class PhotosImportProgress: @unchecked Sendable {
    var phase: ImportPhase = .importing
    var totalFiles: Int = 0
    var currentFile: Int = 0
    var currentFilename: String = ""
    var filesHashed: Int = 0
    var filesDeduplicated: Int = 0
    var nearDuplicatesFound: Int = 0
    var filesUploaded: Int = 0
    var filesCopied: Int = 0
    var filesConverted: Int = 0
    var filesEncrypted: Int = 0
    var filesProtected: Int = 0
    var par2FileFraction: Double = 0
    var filesCataloged: Int = 0
    var filesDropped: Int = 0
    var filesSkipped: Int = 0
    var skipReasons: [String: Int] = [:]
    var errors: [String] = []
    var nearDuplicates: [NearDuplicateMatch] = []

    var health: PipelineHealth = .normal

    /// Stages currently doing work in the parallel pipeline. Drives `displayLabel`.
    var activeStages: Set<ImportPhase> = []

    /// Multi-album tracking: total files across all albums (0 = single-album mode).
    var globalTotalFiles: Int = 0
    /// Multi-album tracking: files fully processed in previously completed albums.
    var completedAlbumFiles: Int = 0

    // MARK: - Run/album lifecycle
    //
    // `fraction` is driven by counters that are reset and accumulated by hand
    // across albums, and this object outlives a single import — the sheet holds
    // one `@State` instance for its whole lifetime. Those resets live here rather
    // than inline in the sheet so the sequence is unit-testable; when it lived in
    // the view, a missed reset (5233888) could only be caught by eye.

    /// Begin an import run covering `globalTotalFiles` assets in total.
    /// Pass 0 for a single-album run: that clears the multi-album weighting so a
    /// run earlier in the same sheet cannot leave `fraction` measuring this
    /// import against the previous run's grand total.
    func beginRun(globalTotalFiles: Int) {
        self.globalTotalFiles = globalTotalFiles
        self.completedAlbumFiles = 0
    }

    /// Reset the counters `fraction` reads per album, before importing one.
    /// `filesCataloged` in particular must be cleared: leaking it from a larger
    /// previous album drove the bar past 100% on the next, smaller one (5233888).
    func beginAlbum() {
        phase = .importing
        currentFile = 0
        totalFiles = 0
        currentFilename = ""
        filesCataloged = 0
    }

    /// Bank the album that just finished into the global position, so the next
    /// album's progress picks up where this one left off.
    func finishAlbum() {
        completedAlbumFiles += totalFiles
    }

    /// Waiting for another import, sync or restore to release the catalog.
    var waitingForCatalog = false

    /// Text for the main import pipeline label.
    /// Waiting for the catalog → says so; multiple parallel stages running →
    /// "Processing items"; exactly one → that stage's description; none → the
    /// current phase rawValue.
    var displayLabel: String {
        if waitingForCatalog { return "Waiting for other catalog work to finish" }
        if activeStages.count > 1 { return "Processing items" }
        if let only = activeStages.first { return only.rawValue }
        return phase.rawValue
    }

    var fraction: Double {
        let raw: Double
        if totalFiles > 0 {
            let albumFraction: Double
            if phase == .importing {
                albumFraction = Double(currentFile) / Double(totalFiles) * 0.1
            } else if phase == .removing {
                albumFraction = Double(currentFile) / Double(totalFiles)
            } else if phase == .complete {
                albumFraction = 1.0
            } else {
                albumFraction = 0.1 + Double(filesCataloged) / Double(totalFiles) * 0.9
            }
            raw = globalFraction(for: albumFraction)
        } else if globalTotalFiles > 0 {
            // Between albums: no per-album total yet, so report the global share
            // already finished.
            raw = Double(completedAlbumFiles) / Double(globalTotalFiles)
        } else {
            raw = 0
        }

        // Clamp. `filesCataloged` and `completedAlbumFiles` are counters the
        // multi-album path resets and accumulates by hand; when `filesCataloged`
        // leaked across albums (5233888) a later, smaller album drove the bar past
        // 100%. Resetting is still correct, but a progress fraction outside 0...1 is
        // never meaningful — so bound it on *every* exit, including the
        // between-albums one, rather than depending on each caller remembering.
        return min(max(raw, 0), 1)
    }

    /// Maps a per-album fraction (0–1) to a global fraction weighted by file count.
    private func globalFraction(for albumFraction: Double) -> Double {
        guard globalTotalFiles > 0 else { return albumFraction }
        let completedPortion = Double(completedAlbumFiles) / Double(globalTotalFiles)
        let albumPortion = Double(totalFiles) / Double(globalTotalFiles)
        return completedPortion + albumFraction * albumPortion
    }
}

struct NearDuplicateMatch: Identifiable, Sendable {
    let id = UUID()
    let newFilename: String
    let newSha256: String
    let existingFilename: String
    let existingSha256: String
    let hammingDistance: Int
}

enum ImportPhase: String, Sendable {
    case importing = "Importing from Photos"
    case removing = "Removing items"
    case converting = "Converting items"
    case hashing = "Hashing & finding duplicates"
    case encrypting = "Encrypting files"
    case par2 = "Generating PAR2 recovery data"
    case copying = "Copying to storage"
    case uploading = "Uploading to B2"
    case cataloging = "Processing items"
    case complete = "Complete"
    case failed = "Failed"

    var verb: String {
        switch self {
        case .importing: "Importing"
        case .removing: "Removing"
        case .converting: "Converting"
        case .hashing: "Hashing"
        case .encrypting: "Encrypting"
        case .par2: "PAR2"
        case .copying: "Copying"
        case .uploading: "Uploading"
        case .cataloging: "Cataloging"
        case .complete: "Done"
        case .failed: "Failed"
        }
    }
}

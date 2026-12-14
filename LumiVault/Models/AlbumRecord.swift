import SwiftData
import Foundation

@Model
final class AlbumRecord {
    var name: String
    var year: String
    var month: String
    var day: String
    var addedAt: Date
    var photosAlbumLocalIdentifier: String?

    @Relationship(deleteRule: .nullify, inverse: \ImageRecord.albums)
    var images: [ImageRecord]

    init(
        name: String,
        year: String,
        month: String,
        day: String,
        addedAt: Date = .now,
        photosAlbumLocalIdentifier: String? = nil,
        images: [ImageRecord] = []
    ) {
        self.name = name
        self.year = year
        self.month = month
        self.day = day
        self.addedAt = addedAt
        self.photosAlbumLocalIdentifier = photosAlbumLocalIdentifier
        self.images = images
    }

    var dateLabel: String {
        "\(year)-\(month)-\(day)"
    }
}

@MainActor
extension AlbumRecord {
    /// Whether a photo other than `image` is filed here under `filename` (case
    /// ignored, as on the volumes). A photo archived under one name keeps it in
    /// every album, so one added to an album where a different photo had its name
    /// got no file at that path: the file there is the other photo's. Which one
    /// owns it isn't recorded everywhere (a Mac without the volumes has no stored
    /// paths), so a delete of either from the album leaves the file while the
    /// other is listed; the second one's delete removes it.
    func holdsAnotherPhoto(named filename: String, besides image: ImageRecord) -> Bool {
        let name = filename.lowercased()
        return images.contains { other in
            guard other !== image, other.isLive else { return false }
            return other.filename.lowercased() == name
        }
    }

    /// Whether photos added to this album are encrypted. An album keeps the
    /// encryption its photos have (`photosEncryption`): an encrypted album
    /// encrypts new ones too, and they wait for the key while it's locked; an
    /// unencrypted one stays unencrypted. A new or empty album takes
    /// `newAlbumChoice` (the encryption setting with the key unlocked, or the
    /// Photos import's toggle). Encryption on in Settings used to lock every
    /// update, an unencrypted album's included.
    func encryptsNewPhotos(newAlbumChoice: Bool, excluding leaving: [ImageRecord] = []) -> Bool {
        photosEncryption(excluding: leaving) ?? newAlbumChoice
    }

    /// Whether the album is stored encrypted: at least half its photos are (nil
    /// while it holds none). By majority, not by any one photo: an encrypted album
    /// holds some unencrypted files (duplicates archived unencrypted), and an
    /// unencrypted one may hold a few encrypted (a duplicate archived encrypted, or
    /// 1.2.1's re-syncs and drag-ins, which encrypted whenever encryption was on).
    /// Files over the 2 GB encryption limit, stored unencrypted whatever the album,
    /// don't count: an encrypted album of big videos would otherwise read as
    /// unencrypted. Photos filed in this album alone decide when there are any:
    /// photos filed in other albums too keep the encryption they were first
    /// archived with, so a few unencrypted duplicates could outvote an encrypted
    /// album. An album of nothing but such photos (a "best of" subset of another
    /// album) goes by all of them; read as new, it turned encrypted.
    var photosEncryption: Bool? { photosEncryption(excluding: []) }

    /// `photosEncryption` without `leaving` (photos a resync is about to remove).
    func photosEncryption(excluding leaving: [ImageRecord]) -> Bool? {
        let leavingIDs = Set(leaving.map(ObjectIdentifier.init))
        let candidates = images.filter { photo in
            photo.isLive && !leavingIDs.contains(ObjectIdentifier(photo))
                && (photo.isEncrypted || photo.sizeBytes <= Constants.Media.encryptionSizeLimit)
        }
        guard !candidates.isEmpty else { return nil }
        let own = candidates.filter { $0.albums.count == 1 }
        let voters = own.isEmpty ? candidates : own
        return voters.filter(\.isEncrypted).count * 2 >= voters.count
    }

    /// The album an import with these coordinates adds to, matched the way the
    /// import pipeline matches it: nil for a new album.
    static func existing(name: String, year: String, month: String, day: String,
                         in context: ModelContext) -> AlbumRecord? {
        let descriptor = FetchDescriptor<AlbumRecord>(
            predicate: #Predicate { $0.name == name && $0.year == year && $0.month == month && $0.day == day }
        )
        return try? context.fetch(descriptor).first
    }
}

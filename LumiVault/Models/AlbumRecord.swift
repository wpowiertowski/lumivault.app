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
}

import Testing
import Foundation
import SwiftData
import AVFoundation
import CoreVideo
import CoreImage
import ImageIO
@testable import LumiVault

// MARK: - Catalog Schema (video fields)

@MainActor
struct CatalogVideoSchemaTests {

    private func makeCatalog(images: [CatalogImage]) -> Catalog {
        Catalog(
            version: 1,
            lastUpdated: Date(timeIntervalSince1970: 1_700_000_000),
            years: ["2026": CatalogYear(months: ["07": CatalogMonth(days: ["20": CatalogDay(albums: [
                "Trip": CatalogAlbum(addedAt: Date(timeIntervalSince1970: 1_700_000_000), images: images)
            ])])])],
            deletions: nil
        )
    }

    @Test func videoFieldsRoundTripThroughJSON() throws {
        let video = CatalogImage(
            filename: "clip.mov",
            sha256: "aabbcc",
            sizeBytes: 5_000_000,
            par2Filename: "clip.mov.par2",
            mediaType: "video",
            durationSeconds: 12.5
        )
        let catalog = makeCatalog(images: [video])

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(catalog)

        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("\"media_type\":\"video\""))
        #expect(json.contains("\"duration_seconds\":12.5"))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(Catalog.self, from: data)
        let decodedImage = decoded.years["2026"]?.months["07"]?.days["20"]?.albums["Trip"]?.images.first
        #expect(decodedImage?.mediaType == "video")
        #expect(decodedImage?.durationSeconds == 12.5)
        #expect(decoded.contentEquals(catalog))
    }

    @Test func imageEntriesOmitVideoKeys() throws {
        let image = CatalogImage(filename: "a.heic", sha256: "dd", sizeBytes: 1, par2Filename: "")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(makeCatalog(images: [image]))
        let json = String(decoding: data, as: UTF8.self)

        // nil optionals are omitted, keeping pre-video catalogs byte-compatible.
        #expect(!json.contains("media_type"))
        #expect(!json.contains("duration_seconds"))
    }

    @Test func legacyCatalogWithoutVideoFieldsDecodes() throws {
        let legacyJSON = """
        {
          "version": 1,
          "last_updated": "2025-01-01T00:00:00Z",
          "years": {
            "2025": { "months": { "01": { "days": { "01": { "albums": {
              "Old": {
                "added_at": "2025-01-01T00:00:00Z",
                "images": [
                  { "filename": "old.heic", "sha256": "ff00", "size_bytes": 42, "par2_filename": "" }
                ]
              }
            } } } } } }
          }
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let catalog = try decoder.decode(Catalog.self, from: Data(legacyJSON.utf8))
        let image = catalog.years["2025"]?.months["01"]?.days["01"]?.albums["Old"]?.images.first
        #expect(image?.mediaType == nil)
        #expect(image?.durationSeconds == nil)
    }

    @Test func reconciledMergesVideoFieldsCommutatively() {
        var a = CatalogImage(filename: "clip.mov", sha256: "s", sizeBytes: 10, par2Filename: "")
        a.mediaType = "video"
        a.durationSeconds = nil
        var b = CatalogImage(filename: "clip.mov", sha256: "s", sizeBytes: 10, par2Filename: "")
        b.mediaType = nil
        b.durationSeconds = 9.75

        let ab = a.reconciled(with: b)
        let ba = b.reconciled(with: a)
        #expect(ab == ba)
        #expect(ab.mediaType == "video")
        #expect(ab.durationSeconds == 9.75)
    }
}

// MARK: - SwiftData Model (lightweight migration semantics)

@MainActor
struct VideoRecordSchemaTests {

    // The image-side defaults these video fields take on are pinned by
    // `SwiftDataModelTests.imageRecordDefaults`, alongside the rest of the record.

    @Test func videoFieldsPersist() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: ImageRecord.self, AlbumRecord.self, VolumeRecord.self,
            configurations: config
        )
        let context = container.mainContext

        let record = ImageRecord(
            sha256: "beef",
            filename: "clip.mov",
            sizeBytes: 100,
            mediaType: .video,
            durationSeconds: 31.2,
            pixelWidth: 1920,
            pixelHeight: 1080
        )
        context.insert(record)
        try context.save()

        let sha = "beef"
        let fetched = try context.fetch(
            FetchDescriptor<ImageRecord>(predicate: #Predicate { $0.sha256 == sha })
        ).first
        #expect(fetched?.mediaType == .video)
        #expect(fetched?.durationSeconds == 31.2)
        #expect(fetched?.pixelWidth == 1920)
        #expect(fetched?.pixelHeight == 1080)
    }

    @Test func unknownMediaTypeRawReadsAsImage() {
        let record = ImageRecord(sha256: "aa", filename: "x.jpg", sizeBytes: 1)
        record.mediaTypeRaw = "hologram"
        #expect(record.mediaType == .image)
    }
}

// MARK: - Import Settings & Filters

@MainActor
struct VideoImportSettingsTests {

    @Test func includeVideosDefaultReadsUserDefaults() {
        let key = ImportSettings.includeVideosDefaultsKey
        let original = UserDefaults.standard.object(forKey: key)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        UserDefaults.standard.removeObject(forKey: key)
        #expect(ImportSettings.includeVideosDefault == true)
        UserDefaults.standard.set(false, forKey: key)
        #expect(ImportSettings.includeVideosDefault == false)
        UserDefaults.standard.set(true, forKey: key)
        #expect(ImportSettings.includeVideosDefault == true)
    }

    @Test func dropFilterAcceptsMoviesAndImagesOnly() {
        #expect(ImportSheet.isImportableFile(URL(fileURLWithPath: "/tmp/a.mov")))
        #expect(ImportSheet.isImportableFile(URL(fileURLWithPath: "/tmp/a.mp4")))
        #expect(ImportSheet.isImportableFile(URL(fileURLWithPath: "/tmp/a.m4v")))
        #expect(ImportSheet.isImportableFile(URL(fileURLWithPath: "/tmp/a.HEIC")))
        #expect(ImportSheet.isImportableFile(URL(fileURLWithPath: "/tmp/a.jpg")))
        #expect(!ImportSheet.isImportableFile(URL(fileURLWithPath: "/tmp/a.pdf")))
        #expect(!ImportSheet.isImportableFile(URL(fileURLWithPath: "/tmp/a.txt")))
        #expect(!ImportSheet.isImportableFile(URL(fileURLWithPath: "/tmp/a.mp3")))
    }

    @Test func durationLabelFormats() {
        #expect(PhotoGridItem.durationLabel(0) == "0:00")
        #expect(PhotoGridItem.durationLabel(9.4) == "0:09")
        #expect(PhotoGridItem.durationLabel(75) == "1:15")
        #expect(PhotoGridItem.durationLabel(3_671) == "1:01:11")
    }
}

// MARK: - B2 Large-File API

/// Separate URLProtocol stub class for this suite. `B2ServiceNetworkTests` owns
/// `StubURLProtocol` and runs concurrently with other suites — sharing its
/// global responder caused cross-suite request bleed. A distinct class keeps
/// each suite's stub state fully isolated.
final class LargeFileStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responder: (@Sendable (URLRequest) -> Result<(HTTPURLResponse, Data), Error>)?

    static func reset() {
        responder = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let responder = Self.responder else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        switch responder(request) {
        case .success(let (response, data)):
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Like `LargeFileStubURLProtocol`, but delivers the response to part 1 of a
/// large-file upload 0.3 s late, off the loading thread — a synchronous sleep in
/// the responder would block the other part's request too, since stub requests
/// are answered on one thread.
final class DelayedPartStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responder: (@Sendable (URLRequest) -> Result<(HTTPURLResponse, Data), Error>)?
    private let stopped = Locked(false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { stopped.value = true }

    override func startLoading() {
        let isPartOne = request.url?.path.contains("/part/") == true
            && request.value(forHTTPHeaderField: "X-Bz-Part-Number") == "1"
        // Annotated for Xcode 26, which doesn't infer it Sendable for the queue.
        let deliver: @Sendable () -> Void = { [self] in
            guard !stopped.value else { return }
            guard let responder = Self.responder else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            switch responder(request) {
            case .success(let (response, data)):
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            case .failure(let error):
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
        if isPartOne {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3, execute: deliver)
        } else {
            deliver()
        }
    }
}

func makeLargeFileStubSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [LargeFileStubURLProtocol.self]
    return URLSession(configuration: config)
}

/// Album path containing a space — the fixture that exposes the encoding split in
/// 519c0d1. File-scope (not a `static` on the `@MainActor` suite) so the
/// `@Sendable` stub responders can read it without crossing an isolation boundary.
let spacedRemotePath = "2026/06/12/Album Name/clip.mov"

@Suite(.serialized)
@MainActor
struct B2LargeFileTests {

    let credentials = B2Credentials(
        applicationKeyId: "key-id",
        applicationKey: "key-secret",
        bucketId: "bucket-abc",
        bucketName: "test-bucket"
    )

    @Test func startUploadFinishLargeFileFlow() async throws {
        LargeFileStubURLProtocol.reset()
        let service = B2Service(session: makeLargeFileStubSession())

        let partBodies = Locked<[Int: String]>([:])
        let finishBody = Locked<[String: Any]?>(nil)

        LargeFileStubURLProtocol.responder = { request in
            switch request.url?.path ?? "" {
            case let p where p.hasSuffix("/b2_authorize_account"):
                return authorizeResponse(for: request)
            case let p where p.hasSuffix("/b2_start_large_file"):
                let body = bodyJSON(from: request) as? [String: Any]
                #expect(body?["bucketId"] as? String == "bucket-abc")
                #expect(body?["fileName"] as? String == "big/clip.mov")
                return jsonResponse(for: request, status: 200, json: ["fileId": "large-1"])
            case let p where p.hasSuffix("/b2_get_upload_part_url"):
                let body = bodyJSON(from: request) as? [String: Any]
                #expect(body?["fileId"] as? String == "large-1")
                return jsonResponse(for: request, status: 200, json: [
                    "uploadUrl": "https://pod.backblazeb2.com/part/abc",
                    "authorizationToken": "part-token"
                ])
            case let p where p.contains("/part/"):
                let number = Int(request.value(forHTTPHeaderField: "X-Bz-Part-Number") ?? "") ?? -1
                let sha1 = request.value(forHTTPHeaderField: "X-Bz-Content-Sha1") ?? ""
                partBodies.mutate { $0[number] = sha1 }
                #expect(request.value(forHTTPHeaderField: "Authorization") == "part-token")
                return jsonResponse(for: request, status: 200, json: [
                    "partNumber": number, "contentSha1": sha1
                ])
            case let p where p.hasSuffix("/b2_finish_large_file"):
                finishBody.value = bodyJSON(from: request) as? [String: Any]
                return jsonResponse(for: request, status: 200, json: [
                    "fileId": "large-1", "fileName": "big/clip.mov", "contentSha1": "none"
                ])
            default:
                return failure(URLError(.badURL))
            }
        }

        try await service.authorize(credentials: credentials)
        let fileId = try await service.startLargeFile(fileName: "big/clip.mov", bucketId: credentials.bucketId)
        #expect(fileId == "large-1")

        let partOne = Data(repeating: 0xAB, count: 1024)
        let partTwo = Data(repeating: 0xCD, count: 512)
        let sha1One = B2Service.sha1Hash(of: partOne)
        let sha1Two = B2Service.sha1Hash(of: partTwo)

        let partURL1 = try await service.getUploadPartURL(fileId: fileId)
        try await service.uploadPart(partNumber: 1, data: partOne, sha1: sha1One, to: partURL1)
        let partURL2 = try await service.getUploadPartURL(fileId: fileId)
        try await service.uploadPart(partNumber: 2, data: partTwo, sha1: sha1Two, to: partURL2)

        let finishedId = try await service.finishLargeFile(fileId: fileId, partSha1Array: [sha1One, sha1Two])
        #expect(finishedId == "large-1")
        #expect(partBodies.value == [1: sha1One, 2: sha1Two])
        #expect(finishBody.value?["partSha1Array"] as? [String] == [sha1One, sha1Two])
    }

    @Test func cancelLargeFilePostsFileId() async throws {
        LargeFileStubURLProtocol.reset()
        let service = B2Service(session: makeLargeFileStubSession())

        let cancelBody = Locked<[String: Any]?>(nil)
        LargeFileStubURLProtocol.responder = { request in
            switch request.url?.path ?? "" {
            case let p where p.hasSuffix("/b2_authorize_account"):
                return authorizeResponse(for: request)
            case let p where p.hasSuffix("/b2_cancel_large_file"):
                cancelBody.value = bodyJSON(from: request) as? [String: Any]
                return jsonResponse(for: request, status: 200, json: ["fileId": "large-9"])
            default:
                return failure(URLError(.badURL))
            }
        }

        try await service.authorize(credentials: credentials)
        await service.cancelLargeFile(fileId: "large-9")
        #expect(cancelBody.value?["fileId"] as? String == "large-9")
    }

    @Test func smallUploadStreamsFromDiskWithCorrectSha1() async throws {
        LargeFileStubURLProtocol.reset()
        let service = B2Service(session: makeLargeFileStubSession())

        let payload = Data("streamed from disk".utf8)
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("b2-stream-test-\(UUID().uuidString).jpg")
        try payload.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let expectedSha1 = B2Service.sha1Hash(of: payload)
        #expect(try B2Service.sha1Hash(ofFileAt: fileURL) == expectedSha1)

        let sawUpload = Locked(false)
        LargeFileStubURLProtocol.responder = { request in
            switch request.url?.path ?? "" {
            case let p where p.hasSuffix("/b2_authorize_account"):
                return authorizeResponse(for: request)
            case let p where p.hasSuffix("/b2_get_upload_url"):
                return jsonResponse(for: request, status: 200, json: [
                    "uploadUrl": "https://pod.backblazeb2.com/upload/abc",
                    "authorizationToken": "upload-token"
                ])
            case let p where p.contains("/upload/"):
                sawUpload.value = true
                #expect(request.value(forHTTPHeaderField: "X-Bz-Content-Sha1") == expectedSha1)
                #expect(request.value(forHTTPHeaderField: "Content-Length") == String(payload.count))
                return jsonResponse(for: request, status: 200, json: [
                    "fileId": "small-1", "fileName": "photos/streamed.jpg", "contentSha1": expectedSha1
                ])
            default:
                return failure(URLError(.badURL))
            }
        }

        let fileId = try await service.uploadImage(
            fileURL: fileURL,
            remotePath: "photos/streamed.jpg",
            sha256: "unused",
            credentials: credentials
        )
        #expect(fileId == "small-1")
        #expect(sawUpload.value == true)
    }

    @Test func uploadImageRoutesLargeFilesThroughPartAPI() async throws {
        LargeFileStubURLProtocol.reset()
        let service = B2Service(session: makeLargeFileStubSession())

        // Sparse file just over the 200 MB threshold — APFS materializes no data.
        let fileSize = Constants.Media.b2LargeFileThreshold + 1024
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("b2-large-test-\(UUID().uuidString).mov")
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.truncate(atOffset: UInt64(fileSize))
        try handle.close()
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let partNumbers = Locked<[Int]>([])
        let finished = Locked(false)

        LargeFileStubURLProtocol.responder = { request in
            switch request.url?.path ?? "" {
            case let p where p.hasSuffix("/b2_authorize_account"):
                return authorizeResponse(for: request)
            case let p where p.hasSuffix("/b2_start_large_file"):
                return jsonResponse(for: request, status: 200, json: ["fileId": "large-route"])
            case let p where p.hasSuffix("/b2_get_upload_part_url"):
                return jsonResponse(for: request, status: 200, json: [
                    "uploadUrl": "https://pod.backblazeb2.com/part/route",
                    "authorizationToken": "part-token"
                ])
            case let p where p.contains("/part/"):
                let number = Int(request.value(forHTTPHeaderField: "X-Bz-Part-Number") ?? "") ?? -1
                partNumbers.mutate { $0.append(number) }
                return jsonResponse(for: request, status: 200, json: ["partNumber": number])
            case let p where p.hasSuffix("/b2_finish_large_file"):
                finished.value = true
                let body = bodyJSON(from: request) as? [String: Any]
                #expect((body?["partSha1Array"] as? [String])?.count == 3)
                return jsonResponse(for: request, status: 200, json: [
                    "fileId": "large-route", "fileName": "big.mov", "contentSha1": "none"
                ])
            default:
                return failure(URLError(.badURL))
            }
        }

        let fileId = try await service.uploadImage(
            fileURL: fileURL,
            remotePath: "big.mov",
            sha256: "unused",
            credentials: credentials
        )
        // 200 MB + 1 KB at 100 MB parts → parts 1, 2, 3. Parts upload
        // concurrently, so the order requests arrive in is not fixed; B2 assembles
        // by part number. The finish call's SHA-1 order is pinned separately below.
        #expect(fileId == "large-route")
        #expect(partNumbers.value.sorted() == [1, 2, 3])
        #expect(finished.value == true)
    }

    /// With parts in flight concurrently, a later part can finish first. The
    /// `partSha1Array` sent to `b2_finish_large_file` must still list each part's
    /// SHA-1 in part-number order, or B2 rejects the file.
    @Test func concurrentPartsFinishWithSha1sInPartOrder() async throws {
        DelayedPartStubURLProtocol.responder = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DelayedPartStubURLProtocol.self]
        let service = B2Service(session: URLSession(configuration: config))

        let partSize = Constants.Media.b2PartSize
        let fileSize = Constants.Media.b2LargeFileThreshold + 1024
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("b2-order-\(UUID().uuidString).mov")
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.truncate(atOffset: UInt64(fileSize))
        // Mark each part so their SHA-1s differ (the rest stays sparse).
        for part in 0..<3 {
            try handle.seek(toOffset: UInt64(Int64(part) * partSize))
            try handle.write(contentsOf: Data([UInt8(part + 1)]))
        }
        try handle.close()
        defer { try? FileManager.default.removeItem(at: fileURL) }

        // Expected SHA-1 per part, read the same way the uploader reads parts.
        var expectedSha1s: [String] = []
        let reader = try FileHandle(forReadingFrom: fileURL)
        for part in 0..<3 {
            let offset = Int64(part) * partSize
            try reader.seek(toOffset: UInt64(offset))
            let chunk = try #require(try reader.read(upToCount: Int(min(partSize, fileSize - offset))))
            expectedSha1s.append(B2Service.sha1Hash(of: chunk))
        }
        try reader.close()
        #expect(Set(expectedSha1s).count == 3)

        let finishSha1s = Locked<[String]?>(nil)
        let completionOrder = Locked<[Int]>([])

        DelayedPartStubURLProtocol.responder = { request in
            switch request.url?.path ?? "" {
            case let p where p.hasSuffix("/b2_authorize_account"):
                return authorizeResponse(for: request)
            case let p where p.hasSuffix("/b2_start_large_file"):
                return jsonResponse(for: request, status: 200, json: ["fileId": "large-order"])
            case let p where p.hasSuffix("/b2_get_upload_part_url"):
                return jsonResponse(for: request, status: 200, json: [
                    "uploadUrl": "https://pod.backblazeb2.com/part/order",
                    "authorizationToken": "part-token"
                ])
            case let p where p.contains("/part/"):
                let number = Int(request.value(forHTTPHeaderField: "X-Bz-Part-Number") ?? "") ?? -1
                // Part 1's response is delivered late (see DelayedPartStubURLProtocol),
                // so part 2, in flight alongside it, completes first.
                completionOrder.mutate { $0.append(number) }
                return jsonResponse(for: request, status: 200, json: ["partNumber": number])
            case let p where p.hasSuffix("/b2_finish_large_file"):
                finishSha1s.value = (bodyJSON(from: request) as? [String: Any])?["partSha1Array"] as? [String]
                return jsonResponse(for: request, status: 200, json: [
                    "fileId": "large-order", "fileName": "order.mov", "contentSha1": "none"
                ])
            default:
                return failure(URLError(.badURL))
            }
        }

        let fileId = try await service.uploadImage(
            fileURL: fileURL, remotePath: "order.mov", sha256: "unused", credentials: credentials
        )
        #expect(fileId == "large-order")
        #expect(completionOrder.value.first != 1, "parts did not overlap: \(completionOrder.value)")
        #expect(finishSha1s.value == expectedSha1s)
    }

    // MARK: - Remote path encoding (regression: 519c0d1)
    //
    // The two upload routes encode the file name differently and only one was
    // handled correctly, so an album containing large videos forked into two B2
    // folders — "Album Name/" and a literal "Album%20Name/":
    //
    //   • ≤ 200 MB → uploadFile, name in the X-Bz-File-Name *header*. B2 requires
    //     that header percent-encoded and decodes it back.
    //   • > 200 MB → startLargeFile, name in a JSON *body*. B2 stores body names
    //     verbatim, so an already-encoded path is stored with a literal "%20".
    //
    // The invariant that actually broke is the last test here: both routes must
    // land on the same B2 path. Note the fixtures use a name *with a space* —
    // `uploadImageRoutesLargeFilesThroughPartAPI` above uses "big.mov", which
    // cannot observe this bug.

    /// Sparse file just over the large-file threshold. APFS materializes no data.
    private func makeSparseLargeFile() throws -> URL {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("b2-encoding-\(UUID().uuidString).mov")
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.truncate(atOffset: UInt64(Constants.Media.b2LargeFileThreshold + 1024))
        try handle.close()
        return fileURL
    }

    @Test func largeFileUploadSendsRawUnencodedNameInJSONBody() async throws {
        LargeFileStubURLProtocol.reset()
        let service = B2Service(session: makeLargeFileStubSession())

        let fileURL = try makeSparseLargeFile()
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let startName = Locked<String?>(nil)

        LargeFileStubURLProtocol.responder = { request in
            switch request.url?.path ?? "" {
            case let p where p.hasSuffix("/b2_authorize_account"):
                return authorizeResponse(for: request)
            case let p where p.hasSuffix("/b2_start_large_file"):
                let body = bodyJSON(from: request) as? [String: Any]
                startName.value = body?["fileName"] as? String
                return jsonResponse(for: request, status: 200, json: ["fileId": "spaced-1"])
            case let p where p.hasSuffix("/b2_get_upload_part_url"):
                return jsonResponse(for: request, status: 200, json: [
                    "uploadUrl": "https://pod.backblazeb2.com/part/abc",
                    "authorizationToken": "part-token"
                ])
            case let p where p.contains("/part/"):
                let number = Int(request.value(forHTTPHeaderField: "X-Bz-Part-Number") ?? "") ?? -1
                return jsonResponse(for: request, status: 200, json: ["partNumber": number])
            case let p where p.hasSuffix("/b2_finish_large_file"):
                return jsonResponse(for: request, status: 200, json: [
                    "fileId": "spaced-1", "fileName": spacedRemotePath, "contentSha1": "none"
                ])
            default:
                return failure(URLError(.badURL))
            }
        }

        _ = try await service.uploadImage(
            fileURL: fileURL,
            remotePath: spacedRemotePath,
            sha256: "unused",
            credentials: credentials
        )

        #expect(startName.value == spacedRemotePath)
        #expect(startName.value?.contains("%20") == false)
    }

    @Test func singleCallUploadSendsPercentEncodedNameInHeader() async throws {
        LargeFileStubURLProtocol.reset()
        let service = B2Service(session: makeLargeFileStubSession())

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("b2-small-\(UUID().uuidString).jpg")
        try Data("small".utf8).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let headerName = Locked<String?>(nil)

        LargeFileStubURLProtocol.responder = { request in
            switch request.url?.path ?? "" {
            case let p where p.hasSuffix("/b2_authorize_account"):
                return authorizeResponse(for: request)
            case let p where p.hasSuffix("/b2_get_upload_url"):
                return jsonResponse(for: request, status: 200, json: [
                    "uploadUrl": "https://pod-upload.backblazeb2.com/upload/abc",
                    "authorizationToken": "upload-token-xyz"
                ])
            case let p where p.contains("/upload/"):
                headerName.value = request.value(forHTTPHeaderField: "X-Bz-File-Name")
                return jsonResponse(for: request, status: 200, json: [
                    "fileId": "small-1", "fileName": spacedRemotePath, "contentSha1": "none"
                ])
            default:
                return failure(URLError(.badURL))
            }
        }

        _ = try await service.uploadImage(
            fileURL: fileURL,
            remotePath: spacedRemotePath,
            sha256: "unused",
            credentials: credentials
        )

        // The header MUST be encoded — B2 rejects raw spaces there.
        #expect(headerName.value == "2026/06/12/Album%20Name/clip.mov")
        // Path separators stay literal so the album hierarchy survives.
        #expect(headerName.value?.contains("/") == true)
    }

    @Test func b2NameEncodingRoundTripsAndLeavesSeparatorsAndTildeAlone() {
        // The two tests above establish the user-visible invariant — each route
        // sends the form B2 expects, so both land in one folder. This one pins the
        // character set that makes those two agree: whatever the header route
        // encodes, B2's decode must reproduce exactly what the body route sends.
        let encoded = spacedRemotePath
            .addingPercentEncoding(withAllowedCharacters: B2Service.b2AllowedCharacters)
        let decoded = encoded?.removingPercentEncoding
        #expect(decoded == spacedRemotePath)

        // Path separators stay literal, or the album hierarchy collapses into one
        // long filename instead of a folder tree.
        #expect(encoded?.contains("/") == true)

        // "~" is B2-safe and must survive un-encoded — disambiguated filenames
        // (see 0034bda) embed it, and encoding it would fork those too.
        let tilde = "2026/06/12/Album Name/photo~a1b2c3.jpg"
        let tildeEncoded = tilde.addingPercentEncoding(withAllowedCharacters: B2Service.b2AllowedCharacters)
        #expect(tildeEncoded?.contains("~") == true)
        #expect(tildeEncoded?.removingPercentEncoding == tilde)
    }
}

// MARK: - Video Thumbnails (poster frame + probe)

@MainActor
struct VideoThumbnailTests {

    /// Renders a small H.264 QuickTime file with AVAssetWriter. Software
    /// encoding via VideoToolbox works headless, unlike CIContext rendering.
    private static func makeTestVideo(at url: URL, width: Int = 640, height: Int = 480, frameCount: Int = 12) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
        writer.startSession(atSourceTime: .zero)

        for frame in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(10))
            }
            var pixelBuffer: CVPixelBuffer?
            if let pool = adaptor.pixelBufferPool {
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
            }
            guard let buffer = pixelBuffer else {
                throw CocoaError(.fileWriteUnknown)
            }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let byteCount = CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer)
                memset(base, Int32(40 + frame * 10), byteCount)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }

        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
    }

    @Test func posterFrameAndProbeFromGeneratedVideo() async throws {
        let videoURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumivault-test-\(UUID().uuidString).mov")
        try await Self.makeTestVideo(at: videoURL)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let sha256 = "video-thumb-test-\(UUID().uuidString)"
        let service = ThumbnailService()
        defer { Task { await service.removeThumbnails(for: sha256) } }

        let probe = try await service.generateVideoThumbnail(for: videoURL, sha256: sha256)

        // 12 frames at 30 fps ≈ 0.4 s.
        #expect(probe.durationSeconds > 0.1)
        #expect(probe.durationSeconds < 2.0)
        #expect(probe.pixelWidth == 640)
        #expect(probe.pixelHeight == 480)

        let grid = await service.thumbnail(for: sha256, size: .grid)
        let list = await service.thumbnail(for: sha256, size: .list)
        #expect(grid != nil)
        #expect(list != nil)

        await service.removeThumbnails(for: sha256)
    }

    @Test func nonVideoInputThrows() async throws {
        let bogusURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("not-a-video-\(UUID().uuidString).mov")
        try Data("plain text".utf8).write(to: bogusURL)
        defer { try? FileManager.default.removeItem(at: bogusURL) }

        let service = ThumbnailService()
        await #expect(throws: Error.self) {
            _ = try await service.generateVideoThumbnail(for: bogusURL, sha256: "bogus")
        }
    }
}

// MARK: - Import-time image work (Tier 3: one decode per photo, shared CIContext)

@Suite
struct ImportImageWorkTests {

    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumivault-imagework-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A gradient JPEG with a feature, so downscaling and hashing see real content.
    private func writeJPEG(at url: URL, width: Int, height: Int) throws {
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        for x in stride(from: 0, to: width, by: 4) {
            ctx.setFillColor(CGColor(red: Double(x) / Double(width), green: 0.4, blue: 1 - Double(x) / Double(width), alpha: 1))
            ctx.fill(CGRect(x: x, y: 0, width: 4, height: height))
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 0, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: width / 4, y: height / 4, width: width / 3, height: height / 3))
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try #require(ctx.makeImage()), nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    private func decode(_ url: URL) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// RGBA bytes of `image` at its own size.
    private func pixels(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = try #require(CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return bytes
    }

    /// The 64 px list thumbnail is now downscaled from the 256 px grid one rather
    /// than decoded again from the original. Its dimensions must match what the
    /// previous ImageIO-only path produced (±1 px of rounding), and the picture
    /// must be visually the same. The grid thumbnail's path is unchanged.
    @Test(arguments: [(1000, 750), (750, 1000), (1200, 400), (300, 200), (40, 30)])
    func listThumbnailMatchesTheDirectDecodeItReplaces(width: Int, height: Int) async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceURL = dir.appendingPathComponent("src.jpg")
        try writeJPEG(at: sourceURL, width: width, height: height)

        let service = ThumbnailService(cacheRoot: dir.appendingPathComponent("Thumbnails"))
        let sha = String(repeating: "ab", count: 32)
        try await service.generateThumbnail(for: sourceURL, sha256: sha)

        // What the earlier release wrote for each size: ImageIO's own thumbnail.
        let source = try #require(CGImageSourceCreateWithURL(sourceURL as CFURL, nil))
        func direct(_ size: ThumbnailSize) throws -> CGImage {
            try #require(CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceThumbnailMaxPixelSize: size.rawValue,
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true
            ] as CFDictionary))
        }

        for size in [ThumbnailSize.grid, .list] {
            let written = try decode(await service.cacheLocation(for: sha, size: size))
            let reference = try direct(size)
            #expect(abs(written.width - reference.width) <= 1, "\(size) width \(written.width) vs \(reference.width)")
            #expect(abs(written.height - reference.height) <= 1, "\(size) height \(written.height) vs \(reference.height)")

            // Same picture: compare at the reference's size, mean channel error.
            guard written.width == reference.width, written.height == reference.height else { continue }
            let a = try pixels(written), b = try pixels(reference)
            let meanError = zip(a, b).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count)
            #expect(meanError < 8, "\(size) differs visually: mean channel error \(meanError)")
        }
    }

    /// The previous `PerceptualHash.compute`, verbatim except for its name: a fresh
    /// CIContext per call. Stored perceptual hashes in existing libraries came
    /// from this, and near-duplicate matching compares new hashes against them.
    private static func previousCompute(for url: URL) throws -> Data {
        guard let ciImage = CIImage(contentsOf: url) else { throw PerceptualHash.PerceptualHashError.unreadable }
        let context = CIContext()
        let scaled = ciImage.transformed(by: CGAffineTransform(scaleX: 9.0 / ciImage.extent.width, y: 8.0 / ciImage.extent.height))
        let grayscale = scaled.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0])
        var pixels = [UInt8](repeating: 0, count: 72)
        context.render(grayscale, toBitmap: &pixels, rowBytes: 9, bounds: CGRect(x: 0, y: 0, width: 9, height: 8),
                       format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        var bits: UInt64 = 0
        for row in 0..<8 {
            for col in 0..<8 where pixels[row * 9 + col] < pixels[row * 9 + col + 1] {
                bits |= 1 << (row * 8 + col)
            }
        }
        return Data(bytes: &bits, count: 8)
    }

    /// Sharing one CIContext must not change a single hash bit, including when
    /// hashes are computed concurrently (the pipeline and a scan can overlap).
    @Test func perceptualHashesAreIdenticalToThePreviousImplementation() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }

        var urls: [URL] = []
        for (i, dims) in [(640, 480), (480, 640), (1024, 256), (64, 64), (333, 777)].enumerated() {
            let url = dir.appendingPathComponent("p\(i).jpg")
            try writeJPEG(at: url, width: dims.0, height: dims.1)
            urls.append(url)
        }

        for url in urls {
            #expect(try PerceptualHash.compute(for: url) == (try Self.previousCompute(for: url)))
        }

        let expected = try urls.map { try Self.previousCompute(for: $0) }
        let concurrent = try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for (i, url) in urls.enumerated() {
                group.addTask { (i, try PerceptualHash.compute(for: url)) }
            }
            var result = [Data](repeating: Data(), count: urls.count)
            for try await (i, hash) in group { result[i] = hash }
            return result
        }
        #expect(concurrent == expected)
    }
}

/// The import picker's per-album badge (`AlbumSyncStatus.status`).
@MainActor
struct AlbumSyncStatusTests {
    private func isSynced(_ status: AlbumSyncStatus) -> Bool {
        if case .synced = status { return true }
        return false
    }

    private func needsUpdateCount(_ status: AlbumSyncStatus) -> Int? {
        if case .needsUpdate(let count) = status { return count }
        return nil
    }

    /// 13 photos and 4 videos, two of them byte-identical: 17 assets tracked, 16
    /// images under the title. Every asset tracked is synced, not "16 in catalog".
    @Test func everyAssetTrackedIsSyncedDespiteDuplicateSharingAnImage() {
        #expect(isSynced(.status(target: 17, imported: 17, catalogCount: 16)))
    }

    @Test func someAssetsTrackedNeedsUpdateWithTrackedCount() {
        #expect(needsUpdateCount(.status(target: 17, imported: 12, catalogCount: 16)) == 12)
    }

    /// Albums imported before asset ids were tracked: the title count decides.
    @Test func untrackedAlbumFallsBackToTitleCount() {
        #expect(isSynced(.status(target: 17, imported: 0, catalogCount: 17)))
        #expect(needsUpdateCount(.status(target: 17, imported: 0, catalogCount: 16)) == 16)
        if case .notSynced = AlbumSyncStatus.status(target: 17, imported: 0, catalogCount: nil) {} else {
            Issue.record("an album absent from the catalog is not synced")
        }
    }
}

import Foundation
import CryptoKit

actor B2Service {
    private var authorization: B2Authorization?
    private var uploadURL: B2UploadURL?
    /// Upload URLs not currently in use by `uploadImage`. B2 lets one upload URL
    /// serve many uploads (until it fails or expires) but only one at a time, so
    /// each concurrent upload checks one out and returns it on success. Fetching
    /// a fresh URL per file cost an extra round-trip on every upload.
    private var idleUploadURLs: [B2UploadURL] = []
    private static let maxIdleUploadURLs = 8
    private let session: URLSession

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 90
            config.timeoutIntervalForResource = 300
            self.session = URLSession(configuration: config)
        }
    }

    // MARK: - Authorize

    func authorize(credentials: B2Credentials) async throws {
        let url = URL(string: "https://api.backblazeb2.com/b2api/v2/b2_authorize_account")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        let credentialString = "\(credentials.applicationKeyId):\(credentials.applicationKey)"
        let base64 = Data(credentialString.utf8).base64EncodedString()
        request.setValue("Basic \(base64)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        try Self.checkResponse(response, data: data)

        authorization = try await MainActor.run {
            try JSONDecoder().decode(B2Authorization.self, from: data)
        }
    }

    // MARK: - Get Upload URL

    func getUploadURL(bucketId: String) async throws {
        uploadURL = try await fetchUploadURL(bucketId: bucketId)
    }

    private func fetchUploadURL(bucketId: String) async throws -> B2UploadURL {
        guard let auth = authorization else { throw B2Error.notAuthorized }

        let url = URL(string: "\(auth.apiURL)/b2api/v2/b2_get_upload_url")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(auth.authorizationToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let bodyDict = ["bucketId": bucketId]
        request.httpBody = try await MainActor.run {
            try JSONEncoder().encode(bodyDict)
        }

        let (data, response) = try await session.data(for: request)
        try Self.checkResponse(response, data: data)

        return try await MainActor.run {
            try JSONDecoder().decode(B2UploadURL.self, from: data)
        }
    }

    /// An idle upload URL, or a fresh one when none is idle.
    private func checkOutUploadURL(bucketId: String) async throws -> B2UploadURL {
        if let idle = idleUploadURLs.popLast() { return idle }
        return try await fetchUploadURL(bucketId: bucketId)
    }

    /// Return a URL that just completed an upload. A URL whose upload failed is
    /// never returned — B2 says to get a new one after any failure.
    private func checkIn(_ upload: B2UploadURL) {
        if idleUploadURLs.count < Self.maxIdleUploadURLs {
            idleUploadURLs.append(upload)
        }
    }

    // MARK: - Upload File

    func uploadFile(
        fileData: Data,
        fileName: String,
        sha1: String,
        contentType: String = "b2/x-auto"
    ) async throws -> B2FileResponse {
        guard let upload = uploadURL else { throw B2Error.noUploadURL }

        // Clear immediately — URL is single-use regardless of outcome.
        // On failure, reusing a stale URL would cause all subsequent uploads to fail.
        uploadURL = nil

        let url = URL(string: upload.uploadUrl)!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(upload.authorizationToken, forHTTPHeaderField: "Authorization")
        request.setValue(fileName, forHTTPHeaderField: "X-Bz-File-Name")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(sha1, forHTTPHeaderField: "X-Bz-Content-Sha1")
        request.setValue(String(fileData.count), forHTTPHeaderField: "Content-Length")
        request.httpBody = fileData

        let (data, response) = try await session.data(for: request)
        try Self.checkResponse(response, data: data)

        return try await MainActor.run {
            try JSONDecoder().decode(B2FileResponse.self, from: data)
        }
    }

    /// Streaming variant of `uploadFile` — the body is read from disk by URLSession
    /// instead of being buffered in memory. Used for whole-file uploads under the
    /// large-file threshold.
    func uploadFile(
        fromFileAt fileURL: URL,
        fileName: String,
        sha1: String,
        contentLength: Int64,
        contentType: String = "b2/x-auto"
    ) async throws -> B2FileResponse {
        guard let upload = uploadURL else { throw B2Error.noUploadURL }

        // Single-use, same as the in-memory path.
        uploadURL = nil

        return try await uploadFile(
            fromFileAt: fileURL, fileName: fileName, sha1: sha1,
            contentLength: contentLength, contentType: contentType, using: upload
        )
    }

    private func uploadFile(
        fromFileAt fileURL: URL,
        fileName: String,
        sha1: String,
        contentLength: Int64,
        contentType: String = "b2/x-auto",
        using upload: B2UploadURL
    ) async throws -> B2FileResponse {
        let url = URL(string: upload.uploadUrl)!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(upload.authorizationToken, forHTTPHeaderField: "Authorization")
        request.setValue(fileName, forHTTPHeaderField: "X-Bz-File-Name")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(sha1, forHTTPHeaderField: "X-Bz-Content-Sha1")
        request.setValue(String(contentLength), forHTTPHeaderField: "Content-Length")

        let (data, response) = try await session.upload(for: request, fromFile: fileURL)
        try Self.checkResponse(response, data: data)

        return try await MainActor.run {
            try JSONDecoder().decode(B2FileResponse.self, from: data)
        }
    }

    // MARK: - Large File Upload

    // b2_start_large_file → N × (b2_get_upload_part_url + b2_upload_part) →
    // b2_finish_large_file, with b2_cancel_large_file on failure. Required above
    // the single-call API's 5 GB cap; recommended above 200 MB.

    func startLargeFile(
        fileName: String,
        bucketId: String,
        contentType: String = "b2/x-auto"
    ) async throws -> String {
        guard let auth = authorization else { throw B2Error.notAuthorized }

        let url = URL(string: "\(auth.apiURL)/b2api/v2/b2_start_large_file")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(auth.authorizationToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "bucketId": bucketId,
            "fileName": fileName,
            "contentType": contentType
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        try Self.checkResponse(response, data: data)

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let fileId = json?["fileId"] as? String else { throw B2Error.invalidResponse }
        return fileId
    }

    func getUploadPartURL(fileId: String) async throws -> B2UploadURL {
        guard let auth = authorization else { throw B2Error.notAuthorized }

        let url = URL(string: "\(auth.apiURL)/b2api/v2/b2_get_upload_part_url")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(auth.authorizationToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["fileId": fileId])

        let (data, response) = try await session.data(for: request)
        try Self.checkResponse(response, data: data)

        return try await MainActor.run {
            try JSONDecoder().decode(B2UploadURL.self, from: data)
        }
    }

    func uploadPart(
        partNumber: Int,
        data partData: Data,
        sha1: String,
        to partURL: B2UploadURL
    ) async throws {
        let url = URL(string: partURL.uploadUrl)!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(partURL.authorizationToken, forHTTPHeaderField: "Authorization")
        request.setValue(String(partNumber), forHTTPHeaderField: "X-Bz-Part-Number")
        request.setValue(sha1, forHTTPHeaderField: "X-Bz-Content-Sha1")
        request.setValue(String(partData.count), forHTTPHeaderField: "Content-Length")
        request.httpBody = partData

        let (data, response) = try await session.data(for: request)
        try Self.checkResponse(response, data: data)
    }

    func finishLargeFile(fileId: String, partSha1Array: [String]) async throws -> String {
        guard let auth = authorization else { throw B2Error.notAuthorized }

        let url = URL(string: "\(auth.apiURL)/b2api/v2/b2_finish_large_file")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(auth.authorizationToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["fileId": fileId, "partSha1Array": partSha1Array]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        try Self.checkResponse(response, data: data)

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let finishedId = json?["fileId"] as? String else { throw B2Error.invalidResponse }
        return finishedId
    }

    /// Best-effort — called on failure/cancellation so unfinished large files don't
    /// accumulate (and bill) in the bucket.
    func cancelLargeFile(fileId: String) async {
        guard let auth = authorization else { return }

        let url = URL(string: "\(auth.apiURL)/b2api/v2/b2_cancel_large_file")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(auth.authorizationToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["fileId": fileId])

        _ = try? await session.data(for: request)
    }

    /// Parts in flight per large file. Each holds one `b2PartSize` buffer.
    nonisolated static let largeFilePartConcurrency = 2

    /// Read part `part` (1-based) of `fileURL`. Its own handle, so parts can be
    /// read concurrently; its own autorelease pool, so the buffer is not kept
    /// alive past the part's upload.
    nonisolated private static func readPart(_ part: Int, of fileURL: URL, fileSize: Int64, partSize: Int64) throws -> Data {
        try autoreleasepool {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            let offset = Int64(part - 1) * partSize
            try handle.seek(toOffset: UInt64(offset))
            let expected = Int(Swift.min(partSize, fileSize - offset))
            guard let chunk = try handle.read(upToCount: expected), chunk.count == expected else {
                throw B2Error.fileChangedDuringUpload
            }
            return chunk
        }
    }

    private func uploadPartWithRetry(
        _ part: Int,
        data: Data,
        sha1: String,
        largeFileId: String,
        credentials: B2Credentials,
        onAttempt: (@Sendable (Int) -> Void)?
    ) async throws {
        try await withRetry(credentials: credentials, onAttempt: onAttempt) {
            if self.authorization == nil {
                try await self.authorize(credentials: credentials)
            }
            // Part URLs are cheap and can go stale — fetch fresh per attempt.
            let partURL = try await self.getUploadPartURL(fileId: largeFileId)
            try await self.uploadPart(partNumber: part, data: data, sha1: sha1, to: partURL)
        }
    }

    private func uploadLargeFile(
        fileURL: URL,
        remotePath: String,
        fileSize: Int64,
        credentials: B2Credentials,
        onAttempt: (@Sendable (Int) -> Void)?,
        onPartProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> String {
        let partSize = Constants.Media.b2PartSize
        let partCount = Int((fileSize + partSize - 1) / partSize)

        let b2FileId = try await withRetry(credentials: credentials, onAttempt: onAttempt) {
            if self.authorization == nil {
                try await self.authorize(credentials: credentials)
            }
            // b2_start_large_file takes the file name in the JSON body, which B2
            // stores verbatim — it must be the RAW name, not percent-encoded.
            // (Only the X-Bz-File-Name *header* on the single-call upload path is
            // percent-encoded, and B2 decodes that back.) Passing an encoded path
            // here stores a literal "%20" and forks the album into a second folder.
            return try await self.startLargeFile(fileName: remotePath, bucketId: credentials.bucketId)
        }

        do {
            // Parts upload concurrently (B2 assembles them by part number), each
            // with its own part URL. Bounded so a multi-GB video holds at most
            // `largeFilePartConcurrency` part buffers at once.
            let partSha1s = try await withThrowingTaskGroup(of: (part: Int, sha1: String).self) { group in
                var sha1s = [String](repeating: "", count: partCount)
                var nextPart = 1
                var completed = 0

                func addNextPart() {
                    let part = nextPart
                    nextPart += 1
                    group.addTask {
                        try Task.checkCancellation()
                        let chunk = try Self.readPart(part, of: fileURL, fileSize: fileSize, partSize: partSize)
                        let sha1 = Self.sha1Hash(of: chunk)
                        try await self.uploadPartWithRetry(
                            part, data: chunk, sha1: sha1, largeFileId: b2FileId,
                            credentials: credentials, onAttempt: onAttempt
                        )
                        return (part, sha1)
                    }
                }

                for _ in 0..<Swift.min(Self.largeFilePartConcurrency, partCount) { addNextPart() }
                while let finished = try await group.next() {
                    sha1s[finished.part - 1] = finished.sha1
                    completed += 1
                    onPartProgress?(completed, partCount)
                    if nextPart <= partCount { addNextPart() }
                }
                return sha1s
            }

            let sha1Array = partSha1s
            return try await withRetry(credentials: credentials, onAttempt: onAttempt) {
                if self.authorization == nil {
                    try await self.authorize(credentials: credentials)
                }
                return try await self.finishLargeFile(fileId: b2FileId, partSha1Array: sha1Array)
            }
        } catch {
            // Detached so the cleanup request still reaches B2 when the failure
            // is this task being cancelled — a cancelled task's own URLSession
            // calls fail immediately, which would leave the unfinished large
            // file accumulating (and billing) in the bucket.
            Task.detached { [self] in
                await self.cancelLargeFile(fileId: b2FileId)
            }
            throw error
        }
    }

    // MARK: - Check File Exists

    func fileExists(
        fileName: String,
        bucketId: String,
        credentials: B2Credentials
    ) async throws -> Bool {
        try await fileAtPath(fileName: fileName, bucketId: bucketId, credentials: credentials) != nil
    }

    /// The latest version at exactly this name, if any — retried and
    /// re-authorized like every per-file call (an import makes one per photo, and
    /// a token can expire mid-import).
    func fileAtPath(
        fileName: String,
        bucketId: String,
        credentials: B2Credentials
    ) async throws -> B2FileListing? {
        try await withRetry(credentials: credentials) {
            if self.authorization == nil {
                try await self.authorize(credentials: credentials)
            }

            guard let auth = self.authorization else { throw B2Error.notAuthorized }

            let url = URL(string: "\(auth.apiURL)/b2api/v2/b2_list_file_names")!
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue(auth.authorizationToken, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            // Names list in order, and the exact name sorts before every longer
            // one with it as a prefix: if it exists, it is the first.
            let body: [String: Any] = [
                "bucketId": bucketId,
                "prefix": fileName,
                "maxFileCount": 1
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            let (data, response) = try await self.session.data(for: request)
            try Self.checkResponse(response, data: data)

            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let files = json?["files"] as? [[String: Any]] ?? []
            return files.lazy.compactMap { file -> B2FileListing? in
                guard let fileId = file["fileId"] as? String,
                      let name = file["fileName"] as? String, name == fileName,
                      let contentLength = file["contentLength"] as? Int64 else { return nil }
                return B2FileListing(fileId: fileId, fileName: name, contentLength: contentLength)
            }.first
        }
    }

    /// Whether a file version with this id exists (b2_get_file_info). The name
    /// listing shows only each name's latest version, so an id missing from it
    /// may still be a live older version.
    func fileIdExists(fileId: String, credentials: B2Credentials) async throws -> Bool {
        try await withRetry(credentials: credentials) {
            if self.authorization == nil {
                try await self.authorize(credentials: credentials)
            }
            guard let auth = self.authorization else { throw B2Error.notAuthorized }

            let url = URL(string: "\(auth.apiURL)/b2api/v2/b2_get_file_info")!
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue(auth.authorizationToken, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["fileId": fileId])

            let (data, response) = try await self.session.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode == 404 || http.statusCode == 400 {
                // Gone only when B2 says so; any other bad request is "could not
                // tell" (thrown), never taken as a missing file to re-upload.
                let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? String
                if http.statusCode == 404 || ["not_found", "file_not_present", "no_such_file"].contains(code ?? "") {
                    return false
                }
            }
            try Self.checkResponse(response, data: data)
            return true
        }
    }

    // MARK: - List All Files

    func listAllFiles(
        bucketId: String,
        credentials: B2Credentials,
        prefix: String? = nil
    ) async throws -> [B2FileListing] {
        if authorization == nil {
            try await authorize(credentials: credentials)
        }

        guard let auth = authorization else { throw B2Error.notAuthorized }

        var allFiles: [B2FileListing] = []
        var nextFileName: String? = nil

        repeat {
            let url = URL(string: "\(auth.apiURL)/b2api/v2/b2_list_file_names")!
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue(auth.authorizationToken, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            var body: [String: Any] = [
                "bucketId": bucketId,
                "maxFileCount": 10000
            ]
            if let prefix { body["prefix"] = prefix }
            if let next = nextFileName { body["startFileName"] = next }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            let (data, response) = try await session.data(for: request)
            try Self.checkResponse(response, data: data)

            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let files = json?["files"] as? [[String: Any]] ?? []

            for file in files {
                guard let fileId = file["fileId"] as? String,
                      let fileName = file["fileName"] as? String,
                      let contentLength = file["contentLength"] as? Int64 else { continue }
                allFiles.append(B2FileListing(fileId: fileId, fileName: fileName, contentLength: contentLength))
            }

            nextFileName = json?["nextFileName"] as? String
        } while nextFileName != nil

        return allFiles
    }

    // MARK: - Download File

    func downloadFile(
        fileId: String,
        credentials: B2Credentials
    ) async throws -> Data {
        if authorization == nil {
            try await authorize(credentials: credentials)
        }

        guard let auth = authorization else { throw B2Error.notAuthorized }

        let url = URL(string: "\(auth.downloadURL)/b2api/v2/b2_download_file_by_id?fileId=\(fileId)")!
        var request = URLRequest(url: url)
        request.setValue(auth.authorizationToken, forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        try Self.checkResponse(response, data: data)
        return data
    }

    func downloadFile(
        fileName: String,
        bucketId: String,
        credentials: B2Credentials
    ) async throws -> Data {
        if authorization == nil {
            try await authorize(credentials: credentials)
        }

        guard let auth = authorization else { throw B2Error.notAuthorized }

        let encodedName = fileName.addingPercentEncoding(withAllowedCharacters: Self.b2AllowedCharacters) ?? fileName
        let url = URL(string: "\(auth.downloadURL)/file/\(credentials.bucketName)/\(encodedName)")!
        var request = URLRequest(url: url)
        request.setValue(auth.authorizationToken, forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        try Self.checkResponse(response, data: data)
        return data
    }

    // MARK: - Delete File

    func deleteFile(
        fileId: String,
        fileName: String,
        credentials: B2Credentials
    ) async throws {
        if authorization == nil {
            try await authorize(credentials: credentials)
        }

        guard let auth = authorization else { throw B2Error.notAuthorized }

        let url = URL(string: "\(auth.apiURL)/b2api/v2/b2_delete_file_version")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(auth.authorizationToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: String] = ["fileId": fileId, "fileName": fileName]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (deleteData, response) = try await session.data(for: request)
        try Self.checkResponse(response, data: deleteData)
    }

    // MARK: - High-Level Upload

    func uploadImage(
        fileURL: URL,
        remotePath: String,
        sha256: String,
        credentials: B2Credentials,
        onAttempt: (@Sendable (Int) -> Void)? = nil,
        onPartProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> String {
        let encodedPath = remotePath.addingPercentEncoding(withAllowedCharacters: Self.b2AllowedCharacters) ?? remotePath

        // Streamed from disk in both paths — a multi-GB video must never be
        // buffered whole in memory. SHA-1 is likewise computed incrementally,
        // and only for the single-call path: large files send a SHA-1 per part,
        // so hashing the whole file first was a wasted full read of every video.
        let fileSize: Int64
        let sha1: String?
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            guard let size = (attributes[.size] as? NSNumber)?.int64Value else {
                throw CocoaError(.fileReadUnknown)
            }
            fileSize = size
            if size > Constants.Media.b2LargeFileThreshold {
                sha1 = nil
            } else {
                // Off the actor: concurrent uploads share this actor, and hashing
                // on it would serialize them behind each other's file reads.
                sha1 = try await Task.detached(priority: .userInitiated) {
                    try Self.sha1Hash(ofFileAt: fileURL)
                }.value
            }
        } catch {
            throw B2UploadError(
                fileName: fileURL.lastPathComponent,
                remotePath: remotePath,
                reason: "Could not read file from disk: \(error.localizedDescription)"
            )
        }

        do {
            guard let sha1 else {
                return try await uploadLargeFile(
                    fileURL: fileURL,
                    remotePath: remotePath,
                    fileSize: fileSize,
                    credentials: credentials,
                    onAttempt: onAttempt,
                    onPartProgress: onPartProgress
                )
            }
            return try await withRetry(credentials: credentials, onAttempt: onAttempt) {
                if self.authorization == nil {
                    try await self.authorize(credentials: credentials)
                }
                let upload = try await self.checkOutUploadURL(bucketId: credentials.bucketId)
                let result = try await self.uploadFile(
                    fromFileAt: fileURL,
                    fileName: encodedPath,
                    sha1: sha1,
                    contentLength: fileSize,
                    using: upload
                )
                self.checkIn(upload)
                return result.fileId
            }
        } catch {
            throw B2UploadError(
                fileName: fileURL.lastPathComponent,
                remotePath: remotePath,
                reason: Self.userFacingDescription(for: error)
            )
        }
    }

    // MARK: - Retry

    private func withRetry<T>(
        maxAttempts: Int = 5,
        credentials: B2Credentials,
        onAttempt: (@Sendable (Int) -> Void)? = nil,
        operation: () async throws -> T
    ) async throws -> T {
        var lastError: Error?

        for attempt in 0..<maxAttempts {
            if attempt > 0 {
                // Exponential backoff: 1s, 2s, 4s, 8s
                let delay = UInt64(min(pow(2.0, Double(attempt - 1)), 8)) * 1_000_000_000
                try await Task.sleep(nanoseconds: delay)
                onAttempt?(attempt)
            }

            do {
                let result = try await operation()
                if attempt > 0 { onAttempt?(0) }  // signal recovery
                return result
            } catch let error as B2Error where error.isRetryable {
                lastError = error
                // Invalidate stale state so next attempt re-authorizes and gets a fresh upload URL
                authorization = nil
                uploadURL = nil
                idleUploadURLs.removeAll()
                try? await authorize(credentials: credentials)
            } catch let error as URLError where error.isTransient {
                lastError = error
                // Network-level failure — upload URL is likely stale, force refresh on next attempt
                authorization = nil
                uploadURL = nil
                idleUploadURLs.removeAll()
                try? await authorize(credentials: credentials)
            }
        }

        throw lastError!
    }

    // MARK: - Helpers

    /// B2-specific percent encoding for file names in headers and URLs.
    /// Only these characters are left unencoded: A-Z a-z 0-9 - . _ ~ / !
    nonisolated static let b2AllowedCharacters: CharacterSet = {
        var cs = CharacterSet()
        cs.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        cs.insert(charactersIn: "-._~/!")
        return cs
    }()

    nonisolated static func sha1Hash(of data: Data) -> String {
        let digest = Insecure.SHA1.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Incremental SHA-1 over a file on disk — constant memory regardless of size.
    /// The per-chunk autorelease pool is what makes that true: chunks come back
    /// autoreleased, and without it the whole file stayed resident until return.
    nonisolated static func sha1Hash(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func checkResponse(_ response: URLResponse, data: Data? = nil) throws {
        guard let http = response as? HTTPURLResponse else {
            throw B2Error.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            var message: String?
            if let data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                message = json["message"] as? String ?? json["code"] as? String
            }
            throw B2Error.httpError(statusCode: http.statusCode, message: message)
        }
    }

    // MARK: - User-Facing Descriptions

    nonisolated static func userFacingDescription(for error: Error) -> String {
        switch error {
        case let urlError as URLError:
            switch urlError.code {
            case .timedOut:
                "The upload timed out. The file may be too large for the current connection speed."
            case .networkConnectionLost:
                "The network connection was lost during upload."
            case .notConnectedToInternet:
                "No internet connection. Check your network and try again."
            case .cannotConnectToHost:
                "Could not connect to Backblaze B2. The service may be temporarily unavailable."
            case .dnsLookupFailed:
                "DNS lookup failed. Check your internet connection."
            default:
                "Network error: \(urlError.localizedDescription)"
            }
        case let b2Error as B2Error:
            b2Error.errorDescription ?? b2Error.localizedDescription
        default:
            error.localizedDescription
        }
    }

    // MARK: - Errors

    enum B2Error: Error, LocalizedError, Sendable {
        case notAuthorized
        case noUploadURL
        case invalidResponse
        case fileChangedDuringUpload
        case httpError(statusCode: Int, message: String?)

        var isRetryable: Bool {
            switch self {
            case .httpError(let statusCode, _):
                // 401: expired token, 408: timeout, 429: rate limit, 5xx: server errors
                statusCode == 401 || statusCode == 408 || statusCode == 429
                    || (500...599).contains(statusCode)
            case .invalidResponse:
                true
            default:
                false
            }
        }

        var errorDescription: String? {
            switch self {
            case .notAuthorized:
                "B2 authorization failed. Check your Application Key ID and Application Key in Settings."
            case .noUploadURL:
                "Failed to obtain B2 upload URL. Try again or check your bucket configuration."
            case .invalidResponse:
                "Received an invalid response from B2. Check your network connection."
            case .fileChangedDuringUpload:
                "The file changed on disk during upload. Try the upload again."
            case .httpError(let statusCode, let message):
                switch statusCode {
                case 401:
                    "B2 authentication failed (401). Verify your Application Key ID and Application Key are correct."
                case 403:
                    "B2 access denied (403). Your application key may not have permission for this bucket."
                case 404:
                    "B2 bucket not found (404). Verify the Bucket ID in Settings."
                case 408:
                    "B2 request timed out (408). Try again in a moment."
                case 429:
                    "B2 rate limited (429). Too many requests — try again shortly."
                case 500...599:
                    "B2 server error (\(statusCode)). Backblaze may be experiencing issues. Try again later."
                default:
                    "B2 error \(statusCode)\(message.map { ": \($0)" } ?? ""). Check your B2 settings and try again."
                }
            }
        }
    }

    /// Error surfaced to the user when an upload fails after all retries.
    /// Includes the file name and a plain-language reason.
    struct B2UploadError: Error, LocalizedError, Sendable {
        let fileName: String
        let remotePath: String
        let reason: String

        var errorDescription: String? {
            "Upload failed for \"\(fileName)\": \(reason)"
        }
    }
}

extension URLError {
    var isTransient: Bool {
        switch code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet,
             .cannotConnectToHost, .dnsLookupFailed:
            true
        default:
            false
        }
    }
}

import Foundation
import CryptoKit

actor HasherService {
    private static let bufferSize = 1024 * 1024 // 1 MB chunks

    func sha256(of url: URL) throws -> String {
        try sha256AndSize(of: url).hash
    }

    func sha256AndSize(of url: URL) throws -> (hash: String, size: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { handle.closeFile() }

        var hasher = SHA256()
        var totalSize: Int64 = 0

        // Each chunk comes back autoreleased, and a synchronous loop on an actor
        // never returns to a point where the pool drains — so without an explicit
        // pool per chunk, hashing a file kept the whole file resident until the
        // loop ended (measured: 1 GB peak for a 1 GB file, 8 MB with the pool).
        while try Self.readChunk(from: handle, into: &hasher, size: &totalSize) {}

        let digest = hasher.finalize()
        let hash = digest.map { String(format: "%02x", $0) }.joined()
        return (hash, totalSize)
    }

    /// Hash one chunk inside its own autorelease pool. Returns false at EOF.
    private static func readChunk(from handle: FileHandle, into hasher: inout SHA256, size: inout Int64) throws -> Bool {
        try autoreleasepool {
            guard let chunk = try handle.read(upToCount: bufferSize), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            size += Int64(chunk.count)
            return true
        }
    }
}

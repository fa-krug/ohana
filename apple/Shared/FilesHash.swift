import CryptoKit
import Foundation

/// SHA-256 of a file, read in pieces.
nonisolated enum FilesHash {
    static let chunkSize = 1 << 20

    /// The hash in lowercase hex, and how many bytes were read. Stops when the task is cancelled.
    static func sha256(of file: URL) throws -> (hash: String, size: Int64) {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size: Int64 = 0
        // The pool: a large file's pieces would otherwise pile up until the end.
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { return false }
            hasher.update(data: data)
            size += Int64(data.count)
            return true
        }) {}
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), size)
    }
}

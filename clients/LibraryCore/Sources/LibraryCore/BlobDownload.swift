import Foundation

/// A partial file is local to a library and an immutable blob ID. It is never
/// registered as a download, or visible as media, until the full digest matches.
extension SyncClient {
    private static let downloads = WorkspaceSyncGate()
    private static let downloadWindow: Int64 = 4 * 1024 * 1024
    private static let maxBlobBytes: Int64 = 50_000_000

    @discardableResult
    public func downloadBlob(id: String, path: String, expectedHash: String?, expectedSize: Int64?,
                             mime: String, store: DocumentStore,
                             progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> LibraryAsset {
        guard UUID(uuidString: id) != nil, path.hasPrefix("media/"), !path.contains("\\"),
              !path.split(separator: "/").contains("..") else { throw TransferError.invalidPath }
        if let expectedSize, !(0...Self.maxBlobBytes).contains(expectedSize) { throw TransferError.tooLarge }
        let target = try store.resolveAttachment(path: path)
        let key = store.synchronizationKey + "/" + id.lowercased()
        return try await Self.downloads.withPermit(key: key) {
            if let saved = try store.transfer(blobId: id), saved.state == "complete",
               expectedHash == nil || expectedHash == saved.asset.sha256,
               expectedSize == nil || expectedSize == saved.asset.size,
               let url = try? store.resolveAttachment(path: saved.asset.path),
               (try? DocumentStore.catalogFileHash(url)) == saved.asset.sha256 {
                return saved.asset
            }
            let part = try store.resolveAttachment(path: ".downloads/\(id).part")
            guard part.deletingLastPathComponent().lastPathComponent == ".downloads",
                  part.lastPathComponent == "\(id).part", part != target else { throw TransferError.invalidPath }
            let fm = FileManager.default
            try fm.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: part.path) {
                try Data().write(to: part, options: .withoutOverwriting)
            }
            let file = try FileHandle(forUpdating: part)
            var closed = false
            defer { if !closed { try? file.close() } }
            let length = try file.seekToEnd()
            guard let bytes = Int64(exactly: length) else { throw TransferError.tooLarge }
            var offset = bytes
            if offset >= (expectedSize ?? Self.maxBlobBytes) {
                try file.truncate(atOffset: 0)
                offset = 0
            }
            var total = expectedSize
            var digest = expectedHash?.lowercased()
            var descriptor: BlobDescriptor?
            var resumed = offset > 0
            while true {
                try Task.checkCancellation()
                var request = try self.request(path: "/api/v1/blobs/\(id)", method: "GET", auth: true)
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                let end = min(offset + Self.downloadWindow, Self.maxBlobBytes) - 1
                request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
                if let digest, offset > 0 { request.setValue("\"\(digest)\"", forHTTPHeaderField: "If-Range") }
                let data: Data, response: HTTPURLResponse
                do {
                    (data, response) = try await self.perform(request, retry: true)
                } catch let failure as SyncFailure where failure.statusCode == 416 && resumed {
                    // A complete but unpublished or stale partial. Restart at most once.
                    try file.truncate(atOffset: 0)
                    offset = 0; resumed = false
                    continue
                }
                let header = response.value(forHTTPHeaderField: "X-Content-SHA256")
                    ?? response.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                guard let hash = (digest ?? header)?.lowercased(), hash.count == 64, hash.allSatisfy(\.isHexDigit),
                      header == nil || header?.lowercased() == hash else {
                    try file.truncate(atOffset: 0)
                    throw TransferError.hashMismatch
                }
                digest = hash
                // Older servers only supply the digest and range. A server that
                // supplies a descriptor must keep the same identity across ranges.
                if let encoded = response.value(forHTTPHeaderField: "X-TokenLibrary-Blob") {
                    let ref = try BlobDescriptor.response(encoded, library: self.libraryId, blob: id, hash: hash)
                    guard ref.size <= Self.maxBlobBytes, total == nil || ref.size == total,
                          descriptor == nil || descriptor == ref else { throw SyncFailure.invalidResponse }
                    descriptor = ref
                    total = ref.size
                } else if descriptor != nil { throw SyncFailure.invalidResponse }
                if response.statusCode == 206 {
                    guard let range = response.value(forHTTPHeaderField: "Content-Range"),
                          let count = Int64(range.split(separator: "/").last ?? ""),
                          count > offset, count <= Self.maxBlobBytes,
                          total == nil || count == total, !data.isEmpty,
                          range == "bytes \(offset)-\(min(end, count - 1))/\(count)",
                          Int64(data.count) == min(end + 1, count) - offset else {
                        try file.truncate(atOffset: 0)
                        throw SyncFailure.invalidResponse
                    }
                    total = count
                } else if response.statusCode == 200 {
                    // Old servers or proxies may ignore Range and send a full response.
                    guard data.count <= Self.maxBlobBytes else { throw TransferError.tooLarge }
                    guard total == nil || total == Int64(data.count) else { throw TransferError.hashMismatch }
                    try file.truncate(atOffset: 0)
                    offset = 0; total = Int64(data.count); resumed = false
                } else { throw SyncFailure.invalidResponse }

                try Task.checkCancellation()
                try file.write(contentsOf: data)
                offset += Int64(data.count)
                guard let total else { throw SyncFailure.invalidResponse }
                progress?(offset, total)
                if offset < total { continue }
                // Verify exactly once, including any prefix from an earlier connection.
                guard try DocumentStore.catalogFileHash(part) == hash else {
                    try file.truncate(atOffset: 0)
                    guard resumed else { throw TransferError.hashMismatch }
                    offset = 0; resumed = false
                    continue
                }
                try Task.checkCancellation()
                try file.close()
                closed = true
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if rename(part.path, target.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                let asset = LibraryAsset(blobId: id, path: path, sha256: hash, size: total, mime: descriptor?.mime ?? mime)
                try store.updateTransfer(asset, uploadId: nil, state: "complete")
                return asset
            }
        }
    }
}

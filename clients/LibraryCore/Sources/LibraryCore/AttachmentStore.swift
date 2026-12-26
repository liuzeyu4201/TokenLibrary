import Foundation
import GRDB
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct BlobTransfer: Sendable {
    public let asset: LibraryAsset
    public let uploadId: String?
    public let state: String
}

extension DocumentStore {
    public func importAttachment(data: Data, fileName: String, mime: String) throws -> LibraryAsset {
        guard data.count <= 50_000_000 else { throw TransferError.tooLarge }
        let id = UUID().uuidString.lowercased()
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(12)
        let path = "media/" + id + (ext.isEmpty ? "" : "." + ext)
        let asset = LibraryAsset(blobId: id, path: path, sha256: BlobIntegrity.sha256(data), size: Int64(data.count), mime: mime)
        try writeVerifiedAttachment(data: data, asset: asset, state: "local")
        return asset
    }

    public func resolveAttachment(path: String) throws -> URL {
        let url: URL
        if path.hasPrefix("library-asset://"), let id = URL(string: path)?.host {
            guard let found = try assetURL(id: id) else { throw TransferError.missingFile }; return found
        } else if path.hasPrefix("/") { url = URL(fileURLWithPath: path) }
        else { url = root.appendingPathComponent(path) }
        let normalized = try canonicalAttachmentURL(url)
        let prefix = try canonicalAttachmentURL(root).path + "/"
        guard normalized.path.hasPrefix(prefix), normalized.path != prefix else { throw TransferError.invalidPath }
        // An ordinary Markdown attachment may never resolve to the private
        // journal, even through a symlink on a case-insensitive volume.
        let top = normalized.path.dropFirst(prefix.count).split(separator: "/").first
        guard top?.lowercased() != "private" else { throw TransferError.invalidPath }
        return normalized
    }

    // Foundation can prefer /tmp for an existing /private/tmp directory but
    // keep /private/tmp for a child that does not exist yet. Resolve the nearest
    // existing ancestor first, then append missing components without asking
    // Foundation to normalize a partially nonexistent path again.
    private func canonicalAttachmentURL(_ url: URL) throws -> URL {
        var candidate = url.standardizedFileURL
        var missing: [String] = []
        while true {
            // Capture errno immediately. Foundation may perform additional
            // filesystem work when releasing the temporary path buffer.
            let (resolved, failure) = candidate.withUnsafeFileSystemRepresentation { path -> (UnsafeMutablePointer<CChar>?, Int32) in
                guard let path else { return (nil, EINVAL) }
                let resolved = realpath(path, nil)
                let failure = errno
                return (resolved, failure)
            }
            if let resolved {
                defer { free(resolved) }
                var result = URL(fileURLWithPath: String(cString: resolved)).standardizedFileURL
                for component in missing.reversed() { result.appendPathComponent(component) }
                return result
            }
            if failure == EINTR { continue }
            var attributes = stat()
            let entryExists = candidate.withUnsafeFileSystemRepresentation { path in
                path.map { lstat($0, &attributes) == 0 } ?? false
            }
            // A dangling link is an existing entry whose destination could not
            // be resolved; never treat it as a safe new directory. Permission
            // failures, loops and non-directory ancestors also remain errors.
            guard !entryExists, failure == ENOENT else { throw TransferError.invalidPath }
            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else { throw TransferError.invalidPath }
            missing.append(candidate.lastPathComponent)
            candidate = parent
        }
    }

    public func assetURL(id: String) throws -> URL? {
        guard UUID(uuidString: id) != nil else { throw TransferError.invalidPath }
        guard let transfer = try transfer(blobId: id) else { return nil }
        return try resolveAttachment(path: transfer.asset.path)
    }

    public func transfer(blobId: String) throws -> BlobTransfer? {
        try db.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM blob_transfers WHERE blob_id=?", arguments: [blobId]) else { return nil }
            return BlobTransfer(asset: LibraryAsset(blobId: row["blob_id"], path: row["local_path"], sha256: row["sha256"], size: row["size"], mime: row["mime"]), uploadId: row["upload_id"], state: row["state"])
        }
    }

    public func registerAttachment(path: String, mime: String) throws -> LibraryAsset {
        let url = try resolveAttachment(path: path)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { throw TransferError.missingFile }
        guard size <= 50_000_000 else { throw TransferError.tooLarge }
        let hash = try Self.catalogFileHash(url)
        let relative = String(url.path.dropFirst(try canonicalAttachmentURL(root).path.count + 1))
        if let id = try db.read({ try String.fetchOne($0, sql: "SELECT blob_id FROM blob_transfers WHERE local_path=? AND sha256=? LIMIT 1", arguments: [relative,hash]) }), let saved = try transfer(blobId: id) { return saved.asset }
        let asset = LibraryAsset(blobId: UUID().uuidString.lowercased(), path: relative, sha256: hash, size: Int64(size), mime: mime)
        try updateTransfer(asset, uploadId: nil, state: "local")
        return asset
    }

    /// Records a file fetched on demand. This is not an edit and is not uploaded.
    public func rememberLocalPDFPath(id: String, path: String, expectedBlobID: String? = nil) throws {
        let url = try resolveAttachment(path: path)
        guard FileManager.default.fileExists(atPath: url.path) else { throw TransferError.missingFile }
        try db.write { db in
            // A replacement may have arrived while the old blob was in flight.
            // Only publish the path. The reader builds its full-text index off the opening path.
            try db.execute(sql: """
                UPDATE working_documents SET pdf_path=? WHERE id=? AND kind IN ('pdf','epub')
                AND (? IS NULL OR pdf_blob_id=?)
                """, arguments: [url.path, id, expectedBlobID, expectedBlobID])
            guard db.changesCount > 0 else { throw StoreError.notFound }
        }
    }

    public func installAttachment(data: Data, asset: LibraryAsset, state: String = "complete") throws {
        guard UUID(uuidString: asset.blobId) != nil, Int64(data.count) == asset.size else { throw TransferError.hashMismatch }
        guard asset.path.hasPrefix("media/"), !asset.path.hasPrefix("/"), !asset.path.contains("\\") else { throw TransferError.invalidPath }
        try BlobIntegrity.verify(data, hash: asset.sha256)
        try writeVerifiedAttachment(data: data, asset: asset, state: state)
    }

    private func writeVerifiedAttachment(data: Data, asset: LibraryAsset, state: String) throws {
        let url = try resolveAttachment(path: asset.path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try updateTransfer(asset, uploadId: nil, state: state)
    }

    public func updateTransfer(_ asset: LibraryAsset, uploadId: String?, state: String) throws {
        _ = try resolveAttachment(path: asset.path)
        try db.write { db in
            try db.execute(sql: "INSERT INTO blob_transfers(blob_id,local_path,sha256,size,mime,upload_id,state) VALUES (?,?,?,?,?,?,?) ON CONFLICT(blob_id) DO UPDATE SET local_path=excluded.local_path,sha256=excluded.sha256,size=excluded.size,mime=excluded.mime,upload_id=excluded.upload_id,state=excluded.state",
                           arguments: [asset.blobId,asset.path,asset.sha256,asset.size,asset.mime,uploadId,state])
        }
    }

    static func mime(for path: String) -> String {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "pdf": return "application/pdf"
        case "epub": return EPUBBook.mime
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "heic": return "image/heic"
        case "m4a": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        default: return "application/octet-stream"
        }
    }

    struct LocalMediaReferences {
        var blobIDs: Set<String> = []
        var relativePaths: Set<String> = []
        var isEmpty: Bool { blobIDs.isEmpty && relativePaths.isEmpty }
        mutating func formUnion(_ other: LocalMediaReferences) {
            blobIDs.formUnion(other.blobIDs)
            relativePaths.formUnion(other.relativePaths)
        }
    }

    /// Extracts local media blob IDs and `media/...` relative paths referenced by a working document.
    func mediaReferences(for document: LibraryDocument) -> LocalMediaReferences {
        var refs = LocalMediaReferences()
        if let blob = document.pdfBlobId, !blob.isEmpty { refs.blobIDs.insert(blob) }
        if let path = document.pdfPath, let relative = normalizedRelativeMediaPath(path) {
            refs.relativePaths.insert(relative)
        }
        collectAssetMediaReferences(fromJSON: document.assetsJSON, into: &refs)
        collectAnnotationMediaReferences(fromJSON: document.annotationsJSON, into: &refs)
        collectMarkdownMediaReferences(from: document.markdown, into: &refs)
        return refs
    }

    /// Extracts local media blob IDs and `media/...` relative paths referenced by a remote snapshot JSON string.
    func mediaReferences(forSnapshotJSON text: String) -> LocalMediaReferences {
        var refs = LocalMediaReferences()
        guard let snapshot = try? JSONValue.parse(text).object else { return refs }
        if let blob = snapshot["pdfBlobId"]?.string, !blob.isEmpty { refs.blobIDs.insert(blob) }
        if let blob = snapshot["epubBlobId"]?.string, !blob.isEmpty { refs.blobIDs.insert(blob) }
        for item in snapshot["assets"]?.array ?? [] {
            guard let obj = item.object else { continue }
            if let blob = obj["blobId"]?.string ?? obj["id"]?.string, !blob.isEmpty { refs.blobIDs.insert(blob) }
            if let path = obj["path"]?.string, let relative = normalizedRelativeMediaPath(path) {
                refs.relativePaths.insert(relative)
            }
        }
        for item in snapshot["annotations"]?.array ?? [] {
            if let blob = item.object?["pdfBlobId"]?.string, !blob.isEmpty { refs.blobIDs.insert(blob) }
        }
        if let markdown = snapshot["markdownSource"]?.string {
            collectMarkdownMediaReferences(from: markdown, into: &refs)
        }
        return refs
    }

    /// Removes `blob_transfers` rows for candidate media no longer referenced anywhere in SQLite
    /// and returns verified file URLs inside `<root>/media/` to delete after the transaction commits.
    func collectUnreferencedMediaForDeletion(candidates: LocalMediaReferences, db: Database) throws -> [URL] {
        guard !candidates.isEmpty else { return [] }

        var candidateBlobIDs = candidates.blobIDs
        var candidatePaths = candidates.relativePaths

        // Expand candidates bidirectionally through blob_transfers so both blobId and local_path stay paired.
        for blobID in candidates.blobIDs {
            if let localPath = try String.fetchOne(db, sql: "SELECT local_path FROM blob_transfers WHERE blob_id=?", arguments: [blobID]),
               let relative = normalizedRelativeMediaPath(localPath) {
                candidatePaths.insert(relative)
            }
        }
        for path in candidates.relativePaths {
            for blobID in try String.fetchAll(db, sql: "SELECT blob_id FROM blob_transfers WHERE local_path=?", arguments: [path]) {
                candidateBlobIDs.insert(blobID)
            }
        }
        guard !candidateBlobIDs.isEmpty || !candidatePaths.isEmpty else { return [] }

        // Gather all references still live across every local table.
        var live = LocalMediaReferences()
        for row in try Row.fetchAll(db, sql: "SELECT * FROM working_documents") {
            live.formUnion(mediaReferences(for: mapDoc(row)))
        }
        for json in try String.fetchAll(db, sql: "SELECT snapshot_json FROM remote_documents") {
            live.formUnion(mediaReferences(forSnapshotJSON: json))
        }

        // Conservative text scan on unresolved conflicts, active pending ops, and open editor drafts.
        var protectedBlobs: [String] = []
        for row in try Row.fetchAll(db, sql: "SELECT base_json, local_json, remote_json FROM sync_conflicts WHERE state<>'resolved'") {
            protectedBlobs.append(row["base_json"] as String)
            protectedBlobs.append(row["local_json"] as String)
            protectedBlobs.append(row["remote_json"] as String)
        }
        for row in try Row.fetchAll(db, sql: "SELECT payload, request_json FROM pending_operations WHERE state IN ('pending','awaiting_remote','needs_edit','conflict')") {
            protectedBlobs.append(row["payload"] as String)
            if let request: String = row["request_json"] { protectedBlobs.append(request) }
        }
        for draft in try String.fetchAll(db, sql: "SELECT draft_json FROM editor_drafts") {
            protectedBlobs.append(draft)
        }

        func isProtected(_ needle: String) -> Bool {
            protectedBlobs.contains { $0.contains(needle) }
        }

        // Pair every live blob ID with its local_path and vice versa so shared files are never removed.
        for blobID in live.blobIDs {
            if let localPath = try String.fetchOne(db, sql: "SELECT local_path FROM blob_transfers WHERE blob_id=?", arguments: [blobID]),
               let relative = normalizedRelativeMediaPath(localPath) {
                live.relativePaths.insert(relative)
            }
        }
        for path in live.relativePaths {
            for blobID in try String.fetchAll(db, sql: "SELECT blob_id FROM blob_transfers WHERE local_path=?", arguments: [path]) {
                live.blobIDs.insert(blobID)
            }
        }

        var pathsToRemove = Set<String>()
        for blobID in candidateBlobIDs {
            if live.blobIDs.contains(blobID) || isProtected(blobID) { continue }
            if let localPath = try String.fetchOne(db, sql: "SELECT local_path FROM blob_transfers WHERE blob_id=?", arguments: [blobID]) {
                if let relative = normalizedRelativeMediaPath(localPath) {
                    if live.relativePaths.contains(relative) || isProtected(relative) { continue }
                    pathsToRemove.insert(relative)
                }
                try db.execute(sql: "DELETE FROM blob_transfers WHERE blob_id=?", arguments: [blobID])
            }
        }
        for path in candidatePaths {
            if live.relativePaths.contains(path) || isProtected(path) { continue }
            let remaining = try String.fetchAll(db, sql: "SELECT blob_id FROM blob_transfers WHERE local_path=?", arguments: [path])
            if remaining.contains(where: { live.blobIDs.contains($0) || isProtected($0) }) { continue }
            try db.execute(sql: "DELETE FROM blob_transfers WHERE local_path=?", arguments: [path])
            pathsToRemove.insert(path)
        }

        var urls: [URL] = []
        guard let mediaRoot = try? canonicalAttachmentURL(root.appendingPathComponent("media")).path else { return [] }
        let mediaPrefix = mediaRoot + "/"
        for relative in pathsToRemove.sorted() {
            guard relative.hasPrefix("media/"),
                  let resolved = try? resolveAttachment(path: relative),
                  resolved.path.hasPrefix(mediaPrefix) else { continue }
            urls.append(resolved)
        }
        return urls
    }

    func removeUnreferencedMediaFiles(_ urls: [URL]) {
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func normalizedRelativeMediaPath(_ path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\\") else { return nil }
        if trimmed.hasPrefix("media/") {
            guard let resolved = try? resolveAttachment(path: trimmed),
                  let rootPath = try? canonicalAttachmentURL(root).path else { return nil }
            let prefix = rootPath + "/"
            guard resolved.path.hasPrefix(prefix) else { return nil }
            let relative = String(resolved.path.dropFirst(prefix.count))
            return relative.hasPrefix("media/") ? relative : nil
        }
        if trimmed.hasPrefix("/") {
            guard let resolved = try? resolveAttachment(path: trimmed),
                  let rootPath = try? canonicalAttachmentURL(root).path else { return nil }
            let prefix = rootPath + "/"
            guard resolved.path.hasPrefix(prefix) else { return nil }
            let relative = String(resolved.path.dropFirst(prefix.count))
            return relative.hasPrefix("media/") ? relative : nil
        }
        return nil
    }

    private func collectAssetMediaReferences(fromJSON json: String, into refs: inout LocalMediaReferences) {
        guard let array = try? JSONValue.parse(json).array else { return }
        for item in array {
            guard let obj = item.object else { continue }
            if let blob = obj["blobId"]?.string ?? obj["id"]?.string, !blob.isEmpty { refs.blobIDs.insert(blob) }
            if let path = obj["path"]?.string, let relative = normalizedRelativeMediaPath(path) {
                refs.relativePaths.insert(relative)
            }
        }
    }

    private func collectAnnotationMediaReferences(fromJSON json: String, into refs: inout LocalMediaReferences) {
        guard let array = try? JSONValue.parse(json).array else { return }
        for item in array {
            if let blob = item.object?["pdfBlobId"]?.string, !blob.isEmpty { refs.blobIDs.insert(blob) }
        }
    }

    private func collectMarkdownMediaReferences(from markdown: String, into refs: inout LocalMediaReferences) {
        guard !markdown.isEmpty, let parsed = try? MarkdownReferences(markdown) else { return }
        for reference in parsed.mediaReferences {
            let destination = reference.destination
            if destination.hasPrefix("library-asset://"), let id = URL(string: destination)?.host, !id.isEmpty {
                refs.blobIDs.insert(id)
            } else if let relative = normalizedRelativeMediaPath(destination) {
                refs.relativePaths.insert(relative)
            }
        }
    }
}

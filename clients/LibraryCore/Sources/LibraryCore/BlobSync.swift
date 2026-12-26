import Foundation

extension SyncClient {
    public func uploadAttachment(_ asset: LibraryAsset, store: DocumentStore) async throws {
        guard asset.size <= 50_000_000 else { throw TransferError.tooLarge }
        if try store.transfer(blobId: asset.blobId)?.state == "complete" { return }
        let url = try store.resolveAttachment(path: asset.path)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard try file.seekToEnd() == asset.size, try DocumentStore.catalogFileHash(url) == asset.sha256 else {
            throw TransferError.hashMismatch
        }
        var uploadId = try store.transfer(blobId: asset.blobId)?.uploadId
        var chunkSize = 1_048_576
        if uploadId == nil {
            let response = try await requestJSON(path: "/api/v1/uploads", method: "POST", body: .object([
                "blobId": .string(asset.blobId), "size": .integer(asset.size), "sha256": .string(asset.sha256), "mime": .string(asset.mime)
            ]), retry: true)
            if response["state"]?.string == "complete" || response["state"]?.string == "ready" {
                guard response["blobId"]?.string == asset.blobId else { throw SyncFailure.invalidResponse }
                try store.updateTransfer(asset, uploadId: nil, state: "complete"); return
            }
            uploadId = response["uploadId"]?.string
            if let count = response["chunkSize"]?.int64 { chunkSize = Int(count) }
            guard let uploadId, UUID(uuidString: uploadId) != nil, chunkSize > 0, chunkSize <= 1_048_576 else { throw SyncFailure.invalidResponse }
            try store.updateTransfer(asset, uploadId: uploadId, state: "uploading")
        }
        guard let uploadId, UUID(uuidString: uploadId) != nil else { throw SyncFailure.invalidResponse }
        let progress = try await requestJSON(path: "/api/v1/uploads/\(uploadId)")
        if progress["state"]?.string == "complete" { try store.updateTransfer(asset, uploadId: uploadId, state: "complete"); return }
        let completed = Set(progress["chunks"]?.array?.compactMap { $0.int64.map(Int.init) } ?? [])
        if let size = progress["chunkSize"]?.int64 {
            guard size > 0, size <= 1_048_576 else { throw SyncFailure.invalidResponse }
            chunkSize = Int(size)
        }
        let count = max(1, (Int(asset.size) + chunkSize - 1) / chunkSize)
        for index in 0..<count where !completed.contains(index) {
            try Task.checkCancellation()
            let start = index * chunkSize, end = min(Int(asset.size), start + chunkSize)
            try file.seek(toOffset: UInt64(start))
            let chunk = try file.read(upToCount: end - start) ?? Data()
            guard chunk.count == end - start else { throw TransferError.hashMismatch }
            var req = try request(path: "/api/v1/uploads/\(uploadId)/chunks/\(index)", method: "PUT", auth: true)
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.setValue(BlobIntegrity.sha256(chunk), forHTTPHeaderField: "X-Chunk-SHA256")
            req.httpBody = chunk
            _ = try await send(req, retry: true)
        }
        let response = try await requestJSON(path: "/api/v1/uploads/\(uploadId)/complete", method: "POST", body: .object([:]), retry: true)
        guard response["blobId"]?.string == asset.blobId, response["state"]?.string == "ready" else { throw SyncFailure.invalidResponse }
        try store.updateTransfer(asset, uploadId: uploadId, state: "complete")
    }

    /// Fetches only the opened document's file. Catalog sync does not call this when
    /// `downloadsBodies` is false. Returns whether any bytes were written.
    @discardableResult
    public func downloadOpenedDocument(_ document: LibraryDocument, store: DocumentStore, progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> Bool {
        var fetched = false
        if document.kind.isBookFile, let blob = document.originalBlobID {
            let ready = document.pdfPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
            if !ready {
                let asset = try await downloadBlob(id: blob, path: "media/\(blob).\(document.kind.rawValue)", expectedHash: nil, expectedSize: nil, mime: document.kind.originalMIME, store: store, progress: progress)
                let url = try store.resolveAttachment(path: asset.path)
                try store.rememberLocalPDFPath(id: document.id, path: url.path, expectedBlobID: blob)
                fetched = true
            }
        }
        if document.kind == .md, let assets = try? JSONValue.parse(document.assetsJSON).array {
            for value in assets {
                guard let asset = value.object, let blob = asset["blobId"]?.string ?? asset["id"]?.string,
                      let path = asset["path"]?.string else { continue }
                let file = try store.resolveAttachment(path: path)
                if FileManager.default.fileExists(atPath: file.path) { continue }
                _ = try await downloadBlob(id: blob, path: path, expectedHash: asset["sha256"]?.string, expectedSize: asset["size"]?.int64, mime: asset["mime"]?.string ?? DocumentStore.mime(for: path), store: store)
                fetched = true
            }
        }
        return fetched
    }

    // Keep the snapshot transaction and cursor ordering intact. Only independent
    // immutable file transfers run concurrently, with at most three in flight.
    func downloadAttachments(for snapshots: [DocumentSnapshot], store: DocumentStore) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            var running = 0
            for snapshot in snapshots {
                guard snapshot["epubBlobId"]?.string != nil || snapshot["pdfBlobId"]?.string != nil || snapshot["assets"]?.array?.isEmpty == false else { continue }
                try Task.checkCancellation()
                if running == 3 { _ = try await group.next() } else { running += 1 }
                group.addTask { try await self.downloadAttachments(snapshot: snapshot, store: store) }
            }
            try await group.waitForAll()
        }
    }

    func downloadAttachments(snapshot: DocumentSnapshot, store: DocumentStore) async throws {
        if let epub = snapshot["epubBlobId"]?.string {
            _ = try await downloadBlob(id: epub, path: "media/\(epub).epub", expectedHash: nil, expectedSize: nil, mime: EPUBBook.mime, store: store)
        }
        if let blobId = snapshot["pdfBlobId"]?.string {
            _ = try await downloadBlob(id: blobId, path: "media/\(blobId).pdf", expectedHash: nil, expectedSize: nil, mime: "application/pdf", store: store)
        }
        for value in snapshot["assets"]?.array ?? [] {
            guard let asset = value.object, let id = asset["blobId"]?.string ?? asset["id"]?.string,
                  let path = asset["path"]?.string else { throw SyncFailure.invalidResponse }
            _ = try await downloadBlob(id: id, path: path, expectedHash: asset["sha256"]?.string, expectedSize: asset["size"]?.int64, mime: asset["mime"]?.string ?? DocumentStore.mime(for: path), store: store)
        }
    }

    func prepareAttachments(objectId: String, store: DocumentStore) async throws {
        for _ in 0..<4 {
            guard var document = try store.loadDocument(id: objectId) else { throw StoreError.notFound }
            let generation = document.localGeneration
            var assets: [LibraryAsset] = []
            var changed = false
            if document.kind.isBookFile, let path = document.originalPath {
                let asset = try store.registerAttachment(path: path, mime: document.kind.originalMIME)
                try await uploadAttachment(asset, store: store)
                if document.pdfBlobId != asset.blobId { document.pdfBlobId = asset.blobId; changed = true }
                // Annotations keep the previous original's blob id after a replacement.
                // That file stays local until it is uploaded; the server rejects the
                // operation when any referenced blob is not ready.
                for blobID in annotationPDFBlobIDs(document.annotationsJSON) where blobID != asset.blobId {
                    try await uploadStoredBlob(blobID, store: store)
                }
            }
            if document.kind == .md {
                let parsed = try MarkdownReferences(document.markdown)
                var replacements: [String: String] = [:]
                for reference in parsed.mediaReferences {
                    let path = reference.destination
                    if path.hasPrefix("http://") || path.hasPrefix("https://") || path.hasPrefix("#") { continue }
                    let asset: LibraryAsset
                    if path.hasPrefix("data:"), let comma = path.firstIndex(of: ","), path[..<comma].contains(";base64") {
                        let mime = String(path.dropFirst(5).prefix(while: { $0 != ";" }))
                        guard let data = Data(base64Encoded: String(path[path.index(after: comma)...])) else { throw TransferError.hashMismatch }
                        asset = try store.importAttachment(data: data, fileName: mime == "image/png" ? "image.png" : "image.jpg", mime: mime)
                        replacements[path] = asset.path
                        changed = true
                    } else if path.hasPrefix("media/") || path.hasPrefix("library-asset://") {
                        let resolved = try store.resolveAttachment(path: path)
                        asset = try store.registerAttachment(path: resolved.path, mime: DocumentStore.mime(for: resolved.path))
                        if path.hasPrefix("library-asset://") { replacements[path] = asset.path; changed = true }
                    } else { continue }
                    if !assets.contains(where: { $0.blobId == asset.blobId }) { assets.append(asset) }
                    try await uploadAttachment(asset, store: store)
                }
                if !replacements.isEmpty { document.markdown = try parsed.replacingDestinations(replacements) }
                let encoded = try JSONValue.array(assets.map(\.json)).jsonString()
                if (try? JSONValue.parse(document.assetsJSON)) != (try? JSONValue.parse(encoded)) { document.assetsJSON = encoded; changed = true }
            }
            if changed {
                guard try store.saveDocumentIfCurrent(document, expectedGeneration: generation) else { continue }
            } else if try store.loadDocument(id: objectId)?.localGeneration != generation { continue }
            return
        }
        throw SyncFailure(kind: .unknown, title: "附件等待本机编辑完成", message: "文档在上传附件期间仍有新修改，已保留全部编辑。", recoverySuggestion: "稍后再次同步。", isRetryable: true)
    }

    func annotationPDFBlobIDs(_ json: String) -> [String] {
        let annotations = (try? JSONDecoder().decode([PDFTextAnnotation].self, from: Data(json.utf8))) ?? []
        var seen = Set<String>()
        var ids: [String] = []
        for annotation in annotations {
            guard let id = annotation.pdfBlobId, UUID(uuidString: id) != nil, seen.insert(id).inserted else { continue }
            ids.append(id)
        }
        return ids
    }

    func uploadStoredBlob(_ blobID: String, store: DocumentStore) async throws {
        if let transfer = try store.transfer(blobId: blobID) {
            try await uploadAttachment(transfer.asset, store: store)
            return
        }
        let relative = "media/\(blobID).pdf"
        let url = try store.resolveAttachment(path: relative)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let data = try Data(contentsOf: url)
        let asset = LibraryAsset(blobId: blobID, path: relative, sha256: BlobIntegrity.sha256(data), size: Int64(data.count), mime: "application/pdf")
        try store.updateTransfer(asset, uploadId: nil, state: "local")
        try await uploadAttachment(asset, store: store)
    }
}

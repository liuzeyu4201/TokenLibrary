import Foundation
import XCTest
@testable import LibraryCore

final class TrashPurgeTests: XCTestCase {
    private func makeStore() throws -> DocumentStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trash-purge-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return try DocumentStore(directory: dir)
    }

    private func makeDoc(
        _ name: String,
        id: String = UUID().uuidString.lowercased(),
        parent: String = "root",
        kind: DocKind = .md,
        markdown: String = "searchable body",
        pdfPath: String? = nil,
        pdfBlobId: String? = nil,
        assetsJSON: String = "[]",
        annotationsJSON: String = "[]",
        revision: Int64 = 0
    ) -> LibraryDocument {
        LibraryDocument(
            id: id, kind: kind, parentId: parent, name: name,
            markdown: kind == .md ? markdown : "",
            pdfPath: pdfPath, revision: revision, localGeneration: 0,
            state: "active", purgeAt: nil,
            status: revision > 0 ? .synced : .savedLocal,
            annotationsJSON: annotationsJSON, metadataJSON: "{}",
            assetsJSON: assetsJSON, pdfBlobId: pdfBlobId
        )
    }

    func testTrashDefaultsToSevenDayRetention() throws {
        let store = try makeStore()
        let doc = makeDoc("retention.md")
        try store.saveDocument(doc, enqueue: false)
        let before = Date()
        try store.trash(id: doc.id)
        let after = Date()

        let trashed = try XCTUnwrap(store.loadDocument(id: doc.id))
        let purgeAt = try XCTUnwrap(trashed.purgeAt)
        let expectedMin = Calendar.current.date(byAdding: .day, value: 7, to: before)!.addingTimeInterval(-5)
        let expectedMax = Calendar.current.date(byAdding: .day, value: 7, to: after)!.addingTimeInterval(5)
        XCTAssertTrue(purgeAt >= expectedMin && purgeAt <= expectedMax, "purgeAt \(purgeAt) outside 7-day window")
    }

    func testLocalPermanentDeleteExpandsSameBatchAndIsolatesOtherBatchesAndActiveItems() throws {
        let store = try makeStore()
        let outer = makeDoc("Outer", kind: .folder)
        let nested = makeDoc("Nested", parent: outer.id, kind: .folder)
        let leaf = makeDoc("leaf.md", parent: nested.id, markdown: "uniqueleafword")
        let prior = makeDoc("prior.md", parent: nested.id, markdown: "priorword")
        let rescued = makeDoc("rescued.md", parent: outer.id, markdown: "rescuedword")
        for item in [outer, nested, leaf, prior, rescued] {
            try store.saveDocument(item, enqueue: false)
        }

        try store.trash(id: prior.id)
        try store.trash(id: outer.id)
        try store.restore(id: rescued.id)

        let counts = try store.trashBatchDescendantCounts()
        XCTAssertEqual(counts[outer.id], 2) // nested + leaf
        XCTAssertEqual(counts[nested.id], 1) // leaf

        // Active item must be rejected.
        XCTAssertThrowsError(try store.permanentlyDeleteLocalTrash(ids: [rescued.id]))

        let deleted = try store.permanentlyDeleteLocalTrash(ids: [outer.id])
        XCTAssertEqual(Set(deleted), Set([outer.id, nested.id, leaf.id]))
        XCTAssertNil(try store.loadDocument(id: outer.id))
        XCTAssertNil(try store.loadDocument(id: nested.id))
        XCTAssertNil(try store.loadDocument(id: leaf.id))
        XCTAssertEqual(try store.loadDocument(id: prior.id)?.state, "trashed")
        XCTAssertEqual(try store.loadDocument(id: rescued.id)?.state, "active")
        XCTAssertTrue(try store.search(query: "uniqueleafword").isEmpty)
        XCTAssertEqual(try store.search(query: "rescuedword"), [rescued.id])
    }

    func testPermanentDeleteGCsUnreferencedLocalMediaAndPreservesSharedOrExternalFiles() throws {
        let store = try makeStore()

        // Exclusive PDF, exclusive Markdown image, shared PDF, and external file outside media/.
        let exclusivePDF = try store.importAttachment(data: PDFExport.makeSamplePDF(text: "exclusive pdf"), fileName: "one.pdf", mime: "application/pdf")
        let exclusiveImg = try store.importAttachment(data: Data("png-bytes".utf8), fileName: "pic.png", mime: "image/png")
        let sharedPDF = try store.importAttachment(data: PDFExport.makeSamplePDF(text: "shared pdf"), fileName: "shared.pdf", mime: "application/pdf")

        let externalDir = FileManager.default.temporaryDirectory.appendingPathComponent("external-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: externalDir) }
        let externalFile = externalDir.appendingPathComponent("outside.pdf")
        try PDFExport.makeSamplePDF(text: "external").write(to: externalFile)

        let pdfDoc = makeDoc("one.pdf", kind: .pdf, pdfPath: try store.resolveAttachment(path: exclusivePDF.path).path, pdfBlobId: exclusivePDF.blobId)
        let mdDoc = makeDoc(
            "note.md", kind: .md,
            markdown: "hello ![](\(exclusiveImg.path))",
            assetsJSON: try JSONValue.array([exclusiveImg.json]).jsonString()
        )
        let sharedDel = makeDoc("shared1.pdf", kind: .pdf, pdfPath: try store.resolveAttachment(path: sharedPDF.path).path, pdfBlobId: sharedPDF.blobId)
        let sharedKeep = makeDoc("shared2.pdf", kind: .pdf, pdfPath: try store.resolveAttachment(path: sharedPDF.path).path, pdfBlobId: sharedPDF.blobId)
        let externalDoc = makeDoc("outside.pdf", kind: .pdf, pdfPath: externalFile.path, pdfBlobId: nil)

        for doc in [pdfDoc, mdDoc, sharedDel, sharedKeep, externalDoc] {
            try store.saveDocument(doc, enqueue: false)
        }
        for doc in [pdfDoc, mdDoc, sharedDel, externalDoc] {
            try store.trash(id: doc.id)
        }

        let pdfURL = try store.resolveAttachment(path: exclusivePDF.path)
        let imgURL = try store.resolveAttachment(path: exclusiveImg.path)
        let sharedURL = try store.resolveAttachment(path: sharedPDF.path)

        _ = try store.permanentlyDeleteLocalTrash(ids: [pdfDoc.id, mdDoc.id, sharedDel.id, externalDoc.id])

        XCTAssertFalse(FileManager.default.fileExists(atPath: pdfURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: imgURL.path))
        XCTAssertNil(try store.transfer(blobId: exclusivePDF.blobId))
        XCTAssertNil(try store.transfer(blobId: exclusiveImg.blobId))

        // Shared file still referenced by sharedKeep must remain on disk and in blob_transfers.
        XCTAssertTrue(FileManager.default.fileExists(atPath: sharedURL.path))
        XCTAssertNotNil(try store.transfer(blobId: sharedPDF.blobId))

        // External file outside <root>/media/ must never be deleted.
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalFile.path))

        // Deleting sharedKeep via applyRemotePurge must now clean up sharedPDF too.
        try store.trash(id: sharedKeep.id)
        try store.applyRemotePurge(ids: [sharedKeep.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedURL.path))
        XCTAssertNil(try store.transfer(blobId: sharedPDF.blobId))
    }

    func testPurgePlanClassifiesLocalCloudAndFlushNeeds() throws {
        let store = try makeStore()
        let cloudFolder = makeDoc("CloudFolder", kind: .folder, revision: 2)
        let cloudChild = makeDoc("cloud.md", parent: cloudFolder.id, revision: 3)
        let localChild = makeDoc("local.md", parent: cloudFolder.id, revision: 0)
        for doc in [cloudFolder, cloudChild, localChild] {
            try store.saveDocument(doc, enqueue: false)
        }
        try store.trash(id: cloudFolder.id)

        let plan = try store.trashPurgePlan(for: [cloudFolder.id])
        XCTAssertEqual(Set(plan.cloudIDs), Set([cloudFolder.id, cloudChild.id]))
        XCTAssertEqual(plan.localOnlyIDs, [localChild.id])
        XCTAssertTrue(plan.needsTrashFlush)

        // Even targeting only cloudChild must see that its parent cloudFolder has a pending trash op.
        let childPlan = try store.trashPurgePlan(for: [cloudChild.id])
        XCTAssertEqual(childPlan.cloudIDs, [cloudChild.id])
        XCTAssertTrue(childPlan.needsTrashFlush)
    }

    func testSyncClientPurgeTrashHandlesLocalOnlyCloudFlushConflictAndOfflineSafely() async throws {
        let store = try makeStore()
        let rootID = UUID().uuidString.lowercased()
        let epoch = UUID().uuidString.lowercased()
        let libID = UUID().uuidString.lowercased()
        let serverURL = URL(string: "https://trash-purge.test")!

        // 1. Purely local trashed item deletes without touching the network.
        let localOnly = makeDoc("local-only.md", parent: rootID, revision: 0)
        try store.saveDocument(localOnly, enqueue: true)
        try store.trash(id: localOnly.id)

        var requests: [(String, String)] = []
        let lock = NSLock()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TrashPurgeStubProtocol.self]
        let session = URLSession(configuration: config)
        let client = SyncClient(baseURL: serverURL, session: session, retryPolicy: .none)
        client.restoreSession(LoginResult(sessionToken: "tok", epoch: epoch, rootId: rootID, libraryId: libID, deviceId: UUID().uuidString.lowercased()))

        TrashPurgeStubProtocol.handler = { req in
            lock.lock()
            requests.append((req.httpMethod ?? "", req.url?.path ?? ""))
            lock.unlock()
            throw URLError(.notConnectedToInternet)
        }
        defer { TrashPurgeStubProtocol.handler = nil }

        let localSummary = try await client.purgeTrash(ids: [localOnly.id], store: store, rootId: rootID)
        XCTAssertEqual(localSummary.localDeletedIDs, [localOnly.id])
        XCTAssertTrue(requests.isEmpty)
        XCTAssertNil(try store.loadDocument(id: localOnly.id))
        XCTAssertTrue(try store.pending().isEmpty)

        // 2. Cloud folder + unsynced local child: offline error must not delete local child prematurely.
        let cloudFolder = makeDoc("Cloud", parent: rootID, kind: .folder, revision: 2)
        let unsyncedChild = makeDoc("unsynced.md", parent: cloudFolder.id, revision: 0)
        try store.saveDocument(cloudFolder, enqueue: false)
        try store.saveDocument(unsyncedChild, enqueue: true)
        try store.trash(id: cloudFolder.id)

        do {
            _ = try await client.purgeTrash(ids: [cloudFolder.id], store: store, rootId: rootID)
            XCTFail("expected offline failure")
        } catch let failure as SyncFailure {
            XCTAssertEqual(failure.kind, .offline)
        }
        // Both cloudFolder and unsyncedChild must still exist in trash after failure!
        XCTAssertEqual(try store.loadDocument(id: cloudFolder.id)?.state, "trashed")
        XCTAssertEqual(try store.loadDocument(id: unsyncedChild.id)?.state, "trashed")

        // 3. Server returns 409 NOT_TRASHED: error surfaces cleanly without deleting locally.
        requests.removeAll()
        TrashPurgeStubProtocol.handler = { req in
            lock.lock()
            requests.append((req.httpMethod ?? "", req.url?.path ?? ""))
            lock.unlock()
            let path = req.url?.path ?? ""
            if path == "/api/v1/sync/operations" {
                let bodyData = Self.readBody(req)
                let env = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any] ?? [:]
                let opID = env["operationId"] as? String ?? ""
                let objID = env["objectId"] as? String ?? ""
                let resp: [String: Any] = [
                    "data": [
                        "operationId": opID,
                        "status": "committed",
                        "objectId": objID,
                        "revision": "3",
                        "changeSeq": "10",
                        "snapshot": [
                            "id": objID, "revision": "3", "kind": "folder", "name": "Cloud",
                            "parentId": rootID, "state": "trashed", "metadata": [:]
                        ]
                    ]
                ]
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: resp))
            }
            if path == "/api/v1/trash/purge" {
                let errResp: [String: Any] = ["error": ["code": "NOT_TRASHED", "message": "active", "retryable": false]]
                return (HTTPURLResponse(url: req.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: errResp))
            }
            XCTFail("unexpected path: \(path)")
            throw URLError(.badURL)
        }

        do {
            _ = try await client.purgeTrash(ids: [cloudFolder.id], store: store, rootId: rootID)
            XCTFail("expected 409 NOT_TRASHED")
        } catch let failure as SyncFailure {
            XCTAssertEqual(failure.statusCode, 409)
            XCTAssertEqual(failure.serverCode, "NOT_TRASHED")
        }
        // Notice flush skipped unsyncedChild (only flushed cloudFolder trash!), and both remain intact on 409.
        XCTAssertEqual(requests.filter { $0.1 == "/api/v1/sync/operations" }.count, 1)
        XCTAssertEqual(try store.loadDocument(id: cloudFolder.id)?.state, "trashed")
        XCTAssertEqual(try store.loadDocument(id: unsyncedChild.id)?.state, "trashed")

        // 4. Server succeeds on /api/v1/trash/purge -> cleans cloudFolder + unsyncedChild and records tombstone.
        requests.removeAll()
        TrashPurgeStubProtocol.handler = { req in
            lock.lock()
            requests.append((req.httpMethod ?? "", req.url?.path ?? ""))
            lock.unlock()
            let path = req.url?.path ?? ""
            if path == "/api/v1/trash/purge" {
                let bodyData = Self.readBody(req)
                let obj = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any] ?? [:]
                let resp: [String: Any] = [
                    "data": [
                        "operationId": obj["operationId"] as? String ?? "",
                        "status": "committed",
                        "purgedIds": [cloudFolder.id],
                        "alreadyPurgedIds": [],
                        "changeSeq": "11",
                        "epoch": epoch,
                        "replayed": false
                    ]
                ]
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: resp))
            }
            XCTFail("unexpected path: \(path)")
            throw URLError(.badURL)
        }

        let summary = try await client.purgeTrash(ids: [cloudFolder.id], store: store, rootId: rootID)
        XCTAssertEqual(summary.purgedIDs, [cloudFolder.id])
        XCTAssertEqual(summary.localDeletedIDs, [unsyncedChild.id])
        XCTAssertNil(try store.loadDocument(id: cloudFolder.id))
        XCTAssertNil(try store.loadDocument(id: unsyncedChild.id))
        XCTAssertTrue(try store.pending().isEmpty)
        let hasTombstone = try await store.db.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM remote_tombstones WHERE id=?)", arguments: [cloudFolder.id]) ?? false }
        XCTAssertTrue(hasTombstone)
    }

    private static func readBody(_ req: URLRequest) -> Data {
        if let body = req.httpBody { return body }
        guard let stream = req.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private final class TrashPurgeStubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

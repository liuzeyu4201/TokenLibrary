import Foundation
import XCTest
@testable import LibraryCore

final class BlobDownloadTests: XCTestCase, @unchecked Sendable {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let id = UUID().uuidString.lowercased()
    private var path: String { "media/\(id).pdf" }
    private var expected: String { BlobIntegrity.sha256(Data("complete".utf8)) }

    func testDevicePolicy() {
        XCTAssertEqual(MediaPolicy.preferred(mobile: true, hostsLibrary: false), .onDemand)
        XCTAssertEqual(MediaPolicy.preferred(mobile: false, hostsLibrary: true), .onDemand)
        XCTAssertEqual(MediaPolicy.preferred(mobile: false, hostsLibrary: false), .full)
    }

    func testPortableDescriptorAndCrossLibraryRejection() async throws {
        let fixture = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
            .appendingPathComponent("tests/fixtures/storage-blob-v1.json")
        let data = try Data(contentsOf: fixture)
        let ref = try JSONDecoder().decode(BlobDescriptor.self, from: data)
        XCTAssertEqual(ref.objectKey, "v1/libraries/b76b800b-1662-4bb1-a059-d11a2d442654/files/a7/a7c46d46-4bc0-431c-bd7a-b39d54eeb940")
        let blob = ref.blobId.uuidString.lowercased()
        for (libraryID, blobID, count, accept) in [
            (id, blob, 8, false), (ref.libraryId.uuidString, id, 8, false),
            (ref.libraryId.uuidString, blob, 9, false), (ref.libraryId.uuidString, blob, 8, true)
        ] {
            let store = try DocumentStore(directory: root.appendingPathComponent(UUID().uuidString))
            let connection = TestConnection([.http(206, "complete", [
                "Content-Range": "bytes 0-7/\(count)", "X-Content-SHA256": expected,
                "X-TokenLibrary-Blob": data.base64EncodedString()
            ])])
            connection.client.libraryId = libraryID
            do {
                let asset = try await connection.client.downloadBlob(id: blobID, path: "media/\(blobID).pdf",
                    expectedHash: nil, expectedSize: nil, mime: "application/pdf", store: store)
                XCTAssertTrue(accept)
                XCTAssertEqual(asset.sha256, ref.sha256)
            } catch {
                XCTAssertFalse(accept, "\(error)")
                XCTAssertNil(try store.transfer(blobId: blobID))
            }
        }
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    private func fetch(_ connection: TestConnection, store: DocumentStore) async throws -> LibraryAsset {
        try await connection.client.downloadBlob(id: id, path: path, expectedHash: nil,
                                                  expectedSize: nil, mime: "application/pdf", store: store)
    }

    func testInterruptionResumesAndOnlyVerifiedFileAppearsInMedia() async throws {
        let store = try DocumentStore(directory: root)
        let prefix = String(repeating: "A", count: 4 * 1024 * 1024)
        let bytes = Data((prefix + "end").utf8)
        let sha = BlobIntegrity.sha256(bytes)
        let first = TestConnection([
            .http(206, prefix, ["Content-Range": "bytes 0-4194303/4194307", "ETag": "\"\(sha)\""]),
            .http(503, "{}", ["Retry-After":"30"])
        ])
        do { _ = try await fetch(first, store: store); XCTFail() }
        catch let failure as SyncFailure { XCTAssertEqual(failure.statusCode, 503) }
        XCTAssertNil(try store.transfer(blobId: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path))
        let next = TestConnection([.http(206, "end", ["Content-Range":"bytes 4194304-4194306/4194307", "X-Content-SHA256":sha])])
        let reopened = try DocumentStore(directory: root)
        _ = try await fetch(next, store: reopened)
        _ = try await fetch(next, store: reopened)
        XCTAssertEqual(next.stub.requests.count, 1)
        XCTAssertEqual(next.stub.requests.first?.value(forHTTPHeaderField: "Range"), "bytes=4194304-8388607")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(reopened.assetURL(id: id))), bytes)
    }

    func testWrongRangeDoesNotPublishOrOverwrite() async throws {
        let store = try DocumentStore(directory: root)
        let connection = TestConnection([.http(206, "complete", ["Content-Range":"bytes 3-10/11", "X-Content-SHA256":expected])])
        do { _ = try await fetch(connection, store: store); XCTFail() } catch {}
        XCTAssertNil(try store.transfer(blobId: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path))
    }

    func testCorruptPartialRestartsAndServerCanIgnoreRange() async throws {
        let store = try DocumentStore(directory: root)
        let part = root.appendingPathComponent(".downloads/\(id).part")
        try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("bad".utf8).write(to: part)
        let connection = TestConnection([
            .http(206, "plete", ["Content-Range":"bytes 3-7/8","X-Content-SHA256":expected]),
            .http(200, "complete", ["X-Content-SHA256":expected])
        ])
        _ = try await fetch(connection, store: store)
        XCTAssertEqual(connection.stub.requests.count, 2)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.assetURL(id: id))), Data("complete".utf8))
    }

    func testConcurrentReadersShareOneTransfer() async throws {
        let store = try DocumentStore(directory: root)
        let connection = TestConnection([.http(200,"complete",["X-Content-SHA256":expected])])
        async let a = fetch(connection, store: store)
        async let b = fetch(connection, store: store)
        let results = try await [a,b]
        XCTAssertEqual(results.map(\.sha256), [expected,expected])
        XCTAssertEqual(connection.stub.requests.count, 1)
    }

    func testReaderOpensBeforeIndexingAndOldBlobCannotReplacePath() throws {
        let store = try DocumentStore(directory: root, pdfPageTextExtractor: { _ in
            XCTFail("Opening a downloaded PDF should not run the foreground extractor")
            return []
        })
        let asset = try store.importAttachment(data: PDFExport.makeSamplePDF(text: "Forest reading test"), fileName: "book.pdf", mime: "application/pdf")
        let doc = LibraryDocument(id: id, kind: .pdf, parentId: "root", name: "book.pdf", markdown: "",
                                  pdfPath: nil, revision: 1, localGeneration: 0, state: "active", purgeAt: nil,
                                  status: .synced, annotationsJSON: "[]", pdfBlobId: asset.blobId)
        try store.saveDocument(doc, enqueue: false)
        XCTAssertThrowsError(try store.rememberLocalPDFPath(id: id, path: asset.path, expectedBlobID: UUID().uuidString))
        XCTAssertNil(try store.loadDocument(id: id)?.pdfPath)
        try store.rememberLocalPDFPath(id: id, path: asset.path, expectedBlobID: asset.blobId)
        let loaded = try XCTUnwrap(store.loadDocument(id: id))
        XCTAssertNotNil(loaded.pdfPath)
        XCTAssertTrue(try store.pending().isEmpty)
        // An early page turn must not cause synchronous PDF extraction either.
        _ = try store.recordCatalogReadingPosition(id: id, deviceID: "test", pageIndex: 0, totalPages: 1, fileHash: asset.sha256)
        let pendingCount = try store.pending().count
        let pages = try store.readerPages(for: loaded)
        XCTAssertTrue(pages.joined().contains("Forest"))
        XCTAssertEqual(try store.readerPages(for: loaded),pages)
        XCTAssertEqual(try store.pending().count, pendingCount)
        XCTAssertEqual(try store.searchDetails(query: "Forest").first?.pageIndex, 0)
    }

    func testReaderImportIndexesTitleFirstThenPages() throws {
        let store = try DocumentStore(directory: root, pdfPageTextExtractor: { _ in
            XCTFail("A direct reader import must defer the page extractor")
            return []
        })
        let data = PDFExport.makeSamplePDF(text: "Riverbank")
        let asset = try store.importAttachment(data: data, fileName: "nature.pdf", mime: "application/pdf")
        let doc = LibraryDocument(id: id, kind: .pdf, parentId: "root", name: "nature.pdf", markdown: "",
                                  pdfPath: try store.resolveAttachment(path: asset.path).path, revision: 0, localGeneration: 0,
                                  state: "active", purgeAt: nil, status: .pending, annotationsJSON: "[]", pdfBlobId: asset.blobId)
        let saved = try store.createDocument(doc, deferPDFText: true)
        XCTAssertEqual(try store.searchDetails(query: "nature").first?.objectId, id)
        XCTAssertTrue(try store.searchDetails(query: "Riverbank").isEmpty)
        XCTAssertEqual(try store.readerPages(for: saved).count, 1)
        XCTAssertEqual(try store.searchDetails(query: "Riverbank").first?.pageIndex, 0)
    }

    func testOvershotPartialCanRecoverFrom416() async throws {
        let store = try DocumentStore(directory: root)
        let part = root.appendingPathComponent(".downloads/\(id).part")
        try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stale-file".utf8).write(to: part)
        let connection = TestConnection([
            .http(416, "{}", [:]),
            .http(206, "complete", ["Content-Range":"bytes 0-7/8", "X-Content-SHA256":expected])
        ])
        _ = try await fetch(connection, store: store)
        XCTAssertEqual(connection.stub.requests.last?.value(forHTTPHeaderField: "Range"), "bytes=0-4194303")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.assetURL(id: id))), Data("complete".utf8))
    }

    func testRangeDownloadFromRealHTTPService() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["TEST_TOKENLIBRARY_URL"], let url = URL(string: address),
              ["127.0.0.1", "localhost", "[::1]"].contains(url.host ?? ""),
              let username = environment["TEST_TOKENLIBRARY_USER"], let password = environment["TEST_TOKENLIBRARY_PASSWORD"] else {
            throw XCTSkip("Requires an isolated localhost service")
        }
        let sender = SyncClient(baseURL: url)
        let receiver = SyncClient(baseURL: url, downloadsBodies: false)
        let source = try DocumentStore(directory: root.appendingPathComponent("source"))
        let target = try DocumentStore(directory: root.appendingPathComponent("target"))
        let login = try await sender.login(username: username, password: password)
        _ = try await receiver.login(username: username, password: password)
        _ = try await sender.synchronize(store: source)
        let bytes = PDFExport.makeSamplePDF(text: "Sea breeze") + Data(repeating: 32, count: 4 * 1024 * 1024)
        let asset = try source.importAttachment(data: bytes, fileName: "wave.pdf", mime: "application/pdf")
        var metadata = CatalogMetadata(category: .book, title: "Sea")
        metadata.recommendation = "Weekend reading"
        let doc = LibraryDocument(id: id, kind: .pdf, parentId: login.rootId, name: "wave-\(id).pdf", markdown: "",
                                  pdfPath: try source.resolveAttachment(path: asset.path).path, revision: 0, localGeneration: 0,
                                  state: "active", purgeAt: nil, status: .pending, annotationsJSON: "[]",
                                  metadataJSON: try metadata.json(), pdfBlobId: asset.blobId)
        try source.saveDocument(doc, enqueue: true)
        _ = try await sender.synchronize(store: source)
        _ = try await receiver.synchronize(store: target)
        let entry = try XCTUnwrap(target.loadDocument(id: id))
        XCTAssertEqual(entry.catalog.recommendation, metadata.recommendation)
        XCTAssertNil(entry.pdfPath)
        let fetched = try await receiver.downloadOpenedDocument(entry, store: target)
        XCTAssertTrue(fetched)
        let local = try XCTUnwrap(target.loadDocument(id: id))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(local.pdfPath))), bytes)
        let repeated = try await receiver.downloadOpenedDocument(local, store: target)
        XCTAssertFalse(repeated)
    }
}

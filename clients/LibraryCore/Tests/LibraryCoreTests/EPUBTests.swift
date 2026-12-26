import Foundation
import XCTest
import ZIPFoundation
@testable import LibraryCore

final class EPUBTests: XCTestCase, @unchecked Sendable {
    private func book(legacy: Bool = false, extra: [String: String] = [:], metadata: String = "") throws -> Data {
        let archive = try Archive(data: Data(), accessMode: .create, pathEncoding: nil)
        let legacyNav = #"<item id="toc" href="toc.ncx" media-type="application/x-dtbncx+xml"/>"#
        let modernNav = #"<item id="toc" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#
        var entries = [
            "mimetype": EPUBBook.mime,
            "META-INF/container.xml": #"<container><rootfiles><rootfile full-path="OPS/book.opf"/></rootfiles></container>"#,
            "OPS/book.opf": """
            <package xmlns:dc="http://purl.org/dc/elements/1.1/">
            <metadata><dc:title>山与河流</dc:title><dc:creator>林小一</dc:creator>\(metadata)</metadata>
            <manifest>
              <item id="last" href="s/end.xhtml" media-type="application/xhtml+xml"/>
              <item id="first" href="s/第一%20章.xhtml" media-type="application/xhtml+xml"/>
              <item id="jpg" href="images/leaf.jpg" properties="cover-image" media-type="image/jpeg"/>
              \(legacy ? legacyNav : modernNav)
            </manifest>
            <spine toc="toc"><itemref idref="first"/><itemref idref="last"/></spine>
            </package>
            """,
            "OPS/s/第一 章.xhtml": """
            <!DOCTYPE html>
            <html><head><title>不可见</title></head>
            <body><h1>山脚</h1><p id="first">岸边的<em>树</em>。&nbsp;风吹过。</p>
            <script>broken()</script><p hidden="hidden">不可见</p>
            <img src="../images/leaf.jpg" alt="树叶"/><img src="https://example.invalid/a.jpg"/>
            <blockquote>水声</blockquote></body></html>
            """,
            "OPS/s/end.xhtml": "<html><body><p>最后一页</p></body></html>",
            "OPS/nav.xhtml": """
            <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol>
              <li><a href="s/第一%20章.xhtml#first">第一章</a></li>
              <li><a href="s/end.xhtml">尾声</a></li>
              <li><a href="https://example.invalid/">外部链接</a></li>
            </ol></nav></body></html>
            """,
            "OPS/toc.ncx": """
            <ncx><navMap><navPoint><navLabel><text>第一章</text></navLabel>
            <content src="s/第一%20章.xhtml#first"/>
            <navPoint><navLabel><text>尾声</text></navLabel><content src="s/end.xhtml"/></navPoint>
            </navPoint></navMap></ncx>
            """,
            "OPS/images/leaf.jpg": "placeholder"
        ]
        entries.merge(extra) { _, new in new }
        for key in entries.keys.sorted() {
            let data = Data(entries[key]!.utf8)
            try archive.addEntry(with: key, type: .file, uncompressedSize: Int64(data.count),
                                 compressionMethod: key == "mimetype" ? .none : .deflate) { position, size in
                let start = Int(position)
                return data.subdata(in: start..<(start + size))
            }
        }
        return try XCTUnwrap(archive.data)
    }

    func testEPUB2And3SpineNavigationTextAndLocalImages() async throws {
        for legacy in [true, false] {
            let volume = try EPUBBook(data: book(legacy: legacy))
            XCTAssertEqual(volume.title, "山与河流")
            XCTAssertEqual(volume.authors, ["林小一"])
            XCTAssertEqual(volume.sections.map(\.title), ["第一章", "尾声"])
            XCTAssertEqual(volume.contents.first?.fragment, "first")
            XCTAssertEqual(volume.contents.count, 2)
            XCTAssertEqual(volume.cover, "OPS/images/leaf.jpg")
            let first = try await volume.chapter(0)
            XCTAssertEqual(first.blocks.map(\.text), ["山脚", "岸边的树。 风吹过。", "树叶", "水声"])
            XCTAssertEqual(first.blocks[2].image, volume.cover)
            XCTAssertEqual(first.anchors["first"], 1)
            let last = try await volume.chapter(1)
            XCTAssertEqual(last.blocks.first?.text, "最后一页")
        }
    }

    func testRejectsInvalidFixedEncryptedAndUnsafePackages() throws {
        XCTAssertThrowsError(try EPUBBook(data: Data("fake file".utf8)))
        XCTAssertThrowsError(try EPUBBook(data: book(extra: ["mimetype": "text/html"])))
        XCTAssertThrowsError(try EPUBBook(data: book(extra: ["META-INF/encryption.xml": "<encryption/>"])))
        XCTAssertThrowsError(try EPUBBook(data: book(extra: ["../bad": "bad"])))
        XCTAssertThrowsError(try EPUBBook(data: book(extra: ["META-INF/container.xml": "<!DOCTYPE root [<!ENTITY a 'x'>]><root/>"])))
        XCTAssertThrowsError(try EPUBBook(data: book(metadata: #"<meta property="rendition:layout">pre-paginated</meta>"#)))
    }

    func testEPUBOriginalAndReadingLocationSurviveSyncAndOfflineReopen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try DocumentStore(directory: folder.appendingPathComponent("mac"))
        let data = try book()
        let asset = try store.importAttachment(data: data, fileName: "river.epub", mime: EPUBBook.mime)
        var metadata = CatalogMetadata(category: .book)
        metadata.originalFileHash = asset.sha256
        let doc = LibraryDocument(id: UUID().uuidString, kind: .epub, parentId: "root", name: "river.epub",
            markdown: "", pdfPath: try store.resolveAttachment(path: asset.path).path, revision: 0,
            localGeneration: 0, state: "active", purgeAt: nil, status: .pending, annotationsJSON: "[]",
            metadataJSON: try metadata.json(), pdfBlobId: asset.blobId)
        try store.saveDocument(doc, enqueue: true)
        XCTAssertEqual(try store.pending().first?.action, "createEPUB")
        let anchor = EPUBLocation(path: "OPS/s/第一 章.xhtml", block: 2, blockCount: 4)
        let saved = try store.recordEPUBPosition(id: doc.id, deviceID: "mac", blobID: asset.blobId,
            fileHash: asset.sha256, section: 0, sectionCount: 2, location: anchor)
        XCTAssertThrowsError(try store.recordEPUBPosition(id: doc.id, deviceID: "mac", blobID: "stale",
            fileHash: asset.sha256, section: 0, sectionCount: 2, location: anchor))
        var snapshot = saved.syncSnapshot
        XCTAssertNil(snapshot["pdfBlobId"])
        XCTAssertEqual(snapshot["epubBlobId"]?.string, asset.blobId)
        snapshot["revision"] = .integer(1)
        let target = folder.appendingPathComponent("phone")
        let phone = try DocumentStore(directory: target)
        try phone.applyRemoteSnapshotPage([snapshot])
        let catalogOnly = try XCTUnwrap(phone.loadDocument(id: doc.id))
        XCTAssertNil(catalogOnly.originalPath)
        XCTAssertEqual(catalogOnly.catalog.readingPositions.first?.epub, anchor)
        try phone.installAttachment(data: data, asset: asset)
        let path = try phone.resolveAttachment(path: asset.path).path
        try phone.rememberLocalPDFPath(id: doc.id, path: path, expectedBlobID: asset.blobId)
        let reopened = try XCTUnwrap(DocumentStore(directory: target).loadDocument(id: doc.id))
        XCTAssertEqual(try EPUBBook.read(URL(fileURLWithPath: XCTUnwrap(reopened.originalPath))), data)
        XCTAssertEqual(reopened.catalog.readingStatus, .reading)
        XCTAssertEqual(reopened.kind, .epub)
        XCTAssertEqual(reopened.catalogTitle, "river")
    }
    func testEPUBOverIsolatedHTTPOnDemandThenSyncProgressBack() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let address = env["TEST_TOKENLIBRARY_URL"], let url = URL(string: address),
              ["localhost", "127.0.0.1", "[::1]"].contains(url.host ?? ""),
              let username = env["TEST_TOKENLIBRARY_USER"], let password = env["TEST_TOKENLIBRARY_PASSWORD"] else {
            throw XCTSkip("Requires an isolated localhost service")
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let mac = try DocumentStore(directory: temp.appendingPathComponent("mac"))
        let phone = try DocumentStore(directory: temp.appendingPathComponent("phone"))
        let a = SyncClient(baseURL: url, downloadsBodies: false)
        let b = SyncClient(baseURL: url, downloadsBodies: false)
        let session = try await a.login(username: username, password: password)
        _ = try await b.login(username: username, password: password)
        _ = try await a.synchronize(store: mac)
        _ = try await b.synchronize(store: phone)
        let data = try book()
        let id = UUID().uuidString.lowercased()
        let asset = try mac.importAttachment(data: data, fileName: "book.epub", mime: EPUBBook.mime)
        var metadata = CatalogMetadata(category: .book)
        metadata.originalFileHash = asset.sha256
        let doc = LibraryDocument(id: id, kind: .epub, parentId: session.rootId, name: "\(id).epub",
            markdown: "", pdfPath: try mac.resolveAttachment(path: asset.path).path, revision: 0,
            localGeneration: 0, state: "active", purgeAt: nil, status: .pending, annotationsJSON: "[]",
            metadataJSON: try metadata.json(), pdfBlobId: asset.blobId)
        _ = try mac.createDocument(doc)
        _ = try await a.synchronize(store: mac)
        _ = try await b.synchronize(store: phone)
        let item = try XCTUnwrap(phone.loadDocument(id: id))
        XCTAssertEqual(item.kind, .epub)
        XCTAssertNil(item.originalPath)
        let fetched = try await b.downloadOpenedDocument(item, store: phone)
        XCTAssertTrue(fetched)
        let local = try XCTUnwrap(phone.loadDocument(id: item.id))
        let bytes = try EPUBBook.read(URL(fileURLWithPath: XCTUnwrap(local.originalPath)))
        XCTAssertEqual(bytes, data)
        let volume = try EPUBBook(data: bytes)
        let chapter = try await volume.chapter(0)
        let anchor = EPUBLocation(path: volume.sections[0].path, block: 2, blockCount: chapter.blocks.count)
        try phone.recordEPUBPosition(id: id, deviceID: "phone", blobID: asset.blobId, fileHash: asset.sha256,
                                     section: 0, sectionCount: 2, location: anchor)
        _ = try await b.synchronize(store: phone)
        _ = try await a.synchronize(store: mac)
        XCTAssertEqual(try mac.loadDocument(id: id)?.catalog.readingPositions.first?.epub, anchor)
        XCTAssertTrue(try phone.pending().isEmpty)
    }
}

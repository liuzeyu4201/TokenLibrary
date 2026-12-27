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
    func testSelectedTextUsesExactUTF16RangeAndRejectsChangedOriginals() throws {
        let text = "河流🌿河流"
        let chapter = EPUBChapter(blocks: [EPUBBlock(style: .body, text: text, image: nil)], anchors: [:])
        let selected = NSRange(location: 4, length: 2)
        let mark = try XCTUnwrap(EPUBMark(fileHash: "hash", path: "a", block: 0, chapter: chapter, selection: selected))
        XCTAssertEqual(mark.quote, "河流")
        XCTAssertEqual(mark.range(fileHash: "hash", path: "a", chapter: chapter), selected)
        XCTAssertNil(mark.range(fileHash: "new", path: "a", chapter: chapter))
        XCTAssertNil(mark.range(fileHash: "hash", path: "b", chapter: chapter))
        XCTAssertNil(mark.location.range(of: mark.quote, in: "河流🌿山林"))
        XCTAssertNil(EPUBLocation(path: "a", block: 0, blockCount: 1).range(of: mark.quote, in: text))
        XCTAssertNil(EPUBLocation(path: "a", block: 0, blockCount: 1, utf16Offset: Int.max).range(of: mark.quote, in: text))
        for range in [NSRange(location: 2, length: 1), NSRange(location: 3, length: 1), NSRange(location: 0, length: 0), NSRange(location: NSNotFound, length: 5)] {
            XCTAssertNil(EPUBMark(fileHash: "hash", path: "a", block: 0, chapter: chapter, selection: range))
        }
    }

    func testEPUBMarksPersistSynchronizeAndMergeByIdentity() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = try book()
        let volume = try EPUBBook(data: data)
        let chapter = try await volume.chapter(0)
        let mac = try DocumentStore(directory: folder.appendingPathComponent("mac"))
        let phone = try DocumentStore(directory: folder.appendingPathComponent("phone"))
        let asset = try mac.importAttachment(data: data, fileName: "river.epub", mime: EPUBBook.mime)
        var metadata = CatalogMetadata(category: .book)
        metadata.originalFileHash = asset.sha256
        let doc = LibraryDocument(id: UUID().uuidString.lowercased(), kind: .epub, parentId: "root", name: "river.epub",
            markdown: "", pdfPath: try mac.resolveAttachment(path: asset.path).path, revision: 1,
            localGeneration: 0, state: "active", purgeAt: nil, status: .savedLocal, annotationsJSON: "[]",
            metadataJSON: try metadata.json(), pdfBlobId: asset.blobId)
        try mac.saveDocument(doc, enqueue: false)
        try phone.applyRemoteSnapshotPage([doc.syncSnapshot])
        let path = volume.sections[0].path
        let first = try XCTUnwrap(EPUBMark(fileHash: asset.sha256, path: path, block: 1, chapter: chapter, selection: NSRange(location: 0, length: 4)))
        XCTAssertEqual(first.quote, "岸边的树")
        XCTAssertNil(EPUBMark(fileHash: asset.sha256, path: path, block: 2, chapter: chapter, selection: NSRange(location: 0, length: 2)))
        var second = try XCTUnwrap(EPUBMark(fileHash: asset.sha256, path: path, block: 3, chapter: chapter, selection: NSRange(location: 0, length: 2)))
        second.comment = "听见了水声"
        try mac.changeEPUBMark(id: doc.id, blobID: asset.blobId, from: nil, to: first)
        try phone.changeEPUBMark(id: doc.id, blobID: asset.blobId, from: nil, to: second)
        let local = try XCTUnwrap(mac.loadDocument(id: doc.id))
        let remote = try XCTUnwrap(phone.loadDocument(id: doc.id))
        let merge = SnapshotMerger.merge(base: doc.syncSnapshot, local: local.syncSnapshot, remote: remote.syncSnapshot)
        XCTAssertFalse(merge.hasConflict)
        XCTAssertEqual(merge.snapshot["metadata"]?.object?["epubMarks"]?.object?.count, 2)
        XCTAssertNil(merge.snapshot["annotations"])
        var merged = merge.snapshot
        merged["revision"] = .integer(2)
        let url = folder.appendingPathComponent("reader")
        let reader = try DocumentStore(directory: url)
        try reader.applyRemoteSnapshotPage([merged])
        try reader.recordEPUBPosition(id: doc.id, deviceID: "reader", blobID: asset.blobId, fileHash: asset.sha256,
                                      section: 0, sectionCount: 2, location: EPUBLocation(path: path, block: 1, blockCount: 4))
        XCTAssertEqual(try reader.loadDocument(id: doc.id)?.epubMarks, [first, second])
        var edit = first
        edit.comment = "记下一句话"
        edit.color = .green
        try reader.changeEPUBMark(id: doc.id, blobID: asset.blobId, from: first, to: edit)
        XCTAssertThrowsError(try reader.changeEPUBMark(id: doc.id, blobID: asset.blobId, from: first, to: nil))
        XCTAssertThrowsError(try reader.changeEPUBMark(id: doc.id, blobID: "stale", from: edit, to: nil))
        try reader.changeEPUBMark(id: doc.id, blobID: asset.blobId, from: second, to: nil)
        let reopened = try XCTUnwrap(DocumentStore(directory: url).loadDocument(id: doc.id))
        XCTAssertEqual(reopened.epubMarks, [edit])
        XCTAssertEqual(reopened.catalog.readingPositions.count, 1)
        XCTAssertEqual(try reader.pending().first?.action, "updateDocument")
        XCTAssertEqual(try EPUBBook.read(URL(fileURLWithPath: XCTUnwrap(local.originalPath))), data)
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
        let highlight = try XCTUnwrap(EPUBMark(fileHash: asset.sha256, path: anchor.path, block: 1,
            chapter: chapter, selection: NSRange(location: 3, length: 1)))
        var annotation = try XCTUnwrap(EPUBMark(fileHash: asset.sha256, path: anchor.path, block: 3,
            chapter: chapter, selection: NSRange(location: 0, length: 2), color: .blue))
        annotation.comment = "这一段的声音"
        // Each device adds its first mark before it can see the other device's changes.
        try mac.changeEPUBMark(id: id, blobID: asset.blobId, from: nil, to: highlight)
        try phone.changeEPUBMark(id: id, blobID: asset.blobId, from: nil, to: annotation)
        try phone.recordEPUBPosition(id: id, deviceID: "phone", blobID: asset.blobId, fileHash: asset.sha256,
                                     section: 0, sectionCount: 2, location: anchor)
        _ = try await b.synchronize(store: phone)
        _ = try await a.synchronize(store: mac)
        _ = try await b.synchronize(store: phone)
        XCTAssertEqual(try mac.loadDocument(id: id)?.catalog.readingPositions.first?.epub, anchor)
        XCTAssertEqual(try mac.loadDocument(id: id)?.epubMarks, [highlight, annotation])
        XCTAssertEqual(try phone.loadDocument(id: id)?.epubMarks, [highlight, annotation])
        try mac.changeEPUBMark(id: id, blobID: asset.blobId, from: highlight, to: nil)
        var edited = annotation
        edited.comment = "水声与风声"
        try phone.changeEPUBMark(id: id, blobID: asset.blobId, from: annotation, to: edited)
        _ = try await a.synchronize(store: mac)
        _ = try await b.synchronize(store: phone)
        _ = try await a.synchronize(store: mac)
        XCTAssertEqual(try mac.loadDocument(id: id)?.epubMarks, [edited])
        XCTAssertEqual(try phone.loadDocument(id: id)?.epubMarks, [edited])
        XCTAssertTrue(try mac.pending().isEmpty)
        XCTAssertTrue(try phone.pending().isEmpty)
    }
}

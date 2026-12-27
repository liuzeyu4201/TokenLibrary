import XCTest
@testable import LibraryCore
@testable import LibraryUI

@MainActor final class ReadingNotesTests: XCTestCase {
    func testCopiedEPUBLinkPinsExactRangeAndRejectsStaleText() throws {
        let text = "水边 🌿 水边"
        let chapter = EPUBChapter(blocks: [EPUBBlock(style: .body, text: text, image: nil)], anchors: [:])
        let hash = BlobIntegrity.sha256(Data("fixture".utf8))
        let selected = (text as NSString).range(of: "水边", options: .backwards)
        let mark = try XCTUnwrap(EPUBMark(fileHash: hash, path: "甲.xhtml", block: 0, chapter: chapter, selection: selected))
        let link = try XCTUnwrap(ReadingLink(bookID: "river", title: "第一节", section: 3, mark: mark))
        let value = try XCTUnwrap(URLComponents(url: link.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value)
        let passage = try XCTUnwrap(EPUBPassage(value))
        XCTAssertEqual(passage.section, 3)
        XCTAssertEqual(passage.range, selected)
        XCTAssertEqual(passage.resolve(hash: hash, path: "甲.xhtml", chapter: chapter)?.location, mark.location)
        XCTAssertNil(passage.resolve(hash: "another-file", path: "甲.xhtml", chapter: chapter))
        let changed = EPUBChapter(blocks: [EPUBBlock(style: .body, text: "水边 🌿 岸边", image: nil)], anchors: [:])
        XCTAssertNil(passage.resolve(hash: hash, path: "甲.xhtml", chapter: changed))
        XCTAssertNil(EPUBPassage(value.replacingOccurrences(of: "v1.3.", with: "v1.-2.")))
        XCTAssertNil(EPUBPassage("v1.3.0.\(Int.max).1.\(hash).\(hash)"))
    }

    func testNavigatingFromSideAndStandaloneNote() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let model = try AppModel(directory: root, preferences: defaults, restoreSavedSession: false, homeServer: nil, homeLogin: nil)
        let hash = BlobIntegrity.sha256(Data("fixture".utf8))
        var metadata = CatalogMetadata(category: .book)
        metadata.originalFileHash = hash
        func makeBook(_ id: String, kind: DocKind) throws -> LibraryDocument {
            try model.store.createDocument(LibraryDocument(id: id, kind: kind, parentId: "root", name: id, markdown: "",
                pdfPath: nil, revision: 0, localGeneration: 0, state: "active", purgeAt: nil, status: .pending,
                annotationsJSON: "[]", metadataJSON: try metadata.json()))
        }
        let book = try makeBook("river", kind: .epub)
        let pdf = try makeBook("bridge", kind: .pdf)
        let note = try model.store.createNotebookItem(title: "河岸", home: .book(book.id), rootID: "root")
        let chapter = EPUBChapter(blocks: [EPUBBlock(style: .body, text: "岸边", image: nil)], anchors: [:])
        let mark = try XCTUnwrap(EPUBMark(fileHash: hash, path: "one", block: 0, chapter: chapter, selection: NSRange(location: 0, length: 2)))
        let url = try XCTUnwrap(ReadingLink(bookID: book.id, title: "第一节", section: 0, mark: mark)).url
        model.reload()
        model.openDocument(book)
        model.openDocumentLink(url, from: note)
        let first = try XCTUnwrap(model.epubRequest)
        XCTAssertEqual(model.selectedId, book.id)
        XCTAssertNil(model.sourceReturnNote)
        model.openDocumentLink(url, from: note)
        XCTAssertNotEqual(first.id, model.epubRequest?.id)
        model.openDocument(note)
        XCTAssertNil(model.epubRequest)
        model.openDocumentLink(url)
        XCTAssertEqual(model.selectedId, book.id)
        XCTAssertEqual(model.sourceReturnNote?.id, note.id)
        model.returnToReadingNote()
        XCTAssertEqual(model.selectedId, note.id)
        let pdfLink = try XCTUnwrap(ReadingLink(bookID: pdf.id, title: "木桥", page: 8, hash: hash))
        model.openDocument(pdf)
        model.openDocumentLink(pdfLink.url, from: note)
        XCTAssertEqual(model.pdfNavigationRequest?.pageIndex, 7)
        XCTAssertEqual(model.selectedId, pdf.id)
    }
}

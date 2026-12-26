import Foundation
import XCTest
import LibraryCore
@testable import LibraryUI

final class FamilyShelfTests: XCTestCase {
    private func book(_ id: String, _ metadata: CatalogMetadata = .init()) throws -> LibraryDocument {
        LibraryDocument(id: id, kind: .pdf, parentId: "root", name: "\(id).pdf", markdown: "",
                        pdfPath: nil, revision: 1, localGeneration: 0, state: "active", purgeAt: nil,
                        status: .synced, annotationsJSON: "[]", metadataJSON: try metadata.json())
    }

    func testThreeDestinationsKeepUnclassifiedFilesAndSeparatePlainNotes() throws {
        XCTAssertEqual(ShelfTab.allCases.map { $0.label.0 }, ["书架", "文件夹", "笔记", "找书"])
        var recent = CatalogMetadata()
        recent.importedAt = Date(timeIntervalSince1970: 40)
        recent.inbox = true
        recent.topicIDs = ["topic"]
        var note = try book("journal", recent)
        note.kind = .md
        let index = try ShelfIndex([book("old"), book("new", recent), note])
        XCTAssertEqual(index.results(for: .all).map(\.id), ["new", "old"])
        XCTAssertEqual(index.notes.map(\.id), ["journal"])
        XCTAssertEqual(Set(index.results(for: .topic("topic")).map(\.id)), ["new", "journal"])
        XCTAssertEqual(Set(index.results(for: .inbox).map(\.id)), ["new", "journal"])
        XCTAssertNil(index.resume)
    }

    func testEPUBHasItsOwnFilterAndResumesBySectionAndParagraph() throws {
        var metadata = CatalogMetadata(category: .book)
        metadata.authors = ["林澈"]
        metadata.readingStatus = .reading
        metadata.originalFileHash = "original"
        var position = CatalogReadingPosition(deviceID: "phone", pageIndex: 1, totalPages: 3, fileHash: "original")
        position.epub = EPUBLocation(path: "chapters/two.xhtml", block: 5, blockCount: 10)
        metadata.readingPositions = [position]
        var epub = try book("novel", metadata)
        epub.kind = .epub
        epub.name = "逆流的夏天.epub"
        let index = try ShelfIndex([epub, book("reference")])
        let resume = try XCTUnwrap(index.resume)
        XCTAssertEqual(resume.fraction, 0.5)
        XCTAssertEqual(resume.title, "逆流的夏天")
        XCTAssertEqual(resume.position?.summary, "第 2 / 3 节")
        XCTAssertTrue(index.notes.isEmpty)
        let results = DirectoryListing(index: index, location: "root", sort: .name, filter: .epub,
                                       query: "林澈", local: false, hits: [], unresolved: [])
        XCTAssertEqual(results.matches.map(\.id), ["novel"])
        XCTAssertEqual(results.counts[.epub], 1)
        XCTAssertNil(results.counts[.note])
    }

    func testOnlyPDFWithValidReadingPositionAppearsInResumeCard() throws {
        var metadata = CatalogMetadata(category: .book)
        metadata.readingStatus = .reading
        metadata.readingPositions = [.init(deviceID: "mac", pageIndex: 1, totalPages: 5, fileHash: "v1")]
        let valid = try book("active", metadata)
        var note = try book("note", metadata)
        note.kind = .md
        metadata.originalFileHash = "v2"
        let changed = try book("changed", metadata)
        XCTAssertNil(ShelfIndex([note,changed]).resume)
        XCTAssertEqual(ShelfIndex([note,valid,changed]).resume?.id, valid.id)
    }

    func testReadingStatusDistinguishesUnreadFromExplicitWishes() throws {
        var metadata = CatalogMetadata()
        XCTAssertEqual(ShelfReadingChoice(metadata), .unread)
        for choice in [ShelfReadingChoice.wanted, .reading, .finished, .reference, .wanted, .unread] {
            choice.apply(to: &metadata)
            XCTAssertEqual(ShelfReadingChoice(metadata), choice)
            let index = try ShelfIndex([book("test", metadata)])
            XCTAssertEqual(index.wanted.count, choice == .wanted ? 1 : 0)
            XCTAssertEqual(index.finished.count, choice == .finished ? 1 : 0)
            XCTAssertEqual(index.reading.count, choice == .reading ? 1 : 0)
        }
    }

    func testOldBooksAreNotImplicitlyWantedAndInactiveItemsStayOffTheShelf() throws {
        var wanted = CatalogMetadata()
        wanted.wantToRead = true
        wanted.importedAt = Date()
        var removed = try book("removed", wanted)
        removed.state = "trashed"
        var archived = wanted
        archived.archived = true
        let shelf = try ShelfIndex([book("original"), removed, book("archived", archived), book("wanted", wanted)])
        XCTAssertEqual(shelf.books.map(\.title), ["wanted", "original"])
        XCTAssertEqual(shelf.wanted.map(\.id), ["wanted"])
        XCTAssertTrue(shelf.downloaded.isEmpty)
        XCTAssertEqual(shelf.results(for: .archived).map(\.id), ["archived"])
        XCTAssertNotNil(shelf.items["archived"])
        XCTAssertNil(shelf.items["removed"])
    }

    func testResumeUsesLatestVerifiedPositionAcrossDevicesAndRejectsReplacedFile() throws {
        var m = CatalogMetadata(category: .book)
        m.readingStatus = .reading
        m.originalFileHash = "match"
        m.readingPositions = [
            .init(deviceID: "tablet", pageIndex: 9, totalPages: 20, fileHash: "match", updatedAt: Date(timeIntervalSince1970: 20)),
            .init(deviceID: "mac", pageIndex: 7, totalPages: 20, fileHash: "match", updatedAt: Date(timeIntervalSince1970: 10)),
            .init(deviceID: "other", pageIndex: 15, totalPages: 20, fileHash: "old", updatedAt: Date(timeIntervalSince1970: 30)),
            .init(deviceID: "bad", pageIndex: 20, totalPages: 20, fileHash: "match", updatedAt: Date(timeIntervalSince1970: 40))
        ]
        let current = try book("active", m)
        m.originalFileHash = "replacement"
        let shelf = try ShelfIndex([book("changed", m), current])
        XCTAssertEqual(shelf.reading.first?.id, current.id)
        XCTAssertEqual(shelf.reading.first?.fraction, 0.5)
        XCTAssertNil(shelf.reading.last?.position)
    }

    func testRecommendationRemovalPreservesUnknownMetadataAndProgressClearsWish() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try DocumentStore(directory: directory)
        var item = try book(UUID().uuidString)
        item.metadataJSON = #"{"future":"preserve"}"#
        try store.saveDocument(item, enqueue: false)
        let added = try store.updateCatalog(id: item.id) {
            $0.wantToRead = true
            $0.recommendation = "给周末的你"
            $0.recommendedAt = Date()
        }
        XCTAssertEqual(ShelfIndex([added]).books.first?.metadata.recommendation, "给周末的你")
        let read = try store.recordCatalogReadingPosition(id: item.id, deviceID: "test", pageIndex: 2, totalPages: 10, fileHash: "v1")
        XCTAssertNil(read.catalog.wantToRead)
        XCTAssertEqual(read.catalog.readingStatus, .reading)
        let removed = try store.updateCatalog(id: item.id) {
            $0.recommendation = nil
            $0.recommendedAt = nil
        }
        XCTAssertNil(ShelfIndex([removed]).books.first?.metadata.recommendation)
        XCTAssertNil(removed.catalog.recommendedAt)
        XCTAssertTrue(removed.metadataJSON.contains("preserve"))
        XCTAssertEqual(removed.catalog.readingPositions.first?.pageIndex, 2)
    }
}

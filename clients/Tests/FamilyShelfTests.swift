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

    func testFeaturedPrefersReadingThenRecentBooksAndNeverDuplicatesNotes() throws {
        var recent = CatalogMetadata()
        recent.importedAt = Date(timeIntervalSince1970: 40)
        var current = CatalogMetadata()
        current.category = .book
        current.readingStatus = .reading
        var note = try book("in-progress", current)
        note.kind = .md
        var journal = try book("journal")
        journal.kind = .md
        let books = try [book("older"), book("recent", recent), note, journal]
        XCTAssertEqual(ShelfIndex(books).featured.map(\.id), ["in-progress", "recent", "older", "journal"])
        let full = try ShelfIndex(books + (1...8).map { try book("extra-\($0)") }).featured
        XCTAssertEqual(full.count, 5)
        XCTAssertEqual(Set(full.map(\.id)).count, 5)
        XCTAssertTrue(ShelfIndex().featured.isEmpty)
    }

    func testFanWrapsInBothDirectionsWithOneCenterAndNoOverlappingSlots() {
        for count in 1...5 {
            for focus in 0..<count {
                let slots = (0..<count).map { BookFan.slot($0, focus: focus, count: count) }
                XCTAssertEqual(slots[focus], 0)
                XCTAssertEqual(Set(slots).count, count)
                XCTAssertTrue(slots.allSatisfy { abs($0) <= 2 })
                let next = BookFan.step(1, from: focus, count: count)
                XCTAssertEqual(next, focus == count - 1 ? 0 : focus + 1)
                XCTAssertEqual(BookFan.step(-1, from: next, count: count), focus)
            }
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
        XCTAssertTrue(shelf.recommended.isEmpty)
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
        XCTAssertEqual(ShelfIndex([added]).recommended.first?.metadata.recommendation, "给周末的你")
        let read = try store.recordCatalogReadingPosition(id: item.id, deviceID: "test", pageIndex: 2, totalPages: 10, fileHash: "v1")
        XCTAssertNil(read.catalog.wantToRead)
        XCTAssertEqual(read.catalog.readingStatus, .reading)
        let removed = try store.updateCatalog(id: item.id) {
            $0.recommendation = nil
            $0.recommendedAt = nil
        }
        XCTAssertTrue(ShelfIndex([removed]).recommended.isEmpty)
        XCTAssertNil(removed.catalog.recommendedAt)
        XCTAssertTrue(removed.metadataJSON.contains("preserve"))
        XCTAssertEqual(removed.catalog.readingPositions.first?.pageIndex, 2)
    }
}

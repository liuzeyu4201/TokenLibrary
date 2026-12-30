import Foundation
import XCTest
import LibraryCore
@testable import LibraryUI

final class FamilyShelfTests: XCTestCase {
    private final class TestKeys: PersonalKeyStorage {
        var saved: PersonalKeys?
        func read() throws -> PersonalKeys? { saved }
        func save(_ keys: PersonalKeys, replacing: Bool) throws {
            guard replacing == (saved != nil) else { throw PersonalError.locked }
            saved = keys
        }
        func remove(space: UUID) { if saved?.space == space { saved = nil } }
    }

    @MainActor func testPeopleOpenDirectlyAndRemainPairableUntilFirstWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: root.lastPathComponent)
        }
        let keys = TestKeys()
        let controller = PeopleController(preferences: defaults, storage: { _ in keys })
        controller.configure(root: root, client: nil, local: true)
        await controller.openIfNeeded()
        XCTAssertTrue(controller.unlocked)
        XCTAssertFalse(controller.authorized)
        XCTAssertFalse(controller.canErase)
        XCTAssertNil(keys.saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

        XCTAssertFalse(controller.save([PersonalItem(.person, title: "")]))
        XCTAssertNil(keys.saved)
        XCTAssertFalse(controller.authorized)
        let person = PersonalItem(.person, title: "测试人物")
        XCTAssertTrue(controller.save([person]))
        let original = try XCTUnwrap(keys.saved)
        XCTAssertTrue(controller.canErase)
        controller.lock()
        await controller.openIfNeeded()
        XCTAssertEqual(controller.library[person.id]?.title, person.title)
        XCTAssertEqual(keys.saved, original)

        controller.lockManually()
        let relaunched = PeopleController(preferences: defaults, storage: { _ in keys })
        relaunched.configure(root: root, client: nil, local: true)
        await relaunched.openIfNeeded()
        XCTAssertTrue(relaunched.manuallyLocked)
        XCTAssertFalse(relaunched.unlocked)
        XCTAssertTrue(relaunched.library.items.isEmpty)
        XCTAssertFalse(relaunched.save([person]))
    }

    @MainActor func testPeopleFirstDraftSurvivesReopenAndMissingKeysAreNotReplaced() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: root.lastPathComponent)
        }
        let keys = TestKeys()
        let controller = PeopleController(preferences: defaults, storage: { _ in keys })
        controller.configure(root: root, client: nil, local: true)
        await controller.openIfNeeded()
        let draft = PersonalItem(.person, title: "测试草稿")
        controller.storeDraft(draft)
        controller.lock()
        await controller.openIfNeeded()
        XCTAssertEqual(controller.drafts, [draft])
        controller.lock()
        keys.saved = nil
        await controller.openIfNeeded()
        XCTAssertFalse(controller.unlocked)
        XCTAssertNotNil(controller.message)
        XCTAssertFalse(controller.save([draft]))
        XCTAssertNil(keys.saved)
    }

    private func book(_ id: String, _ metadata: CatalogMetadata = .init()) throws -> LibraryDocument {
        LibraryDocument(id: id, kind: .pdf, parentId: "root", name: "\(id).pdf", markdown: "",
                        pdfPath: nil, revision: 1, localGeneration: 0, state: "active", purgeAt: nil,
                        status: .synced, annotationsJSON: "[]", metadataJSON: try metadata.json())
    }

    func testShelfDestinationsKeepUnclassifiedFilesAndSeparatePlainNotes() throws {
        XCTAssertEqual(ShelfTab.allCases.map { $0.label.0 }, ["书架", "文件夹", "笔记", "找人", "找书"])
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

    @MainActor func testLockAndWorkspaceSwitchClearPrivatePresentationAndConsent() async throws {
        let controller = PeopleController()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        controller.configure(root:directory,client:nil,local:true)
        XCTAssertFalse(controller.authorized)
        XCTAssertFalse(controller.allowExternal)
        for switching in [false,true] {
            controller.selected = UUID()
            controller.presentingCapture = true
            controller.allowExternal = true
            controller.invitation = "synthetic"
            controller.message = "synthetic"
            if switching {
                controller.configure(root:directory.appendingPathComponent("another"),client:nil,local:true)
            } else { controller.lock() }
            XCTAssertNil(controller.selected)
            XCTAssertNil(controller.invitation)
            XCTAssertNil(controller.message)
            XCTAssertFalse(controller.allowExternal)
            XCTAssertFalse(controller.presentingCapture)
            XCTAssertFalse(controller.unlocked)
            XCTAssertTrue(controller.library.items.isEmpty)
            XCTAssertFalse(controller.save([PersonalItem(.person,title:"不能写入")]))
        }
    }

    @MainActor func testMovedNoteReturnsFromEPUBPreviewWithoutChangingProgress() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaults = try XCTUnwrap(UserDefaults(suiteName:root.lastPathComponent))
        defer { try? FileManager.default.removeItem(at:root); defaults.removePersistentDomain(forName:root.lastPathComponent) }
        let model = try AppModel(directory:root,preferences:defaults,restoreSavedSession:false,homeServer:nil,homeLogin:nil)
        var metadata = CatalogMetadata(category:.book)
        metadata.originalFileHash = "fixture-version"
        var saved = CatalogReadingPosition(deviceID:"desktop",pageIndex:1,totalPages:3,fileHash:"fixture-version")
        saved.epub = EPUBLocation(path:"two.xhtml",block:3,blockCount:6)
        metadata.readingPositions = [saved]
        var source = try book("test",metadata)
        source.kind = .epub
        source.name = "山间来信.epub"
        source = try model.store.createDocument(source)
        let location = EPUBLocation(path:"one.xhtml",block:2,blockCount:4)
        let note = try model.store.createCatalogNote(sourceID:source.id,quote:"摘录",fileHash:"fixture-version",insideBook:true,epub:location)
        let moved = try model.store.placeNoteItem(id:note.id,in:.unfiled)
        model.reload()
        model.openDocument(moved)
        model.openEPUBSource(source,excerpt:try XCTUnwrap(moved.catalog.excerpts.first))
        XCTAssertEqual(model.epubPreview?.epub,location)
        XCTAssertEqual(model.sourceReturnNote?.id,moved.id)
        model.returnToReadingNote()
        XCTAssertNil(model.epubPreview)
        XCTAssertEqual(model.selectedId,moved.id)
        XCTAssertEqual(try model.store.loadDocument(id:source.id)?.catalog.readingPositions.first?.epub,saved.epub)
    }

    func testNotebookTreeAndBookBoundaries() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try DocumentStore(directory:dir)
        let source = try store.createDocument(book("source"))
        let other = try store.createDocument(book("other"))
        let folder = try store.createNotebookItem(title:"田野记录",directory:true,rootID:"root")
        let regular = try store.createNotebookItem(title:"声音采集",home:.folder(folder.id),rootID:"root")
        let note = try store.createNotebookItem(title:"木桥的回声",home:.book(source.id),rootID:"root")
        let docs = try store.listDocuments()
        let index = ShelfIndex(docs)
        XCTAssertEqual(index.notes.map(\.id),[regular.id])
        XCTAssertNil(index.tree.folders[folder.id])
        XCTAssertFalse(index.tree.descendants(of:"root").contains(regular.id))
        XCTAssertFalse(index.tree.descendants(of:"root").contains(note.id))
        let inventory = try store.legacyLibraryInventory()
        for book in [source,other] {
            let candidates = CatalogDocumentSelection.candidates(in: docs, source:book, purpose:.excerptNote, inventory: inventory)
            XCTAssertEqual(candidates.contains { $0.id == note.id },book.id == source.id)
            XCTAssertTrue(candidates.contains { $0.id == regular.id })
        }
        let listing = DirectoryListing(index:index,location:"root",sort:.name,filter:.all,query:"木桥",local:false,
                                       hits:try store.searchDetails(query:"木桥"),unresolved:[])
        XCTAssertTrue(listing.matches.isEmpty)
    }

    @MainActor func testShelfEntryOnlyExpandsForCurrentBookNotes() throws {
        var epub = try book("river")
        epub.kind = .epub
        let pdf = try book("bridge")
        func note(_ id: String, home: NoteHome, archived: Bool = false) throws -> LibraryDocument {
            var metadata = CatalogMetadata(category: .note)
            metadata.noteHome = home
            metadata.sourceIDs = [pdf.id]
            metadata.archived = archived
            var item = try book(id, metadata)
            item.kind = .md
            return item
        }
        var trashed = try note("trash", home: .book(pdf.id))
        trashed.state = "trashed"
        let docs = try [epub, pdf, trashed, note("archived", home: .book(pdf.id), archived: true),
                        note("cites", home: .unfiled), note("first", home: .book(epub.id))]
        var opened: [String] = []
        var expanded: [String] = []
        func tap(_ id: String, in shelf: ShelfIndex) throws -> [String] {
            let entry = ShelfEntryAction(item: try XCTUnwrap(shelf.items[id]), index: shelf,
                                         open: { opened.append($0.id) }, expand: { expanded.append(id) })
            entry.activate()
            return entry.noteIDs
        }
        let initial = ShelfIndex(docs)
        XCTAssertEqual(try tap(epub.id, in: initial), ["first"])
        XCTAssertTrue(try tap(pdf.id, in: initial).isEmpty)
        let moved = try ShelfIndex(docs.dropLast() + [note("first", home: .book(pdf.id)), note("second", home: .book(pdf.id))])
        XCTAssertTrue(try tap(epub.id, in: moved).isEmpty)
        XCTAssertEqual(try tap(pdf.id, in: moved), ["first", "second"])
        XCTAssertEqual(opened, [pdf.id, epub.id])
        XCTAssertEqual(expanded, [epub.id, pdf.id])
    }

    func testExpandedBookKeepsItsRowAsTheShelfResizes() throws {
        let items = try (0..<9).map { ShelfItem(try book("book-\($0)")) }
        let id = items[7].id
        var metadata = CatalogMetadata(category: .note)
        metadata.noteHome = .book(id)
        var note = try book("note", metadata)
        note.kind = .md
        let docs = items.map(\.document)
        let index = ShelfIndex(docs + [note])
        for (columns, start) in [(5, 5), (3, 6), (1, 7)] {
            let expanded = try XCTUnwrap(BookExpansion(id, in: items, index: index, columns: columns))
            XCTAssertEqual(expanded.rowStart, start)
            XCTAssertEqual(expanded.position, 7)
        }
        XCTAssertNil(BookExpansion(id, in: Array(items.prefix(6)), index: index, columns: 3))
        XCTAssertNil(BookExpansion(id, in: items, index: ShelfIndex(docs), columns: 3))
    }

    func testOnlyBooksWrappingAcrossRowsNeedToCrossfade() throws {
        let items = try (0..<13).map { ShelfItem(try book("book-\($0)")) }
        var metadata = CatalogMetadata(category: .note)
        metadata.noteHome = .book(items[5].id)
        var note = try book("note", metadata)
        note.kind = .md
        let index = ShelfIndex(items.map(\.document) + [note])
        for (columns, expected) in [(4, [8, 12]), (3, [6, 9, 12]), (1, [])] {
            let selection = try XCTUnwrap(BookExpansion(items[5].id, in: items, index: index, columns: columns))
            let changed = items.indices.filter { position in
                let id = items[position].id
                let before = BookSlot(position, book: id, columns: columns, selection: nil)
                let after = BookSlot(position, book: id, columns: columns, selection: selection)
                return before.id != after.id
            }
            XCTAssertEqual(changed, expected)
        }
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

    func testReadingStatusDistinguishesUnreadFromReadingQueueAndFavoritesStayOrthogonal() throws {
        var metadata = CatalogMetadata()
        XCTAssertEqual(ShelfReadingChoice(metadata), .unread)
        for choice in [ShelfReadingChoice.queued, .reading, .reference, .queued, .unread] {
            choice.apply(to: &metadata)
            XCTAssertEqual(ShelfReadingChoice(metadata), choice)
            let index = try ShelfIndex([book("test", metadata)])
            XCTAssertEqual(index.queue.count, choice == .queued ? 1 : 0)
            XCTAssertEqual(index.reading.count, choice == .reading ? 1 : 0)
            XCTAssertTrue(index.favorites.isEmpty)
        }
        metadata.readingStatus = .reading
        metadata.favorite = true
        let both = try ShelfIndex([book("fav", metadata)])
        XCTAssertEqual(both.reading.map(\.id), ["fav"])
        XCTAssertEqual(both.favorites.map(\.id), ["fav"])
        metadata.readingStatus = .finished
        XCTAssertEqual(ShelfReadingChoice(metadata), .unread)
    }

    func testOldBooksAreNotImplicitlyQueuedAndCloudBadgeReflectsRemoteOnlyState() throws {
        var queued = CatalogMetadata()
        queued.wantToRead = true
        queued.favorite = true
        queued.importedAt = Date()
        var removed = try book("removed", queued)
        removed.state = "trashed"
        var archived = queued
        archived.archived = true
        var remoteOnly = try book("queued", queued)
        remoteOnly.pdfBlobId = "blob-remote"
        let localURL = FileManager.default.temporaryDirectory.appendingPathComponent("local-\(UUID().uuidString).pdf")
        try Data("pdf".utf8).write(to: localURL)
        defer { try? FileManager.default.removeItem(at: localURL) }
        var localCopy = try book("original")
        localCopy.pdfBlobId = "blob-local"
        localCopy.pdfPath = localURL.path
        let shelf = try ShelfIndex([localCopy, removed, book("archived", archived), remoteOnly])
        XCTAssertEqual(shelf.books.map(\.title), ["queued", "original"])
        XCTAssertEqual(shelf.queue.map(\.id), ["queued"])
        XCTAssertEqual(shelf.favorites.map(\.id), ["queued"])
        XCTAssertEqual(shelf.items["queued"]?.needsCloudDownload, true)
        XCTAssertEqual(shelf.items["original"]?.needsCloudDownload, false)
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

    func testShelfSortOrdersByCreationTimeAndLastReadTimeWithUnknownLast() throws {
        XCTAssertEqual(ShelfSort.allCases, [.createdAt, .lastReadAt])
        XCTAssertEqual(ShelfSort.createdAt.label, "创建时间")
        XCTAssertEqual(ShelfSort.lastReadAt.label, "最后阅读时间")

        var olderCreated = CatalogMetadata(category: .book, title: "旧藏新读")
        olderCreated.importedAt = Date(timeIntervalSince1970: 100)
        olderCreated.originalFileHash = "v1"
        olderCreated.readingPositions = [
            .init(deviceID: "mac", pageIndex: 3, totalPages: 10, fileHash: "v1", updatedAt: Date(timeIntervalSince1970: 500)),
            .init(deviceID: "stale", pageIndex: 8, totalPages: 10, fileHash: "old", updatedAt: Date(timeIntervalSince1970: 900))
        ]

        var newerCreated = CatalogMetadata(category: .book, title: "新藏旧读")
        newerCreated.importedAt = Date(timeIntervalSince1970: 300)
        newerCreated.readingPositions = [
            .init(deviceID: "legacy", pageIndex: 1, updatedAt: Date(timeIntervalSince1970: 400))
        ]

        var unreadNew = CatalogMetadata(category: .book, title: "新藏未读")
        unreadNew.importedAt = Date(timeIntervalSince1970: 250)

        let unreadNoDate = CatalogMetadata(category: .book, title: "无日期未读")

        let index = try ShelfIndex([
            book("unread-none", unreadNoDate),
            book("older-created", olderCreated),
            book("unread-new", unreadNew),
            book("newer-created", newerCreated)
        ])

        XCTAssertEqual(
            index.results(for: .all, sortedBy: .createdAt, ascending: false).map(\.id),
            ["newer-created", "unread-new", "older-created", "unread-none"]
        )
        XCTAssertEqual(
            index.results(for: .all, sortedBy: .createdAt, ascending: true).map(\.id),
            ["older-created", "unread-new", "newer-created", "unread-none"]
        )
        XCTAssertEqual(
            index.results(for: .all, sortedBy: .lastReadAt, ascending: false).map(\.id),
            ["older-created", "newer-created", "unread-new", "unread-none"]
        )
        XCTAssertEqual(
            index.results(for: .all, sortedBy: .lastReadAt, ascending: true).map(\.id),
            ["newer-created", "older-created", "unread-new", "unread-none"]
        )
    }
}

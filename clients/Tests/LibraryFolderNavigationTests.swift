import Foundation
import XCTest
@testable import LibraryCore
@testable import LibraryUI

@MainActor
final class LibraryFolderNavigationTests: XCTestCase {
    private func model() throws -> AppModel {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("folder-search-navigation-" + UUID().uuidString)
        let suite = "app.tokenlibrary.folder-search-tests." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        return try AppModel(directory: directory, preferences: preferences, restoreSavedSession: false)
    }

    private func seed(_ model: AppModel, kind: DocKind = .md, parent: String = "root", name: String) throws -> LibraryDocument {
        let document = LibraryDocument(id: UUID().uuidString.lowercased(), kind: kind, parentId: parent, name: name,
            markdown: kind == .md ? "正文 ordinary keyword\n" : "", pdfPath: nil, revision: 0, localGeneration: 0,
            state: "active", purgeAt: nil, status: .savedLocal, annotationsJSON: "[]")
        try model.store.saveDocument(document, enqueue: false)
        model.reload()
        return document
    }

    private func finishSearch(_ model: AppModel) async throws {
        for _ in 0..<100 {
            if !model.searching { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Search did not finish")
    }

    func testFolderSearchResultLeavesSearchAndImmediatelyDisplaysCurrentChildren() async throws {
        let model = try model()
        let folder = try seed(model, kind: .folder, name: "独特研究目录")
        let child = try seed(model, parent: folder.id, name: "目录内正文.md")
        let outside = try seed(model, name: "外部笔记.md")
        model.selectedId = outside.id
        model.searchPresented = true; model.query = "独特研究目录"
        try await finishSearch(model)
        XCTAssertEqual(model.visibleDocs().map(\.id), [folder.id])
        // Use the fresh stored name even if the search row predates a rename.
        _ = try model.store.renameDocument(id: folder.id, to: "研究目录已改名")
        XCTAssertTrue(model.openFolder(folder))
        XCTAssertEqual(model.currentFolder, folder.id); XCTAssertEqual(model.folderName, "研究目录已改名")
        XCTAssertEqual(model.visibleDocs().map(\.id), [child.id])
        XCTAssertEqual(model.query, ""); XCTAssertFalse(model.searchPresented); XCTAssertFalse(model.searching)
        XCTAssertTrue(model.searchResults.isEmpty); XCTAssertNil(model.searchCoverage); XCTAssertNil(model.selectedId)
    }

    func testDebouncedOldSearchCannotReplaceDestinationAfterFolderNavigation() async throws {
        let model = try model()
        let folder = try seed(model, kind: .folder, name: "Folder")
        let child = try seed(model, parent: folder.id, name: "inside.md")
        _ = try seed(model, name: "outside.md")
        model.searchPresented = true; model.query = "ordinary"
        XCTAssertTrue(model.searching)
        XCTAssertTrue(model.openFolder(folder))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(model.visibleDocs().map(\.id), [child.id])
        XCTAssertTrue(model.searchResults.isEmpty); XCTAssertFalse(model.searching); XCTAssertFalse(model.searchPresented)
    }

    func testOrdinaryDocumentOpenKeepsSearchListWithoutInheritingHighlighting() async throws {
        let model = try model()
        let folder = try seed(model, kind: .folder, name: "Folder")
        let note = try seed(model, parent: folder.id, name: "inside.md")
        model.searchPresented = true; model.query = "ordinary"
        try await finishSearch(model)
        model.openDocument(note)
        XCTAssertEqual(model.selectedId, note.id); XCTAssertEqual(model.currentFolder, folder.id)
        XCTAssertEqual(model.query, "ordinary"); XCTAssertEqual(model.navigationSearch, "")
        XCTAssertTrue(model.searchPresented); XCTAssertEqual(model.visibleDocs().map(\.id), [note.id])
    }

    func testDeletedFolderResultDoesNotDismissSearchOrNavigateToUnavailableLocation() async throws {
        let model = try model()
        let folder = try seed(model, kind: .folder, name: "独特待删除目录")
        model.searchPresented = true; model.query = "独特待删除目录"
        try await finishSearch(model)
        try model.store.trash(id: folder.id)
        XCTAssertFalse(model.openFolder(folder))
        XCTAssertEqual(model.currentFolder, "root"); XCTAssertEqual(model.query, "独特待删除目录")
        XCTAssertTrue(model.searchPresented); XCTAssertNotNil(model.localOperationError)
    }

    func testDeepFolderPathsAndMoveTargetsStayWithinTrustedRoot() {
        func folder(_ id: String, _ parent: String) -> LibraryDocument {
            LibraryDocument(id: id, kind: .folder, parentId: parent, name: id, markdown: "", pdfPath: nil,
                            revision: 0, localGeneration: 0, state: "active", purgeAt: nil,
                            status: .savedLocal, annotationsJSON: "[]")
        }
        let parent = folder("设计", "root")
        var docs = [parent, folder("建筑", "root"), folder("作品集", "建筑"), folder("作品", "other"),
                    folder("孤立", "missing"), folder("循环1", "循环2"), folder("循环2", "循环1")]
        for i in 1...80 { docs.append(folder("level\(i)", i == 1 ? parent.id : "level\(i - 1)")) }
        let tree = FolderIndex(docs, roots: ["root","other"])
        XCTAssertEqual(tree.path(to: "level80").count, 82)
        XCTAssertEqual(tree.descendants(of: "设计").count, 80)
        XCTAssertEqual(tree.path(to: "循环1"), [])
        XCTAssertNil(tree.root(of: "孤立"))
        XCTAssertEqual(Set(tree.moveTargets(for: parent, matching: "").map(\.name)), ["建筑", "作品集"])
        XCTAssertEqual(tree.moveTargets(for: parent, matching: "建筑 作品").map(\.name), ["作品集"])
    }

    func testScopedSearchFindsNestedMetadataAndDisambiguatesDuplicateTitles() throws {
        let model = try model()
        let folder = try seed(model, kind: .folder, name: "语言")
        let nested = try seed(model, kind: .folder, parent: folder.id, name: "当代")
        let a = try seed(model, kind: .pdf, parent: nested.id, name: "编程.pdf")
        let b = try seed(model, name: "编程.md")
        _ = try model.store.updateCatalog(id: a.id) {
            $0.authors = ["Hamilton"]; $0.tags = ["工具书"]; $0.isbn = "978-7-00123-456-7"
        }
        let index = ShelfIndex(try model.store.listDocuments(includeBodies: false))
        func find(_ q: String, local: Bool, filter: DirectoryFilter = .all) -> DirectoryListing {
            DirectoryListing(index: index, location: folder.id, sort: .name, filter: filter,
                             query: q, local: local, hits: [], unresolved: [])
        }
        XCTAssertEqual(Set(find("编程", local: false).matches.map(\.id)), [a.id, b.id])
        XCTAssertEqual(find("编程", local: true).matches.map(\.id), [a.id])
        XCTAssertEqual(find("编程", local: false, filter: .note).matches.map(\.id), [b.id])
        XCTAssertEqual(find("milton 工具", local: true).matches.map(\.id), [a.id])
        XCTAssertEqual(find("9787001234567", local: true).matches.map(\.id), [a.id])
        XCTAssertEqual(index.tree.breadcrumb(nested.id) { _ in "本机" }, "本机  /  语言  /  当代")
        XCTAssertEqual(index.tree.branches[folder.id]?.covers, [a.id])
        XCTAssertEqual(index.tree.branches[folder.id]?.total, 1)
        XCTAssertTrue(model.visitDirectory(nested.id))
        XCTAssertTrue(model.visitDirectory("root"))
        XCTAssertTrue(model.isAtRoot)
    }

    func testCountSortAndPinsSurviveRenameAndMove() throws {
        let model = try model()
        let named = try XCTUnwrap(model.newFolder(named: "摄影"))
        let doc = try XCTUnwrap(model.store.loadDocument(id: named))
        let other = try seed(model, kind: .folder, name: "艺术")
        _ = try seed(model, parent: named, name: "书.md")
        let index = ShelfIndex(model.documents)
        let result = DirectoryListing(index: index, location: "root", sort: .count, filter: .all,
                                      query: "", local: false, hits: [], unresolved: [])
        XCTAssertEqual(result.folders.first?.id, named)
        model.toggleFolderPin(named)
        model.rename(doc, to: "照片")
        XCTAssertTrue(model.move(doc, to: other.id))
        XCTAssertEqual(model.folderPins, [named])
        XCTAssertTrue(model.visitDirectory(named))
        XCTAssertEqual(model.folderName, "照片")
        XCTAssertNil(model.newFolder(named: "../bad"))
        model.toggleFolderPin(named)
        XCTAssertTrue(model.folderPins.isEmpty)
    }

    func testFullTextResultsRemainReachablePastTheFirstThousand() async throws {
        let model = try model()
        for n in 0..<1_105 {
            try model.store.localSaveOffline(markdown: "书架共用关键词 ArchiveMarker", id: "doc-\(n)",
                                             name: "作品\(n).md", parentId: "root")
        }
        model.reload()
        model.query = "ArchiveMarker"
        try await finishSearch(model)
        XCTAssertEqual(model.searchResults.count, 1_105)
        let index = ShelfIndex(model.documents)
        let result = DirectoryListing(index: index, location: "root", sort: .name, filter: .all,
                                      query: model.query, local: false, hits: model.searchResults, unresolved: [])
        XCTAssertEqual(result.matches.count, 1_105)
        let last = try XCTUnwrap(result.matches.last)
        model.selectLibraryRow(last.id)
        XCTAssertEqual(model.selectedId, last.id)
        XCTAssertEqual(model.navigationSearch, model.query)
    }
}

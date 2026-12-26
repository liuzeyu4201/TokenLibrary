import Foundation
import XCTest
@testable import LibraryCore
@testable import LibraryUI

@MainActor
final class TrashPurgeModelTests: XCTestCase {
    @MainActor private struct Fixture {
        let directory: URL
        let preferenceName: String
        let preferences: UserDefaults
        let model: AppModel
        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("trash-model-tests-\(UUID().uuidString)")
            preferenceName = "app.tokenlibrary.trash-model-tests.\(UUID().uuidString)"
            preferences = try XCTUnwrap(UserDefaults(suiteName: preferenceName))
            model = try AppModel(directory: directory, preferences: preferences, restoreSavedSession: false)
        }
        func clean() {
            preferences.removePersistentDomain(forName: preferenceName)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testLocalWorkspacePermanentDeleteAndEmptyTrashRemoveDocumentsAndMedia() async throws {
        let f = try Fixture(); defer { f.clean() }
        let folder = LibraryDocument(id: UUID().uuidString.lowercased(), kind: .folder, parentId: "root", name: "Folder", markdown: "", pdfPath: nil, revision: 0, localGeneration: 0, state: "active", purgeAt: nil, status: .savedLocal, annotationsJSON: "[]")
        let pdfAsset = try f.model.store.importAttachment(data: PDFExport.makeSamplePDF(text: "trash pdf"), fileName: "book.pdf", mime: "application/pdf")
        let pdfURL = try f.model.store.resolveAttachment(path: pdfAsset.path)
        let book = LibraryDocument(id: UUID().uuidString.lowercased(), kind: .pdf, parentId: folder.id, name: "book.pdf", markdown: "", pdfPath: pdfURL.path, revision: 0, localGeneration: 0, state: "active", purgeAt: nil, status: .savedLocal, annotationsJSON: "[]", pdfBlobId: pdfAsset.blobId)
        let loose = LibraryDocument(id: UUID().uuidString.lowercased(), kind: .md, parentId: "root", name: "loose.md", markdown: "hello", pdfPath: nil, revision: 0, localGeneration: 0, state: "active", purgeAt: nil, status: .savedLocal, annotationsJSON: "[]")

        for doc in [folder, book, loose] { try f.model.store.saveDocument(doc, enqueue: false) }
        f.model.reload()
        f.model.delete(folder)
        f.model.delete(loose)

        XCTAssertEqual(f.model.trashBatchDescendantCounts()[folder.id], 1)

        // Permanently delete folder -> deletes folder + book + PDF file on disk, leaves loose in trash.
        let ok = await f.model.permanentlyDeleteTrash(ids: [folder.id])
        XCTAssertTrue(ok)
        XCTAssertNil(f.model.trashError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pdfURL.path))
        XCTAssertEqual(f.model.documents.filter { $0.state == "trashed" }.map(\.id), [loose.id])

        // Empty remaining trash.
        let emptied = await f.model.permanentlyDeleteTrash(ids: [loose.id])
        XCTAssertTrue(emptied)
        XCTAssertTrue(f.model.documents.filter { $0.state == "trashed" }.isEmpty)
    }

    func testConnectedWorkspaceOfflineBlocksCloudPurgeButAllowsPurelyLocalPurge() async throws {
        let f = try Fixture(); defer { f.clean() }
        let server = URL(string: "https://offline-purge.invalid")!
        f.model.store = try f.model.workspaces.store(server: server, libraryId: "offline-purge")
        f.model.isLocalWorkspace = false
        f.model.session = nil
        f.model.client = nil

        let cloudDoc = LibraryDocument(id: UUID().uuidString.lowercased(), kind: .md, parentId: "root", name: "cloud.md", markdown: "cloud", pdfPath: nil, revision: 2, localGeneration: 0, state: "active", purgeAt: nil, status: .synced, annotationsJSON: "[]")
        let localDoc = LibraryDocument(id: UUID().uuidString.lowercased(), kind: .md, parentId: "root", name: "local.md", markdown: "local", pdfPath: nil, revision: 0, localGeneration: 0, state: "active", purgeAt: nil, status: .savedLocal, annotationsJSON: "[]")
        try f.model.store.saveDocument(cloudDoc, enqueue: false)
        try f.model.store.saveDocument(localDoc, enqueue: true)
        try f.model.store.trash(id: cloudDoc.id)
        try f.model.store.trash(id: localDoc.id)
        f.model.reload()

        // Cloud item while offline -> rejected with clear 7-day notice and kept intact.
        let cloudResult = await f.model.permanentlyDeleteTrash(ids: [cloudDoc.id])
        XCTAssertFalse(cloudResult)
        XCTAssertTrue(f.model.trashError?.contains("7 天") == true)
        XCTAssertEqual(try f.model.store.loadDocument(id: cloudDoc.id)?.state, "trashed")

        // Purely local never-uploaded item -> still allowed locally even while offline.
        let localResult = await f.model.permanentlyDeleteTrash(ids: [localDoc.id])
        XCTAssertTrue(localResult)
        XCTAssertNil(f.model.trashError)
        XCTAssertNil(try f.model.store.loadDocument(id: localDoc.id))
    }
}

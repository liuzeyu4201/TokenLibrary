import Foundation
import GRDB
import Markdown

/// Logical containment is independent of excerpts, relatedIDs and the file tree.
/// A nil home is a legacy file. Only an explicit move adopts it into a notebook.
public struct NoteHome: Codable, Equatable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case unfiled, folder, book }
    public let kind: Kind
    public let id: String?
    public static let unfiled = Self(kind: .unfiled, id: nil)
    public static func folder(_ id: String) -> Self { Self(kind: .folder, id: id) }
    public static func book(_ id: String) -> Self { Self(kind: .book, id: id) }
}

public extension LibraryDocument {
    var isNoteDirectory: Bool { kind == .folder && catalog.noteHome != nil }
    var isNotebookItem: Bool { (kind == .folder || kind == .md) && catalog.noteHome != nil }
}

public struct NotebookIndex: Sendable {
    public private(set) var directories: [String: LibraryDocument] = [:]
    public private(set) var homes: [String: NoteHome] = [:]
    public private(set) var children: [NoteHome: [String]] = [:]
    public private(set) var counts: [String: Int] = [:]
    public private(set) var standalone = Set<String>()
    public private(set) var attached: [String: [String]] = [:]

    public init(_ documents: [LibraryDocument] = []) {
        var books = Set<String>()
        var notes: [(String, NoteHome)] = []
        for doc in documents where doc.state == "active" && !doc.parentId.isEmpty {
            if doc.kind.isBookFile { books.insert(doc.id); continue }
            let m = doc.catalog
            if doc.kind == .folder, let home = m.noteHome {
                directories[doc.id] = doc
                homes[doc.id] = home
            } else if doc.kind == .md, !m.archived {
                notes.append((doc.id, m.noteHome ?? .unfiled))
            }
        }
        // Only show complete paths. A missing or cyclic parent must never hide a note.
        for id in directories.keys.sorted() {
            if path(id).isEmpty { homes[id] = .unfiled }
            children[homes[id] ?? .unfiled, default: []].append(id)
        }
        for key in children.keys {
            children[key]?.sort { (directories[$0]?.catalogTitle ?? "").localizedStandardCompare(directories[$1]?.catalogTitle ?? "") == .orderedAscending }
        }
        for (id, saved) in notes {
            if saved.kind == .book, let book = saved.id, books.contains(book) {
                attached[book, default: []].append(id)
                homes[id] = saved
                continue
            }
            standalone.insert(id)
            let path = saved.kind == .folder ? path(saved.id) : []
            homes[id] = path.isEmpty ? .unfiled : saved
            for parent in path { counts[parent, default: 0] += 1 }
        }
    }

    public func path(_ folder: String?) -> [String] {
        var visited = Set<String>(), result: [String] = [], cursor = folder
        while let id = cursor {
            guard visited.insert(id).inserted, directories[id] != nil, let home = homes[id] else { return [] }
            result.append(id)
            if home == .unfiled { return result.reversed() }
            guard home.kind == .folder else { return [] }
            cursor = home.id
        }
        return []
    }

    public func breadcrumb(_ folder: String) -> String {
        path(folder).compactMap { directories[$0]?.catalogTitle }.joined(separator: " / ")
    }
}

extension DocumentStore {
    /// Read just the beginning of a visible note. Shelf snapshots omit Markdown
    /// bodies, and the first heading usually repeats the note's title.
    public func notePreview(id: String) throws -> String? {
        let prefix = try db.read { db in
            try String.fetchOne(db, sql: """
                SELECT substr(markdown, 1, 512) FROM working_documents
                WHERE id = ? AND kind = 'md' AND state = 'active'
                """, arguments: [id])
        }
        guard let prefix, !prefix.isEmpty else { return nil }
        var stack: [any Markup] = [Document(parsing: prefix)]
        while let block = stack.popLast() {
            if let paragraph = block as? Paragraph {
                let text = Self.previewText(paragraph).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if !text.isEmpty { return text }
            } else {
                stack.append(contentsOf: block.children.reversed())
            }
        }
        return nil
    }

    // Swift Markdown includes inline HTML in plainText. Omit the formatting
    // tags on the shelf, but keep the same characters inside literal code.
    private static func previewText(_ item: any Markup) -> String {
        if item is InlineHTML { return "" }
        if item is any InlineContainer { return item.children.map(previewText).joined() }
        return (item as? any InlineMarkup)?.plainText ?? ""
    }

    public func noteRoot(for id: String) throws -> String {
        try db.read { try noteRoot(for: id, db: $0) }
    }
    func noteRoot(for id: String, db: Database) throws -> String {
        let all = try Row.fetchAll(db, sql: "SELECT * FROM working_documents").map(mapDoc)
        guard let root = try hierarchyRootID(for: id, documents: all, db: db),
              try trustedVirtualRootIDs(db: db).contains(root) else { throw StructureEditError.invalidFolder }
        return root
    }

    private func validateNoteHome(_ home: NoteHome, root: String, directory: Bool, id: String, name: String, db: Database) throws {
        var cursor = home, visited: Set<String> = [id]
        while cursor != .unfiled {
            guard let target = cursor.id, !target.isEmpty else { throw StructureEditError.invalidFolder }
            guard visited.insert(target).inserted else { throw StructureEditError.cycle }
            guard let container = try Row.fetchOne(db, sql: "SELECT * FROM working_documents WHERE id=?", arguments: [target]).map(mapDoc)
            else { throw StructureEditError.invalidFolder }
            try requireEditableStructure(container, db: db)
            guard try noteRoot(for: target, db: db) == root else { throw StructureEditError.crossLibrary }
            if cursor.kind == .book {
                guard !directory, cursor == home, container.kind.isBookFile, !container.catalog.archived else { throw StructureEditError.invalidFolder }
                return
            }
            guard cursor.kind == .folder, container.kind == .folder, let parent = container.catalog.noteHome else { throw StructureEditError.invalidFolder }
            cursor = parent
        }
        if directory {
            let siblings = try Row.fetchAll(db, sql: "SELECT * FROM working_documents WHERE kind='folder' AND parent_id=? AND state='active' AND id<>?", arguments: [root, id]).map(mapDoc)
            guard !siblings.contains(where: { $0.catalog.noteHome == home && FileNames.comparisonKey($0.catalogTitle) == FileNames.comparisonKey(name) }) else { throw StructureEditError.duplicateName }
        }
    }

    /// Keep the physical file at its library root so trashing a book or an old
    /// physical folder cannot destroy a note after it has been moved out.
    @discardableResult public func createNotebookItem(title: String, directory: Bool = false, home: NoteHome = .unfiled, rootID: String) throws -> LibraryDocument {
        try db.write { db in
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard FileNames.isValidStoredName(name), !name.isEmpty else { throw StructureEditError.invalidName }
            guard try trustedVirtualRootIDs(db: db).contains(rootID) else { throw StructureEditError.crossLibrary }
            let id = UUID().uuidString.lowercased()
            try validateNoteHome(home, root: rootID, directory: directory, id: id, name: name, db: db)
            var m = CatalogMetadata(category: directory ? .unclassified : .note, title: name)
            m.noteHome = home
            m.importedAt = Date()
            let doc = LibraryDocument(id: id, kind: directory ? .folder : .md, parentId: rootID,
                name: directory ? "笔记目录-" + id : name, markdown: directory ? "" : "# " + name + "\n\n",
                pdfPath: nil, revision: 0, localGeneration: 0, state: "active", purgeAt: nil, status: .pending,
                annotationsJSON: "[]", metadataJSON: try m.json())
            return try createDocument(doc, deduplicateName: true, db: db)
        }
    }

    @discardableResult public func placeNoteItem(id: String, in home: NoteHome, title: String? = nil, expectedHome: NoteHome? = nil, expectedGeneration: Int64? = nil) throws -> LibraryDocument {
        try db.write { db in
            guard var doc = try Row.fetchOne(db, sql: "SELECT * FROM working_documents WHERE id=?", arguments: [id]).map(mapDoc) else { throw StoreError.notFound }
            try requireEditableStructure(doc, db: db)
            let before = doc.catalog
            guard (doc.kind == .md || doc.isNoteDirectory), !before.archived, !doc.parentId.isEmpty else { throw StructureEditError.unavailableDocument }
            if let expectedGeneration, doc.localGeneration != expectedGeneration { throw CatalogError.invalidMetadata }
            if let expectedHome, before.noteHome != expectedHome { throw CatalogError.invalidMetadata }
            let root = try noteRoot(for: id, db: db)
            let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? doc.catalogTitle
            if title != nil && (!FileNames.isValidStoredName(name) || name.isEmpty) { throw StructureEditError.invalidName }
            try validateNoteHome(home, root: root, directory: doc.kind == .folder, id: id, name: name, db: db)
            var metadata = before
            metadata.noteHome = home
            if title != nil || doc.parentId != root { metadata.title = name }
            if doc.parentId != root {
                let taken = try String.fetchAll(db, sql: "SELECT name FROM working_documents WHERE parent_id=? AND state='active'", arguments: [root])
                doc.name = FileNames.availableName(doc.name, kind: doc.kind, takenKeys: Set(taken.map(FileNames.comparisonKey)))
                doc.parentId = root
            } else if metadata == before { return doc }
            doc.metadataJSON = try metadata.jsonChanges(from: before, preserving: doc.metadataJSON)
            _ = try saveDocument(doc, enqueue: true, expectedGeneration: doc.localGeneration, db: db)
            guard let saved = try Row.fetchOne(db, sql: "SELECT * FROM working_documents WHERE id=?", arguments: [id]).map(mapDoc) else { throw StoreError.notFound }
            return saved
        }
    }
}

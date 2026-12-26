import Foundation
import LibraryCore

/// Built with the shelf snapshot, off the UI thread. Each folder owns a
/// contiguous range of descendants. Paths are materialized only for visible rows.
struct FolderIndex: Sendable {
    struct Branch: Sendable {
        var folders: [String] = []
        var files: [String] = []
        var total = 0
        var covers: [String] = []
        var latest: Date?
    }

    private(set) var branches: [String: Branch] = [:]
    private(set) var folders: [String: LibraryDocument] = [:]
    private var ranges: [String: Range<Int>] = [:]
    private var order: [String] = []
    private var rootByFolder: [String: String] = [:]

    init(_ documents: [LibraryDocument] = [], roots: [String] = ["root"],
         metadata: [String: ShelfItem] = [:]) {
        for doc in documents where doc.state == "active" && !doc.parentId.isEmpty {
            if Task.isCancelled { return }
            if doc.isNotebookItem { continue }
            if doc.kind == .folder {
                guard !doc.isCatalogTopic else { continue }
                folders[doc.id] = doc
                branches[doc.parentId, default: Branch()].folders.append(doc.id)
            } else {
                branches[doc.parentId, default: Branch()].files.append(doc.id)
            }
        }

        // Walk only from known roots. Orphans and cycles stay out of the move
        // picker, while the separate recovery list still exposes their files.
        for root in roots where !root.isEmpty && folders[root] == nil {
            var stack: [(String, Int?)] = [(root, nil)]
            while let (id, start) = stack.popLast() {
                if Task.isCancelled { return }
                if let start {
                    ranges[id] = start..<order.count
                    var branch = branches[id] ?? Branch()
                    branch.total = branch.files.count
                    for file in branch.files {
                        if let date = metadata[file]?.metadata.importedAt {
                            branch.latest = max(branch.latest ?? date, date)
                        }
                        if branch.covers.count < 3 { branch.covers.append(file) }
                    }
                    for child in branch.folders {
                        guard let childBranch = branches[child] else { continue }
                        branch.total += childBranch.total
                        if let date = childBranch.latest { branch.latest = max(branch.latest ?? date, date) }
                        branch.covers += childBranch.covers.prefix(3 - branch.covers.count)
                    }
                    branches[id] = branch
                } else {
                    guard rootByFolder[id] == nil else { continue }
                    rootByFolder[id] = root
                    if id != root { order.append(id) }
                    stack.append((id, order.count))
                    guard let branch = branches[id] else { continue }
                    order += branch.files
                    for child in branch.folders.reversed() { stack.append((child, nil)) }
                }
            }
        }
    }

    func root(of folder: String) -> String? { rootByFolder[folder] }

    func path(to folder: String) -> [String] {
        guard let root = root(of: folder) else { return [] }
        var result = [folder]
        var current = folder
        while current != root, let parent = folders[current]?.parentId {
            result.append(parent)
            current = parent
        }
        return result.reversed()
    }

    func descendants(of folder: String) -> ArraySlice<String> {
        order[ranges[folder] ?? 0..<0]
    }

    func moveTargets(for document: LibraryDocument, matching query: String) -> [LibraryDocument] {
        guard let library = root(of: document.parentId) else { return [] }
        let excluded = document.kind == .folder ? Set(descendants(of: document.id)) : []
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return folders.values.filter { folder in
            guard folder.id != document.id, !excluded.contains(folder.id), root(of: folder.id) == library else { return false }
            if words.isEmpty { return true }
            let names = path(to: folder.id).compactMap { folders[$0]?.name }.joined(separator: " / ")
            return words.allSatisfy { names.localizedStandardContains($0) }
        }.sorted(by: LibraryDocument.folderFirst)
    }
}

enum DirectoryFilter: String, CaseIterable, Sendable {
    case all = "全部", folder = "文件夹", pdf = "PDF", epub = "EPUB", note = "笔记"
    func includes(_ kind: DocKind) -> Bool {
        switch self {
        case .all: true
        case .folder: kind == .folder
        case .pdf: kind == .pdf
        case .epub: kind == .epub
        case .note: kind == .md
        }
    }
}

enum DirectorySort: String, CaseIterable, Sendable {
    case name = "名称", recent = "最近入藏", author = "作者", count = "文件数量"
}

struct DirectoryListing: Sendable {
    var folders: [ShelfItem] = []
    var files: [ShelfItem] = []
    var matches: [ShelfItem] = []
    var excerpts: [String: LibrarySearchHit] = [:]
    var counts: [DirectoryFilter: Int] = [:]

    init() {}

    init(index: ShelfIndex, location: String, sort: DirectorySort, filter: DirectoryFilter,
         query: String, local: Bool, hits: [LibrarySearchHit], unresolved: [String]) {
        let tree = index.tree
        if !query.isEmpty {
            // A literal title/author/ISBN lookup also works for mid-word Latin
            // strings, and for files whose full text hasn't been indexed yet.
            let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
            let allowed = local ? Set(tree.descendants(of: location)) : nil
            var exact = [ShelfItem](), titles = [ShelfItem](), catalog = [ShelfItem]()
            let isbn = query.filter(\.isNumber)
            let lookupISBN = isbn.count >= 5 && query.allSatisfy { $0.isNumber || $0 == "-" || $0.isWhitespace }
            for item in index.items.values {
                if Task.isCancelled { return }
                guard !item.document.isNoteDirectory, index.notebook.homes[item.id]?.kind != .book, allowed?.contains(item.id) != false, item.metadata.category != .topic else { continue }
                if item.title.localizedStandardCompare(query) == .orderedSame ||
                    (lookupISBN && item.metadata.isbn.filter(\.isNumber) == isbn) {
                    exact.append(item)
                } else if item.title.localizedStandardContains(query) || item.document.name.localizedStandardContains(query) {
                    titles.append(item)
                } else if item.document.kind != .folder {
                    let fields = [item.title, item.document.name, item.metadata.isbn] + item.metadata.authors + item.metadata.tags
                    if words.allSatisfy({ term in fields.contains { $0.localizedStandardContains(term) } }) {
                        catalog.append(item)
                    }
                }
            }
            var seen = Set<String>()
            for group in [exact, titles, catalog] {
                for item in group.sorted(by: Self.byTitle) where seen.insert(item.id).inserted { matches.append(item) }
            }
            for hit in hits {
                if Task.isCancelled { return }
                guard allowed?.contains(hit.id) != false, let item = index.items[hit.id],
                      !item.document.isNoteDirectory, index.notebook.homes[item.id]?.kind != .book, item.metadata.category != .topic else { continue }
                if seen.insert(hit.id).inserted {
                    excerpts[hit.id] = hit
                    matches.append(item)
                } else if hit.pageIndex != nil {
                    excerpts[hit.id] = hit
                }
            }
            for item in matches {
                counts[.all, default: 0] += 1
                let kind: DirectoryFilter = switch item.document.kind {
                case .folder: .folder
                case .pdf: .pdf
                case .epub: .epub
                case .md: .note
                }
                counts[kind, default: 0] += 1
            }
            matches.removeAll { !filter.includes($0.document.kind) }
            return
        }

        let branch = tree.branches[location] ?? FolderIndex.Branch()
        folders = branch.folders.compactMap { index.items[$0] }
        files = branch.files.compactMap { index.items[$0] }
        for id in unresolved {
            guard let item = index.items[id], item.metadata.category != .topic else { continue }
            if item.document.kind == .folder { folders.append(item) } else { files.append(item) }
        }
        folders.sort { left, right in
            let a = tree.branches[left.id], b = tree.branches[right.id]
            if sort == .count, (a?.total ?? 0) != (b?.total ?? 0) { return (a?.total ?? 0) > (b?.total ?? 0) }
            if sort == .recent, a?.latest != b?.latest { return (a?.latest ?? .distantPast) > (b?.latest ?? .distantPast) }
            return Self.byTitle(left, right)
        }
        files.sort { left, right in
            let a = left.metadata, b = right.metadata
            if sort == .recent, a.importedAt != b.importedAt { return (a.importedAt ?? .distantPast) > (b.importedAt ?? .distantPast) }
            if sort == .author, a.authors.first != b.authors.first {
                if a.authors.isEmpty || b.authors.isEmpty { return b.authors.isEmpty }
                return left.byline.localizedStandardCompare(right.byline) == .orderedAscending
            }
            return Self.byTitle(left, right)
        }
    }

    private static func byTitle(_ a: ShelfItem, _ b: ShelfItem) -> Bool {
        let order = a.title.localizedStandardCompare(b.title)
        return order == .orderedSame ? a.id < b.id : order == .orderedAscending
    }
}

extension FolderIndex {
    func breadcrumb(_ folder: String, rootName: (String) -> String) -> String {
        let steps = path(to: folder)
        guard !steps.isEmpty else { return "目录待恢复" }
        return steps.map { folders[$0]?.name ?? rootName($0) }.joined(separator: "  /  ")
    }
}

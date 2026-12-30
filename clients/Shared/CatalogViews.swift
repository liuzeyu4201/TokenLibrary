import SwiftUI
import UniformTypeIdentifiers
import LibraryCore
import PDFKit

/// A result belongs to one immutable workspace/query snapshot. Moving the metadata
/// scan and disk checks off the main actor keeps typing and sheet dismissal responsive.
struct CatalogWorkspaceSearchRequest: Equatable, Sendable {
    let workspacePath: String
    let documents: [LibraryDocument]
    let query: CatalogQuery
    let sort: CatalogSort
}

struct CatalogWorkspaceSearchResult: Sendable {
    let request: CatalogWorkspaceSearchRequest
    let documents: [LibraryDocument]
    let coverage: LibrarySearchCoverage?
    let errorMessage: String?

    static func load(_ request: CatalogWorkspaceSearchRequest, store: DocumentStore) async -> Self? {
        guard !Task.isCancelled, request.workspacePath == store.root.path else { return nil }
        let work = Task.detached(priority: .userInitiated) { () -> Self? in
            guard !Task.isCancelled else { return nil }
            var indexedMatches = Set<String>()
            var coverage: LibrarySearchCoverage?
            var errorMessage: String?
            if !request.query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                do {
                    indexedMatches = Set(try store.search(query: request.query.text))
                    coverage = try store.searchCoverage()
                } catch {
                    errorMessage = "正文索引读取失败：\(error.localizedDescription)。标题和书目信息仍可搜索。"
                }
            }
            guard !Task.isCancelled else { return nil }
            let documents = request.query.results(in: request.documents, indexedMatches: indexedMatches, sort: request.sort)
            guard !Task.isCancelled else { return nil }
            return Self(request: request, documents: documents, coverage: coverage, errorMessage: errorMessage)
        }
        return await withTaskCancellationHandler {
            let result = await work.value
            return Task.isCancelled ? nil : result
        } onCancel: { work.cancel() }
    }
}

struct CatalogViewFilters: Equatable {
    var section: CatalogSection = .all
    var author = ""
    var tag = ""
    var yearFrom = ""
    var yearTo = ""
    var readingStatus: CatalogReadingStatus?
    var favoriteOnly = false
    var archive: CatalogArchiveFilter = .all
    var availability: CatalogAvailabilityFilter = .all
    var summary: String {
        var parts: [String] = []
        if !author.isEmpty { parts.append("作者：" + author) }
        if !tag.isEmpty { parts.append("标签：" + tag) }
        if !yearFrom.isEmpty || !yearTo.isEmpty { parts.append("年份：" + (yearFrom.isEmpty ? "不限" : yearFrom) + "—" + (yearTo.isEmpty ? "不限" : yearTo)) }
        if let readingStatus { parts.append(readingStatus.title) }
        if favoriteOnly { parts.append("已收藏") }
        if archive != .all { parts.append(archive.title) }
        if availability != .all { parts.append(availability.title) }
        return parts.joined(separator: " · ")
    }
    var validationMessage: String? {
        for value in [yearFrom, yearTo] where !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let year = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)), (1...9999).contains(year) else { return "年份请输入 1—9999，留空表示不限。" }
        }
        if let start = Int(yearFrom.trimmingCharacters(in: .whitespacesAndNewlines)), let end = Int(yearTo.trimmingCharacters(in: .whitespacesAndNewlines)), start > end { return "起始年份不能晚于结束年份。" }
        return nil
    }
    func query(section: CatalogSection, text: String, topicID: String?) -> CatalogQuery {
        CatalogQuery(section: section, text: text, topicID: topicID, tag: tag.isEmpty ? nil : tag, readingStatus: readingStatus,
                     favoriteOnly: favoriteOnly, author: author.isEmpty ? nil : author, yearFrom: Int(yearFrom), yearTo: Int(yearTo), archive: archive, availability: availability)
    }
    mutating func normalize() {
        author = author.trimmingCharacters(in: .whitespacesAndNewlines); tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        yearFrom = yearFrom.trimmingCharacters(in: .whitespacesAndNewlines); yearTo = yearTo.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct CatalogFilterSheet: View {
    let tags: [String]
    let apply: (CatalogViewFilters, CatalogSort) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: CatalogViewFilters
    @State private var sorting: CatalogSort
    @State private var validation: String?
    init(initial: CatalogViewFilters, initialSort: CatalogSort, tags: [String], apply: @escaping (CatalogViewFilters, CatalogSort) -> Void) {
        self.tags = tags; self.apply = apply
        _draft = State(initialValue: initial); _sorting = State(initialValue: initialSort)
    }
    private var tagSuggestions: [String] {
        Array(tags.filter { draft.tag.isEmpty || $0.range(of: draft.tag, options: [.caseInsensitive, .diacriticInsensitive]) != nil }.prefix(8))
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("书目信息") {
                    Picker("类型", selection: $draft.section) {
                        ForEach([CatalogSection.all, .books, .papers, .notes], id: \.self) { Text($0.title).tag($0) }
                    }
                    TextField("作者或机构名称", text: $draft.author)
                    TextField("起始年份（可留空）", text: $draft.yearFrom)
                    TextField("结束年份（可留空）", text: $draft.yearTo)
                    TextField("标签完整名称", text: $draft.tag)
                    if !draft.tag.isEmpty { Button("清除标签条件") { draft.tag = "" } }
                    if !tagSuggestions.isEmpty {
                        ScrollView(.horizontal, showsIndicators: true) {
                            HStack {
                                ForEach(tagSuggestions, id: \.self) { tag in
                                    Button(tag) { draft.tag = tag }.buttonStyle(.bordered)
                                        .accessibilityLabel("筛选标签：" + tag)
                                }
                            }.padding(.vertical, 4)
                        }
                    }
                    Text("标签按完整名称匹配。按年份筛选时会略过出版年份为空的资料。")
                        .font(.caption).foregroundStyle(LibraryPalette.muted)
                }
                Section("阅读与整理") {
                    Picker("阅读状态", selection: $draft.readingStatus) {
                        Text("不限").tag(Optional<CatalogReadingStatus>.none)
                        ForEach([CatalogReadingStatus.toRead, .reading, .reference], id: \.self) { Text($0.title).tag(Optional($0)) }
                    }
                    Toggle("仅看收藏", isOn: $draft.favoriteOnly)
                    Picker("归档状态", selection: $draft.archive) {
                        ForEach(CatalogArchiveFilter.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
                Section("排序") {
                    Picker("顺序", selection: $sorting) {
                        ForEach(CatalogSort.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
                if let validation { Section { Text(validation).foregroundStyle(.red).accessibilityLabel(validation) } }
                Section { Button("重置全部条件和排序") { draft = CatalogViewFilters(); sorting = .title; validation = nil } }
            }
            .navigationTitle("筛选与排序")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        draft.normalize()
                        if let error = draft.validationMessage { validation = error; return }
                        apply(draft, sorting)
                    }
                }
            }
        }.frame(minWidth: 320, idealWidth: 480, minHeight: 440, idealHeight: 560)
    }
}

enum CatalogDocumentSelectionPurpose: String, Identifiable {
    case related, excerptNote
    var id: String { rawValue }
    var title: String { self == .related ? "选择相关资料" : "选择摘录笔记" }
}

struct CatalogSelectionCandidate: Identifiable {
    let id: String
    let title: String
    let filename: String
    let folderPath: String
    let typeLabel: String
    let symbol: String
    let archived: Bool
    let searchText: String
}

enum CatalogDocumentSelection {
    static func candidates(in documents: [LibraryDocument], source: LibraryDocument,
                           purpose: CatalogDocumentSelectionPurpose, inventory: LegacyLibraryInventory? = nil) -> [CatalogSelectionCandidate] {
        let scope = CatalogLibraryScope(documents: documents + (documents.contains { $0.id == source.id } ? [] : [source]), inventory: inventory)
        let byID = Dictionary(documents.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let sourceRelatedIDs = Set(source.catalog.relatedIDs)
        let notebook = NotebookIndex(documents)
        return documents.compactMap { item in
            guard item.state == "active", item.id != source.id, item.kind != .folder, scope.contains(item.id, alongside: source.id) else { return nil }
            let metadata = item.catalog
            let home = notebook.homes[item.id]
            if home?.kind == .book && home != .book(source.id) { return nil }
            switch purpose {
            case .related:
                guard !sourceRelatedIDs.contains(item.id), !metadata.relatedIDs.contains(source.id) else { return nil }
            case .excerptNote:
                guard item.kind == .md, !metadata.archived else { return nil }
            }
            let path: String
            if let home, let id = home.id, home.kind == .folder { path = notebook.breadcrumb(id) }
            else if home?.kind == .book { path = "随书笔记 · " + source.catalogTitle }
            else { path = folderPath(for: item, byID: byID, virtualRoots: scope.virtualRoots) }
            let type = metadata.category.title + " · " + (item.kind.isBookFile ? item.kind.formatLabel : "Markdown")
            let title = item.catalogTitle
            return CatalogSelectionCandidate(id: item.id, title: title, filename: item.name, folderPath: path,
                typeLabel: type, symbol: metadata.category.symbol, archived: metadata.archived,
                searchText: [title, item.name, metadata.originalFilename, path, type, metadata.authors.joined(separator: " ")].joined(separator: " "))
        }.sorted { lhs, rhs in
            for (left, right) in [(lhs.title, rhs.title), (lhs.folderPath, rhs.folderPath), (lhs.filename, rhs.filename)] {
                let order = left.localizedStandardCompare(right)
                if order != .orderedSame { return order == .orderedAscending }
            }
            return lhs.id < rhs.id
        }
    }

    static func matching(_ candidates: [CatalogSelectionCandidate], query: String) -> [CatalogSelectionCandidate] {
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        return candidates.filter { candidate in terms.allSatisfy { candidate.searchText.localizedStandardContains($0) } }
    }

    static func folderPath(for document: LibraryDocument, byID: [String: LibraryDocument], virtualRoots: Set<String>) -> String {
        var cursor = document.parentId
        var names: [String] = []
        var visited: Set<String> = [document.id]
        while !cursor.isEmpty && !(virtualRoots.contains(cursor) && byID[cursor] == nil) {
            guard visited.insert(cursor).inserted else {
                return (["目录关系异常"] + names.reversed()).joined(separator: " / ")
            }
            guard let parent = byID[cursor], parent.kind == .folder else {
                return (["目录尚未载入"] + names.reversed()).joined(separator: " / ")
            }
            names.append(parent.name)
            cursor = parent.parentId
        }
        return (["资料库"] + names.reversed()).joined(separator: " / ")
    }
}

private struct CatalogSelectionCandidateRow: View {
    let candidate: CatalogSelectionCandidate

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            InkGlyph(name: candidate.symbol).frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 4) {
                Text(candidate.title).font(.headline).multilineTextAlignment(.leading)
                Text("文件：" + candidate.filename).font(.caption).foregroundStyle(LibraryPalette.muted)
                Text(candidate.folderPath).font(.caption).foregroundStyle(LibraryPalette.muted)
                Text(candidate.typeLabel + (candidate.archived ? " · 已归档" : ""))
                    .font(.caption).foregroundStyle(LibraryPalette.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct CatalogDocumentSelectionSheet: View {
    let purpose: CatalogDocumentSelectionPurpose
    let candidates: [CatalogSelectionCandidate]
    let selectedID: String
    var onSelect: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    init(purpose: CatalogDocumentSelectionPurpose, candidates: [CatalogSelectionCandidate], selectedID: String,
         onSelect: @escaping (String) -> Void) {
        self.purpose = purpose
        self.candidates = candidates
        self.selectedID = selectedID
        self.onSelect = onSelect
    }

    var body: some View {
        let matches = CatalogDocumentSelection.matching(candidates, query: query)
        NavigationStack {
            List {
                if purpose == .excerptNote {
                    Section {
                        Button {
                            onSelect("")
                        } label: {
                            HStack {
                                Label("新建阅读笔记", ink: "square.and.pencil")
                                Spacer()
                                if selectedID.isEmpty { InkGlyph(name: "checkmark").frame(width: 16, height: 16) }
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
                Section {
                    if matches.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(query.isEmpty ? "没有可选资料" : "没有匹配的资料").font(.headline)
                            Text(query.isEmpty
                                 ? (purpose == .related ? "当前资料及已关联的资料不会重复显示。" : "可选择未归档的 Markdown 笔记，或新建阅读笔记。")
                                 : "尝试文件名、所在目录、作者或资料类型。")
                                .font(.subheadline).foregroundStyle(LibraryPalette.muted)
                            if !query.isEmpty { Button("清除搜索") { query = "" } }
                        }.padding(.vertical, 8)
                    }
                    ForEach(matches) { candidate in
                        Button { onSelect(candidate.id) } label: {
                            HStack {
                                CatalogSelectionCandidateRow(candidate: candidate)
                                if selectedID == candidate.id { InkGlyph(name: "checkmark").frame(width: 16, height: 16) }
                            }.padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                } header: { Text("\(matches.count) 项" + (purpose == .excerptNote ? "可用笔记" : "可关联资料")) }
            }
            .navigationTitle(purpose.title)
            .searchable(text: $query, prompt: "标题、文件名、目录、作者")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.keyboardShortcut(.cancelAction) } }
        }
        .frame(minWidth: 320, idealWidth: 580, minHeight: 420, idealHeight: 640)
    }
}

/// Labels never infer that an unknown device is the current device. The host passes
/// its identity; previews and other hosts can still present a neutral device record.
struct CatalogReadingPositionPresentation: Equatable {
    let id: String
    let title: String
    let summary: String
    let updatedAt: Date

    init(position: CatalogReadingPosition, currentDeviceID: String?) {
        id = position.id
        if position.deviceID == "manual" {
            title = "手动记录"
        } else if let currentDeviceID,
                  position.deviceID.caseInsensitiveCompare(currentDeviceID) == .orderedSame {
            title = "本机自动记录"
        } else {
            let source = currentDeviceID == nil ? "设备记录" : "其他设备"
            title = source + " · " + String(position.deviceID.prefix(8))
        }
        summary = position.summary
        updatedAt = position.updatedAt
    }
}

private struct CatalogReadingPositionRow: View {
    let record: CatalogReadingPositionPresentation

    private var updated: String {
        record.updatedAt.formatted(date: .abbreviated, time: .shortened)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(record.title).font(.subheadline.weight(.semibold))
            Text(record.summary)
            Text("更新于 \(updated)").font(.caption).foregroundStyle(LibraryPalette.muted)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(record.title + "，阅读位置")
        .accessibilityValue(record.summary + "，更新于 " + updated)
        .accessibilityIdentifier("catalog-reading-position-" + record.id)
    }
}

/// Resolve the current hierarchy using only recorded roots. An inventory supplies
/// legacy virtual root identities, never permission to promote arbitrary orphans.
struct CatalogLibraryScope {
    let virtualRoots: Set<String>
    private let roots: [String: String]

    init(documents: [LibraryDocument], inventory: LegacyLibraryInventory? = nil) {
        virtualRoots = Set(inventory?.rootIDs ?? ["root"])
        let byID = Dictionary(documents.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var resolved: [String: String] = [:], invalid = Set<String>()
        for start in byID.keys {
            var cursor = start, visited = Set<String>(), chain: [String] = [], root: String?
            while visited.insert(cursor).inserted {
                if cursor != start, let parent = byID[cursor], parent.kind != .folder { break }
                if let known = resolved[cursor] { root = known; break }
                if invalid.contains(cursor) { break }
                guard let item = byID[cursor] else {
                    if virtualRoots.contains(cursor) { root = cursor }
                    break
                }
                guard item.state == "active" else { break }
                chain.append(cursor)
                if item.parentId.isEmpty {
                    if item.kind == .folder && !item.isCatalogTopic { root = item.id }
                    break
                }
                cursor = item.parentId
            }
            if let root { for id in chain { resolved[id] = root } }
            else { invalid.formUnion(chain) }
        }
        roots = resolved
    }

    func contains(_ id: String, alongside sourceID: String) -> Bool {
        guard let root = roots[sourceID] else { return false }
        return roots[id] == root
    }
}

struct CatalogInspectorDraft {
    private(set) var baseline: CatalogMetadata
    var metadata: CatalogMetadata
    var authors: String
    var tags: String
    var year: String

    init(_ metadata: CatalogMetadata = CatalogMetadata()) {
        baseline = metadata; self.metadata = metadata
        authors = metadata.authors.joined(separator: "、")
        tags = metadata.tags.joined(separator: "、")
        year = metadata.year.map(String.init) ?? ""
    }

    var isDirty: Bool {
        CatalogMetadataEdit(baseline: baseline, proposed: metadata).isDirty
            || authors != baseline.authors.joined(separator: "、")
            || tags != baseline.tags.joined(separator: "、")
            || year != (baseline.year.map(String.init) ?? "")
    }

    mutating func save(id: String, kind: DocKind, store: DocumentStore) throws -> LibraryDocument {
        let trimmed = year.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty || Int(trimmed) != nil else { throw CatalogError.invalidMetadata }
        func split(_ text: String) -> [String] {
            text.components(separatedBy: CharacterSet(charactersIn: ",，、;；"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        var proposed = metadata
        proposed.category = kind == .folder ? .topic : metadata.category
        proposed.authors = split(authors); proposed.year = Int(trimmed); proposed.tags = split(tags)
        let saved = try store.updateCatalog(id: id, edit: CatalogMetadataEdit(baseline: baseline, proposed: proposed))
        self = CatalogInspectorDraft(saved.catalog)
        return saved
    }
}

enum CatalogInspectorDestination {
    case done, document(LibraryDocument), source(LibraryDocument, Int?, String?), epub(LibraryDocument, CatalogExcerpt)
}

struct CatalogInspectorNavigation {
    enum Decision { case save, discard, cancel }
    private(set) var pending: CatalogInspectorDestination?

    mutating func request(_ destination: CatalogInspectorDestination, dirty: Bool) -> CatalogInspectorDestination? {
        if dirty { pending = destination; return nil }
        pending = nil
        return destination
    }

    mutating func resolve(_ decision: Decision, save: () throws -> Void) throws -> CatalogInspectorDestination? {
        guard let destination = pending else { return nil }
        if decision == .cancel { pending = nil; return nil }
        if decision == .save { try save() }
        // A failed save leaves both the destination and the caller's draft intact.
        pending = nil
        return destination
    }
}

struct CatalogRelatedEntry: Identifiable {
    let id: String
    let document: LibraryDocument?
    static func entries(source: LibraryDocument, documents: [LibraryDocument]) -> [Self] {
        let byID = Dictionary(documents.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let ids = Set(source.catalog.relatedIDs).union(documents.filter { ["active", "trashed"].contains($0.state) && ($0.purgeAt.map { $0 > Date() } ?? true) && $0.catalog.relatedIDs.contains(source.id) }.map(\.id)).subtracting([source.id])
        return ids.sorted().map { Self(id: $0, document: byID[$0]) }
    }
}

enum ShelfReadingChoice: String, CaseIterable {
    case unread = "未读", queued = "阅读队列", reading = "在读", reference = "仅作参考"

    init(_ metadata: CatalogMetadata) {
        switch metadata.readingStatus {
        case .toRead: self = metadata.wantToRead == true ? .queued : .unread
        case .reading: self = .reading
        case .finished: self = .unread
        case .reference: self = .reference
        }
    }

    func apply(to metadata: inout CatalogMetadata) {
        metadata.wantToRead = self == .queued ? true : nil
        metadata.readingStatus = switch self {
        case .unread, .queued: .toRead
        case .reading: .reading
        case .reference: .reference
        }
    }
}

struct CatalogInspectorView: View {
    let document: LibraryDocument
    let documents: [LibraryDocument]
    let store: DocumentStore
    var onChange: () -> Void
    var onOpen: (LibraryDocument) -> Void
    var onOpenSource: ((LibraryDocument, Int?, String?) -> Void)? = nil
    var currentDeviceID: String? = nil
    var onEPUBSource: ((LibraryDocument, CatalogExcerpt) -> Void)? = nil

    private static let quickReadingChoices: [ShelfReadingChoice] = [.unread, .queued, .reading]

    @State private var current: LibraryDocument?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var editing = false
    @State private var rename = false
    @State private var filename = ""
    @State private var deletingTopic = false
    @State private var folderPath = ""
    @State private var errorMessage: String?
    @State private var sourceStates: [String: CatalogSourceState] = [:]
    @State private var noteAction: NotebookAction?
    @State private var noteTrash: LibraryDocument?
    @State private var refreshedNotes: [LibraryDocument]?
    @State private var expandedNotes = false

    private var doc: LibraryDocument { current ?? document }
    private var inventory: LegacyLibraryInventory? { try? store.legacyLibraryInventory() }
    private var allDocuments: [LibraryDocument] { refreshedNotes ?? documents }
    private var bookNotes: [LibraryDocument] {
        allDocuments.filter { $0.kind == .md && $0.state == "active" && $0.catalog.noteHome == .book(doc.id) }
    }
    private var borderColor: Color { LibraryPalette.muted.opacity(0.18) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if doc.catalog.archived { archivedBanner }
                heroSection
                if doc.kind.isBookFile || [.book, .paper].contains(doc.catalog.category) {
                    readingStatusSection
                }
                if doc.kind.isBookFile {
                    notesSection
                }
                if doc.kind == .md && !doc.catalog.excerpts.isEmpty {
                    excerptSourcesSection
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(LibraryPalette.paper)
        .foregroundStyle(LibraryPalette.ink)
        .navigationTitle(doc.kind.isBookFile ? "图书详情" : doc.kind == .md ? "笔记详情" : "专题详情")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("完成") { dismiss() }
            }
            ToolbarItem(placement: .primaryAction) {
                overflowMenu
            }
        }
        .task(id: doc.parentId) {
            let map = Dictionary(documents.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            folderPath = CatalogDocumentSelection.folderPath(for: doc, byID: map,
                virtualRoots: CatalogLibraryScope(documents: documents, inventory: inventory).virtualRoots)
        }
        .task(id: doc.metadataJSON) {
            if doc.kind == .md && !doc.catalog.excerpts.isEmpty { await refreshSourceStates() }
        }
        .onAppear { current = documents.first(where: { $0.id == document.id }) ?? document }
        .onChange(of: document.id) { _, _ in
            current = document
            refreshedNotes = nil
            expandedNotes = false
            sourceStates = [:]
        }
        .onChange(of: documents) { _, latest in
            refreshedNotes = nil
            if let updated = latest.first(where: { $0.id == document.id }) { current = updated }
        }
        .sheet(isPresented: $editing) {
            CatalogQuickEditSheet(document: doc, store: store) { saved in
                current = saved
                onChange()
            }
        }
        .sheet(item: $noteAction) { request in
            NotebookSheet(action: request, documents: allDocuments, store: store, root: noteRoot(for: doc)) { note, created in
                refreshNotes()
                if created { leave(.document(note)) }
            }
        }
        .modifier(BookNoteTrash(target: $noteTrash, store: store, onChange: refreshNotes))
        .alert("重命名文件", isPresented: $rename) {
            TextField("文件名", text: $filename)
            Button("取消", role: .cancel) {}
            Button("确定") { perform { _ = try store.renameDocument(id: doc.id, to: filename) } }
        } message: { Text("不会改动已设置的显示书名。") }
        .confirmationDialog("删除专题？", isPresented: $deletingTopic, titleVisibility: .visible) {
            Button("删除专题，保留资料", role: .destructive) {
                do { try store.trash(id: doc.id); onChange(); dismiss() }
                catch { errorMessage = error.localizedDescription }
            }
        } message: { Text("专题进入回收站。原有文件会保留。") }
        .alert("未能保存", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("知道了", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private var overflowMenu: some View {
        Menu {
            if !doc.catalog.archived {
                Button(doc.kind == .folder ? "编辑专题…" : "编辑信息…") { editing = true }
            }
            if doc.kind != .folder {
                Button("重命名文件…") {
                    filename = FileNames.editingBase(doc.name, kind: doc.kind)
                    rename = true
                }
            }
            if doc.kind.isBookFile && !doc.catalog.archived {
                Button("从笔记文件夹移入…") { noteAction = .attach(doc) }
            }
            Divider()
            if doc.kind == .folder {
                Button("删除专题…", role: .destructive) { deletingTopic = true }
            } else if doc.catalog.archived {
                Button("取消归档") { perform { _ = try store.setCatalogArchived(id: doc.id, archived: false) } }
            } else {
                Button("归档") { perform { _ = try store.setCatalogArchived(id: doc.id, archived: true) } }
            }
        } label: {
            InkGlyph(name: "ellipsis.circle").frame(width: 22, height: 22)
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("更多操作")
    }

    private var archivedBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "archivebox").foregroundStyle(LibraryPalette.muted)
            Text("已归档").font(.subheadline.weight(.medium))
            Spacer(minLength: 0)
            Button("取消归档") {
                perform { _ = try store.setCatalogArchived(id: doc.id, archived: false) }
            }
            .buttonStyle(.plain)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(LibraryPalette.pine)
            .frame(minHeight: 36)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private var heroSection: some View {
        let item = ShelfItem(doc)
        let meta = heroMeta(for: item)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 16) {
                if doc.kind.isBookFile {
                    Jacket(item: item)
                        .overlay(alignment: .topTrailing) {
                            if doc.catalog.isFavorite {
                                FavoriteRibbonMark(width: 11, height: 24)
                                    .padding(.trailing, 8)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .frame(width: 82)
                        .shadow(color: .black.opacity(0.14), radius: 8, y: 4)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.title)
                        .font(.custom("Songti SC Bold", size: 19))
                        .foregroundStyle(LibraryPalette.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if doc.kind != .folder {
                        Text(item.byline)
                            .font(.subheadline)
                            .foregroundStyle(LibraryPalette.muted)
                            .lineLimit(2)
                        if !meta.isEmpty {
                            Text(meta)
                                .font(.caption)
                                .foregroundStyle(LibraryPalette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    HStack(spacing: 8) {
                        if doc.kind.isBookFile {
                            Button(item.position == nil ? "开始阅读" : "继续阅读") { leave(.document(doc)) }
                                .buttonStyle(InkButtonStyle(prominent: true))
                        } else if doc.kind == .md {
                            Button("打开笔记") { leave(.document(doc)) }
                                .buttonStyle(InkButtonStyle(prominent: true))
                        }
                        if !doc.catalog.archived {
                            if doc.kind.isBookFile || [.book, .paper].contains(doc.catalog.category) {
                                let starred = doc.catalog.isFavorite
                                Button {
                                    withAnimation(reduced ? nil : LibraryMotion.touch) {
                                        perform { _ = try store.updateCatalog(id: doc.id) { $0.favorite = starred ? nil : true } }
                                    }
                                } label: {
                                    Label(starred ? "已收藏" : "收藏", systemImage: starred ? "star.fill" : "star")
                                        .foregroundStyle(starred ? LibraryPalette.ribbon : LibraryPalette.ink)
                                }
                                .buttonStyle(InkButtonStyle())
                            }
                            Button(doc.kind == .folder ? "编辑专题" : "编辑信息") { editing = true }
                                .buttonStyle(InkButtonStyle())
                        }
                    }
                    .padding(.top, 6)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !doc.catalog.abstract.isEmpty {
                Text(doc.catalog.abstract)
                    .font(.callout)
                    .foregroundStyle(LibraryPalette.muted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let text = doc.catalog.recommendation, !text.isEmpty {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(LibraryPalette.pine)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func heroMeta(for item: ShelfItem) -> String {
        var parts: [String] = []
        if !folderPath.isEmpty { parts.append(folderPath) }
        if let position = item.position { parts.append(position.summary) }
        return parts.joined(separator: " · ")
    }

    private var readingStatusSection: some View {
        let currentChoice = ShelfReadingChoice(doc.catalog)
        return VStack(alignment: .leading, spacing: 8) {
            Text("阅读状态")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(LibraryPalette.muted)
            HStack(spacing: 4) {
                ForEach(Self.quickReadingChoices, id: \.self) { choice in
                    let selected = currentChoice == choice
                    Button {
                        guard !doc.catalog.archived, currentChoice != choice else { return }
                        withAnimation(reduced ? nil : .easeOut(duration: 0.14)) {
                            perform { _ = try store.updateCatalog(id: doc.id) { choice.apply(to: &$0) } }
                        }
                    } label: {
                        Text(choice.rawValue)
                            .font(.subheadline.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? LibraryPalette.pine : LibraryPalette.muted)
                            #if os(iOS)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            #else
                            .frame(maxWidth: .infinity, minHeight: 36)
                            #endif
                            .background(selected ? LibraryPalette.surface : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .shadow(color: selected ? .black.opacity(0.08) : .clear, radius: 2, y: 1)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(doc.catalog.archived)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(4)
            .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .opacity(doc.catalog.archived ? 0.6 : 1)
        }
    }

    private var notesSection: some View {
        let notes = bookNotes
        let limit = 5
        let visible = expandedNotes ? notes : Array(notes.prefix(limit))
        let hiddenCount = max(0, notes.count - visible.count)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(notes.isEmpty ? "随书笔记" : "随书笔记 · \(notes.count) 篇")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(LibraryPalette.muted)
                Spacer(minLength: 0)
                if !doc.catalog.archived {
                    Button {
                        noteAction = .create(.book(doc.id), directory: false)
                    } label: {
                        Label("新建笔记", systemImage: "plus")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(LibraryPalette.pine)
                            .frame(minHeight: 34)
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            VStack(spacing: 0) {
                if notes.isEmpty {
                    Text(doc.catalog.archived ? "这本书还没有随书笔记。" : "还没有随书笔记，点右上角「新建笔记」开始记录。")
                        .font(.callout)
                        .foregroundStyle(LibraryPalette.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, note in
                        BookNoteRow(note: note, action: $noteAction, trash: $noteTrash, open: { leave(.document($0)) }) {
                            HStack(spacing: 10) {
                                Image(systemName: "square.and.pencil")
                                    .font(.subheadline)
                                    .foregroundStyle(LibraryPalette.pine)
                                    .frame(width: 18)
                                Text(note.catalogTitle)
                                    .font(.body)
                                    .foregroundStyle(LibraryPalette.ink)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.leading, 14)
                            .padding(.trailing, 4)
                        }
                        .buttonStyle(.plain)
                        if index + 1 < visible.count || notes.count > limit {
                            Divider().padding(.leading, 42)
                        }
                    }
                    if notes.count > limit {
                        Button {
                            withAnimation(reduced ? nil : .easeOut(duration: 0.16)) {
                                expandedNotes.toggle()
                            }
                        } label: {
                            Text(expandedNotes ? "收起" : "展开其余 \(hiddenCount) 篇")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(LibraryPalette.pine)
                                .frame(maxWidth: .infinity, minHeight: 42)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .background(LibraryPalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(borderColor, lineWidth: 1))
        }
    }

    private var excerptSourcesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("来源摘录")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(LibraryPalette.muted)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(doc.catalog.excerpts.enumerated()), id: \.element.id) { index, excerpt in
                    VStack(alignment: .leading, spacing: 6) {
                        if !excerpt.quote.isEmpty {
                            Text(excerpt.quote).font(.callout).textSelection(.enabled)
                        }
                        if !excerpt.comment.isEmpty {
                            Text(excerpt.comment).font(.caption).foregroundStyle(LibraryPalette.muted)
                        }
                        HStack {
                            Text(excerpt.sourceLabel).font(.caption).foregroundStyle(LibraryPalette.muted)
                            Spacer(minLength: 8)
                            sourceButton(excerpt)
                        }
                    }
                    .padding(14)
                    if index + 1 < doc.catalog.excerpts.count { Divider().padding(.leading, 14) }
                }
            }
            .background(LibraryPalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(borderColor, lineWidth: 1))
        }
    }

    @ViewBuilder private func sourceButton(_ excerpt: CatalogExcerpt) -> some View {
        let state = sourceStates[excerpt.id] ?? .checking
        if let source = documents.first(where: { $0.id == excerpt.sourceID && $0.state == "active" }) {
            Button(state.title) {
                if excerpt.epub != nil, onEPUBSource != nil, state == .available || state == .needsDownload {
                    leave(.epub(source, excerpt))
                } else if onOpenSource != nil, state == .available {
                    leave(.source(source, excerpt.pageIndex, excerpt.fileHash))
                } else {
                    leave(.document(source))
                }
            }
            .buttonStyle(.plain)
            .font(.caption.weight(.medium))
            .foregroundStyle(LibraryPalette.pine)
            .disabled(state == .checking)
        } else {
            Text(state.title).font(.caption).foregroundStyle(LibraryPalette.muted)
        }
    }

    private func leave(_ destination: CatalogInspectorDestination) {
        dismiss()
        switch destination {
        case .done: break
        case .document(let item): onOpen(item)
        case .epub(let item, let excerpt): onEPUBSource?(item, excerpt)
        case .source(let item, let page, let hash):
            if let onOpenSource { onOpenSource(item, page, hash) } else { onOpen(item) }
        }
    }

    private func refreshSourceStates() async {
        let excerpts = doc.catalog.excerpts
        let store = store
        do {
            let states = try await Task.detached(priority: .utility) { try store.catalogSourceStates(for: excerpts) }.value
            guard !Task.isCancelled else { return }
            sourceStates = states
        } catch { errorMessage = "无法核对来源文件：\(error.localizedDescription)" }
    }

    private func refreshNotes() {
        refreshedNotes = try? store.listDocuments(includeBodies: false)
        onChange()
    }

    private func noteRoot(for book: LibraryDocument) -> String {
        (try? store.noteRoot(for: book.id)) ?? ""
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            if let latest = try store.loadDocument(id: document.id) { current = latest }
            onChange()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct CatalogQuickEditSheet: View {
    let document: LibraryDocument
    let store: DocumentStore
    let onSaved: (LibraryDocument) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var form: CatalogInspectorDraft
    @State private var errorMessage: String?

    init(document: LibraryDocument, store: DocumentStore, onSaved: @escaping (LibraryDocument) -> Void) {
        self.document = document
        self.store = store
        self.onSaved = onSaved
        _form = State(initialValue: CatalogInspectorDraft(document.catalog))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    field(document.kind == .folder ? "专题名称" : document.kind.isBookFile ? "书名" : "标题") {
                        TextField("留空使用文件名", text: $form.metadata.title)
                            .textFieldStyle(.roundedBorder)
                    }
                    if document.kind.isBookFile {
                        field("作者") {
                            TextField("多位作者可用顿号或逗号分隔", text: $form.authors)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    field(document.kind == .folder ? "专题说明" : "简介（选填）") {
                        TextField("写一两句备注…", text: $form.metadata.abstract, axis: .vertical)
                            .lineLimit(3...6)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                .padding(20)
            }
            .background(LibraryPalette.paper)
            .interactiveDismissDisabled(form.isDirty)
            .navigationTitle(document.kind == .folder ? "编辑专题" : "编辑信息")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .buttonStyle(InkButtonStyle(prominent: true))
                        .disabled(!form.isDirty || document.catalog.archived || document.state != "active")
                }
            }
            .alert("未能保存", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("知道了", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        }
        .frame(minWidth: 320, idealWidth: 420, minHeight: 260, idealHeight: 340)
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.subheadline.weight(.medium)).foregroundStyle(LibraryPalette.muted)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func save() {
        do {
            let saved = try form.save(id: document.id, kind: document.kind, store: store)
            onSaved(saved)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

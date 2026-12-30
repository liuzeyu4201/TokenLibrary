import SwiftUI
import LibraryCore
import CoreGraphics

struct ShelfItem: Identifiable, Sendable {
    let document: LibraryDocument
    let metadata: CatalogMetadata
    let title: String
    let position: CatalogReadingPosition?
    let available: Bool
    var id: String { document.id }
    var createdAt: Date? { metadata.importedAt }
    var lastReadAt: Date? {
        position?.updatedAt ?? metadata.readingPositions.map(\.updatedAt).max()
    }
    var byline: String {
        if !metadata.authors.isEmpty { return metadata.authors.joined(separator: "、") }
        return document.kind.isBookFile ? document.kind.formatLabel : "笔记"
    }
    var fraction: Double? {
        guard let position, let count = position.totalPages, count > position.pageIndex else { return nil }
        if let anchor = position.epub, anchor.blockCount > 0 {
            if metadata.readingStatus == .finished { return 1 }
            return (Double(position.pageIndex) + min(1, max(0, Double(anchor.block) / Double(anchor.blockCount)))) / Double(count)
        }
        return Double(position.pageIndex + 1) / Double(count)
    }

    init(_ document: LibraryDocument) {
        self.document = document
        let m = document.catalog
        metadata = m
        let name = m.title.trimmingCharacters(in: .whitespacesAndNewlines)
        title = name.isEmpty ? FileNames.editingBase(document.name, kind: document.kind) : name
        position = m.readingPositions.filter { p in
            if document.kind == .epub {
                guard let location = p.epub, !location.path.isEmpty, location.block >= 0,
                      location.block < location.blockCount, p.totalPages != nil else { return false }
            }
            return p.pageIndex >= 0 && p.pageIndex < (p.totalPages ?? Int.max) && p.fileHash != nil &&
                (m.originalFileHash == nil || p.fileHash == m.originalFileHash)
        }.max { $0.updatedAt < $1.updatedAt }
        available = document.originalPath.map { FileManager.default.isReadableFile(atPath: $0) } ?? false
    }
}

struct ShelfIndex: Sendable {
    var tree = FolderIndex()
    var items: [String: ShelfItem] = [:]
    var books: [ShelfItem] = []
    var topics: [ShelfItem] = []
    var notes: [ShelfItem] = []
    var notebook = NotebookIndex()
    var reading: [ShelfItem] = []
    var wanted: [ShelfItem] = []
    var finished: [ShelfItem] = []
    var downloaded: [ShelfItem] = []
    var archived: [ShelfItem] = []
    var inbox: [ShelfItem] = []
    var resume: ShelfItem? { reading.first { $0.document.kind.isBookFile && $0.position != nil } }

    func results(for filter: ShelfFilter) -> [ShelfItem] {
        switch filter {
        case .all: books
        case .reading: reading
        case .wanted: wanted
        case .finished: finished
        case .downloaded: downloaded
        case .archived: archived
        case .inbox: inbox
        case .topic(let id):
            items.values.filter { notebook.homes[$0.id]?.kind != .book && !$0.metadata.archived && $0.document.kind != .folder && $0.metadata.topicIDs.contains(id) }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }

    func results(for filter: ShelfFilter, sortedBy sort: ShelfSort, ascending: Bool = false) -> [ShelfItem] {
        results(for: filter).sorted { left, right in
            let primaryLeft = sort == .createdAt ? left.createdAt : left.lastReadAt
            let primaryRight = sort == .createdAt ? right.createdAt : right.lastReadAt
            if (primaryLeft == nil) != (primaryRight == nil) { return primaryLeft != nil }
            if let a = primaryLeft, let b = primaryRight, a != b {
                return ascending ? a < b : a > b
            }
            if sort == .lastReadAt {
                if (left.createdAt == nil) != (right.createdAt == nil) { return left.createdAt != nil }
                if let a = left.createdAt, let b = right.createdAt, a != b { return a > b }
            }
            let titleOrder = left.title.localizedStandardCompare(right.title)
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return left.id < right.id
        }
    }

    init(_ documents: [LibraryDocument] = [], roots: [String] = ["root"]) {
        notebook = NotebookIndex(documents)
        for doc in documents where doc.state == "active" && !doc.parentId.isEmpty {
            if Task.isCancelled { return }
            let item = ShelfItem(doc)
            items[item.id] = item
            let m = item.metadata
            if m.archived {
                if doc.kind != .folder || doc.isCatalogTopic { archived.append(item) }
                continue
            }
            if doc.kind == .folder {
                if m.category == .topic { topics.append(item) }
                continue
            }
            if doc.kind == .md {
                guard notebook.standalone.contains(doc.id) else { continue }
                notes.append(item)
            }
            if m.inbox { inbox.append(item) }
            guard doc.kind.isBookFile || m.category == .book || m.category == .paper else { continue }
            books.append(item)
            if item.available { downloaded.append(item) }
            if m.readingStatus == .reading { reading.append(item) }
            if m.readingStatus == .finished { finished.append(item) }
            if m.readingStatus == .toRead && m.wantToRead == true { wanted.append(item) }
        }
        tree = FolderIndex(documents, roots: roots, metadata: items)
        notes.sort { ($0.metadata.importedAt ?? .distantPast) > ($1.metadata.importedAt ?? .distantPast) }
        books.sort { ($0.metadata.importedAt ?? .distantPast) > ($1.metadata.importedAt ?? .distantPast) }
        reading.sort { ($0.position?.updatedAt ?? .distantPast) > ($1.position?.updatedAt ?? .distantPast) }
        topics.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

// Render only visible, local first pages. Serial access bounds decode work while scrolling.
private actor ShelfThumbnails {
    static let shared = ShelfThumbnails()
    private let cache = NSCache<NSString, CGImage>()
    init() { cache.totalCostLimit = 24 * 1024 * 1024 }

    func image(path: String, kind: DocKind) async -> CGImage? {
        guard !Task.isCancelled, let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attributes[.modificationDate] as? Date else { return nil }
        let key = "\(path)#\(modified.timeIntervalSince1970)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        if kind == .epub {
            guard let data = try? EPUBBook.read(URL(fileURLWithPath: path)),
                  let book = try? EPUBBook(data: data), let cover = book.cover,
                  let image = try? await book.image(cover, maxPixelSize: 480) else { return nil }
            cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
            return image
        }
        guard let file = CGPDFDocument(URL(fileURLWithPath: path) as CFURL), !file.isEncrypted || file.isUnlocked,
              let page = file.page(at: 1), !Task.isCancelled else { return nil }
        let width = 320, height = 480
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(area)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: area, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard let image = context.makeImage() else { return nil }
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}

private func shelfHeading(_ size: CGFloat) -> Font { .custom("Songti SC Bold", size: size) }

struct Jacket: View {
    let item: ShelfItem
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var thumbnail: CGImage?
    private var design: Int { item.id.utf8.reduce(0) { ($0 * 31 + Int($1)) % 12 } }

    var body: some View {
        Color.clear.aspectRatio(2 / 3, contentMode: .fit)
            .overlay {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1).resizable()
                } else {
                    Image("Jacket\(design)").resizable()
                        .overlay(alignment: .top) {
                            GeometryReader { frame in
                                let width = frame.size.width
                                let vertical = design == 4 && item.title.count <= 6
                                let ink = Color(red: 0.09, green: 0.2, blue: 0.18)
                                let lettering = [1, 3, 4, 7, 10, 11].contains(design) ? ink : Color.white
                                VStack(spacing: width * 0.07) {
                                    Text(vertical ? item.title.map(String.init).joined(separator: "\n") : item.title)
                                        .font(shelfHeading(width * (vertical ? 0.119 : 0.14)))
                                        .lineLimit(vertical ? 6 : 2).minimumScaleFactor(0.55)
                                    if !item.metadata.authors.isEmpty && width >= 90 && ![1, 3, 5].contains(design) {
                                        Text(item.byline).font(shelfHeading(width * 0.059))
                                            .tracking(1).lineLimit(1)
                                    }
                                }
                                .foregroundStyle(lettering)
                                .multilineTextAlignment(.center)
                                .frame(width: width * (vertical ? 0.24 : 0.88))
                                .padding(.leading, width * (vertical ? 0.60 : 0.06))
                                .padding(.top, width * 0.11)
                            }
                        }
                }
            }
            .overlay(alignment: .leading) {
                LinearGradient(colors: [.black.opacity(0.24), .white.opacity(0.25), .black.opacity(0.13), .clear],
                               startPoint: .leading, endPoint: .trailing).frame(width: 9)
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.black.opacity(0.075)) }
            .shadow(color: .black.opacity(0.14), radius: 4, y: 3)
            .accessibilityHidden(true)
            .task(id: item.document.originalPath) {
                thumbnail = nil
                guard item.available, let path = item.document.originalPath else { return }
                let image = await ShelfThumbnails.shared.image(path: path, kind: item.document.kind)
                if !Task.isCancelled { withAnimation(reduced ? nil : LibraryMotion.fade) { thumbnail = image } }
            }
    }
}

enum ShelfFilter: Hashable {
    case all, reading, wanted, finished, downloaded, archived, inbox, topic(String)

    func title(in index: ShelfIndex) -> String {
        switch self {
        case .all: "全部藏书"
        case .reading: "在读"
        case .wanted: "想读"
        case .finished: "已读"
        case .downloaded: "已下载"
        case .archived: "归档"
        case .inbox: "待整理"
        case .topic(let id): index.items[id]?.title ?? "专题"
        }
    }
}

enum ShelfTab: CaseIterable {
    case books, folders, notes, discover, people

    var label: (String, String) {
        switch self {
        case .books: ("书架", "books.vertical")
        case .folders: ("文件夹", "folder")
        case .notes: ("笔记", "square.and.pencil")
        case .discover: ("找书", "building.columns")
        case .people: ("找人", "person.2")
        }
    }
    @MainActor func destination(in model: AppModel) -> String {
        self == .folders ? model.currentFolder : model.rootFor(model.currentFolder)
    }
}

struct FamilyShelf<Add: View, Actions: View>: View {
    @EnvironmentObject private var people: PeopleController
    @State private var peopleQuery = ""
    @ObservedObject var model: AppModel
    @ObservedObject var acquisition: ExternalAcquisitionStore
    let active: Bool
    @ViewBuilder var add: (String) -> Add
    let settings: () -> Void
    @ViewBuilder var actions: (LibraryDocument) -> Actions
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Namespace private var selection
    @State private var index = ShelfIndex()
    @State private var revision: Int?
    @State private var route: ShelfTab = .books
    @State private var filter: ShelfFilter = .all
    @State private var topicName = ""
    @State private var newTopic = false
    @State private var choosingFolder = false
    @State private var destinationQuery = ""
    @AppStorage(ShelfSort.preference) private var sort = ShelfSort.createdAt
    @AppStorage(ShelfSort.ascendingPreference) private var sortAscending = false
    @AppStorage("library.bookList") private var listMode = false
    @AppStorage(ShelfScene.preference) private var scene = ShelfScene.snow
    @State private var details: ShelfItem?
    @State private var searching = false
    @FocusState private var focused: Bool
    @State private var downloads: Set<String> = []
    @State private var locatedID: String?
    @State private var expandedBook: String?
    @State private var creatingFolder = false
    @State private var noteFolder: String?
    @State private var noteAction: NotebookAction?
    private var noteHome: NoteHome {
        guard let id = noteFolder, index.notebook.directories[id] != nil else { return .unfiled }
        return .folder(id)
    }
    private func notebookRoot(_ action: NotebookAction) -> String {
        switch action {
        case .attach(let doc), .move(let doc), .rename(let doc): return model.rootFor(doc.parentId)
        case .create(let home, _):
            if let id = home.id, let doc = index.items[id]?.document { return model.rootFor(doc.parentId) }
            return model.rootFor(model.currentFolder)
        }
    }
    @State private var folderDraft = ""
    @State private var discoverParentID: String?

    private var parent: String { route.destination(in: model) }
    private var destinationPath: String { index.tree.breadcrumb(parent, rootName: model.rootTitle) }
    private var hasQuery: Bool { !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var title: String {
        if hasQuery { return "搜索结果" }
        if route == .folders && !model.isAtRoot { return index.tree.folders[model.currentFolder]?.name ?? model.folderName }
        return route.label.0
    }

    private var sectionID: String {
        hasQuery ? "search" : "\(route)-\(route == .folders ? model.currentFolder : "")"
    }

    var body: some View {
        GeometryReader { proxy in
            let small = proxy.size.width < 760
            let rail: CGFloat = small ? 0 : min(238, max(204, proxy.size.width * 0.18))
            let width = proxy.size.width - rail
            let inset = small ? min(24, width * 0.05) : min(56, width * 0.049)
            HStack(spacing: 0) {
                if !small { sidebar.frame(width: rail) }
                VStack(spacing: 0) {
                    header(small: small, width: width).padding(.horizontal, inset)
                    Group {
                        if let revision, route != .notes && (route == .folders || hasQuery) {
                            if hasQuery && people.unlocked && route != .folders {
                                PeopleSearchRows(query: model.query) { id in
                                    navigate(.people)
                                    people.selected = id
                                }.padding(.horizontal, inset)
                            }
                            FolderBrowser(model: model, index: index, revision: revision,
                                          width: width - 2 * inset, inset: inset,
                                          fromFolder: route == .folders, locatedID: $locatedID,
                                          open: { open($0) }, visit: visit, locate: locate,
                                          actions: { bookMenu($0) })
                        } else {
                            ScrollViewReader { reader in
                                ScrollView {
                                    content(small: small, width: width - 2 * inset)
                                        .padding(.horizontal, inset)
                                        .padding(.bottom, 36)
                                }
                                .scrollIndicators(.never)
                                .onChange(of: expandedBook) { _, id in
                                    if let id { BookOutlineAnchor(id: id).reveal(in: reader, reduced: reduced) }
                                }
                            }
                        }
                    }
                    .id(sectionID)
                    .transition(reduced ? .opacity : .asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 14)),
                        removal: .opacity))
                    .animation(reduced ? LibraryMotion.fade : LibraryMotion.glide, value: sectionID)
                    if let id = model.importedID, let item = index.items[id] {
                        importReceipt(item)
                    }
                    if small { tabBar }
                }
                .frame(width: width)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(LibraryPalette.paper.ignoresSafeArea())
        .foregroundStyle(LibraryPalette.ink)
        .buttonStyle(ShelfButtonStyle())
        .task(id: active ? model.shelfRevision : nil) {
            let current = model.shelfRevision
            guard active, revision != current else { return }
            let work = Task.detached(priority: .userInitiated) { [documents = model.documents, roots = model.savedRoots] in
                ShelfIndex(documents, roots: roots)
            }
            let snapshot = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, current == model.shelfRevision else { return }
            index = snapshot
            revision = current
            if case .topic(let id) = filter, !snapshot.topics.contains(where: { $0.id == id }) { filter = .all }
        }
        .onChange(of: sectionID) { expandedBook = nil }
        .onChange(of: people.unlocked) { if !people.unlocked { peopleQuery = ""; people.selected = nil } }
        .onChange(of: active) { if !active { focused = false } }
        #if os(macOS)
        .focusedSceneValue(\.activeShelf, active && details == nil && !creatingFolder && !newTopic && !choosingFolder
            ? ShelfActions(navigate: navigate, search: {
                searching = true
                focused = true
            }, newFolder: {
                if route == .notes { noteAction = .create(noteHome, directory: true) }
                else { folderDraft = ""; creatingFolder = true }
            }, newNote: { noteAction = .create(route == .notes ? noteHome : .unfiled, directory: false) }) : nil)
        #endif
        .sheet(item: $noteAction) { request in
            NotebookSheet(action: request, documents: model.documents, store: model.store, root: notebookRoot(request)) { doc, created in
                model.catalogChanged()
                if created {
                    model.query = ""
                    if doc.isNoteDirectory { noteFolder = doc.id }
                    else { model.openDocument(doc) }
                }
            }
        }
        .sheet(isPresented: $choosingFolder) { destinationPicker }
        .alert("新建专题", isPresented: $newTopic) {
            TextField("专题名称", text: $topicName)
            Button("取消", role: .cancel) {}
            Button("创建") {
                do {
                    let topic = try model.store.createCatalogTopic(name: topicName, parentID: model.rootFor(parent))
                    model.catalogChanged()
                    choose(.topic(topic.id))
                } catch { model.reportLocal("创建专题", error: error) }
            }.disabled(topicName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: { Text("在详情里把书和笔记加入专题，文件位置保持不变。") }
        .alert("新建文件夹", isPresented: $creatingFolder) {
            TextField("文件夹名称", text: $folderDraft)
            Button("取消", role: .cancel) {}
            Button("创建") {
                if let id = model.newFolder(named: folderDraft, in: parent) { visit(id) }
            }.disabled(!FileNames.isValidStoredName(folderDraft))
        } message: {
            Text("添加到「\(destinationPath)」")
        }
        .sheet(item: $details) { item in
            NavigationStack {
                CatalogInspectorView(document: item.document, documents: model.documents, store: model.store,
                                     onChange: model.catalogChanged, onOpen: model.openDocument,
                                     onOpenSource: model.openSource, currentDeviceID: model.deviceId, onEPUBSource: model.openEPUBSource)
            }.frame(minWidth: 320, idealWidth: 520, minHeight: 430, idealHeight: 610)
        }
    }

    private var destinationPicker: some View {
        let root = model.rootFor(parent)
        let options = index.tree.folders.values.filter {
            index.tree.root(of: $0.id) == root && (destinationQuery.isEmpty ||
                index.tree.breadcrumb($0.id, rootName: model.rootTitle).localizedStandardContains(destinationQuery))
        }.sorted(by: LibraryDocument.folderFirst)
        return NavigationStack {
            List {
                Button(model.rootTitle(root)) { choosingFolder = false; visit(root) }
                ForEach(options, id: \.id) { folder in
                    Button(index.tree.breadcrumb(folder.id, rootName: model.rootTitle)) {
                        choosingFolder = false
                        visit(folder.id)
                    }
                }
            }
            .searchable(text: $destinationQuery, prompt: "搜索文件夹")
            .navigationTitle("前往目标文件夹")
            .toolbar { Button("取消") { choosingFolder = false } }
        }.frame(minWidth: 320, minHeight: 420)
    }

    private func importReceipt(_ item: ShelfItem) -> some View {
        HStack {
            Text("已导入 \(item.title)").lineLimit(1)
            Spacer(minLength: 0)
            Button("打开") { open(item) }
            Button("查看位置") { locate(item) }
            Button { model.importedID = nil } label: { Image(systemName: "xmark.circle") }.accessibilityLabel("关闭提示")
        }.font(.callout).foregroundStyle(LibraryPalette.pine).padding(12).background(LibraryPalette.panel)
    }

    private func visit(_ id: String) {
        if model.visitDirectory(id) { navigate(.folders) }
    }

    private func locate(_ item: ShelfItem) {
        guard model.visitDirectory(item.document.parentId) else { return }
        navigate(.folders)
        locatedID = item.id
    }

    private func navigate(_ destination: ShelfTab) {
        model.importedID = nil
        locatedID = nil
        if !model.query.isEmpty { model.query = "" }
        focused = false
        searching = false
        peopleQuery = ""
        route = destination
    }

    private func open(_ item: ShelfItem, resume: Bool = false) {
        focused = false
        let justImported = model.importedID == item.id
        model.importedID = nil
        if item.document.isCatalogTopic {
            details = item
        } else if item.document.kind == .folder {
            if model.openFolder(item.document) { navigate(.folders) }
        } else {
            if hasQuery && !justImported {
                model.selectLibraryRow(item.id)
                if model.isSelectedPDFSearchResult(item.id) { return }
            } else {
                model.selectedId = item.id
            }
            // The stack and resume banner both advertise the latest verified
            // page, which may differ from this device's default reading page.
            if item.document.kind == .pdf, resume || index.notebook.attached[item.id] != nil,
               let position = item.position, let hash = position.fileHash {
                model.requestPDFPage(position.pageIndex, document: item.document, verifiedHash: hash)
            }
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image("BookHouse").resizable().frame(width: 36, height: 36)
                Text("家庭图书馆").font(shelfHeading(22)).minimumScaleFactor(0.8).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 8).padding(.vertical, 26)
            ScrollView {
                VStack(spacing: 3) {
                    ForEach(ShelfTab.allCases, id: \.self) { row($0) }
                    ReadingRail(index: index, current: route == .books && !hasQuery ? filter : nil) { value in
                        navigate(.books)
                        choose(value)
                    }
                    .padding(.top, 24)
                }
                .animation(reduced ? nil : LibraryMotion.turn, value: route)
            }
            .scrollIndicators(.never)
            Menu {
                ShelfScenePicker().pickerStyle(.inline)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: scene.symbol).frame(width: 20)
                        .contentTransition(reduced ? .identity : .symbolEffect(.replace))
                    Text(scene.label).lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption2.bold())
                }
                .padding(.horizontal, 13).frame(height: 42)
                .foregroundStyle(LibraryPalette.pine)
                .background(LibraryPalette.surface.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
            }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .accessibilityLabel("书架主题，" + scene.label).padding(.vertical, 12)
            Divider()
            Button(action: settings) {
                HStack {
                    Image(systemName: "gearshape")
                    Text("设置")
                    Spacer()
                    if model.isLocalWorkspace { Text("本机").font(.caption).foregroundStyle(LibraryPalette.muted) }
                }.padding(13).contentShape(Rectangle())
            }.help(model.syncStatusLine)
        }
        .padding(.horizontal, 16)
        .background(LibraryPalette.panel.ignoresSafeArea())
    }

    private func row(_ destination: ShelfTab) -> some View {
        let selected = route == destination && !hasQuery
        return Button {
            if destination == .books { choose(.all) }
            navigate(destination)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: destination.label.1).frame(width: 20)
                    .symbolVariant(selected ? .fill : .none)
                Text(destination.label.0).lineLimit(1)
                Spacer(minLength: 0)
                if destination == .discover && acquisition.activeDownloadCount > 0 {
                    Text("\(acquisition.activeDownloadCount)")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(.white)
                        .background(LibraryPalette.evergreen, in: Capsule())
                }
            }
            .font(.system(size: 15, weight: selected ? .semibold : .regular))
            .padding(.horizontal, 13).frame(height: 43)
            .foregroundStyle(selected ? .white : LibraryPalette.ink)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 11).fill(LibraryPalette.evergreen.gradient)
                        .shadow(color: LibraryPalette.evergreen.opacity(0.21), radius: 7, y: 4)
                        .matchedGeometryEffect(id: "rail", in: selection)
                }
            }
            .shelfHighlight(radius: 9)
            .contentShape(Rectangle())
        }.accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(ShelfTab.allCases, id: \.self) { tab($0) }
        }
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Divider() }
        .animation(reduced ? nil : LibraryMotion.turn, value: route)
        .background(LibraryPalette.paper.ignoresSafeArea())
    }

    private func tab(_ destination: ShelfTab) -> some View {
        let selected = destination == route
        return Button {
            if destination == .books { choose(.all) }
            navigate(destination)
        } label: {
            VStack(spacing: 5) {
                Image(systemName: destination.label.1).font(.system(size: 19, weight: selected ? .semibold : .regular))
                    .overlay(alignment: .topTrailing) {
                        if destination == .discover && acquisition.activeDownloadCount > 0 {
                            Circle().fill(LibraryPalette.evergreen).frame(width: 8, height: 8).offset(x: 5, y: -3)
                        }
                    }
                Text(destination.label.0).font(.caption2.weight(.medium))
            }.frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
            .background {
                if selected {
                    Capsule().fill(LibraryPalette.selected).frame(width: 62, height: 46)
                        .matchedGeometryEffect(id: "tab", in: selection)
                }
            }
        }
        .foregroundStyle(selected ? LibraryPalette.pine : LibraryPalette.muted)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var searchField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
            TextField(route == .people ? "搜人名、城市或聊过的事" : route == .notes ? "搜笔记或文件夹" : "搜书名、作者、文件夹或正文", text: route == .people ? $peopleQuery : $model.query)
                .textFieldStyle(.plain).focused($focused)
                .foregroundStyle(LibraryPalette.ink).autocorrectionDisabled()
            if model.searching { ProgressView().controlSize(.small) }
            if !model.query.isEmpty || !peopleQuery.isEmpty || searching {
                Button { navigate(route) } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 24, height: 36)
                }.accessibilityLabel("关闭搜索")
            }
            #if os(macOS)
            if model.query.isEmpty && !searching {
                Button("⌘ K") { focused = true }
                    .font(.caption).padding(4).overlay { RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.25)) }
            }
            #endif
        }
        .font(.system(size: 14)).foregroundStyle(LibraryPalette.muted)
        .padding(.horizontal, 13).frame(height: 40)
        .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(LibraryPalette.pine.opacity(focused ? 0.55 : 0), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .modifier(PersonalPrivacy())
        .scaleEffect(focused && !reduced ? 1.025 : 1, anchor: .trailing)
        .animation(reduced ? nil : LibraryMotion.touch, value: focused)
    }

    private func addButton(small: Bool) -> some View {
        Menu {
            if route == .notes {
                Button("新建笔记") { noteAction = .create(noteHome, directory: false) }
                Button("新建笔记文件夹") { noteAction = .create(noteHome, directory: true) }
            } else {
            Button("添加到「\(destinationPath)」· 更改位置…") { destinationQuery = ""; choosingFolder = true }
            Divider()
            add(parent)
            Button("从外置书源拉取…") { discoverParentID = parent; navigate(.discover) }
            Button("新建文件夹") { folderDraft = ""; creatingFolder = true }
            Divider()
            Button("新建独立笔记") { noteAction = .create(.unfiled, directory: false) }
            if people.unlocked { Button("记一笔人物往来") { navigate(.people); people.presentingCapture = true } }
            }
        } label: {
            HStack {
                Image(systemName: "plus")
                if !small { Text("添加") }
            }
            .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
            .frame(width: small ? 44 : 92, height: small ? 44 : 40)
            .background(LibraryPalette.evergreen.gradient, in: RoundedRectangle(cornerRadius: small ? 22 : 12))
            .shadow(color: LibraryPalette.evergreen.opacity(0.18), radius: 6, y: 3)
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().accessibilityLabel("添加")
    }

    private func header(small: Bool, width: CGFloat) -> some View {
        HStack(spacing: small ? 10 : 15) {
            if small && (searching || hasQuery) {
                searchField
            } else {
                if route == .folders && !model.isAtRoot && !hasQuery {
                    Button { locatedID = nil; model.goUp() } label: { Image(systemName: "chevron.left").frame(width: 26, height: 36) }
                        .accessibilityLabel("上一级")
                } else if small {
                    Button(action: settings) {
                        Image(systemName: "gearshape").font(.title3).frame(width: 44, height: 44)
                    }.accessibilityLabel("设置")
                }
                Text(title).font(shelfHeading(small ? 22 : 30)).lineLimit(1).minimumScaleFactor(0.68)
                    .accessibilityAddTraits(.isHeader)
                    .id(title)
                    .transition(LibraryMotion.typeset(reduced: reduced))
                    .animation(reduced ? LibraryMotion.fade : LibraryMotion.glide, value: title)
                    .clipped()
                Spacer(minLength: 0)
                if route != .discover || hasQuery {
                    if small {
                        Button { searching = true; focused = true } label: {
                            Image(systemName: "magnifyingglass").font(.system(size: 18)).frame(width: 36, height: 40)
                        }.accessibilityLabel("搜索")
                    } else {
                        searchField.frame(width: min(272, width * 0.31))
                    }
                    if route == .people {
                        Button { people.presentingCapture = true } label: {
                            HStack { Image(systemName: "plus"); if !small { Text("记一笔") } }
                                .frame(width: small ? 44 : 96, height: 44)
                                .foregroundStyle(.white).background(LibraryPalette.evergreen, in: RoundedRectangle(cornerRadius: small ? 22 : 10))
                        }.accessibilityLabel("记一笔").disabled(!people.unlocked)
                    } else { addButton(small: small) }
                }
            }
        }
        .padding(.vertical, small ? 12 : 26)
        .animation(reduced ? nil : LibraryMotion.glide, value: searching)
    }

    private func choose(_ value: ShelfFilter) {
        expandedBook = nil
        filter = value
    }

    @ViewBuilder private var filterMenu: some View {
        ForEach([ShelfFilter.all, .reading, .wanted, .finished, .downloaded], id: \.self) { value in
            Button { choose(value) } label: {
                if filter == value { Label(value.title(in: index), systemImage: "checkmark") }
                else { Text(value.title(in: index)) }
            }
        }
        Divider()
        Menu("专题") {
            ForEach(index.topics) { topic in
                Button { choose(.topic(topic.id)) } label: {
                    if filter == .topic(topic.id) { Label(topic.title, systemImage: "checkmark") }
                    else { Text(topic.title) }
                }
            }
            if !index.topics.isEmpty { Divider() }
            Button("新建专题…") { topicName = ""; newTopic = true }
        }
        if !index.inbox.isEmpty {
            Button { choose(.inbox) } label: {
                if filter == .inbox { Label("待整理", systemImage: "checkmark") }
                else { Text("待整理") }
            }
        }
        Button { choose(.archived) } label: {
            if filter == .archived { Label("归档", systemImage: "checkmark") }
            else { Text("归档") }
        }
    }

    @ViewBuilder private func content(small: Bool, width: CGFloat) -> some View {
        if route == .discover {
            ExternalSourcesView(
                model: model,
                acquisition: acquisition,
                small: small,
                width: width,
                defaultParentID: discoverParentID ?? model.rootFor(model.currentFolder),
                folderIndex: index.tree,
                onOpenDocument: { id in
                    if let item = index.items[id] {
                        open(item)
                    } else {
                        model.selectedId = id
                        model.requestSync()
                    }
                },
                onLocateDocument: { id in
                    if let item = index.items[id] {
                        locate(item)
                    } else {
                        model.requestSync()
                        navigate(.books)
                    }
                },
                onOpenSettings: settings
            )
        } else if route == .people {
            PeopleBrowser(query: peopleQuery, wide: width > 720)
        } else if revision == nil {
            ProgressView().padding(.top, 60)
        } else if route == .notes {
            NotebookBrowser(model: model, shelf: index, wide: width >= 660, folder: $noteFolder,
                            action: $noteAction, inspect: { details = $0 })
        } else {
            let items = index.results(for: filter, sortedBy: sort, ascending: sortAscending)
            let isTopic: Bool = if case .topic = filter { true } else { false }
            VStack(alignment: .leading, spacing: small ? 16 : 22) {
                if filter == .all {
                    spotlight(width: width).printEntrance()
                }
                HStack(spacing: small ? 8 : 12) {
                    HStack(spacing: small ? 6 : 10) {
                        Menu { filterMenu } label: {
                            HStack(spacing: 7) {
                                Text(filter.title(in: index)).font(shelfHeading(small ? 20 : 24)).lineLimit(1)
                                Image(systemName: "chevron.down").font(.caption)
                            }.frame(minHeight: 44)
                        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).accessibilityHint("切换藏书视图")
                        if items.isEmpty || width >= (isTopic ? 460 : 420) {
                            Text("\(items.count) 项").inkNumber(items.count).foregroundStyle(LibraryPalette.muted)
                                .font(.callout).lineLimit(1).fixedSize()
                        } else if !isTopic && width >= 370 {
                            Text("\(items.count)").inkNumber(items.count).foregroundStyle(LibraryPalette.muted)
                                .font(.callout).lineLimit(1).fixedSize()
                        }
                        if case .topic(let id) = filter {
                            Button("编辑专题") { details = index.items[id] }
                                .font(.callout.weight(.medium))
                                .foregroundStyle(LibraryPalette.pine)
                                .lineLimit(1).fixedSize()
                        }
                    }
                    Spacer(minLength: 4)
                    if !items.isEmpty {
                        HStack(spacing: 8) {
                            ShelfSortPicker(sort: $sort, ascending: $sortAscending, compact: width < (isTopic ? 580 : 520))
                            if filter != .archived && filter != .inbox {
                                ShelfLayoutPicker(list: $listMode)
                            }
                        }
                    }
                }
                if items.isEmpty {
                    if filter != .all { emptyShelf }
                } else if listMode || filter == .archived || filter == .inbox {
                    BookGrid(items: items, index: index, model: model, width: width, columns: 1,
                             spacing: 10, expanded: $expandedBook, open: { open($0) }, actions: bookMenu) { entry in
                        line(entry).printEntrance(items.prefix(5).firstIndex { $0.id == entry.item.id })
                    }
                } else {
                    grid(items, small: small, width: width)
                }
            }
        }
    }

    @ViewBuilder
    private func spotlight(width: CGFloat) -> some View {
        let resume = index.resume
        if let item = resume ?? index.books.first {
            Button { open(item, resume: resume != nil) } label: {
                ShelfSpotlight(item: item, continuing: resume != nil, width: width, active: active)
            }
            .buttonStyle(.plain)
            .contextMenu { bookMenu(item) }
        } else {
            Menu { add(parent) } label: {
                ShelfSpotlight(item: nil, continuing: false, width: width, active: active)
            }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        }
    }

    private var emptyShelf: some View {
        let notes = route == .notes
        let all = filter == .all
        return VStack(spacing: 12) {
            Image(systemName: route.label.1).font(.largeTitle).foregroundStyle(LibraryPalette.pine)
            Text(notes ? "还没有笔记" : all ? "还没有藏书" : "没有符合条件的资料").font(shelfHeading(22))
            if notes || all {
                Text(notes ? "点右上角的「＋」新建笔记，或从书里摘录。" : "点右上角的「＋」导入第一本书。")
            } else {
                if case .topic = filter { Text("在图书或笔记详情里勾选这个专题。") }
                Button("查看全部藏书") { choose(.all) }.buttonStyle(InkButtonStyle())
            }
        }.foregroundStyle(LibraryPalette.muted).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).padding(.top, 60)
    }

    private func grid(_ items: [ShelfItem], small: Bool, width: CGFloat) -> some View {
        let count = max(2, Int((width + (small ? 17 : 26)) / (small ? 111 : 150)))
        let gap: CGFloat = small ? 17 : 26
        return BookGrid(items: items, index: index, model: model, width: width, columns: count, gap: gap,
                        spacing: small ? 19 : 30, expanded: $expandedBook, open: { open($0) }, actions: bookMenu) { entry in
            let item = entry.item
            VStack(alignment: .leading, spacing: 4) {
                entry.cover
                    .padding(.bottom, small ? 6 : 10)
                Button(action: entry.activate) {
                    HStack(spacing: 5) {
                        if let color = shelfTint(item.metadata.shelfColor) { Circle().fill(color).frame(width: 7, height: 7) }
                        Text(item.title).font(.system(size: small ? 14 : 16, weight: .semibold)).lineLimit(1)
                    }.contentShape(Rectangle())
                }.accessibilityLabel(entry.label).help(entry.label)
                HStack(spacing: 3) {
                    if item.document.kind.isBookFile && !item.available {
                        Image(systemName: downloads.contains(item.id) ? "arrow.down" : "icloud")
                            .accessibilityLabel("尚未下载")
                    }
                    Text(item.byline).lineLimit(1)
                    Spacer(minLength: 0)
                    more(item)
                }.font(.system(size: small ? 12 : 13)).foregroundStyle(LibraryPalette.muted)
                entry.disclosure
            }
            .contextMenu { bookMenu(item) }.draggable(item.id)
            // Keep the animated set stable as the window gains or loses columns.
            .printEntrance(items.prefix(6).firstIndex { $0.id == item.id }.map { $0 + 1 }, hinge: true)
        }
    }

    private func line(_ entry: ShelfEntryAction) -> some View {
        let item = entry.item
        return HStack(spacing: 14) {
            Button(action: entry.activate) {
                HStack(spacing: 14) {
                    if item.document.kind.isBookFile { entry.jacket.frame(width: 44) }
                    else { Image(systemName: item.document.isCatalogTopic ? "square.stack" : "doc.text")
                        .font(.title2).frame(width: 36).foregroundStyle(LibraryPalette.pine) }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title).font(.headline).lineLimit(2)
                        Text(item.document.kind.isBookFile ? [item.byline, item.position?.summary].compactMap { $0 }.joined(separator: " · ") :
                                (item.document.isCatalogTopic ? "已归档专题" : index.tree.breadcrumb(item.document.parentId, rootName: model.rootTitle)))
                            .font(.callout).lineLimit(1).foregroundStyle(LibraryPalette.muted)
                        entry.noteLabel
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            more(item)
        }
        .padding(13).background(LibraryPalette.surface, in: RoundedRectangle(cornerRadius: 14))
        .shelfHighlight(radius: 12)
        .contextMenu { bookMenu(item) }.draggable(item.id)
    }

    private func more(_ item: ShelfItem) -> some View {
        Menu { bookMenu(item) } label: {
            Image(systemName: "ellipsis").frame(width: 38, height: 32).contentShape(Rectangle())
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("\(item.title)的更多操作")
    }

    @ViewBuilder private func bookMenu(_ item: ShelfItem) -> some View {
        let doc = item.document
        if doc.isCatalogTopic {
            Button("专题详情") { details = item }
        } else {
            if doc.kind == .folder {
                Button(model.folderPins.contains(item.id) ? "从常用文件夹移除" : "设为常用文件夹") {
                    model.toggleFolderPin(item.id)
                }
            } else if doc.kind.isBookFile {
                Button("图书详情") { details = item }
            } else if item.metadata.archived || filter == .inbox || item.metadata.category == .book || item.metadata.category == .paper {
                Button("笔记详情") { details = item }
            }
            if doc.kind == .md && !doc.catalog.archived {
                Button("移到笔记文件夹或书中") { noteAction = .move(doc) }
            }
            if !doc.isNotebookItem && (hasQuery || route != .folders) && index.tree.root(of: doc.parentId) != nil {
                Button("在文件夹中显示") { locate(item) }
            }
            if doc.kind.isBookFile && !item.available && model.client != nil && !model.isLocalWorkspace {
                Button(downloads.contains(item.id) ? "正在下载…" : "下载到本机") { download(item) }
                    .disabled(downloads.contains(item.id))
            }
            actions(doc)
        }
    }

    private func download(_ item: ShelfItem) {
        guard let client = model.client, downloads.insert(item.id).inserted else { return }
        let store = model.store
        Task {
            defer { downloads.remove(item.id) }
            do {
                try await client.downloadOpenedDocument(item.document, store: store)
                guard store === model.store, let doc = try store.loadDocument(id: item.id),
                      let i = model.documents.firstIndex(where: { $0.id == item.id }) else { return }
                model.documents[i] = doc
                // Indexing is optional. A searchable-text failure does not undo a verified download.
                _ = await Task.detached(priority: .utility) { try? store.readerPages(for: doc).count }.value
            } catch {
                if store === model.store { model.reportLocal("下载图书", error: error) }
            }
        }
    }

}

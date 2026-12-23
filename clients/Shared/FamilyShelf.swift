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
    var byline: String {
        if !metadata.authors.isEmpty { return metadata.authors.joined(separator: "、") }
        return document.kind == .pdf ? "PDF" : "笔记"
    }
    var fraction: Double? {
        guard let position, let count = position.totalPages, count > position.pageIndex else { return nil }
        return Double(position.pageIndex + 1) / Double(count)
    }

    init(_ document: LibraryDocument) {
        self.document = document
        let m = document.catalog
        metadata = m
        let name = m.title.trimmingCharacters(in: .whitespacesAndNewlines)
        title = name.isEmpty ? FileNames.editingBase(document.name, kind: document.kind) : name
        position = m.readingPositions.filter { p in
            p.pageIndex >= 0 && p.pageIndex < (p.totalPages ?? Int.max) && p.fileHash != nil &&
                (m.originalFileHash == nil || p.fileHash == m.originalFileHash)
        }.max { $0.updatedAt < $1.updatedAt }
        available = document.pdfPath.map { FileManager.default.isReadableFile(atPath: $0) } ?? false
    }
}

struct ShelfIndex: Sendable {
    var tree = FolderIndex()
    var items: [String: ShelfItem] = [:]
    var books: [ShelfItem] = []
    var topics: [ShelfItem] = []
    var notes: [ShelfItem] = []
    var reading: [ShelfItem] = []
    var wanted: [ShelfItem] = []
    var finished: [ShelfItem] = []
    var downloaded: [ShelfItem] = []
    var recommended: [ShelfItem] = []

    init(_ documents: [LibraryDocument] = [], roots: [String] = ["root"]) {
        for doc in documents where doc.state == "active" && !doc.parentId.isEmpty {
            if Task.isCancelled { return }
            let item = ShelfItem(doc)
            items[item.id] = item
            let m = item.metadata
            if m.archived { continue }
            if doc.kind == .folder {
                if m.category == .topic { topics.append(item) }
                continue
            }
            if doc.kind == .md { notes.append(item) }
            if doc.kind == .pdf || m.category == .book || m.category == .paper { books.append(item) }
            if item.available { downloaded.append(item) }
            if m.readingStatus == .reading { reading.append(item) }
            if m.readingStatus == .finished { finished.append(item) }
            if m.readingStatus == .toRead && m.wantToRead == true { wanted.append(item) }
            if let note = m.recommendation, !note.isEmpty { recommended.append(item) }
        }
        tree = FolderIndex(documents, roots: roots, metadata: items)
        books.sort { ($0.metadata.importedAt ?? .distantPast) > ($1.metadata.importedAt ?? .distantPast) }
        reading.sort { ($0.position?.updatedAt ?? .distantPast) > ($1.position?.updatedAt ?? .distantPast) }
        recommended.sort { ($0.metadata.recommendedAt ?? .distantPast) > ($1.metadata.recommendedAt ?? .distantPast) }
    }
}

// Render only visible, local first pages. Serial access bounds decode work while scrolling.
private actor ShelfThumbnails {
    static let shared = ShelfThumbnails()
    private let cache = NSCache<NSString, CGImage>()
    init() { cache.totalCostLimit = 24 * 1024 * 1024 }

    func image(path: String) -> CGImage? {
        guard !Task.isCancelled, let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attributes[.modificationDate] as? Date else { return nil }
        let key = "\(path)#\(modified.timeIntervalSince1970)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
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
            .task(id: item.document.pdfPath) {
                thumbnail = nil
                guard item.available, let path = item.document.pdfPath else { return }
                let image = await ShelfThumbnails.shared.image(path: path)
                if !Task.isCancelled { withAnimation(reduced ? nil : LibraryMotion.fade) { thumbnail = image } }
            }
    }
}

private enum Destination: Hashable {
    case home, books, recommendations, reading, wanted, finished, notes, downloaded, folders, profile, topic(String)

    var label: (String, String) {
        switch self {
        case .home: ("首页", "house")
        case .books: ("全部藏书", "books.vertical")
        case .recommendations: ("家人推荐", "person.2")
        case .reading: ("在读", "book")
        case .wanted: ("想读", "bookmark")
        case .finished: ("已读", "checkmark.circle")
        case .notes: ("我的摘记", "square.and.pencil")
        case .downloaded: ("已下载", "arrow.down.to.line")
        case .folders: ("文件夹", "folder")
        case .profile: ("我的", "person")
        case .topic: ("家庭书架", "book.closed")
        }
    }
}

struct FamilyShelf<Add: View, Tools: View, Actions: View>: View {
    @ObservedObject var model: AppModel
    let active: Bool
    @ViewBuilder var add: () -> Add
    @ViewBuilder var tools: () -> Tools
    @ViewBuilder var actions: (LibraryDocument) -> Actions
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Namespace private var selection
    @State private var index = ShelfIndex()
    @State private var revision: Int?
    @State private var route: Destination = .home
    @State private var listMode = false
    @State private var details: ShelfItem?
    @State private var writing: ShelfItem?
    @State private var draft = ""
    @State private var searching = false
    @FocusState private var focused: Bool
    @State private var downloads: Set<String> = []
    @State private var locatedID: String?
    @State private var creatingFolder = false
    @State private var folderDraft = ""

    private var name: String {
        model.isLocalWorkspace || model.username.isEmpty ? "读者" : model.username
    }
    private var greeting: String {
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<12: "早上好，\(name)"
        case 12..<18: "下午好，\(name)"
        default: "晚上好，\(name)"
        }
    }
    private var hasQuery: Bool { !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var title: String {
        if hasQuery { return "搜索结果" }
        switch route {
        case .home: return greeting
        case .folders: return model.isAtRoot ? "文件夹" : index.tree.folders[model.currentFolder]?.name ?? model.folderName
        case .topic(let id): return index.items[id]?.title ?? "家庭书架"
        default: return route.label.0
        }
    }
    private var results: [ShelfItem] {
        switch route {
        case .books: return index.books
        case .reading: return index.reading
        case .wanted: return index.wanted
        case .finished: return index.finished
        case .notes: return index.notes
        case .downloaded: return index.downloaded
        case .recommendations: return index.recommended
        case .topic(let id): return (index.books + index.notes.filter { $0.metadata.category == .note }).filter { $0.metadata.topicIDs.contains(id) }
        default: return []
        }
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
                        if let revision, route == .folders || hasQuery {
                            FolderBrowser(model: model, index: index, revision: revision,
                                          width: width - 2 * inset, inset: inset,
                                          fromFolder: route == .folders, locatedID: $locatedID,
                                          open: { open($0) }, visit: visit, locate: locate,
                                          create: beginFolder, actions: { bookMenu($0) })
                        } else {
                            ScrollView {
                                content(small: small, width: width - 2 * inset)
                                    .padding(.horizontal, inset)
                                    .padding(.bottom, 36)
                            }
                            .scrollIndicators(.never)
                        }
                    }
                    .id(sectionID)
                    .transition(reduced ? .opacity : .asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 14)),
                        removal: .opacity))
                    .animation(reduced ? LibraryMotion.fade : LibraryMotion.glide, value: sectionID)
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
        }
        .onChange(of: active) { if !active { focused = false } }
        .onChange(of: model.currentFolder) {
            if active && model.selectedId == nil && !hasQuery { route = .folders }
        }
        .alert("新建文件夹", isPresented: $creatingFolder) {
            TextField("文件夹名称", text: $folderDraft)
            Button("取消", role: .cancel) {}
            Button("创建") { locatedID = model.newFolder(named: folderDraft) }
                .disabled(!FileNames.isValidStoredName(folderDraft))
        } message: {
            Text("添加到「\(model.folderName)」")
        }
        .sheet(item: $details) { item in
            if let current = index.items[item.id] { bookDetails(current) }
            else { Text("该图书已移出书架").padding() }
        }
        .sheet(item: Binding(get: { details == nil ? writing : nil }, set: { writing = $0 })) { item in
            recommendationEditor(item)
        }
    }

    private func beginFolder() {
        navigate(.folders)
        folderDraft = ""
        creatingFolder = true
    }

    private func visit(_ id: String) {
        if model.visitDirectory(id) { navigate(.folders) }
    }

    private func locate(_ item: ShelfItem) {
        guard model.visitDirectory(item.document.parentId) else { return }
        navigate(.folders)
        locatedID = item.id
    }

    private func navigate(_ destination: Destination) {
        locatedID = nil
        if !model.query.isEmpty { model.query = "" }
        focused = false
        searching = false
        route = destination
    }

    private func open(_ item: ShelfItem, resume: Bool = false) {
        focused = false
        if item.document.kind == .folder {
            if model.openFolder(item.document) { navigate(.folders) }
        } else if hasQuery {
            model.selectLibraryRow(item.id)
        } else {
            model.openDocument(item.document)
            if resume, let position = item.position, let hash = position.fileHash {
                model.requestPDFPage(position.pageIndex, document: item.document, verifiedHash: hash)
            }
        }
    }


    private var avatar: some View {
        Text(String(name.prefix(1)).uppercased()).font(.system(size: 15, weight: .semibold))
            .foregroundStyle(LibraryPalette.evergreen).frame(width: 35, height: 35)
            .background(Color(red: 0.93, green: 0.83, blue: 0.68), in: Circle())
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
                    row(.home)
                    row(.books)
                    row(.folders)
                    row(.recommendations)
                    personalSections
                }
                .animation(reduced ? nil : LibraryMotion.turn, value: route)
            }
            .scrollIndicators(.never)
            Divider()
            Menu {
                tools()
            } label: {
                HStack {
                    avatar
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name).font(.headline).lineLimit(1)
                        Text(model.workspaceStatusTitle).font(.caption).foregroundStyle(LibraryPalette.muted)
                    }
                    Spacer()
                    Image(systemName: "gearshape").font(.title3)
                }.padding(.vertical, 16).padding(.horizontal, 6).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .accessibilityLabel("账户和设置").help(model.syncStatusLine)
        }
        .padding(.horizontal, 16)
        .background(LibraryPalette.panel.ignoresSafeArea())
    }

    @ViewBuilder private var personalSections: some View {
        groupHeading("我的阅读")
        row(.reading, index.reading.count)
        row(.wanted, index.wanted.count)
        row(.finished, index.finished.count)
        row(.notes, index.notes.count)
        row(.downloaded, index.downloaded.count)
        groupHeading("家庭书架")
        ForEach(index.topics) { topic in row(.topic(topic.id), item: topic) }
        Button { model.catalogPresented = true } label: {
            Label("整理书架", systemImage: "slider.horizontal.3")
                .frame(maxWidth: .infinity, alignment: .leading).padding(13).contentShape(Rectangle())
        }.foregroundStyle(LibraryPalette.muted)
    }

    private func groupHeading(_ text: String) -> some View {
        Text(text).font(.caption.weight(.medium)).tracking(1.1).foregroundStyle(LibraryPalette.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 14).padding(.top, 20).padding(.bottom, 7)
    }

    private func row(_ destination: Destination, _ count: Int? = nil, item: ShelfItem? = nil) -> some View {
        let selected = route == destination && !hasQuery
        return Button { navigate(destination) } label: {
            HStack(spacing: 10) {
                Image(systemName: destination.label.1).frame(width: 20)
                    .foregroundStyle(shelfTint(item?.metadata.shelfColor ?? "") ?? (selected ? LibraryPalette.pine : LibraryPalette.ink))
                Text(item?.title ?? destination.label.0).lineLimit(1)
                Spacer(minLength: 0)
                if let count { Text("\(count)").font(.system(size: 13)).inkNumber(count).foregroundStyle(LibraryPalette.muted) }
            }
            .font(.system(size: 15, weight: selected ? .semibold : .regular))
            .padding(.horizontal, 13).frame(height: 43)
            .foregroundStyle(selected ? LibraryPalette.pine : LibraryPalette.ink)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 9).fill(LibraryPalette.selected)
                        .matchedGeometryEffect(id: "rail", in: selection)
                }
            }
            .shelfHighlight(radius: 9)
            .contentShape(Rectangle())
        }.accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            tab(.home, "首页")
            tab(.books, "藏书")
            tab(.folders, "文件夹")
            tab(.recommendations, "推荐")
            tab(.profile, "我的")
        }
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Divider() }
        .animation(reduced ? nil : LibraryMotion.turn, value: route)
        .background(LibraryPalette.paper.ignoresSafeArea())
    }

    private func tab(_ destination: Destination, _ label: String) -> some View {
        let selected = destination == route || (destination == .profile && ![.home, .books, .folders, .recommendations].contains(route))
        return Button { navigate(destination) } label: {
            VStack(spacing: 5) {
                Image(systemName: destination.label.1).font(.system(size: 19, weight: selected ? .semibold : .regular))
                Text(label).font(.caption2.weight(.medium))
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
            TextField("搜书名、作者、文件夹或正文", text: $model.query)
                .textFieldStyle(.plain).focused($focused)
                .foregroundStyle(LibraryPalette.ink).autocorrectionDisabled()
            if model.searching { ProgressView().controlSize(.small) }
            if !model.query.isEmpty || searching {
                Button { navigate(route) } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 24, height: 36)
                }.accessibilityLabel("关闭搜索")
            }
            #if os(macOS)
            if model.query.isEmpty && !searching {
                Button("⌘ K") { focused = true }.keyboardShortcut("k")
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
        .scaleEffect(focused && !reduced ? 1.025 : 1, anchor: .trailing)
        .animation(reduced ? nil : LibraryMotion.touch, value: focused)
    }

    private func addButton(small: Bool) -> some View {
        Menu {
            Text("添加到「\(model.folderName)」")
            add()
            Button("新建文件夹", action: beginFolder)
        } label: {
            HStack {
                Image(systemName: "plus")
                if !small { Text("添加图书") }
            }
            .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
            .frame(width: small ? 36 : 116, height: small ? 36 : 40)
            .background(LibraryPalette.evergreen, in: RoundedRectangle(cornerRadius: small ? 18 : 10))
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().accessibilityLabel("添加图书")
    }

    private func header(small: Bool, width: CGFloat) -> some View {
        HStack(spacing: small ? 10 : 15) {
            if small && (searching || hasQuery) {
                searchField
            } else {
                if route == .folders && !model.isAtRoot && !hasQuery {
                    Button { locatedID = nil; model.goUp() } label: { Image(systemName: "chevron.left").frame(width: 26, height: 36) }
                        .accessibilityLabel("上一级")
                } else if small && route == .home && !hasQuery {
                    Button { navigate(.profile) } label: { avatar }.accessibilityLabel("我的")
                }
                Text(title).font(shelfHeading(small ? 22 : 30)).lineLimit(1).minimumScaleFactor(0.68)
                    .accessibilityAddTraits(.isHeader)
                    .id(title)
                    .transition(LibraryMotion.typeset(reduced: reduced))
                    .animation(reduced ? LibraryMotion.fade : LibraryMotion.glide, value: title)
                    .clipped()
                Spacer(minLength: 0)
                if small {
                    Button { searching = true; focused = true } label: {
                        Image(systemName: "magnifyingglass").font(.system(size: 18)).frame(width: 36, height: 40)
                    }.accessibilityLabel("搜索")
                } else {
                    searchField.frame(width: min(272, width * 0.31))
                }
                addButton(small: small)
            }
        }
        .padding(.vertical, small ? 18 : 32)
        .animation(reduced ? nil : LibraryMotion.glide, value: searching)
    }

    @ViewBuilder private func content(small: Bool, width: CGFloat) -> some View {
        if revision == nil {
            ProgressView().padding(.top, 60)
        } else if route == .home && !hasQuery {
            VStack(alignment: .leading, spacing: small ? 24 : 36) {
                ShelfShowcase(items: index.featured, width: width, details: { details = $0 },
                              open: { open($0, resume: $0.metadata.readingStatus == .reading) }) {
                    add()
                    Button("新建文件夹", action: beginFolder)
                } bookMenu: { bookMenu($0) }
                if !index.books.isEmpty {
                    VStack(spacing: small ? 14 : 19) {
                        heading("最近入藏", destination: .books, link: "全部藏书", small: small)
                        grid(Array(index.books.prefix(6)), small: small, width: width)
                    }
                }
                if !index.recommended.isEmpty {
                    VStack(spacing: 16) {
                        heading("家人推荐", destination: .recommendations, link: "查看全部", small: small)
                        recommendations(Array(index.recommended.prefix(2)), width: width)
                    }
                }
                if !index.notes.isEmpty {
                    heading("我的摘记", destination: .notes, link: "查看全部", small: small)
                    ForEach(index.notes.prefix(3)) { line($0) }
                }
            }
        } else if route == .profile && !hasQuery {
            VStack(spacing: 3) {
                HStack {
                    avatar
                    VStack(alignment: .leading) {
                        Text(name).font(.headline)
                        Text(model.syncStatusLine).font(.caption).foregroundStyle(LibraryPalette.muted)
                    }
                    Spacer()
                    Menu { tools() } label: { Image(systemName: "gearshape").font(.title2).frame(width: 44, height: 44) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("账户和设置")
                }
                personalSections
            }
        } else {
            collection(results, small: small, width: width)
        }
    }

    private func heading(_ text: String, destination: Destination, link: String, small: Bool) -> some View {
        HStack {
            Text(text).font(shelfHeading(small ? 20 : 24)).accessibilityAddTraits(.isHeader)
            Spacer()
            Button { navigate(destination) } label: {
                HStack { Text(link); Image(systemName: "chevron.right").font(.caption) }
                    .font(.system(size: 13)).foregroundStyle(LibraryPalette.muted)
            }
        }
    }


    private func collection(_ items: [ShelfItem], small: Bool, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            if small && route == .books && !index.topics.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(index.topics) { topic in
                            Button { navigate(.topic(topic.id)) } label: { Label(topic.title, systemImage: "book.closed") }
                        }
                    }.buttonStyle(InkButtonStyle())
                }
            }
            HStack {
                Text("\(items.count) 项").inkNumber(items.count).foregroundStyle(LibraryPalette.muted)
                Spacer()
                if route != .recommendations {
                    Button { listMode.toggle() } label: {
                        Image(systemName: listMode ? "square.grid.2x2" : "list.bullet").font(.title3)
                            .contentTransition(reduced ? .identity : .symbolEffect(.replace))
                    }.accessibilityLabel(listMode ? "封面视图" : "列表视图")
                }
            }
            if items.isEmpty && !model.searching {
                emptyShelf
            } else if listMode && route != .recommendations {
                LazyVStack(spacing: 12) {
                    ForEach(items) { item in
                        line(item).printEntrance(items.prefix(9).firstIndex { $0.id == item.id })
                    }
                }
            } else if route == .recommendations {
                recommendations(items, width: width)
            } else {
                grid(items, small: small, width: width)
            }
        }
        .animation(reduced ? LibraryMotion.fade : LibraryMotion.glide, value: listMode)
    }

    private var emptyShelf: some View {
        let text: String = switch route {
        case .recommendations: "在书名旁点「…」，写一句推荐语。"
        case .wanted: "在书名旁点「…」，选择「加入想读」。"
        case .downloaded: "打开一本云端图书，或在菜单中选择「下载到本机」。"
        case .notes: "新建一篇笔记，或在阅读时摘录原文。"
        case .reading: "翻页后，阅读进度会显示在这里。"
        case .finished: "在图书菜单中将读完的书标为已读。"
        case .topic: "在「整理书架」中添加图书。"
        default: "从右上角添加图书或笔记。"
        }
        return VStack(spacing: 14) {
            Image(systemName: hasQuery ? "magnifyingglass" : route.label.1).font(.largeTitle)
                .foregroundStyle(LibraryPalette.pine).printEntrance(0, hinge: true)
            Text(hasQuery ? "没有找到匹配的内容" : "这里还没有内容").font(shelfHeading(22)).printEntrance(1)
            Text(hasQuery ? "换个书名、作者或正文关键词试试。" : text).foregroundStyle(LibraryPalette.muted).printEntrance(2)
        }.multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.top, 64)
    }

    private func grid(_ items: [ShelfItem], small: Bool, width: CGFloat) -> some View {
        let count = width >= 735 ? 6 : width >= 540 ? 4 : width >= 300 ? 3 : 2
        let gap: CGFloat = small ? 17 : 26
        // Let the first rows unfold diagonally. Later cells simply track scroll.
        var entrance = [String: Int]()
        for (position, item) in items.prefix(count * 3).enumerated() {
            entrance[item.id] = position / count + position % count
        }
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: gap, alignment: .top), count: count),
                         spacing: small ? 19 : 30) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Button { details = item } label: { Jacket(item: item) }
                        .buttonStyle(JacketButtonStyle())
                        .accessibilityLabel("查看《\(item.title)》详情")
                        .padding(.bottom, small ? 6 : 10)
                    Button { open(item) } label: {
                        HStack(spacing: 5) {
                                if let color = shelfTint(item.metadata.shelfColor) { Circle().fill(color).frame(width: 7, height: 7) }
                                Text(item.title).font(.system(size: small ? 14 : 16, weight: .semibold)).lineLimit(1)
                        }.contentShape(Rectangle())
                    }.help("打开《\(item.title)》")
                    HStack(spacing: 3) {
                        if item.document.kind == .pdf && !item.available {
                            Image(systemName: downloads.contains(item.id) ? "arrow.down" : "icloud")
                                .accessibilityLabel("尚未下载")
                        }
                        Text(item.byline).lineLimit(1)
                        Spacer(minLength: 0)
                        more(item)
                    }.font(.system(size: small ? 12 : 13)).foregroundStyle(LibraryPalette.muted)
                }
                .printEntrance(entrance[item.id], hinge: true)
                .shelfScroll()
                .contextMenu { bookMenu(item) }.draggable(item.id)
            }
        }
    }

    private func line(_ item: ShelfItem) -> some View {
        HStack(spacing: 14) {
            Button { open(item) } label: {
                HStack(spacing: 14) {
                    Jacket(item: item).frame(width: 44)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title).font(.headline).lineLimit(2)
                        Text([item.byline, item.position?.summary].compactMap { $0 }.joined(separator: " · "))
                            .font(.callout).lineLimit(1).foregroundStyle(LibraryPalette.muted)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            more(item)
        }
        .padding(13).background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 12))
        .shelfHighlight(radius: 12)
        .shelfScroll()
        .contextMenu { bookMenu(item) }.draggable(item.id)
    }

    private func recommendations(_ items: [ShelfItem], width: CGFloat) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 18), count: width > 700 ? 2 : 1), spacing: 16) {
            ForEach(items) { item in
                Button { open(item) } label: {
                    HStack(spacing: 20) {
                        Jacket(item: item).frame(width: 64)
                        VStack(alignment: .leading, spacing: 12) {
                            Text("《\(item.title)》").font(.headline).lineLimit(1)
                            Text(item.metadata.recommendation ?? "").font(.body).lineLimit(3).foregroundStyle(LibraryPalette.muted)
                        }
                        Spacer(minLength: 0)
                    }.padding(20).background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 15))
                        .shelfHighlight(radius: 15)
                        .printEntrance(items.prefix(6).firstIndex { $0.id == item.id })
                }.contextMenu { bookMenu(item) }
            }
        }
    }

    private func more(_ item: ShelfItem) -> some View {
        Menu { bookMenu(item) } label: {
            Image(systemName: "ellipsis").frame(width: 25, height: 18).contentShape(Rectangle())
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("\(item.title)的更多操作")
    }

    @ViewBuilder private func bookMenu(_ item: ShelfItem) -> some View {
        Button("打开") { open(item) }
        if item.document.kind == .folder {
            Button(model.folderPins.contains(item.id) ? "从常用文件夹移除" : "设为常用文件夹") {
                model.toggleFolderPin(item.id)
            }
        }
        if hasQuery || route != .folders {
            if index.tree.root(of: item.document.parentId) != nil {
                Button("在文件夹中显示") { locate(item) }
            }
        }
        if item.document.kind != .folder {
            Button("图书详情") { details = item }
            if item.document.kind == .pdf && !item.available && model.client != nil && !model.isLocalWorkspace {
                Button(downloads.contains(item.id) ? "正在下载…" : "下载到本机") { download(item) }
                    .disabled(downloads.contains(item.id))
            }
            Button(item.metadata.recommendation == nil ? "推荐给家人…" : "编辑推荐语…") {
                draft = item.metadata.recommendation ?? ""
                writing = item
            }
            if item.metadata.wantToRead == true && item.metadata.readingStatus == .toRead {
                Button("移出想读") { update(item) { $0.wantToRead = nil } }
            } else {
                Button("加入想读") { update(item) { $0.readingStatus = .toRead; $0.wantToRead = true } }
            }
            Button("标为在读") { update(item) { $0.readingStatus = .reading; $0.wantToRead = nil } }
            Button("标为已读") { update(item) { $0.readingStatus = .finished; $0.wantToRead = nil } }
            Divider()
        }
        actions(item.document)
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

    private func update(_ item: ShelfItem, change: (inout CatalogMetadata) -> Void) {
        do {
            _ = try model.store.updateCatalog(id: item.id, mutate: change)
            model.catalogChanged()
            writing = nil
        } catch { model.reportLocal("更新藏书", error: error) }
    }

    private func bookDetails(_ item: ShelfItem) -> some View {
        let m = item.metadata
        let wants = m.wantToRead == true && m.readingStatus == .toRead
        let reading = m.readingStatus == .reading
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    Text("图书详情").font(shelfHeading(23))
                    Spacer()
                    Button { details = nil } label: {
                        Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(LibraryPalette.muted)
                    }.keyboardShortcut(.cancelAction).accessibilityLabel("关闭")
                }
                HStack(spacing: 22) {
                    Jacket(item: item).frame(width: 110).printEntrance(0, hinge: true)
                    VStack(alignment: .leading, spacing: 12) {
                        Text(item.title).font(shelfHeading(24)).lineLimit(3).minimumScaleFactor(0.75).printEntrance(1)
                        Text(item.byline).foregroundStyle(LibraryPalette.muted).printEntrance(2)
                        if let position = item.position, reading {
                            Text(position.summary).font(.caption)
                            if let fraction = item.fraction { ProgressView(value: fraction) }
                        }
                        Button {
                            details = nil
                            open(item, resume: reading)
                        } label: { ShelfActionLabel(title: reading ? "继续阅读" : "打开阅读", small: true) }
                    }
                }
                if index.tree.root(of: item.document.parentId) != nil {
                    Button { details = nil; locate(item) } label: {
                        Label(index.tree.breadcrumb(item.document.parentId, rootName: model.rootTitle), systemImage: "folder")
                            .foregroundStyle(LibraryPalette.pine).multilineTextAlignment(.leading)
                    }.help("在文件夹中显示")
                }
                if !m.abstract.isEmpty { Text(m.abstract).lineSpacing(5).textSelection(.enabled) }
                if let recommendation = m.recommendation {
                    Text(recommendation).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 12))
                }
                Divider()
                if reading || m.readingStatus == .finished {
                    Button {
                        update(item) { $0.readingStatus = reading ? .finished : .reading; $0.wantToRead = nil }
                    } label: { Label(reading ? "标为已读" : "移回在读", systemImage: reading ? "checkmark.circle" : "book") }
                } else {
                    Button {
                        update(item) { $0.readingStatus = .toRead; $0.wantToRead = wants ? nil : true }
                    } label: { Label(wants ? "移出想读" : "加入想读", systemImage: wants ? "bookmark.fill" : "bookmark") }
                }
                if item.document.kind == .pdf {
                    if item.available {
                        Label("已下载到本机", systemImage: "checkmark.icloud").foregroundStyle(LibraryPalette.muted)
                    } else if model.client != nil && !model.isLocalWorkspace {
                        Button { download(item) } label: {
                            Label(downloads.contains(item.id) ? "正在下载…" : "下载到本机", systemImage: "arrow.down.circle")
                        }.disabled(downloads.contains(item.id))
                    } else {
                        Label("本机暂时没有这本书的原件", systemImage: "icloud.slash").foregroundStyle(LibraryPalette.muted)
                    }
                }
                Button {
                    draft = m.recommendation ?? ""
                    writing = item
                } label: { Label(m.recommendation == nil ? "推荐给家人" : "编辑推荐语", systemImage: "paperplane") }
                ForEach(index.topics.filter { m.topicIDs.contains($0.id) }) { topic in
                    Button { details = nil; navigate(.topic(topic.id)) } label: {
                        Label(topic.title, systemImage: "book.closed")
                    }
                }
                if let error = model.localOperationError { Text(error).foregroundStyle(.red).font(.callout) }
            }.padding(24)
        }
        .buttonStyle(ShelfButtonStyle()).foregroundStyle(LibraryPalette.ink).background(LibraryPalette.paper)
        .frame(minWidth: 310, idealWidth: 510, minHeight: 400, idealHeight: 560)
        .sheet(item: $writing) { selection in recommendationEditor(selection) }
    }

    private func recommendationEditor(_ item: ShelfItem) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("推荐给家人").font(shelfHeading(24))
            Text("《\(item.title)》").font(.headline).lineLimit(2)
            TextField("写一句推荐语", text: $draft, axis: .vertical).lineLimit(3...6).textFieldStyle(.roundedBorder)
            Text(model.isLocalWorkspace ? "保存到这台设备的书架。" : "推荐语会同步到使用这个书库的设备。")
                .font(.caption).foregroundStyle(LibraryPalette.muted)
            HStack {
                if item.metadata.recommendation != nil {
                    Button("撤下推荐", role: .destructive) {
                        update(item) { $0.recommendation = nil; $0.recommendedAt = nil }
                    }
                }
                Spacer()
                Button("取消") { writing = nil }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    update(item) { $0.recommendation = draft.trimmingCharacters(in: .whitespacesAndNewlines); $0.recommendedAt = Date() }
                }
                .buttonStyle(InkButtonStyle(prominent: true))
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24).frame(minWidth: 310, idealWidth: 440).background(LibraryPalette.paper)
        .presentationDetents([.medium, .large])
    }
}

/// Bound the display to five books. Keep the current reading order and
/// deduplicate books that are both notes and catalog entries.
extension ShelfIndex {
    var featured: [ShelfItem] {
        var seen = Set<String>()
        var display: [ShelfItem] = []
        for section in [reading, books, notes] {
            for item in section.prefix(5) where seen.insert(item.id).inserted {
                display.append(item)
                if display.count == 5 { return display }
            }
        }
        return display
    }
}

enum BookFan {
    static func slot(_ index: Int, focus: Int, count: Int) -> Int {
        let distance = (index - focus + count) % count
        return distance > count / 2 ? distance - count : distance
    }

    static func step(_ direction: Int, from index: Int, count: Int) -> Int {
        (index + direction + count) % count
    }
}

private struct ShelfShowcase<Add: View, Context: View>: View {
    let items: [ShelfItem]
    let width: CGFloat
    let details: (ShelfItem) -> Void
    let open: (ShelfItem) -> Void
    @ViewBuilder var add: () -> Add
    @ViewBuilder var bookMenu: (ShelfItem) -> Context
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var pickedID: String?
    @State private var plate = 0
    @State private var spread = false
    @State private var hovered = false
    @GestureState(resetTransaction: Transaction(animation: LibraryMotion.touch)) private var drag: CGFloat = 0

    // These are the library's unlettered jacket illustrations, never documents.
    private let designs = [0, 3, 2, 11, 5]
    private var empty: Bool { items.isEmpty }
    private var compact: Bool { width < 490 }
    private var count: Int { empty ? designs.count : items.count }
    private var focus: Int { empty ? plate : items.firstIndex(where: { $0.id == pickedID }) ?? 0 }
    private var cover: CGFloat {
        if compact { return min(empty ? 138 : 100, width * 0.32) }
        return min(empty ? 199 : 152, width * 0.17)
    }
    private var ink: Color { Color(red: 0.09, green: 0.21, blue: 0.18) }

    var body: some View {
        Group {
            if compact {
                VStack(spacing: empty ? 22 : 10) {
                    fan.frame(height: cover * 1.89)
                    copy.frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 22).padding(.vertical, 24)
            } else {
                HStack(spacing: 0) {
                    copy.frame(width: width * 0.395, alignment: .leading)
                    fan.frame(width: width * 0.49, height: cover * 1.94)
                }
                .frame(minHeight: empty ? 318 : 240)
                .padding(.vertical, empty ? 30 : 13)
            }
        }
        .frame(width: width)
        .foregroundStyle(ink)
        .background {
            ZStack(alignment: .bottomTrailing) {
                Color(red: 0.94, green: 0.93, blue: 0.88)
                Image("LibraryLandscape").resizable().scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .scaleEffect(spread || reduced ? 1 : 1.09, anchor: .bottomTrailing)
                    .mask(LinearGradient(colors: [.clear, .black.opacity(0.32), .black],
                                         startPoint: compact ? .bottom : .leading, endPoint: compact ? .top : .trailing))
                    .accessibilityHidden(true)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: compact ? 17 : 22))
        .animation(reduced ? nil : LibraryMotion.glide, value: empty)
        .animation(reduced ? nil : LibraryMotion.glide, value: focus)
        .onAppear { withAnimation(reduced ? nil : LibraryMotion.turn.delay(0.06)) { spread = true } }
    }

    @ViewBuilder private var copy: some View {
        if empty {
            VStack(alignment: .leading, spacing: compact ? 12 : 18) {
                imprint("EX LIBRIS").printEntrance()
                Text("家庭图书馆").font(shelfHeading(compact ? 35 : min(62, width * 0.069)))
                    .lineLimit(1).minimumScaleFactor(0.7).printEntrance(1)
                Text("把第一本书放上书架").font(.system(size: compact ? 15 : 17)).printEntrance(2)
                Menu(content: add) { ShelfActionLabel(title: "添加图书", small: compact) }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .padding(.top, 8).printEntrance(3)
            }
        } else {
            let item = items[focus]
            let resume = item.metadata.readingStatus == .reading
            VStack(alignment: .leading, spacing: compact ? 11 : 15) {
                Button { open(item) } label: {
                    VStack(alignment: .leading, spacing: compact ? 7 : 11) {
                        imprint(resume ? "继续阅读" : "开始阅读")
                        Text(item.title).font(shelfHeading(compact ? 26 : min(40, width * 0.052)))
                            .lineLimit(2).minimumScaleFactor(0.68)
                            .accessibilityAddTraits(.isHeader)
                        Text([item.byline, item.position?.summary].compactMap { $0 }.joined(separator: "  ·  "))
                            .font(.system(size: compact ? 13 : 14)).lineLimit(1).minimumScaleFactor(0.8)
                        if let fraction = item.fraction {
                            HStack(spacing: 9) {
                                ReadingProgress(fraction: fraction, color: LibraryPalette.evergreen)
                                    .frame(maxWidth: 190).frame(height: 4)
                                    .background(.black.opacity(0.1), in: Capsule())
                                Text("\(Int(fraction * 100))%").font(.caption.weight(.semibold))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .id(item.id).transition(LibraryMotion.typeset(reduced: reduced))
                    .animation(reduced ? LibraryMotion.fade : LibraryMotion.glide, value: item.id)
                }
                .contextMenu { bookMenu(item) }
                HStack(spacing: 3) {
                    Button { open(item) } label: {
                        ShelfActionLabel(title: resume ? "接着读" : "打开阅读", small: compact || width < 700)
                    }
                    Spacer(minLength: 0)
                    if count > 1 {
                        stepButton(-1)
                        Text("\(focus + 1)/\(count)").font(.caption).inkNumber(focus)
                        stepButton(1)
                    }
                }
            }
            .printEntrance(1)
        }
    }

    private func imprint(_ title: String) -> some View {
        HStack(spacing: 10) {
            Rectangle().frame(width: 30, height: 1)
                .scaleEffect(x: spread || reduced ? 1 : 0, anchor: .leading)
            Text(title).tracking(2.5).font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(LibraryPalette.evergreen)
    }

    private func stepButton(_ direction: Int) -> some View {
        Button { advance(direction) } label: {
            Image(systemName: direction < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: compact || width >= 645 ? 44 : 32, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(direction < 0 ? "上一本" : "下一本")
    }

    private func advance(_ direction: Int) {
        let next = BookFan.step(direction, from: focus, count: count)
        if empty { plate = next } else { pickedID = items[next].id }
    }

    private var fan: some View {
        ZStack {
            if empty {
                Button { advance(1) } label: {
                    ZStack {
                        ForEach(designs.indices, id: \.self) { i in
                            leaf(i) {
                                Image("Jacket\(designs[i])").resizable()
                                    .overlay(alignment: .leading) {
                                        LinearGradient(colors: [.black.opacity(0.35), .white.opacity(0.28), .clear],
                                                       startPoint: .leading, endPoint: .trailing)
                                            .frame(width: cover * 0.07)
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }.accessibilityLabel("切换封面插画")
            } else {
                ForEach(items) { item in
                    let index = items.firstIndex(where: { $0.id == item.id }) ?? 0
                    let selected = index == focus
                    leaf(index) {
                        Button {
                            if selected { details(item) } else { pickedID = item.id }
                        } label: {
                            Jacket(item: item)
                        }
                        .buttonStyle(JacketButtonStyle())
                        .accessibilityLabel(selected ? "查看《\(item.title)》详情" : "展示《\(item.title)》")
                        .contextMenu { bookMenu(item) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .animation(reduced ? nil : LibraryMotion.turn, value: focus)
        .animation(reduced ? nil : LibraryMotion.glide, value: hovered)
        .onHover { hovered = $0 }
        .simultaneousGesture(DragGesture(minimumDistance: 20)
            .updating($drag) { value, progress, _ in
                guard count > 1, !reduced, abs(value.translation.width) > abs(value.translation.height) else { return }
                progress = max(-1, min(1, value.translation.width / cover))
            }
            .onEnded { value in
                let delta = value.translation
                if abs(delta.width) > max(26, abs(delta.height) * 1.4) { advance(delta.width < 0 ? 1 : -1) }
            })
    }

    private func leaf<Content: View>(_ i: Int, @ViewBuilder content: () -> Content) -> some View {
        let slot = BookFan.slot(i, focus: focus, count: count)
        let depth = CGFloat(abs(slot))
        let amount: CGFloat = reduced ? 1 : (spread ? (hovered ? 1.09 : 1) : 0)
        let x = CGFloat(slot) * amount
        let balance: CGFloat = count.isMultiple(of: 2) ? 0.16 * amount : 0
        let tilt = x * 13 + drag * 8
        return content()
            .frame(width: cover, height: cover * 1.5)
            .background {
                RoundedRectangle(cornerRadius: 4).fill(.white)
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.black.opacity(0.18)) }
                    .offset(x: 1, y: 3)
            }
            .shadow(color: .black.opacity(0.21), radius: 9, x: 2, y: 8)
            .scaleEffect(1 - depth * 0.065)
            #if os(macOS)
            // Keep resting layers affine so AppKit snapshots preserve their offsets.
            .scaleEffect(x: 1 - abs(x) * 0.013, y: 1)
            #else
            .rotation3DEffect(.degrees(-6 * x), axis: (0, 1, 0), perspective: 0.34)
            #endif
            .rotationEffect(.degrees(tilt))
            .offset(x: cover * (x * 0.405 + drag * 0.21 - balance),
                    y: cover * (depth * 0.068 - (hovered && !reduced && slot == 0 ? 0.055 : 0.025)))
            .zIndex(3 - Double(depth))
    }
}

private struct ShelfActionLabel: View {
    let title: String
    let small: Bool
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        HStack(spacing: 12) {
            Text(title).lineLimit(1)
            Image(systemName: "arrow.right")
                .offset(x: hovered && !reduced ? 4 : 0)
        }
        .font(.system(size: small ? 13 : 14, weight: .semibold)).foregroundStyle(.white)
        .padding(.horizontal, small ? 15 : 20).frame(height: 44)
        .background(LibraryPalette.evergreen, in: RoundedRectangle(cornerRadius: 10))
        .animation(reduced ? nil : LibraryMotion.touch, value: hovered)
        .onHover { hovered = $0 }
    }
}

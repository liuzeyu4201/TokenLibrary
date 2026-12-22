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
    var items: [String: ShelfItem] = [:]
    var books: [ShelfItem] = []
    var topics: [ShelfItem] = []
    var notes: [ShelfItem] = []
    var reading: [ShelfItem] = []
    var wanted: [ShelfItem] = []
    var finished: [ShelfItem] = []
    var downloaded: [ShelfItem] = []
    var recommended: [ShelfItem] = []

    init(_ documents: [LibraryDocument] = []) {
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

private struct Jacket: View {
    let item: ShelfItem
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
                if !Task.isCancelled { thumbnail = image }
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
        case .folders: return model.isAtRoot ? "文件夹" : model.folderName
        case .topic(let id): return index.items[id]?.title ?? "家庭书架"
        default: return route.label.0
        }
    }
    private var results: [ShelfItem] {
        if hasQuery { return model.searchResults.compactMap { index.items[$0.objectId] }.filter { $0.metadata.category != .topic } }
        switch route {
        case .books: return index.books
        case .reading: return index.reading
        case .wanted: return index.wanted
        case .finished: return index.finished
        case .notes: return index.notes
        case .downloaded: return index.downloaded
        case .recommendations: return index.recommended
        case .topic(let id): return (index.books + index.notes.filter { $0.metadata.category == .note }).filter { $0.metadata.topicIDs.contains(id) }
        case .folders:
            let extra = model.isAtRoot ? Set(model.unresolvedDocuments.map(\.id)) : []
            return model.documents.filter { $0.parentId == model.currentFolder || extra.contains($0.id) }
                .compactMap { index.items[$0.id] }.filter { $0.metadata.category != .topic }
                .sorted { LibraryDocument.folderFirst($0.document, $1.document) }
        default: return []
        }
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
                    ScrollView {
                        content(small: small, width: width - 2 * inset)
                            .padding(.horizontal, inset)
                            .padding(.bottom, 36)
                    }
                    .scrollIndicators(.never)
                    .id(hasQuery ? "search" : "\(route)-\(route == .folders ? model.currentFolder : "")")
                    if small { tabBar }
                }
                .frame(width: width)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(LibraryPalette.paper.ignoresSafeArea())
        .foregroundStyle(LibraryPalette.ink)
        .buttonStyle(.plain)
        .task(id: active ? model.shelfRevision : nil) {
            let current = model.shelfRevision
            guard active, revision != current else { return }
            let work = Task.detached(priority: .userInitiated) { [documents = model.documents] in ShelfIndex(documents) }
            let snapshot = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, current == model.shelfRevision else { return }
            index = snapshot
            revision = current
        }
        .onChange(of: active) { if !active { focused = false } }
        .onChange(of: model.currentFolder) {
            if active && model.selectedId == nil && !hasQuery { route = .folders }
        }
        .sheet(item: $details) { item in
            if let current = index.items[item.id] { bookDetails(current) }
            else { Text("该图书已移出书架").padding() }
        }
        .sheet(item: Binding(get: { details == nil ? writing : nil }, set: { writing = $0 })) { item in
            recommendationEditor(item)
        }
    }

    private func navigate(_ destination: Destination) {
        model.query = ""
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
            .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 8).padding(.vertical, 32)
            ScrollView {
                VStack(spacing: 3) {
                    row(.home)
                    row(.books)
                    row(.recommendations)
                    personalSections
                }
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
                }.padding(.vertical, 22).padding(.horizontal, 6).contentShape(Rectangle())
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
        row(.folders)
        Button { model.catalogPresented = true } label: {
            Label("整理书架", systemImage: "slider.horizontal.3")
                .frame(maxWidth: .infinity, alignment: .leading).padding(13).contentShape(Rectangle())
        }.foregroundStyle(LibraryPalette.muted)
    }

    private func groupHeading(_ text: String) -> some View {
        Text(text).font(.caption.weight(.medium)).tracking(1.1).foregroundStyle(LibraryPalette.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 14).padding(.top, 27).padding(.bottom, 7)
    }

    private func row(_ destination: Destination, _ count: Int? = nil, item: ShelfItem? = nil) -> some View {
        let selected = route == destination && !hasQuery
        return Button { navigate(destination) } label: {
            HStack(spacing: 10) {
                Image(systemName: destination.label.1).frame(width: 20)
                    .foregroundStyle(shelfTint(item?.metadata.shelfColor ?? "") ?? (selected ? LibraryPalette.pine : LibraryPalette.ink))
                Text(item?.title ?? destination.label.0).lineLimit(1)
                Spacer(minLength: 0)
                if let count { Text("\(count)").font(.system(size: 13)).foregroundStyle(LibraryPalette.muted) }
            }
            .font(.system(size: 15, weight: selected ? .semibold : .regular))
            .padding(.horizontal, 13).frame(height: 43)
            .foregroundStyle(selected ? LibraryPalette.pine : LibraryPalette.ink)
            .background(selected ? LibraryPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }.accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            tab(.home, "首页")
            tab(.books, "藏书")
            tab(.recommendations, "推荐")
            tab(.profile, "我的")
        }
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Divider() }
        .background(LibraryPalette.paper.ignoresSafeArea())
    }

    private func tab(_ destination: Destination, _ label: String) -> some View {
        let selected = destination == route || (destination == .profile && ![.home, .books, .recommendations].contains(route))
        return Button { navigate(destination) } label: {
            VStack(spacing: 5) {
                Image(systemName: destination.label.1).font(.system(size: 19, weight: selected ? .semibold : .regular))
                Text(label).font(.caption2.weight(.medium))
            }.frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .foregroundStyle(selected ? LibraryPalette.pine : LibraryPalette.muted)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var searchField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
            TextField("搜索书名、作者或正文", text: $model.query)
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
    }

    private func addButton(small: Bool) -> some View {
        Menu {
            Text("添加到「\(model.folderName)」")
            add()
            Button("新建文件夹") { navigate(.folders); model.newFolder() }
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
                    Button(action: model.goUp) { Image(systemName: "chevron.left").frame(width: 26, height: 36) }
                        .accessibilityLabel("上一级")
                } else if small && route == .home && !hasQuery {
                    Button { navigate(.profile) } label: { avatar }.accessibilityLabel("我的")
                }
                Text(title).font(shelfHeading(small ? 22 : 30)).lineLimit(1).minimumScaleFactor(0.68)
                    .accessibilityAddTraits(.isHeader)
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
    }

    @ViewBuilder private func content(small: Bool, width: CGFloat) -> some View {
        if revision == nil {
            ProgressView().padding(.top, 60)
        } else if route == .home && !hasQuery {
            VStack(alignment: .leading, spacing: small ? 24 : 36) {
                hero(small: small, width: width)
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


    private func hero(small: Bool, width: CGFloat) -> some View {
        let featured = index.reading.first ?? index.books.first ?? index.notes.first
        let coverWidth = small ? min(120, width * 0.29) : min(158, width * 0.165)
        let height = small ? max(206, coverWidth * 1.5 + 50) : max(242, coverWidth * 1.5 + 60)
        return ZStack(alignment: .leading) {
            Color(red: 0.93, green: 0.92, blue: 0.866)
            Image("LibraryLandscape").resizable()
                .frame(width: small ? width : min(width * 0.665, height * 2.25), height: small ? height * 0.69 : height)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: small ? 0.85 : 0.55)],
                                     startPoint: small ? .top : .leading, endPoint: small ? .bottom : .trailing))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .accessibilityHidden(true)
            if let item = featured {
                HStack(spacing: width * (small ? 0.067 : 0.054)) {
                    Button { details = item } label: {
                        Jacket(item: item).frame(width: coverWidth)
                            .background(.white, in: RoundedRectangle(cornerRadius: 4))
                            .shadow(color: .black.opacity(0.12), radius: 9, y: 5)
                            .rotationEffect(.degrees(-5))
                    }.accessibilityLabel("查看《\(item.title)》详情")
                    Button { open(item, resume: true) } label: {
                        heroText(item, small: small, resume: !index.reading.isEmpty)
                            .frame(maxWidth: small ? .infinity : width * 0.35, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, width * 0.054)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contextMenu { bookMenu(item) }
            } else {
                VStack(alignment: .leading, spacing: 15) {
                    Text("家庭图书馆").font(shelfHeading(small ? 27 : 36))
                    Text("把第一本书放上书架").font(.body)
                    Menu { add(); Button("新建文件夹") { navigate(.folders); model.newFolder() } } label: { callToAction("添加图书", small: small) }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                }.padding(.leading, width * 0.065)
            }
        }
        .foregroundStyle(Color(red: 0.12, green: 0.22, blue: 0.20))
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: small ? 16 : 21))
    }

    private func heroText(_ item: ShelfItem, small: Bool, resume: Bool) -> some View {
        VStack(alignment: .leading, spacing: small ? 9 : 13) {
            Label(resume ? "继续阅读" : "开始阅读", systemImage: "book")
                .font(.system(size: small ? 12 : 15, weight: .semibold)).foregroundStyle(LibraryPalette.evergreen)
            Text(item.title).font(shelfHeading(small ? 25 : 38)).lineLimit(2).minimumScaleFactor(0.61)
            Text([item.byline, item.position?.summary].compactMap { $0 }.joined(separator: "  ·  "))
                .font(.system(size: small ? 12 : 14)).lineLimit(1).minimumScaleFactor(0.8)
            if let fraction = item.fraction {
                HStack(spacing: 9) {
                    GeometryReader { bar in
                        Capsule().fill(.black.opacity(0.12))
                        Capsule().fill(LibraryPalette.evergreen).frame(width: bar.size.width * fraction)
                    }.frame(maxWidth: 200, maxHeight: 5)
                    Text("\(Int(fraction * 100))%").font(.system(size: small ? 12 : 14, weight: .semibold))
                }.fixedSize(horizontal: false, vertical: true)
            }
            callToAction(resume ? "接着读" : "打开阅读", small: small).padding(.top, small ? 5 : 9)
        }
    }

    private func callToAction(_ text: String, small: Bool) -> some View {
        HStack(spacing: 12) { Text(text); Image(systemName: "arrow.right") }
            .font(.system(size: small ? 13 : 14, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, small ? 15 : 20).frame(height: small ? 38 : 43)
            .background(LibraryPalette.evergreen, in: RoundedRectangle(cornerRadius: 10))
    }

    private func collection(_ items: [ShelfItem], small: Bool, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            if small && !hasQuery && route == .books {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        Button { navigate(.folders) } label: { Label("文件夹", systemImage: "folder") }
                        ForEach(index.topics) { topic in
                            Button { navigate(.topic(topic.id)) } label: { Label(topic.title, systemImage: "book.closed") }
                        }
                    }.buttonStyle(InkButtonStyle())
                }
            }
            HStack {
                Text(model.searchTruncated && hasQuery ? "仅显示前 1,000 项" : "\(items.count) 项").foregroundStyle(LibraryPalette.muted)
                Spacer()
                if route == .folders && !hasQuery {
                    if model.savedRoots.count > 1 {
                        Menu("其他位置") {
                            ForEach(model.savedRoots, id: \.self) { root in
                                Button(model.rootTitle(root)) {
                                    model.currentFolder = root
                                    model.folderName = model.rootTitle(root)
                                }
                            }
                        }.fixedSize()
                    }
                    Menu { add(); Button("新建文件夹") { navigate(.folders); model.newFolder() } } label: { Image(systemName: "folder.badge.plus") }
                        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("添加到文件夹")
                } else if !hasQuery && route != .recommendations {
                    Button { listMode.toggle() } label: {
                        Image(systemName: listMode ? "square.grid.2x2" : "list.bullet").font(.title3)
                    }.accessibilityLabel(listMode ? "封面视图" : "列表视图")
                }
            }
            if items.isEmpty && !model.searching {
                emptyShelf
            } else if hasQuery || route == .folders || (listMode && route != .recommendations) {
                LazyVStack(spacing: 12) {
                    ForEach(items) { item in
                        if item.document.kind == .folder {
                            line(item).dropDestination(for: String.self) { ids, _ in model.drop(ids, onto: item.document) }
                        } else { line(item) }
                    }
                }
            } else if route == .recommendations {
                recommendations(items, width: width)
            } else {
                grid(items, small: small, width: width)
            }
        }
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
            Text(hasQuery ? "没有找到匹配的内容" : "这里还没有内容").font(shelfHeading(22))
            Text(hasQuery ? "换个书名、作者或正文关键词试试。" : text).foregroundStyle(LibraryPalette.muted)
        }.multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.top, 64)
    }

    private func grid(_ items: [ShelfItem], small: Bool, width: CGFloat) -> some View {
        let count = width >= 735 ? 6 : width >= 540 ? 4 : width >= 300 ? 3 : 2
        let gap: CGFloat = small ? 17 : 26
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: gap, alignment: .top), count: count),
                         spacing: small ? 19 : 30) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Button { details = item } label: { Jacket(item: item) }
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
                }.contextMenu { bookMenu(item) }.draggable(item.id)
            }
        }
    }

    private func line(_ item: ShelfItem) -> some View {
        let hit = hasQuery ? model.searchResults.first { $0.objectId == item.id } : nil
        return HStack(spacing: 14) {
            Button { open(item) } label: {
                HStack(spacing: 14) {
                    if item.document.kind == .folder {
                        Image(systemName: "folder").font(.title).frame(width: 44)
                            .foregroundStyle(shelfTint(item.metadata.shelfColor) ?? LibraryPalette.pine)
                    } else { Jacket(item: item).frame(width: 44) }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title).font(.headline).lineLimit(2)
                        if let hit {
                            Text((hit.pageIndex.map { "第 \($0 + 1) 页 · " } ?? "") + hit.excerpt)
                                .font(.callout).lineLimit(2).foregroundStyle(LibraryPalette.muted)
                        } else if item.document.kind != .folder {
                            Text([item.byline, item.position?.summary].compactMap { $0 }.joined(separator: " · "))
                                .font(.callout).lineLimit(1).foregroundStyle(LibraryPalette.muted)
                        }
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            more(item)
        }
        .padding(13).background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 12))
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
                    Jacket(item: item).frame(width: 110)
                    VStack(alignment: .leading, spacing: 12) {
                        Text(item.title).font(shelfHeading(24)).lineLimit(3).minimumScaleFactor(0.75)
                        Text(item.byline).foregroundStyle(LibraryPalette.muted)
                        if let position = item.position, reading {
                            Text(position.summary).font(.caption)
                            if let fraction = item.fraction { ProgressView(value: fraction) }
                        }
                        Button {
                            details = nil
                            open(item, resume: reading)
                        } label: { callToAction(reading ? "继续阅读" : "打开阅读", small: true) }
                    }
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
        .buttonStyle(.plain).foregroundStyle(LibraryPalette.ink).background(LibraryPalette.paper)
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

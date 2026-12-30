import SwiftUI
import LibraryCore

private struct DirectoryRequest: Equatable, Sendable {
    let revision: Int
    let folder: String
    let query: String
    let pending: Bool
    let hits: Int
    let local: Bool
    let filter: DirectoryFilter
    let sort: DirectorySort
}

struct FolderBrowser<Actions: View>: View {
    @ObservedObject var model: AppModel
    let index: ShelfIndex
    let revision: Int
    let width: CGFloat
    let inset: CGFloat
    let fromFolder: Bool
    @Binding var locatedID: String?
    let open: (ShelfItem) -> Void
    let visit: (String) -> Void
    let locate: (ShelfItem) -> Void
    @ViewBuilder var actions: (ShelfItem) -> Actions

    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("directory.list") private var listMode = false
    @AppStorage("directory.sort") private var sort = DirectorySort.name
    @State private var local = false
    @State private var filter = DirectoryFilter.all
    @State private var listing = DirectoryListing()
    @State private var loaded: DirectoryRequest?
    @State private var expandedBook: String?
    @Namespace private var selection

    private var request: DirectoryRequest {
        DirectoryRequest(revision: revision, folder: model.currentFolder,
                query: model.query.trimmingCharacters(in: .whitespacesAndNewlines),
                pending: model.searching, hits: model.searchRevision, local: local, filter: filter, sort: sort)
    }

    private func anchor(_ id: String) -> String { (rows ? "row-" : "card-") + id }
    private var compact: Bool { width < 500 }
    private var searching: Bool { !request.query.isEmpty }
    private var rows: Bool { listMode || typeSize.isAccessibilitySize }
    private var columns: Int { max(1, Int((width + 16) / (compact ? 156 : 190))) }

    var body: some View {
        let current = request
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if searching { searchControls } else { locationBar }
            }
            .padding(.horizontal, inset)
            .padding(.bottom, compact ? 8 : 15)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: compact ? 18 : 24) {
                        if loaded == nil || (searching && loaded?.query != current.query) {
                            ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.top, 42)
                        } else if searching {
                            searchContent
                        } else {
                            directoryContent
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, inset).padding(.bottom, 40)
                }
                .scrollDismissesKeyboard(.interactively)
                .id(current.query + filter.rawValue + String(local))
                .task(id: current) {
                    guard !current.pending else { return }
                    let orphanIDs = model.isLocalWorkspace && model.isAtRoot ? model.libraryInventory?.unresolvedDocumentIDs ?? [] : []
                    let work = Task.detached(priority: .userInitiated) { [index, hits = model.searchResults] in
                        DirectoryListing(index: index, location: current.folder, sort: current.sort,
                                         filter: current.filter, query: current.query, local: current.local,
                                         hits: hits, unresolved: orphanIDs)
                    }
                    let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                    guard !Task.isCancelled, current == request else { return }
                    listing = result
                    loaded = current
                }
                .onChange(of: locatedID.flatMap { id in
                    guard !searching, loaded != nil else { return nil as String? }
                    let visible = listing.folders.contains { $0.id == id } || listing.files.contains { $0.id == id }
                    return visible ? anchor(id) : nil
                }, initial: true) { _, target in
                    // Distinct anchors ensure a crossfade targets the incoming
                    // layout. Unrelated sync revisions must not steal scroll.
                    if let target { reader.scrollTo(target, anchor: .center) }
                }
                .onChange(of: expandedBook) { _, id in
                    if let id { BookOutlineAnchor(id: id).reveal(in: reader, reduced: reduced) }
                }
                .onChange(of: current.query) { expandedBook = nil }
                .onChange(of: loaded?.sort) { old, _ in
                    if let id = locatedID, old != nil { reader.scrollTo(anchor(id), anchor: .center) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var locationBar: some View {
        HStack(spacing: compact ? 6 : 12) {
            let steps = index.tree.path(to: model.currentFolder)
            if let root = steps.first {
                if model.savedRoots.count > 1 {
                    Menu {
                        ForEach(model.savedRoots, id: \.self) { id in
                            Button(model.rootTitle(id)) { visit(id) }
                        }
                    } label: { Image(systemName: "externaldrive") }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("切换资料库")
                }
                Button { visit(root) } label: {
                    Image(systemName: "books.vertical.fill").frame(width: 30, height: 36)
                }.accessibilityLabel("返回根目录")
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 9) {
                            ForEach(steps, id: \.self) { id in
                                if id != root {
                                    Image(systemName: "chevron.right").font(.caption2).opacity(0.56)
                                }
                                Button { visit(id) } label: {
                                    Text(index.tree.folders[id]?.name ?? model.rootTitle(id))
                                        .font(.system(size: 14, weight: id == steps.last ? .semibold : .regular))
                                        .lineLimit(1).frame(height: 36)
                                }.id(id)
                            }
                        }
                    }
                    .onChange(of: steps, initial: true) { proxy.scrollTo(model.currentFolder, anchor: .trailing) }
                }
            } else {
                Button("返回根目录") { if let id = model.savedRoots.first { visit(id) } }
            }
            Spacer(minLength: 0)
            Menu {
                Picker("排序", selection: $sort) {
                    ForEach(DirectorySort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.arrow.down")
                    if !compact { Text(sort.rawValue).font(.subheadline) }
                }.frame(minWidth: 30, minHeight: 36)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("排序，当前按\(sort.rawValue)")
            Button { listMode.toggle() } label: {
                Image(systemName: rows ? "square.grid.2x2" : "list.bullet")
                    .contentTransition(reduced ? .identity : .symbolEffect(.replace))
                    .frame(width: 33, height: 36)
            }.disabled(typeSize.isAccessibilitySize).accessibilityLabel(rows ? "文件夹卡片" : "紧凑列表")
        }
        .font(.system(size: 16)).foregroundStyle(LibraryPalette.pine)
        .padding(.bottom, 10).overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder private var directoryContent: some View {
        let pinned = model.folderPins.compactMap { index.tree.root(of: $0) != nil ? index.items[$0] : nil }
        let pins = Set(pinned.map(\.id))
        let duplicateNames = Set(Dictionary(grouping: pinned, by: \.title).filter { $0.value.count > 1 }.keys)
        if !pinned.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Label("常用", systemImage: "pin.fill").foregroundStyle(LibraryPalette.muted)
                    ForEach(pinned) { item in
                        Button { open(item) } label: {
                            let name = duplicateNames.contains(item.title) ? index.tree.breadcrumb(item.id, rootName: model.rootTitle) : item.title
                            Text(name).lineLimit(1).padding(.horizontal, 13).frame(height: 34)
                                .background(LibraryPalette.selected, in: Capsule())
                        }.contextMenu { actions(item) }
                        .help(index.tree.breadcrumb(item.id, rootName: model.rootTitle))
                    }
                }.font(.system(size: 13, weight: .medium)).foregroundStyle(LibraryPalette.pine)
            }.transition(LibraryMotion.typeset(reduced: reduced))
        }
        if !listing.folders.isEmpty {
            VStack(spacing: 12) {
                heading("文件夹", listing.folders.count)
                let grid = Array(repeating: GridItem(.flexible(), spacing: compact ? 12 : 20), count: rows ? 1 : columns)
                LazyVGrid(columns: grid, spacing: rows ? 8 : 15) {
                    ForEach(listing.folders) { folder in
                        let branch = index.tree.branches[folder.id] ?? FolderIndex.Branch()
                        let position = listing.folders.prefix(rows ? 9 : columns * 3).firstIndex { $0.id == folder.id }
                        let delay = position.map { rows ? $0 : $0 / columns + $0 % columns }
                        FolderTile(item: folder, count: branch.total, children: branch.folders.count,
                                   covers: branch.covers.compactMap { index.items[$0] }, compact: compact, row: rows,
                                   entrance: delay, pinned: pins.contains(folder.id), open: { open(folder) },
                                   drop: { model.drop($0, onto: folder.document) }, actions: { actions(folder) })
                            .overlay { marker(folder.id) }
                            .printEntrance(delay)
                            .id(anchor(folder.id))
                    }
                }
                .id(rows).transition(.opacity)
            }.animation(reduced ? nil : LibraryMotion.glide, value: rows)
        }
        if !listing.files.isEmpty {
            VStack(spacing: 12) {
                heading("本层文件", listing.files.count)
                if rows { fileRows(listing.files) }
                else {
                    let count = max(1, Int((width + 16) / (compact ? 108 : 138)))
                    BookGrid(items: listing.files, index: index, model: model, width: width, columns: count,
                             gap: compact ? 14 : 23, spacing: 22, expanded: $expandedBook, open: open, actions: actions) { entry in
                        let item = entry.item
                        VStack(alignment: .leading, spacing: 8) {
                            entry.cover
                            HStack(spacing: 3) {
                                Button(action: entry.activate) {
                                    Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }.accessibilityLabel(entry.label).help(entry.label)
                                Spacer(minLength: 0)
                                more(item)
                            }
                            Text(item.byline).font(.caption).foregroundStyle(LibraryPalette.muted).lineLimit(1)
                            entry.disclosure
                        }
                        .contextMenu { actions(item) }.draggable(item.id)
                        .overlay { marker(item.id) }
                        .printEntrance(listing.files.prefix(count).firstIndex { $0.id == item.id }, hinge: true)
                        .id(anchor(item.id))
                    }
                }
            }.animation(reduced ? nil : LibraryMotion.glide, value: rows)
        }
        if listing.files.isEmpty && listing.folders.isEmpty {
            VStack(spacing: 15) {
                FolderArtwork(color: LibraryPalette.evergreen, covers: [], expanded: true)
                    .frame(width: 140, height: 96).printEntrance(0, hinge: true)
                Text("这里还没有内容").font(.custom("Songti SC Bold", size: 23)).printEntrance(1)
                Text("点右上角的「＋」导入文件或新建文件夹。")
                    .font(.subheadline).foregroundStyle(LibraryPalette.muted).multilineTextAlignment(.center)
            }.padding(.top, 42).frame(maxWidth: .infinity)
        }
    }

    private func heading(_ name: String, _ count: Int) -> some View {
        HStack(spacing: 10) {
            Text(name).font(.custom("Songti SC Bold", size: compact ? 19 : 22)).accessibilityAddTraits(.isHeader)
            Text("\(count)").inkNumber(count).font(.subheadline).foregroundStyle(LibraryPalette.muted)
            Spacer()
        }
    }

    @ViewBuilder private func marker(_ id: String) -> some View {
        if locatedID == id {
            RoundedRectangle(cornerRadius: 12).strokeBorder(LibraryPalette.pine, lineWidth: 2)
                .padding(-5).allowsHitTesting(false).printEntrance()
        }
    }

    private func more(_ item: ShelfItem) -> some View {
        Menu { actions(item) } label: {
            Image(systemName: "ellipsis").frame(width: 27, height: 25).contentShape(Rectangle())
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("\(item.title)的更多操作")
    }

    private var searchControls: some View {
        VStack(alignment: .leading, spacing: 11) {
            if fromFolder && (!model.isAtRoot || model.savedRoots.count > 1) {
                Picker("搜索位置", selection: $local) {
                    Text("全馆").tag(false)
                    Text("本目录及子目录").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(DirectoryFilter.allCases, id: \.self) { choice in
                        Button { filter = choice } label: {
                            HStack(spacing: 6) {
                                Text(choice.rawValue)
                                let count = listing.counts[choice, default: 0]
                                Text("\(count)").inkNumber(count).font(.caption)
                            }
                            .padding(.horizontal, compact ? 10 : 15).frame(height: 34)
                            .foregroundStyle(filter == choice ? Color.white : LibraryPalette.muted)
                            .background {
                                if filter == choice {
                                    Capsule().fill(LibraryPalette.evergreen)
                                        .matchedGeometryEffect(id: "filter", in: selection)
                                } else { Capsule().fill(LibraryPalette.panel) }
                            }
                        }.accessibilityAddTraits(choice == filter ? .isSelected : [])
                    }
                }.font(.system(size: 14, weight: .medium))
                    .animation(reduced ? nil : LibraryMotion.glide, value: filter)
            }
        }
    }

    @ViewBuilder private var searchContent: some View {
        if listing.matches.isEmpty {
            VStack(spacing: 14) {
                Image(systemName: "magnifyingglass").font(.largeTitle).foregroundStyle(LibraryPalette.pine)
                Text("没有匹配的内容").font(.custom("Songti SC Bold", size: 22))
                if local || filter != .all {
                    Button("搜索全馆所有类型") { local = false; filter = .all }.buttonStyle(InkButtonStyle())
                } else {
                    Text("试试书名、作者、标签、ISBN 或文件夹名称。").foregroundStyle(LibraryPalette.muted)
                }
            }.multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.top, 55)
        } else { fileRows(listing.matches) }
    }

    private func fileRows(_ items: [ShelfItem]) -> some View {
        BookGrid(items: items, index: index, model: model, width: width, columns: 1, spacing: 9,
                 expanded: $expandedBook, open: open, actions: actions) { entry in
            let item = entry.item
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Button(action: entry.activate) {
                        HStack(spacing: 14) {
                            if item.document.kind == .folder {
                                Image(systemName: "folder.fill").font(.title).foregroundStyle(LibraryPalette.pine).frame(width: 44)
                            } else { entry.jacket.frame(width: 44) }
                            fileLabel(item, entry: entry)
                            Spacer(minLength: 0)
                        }.contentShape(Rectangle())
                    }
                    if searching {
                        let path = index.tree.breadcrumb(item.document.parentId, rootName: model.rootTitle)
                        Button { locate(item) } label: {
                            Label(path, systemImage: "folder").font(.system(size: 13))
                                .multilineTextAlignment(.leading).foregroundStyle(LibraryPalette.pine)
                                .padding(.vertical, 5).contentShape(Rectangle())
                        }
                        .disabled(index.tree.root(of: item.document.parentId) == nil)
                        .padding(.leading, 58)
                        .help("在文件夹中显示").accessibilityHint("在文件夹中显示")
                    }
                }
                ShelfRowTrailingActions(item: item, model: model, open: { open(item) })
                more(item)
            }
            .padding(14).background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay { marker(item.id) }.shelfHighlight(radius: 12)
            .contextMenu { actions(item) }.draggable(item.id)
            .id(anchor(item.id))
        }
    }

    private func fileLabel(_ item: ShelfItem, entry: ShelfEntryAction) -> some View {
        let hit = listing.excerpts[item.id]
        let folder = item.document.kind == .folder
        let kind = folder ? "文件夹" : item.document.kind.isBookFile ? item.document.kind.formatLabel : "笔记"
        let details = [item.metadata.authors.isEmpty ? nil : item.byline, item.metadata.year.map(String.init),
                       item.metadata.publication.isEmpty ? nil : item.metadata.publication,
                       item.metadata.archived ? "已归档" : nil,
                       hit?.pageIndex.map { "第 \($0 + 1) 页" } ?? item.position?.summary]
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                highlighted(item.title).font(.system(size: 16, weight: .semibold)).lineLimit(2)
                Text(kind).font(.caption.weight(.medium)).fixedSize()
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(LibraryPalette.selected, in: RoundedRectangle(cornerRadius: 4))
            }
            let byline = details.compactMap { $0 }.joined(separator: " · ")
            if !byline.isEmpty {
                highlighted(byline).font(.system(size: 13)).lineLimit(1).foregroundStyle(LibraryPalette.muted)
            }
            entry.noteLabel
            if let hit, !hit.excerpt.isEmpty && !folder {
                highlighted(hit.excerpt).font(.callout).foregroundStyle(LibraryPalette.muted).lineLimit(2)
            }
        }.multilineTextAlignment(.leading)
    }

    private func highlighted(_ text: String) -> Text {
        guard searching, let range = text.range(of: request.query, options: [.caseInsensitive, .diacriticInsensitive]) else {
            return Text(text)
        }
        var value = AttributedString(text)
        if let match = Range(range, in: value) {
            value[match].backgroundColor = LibraryPalette.selected
            value[match].foregroundColor = LibraryPalette.pine
        }
        return Text(value)
    }
}

private struct FolderTile<Actions: View>: View {
    let item: ShelfItem
    let count: Int
    let children: Int
    let covers: [ShelfItem]
    let compact: Bool
    let row: Bool
    let entrance: Int?
    let pinned: Bool
    let open: () -> Void
    let drop: ([String]) -> Bool
    @ViewBuilder var actions: () -> Actions
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var hovered = false
    @State private var targeted = false

    private var color: Color {
        let palette = ["#274FAE", "#475792", "#24637F", "#5350A3", "#395C96", "#246568"]
        let slot = item.id.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }
        return shelfTint(item.metadata.shelfColor) ?? shelfTint(palette[slot]) ?? LibraryPalette.evergreen
    }
    private var caption: String {
        children == 0 ? "\(count) 份文件" : "\(count) 份文件 · \(children) 个子目录"
    }

    var body: some View {
        let raised = !reduced && (hovered || targeted)
        let height: CGFloat = compact ? 136 : 158
        ZStack(alignment: row ? .trailing : .bottomTrailing) {
            Button(action: open) {
                if row {
                    HStack(spacing: 14) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(color).font(.title2).frame(width: 34)
                        labels
                        Spacer(minLength: 40)
                    }
                    .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                } else {
                    FolderArtwork(color: color, covers: covers, expanded: raised, entrance: entrance)
                        .frame(height: height)
                        .overlay(alignment: .bottomLeading) {
                            labels.padding(.leading, compact ? 12 : 15).padding(.bottom, 13).padding(.trailing, 36)
                        }
                        .contentShape(Rectangle())
                }
            }
            .accessibilityLabel("\(pinned ? "常用，" : "")\(item.title)，\(caption)")
            .help(item.title + " · " + caption)
            Menu { actions() } label: {
                Image(systemName: "ellipsis").font(.system(size: 15, weight: .semibold))
                    .frame(width: 36, height: 39).contentShape(Rectangle())
            }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .tint(row ? LibraryPalette.muted : Color.white)
                .foregroundStyle(row ? LibraryPalette.muted : Color.white)
                .padding(.trailing, 3).padding(.bottom, row ? 0 : 6)
                .accessibilityLabel("\(item.title)的更多操作")
        }
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 14).strokeBorder(LibraryPalette.pine, lineWidth: 2)
                    .padding(-4).allowsHitTesting(false)
            }
        }
        .offset(y: raised ? -3 : 0)
        .scaleEffect(targeted && !reduced ? 1.025 : 1)
        .animation(reduced ? nil : LibraryMotion.turn, value: raised)
        .onHover { hovered = $0 }
        .contextMenu { actions() }
        .draggable(item.id)
        .dropDestination(for: String.self) { ids, _ in drop(ids) } isTargeted: { targeted = $0 }
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                if pinned { Image(systemName: "pin.fill").font(.caption2) }
                Text(item.title).font(.system(size: compact ? 16 : 18, weight: .semibold))
                    .lineLimit(2).multilineTextAlignment(.leading).minimumScaleFactor(0.8)
            }
            Text(caption).font(.system(size: compact ? 11 : 12)).lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(row ? LibraryPalette.muted : Color.white.opacity(0.85))
        }.foregroundStyle(row ? LibraryPalette.ink : Color.white)
    }
}

/// The back tab, miniature jackets and front pocket occupy separate planes.
private struct FolderArtwork: View {
    let color: Color
    let covers: [ShelfItem]
    let expanded: Bool
    var entrance: Int? = nil
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var unfolded = false

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            let book = min(width * 0.30, height * 0.41)
            let ready = reduced || entrance == nil || unfolded
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 12).fill(color.opacity(0.28)).frame(height: height * 0.80)
                if covers.isEmpty {
                    ForEach(0..<2, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 5).fill(i == 0 ? Color.white.opacity(0.66) : Color.white.opacity(0.95))
                            .frame(width: width * 0.76, height: height * 0.56)
                            .overlay(alignment: .topLeading) {
                                Capsule().fill(color.opacity(0.24)).frame(width: width * 0.28, height: 2).padding(10)
                            }
                            .rotationEffect(.degrees(i == 0 ? -6 : 5))
                            .offset(y: -height * (expanded ? 0.32 : 0.26))
                    }
                } else {
                    ForEach(covers.indices, id: \.self) { position in
                        let offset = CGFloat(position) - CGFloat(covers.count - 1) / 2
                        Jacket(item: covers[position]).frame(width: book)
                            .rotationEffect(.degrees(ready ? Double(offset) * (expanded ? 15 : 8) - 3 : 0))
                            .offset(x: ready ? offset * book * (expanded ? 0.94 : 0.80) : 0,
                                    y: -height * (ready ? (expanded ? 0.40 : 0.33) : 0.14) + abs(offset) * 5)
                    }
                }
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 10).fill(color)
                        .frame(width: width * 0.45, height: height * 0.30)
                    RoundedRectangle(cornerRadius: 12)
                        .fill(color)
                        .overlay {
                            RoundedRectangle(cornerRadius: 12).fill(
                                LinearGradient(colors: [.white.opacity(0.12), .clear, .black.opacity(0.15)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing))
                        }
                        .padding(.top, height * 0.082)
                    Capsule().fill(.white.opacity(0.63)).frame(width: width * 0.18, height: 2)
                        .padding(.leading, 14).padding(.top, 10)
                }
                .frame(height: height * 0.59)
                .shadow(color: .black.opacity(0.12), radius: 4, y: -2)
                .rotation3DEffect(.degrees(expanded ? -13 : 0), axis: (1, 0, 0), anchor: .bottom, perspective: 0.34)
            }
            .frame(width: width, height: height, alignment: .bottom)
            .shadow(color: color.opacity(0.15), radius: 5, y: 4)
        }
        .accessibilityHidden(true)
        .onAppear {
            guard !unfolded, let entrance, !reduced else { return }
            withAnimation(LibraryMotion.reveal(entrance + 2)) { unfolded = true }
        }
    }
}

import SwiftUI
import LibraryCore

enum NotebookAction: Identifiable {
    case create(NoteHome, directory: Bool)
    case rename(LibraryDocument)
    case move(LibraryDocument)
    case attach(LibraryDocument)
    var id: String {
        switch self {
        case .create(let home, let folder): "new-\(folder)-\(home)"
        case .rename(let item): "rename-" + item.id
        case .move(let item): "move-" + item.id
        case .attach(let book): "attach-" + book.id
        }
    }
    var title: String {
        switch self {
        case .create(_, let directory): directory ? "新建笔记文件夹" : "新建笔记"
        case .rename: "重命名"
        case .move(let doc): "移动「" + doc.catalogTitle + "」"
        case .attach(let book): "移入《" + book.catalogTitle + "》"
        }
    }
}

struct NotebookSheet: View {
    let action: NotebookAction
    let documents: [LibraryDocument]
    let store: DocumentStore
    let root: String
    let saved: (LibraryDocument, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var problem: String?
    @FocusState private var focus: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let problem { Text(problem).font(.callout).foregroundStyle(.red) }
                switch action {
                case .create, .rename:
                    TextField("名称", text: $input).textFieldStyle(.roundedBorder).focused($focus)
                        .onSubmit(save).padding(.horizontal)
                    Button("保存", action: save).buttonStyle(InkButtonStyle(prominent: true))
                        .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Spacer()
                case .move(let item):
                    destinations(item)
                case .attach(let book):
                    let index = NotebookIndex(documents)
                    let roots = try? store.legacyLibraryInventory()
                    let eligible = documents.filter { index.standalone.contains($0.id) && roots?.rootID(for: $0.id) == root }
                    Text("移入后只在书中显示，随时可以移回笔记目录。").font(.callout).foregroundStyle(LibraryPalette.muted)
                    if eligible.isEmpty { Text("暂无可移入的独立笔记").padding() }
                    List(eligible, id: \.id) { note in
                        Button { move(note, to: .book(book.id)) } label: {
                            NotebookLabel(title: note.catalogTitle, detail: index.homes[note.id]?.id.map(index.breadcrumb) ?? "未分类")
                        }
                    }
                }
            }
            .padding(.top, 14)
            .navigationTitle(action.title)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .onAppear {
                if case .rename(let item) = action { input = item.catalogTitle }
                focus = true
            }
        }
        .frame(minWidth: 310, idealWidth: 470, minHeight: 250, idealHeight: 450)
    }
    private func destinations(_ item: LibraryDocument) -> some View {
        let index = NotebookIndex(documents)
        let home = item.catalog.noteHome
        let roots = try? store.legacyLibraryInventory()
        let dirs = index.directories.values.filter { roots?.rootID(for: $0.id) == root && !index.path($0.id).contains(item.id) }
            .sorted { index.breadcrumb($0.id).localizedStandardCompare(index.breadcrumb($1.id)) == .orderedAscending }
        return List {
            Section("笔记文件夹") {
                Button(item.isNoteDirectory ? "笔记根目录" : "未分类") { move(item, to: .unfiled) }
                    .disabled(home == .unfiled || home == nil)
                ForEach(dirs, id: \.id) { folder in
                    Button(index.breadcrumb(folder.id)) { move(item, to: .folder(folder.id)) }.disabled(home == .folder(folder.id))
                }
            }
            if item.kind == .md {
                Section("移入书中") {
                    ForEach(documents.filter { $0.kind.isBookFile && $0.state == "active" && !$0.catalog.archived && roots?.rootID(for: $0.id) == root }, id: \.id) { book in
                        Button(book.catalogTitle) { move(item, to: .book(book.id)) }.disabled(home == .book(book.id))
                    }
                }
            }
        }
    }
    private func move(_ item: LibraryDocument, to home: NoteHome) {
        do {
            let result = try store.placeNoteItem(id: item.id, in: home, expectedHome: item.catalog.noteHome, expectedGeneration: item.localGeneration)
            dismiss(); saved(result, false)
        } catch { problem = error.localizedDescription }
    }
    private func save() {
        do {
            let result: LibraryDocument
            let open: Bool
            switch action {
            case .create(let home, let folder):
                result = try store.createNotebookItem(title: input, directory: folder, home: home, rootID: root)
                open = true
            case .rename(let item):
                result = try store.placeNoteItem(id: item.id, in: item.catalog.noteHome ?? .unfiled, title: input, expectedHome: item.catalog.noteHome, expectedGeneration: item.localGeneration)
                open = false
            default: return
            }
            dismiss(); saved(result, open)
        } catch { problem = error.localizedDescription }
    }
}

struct NotebookLabel: View {
    let title: String
    let detail: String
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.and.pencil").foregroundStyle(LibraryPalette.pine)
                .frame(width: 38, height: 48).background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.body.weight(.medium)).lineLimit(1)
                if !detail.isEmpty { Text(detail).foregroundStyle(LibraryPalette.muted).font(.callout).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 10).contentShape(Rectangle())
    }
}

struct NotebookBrowser: View {
    @ObservedObject var model: AppModel
    let shelf: ShelfIndex
    let wide: Bool
    @Binding var folder: String?
    @Binding var action: NotebookAction?
    let inspect: (ShelfItem) -> Void
    @State private var collapsed = Set<String>()
    @State private var trash: LibraryDocument?
    private var index: NotebookIndex { shelf.notebook }
    private var searching: Bool { !model.query.isEmpty }
    private var current: NoteHome { folder.flatMap { $0.isEmpty ? nil : .folder($0) } ?? .unfiled }
    private var folders: [String] {
        if searching {
            return index.directories.values.filter { $0.catalogTitle.localizedStandardContains(model.query) }.map(\.id).sorted()
        }
        if !wide { return folder == "" ? [] : index.children[current] ?? [] }
        var result: [String] = []
        var stack = Array((index.children[.unfiled] ?? []).reversed())
        while let id = stack.popLast() {
            result.append(id)
            if !collapsed.contains(id) { stack += (index.children[.folder(id)] ?? []).reversed() }
        }
        return result
    }
    private var notes: [ShelfItem] {
        let hits = Set(model.searchResults.map(\.id))
        return shelf.notes.filter {
            if searching { return hits.contains($0.id) || $0.title.localizedStandardContains(model.query) }
            guard let folder else { return true }
            let home = index.homes[$0.id]
            if folder.isEmpty { return home == .unfiled }
            return index.path(home?.id).contains(folder)
        }
    }
    private func choose(_ id: String?) {
        folder = id
        collapsed.subtract(index.path(id))
        if searching { model.query = "" }
    }
    var body: some View {
        Group {
            if wide {
                HStack(alignment: .top, spacing: 24) {
                    tree.frame(width: 236)
                    Divider()
                    page
                }
            } else {
                VStack(alignment: .leading, spacing: 16) { tree; page }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onChange(of: shelf.notebook.homes) {
            if let folder, !folder.isEmpty, index.directories[folder] == nil { choose(nil) }
        }
        .alert("移入回收站？", isPresented: Binding(get: { trash != nil }, set: { if !$0 { trash = nil } }), presenting: trash) { item in
            Button("取消", role: .cancel) {}
            Button("移入回收站", role: .destructive) { model.delete(item) }
        } message: { item in Text(item.isNoteDirectory ? "只移除文件夹，直接包含的笔记和子目录会回到顶层。" : item.catalogTitle) }
    }
    private var tree: some View {
        VStack(alignment: .leading, spacing: 3) {
            if !searching {
                if wide { branch(nil, "全部笔记", shelf.notes.count) }
                if wide || folder == nil { branch("", "未分类", shelf.notes.filter { index.homes[$0.id] == .unfiled }.count) }
                if !wide, let folder {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            Button("‹ 笔记") { choose(nil) }
                            ForEach(index.path(folder), id: \.self) { id in
                                Image(systemName: "chevron.right").font(.caption)
                                Button(index.directories[id]?.catalogTitle ?? "") { choose(id) }
                            }
                        }.foregroundStyle(LibraryPalette.pine).frame(minHeight: 44)
                    }
                }
            }
            if !folders.isEmpty || (!searching && folder != "") {
                HStack {
                    Text(searching ? "匹配的文件夹" : "文件夹").foregroundStyle(LibraryPalette.muted)
                    Spacer()
                    if !searching {
                        Button { action = .create(current, directory: true) } label: {
                            Image(systemName: "folder.badge.plus").frame(width: 44, height: 44)
                        }.accessibilityLabel("新建笔记文件夹")
                    }
                }.padding(.top, wide ? 12 : 0)
            }
            ForEach(folders, id: \.self) { id in
                if let dir = index.directories[id] {
                    branch(id, dir.catalogTitle, index.counts[id] ?? 0)
                        .padding(.leading, wide && !searching ? CGFloat(min(5, max(0,index.path(id).count-1))) * 14 : 0)
                }
            }
        }
    }
    private func branch(_ id: String?, _ title: String, _ count: Int) -> some View {
        let directory = id.flatMap { index.directories[$0] }
        return HStack(spacing: 3) {
            if wide, let id, !searching, directory != nil {
                if index.children[.folder(id)] != nil {
                    Button {
                        if !collapsed.insert(id).inserted { collapsed.remove(id) }
                    } label: {
                        Image(systemName: collapsed.contains(id) ? "chevron.right" : "chevron.down").font(.caption).frame(width: 24, height: 42)
                    }.accessibilityLabel(collapsed.contains(id) ? "展开" : "折叠")
                } else { Color.clear.frame(width: 24, height: 1) }
            }
            Button { choose(id) } label: {
                HStack {
                    Image(systemName: id == nil ? "square.and.pencil" : id == "" ? "tray" : "folder").foregroundStyle(LibraryPalette.pine)
                    Text(title).lineLimit(1)
                    Spacer(minLength: 0)
                    Text("\(count)").font(.caption).foregroundStyle(LibraryPalette.muted)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }
            if let directory { operations(directory) }
        }.padding(.horizontal, 5)
        .background(wide && folder == id && !searching ? LibraryPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 10))
    }
    private func operations(_ doc: LibraryDocument) -> some View {
        Menu {
            if doc.isNoteDirectory { Button("新建子文件夹") { action = .create(.folder(doc.id), directory: true) } }
            if let item = shelf.items[doc.id], doc.kind == .md {
                Button("笔记详情") { inspect(item) }
                Button("导出 Markdown 与附件") { model.prepareExport(doc) }
            }
            Button("重命名") { action = .rename(doc) }
            Button(doc.isNoteDirectory ? "移动文件夹" : "移到文件夹或书中") { action = .move(doc) }
            Button("移入回收站", role: .destructive) { trash = doc }
        } label: { Image(systemName: "ellipsis").frame(width: 36, height: 44) }
            .buttonStyle(.plain).menuStyle(.button).menuIndicator(.hidden).accessibilityLabel(doc.catalogTitle + "的操作")
    }
    private var page: some View {
        let visible = notes
        return LazyVStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(searching ? "匹配的笔记" : folder.flatMap { index.directories[$0]?.catalogTitle } ?? (folder == "" ? "未分类" : "全部笔记"))
                    .font(.custom("Songti SC Bold", size: 22))
                Text("\(visible.count) 篇").font(.caption).foregroundStyle(LibraryPalette.muted)
                Spacer()
                Button { action = .create(current, directory: false) } label: {
                    Image(systemName: "square.and.pencil").frame(width: 44,height: 44)
                }.accessibilityLabel("新建笔记")
            }
            Divider()
            if visible.isEmpty { Text("这里还没有笔记").foregroundStyle(LibraryPalette.muted).padding(.vertical, 28) }
            ForEach(visible) { item in
                HStack {
                    Button { model.openDocument(item.document) } label: {
                        NotebookLabel(title: item.title, detail: index.homes[item.id]?.id.map(index.breadcrumb) ?? "未分类")
                    }
                    operations(item.document)
                }
                Divider()
            }
        }.frame(maxWidth: .infinity)
    }
}

struct BookNoteRow<Content: View>: View {
    let note: LibraryDocument
    @Binding var action: NotebookAction?
    @Binding var trash: LibraryDocument?
    let open: (LibraryDocument) -> Void
    @ViewBuilder let label: () -> Content

    var body: some View {
        HStack(spacing: 2) {
            Button { open(note) } label: {
                label().frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .contextMenu { if !note.catalog.archived { commands } }
            if !note.catalog.archived {
                Menu { commands } label: {
                    Image(systemName: "ellipsis").foregroundStyle(LibraryPalette.muted)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(note.catalogTitle + "的操作").help("笔记操作")
            }
        }
    }

    @ViewBuilder private var commands: some View {
        Button("重命名") { action = .rename(note) }
        Button("移到笔记文件夹") { action = .move(note) }
        Divider()
        DeleteBookNoteButton { trash = note }
    }
}

struct DeleteBookNoteButton: View {
    let request: () -> Void
    var body: some View {
        Button(role: .destructive, action: request) {
            Label("删除笔记…", systemImage: "trash")
        }
    }
}

/// Keep the confirmation on the owning view so a lazy row going off screen
/// cannot redirect a pending deletion to a different note.
struct BookNoteTrash: ViewModifier {
    @Binding var target: LibraryDocument?
    let store: DocumentStore
    let onChange: () -> Void
    @State private var failure: String?

    func body(content: Content) -> some View {
        content
            .alert("删除这篇随书笔记？", isPresented: Binding(
                get: { target != nil }, set: { if !$0 { target = nil } }
            ), presenting: target) { note in
                Button("取消", role: .cancel) {}
                Button("移入回收站", role: .destructive) {
                    do {
                        guard let home = note.catalog.noteHome, home.kind == .book, let bookID = home.id
                        else { throw StructureEditError.noteNoLongerAttached }
                        try store.trash(id: note.id, ifAttachedTo: bookID)
                        onChange()
                    } catch { failure = error.localizedDescription }
                }
            } message: { note in
                Text("只删除「\(note.catalogTitle)」，原书和其他笔记会保留。\(DocumentStore.defaultTrashRetentionDays) 天内可在「设置 → 回收站」还原。")
            }
            .alert("未能移入回收站", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) { Button("知道了", role: .cancel) {} } message: { Text(failure ?? "") }
    }
}

struct BookNotes: View {
    let book: LibraryDocument
    let documents: [LibraryDocument]
    let store: DocumentStore
    let onChange: () -> Void
    let open: (LibraryDocument) -> Void
    @State private var action: NotebookAction?
    @State private var trash: LibraryDocument?
    @State private var refreshed: [LibraryDocument]?
    private var all: [LibraryDocument] { refreshed ?? documents }
    var body: some View {
        let notes = all.filter { $0.kind == .md && $0.state == "active" && $0.catalog.noteHome == .book(book.id) }
        Section {
            ForEach(notes, id: \.id) { doc in
                BookNoteRow(note: doc, action: $action, trash: $trash, open: open) {
                    NotebookLabel(title: doc.catalogTitle, detail: doc.catalog.excerpts.first?.sourceLabel ?? "")
                }.buttonStyle(.plain)
            }
            if !book.catalog.archived {
                Button { action = .create(.book(book.id), directory: false) } label: { Label("新建随书笔记", systemImage: "square.and.pencil") }
                Button { action = .attach(book) } label: { Label("从笔记文件夹移入", systemImage: "folder") }
            }
        } header: { Text("随书笔记 · \(notes.count) 篇") }
        .modifier(BookNoteTrash(target: $trash, store: store, onChange: refresh))
        .sheet(item: $action) { request in
            NotebookSheet(action: request, documents: all, store: store, root: root(for: book)) { doc, created in
                refresh()
                if created { open(doc) }
            }
        }
        .onChange(of: documents) { refreshed = nil }
    }
    private func refresh() {
        refreshed = try? store.listDocuments(includeBodies: false)
        onChange()
    }
    private func root(for doc: LibraryDocument) -> String {
        (try? store.noteRoot(for: doc.id)) ?? ""
    }
}

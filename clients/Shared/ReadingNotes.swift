import SwiftUI
import LibraryCore

/// Self-contained links survive copying to another note and deleting a highlight.
/// The immutable file hash pins the spine index. A text checksum catches parser changes.
struct EPUBPassage: Equatable {
    let section: Int
    let block: Int
    let range: NSRange
    let fileHash: String
    private let textHash: String

    init(section: Int, mark: EPUBMark) {
        self.section = section
        block = mark.location.block
        range = NSRange(location: mark.location.utf16Offset ?? 0, length: mark.quote.utf16.count)
        fileHash = mark.fileHash
        textHash = BlobIntegrity.sha256(Data(mark.quote.utf8))
    }

    var value: String {
        "v1.\(section).\(block).\(range.location).\(range.length).\(fileHash).\(textHash)"
    }

    init?(_ value: String) {
        let fields = value.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 7, fields[0] == "v1",
              let section = Int(fields[1]), section >= 0, let block = Int(fields[2]), block >= 0,
              let start = Int(fields[3]), start >= 0, let length = Int(fields[4]), length > 0,
              start <= Int.max - length,
              fields.suffix(2).allSatisfy({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }) else { return nil }
        self.section = section
        self.block = block
        range = NSRange(location: start, length: length)
        fileHash = String(fields[5])
        textHash = String(fields[6])
    }

    func resolve(hash: String, path: String, chapter: EPUBChapter) -> EPUBMark? {
        guard fileHash == hash, let mark = EPUBMark(fileHash: hash, path: path, block: block, chapter: chapter, selection: range),
              BlobIntegrity.sha256(Data(mark.quote.utf8)) == textHash else { return nil }
        return mark
    }
}

struct EPUBSourceRequest: Identifiable {
    enum Target { case passage(EPUBPassage), excerpt(CatalogExcerpt) }
    let id = UUID()
    let sourceID: String
    let target: Target
}

#if os(macOS)
struct ReadingLink: Equatable {
    let label: String
    let url: URL

    init?(bookID: String, title: String, section: Int, mark: EPUBMark) {
        let snippet = mark.quote.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let text = String(snippet.prefix(22)) + (snippet.count > 22 ? "…" : "")
        self.init(bookID: bookID, label: "\(title) · \(text)",
                  query: [URLQueryItem(name: "passage", value: EPUBPassage(section: section, mark: mark).value)])
    }

    init?(bookID: String, title: String, page: Int, hash: String) {
        guard page > 0 else { return nil }
        self.init(bookID: bookID, label: "\(title) · 第 \(page) 页",
                  query: [URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "hash", value: hash)])
    }

    private init?(bookID: String, label: String, query: [URLQueryItem]) {
        var parts = URLComponents()
        parts.scheme = "tokenlibrary"
        parts.host = "document"
        parts.path = "/" + bookID
        parts.queryItems = query
        guard let url = parts.url else { return nil }
        self.label = label
        self.url = url
    }
}

struct ReadingLinkKey: PreferenceKey {
    static let defaultValue: ReadingLink? = nil
    static func reduce(value: inout ReadingLink?, nextValue: () -> ReadingLink?) {
        value = nextValue() ?? value
    }
}

/// Keep the book as the primary document, even while the note has keyboard focus.
struct BookWorkspace: View {
    let book: LibraryDocument
    @ObservedObject var model: AppModel
    let store: DocumentStore
    let close: () -> Void

    @State private var visible = false
    @State private var choosing = false
    @State private var noteID: String?
    @State private var editor = EditorBridgeHandle()
    @State private var position: ReadingLink?
    @State private var pendingLink: ReadingLink?
    @State private var action: NotebookAction?
    @State private var trash: LibraryDocument?
    @AppStorage("reading.notes.width") private var width = 440.0
    @State private var dragStart: CGFloat?

    private var notes: [LibraryDocument] {
        model.documents.filter { $0.kind == .md && $0.state == "active" && $0.catalog.noteHome == .book(book.id) }
    }

    private var note: LibraryDocument? { notes.first { $0.id == noteID } }

    var body: some View {
        GeometryReader { geometry in
            let limit = max(320, geometry.size.width - 390)
            let actual = min(limit, max(320, width))
            HStack(spacing: 0) {
                Group {
                    if book.kind == .epub {
                        EPUBReader(document: book, model: model, store: store, insertLink: insert)
                            .id(book.originalBlobID)
                    } else {
                        PDFReaderView(documentId: book.id, model: model, store: store)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onPreferenceChange(ReadingLinkKey.self) { position = $0 }
                if visible {
                    panel.frame(width: actual)
                        .overlay(alignment: .leading) { divider(width: actual, limit: limit) }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button { afterSaving(close) } label: { Label("返回", systemImage: "chevron.left") }
                    .accessibilityLabel("返回资料库")
            }
            ToolbarItem(placement: .primaryAction) {
                Button { visible ? hide() : show() } label: {
                    Label(visible ? "收起分屏笔记" : "分屏笔记", systemImage: visible ? "sidebar.right" : "rectangle.split.2x1")
                        .labelStyle(.titleAndIcon)
                }
                .help(visible ? "收起分屏笔记" : "分屏笔记")
                .keyboardShortcut("n", modifiers: [.control, .command])
            }
        }
        .modifier(BookNoteTrash(target: $trash, store: store) {
            noteID = nil
            choosing = true
            editor = EditorBridgeHandle()
            model.catalogChanged()
        })
        .sheet(item: $action) { request in
            NotebookSheet(action: request, documents: model.documents, store: store,
                          root: (try? store.noteRoot(for: book.id)) ?? "") { item, created in
                model.catalogChanged()
                if created { select(item) }
            }
        }
    }

    private func divider(width actual: CGFloat, limit: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(.separator).frame(width: 1)
            Capsule().fill(.secondary.opacity(0.5)).frame(width: 3, height: 32)
        }
        .frame(width: 10).contentShape(Rectangle()).offset(x: -5)
        .onHover { hovering in
            if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                let initial = dragStart ?? actual
                dragStart = initial
                width = min(limit, max(320, initial - value.translation.width))
            }.onEnded { _ in dragStart = nil })
        .accessibilityLabel("调整笔记宽度")
        .accessibilityAdjustableAction { direction in
            width = min(limit, max(320, actual + (direction == .increment ? 40 : -40)))
        }
    }

    private var panel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let note, !choosing {
                    Button { afterSaving { choosing = true } } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.left").font(.caption.bold())
                            Text(note.catalogTitle).lineLimit(1).truncationMode(.middle)
                        }
                    }.help("所有随书笔记")
                    Spacer(minLength: 0)
                    Button {
                        if let position { insert(position) }
                    } label: {
                        Label(book.kind == .pdf ? "链接本页" : "插入原文链接", systemImage: "link")
                            .font(.callout.weight(.medium)).foregroundStyle(LibraryPalette.pine)
                    }
                    .disabled(position == nil || note.catalog.archived)
                    .help(book.kind == .pdf ? "在笔记中插入当前页链接" : "链接到选中的文字，未选字时链接到当前段落")
                    .fixedSize()
                    if !note.catalog.archived {
                        Button { afterSaving { trash = note } } label: {
                            Image(systemName: "trash").frame(width: 24, height: 32)
                        }.help("删除当前笔记").accessibilityLabel("删除当前笔记")
                    }
                } else {
                    Label("随书笔记", systemImage: "book.pages")
                    Spacer()
                }
                Button { afterSaving { action = .create(.book(book.id), directory: false) } } label: {
                    Image(systemName: "square.and.pencil").frame(width: 24, height: 32)
                }.help("新建随书笔记").accessibilityLabel("新建随书笔记").disabled(book.catalog.archived)
                Button(action: hide) {
                    Image(systemName: "xmark").frame(width: 24, height: 32)
                }.help("收起分屏笔记").accessibilityLabel("收起分屏笔记")
            }
            .font(.headline).buttonStyle(.plain).padding(.horizontal, 15).frame(height: 52)
            Divider()
            if let note, !choosing {
                if note.catalog.archived {
                    Label("已归档 · 阅读模式", systemImage: "archivebox").font(.caption).padding(8)
                }
                EditorWebView(docId: note.id, markdown: note.markdown, store: store, handle: editor,
                              readOnly: note.catalog.archived, onPersist: { editedStore in
                    if editedStore === model.store { model.noteEditorAutosave(documentID: note.id) }
                }, onError: { message in
                    if store === model.store { model.reportLocal("保存笔记", message: message) }
                }, onOpenLink: { url in
                    guard store === model.store, model.selectedId == book.id, noteID == note.id else { return }
                    model.openDocumentLink(url, from: note)
                }).id(note.id)
            } else {
                if pendingLink != nil {
                    Label("选择或新建一篇笔记来插入原文链接", systemImage: "link")
                        .font(.callout).padding(.top, 16)
                }
                Form {
                    BookNotes(book: book, documents: model.documents, store: store, onChange: model.catalogChanged, open: select)
                }.formStyle(.grouped)
            }
        }.background(LibraryPalette.paper)
    }

    private func show() {
        if note == nil { noteID = notes.count == 1 ? notes.first?.id : nil }
        choosing = noteID == nil
        visible = true
    }

    private func hide() {
        afterSaving {
            visible = false
            pendingLink = nil
            editor = EditorBridgeHandle()
        }
    }

    private func insert(_ link: ReadingLink) {
        if !visible { show() }
        guard let note, !choosing, !note.catalog.archived else {
            pendingLink = link
            choosing = true
            return
        }
        editor.insert(link)
    }

    private func select(_ item: LibraryDocument) {
        if pendingLink != nil && item.catalog.archived {
            model.reportLocal("插入原文链接", message: "这篇笔记已归档，请选择可编辑的笔记。")
            return
        }
        editor = EditorBridgeHandle()
        noteID = item.id
        choosing = false
        if let pendingLink {
            self.pendingLink = nil
            editor.insert(pendingLink)
        }
    }

    private func afterSaving(_ action: @escaping () -> Void) {
        guard visible, !choosing, note != nil, let coordinator = editor.coordinator, coordinator.ready else {
            if editor.coordinator?.host.pendingEdit == nil { action() }
            return
        }
        editor.flush { saved in
            guard saved, store === model.store, model.selectedId == book.id, editor.coordinator === coordinator else { return }
            action()
        }
    }
}
#endif

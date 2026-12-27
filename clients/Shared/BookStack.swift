import SwiftUI
import LibraryCore

/// The expanded book starts at its original row. The other books keep their
/// relative order and flow into the rows below, without a second copy of it.
struct BookExpansion: Equatable {
    let position: Int
    let rowStart: Int

    init?(_ id: String?, in items: [ShelfItem], index: ShelfIndex, columns: Int) {
        guard let id, index.notebook.attached[id]?.isEmpty == false,
              let position = items.firstIndex(where: { $0.id == id }) else { return nil }
        self.position = position
        rowStart = position - position % columns
    }
}

struct BookGrid<Content: View, Actions: View>: View {
    let items: [ShelfItem]
    let index: ShelfIndex
    let model: AppModel
    let width: CGFloat
    let columns: Int
    var gap: CGFloat = 0
    let spacing: CGFloat
    @Binding var expanded: String?
    let open: (ShelfItem) -> Void
    @ViewBuilder var actions: (ShelfItem) -> Actions
    @ViewBuilder var content: (ShelfEntryAction) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduced

    @Namespace private var jackets
    @State private var interacted = false

    var body: some View {
        let selection = BookExpansion(expanded, in: items, index: index, columns: columns)
        let column = GridItem(.flexible(), spacing: gap, alignment: .top)
        let slots = items.indices.lazy.map { BookSlot($0, book: items[$0].id, columns: columns, selection: selection) }
        LazyVGrid(columns: Array(repeating: column, count: columns), spacing: spacing) {
            // A single ForEach lets the neighbours slide to their new positions
            // without replaying their shelf entrance or losing their thumbnails.
            ForEach(slots) { slot in
                let item = items[slot.position]
                if let selection, selection.rowStart == slot.position {
                    Section {
                        EmptyView()
                    } header: {
                        let book = items[selection.position]
                        BookOutline(book: book, notes: (index.notebook.attached[book.id] ?? []).compactMap { index.items[$0] },
                                    model: model, width: width, read: { open(book) },
                                    collapse: { select(nil) }, actions: { actions(book) })
                            .id(BookOutlineAnchor(id: book.id))
                            .transition(reduced ? .identity : OutlineMotion.panel)
                            .zIndex(1)
                    }
                }
                if selection == nil || item.id != expanded {
                    content(ShelfEntryAction(item: item, index: index, open: open, expand: { select(item.id) }))
                        .transition(reduced ? .identity : OutlineMotion.cell(wrapping: slot.id.wraps))
                }
            }
        }
        .environment(\.shelfEntrance, !interacted)
        .environment(\.bookCovers, reduced ? nil : jackets)
        // Removing the final note invalidates the selection on the next shelf
        // snapshot. Use the same return motion as a manual collapse.
        .animation(reduced ? nil : OutlineMotion.move(open: false), value: expanded != nil && selection == nil)
        .onChange(of: selection) { _, value in
            if value == nil { expanded = nil }
        }
    }

    private func select(_ id: String?) {
        interacted = true
        withAnimation(reduced ? nil : OutlineMotion.move(open: id != nil)) { expanded = id }
    }
}

/// Only the books moving from the left edge to the far right change identity.
/// Crossfade those in place instead of sending them across all the other covers.
struct BookSlot: Identifiable {
    struct ID: Hashable {
        let book: String
        let wraps: Bool
    }
    let position: Int
    let id: ID

    init(_ position: Int, book: String, columns: Int, selection: BookExpansion?) {
        self.position = position
        let wraps = selection.map { columns > 1 && position > $0.position && position.isMultiple(of: columns) } ?? false
        id = ID(book: book, wraps: wraps)
    }
}

private extension EnvironmentValues {
    @Entry var bookCovers: Namespace.ID?
}

@MainActor private enum OutlineMotion {
    static func move(open: Bool) -> Animation {
        .timingCurve(0.24, 0.78, 0.22, 1, duration: open ? 0.50 : 0.38)
    }

    static func cell(wrapping: Bool) -> AnyTransition {
        // During a collapse the returning cover must be opaque before the
        // matched jacket in the outgoing panel fades away.
        let arrival = wrapping ? enter(0.08, duration: 0.24) : Animation.easeOut(duration: 0.075)
        return .asymmetric(insertion: .opacity.animation(arrival),
                           removal: .opacity.animation(.easeOut(duration: 0.12)))
    }

    static let panel = AnyTransition.asymmetric(
        insertion: .identity,
        removal: .opacity.animation(.easeIn(duration: 0.18))
    )

    static func enter(_ delay: Double, duration: Double = 0.32) -> Animation {
        .timingCurve(0.18, 0.76, 0.26, 1, duration: duration).delay(delay)
    }

    static func additionalNote(_ offset: Int) -> AnyTransition {
        let reveal = AnyTransition.offset(x: -10, y: -4).combined(with: .opacity)
        let arrival = (0..<5).contains(offset) ? reveal.animation(enter(Double(offset) * 0.045)) : AnyTransition.identity
        return .asymmetric(insertion: arrival, removal: .opacity.combined(with: .offset(x: -8)))
    }
}

private extension View {
    func reveal(_ visible: Bool, after delay: Double, x: CGFloat = 0, y: CGFloat = 8) -> some View {
        opacity(visible ? 1 : 0)
            .offset(x: visible ? 0 : x, y: visible ? 0 : y)
            .animation(OutlineMotion.enter(delay), value: visible)
    }
}

private struct MovingJacket: View {
    let book: ShelfItem
    @Environment(\.bookCovers) private var covers

    var body: some View {
        if let covers {
            Jacket(item: book).matchedGeometryEffect(id: book.id, in: covers)
        } else {
            Jacket(item: book)
        }
    }
}

struct BookOutlineAnchor: Hashable {
    let id: String

    @MainActor func reveal(in reader: ScrollViewProxy, reduced: Bool) {
        withAnimation(reduced ? nil : .timingCurve(0.28, 0.42, 0.20, 1, duration: 0.50)) {
            reader.scrollTo(self)
        }
    }
}

@MainActor struct ShelfEntryAction {
    let item: ShelfItem
    let noteIDs: [String]
    let activate: () -> Void

    init(item: ShelfItem, index: ShelfIndex, open: @escaping (ShelfItem) -> Void, expand: @escaping () -> Void) {
        self.item = item
        noteIDs = index.notebook.attached[item.id] ?? []
        activate = noteIDs.isEmpty ? { open(item) } : expand
    }

    var label: String {
        noteIDs.isEmpty ? "打开《\(item.title)》" : "展开《\(item.title)》和 \(noteIDs.count) 篇随书笔记"
    }

    @ViewBuilder var jacket: some View {
        if noteIDs.isEmpty { Jacket(item: item) }
        else { MovingJacket(book: item) }
    }

    var cover: some View {
        Button(action: activate) {
            jacket
                .background(alignment: .trailing) {
                    if !noteIDs.isEmpty {
                        ForEach((1...min(2, noteIDs.count)).reversed(), id: \.self) { level in
                            RoundedRectangle(cornerRadius: 4)
                                .fill(LibraryPalette.surface)
                                .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(LibraryPalette.pine.opacity(0.2)) }
                                .frame(width: 20)
                                .padding(.vertical, CGFloat(6 * level))
                                .offset(x: CGFloat(4 * level))
                        }
                    }
                }
        }
        .buttonStyle(JacketButtonStyle())
        .accessibilityLabel(label).help(label)
    }

    @ViewBuilder var disclosure: some View {
        if !noteIDs.isEmpty {
            Button(action: activate) {
                HStack(spacing: 6) {
                    Branch(last: true).frame(width: 12, height: 24)
                    noteLabel
                }.padding(.leading, 4).contentShape(Rectangle())
            }
            .accessibilityLabel(label)
        }
    }

    @ViewBuilder var noteLabel: some View {
        if !noteIDs.isEmpty {
            HStack(spacing: 5) {
                Text("\(noteIDs.count) 篇笔记").monospacedDigit()
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(LibraryPalette.pine)
            .lineLimit(1).minimumScaleFactor(0.85)
        }
    }
}

/// Draw the trunk and the elbow separately so the line can keep descending
/// while a note peels off it. The last branch has a single rounded ending.
private struct Branch: View {
    let last: Bool
    var drawn = true
    var delay: Double = 0

    var body: some View {
        ZStack {
            if !last {
                Rectangle().fill(LibraryPalette.pine.opacity(0.32))
                    .frame(width: 1.25).scaleEffect(y: drawn ? 1 : 0, anchor: .top)
                    .frame(maxWidth: .infinity, alignment: .leading).offset(x: 0.375)
                    .animation(OutlineMotion.enter(delay, duration: 0.13), value: drawn)
            }
            Elbow(last: last).trim(from: 0, to: drawn ? 1 : 0)
                .stroke(LibraryPalette.pine.opacity(0.32), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                .animation(OutlineMotion.enter(delay + (last ? 0 : 0.025), duration: 0.18), value: drawn)
        }.accessibilityHidden(true)
    }

    private struct Elbow: Shape {
        let last: Bool
        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: CGPoint(x: 1, y: last ? 0 : rect.midY - 7))
                path.addLine(to: CGPoint(x: 1, y: rect.midY - 7))
                path.addQuadCurve(to: CGPoint(x: 8, y: rect.midY), control: CGPoint(x: 1, y: rect.midY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            }
        }
    }
}

private struct BookOutline<Actions: View>: View {
    let book: ShelfItem
    let notes: [ShelfItem]
    @ObservedObject var model: AppModel
    let width: CGFloat
    let read: () -> Void
    let collapse: () -> Void
    @ViewBuilder var actions: () -> Actions
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var action: NotebookAction?
    @State private var trash: LibraryDocument?
    @State private var allNotes = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var unfolded = false
    private var visible: Bool { unfolded || reduced }
    private let previewCount = 5

    private var compact: Bool { width < 560 || typeSize.isAccessibilitySize }
    private var hitPage: Int? {
        guard book.document.kind == .pdf, !model.query.isEmpty else { return nil }
        return model.searchResults.first { $0.objectId == book.id }?.pageIndex
    }

    var body: some View {
        HStack(alignment: .top, spacing: compact ? 0 : 32) {
            if !compact {
                VStack(spacing: 15) {
                    cover
                    readAction.reveal(visible, after: 0.15)
                }.zIndex(1).frame(width: min(152, width * 0.22))
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: compact ? 14 : 20) {
                    if compact && !typeSize.isAccessibilitySize { cover.frame(width: min(84, width * 0.22)).zIndex(1) }
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(alignment: .top, spacing: 4) {
                            Text(book.title)
                                .font(.custom("Songti SC Bold", size: compact ? 20 : 26, relativeTo: .title2))
                                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                                .accessibilityAddTraits(.isHeader)
                            Spacer(minLength: 0)
                            controls
                        }
                        HStack(spacing: 9) {
                            Text(book.byline).lineLimit(1)
                            if let progress {
                                Text("·")
                                Text(progress).monospacedDigit().lineLimit(1).layoutPriority(1)
                            }
                        }
                        .font(.system(size: compact ? 12 : 14)).foregroundStyle(LibraryPalette.muted)
                        if compact { readAction.padding(.top, 4) }
                    }
                    .reveal(visible, after: 0.11, x: -12, y: 0)
                }
                Divider().scaleEffect(x: visible ? 1 : 0, anchor: .leading)
                    .animation(OutlineMotion.enter(0.13), value: visible)
                    .padding(.top, compact ? 16 : 20).padding(.bottom, 10)
                outline
            }
        }
        .padding(compact ? 16 : 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 16)
                .fill(LibraryPalette.surface)
                .strokeBorder(LibraryPalette.ink.opacity(0.08))
                .opacity(visible ? 1 : 0)
                .animation(LibraryMotion.fade, value: visible)
                .scaleEffect(x: visible ? 1 : 0.60, y: visible ? 1 : 0, anchor: .topLeading)
                .animation(OutlineMotion.move(open: true), value: visible)
        }
        .onAppear { unfolded = true }
        .modifier(BookNoteTrash(target: $trash, store: model.store, onChange: model.catalogChanged))
        .sheet(item: $action) { request in
            NotebookSheet(action: request, documents: model.documents, store: model.store,
                          root: model.rootFor(book.document.parentId)) { note, created in
                model.catalogChanged()
                if created { edit(note) }
            }
        }
    }

    private var cover: some View {
        Button(action: collapse) { MovingJacket(book: book) }
            .accessibilityLabel("收起《\(book.title)》")
            .help("收起").contextMenu { actions() }.draggable(book.id)
    }

    private var controls: some View {
        HStack(spacing: 6) {
            Menu { actions() } label: {
                Image(systemName: "ellipsis").frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("\(book.title)的更多操作")
            Button(action: collapse) {
                Image(systemName: "chevron.up").frame(width: 28, height: 28).contentShape(Rectangle())
            }.help("收起").accessibilityLabel("收起随书笔记").keyboardShortcut(.cancelAction)
        }
        .foregroundStyle(LibraryPalette.muted).font(.system(size: 14, weight: .medium))
    }

    private var progress: String? {
        hitPage.map { "第 \($0 + 1) 页" } ?? book.position?.summary
    }

    private var readAction: some View {
        let title = hitPage != nil ? "查看原文" : book.position == nil ? "打开书籍" : "继续阅读"
        return Button(action: read) {
            Label(title, systemImage: "book")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(LibraryPalette.pine)
                .padding(.horizontal, 13)
                .frame(maxWidth: compact ? nil : .infinity, minHeight: compact ? 36 : 40)
                .background(LibraryPalette.pine.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
        }
        .accessibilityValue(progress ?? "")
    }

    private var outline: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "square.stack").frame(width: 20)
                Text("随书笔记").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                Text("\(notes.count)").foregroundStyle(LibraryPalette.muted).inkNumber(notes.count)
                Spacer(minLength: 0)
                if !book.metadata.archived {
                    Button { action = .create(.book(book.id), directory: false) } label: {
                        Label("新建笔记", systemImage: "plus").font(.system(size: 13, weight: .medium))
                            .foregroundStyle(LibraryPalette.pine).frame(minHeight: 34)
                    }.accessibilityLabel("新建随书笔记")
                }
            }.font(.system(size: 15)).frame(minHeight: 36)
                .reveal(visible, after: 0.15)
            let entries = notes.prefix(allNotes ? notes.count : previewCount)
            LazyVStack(spacing: 0) {
                ForEach(entries) { note in
                    // Bound both the lookup and the cascade to the first screen.
                    let rank = entries.prefix(2 * previewCount).firstIndex { $0.id == note.id } ?? 2 * previewCount
                    noteRow(note, rank: rank)
                        .transition(reduced ? .identity : OutlineMotion.additionalNote(rank - previewCount))
                }
                if entries.count < notes.count {
                    Button {
                        withAnimation(reduced ? nil : LibraryMotion.glide) { allNotes = true }
                    } label: {
                        HStack(spacing: 12) {
                            Branch(last: true, drawn: visible, delay: 0.38).frame(width: 24, height: 44)
                            Text("展开其余 \(notes.count - entries.count) 篇笔记")
                            Image(systemName: "chevron.down").font(.caption)
                            Spacer()
                        }.padding(.leading, 9).foregroundStyle(LibraryPalette.pine).contentShape(Rectangle())
                    }.reveal(visible, after: 0.40)
                }
            }.animation(reduced ? nil : LibraryMotion.glide, value: notes.count)
        }
    }

    private func noteRow(_ note: ShelfItem, rank: Int) -> some View {
        let delay = 0.18 + Double(rank) * 0.04
        return BookNoteRow(note: note.document, action: $action, trash: $trash, open: edit) {
            HStack(spacing: 12) {
                Image(systemName: "doc.text").font(.system(size: 16)).foregroundStyle(LibraryPalette.muted)
                NoteSummary(note: note, store: model.store)
                Spacer(minLength: 0)
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, 9).padding(.leading, 8)
            .frame(minHeight: 54)
        }
        .shelfHighlight()
        .reveal(visible, after: delay + 0.04, x: -12, y: 4)
        .padding(.leading, 38)
        .overlay(alignment: .leading) {
            Branch(last: note.id == notes.last?.id, drawn: visible, delay: delay)
                .frame(width: 24).padding(.leading, 9)
        }
        .contentShape(Rectangle())
    }

    private func edit(_ note: LibraryDocument) {
        // Notes are stored at the library root. Leave this folder and the expanded book in place.
        model.importedID = nil
        model.selectedId = note.id
    }
}

private struct NoteSummary: View {
    let note: ShelfItem
    let store: DocumentStore
    @State private var paragraph: String?

    private var preview: String? {
        if !note.metadata.abstract.isEmpty { return note.metadata.abstract }
        guard let excerpt = note.metadata.excerpts.first else { return paragraph }
        return excerpt.comment.isEmpty ? excerpt.quote : excerpt.comment
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(note.title).font(.system(size: 15, weight: .medium)).lineLimit(2)
            if let preview {
                Text(preview).font(.system(size: 13)).foregroundStyle(LibraryPalette.muted).lineLimit(1)
            }
        }
        .task(id: note.document) {
            guard note.metadata.abstract.isEmpty, note.metadata.excerpts.isEmpty else { return }
            let result = await Task.detached(priority: .utility) { [store, id = note.id] in
                try? store.notePreview(id: id)
            }.value
            if !Task.isCancelled { paragraph = result }
        }
    }
}

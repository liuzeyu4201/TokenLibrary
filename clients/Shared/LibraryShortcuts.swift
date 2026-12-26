#if os(macOS)
import AppKit
import Combine
import PDFKit
import SwiftUI
import LibraryCore

// A single command definition drives the Mac menu bar, context menu and selection bar.
enum PDFCommand: String, CaseIterable {
    case highlight = "h", comment = "m", excerpt = "e", manage = "a", jump = "l", focus = "f"

    var title: String {
        switch self {
        case .highlight: "高亮"
        case .comment: "添加批注…"
        case .excerpt: "摘录到笔记…"
        case .manage: "管理批注…"
        case .jump: "前往页码"
        case .focus: "专注阅读"
        }
    }
    var symbol: String {
        switch self {
        case .highlight: "highlighter"
        case .comment: "text.bubble"
        case .excerpt: "text.quote"
        case .manage: "list.bullet.rectangle"
        case .jump: "number"
        case .focus: "arrow.up.left.and.arrow.down.right"
        }
    }
    var key: KeyEquivalent { KeyEquivalent(Character(rawValue)) }
    var modifiers: EventModifiers { self == .jump ? .command : [.command, .shift] }
    var help: String { title + "  " + (modifiers.contains(.shift) ? "⇧⌘" : "⌘") + rawValue.uppercased() }
}

struct PDFReaderActions {
    var canMark: Bool
    var focused: Bool
    var searching: Bool
    var removeMark: ((String) -> Void)? = nil
    var perform: (PDFCommand, PDFTextAnnotation?) -> Void

    func enabled(_ action: PDFCommand) -> Bool {
        canMark || (action != .highlight && action != .excerpt)
    }
    func title(_ action: PDFCommand) -> String {
        action == .focus && focused ? "退出专注阅读" : action.title
    }
}

struct ShelfActions {
    let peopleEnabled: Bool
    let navigate: (ShelfTab) -> Void
    let search: () -> Void
    let newFolder: () -> Void
    let newNote: () -> Void
}

private struct ActivePDFKey: FocusedValueKey { typealias Value = PDFReaderActions }
private struct ActiveShelfKey: FocusedValueKey { typealias Value = ShelfActions }
extension FocusedValues {
    var pdfReader: PDFReaderActions? {
        get { self[ActivePDFKey.self] }
        set { self[ActivePDFKey.self] = newValue }
    }
    var activeShelf: ShelfActions? {
        get { self[ActiveShelfKey.self] }
        set { self[ActiveShelfKey.self] = newValue }
    }
}

struct LibraryActionCommands: Commands {
    @FocusedValue(\.pdfReader) private var reader
    @FocusedValue(\.activeShelf) private var shelf

    var body: some Commands {
        CommandMenu("图书馆") {
            if let reader {
                ForEach(PDFCommand.allCases, id: \.self) { action in
                    if action == .jump { Divider() }
                    Button(reader.title(action), systemImage: action.symbol) { reader.perform(action, nil) }
                        .keyboardShortcut(action.key, modifiers: action.modifiers)
                        .disabled(!reader.enabled(action))
                }
            } else if let shelf {
                Button("搜索全馆", systemImage: "magnifyingglass", action: shelf.search).keyboardShortcut("k")
                Divider()
                Button("书架", systemImage: "books.vertical") { shelf.navigate(.books) }.keyboardShortcut("1")
                Button("文件夹", systemImage: "folder") { shelf.navigate(.folders) }.keyboardShortcut("2")
                Button("笔记", systemImage: "square.and.pencil") { shelf.navigate(.notes) }.keyboardShortcut("3")
                Button("找书", systemImage: "building.columns") { shelf.navigate(.discover) }.keyboardShortcut("4")
                if shelf.peopleEnabled { Button("人物", systemImage: "person.2") { shelf.navigate(.people) }.keyboardShortcut("5") }
                Divider()
                Button("新建笔记", systemImage: "square.and.pencil", action: shelf.newNote)
                    .keyboardShortcut("n", modifiers: [.command, .option])
                Button("新建文件夹…", systemImage: "folder.badge.plus", action: shelf.newFolder)
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            } else {
                Button("打开书库或 PDF 后可用") {}.disabled(true)
            }
        }
    }
}

private struct PDFSelectionBar: View {
    let canMark: Bool
    let activate: (PDFCommand) -> Void
    @State private var hovered: PDFCommand?

    var body: some View {
        HStack(spacing: 2) {
            if canMark { item(.highlight, "高亮") }
            item(.comment, "批注")
            if canMark { item(.excerpt, "摘录") }
        }
        .padding(4)
        .background(LibraryPalette.evergreen, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.18)))
        .shadow(color: .black.opacity(0.19), radius: 4, y: 2)
        .padding(6)
        .fixedSize()
    }

    private func item(_ command: PDFCommand, _ text: String) -> some View {
        Button { activate(command) } label: {
            HStack(spacing: 5) {
                Image(systemName: command.symbol)
                    .foregroundStyle(command == .highlight ? Color(red: 1, green: 0.88, blue: 0.53) : .white)
                Text(text)
            }
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 10).frame(height: 30)
            .foregroundStyle(.white)
            .background(.white.opacity(hovered == command ? 0.16 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).help(command.help)
        .onHover { hovered = $0 ? command : nil }
    }
}

final class PDFLayoutView: PDFView {
    var onLayout: (() -> Void)?
    weak var markPicker: PDFMarkPicker?
    var readerActions: PDFReaderActions? {
        didSet {
            if readerActions == nil || readerActions?.searching == true { dismissBar() }
            else if oldValue?.canMark != readerActions?.canMark { selectionChanged() }
        }
    }
    private var pendingBar: Task<Void, Never>?
    private(set) var selectionBar: NSView?
    private var signals: Set<AnyCancellable> = []
    private var scrollObservation: AnyCancellable?

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
        onLayout?()
        signals.removeAll()
        dismissBar()
        guard window != nil else { return }
        let center = NotificationCenter.default
        center.publisher(for: .PDFViewSelectionChanged, object: self)
            .sink { [weak self] _ in self?.selectionChanged() }.store(in: &signals)
        for name in [Notification.Name.PDFViewScaleChanged, .PDFViewPageChanged, NSView.frameDidChangeNotification] {
            center.publisher(for: name, object: self)
                .sink { [weak self] _ in self?.dismissBar() }.store(in: &signals)
        }
    }

    func dismissBar() {
        pendingBar?.cancel()
        pendingBar = nil
        selectionBar?.removeFromSuperview()
        selectionBar = nil
        scrollObservation = nil
    }

    private func selectionChanged() {
        dismissBar()
        guard currentSelection != nil, readerActions?.searching == false else { return }
        pendingBar = Task { @MainActor [weak self] in
            // Do not cover the pointer or intercept a drag across lines or pages.
            repeat {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            } while NSEvent.pressedMouseButtons & 1 != 0
            self?.presentBar()
        }
    }

    private func presentBar() {
        guard let actions = readerActions, !actions.searching, let selection = currentSelection,
              let page = selection.pages.last(where: { visiblePages.contains($0) }),
              !(selection.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let box = convert(selection.bounds(for: page), from: page).intersection(visibleRect)
        guard !box.isNull else { return }
        let bar = NSHostingView(rootView: PDFSelectionBar(canMark: actions.canMark) { [weak self] command in
            self?.invoke(command)
        })
        let size = bar.fittingSize
        let area = visibleRect.insetBy(dx: 3, dy: 3)
        guard area.width >= size.width else { return }
        let above = isFlipped ? box.minY - size.height : box.maxY
        let below = isFlipped ? box.maxY : box.minY - size.height
        guard let y = [above, below].first(where: { $0 >= area.minY && $0 + size.height <= area.maxY }) else { return }
        bar.frame = CGRect(x: min(max(area.minX, box.midX - size.width / 2), area.maxX - size.width),
                           y: y, width: size.width, height: size.height)
        selectionBar = bar
        addSubview(bar, positioned: .above, relativeTo: nil)
        if let clip = documentView?.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            scrollObservation = NotificationCenter.default.publisher(for: NSView.boundsDidChangeNotification, object: clip)
                .sink { [weak self] _ in self?.dismissBar() }
        }
    }

    private func invoke(_ action: PDFCommand, at anchor: PDFTextAnnotation? = nil) {
        guard let actions = readerActions, actions.enabled(action) else { return }
        dismissBar()
        markPicker?.dismiss()
        actions.perform(action, anchor)
    }

    override func keyDown(with event: NSEvent) {
        if let pick = markPicker?.pick, let remove = readerActions?.removeMark,
           window?.firstResponder === self,
           event.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty {
            switch event.keyCode {
            case 51, 117:
                if !event.isARepeat { remove(pick.id) }
                return
            case 53: markPicker?.dismiss(); return
            default: break
            }
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // A shifted key may arrive as "H" even though AppKit stores the menu equivalent as "h".
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard flags == [.command, .shift], let key = event.charactersIgnoringModifiers?.lowercased(),
              let command = PDFCommand(rawValue: key), command.modifiers.contains(.shift),
              let responder = window?.firstResponder as? NSView, !(responder is NSTextView),
              responder === self || responder.isDescendant(of: self),
              readerActions?.enabled(command) == true else { return super.performKeyEquivalent(with: event) }
        if !event.isARepeat { invoke(command) }
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let position = convert(event.locationInWindow, from: nil)
        let native = super.menu(for: event)
        guard let actions = readerActions, let document, let page = page(for: position, nearest: false) else { return native }
        dismissBar()
        let point = convert(position, to: page)
        // A click in the gap between two Chinese glyphs can have no character index.
        // Check the selected lines, without treating the whole paragraph box as selected.
        let selected = currentSelection?.selectionsByLine().contains { line in
            line.pages.contains(page) && line.bounds(for: page).insetBy(dx: -2, dy: -2).contains(point)
        } == true
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ action: PDFCommand, title: String? = nil, anchor: PDFTextAnnotation? = nil) {
            let item = PDFMenuItem(title: title ?? actions.title(action), action: #selector(choose(_:)), keyEquivalent: action.rawValue)
            item.target = self
            item.keyEquivalentModifierMask = action.modifiers.contains(.shift) ? [.command, .shift] : [.command]
            item.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil)
            item.command = action
            item.source = document
            item.anchor = anchor
            menu.addItem(item)
        }
        let ids = selected ? [] : markPicker?.hits(at: position) ?? []
        if selected {
            if actions.canMark { add(.highlight) }
            add(.comment)
            if actions.canMark { add(.excerpt) }
            if document.allowsCopying {
                let copy = menu.addItem(withTitle: "复制", action: #selector(copy(_:)), keyEquivalent: "c")
                copy.target = self
                copy.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            }
        } else if let picker = markPicker, let first = ids.first, actions.removeMark != nil {
            if picker.pick.map({ !ids.contains($0.id) }) ?? true { picker.select(ids) }
            let item = PDFMenuItem(title: "删除所选批注", action: #selector(choose(_:)), keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
            item.target = self
            item.source = document
            item.deletingID = picker.pick?.id ?? first
            menu.addItem(item)
        } else {
            markPicker?.dismiss()
            let anchor = PDFAnnotator.pointComment(on: page, in: document, at: point)
            add(.comment, title: "在此添加批注…", anchor: anchor)
        }
        menu.addItem(.separator())
        add(.manage)
        if !selected { add(.jump); add(.focus) }
        if let native, !native.items.isEmpty {
            menu.addItem(.separator())
            let tools = menu.addItem(withTitle: "系统工具", action: nil, keyEquivalent: "")
            tools.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil)
            tools.submenu = native
        }
        return menu
    }

    @objc private func choose(_ item: PDFMenuItem) {
        guard let source = item.source, document === source else { return }
        if let id = item.deletingID, markPicker?.pick?.id == id { readerActions?.removeMark?(id) }
        else if let command = item.command { invoke(command, at: item.anchor) }
    }
}

private final class PDFMenuItem: NSMenuItem {
    var deletingID: String?
    var command: PDFCommand?
    weak var source: PDFDocument?
    var anchor: PDFTextAnnotation?
}
#endif

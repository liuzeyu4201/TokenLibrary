import SwiftUI
import LibraryCore

private enum ReadingPaper: String, CaseIterable {
    case light = "素白", warm = "麦纸", sage = "青瓷", dark = "夜读"
    var paper: Color {
        switch self {
        case .light: .white
        case .warm: Color(red: 0.986, green: 0.964, blue: 0.907)
        case .sage: Color(red: 0.887, green: 0.933, blue: 0.887)
        case .dark: Color(red: 0.055, green: 0.093, blue: 0.17)
        }
    }
    var ink: Color {
        self == .dark ? Color(red: 0.84, green: 0.88, blue: 0.96) : Color(red: 0.10, green: 0.15, blue: 0.23)
    }
    var accent: Color {
        self == .dark ? Color(red: 0.64, green: 0.77, blue: 1) : LibraryPalette.evergreen
    }
}

private struct EPUBIllustration: View {
    let book: EPUBBook
    let path: String
    let alt: String
    @State private var picture: CGImage?
    @State private var missing = false

    var body: some View {
        Group {
            if let picture {
                Image(decorative: picture, scale: 1).resizable().scaledToFit()
                    .frame(maxHeight: 540).accessibilityLabel(alt.isEmpty ? "书中插图" : alt)
            } else if missing {
                Label(alt.isEmpty ? "插图不可用" : alt, systemImage: "photo").font(.callout)
            } else {
                ProgressView().frame(height: 96)
            }
        }.frame(maxWidth: .infinity)
            .task(id: path) {
                let result = try? await book.image(path, maxPixelSize: 1800)
                if !Task.isCancelled { picture = result; missing = result == nil }
            }
    }
}

struct EPUBReader: View {
    let document: LibraryDocument
    @ObservedObject var model: AppModel
    let store: DocumentStore
    #if os(macOS)
    var insertLink: ((ReadingLink) -> Void)?
    #endif
    @AppStorage("epub.paper") private var paper = ReadingPaper.light
    @AppStorage("epub.size") private var size = 20.0
    @AppStorage("epub.leading") private var leading = 0.64
    @AppStorage("epub.serif") private var serif = true
    @AppStorage("epub.measure") private var measure = 32.0
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var phase
    @State private var book: EPUBBook?
    @State private var fileHash = ""
    @State private var chapter: EPUBChapter?
    @State private var target: Target?
    @State private var block: Int?
    @State private var jump: Jump?
    private struct Jump: Equatable {
        let block: Int
        let anchor: UnitPoint
        let token = UUID()

        init(block: Int, in chapter: EPUBChapter, range: NSRange? = nil) {
            self.block = block
            if let range, chapter.blocks.indices.contains(block) {
                // A single block can span several screens at large type sizes.
                let length = max(1, chapter.blocks[block].text.utf16.count)
                let middle = CGFloat(range.location) + CGFloat(range.length) / 2
                anchor = UnitPoint(x: 0.5, y: middle / CGFloat(length))
            } else { anchor = .top }
        }
    }
    @State private var failure: String?
    @State private var pending: Save?
    @State private var previewingSource = false
    @State private var linkedMark: EPUBMark?
    @State private var showingContents = false
    @State private var settings = false
    @State private var filter = ""
    @State private var completed = false
    @State private var marks: [EPUBMark] = []
    @State private var showingMarks = false
    @State private var editing: MarkEditor?
    @State private var pendingMarkJump: EPUBMark?
    @State private var notice: String?
    #if os(macOS)
    @State private var selection: Selection?
    private struct Selection {
        weak var view: EPUBTextView?
        let range: NSRange
        let block: Int
    }
    #endif

    private struct MarkEditor: Identifiable {
        let mark: EPUBMark
        let isNew: Bool
        var id: String { mark.id }
    }

    private struct Target: Hashable {
        let section: Int
        var block = 0
        var fragment: String?
    }
    private struct Save: Equatable {
        let section: Int
        let location: EPUBLocation
    }
    private var section: Int { target?.section ?? 0 }
    private var count: Int { book?.sections.count ?? 0 }
    private var progress: Double {
        if completed { return 1 }
        guard count > 0, let chapter else { return 0 }
        let local = Double(block ?? 0) / Double(max(1, chapter.blocks.count))
        return min(1, max(0, (Double(section) + local) / Double(count)))
    }
    private var chapterTitle: String {
        guard let book, book.sections.indices.contains(section) else { return document.catalogTitle }
        return book.sections[section].title
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider().opacity(0.55)
            Group {
                if let failure {
                    ContentUnavailableView {
                        Label("无法打开这一节", systemImage: "book.closed")
                    } description: {
                        Text(failure)
                    } actions: {
                        if book != nil { Button("查看目录") { showingContents = true } }
                    }
                } else if let book, let chapter {
                    pages(book, chapter)
                        .id(target)
                        .transition(.opacity)
                } else { ProgressView("正在打开书页…") }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if let notice {
                    Text(notice).font(.callout).foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(LibraryPalette.evergreen, in: Capsule()).padding(12)
                        .allowsHitTesting(false)
                        .task(id: notice) {
                            do { try await Task.sleep(for: .seconds(2)) } catch { return }
                            self.notice = nil
                        }
                }
            }
            #if os(macOS)
            if let selection { selectionBar(selection) }
            else if count > 0 { footer }
            #else
            if count > 0 { footer }
            #endif
        }
        .foregroundStyle(paper.ink).tint(paper.accent)
        .background(paper.paper)
        .navigationTitle(document.catalogTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                PeopleHintButton(document: document) {
                    guard let chapter else { return chapterTitle }
                    let start = max(0,(block ?? 0) - 2)
                    return chapterTitle + " " + chapter.blocks.dropFirst(start).prefix(14).map(\.text).joined(separator: " ")
                }
            }
        }
        .task(id: model.epubRequest?.id) { await open() }
        .task(id: linkedMark?.id) {
            guard linkedMark != nil else { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            linkedMark = nil
        }
        .task(id: target) { if let target, let book { await load(target, from: book) } }
        .onChange(of: block) { _, _ in remember() }
        .task(id: pending) {
            guard pending != nil else { return }
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            save()
        }
        .onDisappear { save() }
        .onChange(of: phase) { _, phase in if phase != .active { save() } }
        .onChange(of: document.metadataJSON, initial: true) { _, _ in marks = document.epubMarks }
        .sheet(isPresented: $showingContents) { contents }
        .sheet(isPresented: $showingMarks) {
            EPUBMarkList(marks: marks, sections: book?.sections ?? [], fileHash: fileHash,
                         jump: jumpToMark, save: saveMark)
        }
        .sheet(item: $editing) { item in
            EPUBMarkEditor(mark: item.mark, isNew: item.isNew, save: saveMark)
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button { filter = ""; showingContents = true } label: {
                Image(systemName: "list.bullet").frame(width: 40, height: 40).contentShape(Rectangle())
            }.disabled(book == nil).accessibilityLabel("章节目录").help("章节目录")
            VStack(spacing: 2) {
                Text(chapterTitle).font(.callout.weight(.medium)).lineLimit(1)
                if count > 0 {
                    Text("第 \(section + 1) 节  /  \(count)").font(.caption2.monospacedDigit()).opacity(0.64)
                }
            }.frame(maxWidth: .infinity)
            Button {
                showingMarks = true
            } label: {
                Image(systemName: marks.isEmpty ? "text.bubble" : "text.bubble.fill")
                    .frame(width: 40, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel("高亮与批注").help("高亮与批注")
            .keyboardShortcut("a", modifiers: [.command, .shift])
            Button { settings.toggle() } label: {
                Image(systemName: "textformat.size").frame(width: 40, height: 40).contentShape(Rectangle())
            }.accessibilityLabel("排版与主题").help("排版与主题")
                .popover(isPresented: $settings) {
                    preferences
                        #if os(iOS)
                        .presentationCompactAdaptation(.sheet)
                        .presentationDetents([.medium, .large])
                        #endif
                }
        }.padding(.horizontal, 14).padding(.vertical, 6).buttonStyle(.plain)
    }

    private var preferences: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("阅读设置").font(.headline)
                Spacer()
                Button("完成") { settings = false }
            }
            HStack(spacing: 10) {
                ForEach(ReadingPaper.allCases, id: \.self) { p in
                    Button {
                        withAnimation(reduced ? nil : LibraryMotion.fade) { paper = p }
                    } label: {
                        Text(p.rawValue).font(.callout).foregroundStyle(p.ink)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(p.paper, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10)
                                .stroke(paper == p ? p.accent : Color.secondary.opacity(0.25), lineWidth: paper == p ? 2 : 1))
                    }.buttonStyle(.plain)
                }
            }
            Picker("字体", selection: $serif) {
                Text("宋体").tag(true)
                Text("黑体").tag(false)
            }.pickerStyle(.segmented)
            HStack {
                Text("字号")
                Spacer()
                Button { size = max(14, size - 1) } label: { Image(systemName: "minus").frame(width: 30, height: 24) }
                    .disabled(size <= 14).accessibilityLabel("减小字号")
                Text("\(Int(size))").monospacedDigit().frame(width: 32)
                Button { size = min(36, size + 1) } label: { Image(systemName: "plus").frame(width: 30, height: 24) }
                    .disabled(size >= 36).accessibilityLabel("增大字号")
            }
            HStack { Text("行距"); Slider(value: $leading, in: 0.2...1.2, step: 0.05).accessibilityLabel("行距") }
            HStack { Text("行宽"); Slider(value: $measure, in: 14...44, step: 1).accessibilityLabel("行宽") }
            Button("恢复默认排版") { size = 20; leading = 0.64; serif = true; measure = 32; paper = .light }
        }
        .foregroundStyle(.primary).tint(LibraryPalette.pine)
        .padding(24)
        #if os(macOS)
        .frame(width: 344)
        #endif
    }

    private func pages(_ book: EPUBBook, _ chapter: EPUBChapter) -> some View {
        let spacing = size * 0.85
        let path = book.sections[section].path
        let byBlock = Dictionary(grouping: marks.filter { $0.location.path == path && $0.fileHash == fileHash },
                                 by: \.location.block)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: size * 0.85) {
                    ForEach(chapter.blocks.indices, id: \.self) { i in
                        let part = chapter.blocks[i]
                        Group {
                            if let image = part.image {
                                EPUBIllustration(book: book, path: image, alt: part.text)
                            } else {
                                paragraph(part, block: i, chapter: chapter, path: path, marks: byBlock[i] ?? [])
                            }
                        }
                        // Keep the paragraph crossing the top reading margin, even on
                        // macOS where a trackpad or scrollbar can bypass scrollPosition.
                        .onGeometryChange(for: Bool.self) { geometry in
                            let frame = geometry.frame(in: .scrollView)
                            return frame.minY <= 36 && frame.maxY + spacing > 36
                        } action: { atTop in
                            if atTop { block = i }
                        }
                        .id(i)
                    }
                }
                .frame(maxWidth: measure * size, alignment: .leading)
                .padding(.horizontal, 24).padding(.vertical, 34)
                .frame(maxWidth: .infinity)
            }
            #if os(macOS)
            .preference(key: ReadingLinkKey.self, value: currentLink(chapter, path: path))
            #endif
            .onChange(of: jump, initial: true) { _, new in
                if let new { proxy.scrollTo(new.block, anchor: new.anchor) }
            }
            .onChange(of: [size, leading, measure, serif ? 1 : 0]) { _, _ in
                if let block { proxy.scrollTo(block, anchor: .top) }
            }
        }
    }

    private func paragraph(_ part: EPUBBlock, block: Int, chapter: EPUBChapter, path: String, marks: [EPUBMark]) -> some View {
        let heading = part.style == .heading || part.style == .subtitle
        let multiplier = part.style == .heading ? 1.45 : part.style == .subtitle ? 1.16 : 1.0
        let ranges = marks.compactMap { mark in
            mark.range(fileHash: fileHash, path: path, chapter: chapter).map { (mark, $0) }
        }
        var paragraph = EPUBText(text: part.text, size: size * multiplier, spacing: size * leading,
                                 heading: heading, serif: serif, ink: paper.ink, night: paper == .dark,
                                 marks: ranges) { action, range in
            guard let mark = EPUBMark(fileHash: fileHash, path: path, block: block, chapter: chapter, selection: range) else { return }
            handle(action, mark: mark)
        } openMark: { id in
            if let mark = self.marks.first(where: { $0.id == id }) {
                editing = MarkEditor(mark: mark, isNew: false)
            }
        }
        if let linkedMark, linkedMark.location.block == block {
            paragraph.linkedRange = linkedMark.range(fileHash: fileHash, path: path, chapter: chapter)
        }
        #if os(macOS)
        paragraph.selectionChanged = { view, range in
            if range.length > 0, view.window != nil, book?.sections[section].path == path {
                selection = Selection(view: view, range: range, block: block)
            } else if selection?.view === view { selection = nil }
        }
        #endif
        return paragraph
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, heading ? size * 0.5 : 0)
            .padding(.leading, part.style == .quote ? 20 : 0)
            .overlay(alignment: .leading) {
                if part.style == .quote { Capsule().fill(paper.accent.opacity(0.5)).frame(width: 3) }
            }
            .accessibilityAddTraits(heading ? .isHeader : [])
    }

    #if os(macOS)
    private func currentLink(_ chapter: EPUBChapter, path: String) -> ReadingLink? {
        guard let index = selection?.block ?? block, chapter.blocks.indices.contains(index) else { return nil }
        let range = selection?.range ?? NSRange(location: 0, length: chapter.blocks[index].text.utf16.count)
        guard let mark = EPUBMark(fileHash: fileHash, path: path, block: index, chapter: chapter, selection: range) else { return nil }
        return ReadingLink(bookID: document.id, title: chapterTitle, section: section, mark: mark)
    }

    private func selectionBar(_ selected: Selection) -> some View {
        HStack(spacing: 14) {
            ForEach(EPUBTextAction.allCases, id: \.self) { action in
                Button {
                    selection = nil
                    selected.view?.performAction(action, range: selected.range)
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Label(action.title, systemImage: action.icon).fixedSize()
                        Image(systemName: action.icon).accessibilityLabel(action.title)
                    }.frame(minHeight: 32).contentShape(Rectangle())
                }
                .help(action.title)
                .keyboardShortcut(action == .highlight ? "h" : action == .comment ? "m" : action == .link ? "l" : "e", modifiers: [.command, .shift])
            }
            Divider().frame(height: 16)
            Button {
                selected.view?.setSelectedRange(NSRange(location: 0, length: 0))
                selection = nil
            } label: { Image(systemName: "xmark").frame(width: 24, height: 24) }
                .keyboardShortcut(.cancelAction).accessibilityLabel("取消选择")
        }
        .buttonStyle(.borderless).controlSize(.large).frame(maxWidth: .infinity, minHeight: 48)
        .background(paper.accent.opacity(0.07))
    }
    #endif

    private var footer: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                Rectangle().fill(paper.ink.opacity(0.10))
                    .overlay(alignment: .leading) {
                        Capsule().fill(paper.accent).frame(width: geometry.size.width * progress)
                    }
            }
            .frame(height: 2)
            .animation(reduced ? nil : LibraryMotion.touch, value: progress)
            .accessibilityHidden(true)
            HStack {
                Button { go(section - 1) } label: { Label("上一节", systemImage: "chevron.left") }
                    .disabled(section == 0).keyboardShortcut(.leftArrow, modifiers: .command)
                Spacer()
                Text(progress.formatted(.percent.precision(.fractionLength(0))))
                    .font(.caption.monospacedDigit()).opacity(0.72)
                Spacer()
                if section + 1 < count {
                    Button { go(section + 1) } label: {
                        HStack { Text("下一节"); Image(systemName: "chevron.right") }
                    }.keyboardShortcut(.rightArrow, modifiers: .command)
                } else {
                    Button { finish() } label: {
                        Label(completed ? "已读完" : "标为已读", systemImage: completed ? "checkmark.circle.fill" : "checkmark.circle")
                    }.disabled(completed || chapter == nil)
                }
            }.buttonStyle(.plain).padding(.horizontal, 22).frame(minHeight: 46)
        }
    }

    private var contents: some View {
        NavigationStack {
            List {
                if let book {
                    ForEach(book.contents.indices, id: \.self) { i in
                        let item = book.contents[i]
                        if filter.isEmpty || item.title.localizedStandardContains(filter) {
                            Button {
                                showingContents = false
                                go(item.section, fragment: item.fragment)
                            } label: {
                                HStack(spacing: 12) {
                                    Text("\(item.section + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    Text(item.title).lineLimit(2)
                                    Spacer()
                                    if item.section == section { Image(systemName: "book.fill").foregroundStyle(LibraryPalette.pine) }
                                }.frame(minHeight: 32).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            .searchable(text: $filter, prompt: "查找章节")
            .navigationTitle("目录")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showingContents = false } } }
        }
        .foregroundStyle(.primary)
        #if os(macOS)
        .frame(minWidth: 410, minHeight: 480)
        #endif
    }

    private func open() async {
        let request = model.epubRequest
        if let book {
            if let request { _ = await follow(request, in: book, initial: false) }
            return
        }
        do {
            guard let path = document.originalPath else { throw TransferError.missingFile }
            let (volume, hash) = try await Task.detached(priority: .userInitiated) {
                let data = try EPUBBook.read(URL(fileURLWithPath: path))
                return (try EPUBBook(data: data), BlobIntegrity.sha256(data))
            }.value
            try Task.checkCancellation()
            if let expected = document.catalog.originalFileHash, expected != hash { throw TransferError.hashMismatch }
            fileHash = hash
            completed = document.catalog.readingStatus == .finished
            if let request, await follow(request, in: volume, initial: true) { return }
            try Task.checkCancellation()
            let last = document.catalog.readingPositions.filter { $0.fileHash == hash && $0.epub != nil }
                .max { $0.updatedAt < $1.updatedAt }
            let index = last.flatMap { position in
                volume.sections.firstIndex { $0.path == position.epub?.path }
            } ?? 0
            book = volume
            target = Target(section: index, block: last?.epub?.block ?? 0)
        } catch is CancellationError {} catch { failure = error.localizedDescription }
    }

    private func follow(_ request: EPUBSourceRequest, in volume: EPUBBook, initial: Bool) async -> Bool {
        guard request.sourceID == document.id else { return false }
        do {
            let index: Int
            switch request.target {
            case .passage(let ref):
                guard ref.fileHash == fileHash, volume.sections.indices.contains(ref.section) else { throw TransferError.hashMismatch }
                index = ref.section
            case .excerpt(let excerpt):
                guard excerpt.fileHash == fileHash, let i = volume.sections.firstIndex(where: { $0.path == excerpt.epub?.path })
                else { throw TransferError.hashMismatch }
                index = i
            }
            let path = volume.sections[index].path
            let data = try await volume.chapter(index)
            try Task.checkCancellation()
            let mark: EPUBMark?
            switch request.target {
            case .passage(let ref):
                mark = ref.resolve(hash: fileHash, path: path, chapter: data)
            case .excerpt(let excerpt):
                guard let location = excerpt.epub, data.blocks.count == location.blockCount,
                      data.blocks.indices.contains(location.block),
                      let range = location.range(of: excerpt.quote, in: data.blocks[location.block].text) else { throw TransferError.hashMismatch }
                mark = EPUBMark(fileHash: fileHash, path: path, block: location.block, chapter: data, selection: range)
            }
            guard let mark else { throw TransferError.hashMismatch }
            linkedMark = mark
            if initial {
                previewingSource = true
                book = volume
                pendingMarkJump = mark
                target = Target(section: index, block: mark.location.block)
            } else { go(index, mark: mark) }
            return true
        } catch is CancellationError { return false }
        catch {
            notice = "无法核对原文位置，链接仍保留在笔记中"
            return false
        }
    }

    private func go(_ index: Int, fragment: String? = nil, mark: EPUBMark? = nil) {
        guard let book, book.sections.indices.contains(index) else { return }
        #if os(macOS)
        selection = nil
        #endif
        if index == section, let chapter {
            if let mark {
                guard let range = mark.range(fileHash: fileHash, path: book.sections[index].path, chapter: chapter) else {
                    notice = "原文位置已变化，批注仍保留在列表中"
                    return
                }
                jump = Jump(block: mark.location.block, in: chapter, range: range)
            } else {
                jump = Jump(block: min(fragment.flatMap { chapter.anchors[$0] } ?? 0, chapter.blocks.count - 1), in: chapter)
            }
            return
        }
        pendingMarkJump = mark
        save()
        chapter = nil
        failure = nil
        block = nil
        target = Target(section: index, fragment: fragment)
    }

    private func load(_ destination: Target, from volume: EPUBBook) async {
        do {
            let data = try await volume.chapter(destination.section)
            try Task.checkCancellation()
            guard target == destination else { return }
            var selectionRange: NSRange?
            var offset = destination.fragment.flatMap { data.anchors[$0] } ?? destination.block
            if let mark = pendingMarkJump {
                pendingMarkJump = nil
                if let range = mark.range(fileHash: fileHash, path: volume.sections[destination.section].path, chapter: data) {
                    offset = mark.location.block
                    selectionRange = range
                } else { notice = "原文位置已变化，批注仍保留在列表中" }
            }
            let initial = min(max(0, offset), data.blocks.count - 1)
            block = initial
            jump = initial == 0 && selectionRange == nil ? nil : Jump(block: initial, in: data, range: selectionRange)
            withAnimation(reduced ? nil : LibraryMotion.fade) { chapter = data }
            remember()
        } catch is CancellationError {} catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func remember() {
        guard let chapter, let block, chapter.blocks.indices.contains(block),
              let book, book.sections.indices.contains(section) else { return }
        pending = Save(section: section, location: EPUBLocation(path: book.sections[section].path,
                       block: block, blockCount: chapter.blocks.count))
    }

    private func finish() {
        save()
        do {
            guard let current = try store.loadDocument(id: document.id), current.originalBlobID == document.originalBlobID,
                  current.state == "active" else { return }
            _ = try store.updateCatalog(id: current.id) { $0.readingStatus = .finished; $0.wantToRead = nil }
            completed = true
            if store === model.store { model.reload(); model.requestSync() }
        } catch { if store === model.store { model.reportLocal("标为已读", error: error) } }
    }

    private func handle(_ action: EPUBTextAction, mark: EPUBMark) {
        #if os(macOS)
        selection = nil
        #endif
        guard let book, let chapter, book.sections.indices.contains(section), store === model.store,
              mark.range(fileHash: fileHash, path: book.sections[section].path, chapter: chapter) != nil else { return }
        let existing = marks.last { $0.fileHash == fileHash && $0.location == mark.location && $0.quote == mark.quote }
        switch action {
        case .highlight:
            guard existing == nil else { notice = "这段文字已高亮"; return }
            do { try saveMark(nil, mark) }
            catch { model.reportLocal("保存高亮", error: error) }
        case .comment:
            editing = MarkEditor(mark: existing ?? mark, isNew: existing == nil)
        #if os(macOS)
        case .link:
            if let link = ReadingLink(bookID: document.id, title: chapterTitle, section: section, mark: mark) { insertLink?(link) }
        #endif
        case .excerpt:
            do {
                let note = try store.createCatalogNote(sourceID: document.id, quote: mark.quote, fileHash: fileHash,
                                                       insideBook: true, epub: mark.location)
                model.catalogChanged()
                model.openDocument(note)
            } catch { model.reportLocal("保存摘录", error: error) }
        }
    }

    private func saveMark(_ old: EPUBMark?, _ new: EPUBMark?) throws {
        guard store === model.store, let blob = document.originalBlobID else { throw CatalogError.notFound }
        if let new, new.fileHash != fileHash { throw TransferError.hashMismatch }
        try store.changeEPUBMark(id: document.id, blobID: blob, from: old, to: new)
        model.catalogChanged()
        if let updated = model.documents.first(where: { $0.id == document.id }) { marks = updated.epubMarks }
        notice = new.map { $0.comment.isEmpty ? "已保存高亮" : "已保存批注" } ?? "已删除标记"
    }

    private func jumpToMark(_ mark: EPUBMark) {
        showingMarks = false
        guard mark.fileHash == fileHash, let index = book?.sections.firstIndex(where: { $0.path == mark.location.path }) else {
            notice = "原件已变化，批注仍保留在列表中"
            return
        }
        go(index, mark: mark)
    }

    private func save() {
        guard !previewingSource, let write = pending, let blob = document.originalBlobID, !fileHash.isEmpty else { return }
        pending = nil
        do {
            try store.recordEPUBPosition(id: document.id, deviceID: model.deviceId, blobID: blob,
                fileHash: fileHash, section: write.section, sectionCount: count, location: write.location)
            if store === model.store { model.reload(); model.requestSync() }
        } catch { if store === model.store { model.reportLocal("保存 EPUB 阅读进度", error: error) } }
    }
}

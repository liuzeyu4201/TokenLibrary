import SwiftUI
import PDFKit
import LibraryCore

enum PDFReadingMode: String, Codable, CaseIterable, Identifiable {
    case comfortable, width, page, spread
    var id: Self { self }
    var title: String {
        switch self {
        case .comfortable: "舒适阅读"
        case .width: "适合宽度"
        case .page: "适合整页"
        case .spread: "双页阅读"
        }
    }
    var icon: String {
        switch self {
        case .comfortable: "text.alignleft"
        case .width: "arrow.left.and.right"
        case .page: "rectangle.portrait"
        case .spread: "book"
        }
    }
    var display: PDFDisplayMode {
        switch self {
        case .comfortable, .width: .singlePageContinuous
        case .page: .singlePage
        case .spread: .twoUp
        }
    }
    func leadingPage(_ index: Int) -> Int { self == .spread ? index - index % 2 : index }
    var stride: Int { self == .spread ? 2 : 1 }
}

struct PDFZoomSetting: Codable, Equatable {
    var mode: PDFReadingMode = .comfortable
    var manual: CGFloat?
    static let range: ClosedRange<CGFloat> = 0.1...6
    static let readingWidth: CGFloat = 720
    static let stops: [CGFloat] = [0.1, 0.15, 0.2, 0.25, 0.33, 0.4, 0.5, 0.6, 0.67, 0.75,
                                  0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4, 5, 6]
    static func clamp(_ scale: CGFloat) -> CGFloat {
        scale.isFinite ? min(range.upperBound, max(range.lowerBound, scale)) : 1
    }
    static func stepped(from scale: CGFloat, increase: Bool) -> CGFloat {
        if increase { return stops.first { $0 > scale + 0.005 } ?? range.upperBound }
        return stops.last { $0 < scale - 0.005 } ?? range.lowerBound
    }
    // PDFKit supplies the document fit, including rotated pages, gutters and the second page.
    func scale(fit: CGFloat, pageWidth: CGFloat) -> CGFloat {
        if let manual { return Self.clamp(manual) }
        guard fit.isFinite, fit > 0 else { return 1 }
        if mode == .comfortable, pageWidth > 0 {
            return Self.clamp(min(fit, Self.readingWidth / pageWidth))
        }
        return Self.clamp(fit)
    }
    static func storageKey(workspace: URL, documentID: String, version: String) -> String {
        // iOS may move the entire application container between launches.
        let key = [workspace.lastPathComponent, documentID, version].joined(separator: "\n")
        return "pdf.viewport.v1." + BlobIntegrity.sha256(Data(key.utf8))
    }
}

@MainActor final class PDFViewHandle: ObservableObject {
    weak var view: PDFView?
    @Published private(set) var setting = PDFZoomSetting()
    @Published private(set) var scale: CGFloat = 1
    private(set) var adjusting = false
    private var defaults: UserDefaults?
    private var key: String?
    private var viewport = CGSize.zero
    private var resizePending = false
    private weak var spreadFocus: PDFPage?
    var percent: Int { Int((scale * 100).rounded()) }
    var mode: PDFReadingMode { setting.mode }

    func prepare(defaults: UserDefaults, key: String) {
        self.defaults = defaults
        self.key = key
        viewport = .zero
        spreadFocus = nil
        let saved = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(PDFZoomSetting.self, from: $0) }
        setting = saved ?? PDFZoomSetting()
        if let manual = setting.manual { setting.manual = PDFZoomSetting.clamp(manual) }
        scale = setting.manual ?? 1
    }

    private func save() {
        guard let defaults, let key, let data = try? JSONEncoder().encode(setting) else { return }
        defaults.set(data, forKey: key)
    }

    func choose(_ mode: PDFReadingMode) {
        setting = PDFZoomSetting(mode: mode)
        apply()
        save()
    }

    func step(increase: Bool) {
        setScale(PDFZoomSetting.stepped(from: scale, increase: increase))
    }

    func setScale(_ value: CGFloat) {
        guard value.isFinite else { return }
        setting.manual = PDFZoomSetting.clamp(value)
        apply()
        save()
    }

    // Called after PDFKit has a real viewport, never during SwiftUI's update pass.
    func install(page: PDFPage) {
        apply(initial: page)
    }

    // PDFKit reports the left page of a spread even when a search hit or
    // explicit page number led us to the right page. Keep that page on return.
    func focus(_ page: PDFPage) {
        if mode == .spread { spreadFocus = page }
    }

    func readingPage(in view: PDFView) -> PDFPage? {
        if view.displayMode == .twoUp, let spreadFocus, view.visiblePages.contains(spreadFocus) {
            return spreadFocus
        }
        return view.currentPage
    }

    func resized(_ pdf: PDFView) {
        guard pdf === view, pdf.document != nil, pdf.bounds.size != viewport, !resizePending else { return }
        resizePending = true
        DispatchQueue.main.async { [weak self, weak pdf] in
            guard let self else { return }
            self.resizePending = false
            guard let pdf, self.view === pdf, pdf.bounds.size != self.viewport, self.viewport != .zero else { return }
            self.apply()
        }
    }

    func nativeScaleChanged(_ pdf: PDFView) {
        guard !adjusting, view === pdf, pdf.document != nil, viewport == pdf.bounds.size else { return }
        let value = pdf.scaleFactor
        guard value.isFinite, PDFZoomSetting.range.contains(value), abs(value - scale) > 0.0001 else { return }
        // Pinching changes the setting without applying a second zoom to PDFKit.
        scale = value
        setting.manual = value
        save()
    }

    func refitPage() {
        if setting.manual == nil && (mode == .page || mode == .spread) { apply() }
    }

    private func apply(initial: PDFPage? = nil) {
        guard let view, let page = initial ?? readingPage(in: view), let document = view.document,
              view.bounds.width > 0, view.bounds.height > 0, !adjusting else { return }
        adjusting = true
        defer { adjusting = false }
        viewport = view.bounds.size
        let changedLayout = view.displayMode != mode.display
        spreadFocus = mode == .spread ? page : nil
        if changedLayout { view.displayMode = mode.display }
        if changedLayout || initial != nil {
            view.autoScales = false
            view.minScaleFactor = PDFZoomSetting.range.lowerBound
            view.maxScaleFactor = PDFZoomSetting.range.upperBound
            view.layoutDocumentView()
            view.go(to: page)
        }
        // Use the actual rendered width at 100%, including PDF rotation and platform units.
        let rect = view.convert(page.bounds(for: view.displayBox), from: page)
        let width = rect.width / max(view.scaleFactor, 0.001)
        let target = setting.scale(fit: view.scaleFactorForSizeToFit, pageWidth: width)
        if abs(view.scaleFactor - target) > 0.0001 {
            #if os(macOS)
            let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            let anchor = view.convert(center, to: page)
            #endif
            view.scaleFactor = target
            #if os(macOS)
            // Keep the same line in the middle of a continuous page during button/slider zoom.
            if initial == nil, !changedLayout, view.displayMode == .singlePageContinuous,
               let scroll = view.documentView?.enclosingScrollView {
                let clip = scroll.contentView
                let now = clip.convert(view.convert(anchor, from: page), from: view)
                let old = clip.convert(center, from: view)
                let bounds = clip.bounds.offsetBy(dx: now.x - old.x, dy: now.y - old.y)
                clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                scroll.reflectScrolledClipView(clip)
            }
            #endif
        }
        if initial != nil || changedLayout {
            view.go(to: page)
        }
        if let current = view.currentPage, document.index(for: current) != mode.leadingPage(document.index(for: page)),
           !view.visiblePages.contains(page) {
            view.go(to: page)
        }
        if scale != view.scaleFactor { scale = view.scaleFactor }
    }
}

struct ReaderIconButton: View {
    let icon: String
    let title: String
    var selected = false
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(selected ? LibraryPalette.pine : LibraryPalette.ink)
                #if os(iOS)
                .frame(width: 36, height: 42)
                #else
                .frame(width: 30, height: 30)
                #endif
                .background(selected || hovered ? LibraryPalette.selected : Color.clear, in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title).accessibilityLabel(title)
        .onHover { hovered = $0 }
    }
}

struct PDFZoomTools: View {
    @ObservedObject var handle: PDFViewHandle
    @State private var presented = false
    @State private var input = ""
    @FocusState private var editing: Bool

    var body: some View {
        HStack(spacing: 0) {
            ReaderIconButton(icon: "minus", title: "缩小") { handle.step(increase: false) }
                .disabled(handle.scale <= PDFZoomSetting.range.lowerBound)
                .keyboardShortcut("-", modifiers: .command)
            Button { input = String(handle.percent); presented.toggle() } label: {
                HStack(spacing: 4) {
                    Text("\(handle.percent)%")
                        .font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit()
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                }
                .foregroundStyle(LibraryPalette.pine)
                .frame(width: 59, height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("缩放与阅读方式")
            .accessibilityValue("\(handle.percent)%").help("缩放与阅读方式")
            .popover(isPresented: $presented) { zoomPanel.presentationCompactAdaptation(.popover) }
            ReaderIconButton(icon: "plus", title: "放大") { handle.step(increase: true) }
                .disabled(handle.scale >= PDFZoomSetting.range.upperBound)
                .keyboardShortcut("=", modifiers: .command)
        }
        .fixedSize()
        .background(LibraryPalette.panel, in: Capsule())
        .overlay(Capsule().strokeBorder(LibraryPalette.ink.opacity(0.07)))
    }

    private var zoomPanel: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("缩放").font(.headline)
                Spacer()
                TextField("比例", text: $input)
                    .multilineTextAlignment(.center).frame(width: 56)
                    .textFieldStyle(.roundedBorder)
                    .focused($editing)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                    .onSubmit(applyInput)
                Text("%").foregroundStyle(LibraryPalette.muted)
                Button("应用", action: applyInput)
                    .disabled(!validInput)
            }
            Slider(value: Binding(get: { log2(Double(handle.scale)) }, set: { value in
                editing = false
                handle.setScale(CGFloat((exp2(value) * 100).rounded() / 100))
                input = String(handle.percent)
            }), in: log2(0.1)...log2(6)).tint(LibraryPalette.pine)
                .accessibilityLabel("缩放比例").accessibilityValue("\(handle.percent)%")
            HStack(spacing: 6) {
                ForEach([75, 100, 125, 150, 200], id: \.self) { value in
                    Button {
                        handle.setScale(CGFloat(value) / 100)
                        presented = false
                    } label: {
                        Text("\(value)%").font(.caption.monospacedDigit())
                            .frame(maxWidth: .infinity, minHeight: 30)
                            .background(handle.percent == value ? LibraryPalette.selected : LibraryPalette.panel,
                                        in: RoundedRectangle(cornerRadius: 7))
                    }.buttonStyle(.plain)
                }
            }
            Divider()
            Text("阅读方式").font(.headline)
            ForEach(PDFReadingMode.allCases) { mode in
                Button {
                    handle.choose(mode)
                    presented = false
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: mode.icon).frame(width: 20)
                        Text(mode.title)
                        Spacer()
                        if handle.mode == mode && handle.setting.manual == nil {
                            Image(systemName: "checkmark").foregroundStyle(LibraryPalette.pine)
                        }
                    }
                    .frame(minHeight: 25).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            #if os(macOS)
            Text("⌘0  舒适阅读      ⌘1  实际大小").font(.caption).foregroundStyle(LibraryPalette.muted)
            #endif
        }
        .padding(18).frame(width: 286).foregroundStyle(LibraryPalette.ink).background(LibraryPalette.paper)
        .onChange(of: handle.percent) { _, value in if !editing { input = String(value) } }
    }

    private var validInput: Bool {
        guard let n = Int(input) else { return false }
        return (10...600).contains(n)
    }

    private func applyInput() {
        guard validInput, let n = Int(input) else { return }
        handle.setScale(CGFloat(n) / 100)
        presented = false
    }
}

struct PDFModePicker: View {
    @ObservedObject var handle: PDFViewHandle
    @Namespace private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: 2) {
            ForEach(PDFReadingMode.allCases) { mode in
                let active = handle.mode == mode && handle.setting.manual == nil
                Button { handle.choose(mode) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: mode.icon).frame(width: 16)
                        Text(mode.title)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10).frame(height: 30)
                    .foregroundStyle(active ? LibraryPalette.pine : LibraryPalette.muted)
                    .background {
                        if active {
                            Capsule().fill(LibraryPalette.selected)
                                .matchedGeometryEffect(id: "reader-mode", in: selection)
                        }
                    }
                    .contentShape(Capsule())
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .fixedSize()
        .animation(reduceMotion ? nil : LibraryMotion.touch, value: handle.setting.manual == nil ? handle.mode : nil)
    }
}

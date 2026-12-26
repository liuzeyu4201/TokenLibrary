import SwiftUI
import Combine
import PDFKit
import LibraryCore

enum PDFMarkEdit {
    /// A PDF selection can produce one rectangle per line. Repeating the gesture
    /// should not double the opacity or replace a previously edited highlight.
    static func additions(_ records: [PDFTextAnnotation], to current: [PDFTextAnnotation], blob: String?)
        -> (insert: [PDFTextAnnotation], existing: String?) {
        let byPage = Dictionary(grouping: current.filter { !$0.needsPlacementReview(for: blob) }, by: \.pageIndex)
        var insert: [PDFTextAnnotation] = []
        var existing: String?
        for record in records {
            if let match = byPage[record.pageIndex]?.first(where: { old in
                old.type == record.type && (record.type == "highlight" || old.text == record.text)
                    && abs(old.x - record.x) < 0.5 && abs(old.y - record.y) < 0.5
                    && abs(old.width - record.width) < 0.5 && abs(old.height - record.height) < 0.5
            }) {
                if existing == nil { existing = match.id }
            } else {
                insert.append(record)
            }
        }
        if insert.count > 1 && insert.allSatisfy({ $0.type == "highlight" && $0.highlightGroup == nil }) {
            let group = UUID()
            for i in insert.indices { insert[i].highlightGroup = group }
        }
        return (insert, existing)
    }

    static func selected(_ id: String, in records: [PDFTextAnnotation], blob: String?) -> [PDFTextAnnotation] {
        guard let mark = records.first(where: { $0.id == id }), !mark.needsPlacementReview(for: blob) else { return [] }
        guard mark.type == "highlight", let group = mark.highlightGroup else { return [mark] }
        return records.filter {
            $0.type == "highlight" && $0.highlightGroup == group && $0.pdfBlobId == mark.pdfBlobId
                && !$0.needsPlacementReview(for: blob)
        }
    }
}

@MainActor
final class PDFMarkPicker: NSObject, ObservableObject {
    struct Pick {
        let document: ObjectIdentifier
        let ids: [String]
        var index = 0
        var id: String { ids[index] }
    }
    @Published private(set) var pick: Pick?
    private weak var view: PDFView?
    private var observations = Set<AnyCancellable>()

    func attach(to view: PDFView) {
        self.view = view
        #if os(macOS)
        let tap = NSClickGestureRecognizer(target: self, action: #selector(pressed(_:)))
        tap.delaysPrimaryMouseButtonEvents = true
        tap.delegate = self
        #else
        let tap = UITapGestureRecognizer(target: self, action: #selector(pressed(_:)))
        tap.delegate = self
        #endif
        view.addGestureRecognizer(tap)
    }

    func dismiss() {
        observations.removeAll()
        if pick != nil { pick = nil }
    }

    func next() {
        guard var value = pick else { return }
        value.index = (value.index + 1) % value.ids.count
        pick = value
    }

    func hits(at location: CGPoint) -> [String] {
        guard let view, let page = view.page(for: location, nearest: false) else { return [] }
        var direct: [String] = [], icons: [String] = []
        for annotation in page.annotations.reversed() {
            guard let id = PDFExport.managedID(of: annotation) else { continue }
            let rect = view.convert(annotation.bounds, from: page)
            if rect.insetBy(dx: -2, dy: -2).contains(location) {
                direct.append(id)
            }
            #if os(macOS)
            // PDFKit displays a note glyph just beyond the upper right corner of a highlight.
            if annotation.type == "Highlight", !(annotation.contents ?? "").isEmpty {
                let side = min(36, max(15, 16 * view.scaleFactor))
                let glyph = CGRect(x: rect.maxX, y: view.isFlipped ? rect.minY - side : rect.maxY,
                                   width: side, height: side)
                if glyph.contains(location) { icons.append(id) }
            }
            #endif
        }
        return direct + icons.filter { !direct.contains($0) }
    }

    func select(_ ids: [String]) {
        guard let view, let document = view.document, !ids.isEmpty else { dismiss(); return }
        observations.removeAll()
        view.clearSelection()
        #if os(macOS)
        (view as? PDFLayoutView)?.dismissBar()
        view.window?.makeFirstResponder(view)
        #endif
        pick = Pick(document: ObjectIdentifier(document), ids: ids)
        for name in [Notification.Name.PDFViewSelectionChanged, .PDFViewScaleChanged, .PDFViewPageChanged, .PDFViewDocumentChanged] {
            NotificationCenter.default.publisher(for: name, object: view)
                .receive(on: RunLoop.main).sink { [weak self] _ in self?.dismiss() }.store(in: &observations)
        }
        #if os(macOS)
        if let clip = view.documentView?.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            let initial = clip.bounds
            NotificationCenter.default.publisher(for: NSView.boundsDidChangeNotification, object: clip)
                .filter { [weak clip] _ in clip?.bounds != initial }
                .receive(on: RunLoop.main).sink { [weak self] _ in self?.dismiss() }.store(in: &observations)
        }
        #else
        if let scroll = view.documentView?.superview as? UIScrollView {
            scroll.publisher(for: \.bounds, options: [.new]).removeDuplicates()
                .receive(on: RunLoop.main).sink { [weak self] _ in self?.dismiss() }.store(in: &observations)
        }
        #endif
    }

    func box(for record: PDFTextAnnotation) -> CGRect? {
        guard let view, let doc = view.document, ObjectIdentifier(doc) == pick?.document,
              let page = view.visiblePages.first(where: { doc.index(for: $0) == record.pageIndex }) else { return nil }
        let bounds = CGRect(x: record.x, y: record.y, width: record.width, height: record.height)
        var rect = view.convert(PDFExport.clampedBounds(bounds, on: page), from: page).intersection(view.bounds)
        guard !rect.isNull else { return nil }
        #if os(macOS)
        if !view.isFlipped { rect.origin.y = view.bounds.maxY - rect.maxY }
        #endif
        return rect
    }
}

#if os(macOS)
extension PDFMarkPicker: NSGestureRecognizerDelegate {
    // Only plain clicks on managed marks reach this recognizer. Give them priority
    // over PDFKit's own note popover. A drag still falls through to text selection.
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: NSGestureRecognizer) -> Bool {
        true
    }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        guard let view, event.type == .leftMouseDown, event.clickCount == 1,
              event.modifierFlags.intersection([.shift, .control, .command, .option]).isEmpty else { return false }
        let location = view.convert(event.locationInWindow, from: nil)
        if let bar = (view as? PDFLayoutView)?.selectionBar, bar.frame.contains(location) { return false }
        if hits(at: location).isEmpty { dismiss(); return false }
        return true
    }
    @objc private func pressed(_ tap: NSClickGestureRecognizer) {
        select(hits(at: tap.location(in: view)))
    }
}
#else
extension PDFMarkPicker: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        otherGestureRecognizer is UITapGestureRecognizer
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if hits(at: touch.location(in: view)).isEmpty { dismiss(); return false }
        return true
    }
    @objc private func pressed(_ tap: UITapGestureRecognizer) {
        select(hits(at: tap.location(in: view)))
    }
}
#endif

struct PDFPickedMarkOverlay: View {
    @ObservedObject var picker: PDFMarkPicker
    let records: [PDFTextAnnotation]
    let blob: String?
    let remove: (String) -> Void
    var body: some View {
        if let pick = picker.pick {
            let selected = PDFMarkEdit.selected(pick.id, in: records, blob: blob)
            if let item = selected.first(where: { $0.id == pick.id }), let box = picker.box(for: item) {
                let area = selected.compactMap { picker.box(for: $0) }.reduce(box) { $0.union($1) }
                GeometryReader { proxy in
                    ForEach(selected, id: \.id) { mark in
                        if let rect = picker.box(for: mark) {
                            RoundedRectangle(cornerRadius: 4)
                                .strokeBorder(LibraryPalette.pine, lineWidth: 2)
                                .frame(width: rect.width + 6, height: rect.height + 6)
                                .position(x: rect.midX, y: rect.midY).allowsHitTesting(false)
                        }
                    }
                    let width = max(0, min(pick.ids.count > 1 ? 224.0 : 172.0, proxy.size.width - 8))
                    let x = min(max(box.midX, width / 2 + 4), proxy.size.width - width / 2 - 4)
                    let anchor = area.minY >= 58 || area.maxY + 58 <= proxy.size.height ? area : box
                    let y = anchor.minY >= 58 ? anchor.minY - 32 : min(anchor.maxY + 32, proxy.size.height - 24)
                    HStack(spacing: 6) {
                        if pick.ids.count > 1 {
                            Button(action: picker.next) {
                                HStack(spacing: 3) {
                                    Text("\(pick.index + 1)/\(pick.ids.count)").monospacedDigit()
                                    Image(systemName: "chevron.right")
                                }
                            }.accessibilityLabel("切换重叠批注").help("下一条重叠批注")
                        }
                        Text(item.type == "highlight" ? "高亮" : "批注")
                        Divider().frame(height: 16).overlay(.white.opacity(0.4))
                        Button { remove(item.id) } label: {
                            Label("删除", systemImage: "trash").frame(minHeight: 36).contentShape(Rectangle())
                        }
                        .accessibilityLabel("删除所选批注").accessibilityIdentifier("pdf-delete-selected")
                        .help("删除所选批注")
                        Button(action: picker.dismiss) { Image(systemName: "xmark").frame(width: 24, height: 36) }
                            .accessibilityLabel("取消选择")
                    }
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(.white).buttonStyle(.plain)
                    .frame(width: width, height: 42)
                    .background(LibraryPalette.evergreen, in: Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                    .position(x: x, y: y)
                }
            }
        }
    }
}

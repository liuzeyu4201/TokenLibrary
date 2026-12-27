import SwiftUI
import LibraryCore

#if os(macOS)
import AppKit
private typealias BookFont = NSFont
private typealias BookColor = NSColor
#else
import UIKit
private typealias BookFont = UIFont
private typealias BookColor = UIColor
#endif

extension EPUBMark.Color {
    var title: String {
        switch self {
        case .yellow: "黄色"
        case .green: "绿色"
        case .blue: "蓝色"
        case .pink: "粉色"
        }
    }

    var tint: SwiftUI.Color {
        switch self {
        case .yellow: Color(red: 1, green: 0.79, blue: 0.18)
        case .green: Color(red: 0.24, green: 0.79, blue: 0.48)
        case .blue: Color(red: 0.27, green: 0.64, blue: 1)
        case .pink: Color(red: 1, green: 0.42, blue: 0.59)
        }
    }
}

enum EPUBTextAction: CaseIterable {
    case highlight, comment, excerpt
    #if os(macOS)
    case link
    #endif

    var title: String {
        switch self {
        case .highlight: "高亮"
        case .comment: "添加批注"
        case .excerpt: "摘录到笔记"
        #if os(macOS)
        case .link: "插入原文链接"
        #endif
        }
    }
    var icon: String {
        switch self {
        case .highlight: "highlighter"
        case .comment: "text.bubble"
        case .excerpt: "square.and.pencil"
        #if os(macOS)
        case .link: "link"
        #endif
        }
    }
}

private extension NSAttributedString.Key {
    static let epubMark = NSAttributedString.Key("EPUBMarkID")
}

/// Only visible blocks get a native text view. The surrounding SwiftUI scroll
/// view still owns scrolling, illustrations, typography and reading progress.
struct EPUBText: ViewRepresentable {
    let text: String
    let size: CGFloat
    let spacing: CGFloat
    let heading: Bool
    let serif: Bool
    let ink: Color
    let night: Bool
    let marks: [(EPUBMark, NSRange)]
    let action: (EPUBTextAction, NSRange) -> Void
    let openMark: (String) -> Void
    var linkedRange: NSRange?
    #if os(macOS)
    var selectionChanged: (EPUBTextView, NSRange) -> Void = { _, _ in }
    #endif

    var styledText: NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = spacing
        let system = BookFont.systemFont(ofSize: size, weight: heading ? .semibold : .regular)
        let font = serif ? BookFont(name: heading ? "Songti SC Bold" : "Songti SC", size: size) ?? system : system
        let result = NSMutableAttributedString(string: text, attributes: [
            .paragraphStyle: style, .font: font, .foregroundColor: BookColor(ink)
        ])
        for (mark, range) in marks {
            let color = BookColor(mark.color.tint)
            result.addAttributes([.backgroundColor: color.withAlphaComponent(night ? 0.36 : 0.45),
                                  .epubMark: mark.id], range: range)
            if !mark.comment.isEmpty {
                result.addAttributes([.underlineStyle: NSUnderlineStyle.single.rawValue,
                                      .underlineColor: night ? color : BookColor(ink).withAlphaComponent(0.7)], range: range)
            }
        }
        if let linkedRange {
            result.addAttribute(.backgroundColor, value: BookColor.systemTeal.withAlphaComponent(0.42), range: linkedRange)
        }
        return result
    }

    #if os(macOS)
    func makeNSView(context: Context) -> EPUBTextView {
        let view = EPUBTextView(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.delegate = view
        return view
    }

    func updateNSView(_ view: EPUBTextView, context: Context) {
        view.content = self
        let styled = styledText
        // AppKit fixes up fonts in textStorage during layout. Compare our own
        // inputs so presenting the selection bar never rewrites the paragraph.
        guard let storage = view.textStorage, view.renderedText?.isEqual(to: styled) != true else { return }
        view.renderedText = styled
        if storage.string.utf16.elementsEqual(styled.string.utf16) {
            // An expiring source preview or a synced highlight changes only
            // attributes. Replacing the characters would collapse the selection.
            storage.beginEditing()
            styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attributes, range, _ in
                storage.setAttributes(attributes, range: range)
            }
            storage.endEditing()
        } else {
            storage.setAttributedString(styled)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: EPUBTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        let bounds = nsView.attributedString().boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                                           options: [.usesLineFragmentOrigin, .usesFontLeading])
        return CGSize(width: width, height: ceil(bounds.height) + 2)
    }
    #else
    func makeUIView(context: Context) -> EPUBTextView {
        let view = EPUBTextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.backgroundColor = .clear
        view.delegate = view
        let tap = UITapGestureRecognizer(target: view, action: #selector(EPUBTextView.tapped(_:)))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: EPUBTextView, context: Context) {
        view.content = self
        let styled = styledText
        if !view.attributedText.isEqual(to: styled) { view.attributedText = styled }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: EPUBTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: ceil(height))
    }
    #endif
}

#if os(macOS)
final class EPUBTextView: NSTextView, NSTextViewDelegate {
    var content: EPUBText?
    fileprivate var renderedText: NSAttributedString?

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned && selectedRange().length > 0 {
            DispatchQueue.main.async { [weak self] in
                guard let self, let next = window?.firstResponder as? EPUBTextView, next !== self else { return }
                setSelectedRange(NSRange(location: 0, length: 0))
            }
        }
        return resigned
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        let range = selectedRange()
        DispatchQueue.main.async { [weak self] in
            guard let self, selectedRange() == range else { return }
            content?.selectionChanged(self, range)
        }
    }

    func performAction(_ action: EPUBTextAction, range: NSRange) {
        setSelectedRange(NSRange(location: 0, length: 0))
        content?.action(action, range)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        super.mouseDown(with: event)
        guard event.clickCount == 1, selectedRange().length == 0,
              let layoutManager, let textContainer, let textStorage else { return }
        let origin = textContainerOrigin
        let hit = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyph = layoutManager.glyphIndex(for: hit, in: textContainer)
        guard glyph < layoutManager.numberOfGlyphs,
              layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer).contains(hit) else { return }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        if let id = textStorage.attribute(.epubMark, at: index, effectiveRange: nil) as? String { content?.openMark(id) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let selection = selectedRange()
        let range = selection.length == 0 ? NSRange(location: 0, length: string.utf16.count) : selection
        for action in EPUBTextAction.allCases {
            let title = selection.length == 0 ? action.paragraphTitle : action.title
            let item = NSMenuItem(title: title, action: #selector(choose(_:)), keyEquivalent: "")
            item.image = NSImage(systemSymbolName: action.icon, accessibilityDescription: nil)
            item.target = self
            item.representedObject = { [weak self] in self?.performAction(action, range: range) } as () -> Void
            menu.addItem(item)
        }
        if let standard = super.menu(for: event), !standard.items.isEmpty {
            menu.addItem(.separator())
            for item in standard.items { if let copy = item.copy() as? NSMenuItem { menu.addItem(copy) } }
        }
        return menu
    }

    @objc private func choose(_ item: NSMenuItem) {
        (item.representedObject as? () -> Void)?()
    }
}

private extension EPUBTextAction {
    var paragraphTitle: String {
        switch self {
        case .highlight: "高亮整段"
        case .comment: "给这段添加批注"
        case .excerpt: "摘录并写随书笔记"
        case .link: "链接这段到分屏笔记"
        }
    }
}
#else
final class EPUBTextView: UITextView, UITextViewDelegate {
    var content: EPUBText?

    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard range.length > 0 else { return nil }
        let actions = EPUBTextAction.allCases.map { action in
            UIAction(title: action.title, image: UIImage(systemName: action.icon)) { [weak self] _ in
                self?.selectedTextRange = nil
                self?.content?.action(action, range)
            }
        }
        return UIMenu(children: actions + suggestedActions)
    }

    @objc func tapped(_ gesture: UITapGestureRecognizer) {
        guard selectedRange.length == 0, let hit = characterRange(at: gesture.location(in: self)),
              firstRect(for: hit).contains(gesture.location(in: self)) else { return }
        let index = offset(from: beginningOfDocument, to: hit.start)
        guard index >= 0, index < textStorage.length,
              let id = textStorage.attribute(.epubMark, at: index, effectiveRange: nil) as? String else { return }
        content?.openMark(id)
    }
}
#endif

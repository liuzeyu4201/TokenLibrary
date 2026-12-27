import AppKit
import SwiftUI
import XCTest
@testable import LibraryCore
@testable import LibraryUI

@MainActor
final class EPUBTextTests: XCTestCase {
    private func findText(_ view: NSView) -> EPUBTextView? {
        if let text = view as? EPUBTextView { return text }
        for child in view.subviews {
            if let text = findText(child) { return text }
        }
        return nil
    }

    func testNativeSelectionMenuAndHighlightAcrossReflow() async throws {
        _ = NSApplication.shared
        let text = "山下的路，沿着河岸一直延伸到远处。🌿 风吹过河岸，树叶轻轻摇动。"
        let chapter = EPUBChapter(blocks: [EPUBBlock(style: .body, text: text, image: nil)], anchors: [:])
        let range = (text as NSString).range(of: "河岸", options: .backwards)
        var mark = try XCTUnwrap(EPUBMark(fileHash: "hash", path: "one", block: 0, chapter: chapter, selection: range))
        mark.comment = "记下这一句"
        var actions: [EPUBTextAction] = []
        var selected: NSRange?
        let paragraph = EPUBText(text: text, size: 20, spacing: 10, heading: false, serif: true, ink: .black,
                                 night: false, marks: [(mark, range)], action: { action, selection in
            actions.append(action)
            XCTAssertEqual(selection, range)
        }, openMark: { _ in }, selectionChanged: { _, range in selected = range })
        let host = NSHostingView(rootView: paragraph.fixedSize(horizontal: false, vertical: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 240), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let view = try XCTUnwrap(findText(host))
        let storage = try XCTUnwrap(view.textStorage)
        XCTAssertFalse(view.isEditable)
        XCTAssertTrue(view.isSelectable)
        XCTAssertEqual(view.string, text)
        XCTAssertNil(storage.attribute(.backgroundColor, at: (text as NSString).range(of: "河岸").location, effectiveRange: nil))
        XCTAssertNotNil(storage.attribute(.backgroundColor, at: range.location, effectiveRange: nil))
        XCTAssertNotNil(storage.attribute(.underlineStyle, at: range.location, effectiveRange: nil))
        window.makeFirstResponder(view)
        view.setSelectedRange(range)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(selected, range)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(view.menu(for: event))
        XCTAssertEqual(menu.items.prefix(4).map(\.title), ["高亮", "添加批注", "摘录到笔记", "插入原文链接"])
        menu.performActionForItem(at: 0)
        XCTAssertEqual(actions, [.highlight])
        XCTAssertEqual(view.selectedRange().length, 0)
        XCTAssertEqual(view.menu(for: event)?.items.first?.title, "高亮整段")
        window.setContentSize(CGSize(width: 240, height: 400))
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let layout = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        layout.ensureLayout(for: container)
        XCTAssertLessThanOrEqual(layout.usedRect(for: container).height, view.bounds.height + 1)
        XCTAssertEqual(layout.glyphRange(for: container).length, layout.numberOfGlyphs)
        XCTAssertNotNil(storage.attribute(.backgroundColor, at: range.location, effectiveRange: nil))
    }
}

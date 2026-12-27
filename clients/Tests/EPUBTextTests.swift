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

    private struct SelectionReader: View {
        let paragraph: EPUBText
        @State private var selected: NSRange?
        var body: some View {
            var text = paragraph
            text.selectionChanged = { view, range in
                paragraph.selectionChanged(view, range)
                selected = range.length > 0 ? range : nil
            }
            return VStack(spacing: 0) {
                text.fixedSize(horizontal: false, vertical: true)
                if let selected {
                    Button("高亮") { paragraph.action(.highlight, selected) }
                } else { Text("下一节") }
            }
        }
    }

    func testDragAcrossLinesSurvivesSelectionBarAndStyleRefresh() async throws {
        _ = NSApplication.shared
        let text = "第六节　随笔（Reading Notes）。在镇子北面有一座旧桥。晨光穿过桥边的杨树林，水流从石缝里涌出来。过了桥，路就分成两条，一条通往山顶的灯塔，另一条通往码头。风吹过，河岸上留下了一阵沙沙声。🌿"
        var selected: NSRange?
        var highlighted: NSRange?
        var paragraph = EPUBText(text: text, size: 23, spacing: 18, heading: false, serif: true, ink: .black,
                                 night: false, marks: [], action: { action, range in
            if action == .highlight { highlighted = range }
        }, openMark: { _ in }, selectionChanged: { _, range in selected = range })
        let host = NSHostingView(rootView: SelectionReader(paragraph: paragraph))
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 540, height: 500), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        let view = try XCTUnwrap(findText(host))
        window.makeFirstResponder(view)
        let layout = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        layout.ensureLayout(for: container)
        func point(_ word: String) -> NSPoint {
            let offset = (text as NSString).range(of: word).location
            let rect = layout.boundingRect(forGlyphRange: NSRange(location: layout.glyphIndexForCharacter(at: offset), length: 1), in: container)
            let origin = view.textContainerOrigin
            return view.convert(NSPoint(x: origin.x + rect.minX + 1, y: origin.y + rect.minY + 14), to: nil)
        }
        func mouse(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let start = point("晨光"), end = point("码头")
        XCTAssertGreaterThan(start.y, end.y)
        let down = try mouse(.leftMouseDown, at: start)
        let drag = try mouse(.leftMouseDragged, at: end)
        let up = try mouse(.leftMouseUp, at: end)
        NSApp.postEvent(up, atStart: true)
        NSApp.postEvent(drag, atStart: true)
        view.mouseDown(with: down)
        let range = view.selectedRange()
        let expected = (text as NSString).range(of: "晨光穿过桥边的杨树林，水流从石缝里涌出来。过了桥，路就分成两条，一条通往山顶的灯塔，另一条通往")
        XCTAssertEqual(range, expected)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(view.selectedRange(), range)
        XCTAssertEqual(selected, range)
        paragraph.linkedRange = (text as NSString).range(of: "灯塔")
        host.rootView = SelectionReader(paragraph: paragraph)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(view.selectedRange(), range)
        XCTAssertEqual(selected, range)
        XCTAssertNotNil(view.textStorage?.attribute(.backgroundColor, at: (text as NSString).range(of: "灯塔").location, effectiveRange: nil))
        let menu = try XCTUnwrap(view.menu(for: try mouse(.rightMouseDown, at: start)))
        XCTAssertEqual(menu.items.first?.title, "高亮")
        menu.performActionForItem(at: 0)
        XCTAssertEqual(highlighted, expected)
        XCTAssertEqual(view.selectedRange().length, 0)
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

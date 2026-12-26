import AppKit
import PDFKit
import SwiftUI
import XCTest
@testable import LibraryCore
@testable import LibraryUI

@MainActor
final class PDFShortcutTests: XCTestCase {
    func testPointCommentIsClampedToClickedPageOfSpread() throws {
        let document = PDFDocument()
        for _ in 0..<2 {
            let page = PDFPage()
            page.setBounds(CGRect(x: 24, y: 32, width: 340, height: 500), for: .cropBox)
            document.insert(page, at: document.pageCount)
        }
        let right = try XCTUnwrap(document.page(at: 1))
        let box = right.bounds(for: .cropBox)
        let point = CGPoint(x: box.maxX - 1, y: box.minY + 1)
        let comment = PDFAnnotator.pointComment(on: right, in: document, at: point)
        let frame = CGRect(x: comment.x, y: comment.y, width: comment.width, height: comment.height)
        XCTAssertEqual(comment.pageIndex, 1)
        XCTAssertEqual(comment.type, "comment")
        XCTAssertTrue(box.contains(frame))
        XCTAssertTrue(frame.contains(point))
    }

    func testMenuHitTestingSelectionToolbarAndReaderShortcuts() async throws {
        _ = NSApplication.shared
        let pdf = try XCTUnwrap(PDFDocument(data: PDFExport.makeSamplePDF(text: "Library anchor in original text")))
        let page = try XCTUnwrap(pdf.page(at: 0))
        let handle = PDFViewHandle()
        var actions: [PDFCommand] = []
        var placement: PDFTextAnnotation?
        var bridge = PDFKitView(pdfDoc: .constant(pdf), handle: handle)
        bridge.actions = PDFReaderActions(canMark: true, focused: false, searching: false) { command, point in
            actions.append(command)
            placement = point
        }
        let host = NSHostingView(rootView: bridge)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 720),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        let view = try XCTUnwrap(handle.view as? PDFLayoutView)
        let selection = try XCTUnwrap(pdf.findString("anchor", withOptions: []).first)
        view.setCurrentSelection(selection, animate: false)
        try await Task.sleep(for: .milliseconds(240))
        let rect = view.convert(selection.bounds(for: page), from: page)
        let bar = try XCTUnwrap(view.selectionBar)
        XCTAssertFalse(rect.intersects(bar.frame))
        XCTAssertTrue(view.visibleRect.contains(bar.frame))

        func menu(at point: CGPoint) throws -> NSMenu {
            let windowPoint = view.convert(point, to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: windowPoint,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            let hit = try XCTUnwrap(view.hitTest(try XCTUnwrap(view.superview).convert(windowPoint, from: nil)))
            return try XCTUnwrap(hit.menu(for: event))
        }
        let selected = CGPoint(x: rect.midX, y: rect.midY)
        let menuForText = try menu(at: selected)
        XCTAssertNil(view.selectionBar)
        XCTAssertEqual(menuForText.items.prefix(4).map(\.title), ["高亮", "添加批注…", "摘录到笔记…", "复制"])
        XCTAssertEqual(menuForText.items.prefix(3).map(\.keyEquivalent), ["h", "m", "e"])
        XCTAssertNotNil(menuForText.item(withTitle: "系统工具")?.submenu)
        menuForText.performActionForItem(at: 0)
        XCTAssertEqual(actions, [.highlight])
        XCTAssertNil(placement)
        XCTAssertEqual(view.currentSelection?.string, "anchor")
        let blank = try menu(at: CGPoint(x: view.bounds.midX, y: view.bounds.midY))
        XCTAssertEqual(blank.items.first?.title, "在此添加批注…")
        blank.performActionForItem(at: 0)
        XCTAssertEqual(placement?.pageIndex, 0)

        func key(_ text: String) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: 4))
        }
        window.makeFirstResponder(view)
        XCTAssertTrue(view.performKeyEquivalent(with: try key("H")))
        XCTAssertTrue(view.performKeyEquivalent(with: try key("h")))
        XCTAssertEqual(actions, [.highlight, .comment, .highlight, .highlight])
        view.readerActions?.canMark = false
        let unavailable = try menu(at: selected)
        XCTAssertNil(unavailable.item(withTitle: "高亮"))
        XCTAssertNil(unavailable.item(withTitle: "摘录到笔记…"))
        XCTAssertNotNil(unavailable.item(withTitle: "添加批注…"))
        view.document = PDFDocument()
        menuForText.performActionForItem(at: 1)
        XCTAssertEqual(actions.count, 4, "A stale menu must not annotate a different document")
    }
}

import AppKit
import PDFKit
import SwiftUI
import XCTest
@testable import LibraryCore
@testable import LibraryUI

@MainActor
final class PDFPickingTests: XCTestCase {
    private func mark(_ id: String, y: Double = 580, type: String = "highlight") -> PDFTextAnnotation {
        PDFTextAnnotation(id: id, type: type, pageIndex: 0, x: 120, y: y, width: 100, height: 18,
                          color: "#FFE08A", text: "quote", pdfBlobId: "book")
    }

    func testRepeatedHighlightSelectsExistingAndLeavesEditsAlone() {
        var old = mark("old")
        old.text = "edited"
        old.color = "#FFAA55"
        let repeatLine = mark("new", y: 580.1)
        let same = PDFMarkEdit.additions([repeatLine], to: [old], blob: "book")
        XCTAssertTrue(same.insert.isEmpty)
        XCTAssertEqual(same.existing, "old")
        let second = mark("second", y: 550)
        XCTAssertEqual(PDFMarkEdit.additions([repeatLine, second], to: [old], blob: "book").insert, [second])
        old.placementState = "needsReview"
        XCTAssertEqual(PDFMarkEdit.additions([repeatLine], to: [old], blob: "book").insert, [repeatLine])
    }

    func testDifferentNotesAndExistingOverlapsAreIndependent() {
        let first = mark("1", type: "comment")
        var second = mark("2", type: "comment")
        XCTAssertTrue(PDFMarkEdit.additions([second], to: [first], blob: "book").insert.isEmpty)
        second.text = "another thought"
        XCTAssertEqual(PDFMarkEdit.additions([second], to: [first], blob: "book").insert, [second])
        let records = [first, second, mark("3"), mark("4")]
        for record in records {
            XCTAssertEqual(PDFMarkEdit.selected(record.id, in: records, blob: "book"), [record])
            XCTAssertTrue(PDFMarkEdit.selected(record.id, in: records, blob: "another").isEmpty)
        }
    }

    func testHighlightGroupSurvivesEncodingAndSyncWithoutIncludingOtherMarks() throws {
        let lines = PDFMarkEdit.additions([mark("a"), mark("b", y: 550)], to: [], blob: "book").insert
        let group = try XCTUnwrap(lines.first?.highlightGroup)
        XCTAssertEqual(lines.last?.highlightGroup, group)
        let data = try JSONEncoder().encode(lines + [mark("legacy", y: 525)])
        var decoded = try JSONDecoder().decode([PDFTextAnnotation].self, from: data)
        var stale = mark("stale")
        stale.highlightGroup = group
        stale.pdfBlobId = "old"
        decoded.append(stale)
        XCTAssertEqual(PDFMarkEdit.selected("b", in: decoded, blob: "book"), lines)
        let doc = LibraryDocument(id: "pdf", kind: .pdf, parentId: "root", name: "sample.pdf", markdown: "",
                                  pdfPath: nil, revision: 1, localGeneration: 0, state: "active", purgeAt: nil,
                                  status: .savedLocal, annotationsJSON: String(decoding: data, as: UTF8.self), pdfBlobId: "book")
        let saved = try XCTUnwrap(doc.syncSnapshot["annotations"]?.array)
        XCTAssertEqual(saved.compactMap { $0.object?["geometry"]?.object?["highlightGroup"]?.string },
                       [group.uuidString, group.uuidString])
        // The server returns geometry without the client's flattened coordinates.
        var snapshot = doc.syncSnapshot
        snapshot["annotations"] = .array(saved.map {
            var item = $0.object ?? [:]
            for key in ["x", "y", "width", "height", "highlightGroup"] { item[key] = nil }
            return .object(item)
        })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try DocumentStore(directory: url)
        try store.applyRemoteSnapshotPage([snapshot])
        let remote = try XCTUnwrap(store.loadDocument(id: doc.id))
        let received = try JSONDecoder().decode([PDFTextAnnotation].self, from: Data(remote.annotationsJSON.utf8))
        XCTAssertEqual(PDFMarkEdit.selected("b", in: received, blob: "book"), lines)
    }

    func testPickOverlapsDeleteAndIgnoreEmbeddedOrStaleMarks() async throws {
        _ = NSApplication.shared
        let pdf = try XCTUnwrap(PDFDocument(data: PDFExport.makeSamplePDF(text: "Library sample")))
        let page = try XCTUnwrap(pdf.page(at: 0))
        let embedded = PDFAnnotation(bounds: CGRect(x: 120, y: 580, width: 100, height: 18),
                                     forType: .highlight, withProperties: nil)
        embedded.setValue("tokenlibrary:embedded", forAnnotationKey: .name)
        page.addAnnotation(embedded)
        let highlight = mark("highlight")
        let comment = mark("note", type: "comment")
        PDFExport.apply(to: pdf, annotations: [highlight, comment], currentPDFBlobId: "book")
        let handle = PDFViewHandle()
        let picker = PDFMarkPicker()
        var deleted: [String] = []
        var bridge = PDFKitView(pdfDoc: .constant(pdf), handle: handle, markPicker: picker)
        bridge.actions = PDFReaderActions(canMark: false, focused: false, searching: false,
                                          removeMark: { deleted.append($0) }) { _, _ in XCTFail("Unexpected command") }
        let host = NSHostingView(rootView: bridge)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 720),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        let view = try XCTUnwrap(handle.view as? PDFLayoutView)
        let rect = view.convert(embedded.bounds, from: page)
        let point = CGPoint(x: rect.midX, y: rect.midY)
        let hits = picker.hits(at: point)
        XCTAssertEqual(Set(hits), ["highlight", "note"])
        XCTAssertEqual(picker.hits(at: CGPoint(x: rect.maxX + 8, y: rect.maxY + 8)), ["highlight"])
        XCTAssertTrue(picker.hits(at: CGPoint(x: rect.minX - 10, y: rect.midY)).isEmpty)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: view.convert(point, to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(view.menu(for: event))
        XCTAssertEqual(menu.items.first?.title, "删除所选批注")
        XCTAssertEqual(picker.pick?.id, hits.first)
        let box = try XCTUnwrap(picker.box(for: highlight))
        XCTAssertEqual(box.midX, rect.midX, accuracy: 0.01)
        XCTAssertEqual(box.midY, view.bounds.maxY - rect.midY, accuracy: 0.01)
        menu.performActionForItem(at: 0)
        picker.next()
        XCTAssertEqual(picker.pick?.id, hits.last)
        menu.performActionForItem(at: 0)
        XCTAssertEqual(deleted, Array(hits.prefix(1)), "Stale menus must not delete a different mark")
        func key(_ code: UInt16, repeatKey: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: repeatKey, keyCode: code))
        }
        view.keyDown(with: try key(51, repeatKey: true))
        view.keyDown(with: try key(51))
        XCTAssertEqual(deleted, hits)
        view.keyDown(with: try key(53))
        XCTAssertNil(picker.pick)
        let stale = try XCTUnwrap(view.menu(for: event))
        view.document = PDFDocument()
        stale.performActionForItem(at: 0)
        XCTAssertEqual(deleted, hits)
        XCTAssertNil(picker.box(for: highlight))
        PDFExport.replaceManaged(in: pdf, annotations: [])
        XCTAssertTrue(page.annotations.contains { $0 === embedded })
    }
}

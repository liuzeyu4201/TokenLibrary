import AppKit
import PDFKit
import SwiftUI
import XCTest
@testable import LibraryCore
@testable import LibraryUI

@MainActor
final class PDFViewportTests: XCTestCase {
    func testWideWindowCapsLineLengthWhilePhoneFitsAndManualSurvivesResize() {
        var preference = PDFZoomSetting()
        XCTAssertEqual(preference.scale(fit: 4.6, pageWidth: 400), 1.8, accuracy: 0.001)
        XCTAssertEqual(preference.scale(fit: 0.65, pageWidth: 600), 0.65, accuracy: 0.001)
        preference.mode = .width
        XCTAssertEqual(preference.scale(fit: 4.6, pageWidth: 400), 4.6, accuracy: 0.001)
        preference.manual = 1.25
        XCTAssertEqual(preference.scale(fit: 0.6, pageWidth: 400), 1.25)
        XCTAssertEqual(preference.scale(fit: 4.5, pageWidth: 400), 1.25)
        XCTAssertEqual(PDFZoomSetting.stepped(from: 1.25, increase: false), 1.1)
        XCTAssertEqual(PDFZoomSetting.stepped(from: 1.25, increase: true), 1.5)
        XCTAssertEqual(PDFZoomSetting.stepped(from: 6, increase: true), 6)
        XCTAssertEqual(PDFZoomSetting.stepped(from: 0.1, increase: false), 0.1)
        XCTAssertEqual(PDFZoomSetting.clamp(.nan), 1)
        XCTAssertEqual(PDFReadingMode.spread.leadingPage(3), 2)
        XCTAssertEqual(PDFReadingMode.spread.leadingPage(4), 4)
    }

    func testPreferencesSurviveReopeningAndContainerMoveButNeverCrossBooksOrEditions() throws {
        let suite = "viewport-test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let handle = PDFViewHandle()
        func key(_ workspace: String, _ book: String, _ version: String) -> String {
            PDFZoomSetting.storageKey(workspace: URL(fileURLWithPath: workspace), documentID: book, version: version)
        }
        handle.prepare(defaults: defaults, key: key("/old/A", "book", "edition1"))
        handle.choose(.page)
        handle.setScale(1.35)
        handle.prepare(defaults: defaults, key: key("/new/A", "book", "edition1"))
        XCTAssertEqual(handle.mode, .page)
        XCTAssertEqual(handle.percent, 135)
        for key in [key("/old/B", "book", "edition1"), key("/old/A", "other", "edition1"), key("/old/A", "book", "edition2")] {
            handle.prepare(defaults: defaults, key: key)
            XCTAssertEqual(handle.setting, PDFZoomSetting())
        }
    }

    func testRealPDFKitResizesAndKeepsAnchorAndSelection() async throws {
        _ = NSApplication.shared
        let pdf = PDFDocument()
        for number in 0..<8 {
            let single = try XCTUnwrap(PDFDocument(data: PDFExport.makeSamplePDF(text: "Page \(number) anchor")))
            pdf.insert(try XCTUnwrap(single.page(at: 0)), at: number)
        }
        let page = try XCTUnwrap(pdf.page(at: 3))
        let handle = PDFViewHandle()
        let host = NSHostingView(rootView: PDFKitView(pdfDoc: .constant(pdf), handle: handle, initialPage: 3))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1360, height: 760), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(180))
        let view = try XCTUnwrap(handle.view)
        func renderedPage() -> CGRect { view.convert(page.bounds(for: view.displayBox), from: page) }
        func center() -> CGPoint { view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: page) }
        XCTAssertTrue(view.currentPage === page)
        XCTAssertEqual(renderedPage().width, 720, accuracy: 2)
        let selection = try XCTUnwrap(pdf.findString("anchor", withOptions: []).first(where: { $0.pages.first === page }))
        view.setCurrentSelection(selection, animate: false)
        let middle = center()
        handle.step(increase: true)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(center().y, middle.y, accuracy: 3)
        XCTAssertTrue(view.currentPage === page)
        XCTAssertEqual(view.currentSelection?.string, "anchor")
        let manual = view.scaleFactor
        window.setContentSize(NSSize(width: 1000, height: 760))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(view.scaleFactor, manual, accuracy: 0.001)
        handle.choose(.width)
        XCTAssertEqual(renderedPage().width, view.bounds.width, accuracy: 46)
        handle.choose(.page)
        XCTAssertLessThanOrEqual(renderedPage().height, view.bounds.height + 1)
        handle.choose(.spread)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(view.visiblePages.contains(page))
        XCTAssertEqual(view.displayMode, .twoUp)
        XCTAssertLessThanOrEqual(renderedPage().width * 2, view.bounds.width + 1)
        handle.choose(.comfortable)
        XCTAssertTrue(view.currentPage === page, "Leaving a spread must keep the right-hand page")
        window.setContentSize(NSSize(width: 520, height: 720))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertLessThanOrEqual(renderedPage().width, 520)
        XCTAssertGreaterThan(renderedPage().width, 455)
        XCTAssertNil(handle.setting.manual)
        view.scaleFactor = 1.36
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(handle.percent, 136)
    }
}

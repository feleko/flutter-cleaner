import XCTest
import SwiftUI
@testable import FlutterCleaner

final class SidebarNavigationTests: XCTestCase {
    private func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    private func spin(_ seconds: Double = 0.4) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// Every sidebar row must switch the page before any scan; tags have to match the selection type.
    @MainActor func testEverySidebarPageOpensWithoutScan() throws {
        let suite = "FlutterCleanerTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScanModel(defaults: defaults)
        XCTAssertNil(model.report)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: ContentView(model: model).defaultAppStorage(defaults))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        spin()
        let table = try XCTUnwrap(views(in: try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first)
        XCTAssertEqual(table.numberOfRows, 4)
        for (row, title) in [(1, "Locations"), (2, "History"), (3, "Settings"), (0, "Overview"), (1, "Locations")] {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            spin()
            XCTAssertEqual(window.title, title, "row \(row)")
        }
    }
}

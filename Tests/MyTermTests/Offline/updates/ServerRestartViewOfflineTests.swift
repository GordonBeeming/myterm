import AppKit
import SwiftUI
import XCTest
@testable import MyTerm

/// Renders every state at the smallest window. Set MYTERM_RESTART_SNAPSHOT_DIR to keep the pictures.
@MainActor
final class ServerRestartViewOfflineTests: XCTestCase {
    func testEveryStateRenders() async throws {
        let directory = ProcessInfo.processInfo.environment["MYTERM_RESTART_SNAPSHOT_DIR"].map(URL.init(fileURLWithPath:))
        if let directory {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var views = ServerRestartFixtures.screens().map { name, screen in
            (name, AnyView(ServerRestartView(screen: screen)))
        }
        for (name, model) in ServerRestartFixtures.olderVersions() {
            await model.refresh()
            if name == "older-refused" {
                let row = try XCTUnwrap(model.list?.rows.first)
                await model.requestMove(row)
                await model.confirmMove()
            }
            views.append((name, AnyView(ScrollView { OlderVersionsView(model: model).padding(20) }
                .frame(minWidth: 568, maxWidth: .infinity, maxHeight: .infinity))))
        }
        for (name, view) in views {
            for (suffix, size) in [("min", NSSize(width: 568, height: 300)), ("tall", NSSize(width: 568, height: 520))] {
                let host = NSHostingView(rootView: view
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, .dark))
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: .darkAqua)
                window.backgroundColor = .windowBackgroundColor
                window.contentView = host
                host.frame = NSRect(origin: .zero, size: size)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
                if let directory {
                    let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: image)
                    let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    try png.write(to: directory.appendingPathComponent("\(name)-\(suffix).png"))
                }
                window.close()
            }
        }
    }
}

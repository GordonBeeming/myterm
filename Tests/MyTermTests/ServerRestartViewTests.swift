import AppKit
import SwiftUI
import XCTest
@testable import MyTerm

/// Renders every state at the smallest window. Set MYTERM_RESTART_SNAPSHOT_DIR to keep the pictures.
@MainActor
final class ServerRestartViewTests: XCTestCase {
    func testEveryStateRenders() throws {
        let directory = ProcessInfo.processInfo.environment["MYTERM_RESTART_SNAPSHOT_DIR"].map(URL.init(fileURLWithPath:))
        if let directory {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for (name, screen) in ServerRestartFixtures.screens() {
            for (suffix, size) in [("min", NSSize(width: 568, height: 300)), ("tall", NSSize(width: 568, height: 520))] {
                let host = NSHostingView(rootView: ServerRestartView(screen: screen)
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
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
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

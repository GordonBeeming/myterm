import Foundation
import XCTest
import os
import MyTermCore
@testable import MyTerm

@MainActor
final class MyTermBrowserRoutingOfflineTests: MyTermBrowserRoutingTestCase {
    func testRestagingAnUnchangedModLeavesEveryEntryUntouched() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = try makeModResources(in: root)
        let runtime = root.appendingPathComponent("runtime")
        let staged = try XCTUnwrap(MyTermBrowserLauncher.stageClaudeActivityMod(resourceDirectory: resources, runtimeDirectory: runtime))
        let entries = [runtime, staged, staged.appendingPathComponent(".claude-plugin"), staged.appendingPathComponent("hooks")]
            + MyTermBrowserLauncher.claudeActivityModFiles.map { staged.appendingPathComponent($0) }
        func changeTimes() -> [timespec] {
            entries.map { url in
                var info = stat()
                XCTAssertEqual(lstat(url.path, &info), 0, url.path)
                return info.st_ctimespec
            }
        }
        let before = changeTimes()
        // A change time has whole-second resolution on some volumes, so a chmod in the same
        // second as the first staging could go unseen without this wait.
        Thread.sleep(forTimeInterval: 1.1)
        _ = try MyTermBrowserLauncher.stageClaudeActivityMod(resourceDirectory: resources, runtimeDirectory: runtime)
        let after = changeTimes()
        for (url, (old, new)) in zip(entries, zip(before, after)) {
            XCTAssertTrue(old.tv_sec == new.tv_sec && old.tv_nsec == new.tv_nsec,
                          "\(url.lastPathComponent) changed, so every Claude watching the mod reloads it")
        }
    }
}

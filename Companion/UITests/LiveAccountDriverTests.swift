import XCTest

/// Drives the real app, signed in against servers on this computer, one step at a time.
///
/// Skipped unless `TEST_RUNNER_MYTERM_PHONE_DRIVE` names a folder. The test reads `command.json`
/// from it and answers in `result-<id>.txt`; see `script/run_account_phone.sh`.
final class LiveAccountDriverTests: XCTestCase {
    private struct Command: Decodable {
        let id: Int
        let action: String
        var target: String?
        var text: String?
        var index: Int?
        var seconds: Double?
        var x: Double?
        var y: Double?
        var environment: [String: String]?
    }

    @MainActor
    func testFollowsSteps() throws {
        guard let path = ProcessInfo.processInfo.environment["MYTERM_PHONE_DRIVE"] else {
            throw XCTSkip("Set TEST_RUNNER_MYTERM_PHONE_DRIVE to drive a run against local servers")
        }
        let folder = URL(filePath: path)
        let app = XCUIApplication()
        continueAfterFailure = true
        var last = 0
        while true {
            guard let data = try? Data(contentsOf: folder.appending(path: "command.json")),
                  let command = try? JSONDecoder().decode(Command.self, from: data), command.id > last else {
                Thread.sleep(forTimeInterval: 0.3)
                continue
            }
            last = command.id
            let answer = perform(command, in: app, folder: folder)
            try answer.write(to: folder.appending(path: "result-\(command.id).txt"), atomically: true,
                             encoding: .utf8)
            if command.action == "quit" { return }
        }
    }

    /// The element with this identifier or label, or whose label begins or contains it.
    @MainActor
    private func find(_ command: Command, in app: XCUIApplication) -> XCUIElement? {
        guard let target = command.target else { return nil }
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for format in ["identifier == %@ OR label == %@", "label BEGINSWITH %@ OR value == %@",
                       "label CONTAINS %@ OR placeholderValue CONTAINS %@"] {
            for source in [app, system] {
                let matches = source.descendants(matching: .any)
                    .matching(NSPredicate(format: format, target, target))
                if !matches.firstMatch.exists { continue }
                let all = matches.allElementsBoundByIndex
                if let index = command.index { return index < all.count ? all[index] : nil }
                // A container and its content can both match; the one that can be tapped is meant.
                return all.first(where: \.isHittable) ?? all.first
            }
        }
        return nil
    }

    @MainActor
    private func perform(_ command: Command, in app: XCUIApplication, folder: URL) -> String {
        switch command.action {
        case "launch":
            app.launchEnvironment = command.environment ?? [:]
            app.launch()
            return "ok"
        case "activate": app.activate(); return "ok"
        case "terminate": app.terminate(); return "ok"
        case "quit": return "ok"
        case "state": return "\(app.state.rawValue)"
        case "dump": return app.debugDescription
        case "shot":
            guard let name = command.text else { return "no name" }
            do {
                try XCUIScreen.main.screenshot().pngRepresentation
                    .write(to: folder.appending(path: name + ".png"))
            } catch { return "could not save: \(error.localizedDescription)" }
            return "ok"
        case "tap", "press", "exists", "wait":
            if command.action == "wait" {
                let deadline = Date(timeIntervalSinceNow: command.seconds ?? 20)
                while Date() < deadline {
                    if find(command, in: app) != nil { return "found" }
                    Thread.sleep(forTimeInterval: 0.5)
                }
                return "NOT found"
            }
            guard let element = find(command, in: app) else { return "NOT found" }
            // Read before acting: a tap can take the element off the screen.
            let found = "found \(element.elementType.rawValue) \(element.label) hittable=\(element.isHittable)"
            if command.action == "press" { element.press(forDuration: command.seconds ?? 1.2) }
            else if command.action == "tap" { element.tap() }
            return found
        case "at":
            let point = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: command.x ?? 0, dy: command.y ?? 0))
            if let seconds = command.seconds { point.press(forDuration: seconds) } else { point.tap() }
            return "ok"
        case "drag":
            // From (x, y) by `seconds` points downwards; negative scrolls a list up.
            let start = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: command.x ?? 0, dy: command.y ?? 0))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: command.seconds ?? -300)))
            return "ok"
        case "type":
            // Typing with nothing focused fails the test, which would end the whole session.
            let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true"))
            guard focused.firstMatch.waitForExistence(timeout: 5) else { return "nothing has keyboard focus" }
            app.typeText(command.text ?? ""); return "ok"
        case "swipe":
            switch command.text {
            case "up": app.swipeUp()
            case "down": app.swipeDown()
            case "left": app.swipeLeft()
            default: app.swipeRight()
            }
            return "ok"
        default: return "unknown action"
        }
    }
}

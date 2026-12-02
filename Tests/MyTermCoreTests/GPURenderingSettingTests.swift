import XCTest
@testable import MyTermCore

final class GPURenderingSettingTests: XCTestCase {
    func testGPURenderingIsOffByDefault() {
        XCTAssertFalse(TerminalPreferences.default.gpuRendering)
    }

    func testSettingsWrittenBeforeTheOptionExistedDecodeAsOff() throws {
        let data = try JSONEncoder().encode(TerminalPreferences(gpuRendering: true))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(json.removeValue(forKey: "gpuRendering"))

        let decoded = try JSONDecoder().decode(
            TerminalPreferences.self,
            from: JSONSerialization.data(withJSONObject: json)
        )

        XCTAssertFalse(decoded.gpuRendering)
    }

    func testGPURenderingRoundTrips() throws {
        let data = try JSONEncoder().encode(TerminalPreferences(gpuRendering: true))
        let decoded = try JSONDecoder().decode(TerminalPreferences.self, from: data)
        XCTAssertTrue(decoded.gpuRendering)
    }

    func testAnOverrideCannotChangeGPURendering() {
        let base = TerminalPreferences(gpuRendering: true)
        XCTAssertTrue(TerminalPreferencesOverrides().applying(to: base).gpuRendering)
    }
}

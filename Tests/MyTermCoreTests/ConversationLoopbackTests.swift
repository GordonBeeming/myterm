import Foundation
import XCTest
@testable import MyTermCore

final class ConversationLoopbackTests: XCTestCase {
    private func local(_ host: String) throws -> Bool {
        try XCTUnwrap(URL(string: "http://\(host):3000/x"), host).pointsAtThisMachine
    }

    func testEverySpellingOfThisMachineIsRecognised() throws {
        for host in ["localhost", "LOCALHOST.", "app.localhost", "app.LocalHost..", "127.0.0.1", "127.8.9.10",
                     "127.0.0.1.", "127.1", "0.0.0.0", "[::1]", "[0:0:0:0:0:0:0:1]", "[::ffff:127.0.0.1]",
                     "[::FFFF:7f00:1]"] {
            XCTAssertTrue(try local(host), host)
        }
    }

    func testAnythingElseIsNot() throws {
        for host in ["example.com", "127.example.com", "localhost.example.com", "notlocalhost", "128.0.0.1",
                     "10.0.0.1", "[::2]", "[fe80::1]", "[::ffff:10.0.0.1]"] {
            XCTAssertFalse(try local(host), host)
        }
        XCTAssertFalse(URL(filePath: "/tmp/localhost").pointsAtThisMachine)
    }
}

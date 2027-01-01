import Foundation
import Network
import Testing
import WebKit
@testable import MyTermRemote

func fixedNames(_ table: [String: [[UInt8]]]) -> RemoteNameResolver {
    { host in (table[host] ?? []).map { Data($0) } }
}

let tabNetwork = fixedNames([

    "public.example": [[93, 184, 216, 34]],
    "intranet.corp.example": [[10, 1, 2, 3]],
    "split.corp.example": [[93, 184, 216, 34], [192, 168, 1, 4]],
    "overlay.corp.example": [[100, 100, 1, 1]],
])

let tabScope = UUID()

func tabURL(_ value: String) -> URL { URL(string: value)! }

import Foundation
import Network
import Testing
@testable import MyTermRemote

actor BrowserFrameRecorder {
    var frames: [BrowserTunnelParameters] = []
    private let closed = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    func append(_ frame: BrowserTunnelParameters) {
        frames.append(frame)
        if frame.action == .close { closed.continuation.yield() }
    }
    func waitUntilClosed() async {
        guard closes() == 0 else { return }
        var iterator = closed.stream.makeAsyncIterator()
        _ = await iterator.next()
    }
    func closes() -> Int { frames.filter { $0.action == .close }.count }
}

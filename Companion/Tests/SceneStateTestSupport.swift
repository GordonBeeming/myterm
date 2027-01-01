import Foundation
import ImageIO
import UniformTypeIdentifiers
import MyTermCore
import MyTermRemote
import XCTest
import UIKit
@testable import MyTermCompanion

// MARK: Live terminals

@MainActor
func sceneWithTerminals() -> (SceneModel, () -> [RecordingTerminalChannel]) {
    let scene = SceneModel()
    let box = ChannelBox()
    scene.terminalOpener = { _ in
        let channel = RecordingTerminalChannel()
        box.channels.append(channel)
        return SceneModel.OpenedTerminal(channel: channel, clientID: UUID())
    }
    return (scene, { box.channels })
}

final class ChannelBox { var channels: [RecordingTerminalChannel] = [] }

// MARK: Background grace

final class BackgroundTimeRecorder {
    var begun = 0
    var ended = 0
    var expire: (@MainActor () -> Void)?
}

@MainActor
func backgroundScene(graceEnds: Bool) -> (SceneModel, BackgroundTimeRecorder, TerminalRoute) {
    let (scene, _) = sceneWithTerminals()
    let recorder = BackgroundTimeRecorder()
    scene.beginBackgroundTime = { expired in
        recorder.begun += 1
        recorder.expire = expired
        return { recorder.ended += 1 }
    }
    if graceEnds { scene.backgroundGraceSleep = { _ in } }
    else {
        // A grace period that never ends by itself: nothing is sent on the stream, which finishes
        // only when the scene cancels it.
        let (never, keep) = AsyncStream<Void>.makeStream()
        scene.backgroundGraceSleep = { _ in
            for await _ in never {}
            // The closure has to hold the continuation, or the stream finishes straight away.
            _ = keep
            try Task.checkCancellation()
        }
    }
    let route = testTerminalRoute()
    scene.attach(route)
    return (scene, recorder, route)
}

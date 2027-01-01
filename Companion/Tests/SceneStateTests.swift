import Foundation
import ImageIO
import UniformTypeIdentifiers
import MyTermCore
import MyTermRemote
import XCTest
import UIKit
@testable import MyTermCompanion

@MainActor
final class SceneStateTests: XCTestCase {
    func testSceneReleasesSynchronouslyInsideTaskLocalScope() {
        weak var releasedScene: SceneModel?
        SceneLifetimeContext.$marker.withValue(1) {
            autoreleasepool {
                let scene = SceneModel()
                releasedScene = scene
                XCTAssertNotNil(releasedScene)
            }
        }
        XCTAssertNil(releasedScene)
    }

    func testReturningToATerminalScreenRestoresBothVisiblePanes() {
        let scene = SceneModel()
        let connectionID = testConnection()
        let primary = testTerminalRoute(connectionID: connectionID)
        let secondary = testTerminalRoute(connectionID: connectionID)
        scene.secondaryTerminal = secondary
        scene.terminalStates.removeAll()

        XCTAssertEqual(scene.terminalScreenRoutes(primary, includesSecondary: true), [primary, secondary])
        XCTAssertEqual(scene.terminalScreenRoutes(primary, includesSecondary: false), [primary])
        scene.secondaryTerminal = primary
        XCTAssertEqual(scene.terminalScreenRoutes(primary, includesSecondary: true), [primary])
    }

    func testCancelledUploadCancelsDetachedImagePreparation() async throws {
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }
        let data = try XCTUnwrap(photo.pngData())
        let work = Task { try await CompanionImagePreparation.prepareForUpload(data) }
        work.cancel()
        do {
            _ = try await work.value
            XCTFail("Cancelled preparation must not return an image")
        } catch is CancellationError {
            // Cancellation reaches the worker before even a small photo is prepared.
        }
    }

    func testImagePreparationPreservesPNGAndJPEGAndRejectsInvalidOrOversizedData() throws {
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }
        let png = try XCTUnwrap(photo.pngData())
        let jpeg = try XCTUnwrap(photo.jpegData(compressionQuality: 0.8))
        XCTAssertEqual(try CompanionImagePreparation.prepare(png).data, png)
        XCTAssertEqual(try CompanionImagePreparation.prepare(jpeg).data, jpeg)
        XCTAssertThrowsError(try CompanionImagePreparation.prepare(Data("not an image".utf8)))
        XCTAssertThrowsError(try CompanionImagePreparation.prepare(Data()))
        var oversized = png
        oversized.append(Data(repeating: 0, count: RemoteImageChunkPayload.maximumTotalBytes))
        let resized = try CompanionImagePreparation.prepare(oversized)
        XCTAssertEqual(resized.contentType, .png, "Resizing must retain PNG transparency")
        XCTAssertLessThanOrEqual(resized.data.count, RemoteImageChunkPayload.maximumTotalBytes)
        XCTAssertThrowsError(try CompanionImagePreparation.prepare(Data(repeating: 0, count: 32 * 1_024 * 1_024 + 1)))
    }

    func testDetailedLargeJPEGIsCompressedUntilItFitsTheUploadLimit() throws {
        let size = 3500
        var pixels = Data(count: size * size * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let words = buffer.bindMemory(to: UInt64.self)
            var seed: UInt64 = 0x123456789abcdef
            for index in words.indices {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                words[index] = seed | 0xff000000ff000000
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let image = try XCTUnwrap(CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let jpeg = try XCTUnwrap(UIImage(cgImage: image).jpegData(compressionQuality: 0.95))
        XCTAssertLessThanOrEqual(jpeg.count, 32 * 1_024 * 1_024)
        XCTAssertGreaterThan(jpeg.count, RemoteImageChunkPayload.maximumTotalBytes)
        let prepared = try CompanionImagePreparation.prepare(jpeg)
        XCTAssertEqual(prepared.contentType, .jpeg)
        XCTAssertLessThanOrEqual(prepared.data.count, RemoteImageChunkPayload.maximumTotalBytes)
        XCTAssertNotNil(UIImage(data: prepared.data))
    }

    func testPhotoPickerHEICIsConvertedToAcceptedJPEG() throws {
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = true
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(photo.cgImage), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let prepared = try CompanionImagePreparation.prepare(data as Data)
        XCTAssertEqual(prepared.contentType, .jpeg)
        XCTAssertTrue(prepared.data.starts(with: [0xff, 0xd8, 0xff]))
        XCTAssertNotNil(UIImage(data: prepared.data))
    }

    func testClipboardImagePasteRequiresControlAndUsesPNG() throws {
        let view = ClipboardTerminalView(frame: .zero)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let clipboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: clipboard.name) }
        view.clipboard = clipboard
        clipboard.image = image
        var pasted: Data?
        view.onPasteImage = { pasted = $0 }
        view.acceptsUserInput = false
        view.paste(nil)
        XCTAssertNil(pasted)
        view.acceptsUserInput = true
        view.paste(nil)
        XCTAssertTrue(pasted?.starts(with: [0x89, 0x50, 0x4e, 0x47]) == true)
        pasted = nil
        clipboard.items = [["public.utf8-plain-text": "text with a preview",
                            "public.png": try XCTUnwrap(image.pngData())]]
        view.paste(nil)
        XCTAssertNil(pasted)

        view.canMaximise = true
        let command = view.keyCommands?.first { $0.input == "\r" && $0.modifierFlags == [.command, .shift] }
        XCTAssertTrue(command?.wantsPriorityOverSystemBehavior == true)
        XCTAssertTrue(view.canPerformAction(try XCTUnwrap(command?.action), withSender: nil))
    }

    func testSelectingWorkspaceUsesDetailRootWithoutPushingDuplicate() {
        let scene = SceneModel()
        let workspaceID = UUID()
        scene.navigateToWorkspace(workspaceID)
        XCTAssertEqual(scene.selectedWorkspaceID, workspaceID)
        XCTAssertTrue(scene.path.isEmpty)
        scene.navigateToWorkspace(workspaceID)
        XCTAssertTrue(scene.path.isEmpty)
    }

    func testNativeConnectionLossPreservesDisplayAndDisablesWritesUntilResynchronized() throws {
        let state = TerminalSurfaceState(route: testTerminalRoute(connectionID: testConnection()))
        let client = UUID()
        let controller = NativeTerminalWire.Controller(owner: client, revision: 7, ownerConnected: true)
        let checkpoint = Data([1, 2, 3])
        state.presentNativeCheckpoint(checkpoint, sequence: 30, generation: UUID())
        state.applyNativeControl(controller, ownClient: client)
        state.finishNativeCheckpoint(ownClient: client)
        XCTAssertFalse(state.ownsControl, "A fresh selection starts as a viewer even if this device owned the last connection.")
        state.beginNativeControlRequest(take: true)
        XCTAssertFalse(state.ownsControl, "Input stays disabled until the server confirms.")
        state.applyNativeControl(controller, ownClient: client)
        try state.appendNativeOutput(Data([4]))
        XCTAssertTrue(state.ownsControl)

        state.nativeConnectionInterrupted()

        XCTAssertTrue(state.isAwaitingCheckpoint)
        XCTAssertFalse(state.ownsControl)
        XCTAssertNil(state.nativeController)
        XCTAssertEqual(state.checkpoint, checkpoint)
        XCTAssertEqual(state.renderUpdates, [.output(Data([4]))])
    }

    func testNativeBacklogPreservesCachedDisplayWhileCheckpointFencesInput() throws {
        let state = TerminalSurfaceState(route: testTerminalRoute(connectionID: testConnection()))
        let client = UUID()
        let owner = NativeTerminalWire.Controller(owner: client, revision: 7, ownerConnected: true)
        let original = Data([1, 2, 3])
        state.beginNativeControlRequest(take: true)
        state.presentNativeCheckpoint(original, sequence: 30, generation: UUID())
        state.applyNativeControl(owner, ownClient: client)
        state.finishNativeCheckpoint(ownClient: client)
        XCTAssertTrue(state.ownsControl)
        try state.appendNativeOutput(Data([4]))
        XCTAssertThrowsError(try state.appendNativeOutput(Data(count: TerminalSurfaceState.maximumBufferedOutputBytes))) {
            XCTAssertEqual($0 as? RemoteError, .terminalOutputBehind)
        }
        let backlogAt = ContinuousClock.now
        XCTAssertTrue(state.suspendNativeForCheckpoint(now: backlogAt))

        XCTAssertTrue(state.isAwaitingCheckpoint)
        XCTAssertFalse(state.ownsControl)
        XCTAssertEqual(state.checkpoint, original)
        XCTAssertEqual(state.renderUpdates, [.output(Data([4]))])
        state.applyNativeControl(owner, ownClient: client)
        XCTAssertFalse(state.ownsControl)

        let replacement = Data([5])
        state.presentNativeCheckpoint(replacement, sequence: 40, generation: UUID())
        state.applyNativeControl(owner, ownClient: client)
        XCTAssertFalse(state.ownsControl)
        XCTAssertEqual(state.beginNativeCheckpointAcknowledgment(revision: state.checkpointRevision), 40)
        let appliedAt = backlogAt.advanced(by: .seconds(61))
        state.finishNativeCheckpoint(ownClient: client, now: appliedAt)
        XCTAssertTrue(state.ownsControl)
        XCTAssertEqual(state.checkpoint, replacement)
        XCTAssertTrue(state.renderUpdates.isEmpty)
        XCTAssertTrue(state.suspendNativeForCheckpoint(now: appliedAt.advanced(by: .seconds(5))))
        XCTAssertFalse(state.ownsControl)
    }

    func testRepeatedNativeBacklogNeedsExplicitRetryAfterRecoveryStops() {
        let state = TerminalSurfaceState(route: testTerminalRoute(connectionID: testConnection()))
        let client = UUID()
        let backlogAt = ContinuousClock.now
        XCTAssertTrue(state.suspendNativeForCheckpoint(now: backlogAt))
        state.presentNativeCheckpoint(Data([1]), sequence: 30, generation: UUID())
        XCTAssertEqual(state.beginNativeCheckpointAcknowledgment(revision: state.checkpointRevision), 30)
        state.finishNativeCheckpoint(ownClient: client, now: backlogAt)

        XCTAssertFalse(state.suspendNativeForCheckpoint(now: backlogAt.advanced(by: .seconds(4))))
        XCTAssertFalse(state.suspendNativeForCheckpoint(now: backlogAt.advanced(by: .seconds(60))))
        XCTAssertTrue(state.isAwaitingCheckpoint)
        XCTAssertEqual(state.checkpoint, Data([1]))

        state.prepareForReattachment()
        XCTAssertTrue(state.suspendNativeForCheckpoint())
    }

    func testNativeGeometryIsRenderedInOrderWithOutputAndInvalidatesStaleCompaction() throws {
        let state = TerminalSurfaceState(route: testTerminalRoute(connectionID: testConnection()))
        state.presentNativeCheckpoint(Data([1]), sequence: 0, generation: UUID())
        state.finishNativeCheckpoint(ownClient: UUID())
        try state.appendNativeOutput(Data([2]))
        let beforeResize = state.sequence
        try state.appendNativeGeometry(columns: 90, rows: 28)
        XCTAssertFalse(state.compactRenderedOutput(checkpoint: Data([3]), sequence: beforeResize,
                                                   revision: state.checkpointRevision))
        try state.appendNativeOutput(Data([4]))
        XCTAssertEqual(state.renderUpdates, [.output(Data([2])), .geometry(columns: 90, rows: 28), .output(Data([4]))])
    }

    func testWorkspaceSelectionPreservesNotificationTerminalAndBrowserRoutes() {
        let scene = SceneModel()
        let connectionID = testConnection()
        let terminal = testTerminalRoute(connectionID: connectionID)
        scene.path = [.terminal(terminal)]
        scene.navigateToWorkspace(terminal.workspaceID)
        XCTAssertEqual(scene.path, [.terminal(terminal)])

        let browser = BrowserRoute(connectionID: connectionID,
                                   workspaceID: terminal.workspaceID,
                                   groupID: UUID(), tabID: UUID(),
                                   title: "Docs", url: nil)
        scene.path = [.browser(browser)]
        scene.navigateToWorkspace(browser.workspaceID)
        XCTAssertEqual(scene.path, [.browser(browser)])

        let otherWorkspace = UUID()
        scene.navigateToWorkspace(otherWorkspace)
        XCTAssertTrue(scene.path.isEmpty)
        XCTAssertEqual(scene.selectedWorkspaceID, otherWorkspace)
    }

    // MARK: Native screen state

    private func liveState(client: UUID = UUID()) -> TerminalSurfaceState {
        let state = TerminalSurfaceState(route: testTerminalRoute())
        state.presentNativeCheckpoint(Data([1]), sequence: 0, generation: UUID())
        state.finishNativeCheckpoint(ownClient: client)
        return state
    }

    func testRenderedOutputCompactionRejectsStaleRenderAndPreservesControl() throws {
        let state = liveState()
        try state.appendNativeOutput(Data([2]))
        state.ownsControl = true
        let revision = state.checkpointRevision
        XCTAssertFalse(state.compactRenderedOutput(checkpoint: Data([3]), sequence: 0, revision: revision))
        XCTAssertTrue(state.compactRenderedOutput(checkpoint: Data([3]), sequence: 1, revision: revision))
        XCTAssertTrue(state.ownsControl)
        XCTAssertEqual(state.bufferedOutputBytes, 0)
        XCTAssertEqual(state.checkpoint, Data([3]))
    }

    func testCompactionFailureKeepsDisplayAndControlUntilNewCheckpoint() throws {
        let state = liveState()
        let bytes = Data(repeating: 2, count: 1_024 * 1_024)
        try state.appendNativeOutput(bytes)
        state.ownsControl = true
        XCTAssertTrue(state.needsOutputCompaction)
        state.recordCompactionFailure()
        XCTAssertFalse(state.needsOutputCompaction)
        XCTAssertTrue(state.ownsControl)
        XCTAssertEqual(state.renderUpdates, [.output(bytes)])
        state.presentNativeCheckpoint(Data([1]), sequence: 0, generation: UUID())
        state.finishNativeCheckpoint(ownClient: UUID())
        try state.appendNativeOutput(bytes)
        XCTAssertTrue(state.needsOutputCompaction)
    }

    // MARK: Live terminals

    private func sceneWithTerminals() -> (SceneModel, () -> [RecordingTerminalChannel]) {
        let scene = SceneModel()
        let box = ChannelBox()
        scene.terminalOpener = { _ in
            let channel = RecordingTerminalChannel()
            box.channels.append(channel)
            return SceneModel.OpenedTerminal(channel: channel, clientID: UUID())
        }
        return (scene, { box.channels })
    }

    private final class ChannelBox { var channels: [RecordingTerminalChannel] = [] }

    private func settle(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    func testVisiblePanesFromSeveralServersEachHoldATerminalUntilTheyLeave() async throws {
        let (scene, channels) = sceneWithTerminals()
        let routes = (0..<4).map { testTerminalRoute(connectionID: testConnection(serverID: "server-\($0 % 2)")) }
        let owner = UUID()
        scene.configureVisibleWorkspaceTerminals(routes, ownerID: owner)
        XCTAssertEqual(scene.liveTerminalIDs, Set(routes.map(\.id)))
        try await settle { channels().count == 4 }

        scene.configureVisibleWorkspaceTerminals(Array(routes.prefix(2)), ownerID: owner)
        XCTAssertEqual(scene.liveTerminalIDs, Set(routes.prefix(2).map(\.id)))
        try await settle { channels().filter(\.isClosed).count == 2 }
    }

    func testAStaleWorkspaceOwnerCannotClearItsReplacement() {
        let (scene, _) = sceneWithTerminals()
        let first = testTerminalRoute(), replacement = testTerminalRoute()
        let firstOwner = UUID()
        scene.configureVisibleWorkspaceTerminals([first], ownerID: firstOwner)
        scene.configureVisibleWorkspaceTerminals([replacement], ownerID: UUID())
        scene.clearVisibleWorkspaceTerminals(ownerID: firstOwner)
        XCTAssertEqual(scene.liveTerminalIDs, [replacement.id])
    }

    func testAScreenLeavingDoesNotDetachTheSameSessionStillShownInAPane() {
        let (scene, _) = sceneWithTerminals()
        let route = testTerminalRoute()
        scene.configureVisibleWorkspaceTerminals([route], ownerID: UUID())
        scene.attach(route)
        scene.terminalScreenDidDisappear(route, secondary: nil, includesSecondary: false)
        XCTAssertEqual(scene.liveTerminalIDs, [route.id])
    }

    func testALateDisappearanceKeepsTheTerminalOnScreen() {
        let (scene, _) = sceneWithTerminals()
        let route = testTerminalRoute()
        scene.path = [.terminal(route)]
        scene.attach(route)
        scene.terminalScreenDidDisappear(route, secondary: nil, includesSecondary: false)
        XCTAssertEqual(scene.liveTerminalIDs, [route.id])
    }

    func testClearingTheSecondTerminalDetachesIt() {
        let (scene, _) = sceneWithTerminals()
        let route = testTerminalRoute()
        scene.setSecondaryTerminal(route)
        scene.attach(route)
        scene.setSecondaryTerminal(nil)
        XCTAssertNil(scene.secondaryTerminal)
        XCTAssertTrue(scene.liveTerminalIDs.isEmpty)
    }

    func testSelectingAnotherPrimaryReplacesNavigationAndDetachesTheOld() {
        let (scene, _) = sceneWithTerminals()
        let current = testTerminalRoute(), replacement = testTerminalRoute()
        scene.path = [.terminal(current)]
        scene.attach(current)
        scene.selectPrimaryTerminal(replacement, replacing: current)
        XCTAssertEqual(scene.path, [.terminal(replacement)])
        XCTAssertEqual(scene.liveTerminalIDs, [replacement.id])
    }

    // MARK: Background grace

    private final class BackgroundTimeRecorder {
        var begun = 0
        var ended = 0
        var expire: (@MainActor () -> Void)?
    }

    private func backgroundScene(graceEnds: Bool) -> (SceneModel, BackgroundTimeRecorder, TerminalRoute) {
        let (scene, _) = sceneWithTerminals()
        let recorder = BackgroundTimeRecorder()
        scene.beginBackgroundTime = { expired in
            recorder.begun += 1
            recorder.expire = expired
            return { recorder.ended += 1 }
        }
        if graceEnds { scene.backgroundGraceSleep = { _ in } }
        else { scene.backgroundGraceSleep = { _ in try await Task.sleep(for: .seconds(3_600)) } }
        let route = testTerminalRoute()
        scene.attach(route)
        return (scene, recorder, route)
    }

    func testComingBackInsideTheGracePeriodKeepsTheTerminal() async {
        let (scene, recorder, route) = backgroundScene(graceEnds: false)
        await scene.sceneDidEnterBackground()
        XCTAssertTrue(scene.isInBackgroundGrace)
        XCTAssertEqual(scene.liveTerminalIDs, [route.id])
        await scene.sceneDidBecomeActive()
        XCTAssertFalse(scene.isInBackgroundGrace)
        XCTAssertEqual(scene.liveTerminalIDs, [route.id])
        XCTAssertEqual(recorder.ended, 1)
    }

    func testTheTerminalClosesWhenTheGracePeriodEndsAndReopensOnReturn() async throws {
        let (scene, recorder, route) = backgroundScene(graceEnds: true)
        await scene.sceneDidEnterBackground()
        try await settle { !scene.isInBackgroundGrace && recorder.ended == 1 }
        XCTAssertTrue(scene.liveTerminalIDs.isEmpty)
        await scene.sceneDidBecomeActive()
        XCTAssertEqual(scene.liveTerminalIDs, [route.id])
    }

    func testTheTerminalClosesWhenIOSTakesTheBackgroundTimeBack() async throws {
        let (scene, recorder, _) = backgroundScene(graceEnds: false)
        await scene.sceneDidEnterBackground()
        try XCTUnwrap(recorder.expire)()
        try await settle { recorder.ended == 1 }
        XCTAssertTrue(scene.liveTerminalIDs.isEmpty)
    }

    func testASecondBackgroundNoticeDoesNotStartASecondGracePeriod() async {
        let (scene, recorder, _) = backgroundScene(graceEnds: false)
        await scene.sceneDidEnterBackground()
        await scene.sceneDidEnterBackground()
        XCTAssertEqual(recorder.begun, 1)
        await scene.sceneDidBecomeActive()
        XCTAssertEqual(recorder.ended, 1)
    }
}

/// Covers the state behind "Restoring terminal…". The pane showed that message whenever
/// `isAwaitingCheckpoint` was set, including when the connection was down or the restore had already
/// failed, so a dead terminal looked like a busy one.
@MainActor
final class TerminalRestoreStateTests: XCTestCase {
    func testOnlyApplesSuccessPageCountsAsInternet() {
        let success = Data("<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>".utf8)
        XCTAssertTrue(InternetProbe.reachedInternet(data: success, statusCode: 200))
        XCTAssertFalse(InternetProbe.reachedInternet(data: success, statusCode: 302))
        XCTAssertFalse(InternetProbe.reachedInternet(data: Data("<html>Sign in to Wi-Fi</html>".utf8), statusCode: 200))
        XCTAssertFalse(InternetProbe.reachedInternet(data: nil, statusCode: nil))
    }

    private func startedGeneration(_ request: DeviceInternetState.ProbeRequest,
                                   file: StaticString = #filePath, line: UInt = #line) -> Int? {
        guard case .start(let generation) = request else {
            XCTFail("Expected a check to start, got \(request)", file: file, line: line)
            return nil
        }
        return generation
    }

    private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    func testAFailedCheckOnAJoinedNetworkMeansNoInternet() throws {
        var state = DeviceInternetState()
        let generation = try XCTUnwrap(startedGeneration(state.requestProbe(now: at(0))))
        state.finishProbe(generation: generation, reachedInternet: false)
        XCTAssertTrue(state.isOffline)
        state.relayReached()
        XCTAssertFalse(state.isOffline)
    }

    func testAWorkingInternetLeavesTheFaultWithTheRelay() throws {
        var state = DeviceInternetState()
        let generation = try XCTUnwrap(startedGeneration(state.requestProbe(now: at(0))))
        state.finishProbe(generation: generation, reachedInternet: true)
        XCTAssertFalse(state.isOffline)
    }

    func testACheckThatStartedBeforeTheRelayAnsweredCannotMarkTheDeviceOffline() throws {
        var state = DeviceInternetState()
        let generation = try XCTUnwrap(startedGeneration(state.requestProbe(now: at(0))))
        state.relayReached()
        state.finishProbe(generation: generation, reachedInternet: false)
        XCTAssertFalse(state.isOffline)
    }

    func testAFailureInsideTheIntervalGetsOneCheckWhenItEnds() throws {
        var state = DeviceInternetState()
        let first = try XCTUnwrap(startedGeneration(state.requestProbe(now: at(0))))
        state.finishProbe(generation: first, reachedInternet: true)
        XCTAssertEqual(state.requestProbe(now: at(5)), .deferred(until: at(10)))
        XCTAssertEqual(state.requestProbe(now: at(6)), DeviceInternetState.ProbeRequest.none)
        let deferred = try XCTUnwrap(state.deferredProbeDue(now: at(10)))
        state.finishProbe(generation: deferred, reachedInternet: false)
        XCTAssertTrue(state.isOffline)
    }

    func testAPutOffCheckIsDroppedWhenTheRelayAnswersFirst() throws {
        var state = DeviceInternetState()
        _ = try XCTUnwrap(startedGeneration(state.requestProbe(now: at(0))))
        XCTAssertEqual(state.requestProbe(now: at(5)), .deferred(until: at(10)))
        state.relayReached()
        XCTAssertNil(state.deferredProbeDue(now: at(10)))
    }

    func testNoCheckRunsWithoutANetwork() {
        var state = DeviceInternetState()
        state.pathChanged(satisfied: false)
        XCTAssertTrue(state.isOffline)
        XCTAssertEqual(state.requestProbe(now: at(100)), DeviceInternetState.ProbeRequest.none)
        XCTAssertNil(state.deferredProbeDue(now: at(110)))
    }

    func testANewNetworkForgetsTheLastFailedCheck() throws {
        var state = DeviceInternetState()
        let generation = try XCTUnwrap(startedGeneration(state.requestProbe(now: at(0))))
        state.finishProbe(generation: generation, reachedInternet: false)
        state.pathChanged(satisfied: true)
        XCTAssertFalse(state.isOffline)
        XCTAssertNotNil(startedGeneration(state.requestProbe(now: at(1))))
    }

    func testReattachmentClearsAStaleFailure() {
        let state = TerminalSurfaceState(route: testTerminalRoute())
        state.recordRestoreFailure("gone wrong")

        state.prepareForReattachment()

        XCTAssertNil(state.restoreFailure, "A cached surface must not come back wearing an old error")
        XCTAssertTrue(state.isAwaitingCheckpoint)
    }

    func testACheckpointClearsTheFailureAndStopsAwaiting() {
        let state = TerminalSurfaceState(route: testTerminalRoute())
        state.recordRestoreFailure("gone wrong")

        state.presentNativeCheckpoint(Data([1]), sequence: 3, generation: UUID())
        state.finishNativeCheckpoint(ownClient: UUID())

        XCTAssertNil(state.restoreFailure)
        XCTAssertFalse(state.isAwaitingCheckpoint)
    }
}

private enum SceneLifetimeContext {
    @TaskLocal static var marker = 0
}

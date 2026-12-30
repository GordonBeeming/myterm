import Foundation
import MyTermCore
import XCTest

final class RemoteProjectionTests: XCTestCase {
    func testLegacyProjectionDecodesWithoutAdaptiveLayoutFields() throws {
        let workspaceID = UUID()
        let groupID = UUID()
        let data = Data(#"{"folders":[],"workspaces":[{"id":"\#(workspaceID.uuidString)","title":"Legacy","isPinned":false,"groups":[{"id":"\#(groupID.uuidString)","tabs":[]}]}]}"#.utf8)

        let projection = try JSONDecoder().decode(RemoteWorkspaceProjection.self, from: data)

        let workspace = try XCTUnwrap(projection.workspaces.first)
        XCTAssertNil(workspace.layout)
        XCTAssertNil(workspace.focusedGroupID)
        XCTAssertNil(workspace.groups.first?.selectedTabID)
    }

    func testAdaptivePaneLayoutRoundTripsOnlyIdentifiersAndGeometry() throws {
        let first = TabGroupID()
        let second = TabGroupID()
        let layout = RemotePaneLayout.split(
            id: SplitNodeID(), orientation: .horizontal,
            children: [.group(first), .group(second)], weights: [0.35, 0.65]
        )
        let workspace = RemoteWorkspaceItem(
            id: WorkspaceID(), title: "Adaptive", folderID: nil, isPinned: false,
            color: nil, emoji: nil, layout: layout, focusedGroupID: second,
            groups: [
                RemoteTabGroupProjection(id: first, selectedTabID: TabID(), tabs: []),
                RemoteTabGroupProjection(id: second, selectedTabID: TabID(), tabs: []),
            ]
        )

        let encoded = try JSONEncoder().encode(workspace)
        let decoded = try JSONDecoder().decode(RemoteWorkspaceItem.self, from: encoded)

        XCTAssertEqual(decoded, workspace)
        XCTAssertEqual(decoded.layout?.orderedGroupIDs, [first, second])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let layoutObject = try XCTUnwrap(object["layout"] as? [String: Any])
        XCTAssertNil(layoutObject["tabs"])
        XCTAssertNil(layoutObject["terminalSessionID"])
    }

    func testProjectionFromAnOlderHostDecodesWithoutConversationFields() throws {
        let data = Data(#"{"folders":[],"workspaces":[{"id":"\#(UUID().uuidString)","title":"Old","isPinned":false,"groups":[{"id":"\#(UUID().uuidString)","tabs":[{"id":"\#(UUID().uuidString)","title":"zsh","kind":"terminal"}]}]}]}"#.utf8)

        let projection = try JSONDecoder().decode(RemoteWorkspaceProjection.self, from: data)

        XCTAssertNil(projection.offersConversations)
        XCTAssertNil(projection.conversationsOmitted)
        let tab = try XCTUnwrap(projection.workspaces.first?.groups.first?.tabs.first)
        XCTAssertNil(tab.conversation)
        XCTAssertFalse(tab.isConversation)
    }

    func testConversationTabsRoundTripBoundAndUnbound() throws {
        for conversationID in ["conv-1", nil] {
            let tab = RemoteTabProjection(
                id: TabID(), title: "Chat", kind: .conversation, terminalSessionID: nil,
                conversation: RemoteConversationProjection(
                    conversationID: conversationID, agent: .codex, baseFolder: "/src", folder: "/src/app"))
            let projection = RemoteWorkspaceProjection(
                folders: [],
                workspaces: [RemoteWorkspaceItem(
                    id: WorkspaceID(), title: "Work", folderID: nil, isPinned: false, color: nil, emoji: nil,
                    groups: [RemoteTabGroupProjection(id: TabGroupID(), tabs: [tab])])],
                offersConversations: true, conversationsOmitted: false)

            let decoded = try JSONDecoder().decode(
                RemoteWorkspaceProjection.self, from: JSONEncoder().encode(projection))

            XCTAssertEqual(decoded, projection)
            XCTAssertEqual(decoded.workspaces.first?.groups.first?.tabs.first?.isConversation, true)
        }
    }

    func testConversationAttachPayloadAndResultRoundTrip() throws {
        let longest = String(repeating: "a", count: RemoteConversationAttachPayload.maximumConversationIDBytes)
        for payload in [
            RemoteConversationAttachPayload(conversationID: "conv-1"),
            RemoteConversationAttachPayload(conversationID: longest, replacing: longest),
        ] {
            XCTAssertEqual(
                try JSONDecoder().decode(
                    RemoteConversationAttachPayload.self, from: JSONEncoder().encode(payload)),
                payload)
        }
        let result = RemoteConversationAttachResult(
            workspaceID: WorkspaceID(), groupID: TabGroupID(), tabID: TabID())
        XCTAssertEqual(
            try JSONDecoder().decode(RemoteConversationAttachResult.self, from: JSONEncoder().encode(result)),
            result)
    }

    func testConversationAttachPayloadRejectsEmptyAndOversizedIDs() throws {
        // 129 two-byte characters pass a character count but not the byte limit.
        let oversized = String(repeating: "é", count: 129)
        for payload in [
            RemoteConversationAttachPayload(conversationID: ""),
            RemoteConversationAttachPayload(conversationID: oversized),
            RemoteConversationAttachPayload(conversationID: "conv-1", replacing: ""),
            RemoteConversationAttachPayload(conversationID: "conv-1", replacing: oversized),
        ] {
            let data = try JSONEncoder().encode(payload)
            XCTAssertThrowsError(try JSONDecoder().decode(RemoteConversationAttachPayload.self, from: data))
        }
    }
}

import Foundation
import Testing
@testable import MyTermRemote

private let base = layout(workspace("w1", [("g1", ["a", "b", "c"])]), workspace("w2", [("g2", ["d"])]))

private func merge(_ local: AccountLayout, _ remote: AccountLayout, from: AccountLayout = base) -> AccountLayout {
    AccountLayout.merge(base: from, local: local, remote: remote)
}

@Test func mergeKeepsBothSidesEditsAndAdditions() {
    var local = base, remote = base
    local.workspaces[0].title = "Renamed here"
    local.editTabs(0, 0) { $0.append(tab("mine")) }
    remote.workspaces[0].emoji = "x"
    remote.editTabs(0, 0) { $0[1].customTitle = "theirs" }
    remote.editTabs(1, 0) { $0.append(tab("theirs")) }
    let merged = merge(local, remote)
    #expect(merged.workspaces[0].title == "Renamed here")
    #expect(merged.workspaces[0].emoji == "x")
    #expect(merged.workspaces[0].groups[0].tabs[1].customTitle == "theirs")
    #expect(merged.shape == "w1:g1[a,b,c,mine]; w2:g2[d,theirs]")
}

@Test func mergeDeletesOnlyWhatTheOtherSideLeftAlone() {
    var local = base, remote = base
    local.editTabs(0, 0) { $0.removeAll { $0.id == "a" || $0.id == "b" } }
    remote.editTabs(0, 0) { $0[1].title = "still wanted" }
    for merged in [merge(local, remote), merge(remote, local)] {
        #expect(merged.shape == "w1:g1[b,c]; w2:g2[d]")
        #expect(merged.workspaces[0].groups[0].tabs[0].title == "still wanted")
    }
}

@Test func mergeDeletesAnUntouchedWorkspaceAndKeepsAnEditedOne() {
    var local = base, remote = base
    local.workspaces.removeAll { $0.id == "w2" }
    #expect(merge(local, remote).shape == "w1:g1[a,b,c]")
    #expect(merge(remote, local).shape == "w1:g1[a,b,c]")

    remote.editTabs(1, 0) { $0.append(tab("new")) }
    // The tab added there survives; the one only deleted stays deleted.
    #expect(merge(local, remote).shape == "w1:g1[a,b,c]; w2:g2[new]")
    #expect(merge(remote, local).shape == "w1:g1[a,b,c]; w2:g2[new]")

    var renamed = base
    renamed.workspaces[1].title = "Kept"
    #expect(merge(local, renamed).shape == "w1:g1[a,b,c]; w2:g2[d]")
    #expect(merge(renamed, local).shape == "w1:g1[a,b,c]; w2:g2[d]")
}

@Test func mergeMovesATabBetweenWorkspacesOnce() {
    var local = base, remote = base
    local.editTabs(0, 0) { $0.removeAll { $0.id == "b" } }
    local.editTabs(1, 0) { $0.append(tab("b")) }
    remote.editTabs(0, 0) { $0[1].title = "renamed while moving" }
    for merged in [merge(local, remote), merge(remote, local)] {
        #expect(merged.shape == "w1:g1[a,c]; w2:g2[d,b]")
        #expect(merged.workspaces[1].groups[0].tabs[1].title == "renamed while moving")
    }
}

@Test func mergeKeepsAMovedTabTheOtherSideClosed() {
    var local = base, remote = base
    local.editTabs(0, 0) { $0.removeAll { $0.id == "b" } }
    local.editTabs(1, 0) { $0.append(tab("b")) }
    remote.editTabs(0, 0) { $0.removeAll { $0.id == "b" } }
    #expect(merge(local, remote).shape == "w1:g1[a,c]; w2:g2[d,b]")
    #expect(merge(remote, local).shape == "w1:g1[a,c]; w2:g2[d,b]")
}

@Test func mergeTakesTheOrderOfTheSideThatReordered() {
    var local = base, remote = base
    remote.editTabs(0, 0) { $0 = [$0[2], $0[0], $0[1]] }
    local.editTabs(0, 0) { $0.insert(tab("mine"), at: 1) }
    #expect(merge(local, remote).shape == "w1:g1[c,a,mine,b]; w2:g2[d]")
    #expect(merge(remote, local).shape == "w1:g1[c,a,mine,b]; w2:g2[d]")

    var other = base
    other.workspaces.swapAt(0, 1)
    #expect(merge(base, other).workspaces.map(\.id) == ["w2", "w1"])
    #expect(merge(other, base).workspaces.map(\.id) == ["w2", "w1"])
}

@Test func mergeKeepsBothNewSplits() throws {
    var local = base, remote = base
    local.workspaces[1] = workspace("w2", [("g2", ["d"]), ("gl", ["l"])])
    remote.workspaces[1] = workspace("w2", [("g2", ["d"]), ("gr", ["r"])])
    let merged = merge(local, remote)
    #expect(merged.shape == "w1:g1[a,b,c]; w2:g2[d] gl[l] gr[r]")
    #expect(merged.workspaces[1].layout.groupIDs == ["g2", "gl", "gr"])
    guard case .split(_, _, let weights, let children) = merged.workspaces[1].layout else {
        Issue.record("Expected a split")
        return
    }
    #expect(weights.count == children.count)
}

@Test func mergeCollapsesASplitWhoseGroupWasClosed() {
    let start = layout(workspace("w", [("g1", ["a"]), ("g2", ["b"])]))
    var local = start
    local.workspaces[0] = workspace("w", [("g1", ["a"])])
    let merged = merge(local, start, from: start)
    #expect(merged.workspaces[0].layout == .group("g1"))
    #expect(merged.shape == "w:g1[a]")
}

@Test func mergeLeavesOneEmptyGroupWhenBothSidesClosedDifferentTabs() {
    let start = layout(workspace("w", [("g", ["a", "b"])]))
    var local = start, remote = start
    local.editTabs(0, 0) { $0.removeFirst() }
    remote.editTabs(0, 0) { $0.removeLast() }
    let merged = merge(local, remote, from: start)
    #expect(merged.shape == "w:g[]")
    #expect(merged.workspaces[0].layout == .group("g"))
}

@Test func mergeHandlesServersFoldersAndSnippetsByID() {
    var start = base
    start.servers = [.init(id: "s1", name: "Mac", platform: "macos", signingKey: "k")]
    start.folders = [.init(id: "f1", title: "One"), .init(id: "f2", title: "Two", order: 1)]
    var local = start, remote = start
    local.folders.removeFirst()
    local.servers[0].name = "Laptop"
    remote.servers.append(.init(id: "s2", name: "Box", platform: "linux", signingKey: "k2"))
    remote.folders[1].color = "red"
    remote.snippets.append(.init(id: "n", title: "T", text: "ls"))
    let merged = merge(local, remote, from: start)
    #expect(merged.servers.map(\.name) == ["Laptop", "Box"])
    #expect(merged.folders.map(\.id) == ["f2"])
    #expect(merged.folders[0].color == "red")
    #expect(merged.snippets.map(\.id) == ["n"])
}

@Test func mergeOfTwoFirstCopiesKeepsEverything() {
    let merged = merge(layout(workspace("a", [("ga", ["1"])])), layout(workspace("b", [("gb", ["2"])])),
                       from: AccountLayout())
    #expect(Set(merged.workspaces.map(\.id)) == ["a", "b"])
}

@Test func browserPoliciesMergeByEndpointAndConcurrentDenialWins() {
    let start = layout(workspace("w", [("g", ["t"])]))
    var local = start, remote = start
    local.workspaces[0].browserPolicies["mac-a"] = .init(allowed: true, profileID: "profile-a")
    remote.workspaces[0].browserPolicies["mac-b"] = .init(allowed: true, profileID: "profile-b")
    var merged = merge(local, remote, from: start)
    #expect(merged.workspaces[0].browserPolicies["mac-a"]?.profileID == "profile-a")
    #expect(merged.workspaces[0].browserPolicies["mac-b"]?.profileID == "profile-b")

    var basePolicy = start
    basePolicy.workspaces[0].browserPolicies["mac-a"] = .init(allowed: true, profileID: "profile-a")
    local = basePolicy; remote = basePolicy
    local.workspaces[0].browserPolicies["mac-a"] = .init(allowed: false, profileID: "profile-a")
    remote.workspaces[0].browserPolicies["mac-a"] = .init(allowed: true, profileID: "profile-b")
    merged = merge(local, remote, from: basePolicy)
    #expect(merged.workspaces[0].browserPolicies["mac-a"]?.allowed == false)
    #expect(merged.workspaces[0].browserPolicies["mac-a"]?.profileID == "profile-b")

    var denied = basePolicy
    denied.workspaces[0].browserPolicies["mac-a"] = .init(allowed: false, profileID: "profile-a")
    local = denied
    local.workspaces[0].browserPolicies["mac-a"]?.allowed = true
    merged = merge(local, denied, from: denied)
    #expect(merged.workspaces[0].browserPolicies["mac-a"]?.allowed == true)
}

@Test func policyOnlyPublicationDoesNotReviveDeletedWorkspace() {
    let start = layout(workspace("w", [("g", ["t"])]))
    var local = start, remote = start
    local.workspaces.removeAll()
    remote.workspaces[0].browserPolicies["mac-a"] = .init(allowed: true, profileID: "profile-a")
    #expect(merge(local, remote, from: start).workspaces.isEmpty)
}

@Test func mobileBrowserFallbackRequiresExplicitMarkerAndMacPolicyWins() {
    let id = UUID()
    var value = layout(workspace(id.uuidString, [("g", [])]))
    #expect(value.browserProfileIDForNewMobileTab(workspaceID: id) == nil)
    value.workspaces[0].mobileBrowserFallback = true
    #expect(value.browserProfileIDForNewMobileTab(workspaceID: id) == id.uuidString)
    value.workspaces[0].browserPolicies["mac-b"] = .init(allowed: true, profileID: "mac-profile")
    #expect(value.browserProfileIDForNewMobileTab(workspaceID: id) == "mac-profile")
    value.workspaces[0].browserPolicies["mac-a"] = .init(allowed: false, profileID: "mac-profile")
    #expect(value.browserProfileIDForNewMobileTab(workspaceID: id) == "mac-profile")
    #expect(!value.browserSharingAllowed(profileID: "mac-profile"))
}

@Test func mobileProfileIsWorkspaceScopedAndProfileDenialsSurviveProfileChanges() {
    let first = UUID()
    let second = UUID()
    let tabID = UUID()
    var value = layout(workspace(first.uuidString, [("g1", [tabID.uuidString])]),
                       workspace(second.uuidString, [("g2", [UUID().uuidString])]))
    value.workspaces[0].groups[0].tabs[0].kind = .browser
    value.workspaces[0].browserPolicies["z-endpoint"] = .init(allowed: true, profileID: "PROFILE-A")
    value.workspaces[1].browserPolicies["a-endpoint"] = .init(allowed: true, profileID: "PROFILE-B")
    #expect(value.browserProfileIDForNewMobileTab(workspaceID: first) == "PROFILE-A")
    value.workspaces[0].groups[0].tabs[0].profileID = "profile-b"
    value.workspaces[0].browserPolicies["z-endpoint"] = .init(allowed: true, profileID: "profile-b")
    value.workspaces[0].browserPolicies["a-endpoint"] = .init(allowed: false, profileID: "PROFILE-B")
    #expect(value.browserSharingAllowed(tabID: tabID) == false)
    #expect(value.browserSharingAllowed(profileID: "profile-b") == false)
}

@Test func legacyMobileWorkspaceStaysPendingUntilExplicitFallbackConsent() {
    let workspaceID = UUID()
    let tabID = UUID()
    var value = layout(workspace(workspaceID.uuidString, [("g", [tabID.uuidString])]))
    value.workspaces[0].groups[0].tabs[0].kind = .browser
    #expect(value.browserSharingPending(tabID: tabID))
    #expect(!value.browserSharingAllowed(tabID: tabID))
    value.workspaces[0].mobileBrowserFallback = true
    #expect(!value.browserSharingPending(tabID: tabID))
    #expect(value.browserProfileIDForMobileTab(tabID: tabID) == workspaceID)
    #expect(value.browserSharingAllowed(tabID: tabID, profile: workspaceID))
}

@Test func existingTabKeepsSharingWithItsCurrentProfileAfterWorkspaceDefaultChanges() {
    let workspaceID = UUID()
    let tabID = UUID()
    let existingProfile = UUID()
    var value = layout(workspace(workspaceID.uuidString, [("g", [tabID.uuidString])]))
    value.workspaces[0].groups[0].tabs[0].kind = .browser
    value.workspaces[0].groups[0].tabs[0].profileID = existingProfile.uuidString
    value.workspaces[0].browserPolicies["mac-a"] = .init(allowed: true, profileID: UUID().uuidString)
    #expect(value.browserSharingAllowed(tabID: tabID, profile: existingProfile))
}

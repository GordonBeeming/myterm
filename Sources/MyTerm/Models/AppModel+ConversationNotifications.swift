import Foundation
import MyTermCore
import MyTermUI

/// Banners for conversations, under the same setting and permission as the terminals' agents.
extension AppModel {
    func watchForResumeFailures(in session: ConversationSession) {
        if session === conversations.session { conversationResumeFailures = [:] }
        trackResumeFailures(of: session)
    }

    private func trackResumeFailures(of session: ConversationSession) {
        withObservationTracking {
            noteResumeFailures(in: session)
        } onChange: { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session,
                      self.allConversationCoordinators.contains(where: { $0.session === session }) else { return }
                self.trackResumeFailures(of: session)
            }
        }
    }

    /// Posts when a conversation is seen to become one the server gave up on. The state is saved,
    /// so a change made while disconnected is still seen, and one already like that when first
    /// seen is left to its state line.
    private func noteResumeFailures(in session: ConversationSession) {
        let summaries = session.conversations
        let live = session.liveConversations
        let timelines = session.timelines
        guard case .ready = session.connection else { return }
        let listed = Dictionary(summaries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in Set(listed.keys).union(live) {
            let state: ConversationState?
            if live.contains(id) {
                state = timelines[id]?.state
            } else if session.isFollowing(id), session.subscriptionProblems[id] == nil {
                // Its log is on the way and is newer than the list may be.
                continue
            } else {
                state = listed[id]?.state
            }
            guard let state else { continue }
            let failed = state.couldNotResume
            if failed, conversationResumeFailures[id] == false, listed[id]?.archived != true {
                announceResumeFailure(id)
            }
            conversationResumeFailures[id] = failed
        }
    }

    private func announceResumeFailure(_ id: String) {
        guard agentNotifications.isEnabled,
              let coordinator = allConversationCoordinators.first(where: { $0.summary(for: id) != nil
                  || $0.session?.timelines[id] != nil }),
              let session = coordinator.session else { return }
        let locations = conversationLocations(id)
        guard !locations.contains(where: {
            isTabInFrontOfUser(workspaceID: $0.workspaceID, tabGroupID: $0.groupID, tabID: $0.tab.id)
        }) else { return }
        let summary = session.timelines[id]?.summary ?? coordinator.summary(for: id)
        let location = locations.first
        let workspace = location.flatMap { location in
            store.workspaces.first { $0.id == location.workspaceID }
        }
        agentNotificationPoster.post(ConversationNotification(
            agent: summary.map { ConversationWording.agentName($0.agent) } ?? "The agent",
            conversationID: id,
            conversationTitle: summary?.title ?? "",
            workspaceTitle: workspace?.displayTitle,
            workspaceID: workspace?.id,
            tabTitle: location.map { $0.tab.customTitle ?? $0.tab.automaticDisplayTitle },
            color: workspace.flatMap(notificationColor(for:)),
            naming: agentNotifications.naming))
    }

    /// A clicked banner: the tab showing the conversation, or a new one for it.
    func openNotifiedConversation(_ id: String) async {
        if let location = conversationLocations(id).first {
            revealTab(location.tab.id, in: location.workspaceID)
            return
        }
        if !allConversationCoordinators.contains(where: { $0.summary(for: id) != nil }) {
            // The click can be what launched the app, before its server has listed anything.
            _ = await conversations.waitForHost()
            observeConversationSummaries()
            do {
                _ = try await conversations.session?.list()
            } catch {
                errorDescription = "The conversation could not be opened: \(error.localizedDescription)"
                return
            }
        }
        if let summary = conversations.summary(for: id) {
            openExistingConversation(summary)
        } else if let remote = remoteConversations.coordinators.first(where: { $0.value.summary(for: id) != nil }),
                  let summary = remote.value.summary(for: id) {
            openExistingConversation(summary, on: remote.key)
        } else {
            errorDescription = "That conversation could not be found. It may have been archived."
        }
    }
}

import MyTermCore

/// Writes to the per-tab dictionaries and the inbox that skip a write which would change nothing.
///
/// `@Observable` notifies on every set, equal value or not, and every view that read the property
/// re-evaluates. Agent reports arrive with every tool call and repeat the same answer, so the
/// comparison has to happen before the write.
extension AppModel {
    func setIfChanged<Value: Equatable>(
        _ keyPath: ReferenceWritableKeyPath<AppModel, [TabID: Value]>,
        forTab tabID: TabID,
        to value: Value?
    ) {
        guard self[keyPath: keyPath][tabID] != value else { return }
        self[keyPath: keyPath][tabID] = value
    }

    /// Changes the inbox on a copy and assigns it back only when the copy differs, so a tab switch
    /// that had nothing to read does not notify the views watching the inbox.
    @discardableResult
    func updateAgentInbox<Result>(_ body: (inout AgentNotificationInbox) -> Result) -> Result {
        var updated = agentInbox
        let result = body(&updated)
        if updated != agentInbox { agentInbox = updated }
        return result
    }
}

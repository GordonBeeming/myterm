import Foundation
import MyTermCore
import Observation

/// The setup script path as it is being entered. It is stored without waiting for the field to
/// lose focus: at once when pasted or chosen, and shortly after typing stops.
@MainActor
@Observable
final class SetupScriptDraft {
    var text = "" {
        didSet {
            guard text != oldValue else { return }
            pending?.cancel()
            // More than one character at a time is a paste.
            if abs(text.count - oldValue.count) > 1 {
                saveIfComplete()
            } else {
                pending = Task { [weak self, pause] in
                    do { try await Task.sleep(for: pause) } catch { return }
                    self?.saveIfComplete()
                }
            }
        }
    }

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private let pause: Duration

    init(pause: Duration = .milliseconds(500)) {
        self.pause = pause
    }

    func attach(to model: AppModel) {
        self.model = model
        let saved = model.store.globalSettings.conversationSetupScript
        guard text != saved else { return }
        text = saved
        pending?.cancel()
    }

    /// Return, leaving the field or closing the window: the value is final, so a path that cannot
    /// be stored is reported.
    func commit() {
        pending?.cancel()
        guard let model, text != model.store.globalSettings.conversationSetupScript else { return }
        model.setConversationSetupScript(text)
    }

    /// Stores what could be a whole path. A half-typed relative one waits, without an error.
    private func saveIfComplete() {
        do { _ = try ConversationServerFiles.absoluteSetupScript(text) } catch { return }
        commit()
    }
}

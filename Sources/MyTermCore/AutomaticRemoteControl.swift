import Foundation

/// Take control automatically (#277): typing on a terminal that another device controls asks for
/// control, the same request as Take control. It is a per-device setting and off by default, because
/// without it control changes only through an explicit Take control or Release (#139).
public enum AutomaticRemoteControl {
    /// The `UserDefaults` key of the setting, on the Mac and on each Companion device.
    public static let settingKey = "takesRemoteControlAutomatically"

    /// Whether a key typed into a terminal takes control. Command shortcuts are not typing, and
    /// scrolling, selecting and focusing never reach this.
    public static func keyTakesControl(settingEnabled: Bool, anotherDeviceControls: Bool,
                                       commandHeld: Bool) -> Bool {
        settingEnabled && anotherDeviceControls && !commandHeld
    }
}

/// Input typed while a takeover is in flight. The first element starts the request. Everything
/// held is released once, in order, when the takeover is accepted, and dropped when it is rejected,
/// goes stale or times out, so no key from a failed attempt ever reaches the terminal (#139).
public struct HeldInput<Element> {
    public enum Outcome: Equatable, Sendable {
        /// The first held element: ask for control now.
        case requestControl
        /// Added behind the element that started the request.
        case held
        /// Over capacity, and not sent.
        case dropped
    }

    public private(set) var elements: [Element] = []
    /// Increases with each takeover this input starts, so a timeout drops only its own attempt.
    public private(set) var attempt = 0
    public let capacity: Int

    public init(capacity: Int = 64) {
        self.capacity = max(1, capacity)
    }

    public var isHolding: Bool { !elements.isEmpty }

    public mutating func hold(_ element: Element) -> Outcome {
        guard elements.count < capacity else { return .dropped }
        elements.append(element)
        guard elements.count == 1 else { return .held }
        attempt &+= 1
        return .requestControl
    }

    /// Holds `element` in place of the last held element that `isReplaceable` accepts, when the
    /// input is full. Returns false when it is not held.
    public mutating func hold(_ element: Element, replacingLastWhere isReplaceable: (Element) -> Bool) -> Bool {
        guard isHolding else { return false }
        if elements.count < capacity {
            elements.append(element)
            return true
        }
        guard let index = elements.lastIndex(where: isReplaceable) else { return false }
        elements.remove(at: index)
        elements.append(element)
        return true
    }

    /// Takes out every held element that `shouldRemove` accepts. The attempt stays the same.
    public mutating func removeAll(where shouldRemove: (Element) -> Bool) {
        elements.removeAll(where: shouldRemove)
    }

    /// The takeover was accepted: hands over everything held, once.
    public mutating func release() -> [Element] {
        defer { elements.removeAll() }
        return elements
    }

    public mutating func drop() {
        elements.removeAll()
    }

    /// Drops the held input only if it still belongs to `attempt`.
    public mutating func drop(attempt: Int) {
        if attempt == self.attempt { drop() }
    }
}

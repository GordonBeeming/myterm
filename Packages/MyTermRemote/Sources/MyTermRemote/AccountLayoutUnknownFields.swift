import Foundation

/// A JSON value of any shape.
public enum AccountLayoutValue: Codable, Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([AccountLayoutValue])
    case object([String: AccountLayoutValue])

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let integer = try? value.decode(Int64.self) { self = .integer(integer) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([AccountLayoutValue].self) { self = .array(array) }
        else { self = .object(try value.decode([String: AccountLayoutValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let bool): try value.encode(bool)
        case .integer(let integer): try value.encode(integer)
        case .number(let number): try value.encode(number)
        case .string(let string): try value.encode(string)
        case .array(let array): try value.encode(array)
        case .object(let object): try value.encode(object)
        }
    }
}

/// The keys of a layout object that this version does not read.
public struct AccountLayoutUnknownFields: Equatable, Hashable, Sendable {
    public var values: [String: AccountLayoutValue]

    public init(_ values: [String: AccountLayoutValue] = [:]) { self.values = values }

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init<Known: CodingKey & CaseIterable>(_ decoder: any Decoder, excluding: Known.Type) throws {
        let known = Set(Known.allCases.map(\.stringValue))
        let container = try decoder.container(keyedBy: Key.self)
        var values: [String: AccountLayoutValue] = [:]
        for key in container.allKeys where !known.contains(key.stringValue) {
            values[key.stringValue] = try container.decode(AccountLayoutValue.self, forKey: key)
        }
        self.values = values
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        for (name, value) in values { try container.encode(value, forKey: Key(stringValue: name)) }
    }
}

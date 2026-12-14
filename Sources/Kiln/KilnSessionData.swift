import Foundation

/// The application, never the interpreted source, chooses which data belongs
/// to a run. No filenames, domains, suite identifiers or native objects cross
/// that boundary. Snapshots can be saved with the app's own revision.
public struct KilnSessionData: Codable, Equatable, Sendable {
    public enum Value: Codable, Equatable, Sendable {
        case text(String), integer(Int), decimal(Double), flag(Bool)

        fileprivate init?(_ value: Any) {
            switch value {
            case let number as Int: self = .integer(number)
            case let number as Double where number.isFinite: self = .decimal(number)
            case let flag as Bool: self = .flag(flag)
            case let text as String: self = .text(text)
            default: return nil
            }
        }

        fileprivate var size: Int {
            if case .text(let text) = self { return text.utf8.count }
            return 8
        }

        var raw: Any {
            switch self {
            case .integer(let value): return value
            case .decimal(let value): return value
            case .flag(let value): return value
            case .text(let value): return value
            }
        }
    }

    public private(set) var values: [String: Value] = [:]
    public static let maxBytes = 131_072
    public static let maxFields = 128

    public init() {}

    public var byteCount: Int {
        values.reduce(0) { $0 + $1.key.utf8.count + $1.value.size }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let decoded = try container.decode([String: Value].self)
        guard decoded.count <= Self.maxFields, decoded.allSatisfy({
            $0.key.utf8.count <= 1024 && $0.key.hasPrefix("kiln.") && $0.value.size <= 65_536
        }) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid program fields")
        }
        values = decoded
        guard byteCount <= Self.maxBytes else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Program storage is full")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(values)
    }

    enum Update { case accepted, unchanged, refused }

    mutating func set(_ raw: Any?, key: String) -> Update {
        guard key.utf8.count <= 1024, key.hasPrefix("kiln.") else { return .refused }
        guard let raw else {
            return values.removeValue(forKey: key) == nil ? .unchanged : .accepted
        }
        guard let value = Value(raw), value.size <= 65_536,
              values.count < Self.maxFields || values[key] != nil else { return .refused }
        guard value != values[key] else { return .unchanged }
        let previous = values[key].map { $0.size + key.utf8.count } ?? 0
        guard byteCount - previous + value.size + key.utf8.count <= Self.maxBytes else { return .refused }
        values[key] = value
        return .accepted
    }
}

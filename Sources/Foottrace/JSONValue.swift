/// A JSON value. Strings and object keys compare by their precise UTF-8 spelling.
/// Use Trace(data:) on untrusted records so the reader can check duplicate keys.
public enum JSONValue: Sendable, Equatable, Codable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])

  public static func == (lhs: Self, rhs: Self) -> Bool {
    switch (lhs, rhs) {
    case (.null, .null): return true
    case let (.bool(a), .bool(b)): return a == b
    case let (.number(a), .number(b)): return a == b
    case let (.string(a), .string(b)): return sameSpelling(a, b)
    case let (.array(a), .array(b)): return a == b
    case let (.object(a), .object(b)):
      return a.count == b.count && a.allSatisfy { b.exact($0.key) == $0.value }
    default: return false
    }
  }

  public init(from decoder: Decoder) throws {
    let box = try decoder.singleValueContainer()
    if box.decodeNil() { self = .null }
    else if let b = try? box.decode(Bool.self) { self = .bool(b) }
    else if let d = try? box.decode(Double.self) { self = try Self.checkedNumber(d) }
    else if let s = try? box.decode(String.self) { self = .string(s) }
    else if let a = try? box.decode([Self].self) { self = .array(a) }
    else { self = .object(try box.decode([String: Self].self)) }
  }

  public func encode(to encoder: Encoder) throws {
    var box = encoder.singleValueContainer()
    switch self {
    case .null: try box.encodeNil()
    case .bool(let value): try box.encode(value)
    case .number(let value): try box.encode(value)
    case .string(let value): try box.encode(value)
    case .array(let values): try box.encode(values)
    case .object(let fields): try box.encode(fields)
    }
  }

  static func checkedNumber(_ d: Double) throws -> Self {
    guard d.isFinite, abs(d) <= 9_007_199_254_740_991 else { throw TraceError.numberOutOfRange }
    return .number(d)
  }

  func at(_ path: ArraySlice<String>) -> Self? {
    var item = self
    for key in path {
      switch item {
      case .object(let fields):
        guard let next = fields.exact(key) else { return nil }
        item = next
      case .array(let items):
        guard let i = arrayIndex(key), items.indices.contains(i) else { return nil }
        item = items[i]
      default: return nil
      }
    }
    return item
  }
}

func arrayIndex(_ key: String) -> Int? {
  guard let i = Int(key), i >= 0, sameSpelling(String(i), key) else { return nil }
  return i
}

func sameSpelling(_ a: String, _ b: String) -> Bool {
  a.utf8.elementsEqual(b.utf8)
}

extension Dictionary where Key == String, Value == JSONValue {
  func exact(_ key: String) -> JSONValue? {
    guard let i = index(forKey: key), sameSpelling(self[i].key, key) else { return nil }
    return self[i].value
  }

  /// Swift dictionaries equate some distinct JSON spellings. Never overwrite an alias.
  func checkKey(_ key: String) throws {
    if let i = index(forKey: key), !sameSpelling(self[i].key, key) {
      throw TraceError.conflictingKeys
    }
  }
}

import Foundation

/// Read UTF-8 before any keyed Codable container can discard duplicate spellings.
/// Foundation decodes escaped string tokens, including paired UTF-16 escapes.
struct RecordInput {
  static let depthLimit = 120
  private let bytes: [UInt8]
  private var index = 0

  init(_ data: Data) { bytes = Array(data) }

  mutating func parse() throws -> JSONValue {
    let root = try value(depth: 0)
    whitespace()
    guard index == bytes.count else { throw TraceError.invalidJSON }
    return root
  }

  private var next: UInt8? { index < bytes.count ? bytes[index] : nil }

  private mutating func whitespace() {
    while let c = next, c == 32 || c == 9 || c == 10 || c == 13 { index += 1 }
  }

  private mutating func take(_ byte: UInt8) -> Bool {
    guard next == byte else { return false }
    index += 1
    return true
  }

  private mutating func value(depth: Int) throws -> JSONValue {
    whitespace()
    if depth >= Self.depthLimit && (next == 123 || next == 91) { throw TraceError.tooDeep }
    switch next {
    case 123: return try object(depth: depth)
    case 91: return try array(depth: depth)
    case 34: return .string(try string())
    case 110: try literal("null"); return .null
    case 116: try literal("true"); return .bool(true)
    case 102: try literal("false"); return .bool(false)
    default: return try number()
    }
  }

  private mutating func literal(_ text: String) throws {
    for byte in text.utf8 {
      guard take(byte) else { throw TraceError.invalidJSON }
    }
  }

  private mutating func object(depth: Int) throws -> JSONValue {
    index += 1
    whitespace()
    var fields = [String: JSONValue]()
    if take(125) { return .object(fields) }
    repeat {
      whitespace()
      let key = try string()
      guard fields[key] == nil else { throw TraceError.conflictingKeys }
      whitespace()
      guard take(58) else { throw TraceError.invalidJSON }
      fields[key] = try value(depth: depth + 1)
      whitespace()
    } while take(44)
    guard take(125) else { throw TraceError.invalidJSON }
    return .object(fields)
  }

  private mutating func array(depth: Int) throws -> JSONValue {
    index += 1
    whitespace()
    var values = [JSONValue]()
    if take(93) { return .array(values) }
    repeat {
      values.append(try value(depth: depth + 1))
      whitespace()
    } while take(44)
    guard take(93) else { throw TraceError.invalidJSON }
    return .array(values)
  }

  private mutating func string() throws -> String {
    let start = index
    guard take(34) else { throw TraceError.invalidJSON }
    var hasEscapes = false
    while let byte = next {
      if take(34) {
        if hasEscapes {
          let raw = Data(bytes[start..<index])
          guard let decoded = try? JSONDecoder().decode(String.self, from: raw) else {
            throw TraceError.invalidJSON
          }
          return decoded
        }
        guard let decoded = String(bytes: bytes[(start + 1)..<(index - 1)], encoding: .utf8) else {
          throw TraceError.invalidJSON
        }
        return decoded
      }
      guard byte >= 0x20 else { throw TraceError.invalidJSON }
      if take(92) {
        hasEscapes = true
        guard next != nil else { throw TraceError.invalidJSON }
      }
      index += 1
    }
    throw TraceError.invalidJSON
  }

  private mutating func digits() throws {
    let start = index
    while let c = next, (48...57).contains(c) { index += 1 }
    guard index != start else { throw TraceError.invalidJSON }
  }

  private mutating func number() throws -> JSONValue {
    let start = index
    _ = take(45)
    if !take(48) { try digits() }
    if take(46) { try digits() }
    let mantissaEnd = index
    if take(101) || take(69) {
      if !take(43) { _ = take(45) }
      try digits()
    }
    let token = String(decoding: bytes[start..<index], as: UTF8.self)
    guard let number = Double(token) else { throw TraceError.invalidJSON }
    if number == 0, bytes[start..<mantissaEnd].contains(where: { (49...57).contains($0) }) {
      throw TraceError.numberOutOfRange
    }
    return try JSONValue.checkedNumber(number)
  }
}

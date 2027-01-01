/// An omitted stamp uses legacy ordering. A malformed stamp must preserve
/// uncertainty instead of silently narrowing the possible sources.
enum Stamp: Sendable, Equatable {
  case omitted, invalid, count(Int)

  init(_ raw: JSONValue?) {
    guard let raw else { self = .omitted; return }
    guard case let .number(value) = raw, let n = Int(exactly: value), n >= 0 else {
      self = .invalid
      return
    }
    self = .count(n)
  }

  var anchor: Int? {
    guard case let .count(n) = self, n <= (1 << 52) else { return nil }
    return n
  }
}

extension JSONValue {
  var text: String? {
    if case let .string(name) = self { return name }
    return nil
  }
}

/// Preserve timing, identities and read names alongside the compiled edits.
/// Additional evidence is optional and never changes admission for replay.
struct Commit: Sendable {
  let entry: Entry
  let runtimeID: String?
  let stageID: String?
  let index: Stamp
  let beganAt: Stamp
  let sawUntil: Stamp
  let phase: Phase
  let readKeys: [String]

  enum Phase: Sendable {
    case ordinary, continuation, invalid
  }

  init(_ raw: JSONValue) {
    entry = Entry(raw)
    let fields: [String: JSONValue]
    if case let .object(value) = raw { fields = value }
    else { fields = [:] }
    runtimeID = fields.exact("runtimeStageId")?.text
    stageID = fields.exact("stageId")?.text
    index = Stamp(fields.exact("idx"))
    beganAt = Stamp(fields.exact("beganAt"))
    sawUntil = Stamp(fields.exact("sawUntil"))
    switch fields.exact("phase") {
    case nil: phase = .ordinary
    case .string("repeat"), .string("exit"): phase = .continuation
    default: phase = .invalid
    }
    var reads: [String] = []
    if case .bundle = entry, case let .array(rows)? = fields.exact("trace") {
      for case let .object(row) in rows {
        if case let .array(keys)? = row.exact("readKeys") {
          reads.append(contentsOf: keys.compactMap(\.text))
        }
      }
    }
    readKeys = reads
  }
}

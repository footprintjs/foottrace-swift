private enum Primitive: Hashable {
  case null
  case bool(Bool)
  case number(Double)
  case string([UInt8])

  init?(_ value: JSONValue) {
    switch value {
    case .null: self = .null
    case .bool(let value): self = .bool(value)
    case .number(let value): self = .number(value)
    case .string(let value): self = .string(Array(value.utf8))
    case .array, .object: return nil
    }
  }
}

extension JSONValue {
  static let masked = JSONValue.string("REDACTED")

  // RecordInput rejects every nonfinite number. This private replay value
  // remains distinct from null in array unions and is never exported.
  private static let cleared = JSONValue.number(.infinity)

  func restoringClears(_ paths: [Path]) -> JSONValue? {
    guard !paths.isEmpty, case .object(var fields) = self else { return self }
    let clear = Operation(verb: .set, payload: .cleared)
    do {
      for path in paths { try fields.apply(clear, at: path.parts[...]) }
      return .object(fields)
    } catch { return nil }
  }

  fileprivate var exported: JSONValue? {
    switch self {
    case .object(let fields): return .object(fields.compactMapValues { $0.exported })
    case .array(let items): return .array(items.map { $0.exported ?? .null })
    default: return self == .cleared ? nil : self
    }
  }

  // A cleared key compares like an absent one, even inside an object.
  // Arrays retain their length and a cleared slot is not an explicit null.
  fileprivate static func matches(_ lhs: JSONValue?, _ rhs: JSONValue?) -> Bool {
    switch (lhs, rhs) {
    case let (.object(a)?, .object(b)?):
      return a.allSatisfy { matches($0.value, b.exact($0.key)) }
        && b.allSatisfy { $0.value == .cleared || a.exact($0.key) != nil }
    case let (.array(a)?, .array(b)?):
      return a.elementsEqual(b) { matches($0, $1) }
    default: return (lhs ?? .cleared) == (rhs ?? .cleared)
    }
  }

  fileprivate func merging(_ patch: JSONValue) throws -> JSONValue {
    switch (self, patch) {
    case let (.object(original), .object(delta)):
      var result = original
      for (key, next) in delta {
        try result.checkKey(key)
        result[key] = try result[key]?.merging(next) ?? next
      }
      return .object(result)
    case let (.array(original), .object(delta)):
      let fields = Dictionary(uniqueKeysWithValues: original.enumerated().map { (String($0.offset), $0.element) })
      return try JSONValue.object(fields).merging(.object(delta))
    case let (.array(original), .array(delta)):
      if delta.isEmpty { return .array([]) }
      var seen = Set<Primitive>()
      var result = [JSONValue]()
      for item in original + delta {
        if let primitive = Primitive(item), !seen.insert(primitive).inserted { continue }
        result.append(item)
      }
      return .array(result)
    default: return patch
    }
  }
}

private struct Operation {
  let verb: Verb
  let payload: JSONValue

  // Keep an absent slot distinct from .null. A sparse array or a named
  // array property cannot be represented as a JSON array.
  fileprivate func applying(to previous: JSONValue?, at path: ArraySlice<String>) throws -> JSONValue? {
    if let key = path.first {
      if case var .array(items)? = previous {
        guard let i = arrayIndex(key) else { throw Gap.Reason.invalidPath }
        if verb == .delete && i >= items.count { return previous }
        guard i <= items.count else { throw Gap.Reason.invalidPath }
        let prior = i < items.count ? items[i] : nil
        guard let next = try applying(to: prior, at: path.dropFirst()) else {
          throw Gap.Reason.invalidPath
        }
        if i == items.count { items.append(next) } else { items[i] = next }
        return .array(items)
      }
      var nested: [String: JSONValue]
      if case let .object(child)? = previous { nested = child }
      else if verb == .delete { return previous }
      else { nested = [:] }
      try nested.apply(self, at: path)
      return .object(nested)
    }
    switch verb {
    case .delete: return nil
    case .set: return payload
    case .merge: return try previous?.merging(payload) ?? payload
    case .append:
      if case let .array(tail) = payload, case let .array(items)? = previous {
        return .array(items + tail)
      }
      return payload
    }
  }
}

extension Dictionary where Key == String, Value == JSONValue {
  fileprivate mutating func apply(_ edit: Operation, at path: ArraySlice<String>) throws {
    guard let key = path.first else { throw TraceError.invalidPath }
    if edit.verb == .delete && exact(key) == nil { return }
    try checkKey(key)
    self[key] = try edit.applying(to: self[key], at: path.dropFirst())
  }

  // Check every path against the same final edits. Masking a parent first
  // would otherwise hide a conflicting spelling deeper in the object.
  func checkMaskSpelling(_ path: Path) throws {
    var fields = self
    for key in path.parts {
      try fields.checkKey(key)
      guard case .object(let nested) = fields[key] else { return }
      fields = nested
    }
  }

  /// Clear the specified field after all writes. If the visible path reaches
  /// an array or a scalar before its end, conservatively mask the whole value.
  /// Return the effective path length so a query can detect a wider mask.
  /// For an absent value, retain the path stated by the recorder.
  @discardableResult
  mutating func mask(_ path: ArraySlice<String>, projecting: Bool = false) throws -> Int {
    guard let key = path.first else { return 0 }
    if projecting && exact(key) == nil { return path.count }
    try checkKey(key)
    guard let present = self[key] else { return path.count }
    if path.count > 1, case var .object(nested) = present {
      let depth = try nested.mask(path.dropFirst(), projecting: projecting)
      self[key] = .object(nested)
      return depth + 1
    }
    self[key] = .masked
    return 1
  }
}

struct Replay {
  private var state: [String: JSONValue]
  var skipped: [Gap] = []
  var writer: Writer?
  var redactions: [String] = []
  var queryMasked = false
  private var seen = Set<[UInt8]>()
  private var hasClears = false

  init(_ initial: [String: JSONValue]) {
    state = initial
  }

  var snapshotState: [String: JSONValue] {
    hasClears ? state.compactMapValues { $0.exported } : state
  }

  private func sameValue(_ lhs: JSONValue?, _ rhs: JSONValue?) -> Bool {
    hasClears ? JSONValue.matches(lhs, rhs) : lhs == rhs
  }

  // Never compare hidden intermediate payloads to choose a writer.
  private func visible(_ query: [String], masks: [Path]) throws -> JSONValue? {
    guard let key = query.first, let value = state.exact(key) else { return nil }
    if masks.isEmpty { return value.at(query.dropFirst()) }
    var projected = [key: value]
    // A previous spelling may still be present while a commit is being
    // applied. Only the final mask checks conflicts in the resulting state.
    for mask in masks where sameSpelling(key, mask.parts[0]) {
      try projected.mask(mask.parts[...], projecting: true)
    }
    return JSONValue.object(projected).at(query[...])
  }

  mutating func apply(_ entry: Entry, at index: Int, tracking query: [String]?) throws {
    switch entry {
    case .gap(let reason):
      skipped.append(Gap(index: index, reason: reason))
      writer = nil
    case .bundle(let stage, let edits, let masks, let marked):
      if marked { hasClears = true }
      // A direct edit counts even if the new value is equal. An edit
      // higher in the tree must change the child across the entire commit.
      let first = query.flatMap { JSONValue.object(state).at($0[...]) }
      var previous = first
      var direct: Verb?
      var changed: Verb?
      let original = edits.contains(where: { $0.path.parts.count > 1 }) ? state : nil
      for edit in edits {
        if let payload = edit.payload {
          do {
            let operation = Operation(verb: edit.verb, payload: payload)
            try state.apply(operation, at: edit.path.parts[...])
          } catch let reason as Gap.Reason {
            if let original { state = original }
            skipped.append(Gap(index: index, reason: reason))
            writer = nil
            return
          }
        }
        guard let query else { continue }
        if edit.path.parts.starts(with: query, by: sameSpelling) {
          direct = edit.verb
          changed = nil
          previous = try visible(query, masks: masks)
        } else if query.starts(with: edit.path.parts, by: sameSpelling) {
          let current = try visible(query, masks: masks)
          if !sameValue(previous, current) { changed = edit.verb }
          previous = current
        }
      }
      if masks.count > 1 {
        for path in masks { try state.checkMaskSpelling(path) }
      }
      for path in masks {
        let depth = try state.mask(path.parts[...])
        if let query, !queryMasked {
          let effective = path.parts.prefix(depth)
          queryMasked = effective.starts(with: query, by: sameSpelling)
            || query.starts(with: effective, by: sameSpelling)
        }
        if seen.insert(Array(path.wire.utf8)).inserted {
          redactions.append(path.wire)
        }
      }
      if let query, sameValue(first, JSONValue.object(state).at(query[...])) {
        changed = nil
      }
      if let verb = changed ?? direct {
        writer = Writer(runtimeStageID: stage, index: index, verb: verb)
      }
    }
  }
}

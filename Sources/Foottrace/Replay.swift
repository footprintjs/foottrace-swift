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
  let cleared: Bool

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
    // A clear omits an object field but keeps the index of a list item.
    // Unlike delete, its set still creates the enclosing containers.
    if edit.cleared && path.count == 1 {
      self.removeValue(forKey: key)
      return
    }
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
  var state: [String: JSONValue]
  var skipped: [Gap] = []
  var writer: Writer?
  var redactions: [String] = []
  var queryMasked = false
  private var seen = Set<[UInt8]>()
  private var pendingClears: [Path] = []

  init(_ initial: [String: JSONValue]) {
    state = initial
  }

  // An omitted JSON field can still be an own slot for a later mask. Track
  // the original spelling and only update it after the whole step succeeds.
  private mutating func trackClears(_ edits: [Edit], masks: [Path]) throws {
    for edit in edits where edit.payload != nil {
      if edit.verb == .set || edit.verb == .delete {
        pendingClears.removeAll(where: edit.path.covers)
      }
      if edit.cleared { pendingClears.append(edit.path) }
    }
    guard !pendingClears.isEmpty else { return }
    var remaining: [Path] = []
    for field in pendingClears {
      // A list slot already has a visible null. A merge can also fill the
      // field or replace any of its enclosing objects.
      guard let key = field.parts.last,
            case let .object(parent)? = JSONValue.object(state).at(field.parts.dropLast()),
            parent.exact(key) == nil else { continue }
      if masks.contains(where: field.covers) {
        let slot = Operation(verb: .set, payload: .null, cleared: false)
        try state.apply(slot, at: field.parts[...])
      } else if !masks.contains(where: { $0.covers(field) }) {
        remaining.append(field)
      }
    }
    pendingClears = remaining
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
    case .bundle(let stage, let edits, let masks):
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
            let operation = Operation(verb: edit.verb, payload: payload, cleared: edit.cleared)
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
          if previous != current { changed = edit.verb }
          previous = current
        }
      }
      try trackClears(edits, masks: masks)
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
      if let query, first == JSONValue.object(state).at(query[...]) {
        changed = nil
      }
      if let verb = changed ?? direct {
        writer = Writer(runtimeStageID: stage, index: index, verb: verb)
      }
    }
  }
}

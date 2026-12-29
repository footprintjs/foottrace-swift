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

extension Dictionary where Key == String, Value == JSONValue {
  mutating func apply(_ edit: Edit, at path: ArraySlice<String>) throws {
    guard let key = path.first else { throw TraceError.invalidPath }
    let rest = path.dropFirst()
    if edit.verb == .delete && exact(key) == nil { return }
    try checkKey(key)
    if !rest.isEmpty {
      var nested: [String: JSONValue]
      if case let .object(child)? = self[key] { nested = child }
      else if edit.verb == .delete { return }
      else { nested = [:] }
      try nested.apply(edit, at: rest)
      self[key] = .object(nested)
      return
    }
    switch edit.verb {
    case .delete:
      removeValue(forKey: key)
    case .set:
      self[key] = edit.payload
    case .merge:
      self[key] = try self[key]?.merging(edit.payload) ?? edit.payload
    case .append:
      if case let .array(tail) = edit.payload, case let .array(previous)? = self[key] {
        self[key] = .array(previous + tail)
      } else {
        // Includes a whole-value redaction in place of the tail.
        self[key] = edit.payload
      }
    }
  }

  /// Clear the specified field after all writes. If the visible path reaches
  /// an array or a scalar before its end, conservatively mask the whole value.
  mutating func mask(_ path: ArraySlice<String>) throws {
    guard let key = path.first else { return }
    try checkKey(key)
    guard let present = self[key] else { return }
    if path.count > 1, case var .object(nested) = present {
      try nested.mask(path.dropFirst())
      self[key] = .object(nested)
    } else {
      self[key] = .masked
    }
  }
}

struct Replay {
  var state: [String: JSONValue]
  var skipped: [Gap] = []
  var writer: Writer?
  var redactions: [String] = []
  private var seen = Set<[UInt8]>()

  init(_ initial: [String: JSONValue]) {
    state = initial
  }

  // Never compare hidden intermediate payloads to choose a writer.
  private func visible(_ query: [String], masks: [Path]) throws -> JSONValue? {
    var projected = state
    for mask in masks { try projected.mask(mask.parts[...]) }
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
      for edit in edits {
        try state.apply(edit, at: edit.path.parts[...])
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
      for path in masks {
        try state.mask(path.parts[...])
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

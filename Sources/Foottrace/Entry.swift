import Foundation

struct Path: Sendable {
  static let separator = "\u{1f}"
  let wire: String
  let parts: [String]

  init?(_ raw: JSONValue) {
    guard case let .string(wire) = raw else { return nil }
    var depth = 1
    for byte in wire.utf8 where byte == 31 {
      depth += 1
      if depth > RecordInput.depthLimit { return nil }
    }
    self.wire = wire
    self.parts = depth == 1 ? [wire] : wire.components(separatedBy: Self.separator)
  }

  func covers(_ other: Path) -> Bool {
    other.parts.starts(with: parts, by: sameSpelling)
  }
}

struct Edit: Sendable {
  let path: Path
  let verb: Verb
  /// A superseded row still records a writer, but has no separate value to apply.
  let payload: JSONValue?
}

/// Each patch tree holds the final data for the entire commit. Index
/// candidate replacements only when a nested write needs a look ahead.
private struct Replacements {
  private var last = [[UInt8]: Int]()

  init(_ rows: [JSONValue], matching matches: (String) -> Bool) {
    for (index, row) in rows.enumerated() {
      guard case let .object(fields) = row, let verb = fields.exact("verb")?.text,
            matches(verb), let path = fields.exact("path")?.text else { continue }
      last[Array(path.utf8)] = index
    }
  }

  func replacesParent(of path: Path, after index: Int, in updates: JSONValue? = nil) -> Bool {
    // Only a separator ends a strict ancestor. UTF-8 keys distinguish
    // canonically equivalent spellings that Swift Strings would combine.
    let bytes = path.wire.utf8
    var depth = 0
    for boundary in bytes.indices where bytes[boundary] == 31 {
      depth += 1
      guard let position = last[Array(bytes[..<boundary])], position > index else { continue }
      guard let updates else { return true }
      if let patch = updates.at(path.parts.prefix(depth)),
         patch.replacesMissingChild(at: path.parts.dropFirst(depth)) { return true }
    }
    return false
  }
}

private extension JSONValue {
  // A clear must name an omitted field in a real parent, or a list slot
  // encoded as null. An absent list position cannot witness a write.
  func supportsClear(_ path: Path) -> Bool {
    guard !path.parts.contains(where: { ["constructor", "__proto__", "prototype"].contains($0) }),
          let name = path.parts.last, let parent = at(path.parts.dropLast()) else { return false }
    switch parent {
    case .object(let fields): return fields[name] == nil
    case .array(let items):
      guard let index = arrayIndex(name), items.indices.contains(index) else { return false }
      return items[index] == .null
    default: return false
    }
  }

  /// A missing object field can survive a merge. A nonempty array union
  /// can preserve an existing index even if its patch has no such item.
  func replacesMissingChild(at suffix: ArraySlice<String>) -> Bool {
    var patch = self
    for key in suffix {
      switch patch {
      case .object(let fields):
        guard let child = fields.exact(key) else { return false }
        patch = child
      case .array(let items):
        return items.isEmpty || arrayIndex(key) == nil
      default:
        return true
      }
    }
    return false
  }
}

enum Entry: Sendable {
  case gap(Gap.Reason)
  case bundle(stage: String, edits: [Edit], masks: [Path], hasClears: Bool)

  /// Compile every row before replay. One invalid row discards the entire bundle.
  init(_ raw: JSONValue) {
    guard case let .object(bundle) = raw else { self = .gap(.invalidBundle); return }
    guard case let .string(stage)? = bundle.exact("runtimeStageId") else {
      self = .gap(.invalidStage); return
    }
    guard case let .array(rows)? = bundle.exact("trace") else {
      self = .gap(.invalidTrace); return
    }
    let stored = bundle.exact("overwrite")
    let overwrite = stored ?? .object([:])
    let updates = bundle.exact("updates") ?? .object([:])
    guard case .object = overwrite, case .object = updates else {
      self = .gap(.invalidPayload); return
    }
    guard case let .array(paths) = bundle.exact("redactedPaths") ?? .array([]) else {
      self = .gap(.invalidRedactions); return
    }
    let masks = paths.compactMap { Path($0) }
    guard masks.count == paths.count else { self = .gap(.invalidRedactions); return }

    // All sets, including parent and repeated rows, read the same final tree.
    // Check the marks against the untouched JSON before resolving any payload.
    var clears = [Path]()
    for case let .object(item) in rows {
      guard let mark = item.exact("cleared") else { continue }
      guard mark == .bool(true), item.exact("verb") == .string("set"),
            let rawPath = item.exact("path"), let path = Path(rawPath),
            stored != nil, overwrite.supportsClear(path) else {
        self = .gap(.invalidPayload); return
      }
      clears.append(path)
    }
    guard let restored = overwrite.restoringClears(clears) else {
      self = .gap(.invalidPayload); return
    }

    var edits = [Edit]()
    lazy var replacements = Replacements(rows) { $0 == "set" || $0 == "delete" }
    lazy var merges = Replacements(rows) { $0 == "merge" }
    for (index, row) in rows.enumerated() {
      guard case let .object(item) = row, case let .string(name)? = item.exact("verb"),
            let verb = Verb(rawValue: name) else {
        self = .gap(.invalidVerb); return
      }
      guard let rawPath = item.exact("path"), let path = Path(rawPath) else {
        self = .gap(.invalidPath); return
      }
      if verb == .delete {
        edits.append(Edit(path: path, verb: .delete, payload: .null))
        continue
      }
      if verb != .merge, path.parts.count > 1, index + 1 < rows.count,
         replacements.replacesParent(of: path, after: index) {
        edits.append(Edit(path: path, verb: verb, payload: nil))
        continue
      }
      let source = verb == .merge ? updates : restored
      guard let payload = source.at(path.parts[...]) else {
        if verb == .merge, path.parts.count > 1, index + 1 < rows.count,
           merges.replacesParent(of: path, after: index, in: updates) {
          edits.append(Edit(path: path, verb: verb, payload: nil))
          continue
        }
        self = .gap(.missingPayload); return
      }
      let masked = masks.contains(where: { $0.covers(path) })
      if verb == .append && !masked {
        guard case .array = payload else { self = .gap(.invalidAppend); return }
      }
      edits.append(Edit(path: path, verb: verb, payload: payload))
    }
    self = .bundle(stage: stage, edits: edits, masks: masks, hasClears: !clears.isEmpty)
  }
}

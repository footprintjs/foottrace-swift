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

/// The overwrite tree holds the final value for the entire commit. Index
/// total replacements once, only when a nested write needs a look ahead.
private struct Replacements {
  private var last = [[UInt8]: Int]()

  init(_ rows: [JSONValue]) {
    for (index, row) in rows.enumerated() {
      guard case let .object(fields) = row, let verb = fields.exact("verb")?.text,
            verb == "set" || verb == "delete", let path = fields.exact("path")?.text else { continue }
      last[Array(path.utf8)] = index
    }
  }

  func replacesParent(of path: Path, after index: Int) -> Bool {
    // Only a separator ends a strict ancestor. UTF-8 keys distinguish
    // canonically equivalent spellings that Swift Strings would combine.
    let bytes = path.wire.utf8
    for boundary in bytes.indices where bytes[boundary] == 31 {
      if let position = last[Array(bytes[..<boundary])], position > index { return true }
    }
    return false
  }
}

enum Entry: Sendable {
  case gap(Gap.Reason)
  case bundle(stage: String, edits: [Edit], masks: [Path])

  /// Compile every row before replay. One invalid row discards the entire bundle.
  init(_ raw: JSONValue) {
    guard case let .object(bundle) = raw else { self = .gap(.invalidBundle); return }
    guard case let .string(stage)? = bundle.exact("runtimeStageId") else {
      self = .gap(.invalidStage); return
    }
    guard case let .array(rows)? = bundle.exact("trace") else {
      self = .gap(.invalidTrace); return
    }
    let overwrite = bundle.exact("overwrite") ?? .object([:])
    let updates = bundle.exact("updates") ?? .object([:])
    guard case .object = overwrite, case .object = updates else {
      self = .gap(.invalidPayload); return
    }
    guard case let .array(paths) = bundle.exact("redactedPaths") ?? .array([]) else {
      self = .gap(.invalidRedactions); return
    }
    let masks = paths.compactMap { Path($0) }
    guard masks.count == paths.count else { self = .gap(.invalidRedactions); return }

    var edits = [Edit]()
    lazy var replacements = Replacements(rows)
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
      let source = verb == .merge ? updates : overwrite
      guard let payload = source.at(path.parts[...]) else {
        self = .gap(.missingPayload); return
      }
      let masked = masks.contains(where: { $0.covers(path) })
      if verb == .append && !masked {
        guard case .array = payload else { self = .gap(.invalidAppend); return }
      }
      edits.append(Edit(path: path, verb: verb, payload: payload))
    }
    self = .bundle(stage: stage, edits: edits, masks: masks)
  }
}

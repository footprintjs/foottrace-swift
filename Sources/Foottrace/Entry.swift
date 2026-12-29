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
  let payload: JSONValue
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
    for row in rows {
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
      let source = verb == .merge ? updates : overwrite
      guard let payload = source.at(path.parts[...]) else {
        self = .gap(.missingPayload); return
      }
      let masked = masks.contains(where: { $0.covers(path) })
      if verb == .append && !masked {
        guard case .array = payload else { self = .gap(.invalidAppend); return }
      }
      edits.append(Edit(path: path, verb: verb, payload: masked ? .masked : payload))
    }
    self = .bundle(stage: stage, edits: edits, masks: masks)
  }
}

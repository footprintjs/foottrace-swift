/// A saved record can attest to a retained write name but cannot prove
/// complete live capture. Keep names only, never the stage's private values.
enum StageIndex: Sendable {
  typealias Reason = UnchangedWrites.Reason
  typealias Identity = [UInt8]

  enum Evidence: Sendable {
    case gap(Reason)
    case malformedBag
    case names(Set<Identity>, reads: [String])
  }

  case unavailable(Reason)
  case indexed([Evidence])

  init(root: [String: JSONValue], commits: [Commit]) {
    if let problem = Self.scopeProblem(root) { self = .unavailable(problem); return }

    var seen = Set<Identity>()
    var repeated = Set<Identity>()
    for (i, commit) in commits.enumerated() {
      guard let runtime = commit.runtimeID, let stage = commit.stageID,
            validName(runtime), validName(stage),
            commit.index == .omitted || commit.index == .count(i), commit.phase != .invalid,
            case let .bundle(_, edits, masks, _) = commit.entry,
            edits.allSatisfy({ validName($0.path.wire, path: true) }),
            masks.allSatisfy({ validName($0.wire, path: true) }) else {
        self = .unavailable(.commitGap)
        return
      }
      let key = Identity(runtime.utf8)
      if !seen.insert(key).inserted { repeated.insert(key) }
    }

    let tree = root.exact("executionTree")
    var nodes = [Identity: Node]()
    if let tree {
      let roots: [JSONValue]
      if case let .array(items) = tree { roots = items }
      else { roots = [tree] }
      var pending = roots.map { ($0, false) }
      while let (item, child) = pending.popLast() {
        guard case let .object(fields) = item else { self = .unavailable(.malformed); return }
        if let raw = fields.exact("runtimeStageId") {
          guard let name = raw.text, validName(name) else { self = .unavailable(.malformed); return }
          let key = Identity(name.utf8)
          if nodes[key] != nil { repeated.insert(key) }
          else if seen.contains(key) { nodes[key] = Node(fields: fields, child: child) }
        }
        if let next = fields.exact("next") { pending.append((next, child)) }
        if let children = fields.exact("children") {
          guard case let .array(list) = children else { self = .unavailable(.malformed); return }
          pending.append(contentsOf: list.map { ($0, true) })
        }
        if let branches = fields.exact("branches") {
          guard case let .array(list) = branches else { self = .unavailable(.malformed); return }
          for chain in list {
            guard case let .array(branch) = chain else { self = .unavailable(.malformed); return }
            pending.append(contentsOf: branch.map { ($0, true) })
          }
        }
      }
    }

    let restriction = Self.restriction(root, count: commits.count)
    self = .indexed(commits.enumerated().map { position, commit in
      if let restriction, restriction.range.contains(position) { return .gap(restriction.reason) }
      guard let runtime = commit.runtimeID, let stage = commit.stageID else { return .gap(.commitGap) }
      let key = Identity(runtime.utf8)
      if commit.phase == .continuation || repeated.contains(key) { return .gap(.repeatedStage) }
      guard tree != nil else { return .gap(.writeBagMissing) }
      guard let node = nodes[key], let id = node.id, sameSpelling(id, stage) else {
        return .gap(.scopeMismatch)
      }
      if node.child { return .gap(.childNamespace) }
      return node.evidence
    })
  }

  private static func scopeProblem(_ root: [String: JSONValue]) -> Reason? {
    guard let run = root.exact("runId")?.text, validName(run),
          case let .object(address)? = root.exact("logAddress"),
          let logRun = address.exact("logRunId")?.text, validName(logRun),
          case let .array(path)? = address.exact("drillPath"), path.count <= 16 else {
      return .malformed
    }
    var length = logRun.utf16.count
    for item in path {
      guard let name = item.text, validName(name) else { return .malformed }
      length += name.utf16.count
    }
    guard length <= 1536 else { return .malformed }
    guard path.isEmpty else { return .childNamespace }
    return sameSpelling(run, logRun) ? nil : .scopeMismatch
  }

  // A matching capture restriction only removes evidence. A serialized
  // assertion of full capture never upgrades silence to a verified absence.
  private static func restriction(_ root: [String: JSONValue], count: Int)
    -> (range: Range<Int>, reason: Reason)? {
    guard let run = root.exact("runId")?.text,
          case let .object(note)? = root.exact("capture"),
          (note.exact("scope") ?? .string("log")) == .string("log"),
          let id = note.exact("runId")?.text, sameSpelling(id, run),
          case let .object(address)? = note.exact("logAddress"),
          let logID = address.exact("logRunId")?.text, sameSpelling(logID, run),
          case let .array(path)? = address.exact("drillPath"), path.isEmpty,
          case let .object(span)? = note.exact("commits"),
          case let .count(from) = Stamp(span.exact("from")),
          case let .count(to) = Stamp(span.exact("to")), from < to, to <= count,
          case let .object(channels)? = note.exact("channels"),
          case let .object(writes)? = channels.exact("writes") else { return nil }
    if case let .array(reasons)? = writes.exact("reasons"), reasons.contains(.string("redacted")) {
      return (from..<to, .redacted)
    }
    if writes.exact("status") == .string("disabled") { return (from..<to, .trackingDisabled) }
    return nil
  }

  private struct Node {
    let id: String?
    let child: Bool
    let evidence: Evidence

    init(fields: [String: JSONValue], child: Bool) {
      id = fields.exact("id")?.text
      self.child = child || fields.exact("subflowId") != nil
      guard let bag = fields.exact("stageWrites") else { evidence = .gap(.writeBagMissing); return }
      guard case let .object(values) = bag else { evidence = .malformedBag; return }
      let keys = Set(values.keys.filter(isRootKey).map { Identity($0.utf8) })
      if keys.isEmpty { evidence = .names([], reads: []); return }

      guard case let .object(reads) = fields.exact("stageReads") ?? .object([:]) else {
        evidence = .malformedBag
        return
      }
      var names = Set(reads.keys.map { Identity($0.utf8) })
      if case let .array(unset)? = fields.exact("undefinedReadKeys") {
        for case let .string(name) in unset { names.insert(Identity(name.utf8)) }
      }
      let sorted = names.sorted { $0.lexicographicallyPrecedes($1) }
      evidence = .names(keys, reads: sorted.map { String(decoding: $0, as: UTF8.self) })
    }
  }
}

// Saved-record identities and addresses use bounded UTF-16 lengths.
// The wire delimiter is only legal inside a path.
private func validName(_ value: String, path: Bool = false) -> Bool {
  !value.isEmpty && value.utf16.count <= 1024 && !value.unicodeScalars.contains {
    $0.value < (path ? 31 : 32) || (127...159).contains($0.value)
  }
}

func isRootKey(_ value: String) -> Bool {
  !value.utf8.contains { $0 == 31 || $0 == 46 }
}

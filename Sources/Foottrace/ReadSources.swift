/// Candidate source positions for a single read. A candidate does not
/// establish that the stage actually read the key or used that value.
public struct ReadSources: Sendable, Equatable {
  public enum Presence: String, Sendable {
    case present, absent, unknown
  }

  public enum Gap: String, Sendable {
    case commitGap = "commit-gap"
    case continuation
    case invalidWindow = "invalid-window"
    case redacted
    case unconfirmedRead = "unconfirmed-read"
  }

  /// Last recorded writer strictly before the earliest possible look.
  public let before: Int?
  /// Writers that could have been visible at later looks, in commit order.
  public let during: [Int]
  /// A present JSON null counts as present. A missing base is unknown.
  public let initial: Presence
  /// Whether a trace row of the first commit explicitly named this path.
  public let recorded: Bool
  public let gaps: [Gap]
}

extension Trace {
  /// Locate candidate writers for the stage at a zero-based log position.
  /// The stage's own commit never supplies its read.
  public func readSources(of path: [String], at position: Int) throws -> ReadSources {
    guard commits.indices.contains(position) else { throw TraceError.outOfBounds }
    try validate(path)
    let reader = commits[position]
    let window = ReadWindow(commits, at: position)
    var gaps = Set<ReadSources.Gap>()
    if window.invalid { gaps.insert(.invalidWindow) }
    if case .gap = reader.entry { gaps.insert(.commitGap) }
    let continuation = commits[..<position].contains { earlier in
      guard let current = reader.runtimeID, let previous = earlier.runtimeID else { return false }
      return sameSpelling(current, previous)
    }
    if continuation { gaps.insert(.continuation) }
    let key = path.joined(separator: Path.separator)
    let recorded = !continuation && reader.readKeys.contains { sameSpelling($0, key) }
    if !recorded { gaps.insert(.unconfirmedRead) }
    let presence: ReadSources.Presence
    if basis == .logOnly { presence = .unknown }
    else { presence = JSONValue.object(initial).at(path[...]) == nil ? .absent : .present }

    var history = Replay(initial)
    var before: Int?
    var during: [Int] = []
    for i in 0..<window.range.upperBound {
      let entry = commits[i].entry
      try history.apply(entry, at: i, tracking: path)
      if history.skipped.last?.index == i {
        gaps.insert(.commitGap)
        before = nil
        during.removeAll(keepingCapacity: true)
        continue
      }
      guard history.writer?.index == i else { continue }
      if window.range.contains(i) { during.append(i) }
      else { before = i }
    }
    if history.queryMasked { gaps.insert(.redacted) }
    return ReadSources(before: before, during: during, initial: presence, recorded: recorded,
                       gaps: gaps.sorted { $0.rawValue < $1.rawValue })
  }
}

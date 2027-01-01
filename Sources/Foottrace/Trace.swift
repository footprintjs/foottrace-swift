import Foundation

/// An immutable record of a single scope. Queries count commits from zero,
/// so asking for zero commits returns the initial state.
public struct Trace: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  let initial: [String: JSONValue]
  let basis: Basis
  let commits: [Commit]
  let stages: StageIndex

  /// Parse a strict UTF-8 record, checking keys before decoding any dictionary.
  /// A malformed individual commit takes up its original position as a gap.
  public init(data: Data) throws {
    var input = RecordInput(data)
    guard case let .object(root) = try input.parse(),
          case let .array(log)? = root.exact("commitLog") else { throw TraceError.invalidRecord }

    if let value = root.exact("initialState") {
      guard case let .object(fields) = value else { throw TraceError.invalidRecord }
      initial = fields
      basis = .initialAndLog
    } else {
      initial = [:]
      basis = .logOnly
    }
    commits = log.map(Commit.init)
    stages = StageIndex(root: root, commits: commits)
  }

  public var commitCount: Int { commits.count }
  public var description: String { "Trace(\(commitCount) commits)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: ["commitCount": commitCount]) }

  /// Replay the first count entries in the order supplied by the record.
  public func state(after count: Int) throws -> Snapshot {
    let result = try replay(count, tracking: nil)
    return Snapshot(state: result.snapshotState, basis: basis, skipped: result.skipped,
                    redactedPaths: result.redactions)
  }

  /// Query the latest recorded write within the first count commits.
  /// A partial write can be the latest without being the only source of a value.
  /// This cannot establish what a concurrent reader actually saw.
  public func lastWriter(of path: [String], after count: Int) throws -> WriterResult {
    try validate(path)
    let result = try replay(count, tracking: path)
    return WriterResult(writer: result.writer, basis: basis, skipped: result.skipped)
  }

  func validate(_ path: [String]) throws {
    guard !path.isEmpty, path.count <= RecordInput.depthLimit,
          !path.contains(where: { $0.utf8.contains(31) }) else { throw TraceError.invalidPath }
  }

  func replay(_ count: Int, tracking query: [String]?) throws -> Replay {
    guard (0...commitCount).contains(count) else { throw TraceError.outOfBounds }
    var result = Replay(initial)
    for i in 0..<count {
      try result.apply(commits[i].entry, at: i, tracking: query)
    }
    return result
  }
}

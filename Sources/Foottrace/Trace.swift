import Foundation

/// An immutable record of a single scope. Queries count commits from zero,
/// so asking for zero commits returns the initial state.
public struct Trace: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  private let initial: [String: JSONValue]
  private let basis: Basis
  private let entries: [Entry]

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
    entries = log.map { Entry($0) }
  }

  public var commitCount: Int { entries.count }
  public var description: String { "Trace(\(commitCount) commits)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: ["commitCount": commitCount]) }

  /// Replay the first count entries in the order supplied by the record.
  public func state(after count: Int) throws -> Snapshot {
    let result = try replay(count, tracking: nil)
    return Snapshot(state: result.state, basis: basis, skipped: result.skipped,
                    redactedPaths: result.redactions)
  }

  /// Query the latest recorded write within the first count commits.
  /// A partial write can be the latest without being the only source of a value.
  /// This cannot establish what a concurrent reader actually saw.
  public func lastWriter(of path: [String], after count: Int) throws -> WriterResult {
    guard !path.isEmpty, path.count <= RecordInput.depthLimit,
          !path.contains(where: { $0.utf8.contains(31) }) else { throw TraceError.invalidPath }
    let result = try replay(count, tracking: path)
    return WriterResult(writer: result.writer, basis: basis, skipped: result.skipped)
  }

  private func replay(_ count: Int, tracking query: [String]?) throws -> Replay {
    guard (0...commitCount).contains(count) else { throw TraceError.outOfBounds }
    var result = Replay(initial)
    for i in 0..<count {
      try result.apply(entries[i], at: i, tracking: query)
    }
    return result
  }
}

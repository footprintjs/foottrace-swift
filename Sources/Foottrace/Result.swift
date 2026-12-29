/// Invalid documents and queries fail before presenting an answer.
/// Invalid individual commits appear as gaps in the requested prefix.
public enum TraceError: Error, Sendable, Equatable {
  case invalidJSON
  case conflictingKeys
  case numberOutOfRange
  case tooDeep
  case invalidRecord
  case outOfBounds
  case invalidPath
}

public enum Basis: String, Sendable {
  case initialAndLog = "initial+log"
  case logOnly = "log-only"
}

public enum Verb: String, Sendable {
  case set, merge, append, delete
}

public struct Gap: Sendable, Equatable {
  public enum Reason: Error, Sendable, Equatable {
    case invalidBundle, invalidStage, invalidTrace, invalidPayload, invalidRedactions
    case invalidVerb, invalidPath, missingPayload, invalidAppend
  }

  /// Zero-based position within the supplied log.
  public let index: Int
  public let reason: Reason
}

public struct Snapshot: Sendable, Equatable {
  public let state: [String: JSONValue]
  public let basis: Basis
  public let skipped: [Gap]
  /// Historical marks up to this point, including paths subsequently rewritten.
  public let redactedPaths: [String]

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.basis == rhs.basis && lhs.skipped == rhs.skipped
      && lhs.redactedPaths.elementsEqual(rhs.redactedPaths, by: sameSpelling)
      && JSONValue.object(lhs.state) == .object(rhs.state)
  }
}

/// Evidence about one write, without its payload.
public struct Writer: Sendable, Equatable {
  public let runtimeStageID: String
  /// Zero-based position within the supplied log.
  public let index: Int
  public let verb: Verb

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.index == rhs.index && lhs.verb == rhs.verb
      && sameSpelling(lhs.runtimeStageID, rhs.runtimeStageID)
  }
}

public struct WriterResult: Sendable, Equatable {
  /// Nil when the writer is outside this log or a later gap obscures the evidence.
  public let writer: Writer?
  public let basis: Basis
  public let skipped: [Gap]
}

/// Retained write names with no corresponding change in the commit log.
public struct UnchangedWrites: Sendable, Equatable {
  public struct Write: Sendable, Equatable {
    public let index: Int
    public let runtimeStageID: String
    public let stageID: String
    /// Recorded read names, including missing reads, in UTF-8 byte order.
    public let readKeys: [String]

    public static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.index == rhs.index && sameSpelling(lhs.runtimeStageID, rhs.runtimeStageID)
        && sameSpelling(lhs.stageID, rhs.stageID)
        && lhs.readKeys.elementsEqual(rhs.readKeys, by: sameSpelling)
    }
  }

  public enum Reason: String, Sendable {
    case ambiguousKey = "ambiguous-key"
    case childNamespace = "child-namespace"
    case commitGap = "commit-gap"
    case malformed
    case redacted
    case repeatedStage = "repeated-stage"
    case scopeMismatch = "scope-mismatch"
    case trackingDisabled = "tracking-disabled"
    case trackingUnverified = "tracking-unverified"
    case writeBagMissing = "write-bag-missing"
  }

  public struct Gap: Sendable, Equatable {
    public let reason: Reason
    /// First affected position, or nil for a problem with the whole query.
    public let index: Int?
  }

  public let writes: [Write]
  public let gaps: [Gap]

  static func missing(_ reason: Reason, at position: Int? = nil) -> Self {
    Self(writes: [], gaps: [Gap(reason: reason, index: position)])
  }
}

extension Trace {
  /// Find retained writes to a top-level key after its last recorded change
  /// and strictly before the cutoff. Neither equal values nor capture notes
  /// in the input establish that a stage tried to write.
  public func unchangedWrites(to key: String, before count: Int) throws -> UnchangedWrites {
    guard (0...commitCount).contains(count) else { throw TraceError.outOfBounds }
    switch stages {
    case let .unavailable(reason): return .missing(reason)
    case let .indexed(evidence):
      guard isRootKey(key) else { return .missing(.ambiguousKey) }
      let history = try replay(count, tracking: [key])
      guard history.skipped.isEmpty else { return .missing(.commitGap) }
      let change = history.writer?.index ?? -1
      for i in max(0, change)..<count {
        if case let .bundle(_, _, paths, _) = commits[i].entry,
           paths.contains(where: { sameSpelling($0.parts[0], key) }) {
          return .missing(.redacted, at: i)
        }
      }

      var writes: [UnchangedWrites.Write] = []
      var gaps: [UnchangedWrites.Gap] = []
      var seen = Set<UnchangedWrites.Reason>()
      func report(_ reason: UnchangedWrites.Reason, at i: Int) {
        if seen.insert(reason).inserted { gaps.append(.init(reason: reason, index: i)) }
      }
      let name = Array(key.utf8)
      for i in (change + 1)..<count {
        switch evidence[i] {
        case let .gap(reason): report(reason, at: i)
        case .malformedBag:
          report(.trackingUnverified, at: i)
          report(.malformed, at: i)
        case let .names(keys, reads):
          guard keys.contains(name) else { report(.trackingUnverified, at: i); continue }
          guard let runtime = commits[i].runtimeID, let stage = commits[i].stageID else {
            return .missing(.commitGap)
          }
          writes.append(.init(index: i, runtimeStageID: runtime, stageID: stage, readKeys: reads))
        }
      }
      // A redacted capture can conceal the relationship between observed
      // writes. Do not expose examples from the rest of that window.
      return UnchangedWrites(writes: seen.contains(.redacted) ? [] : writes, gaps: gaps)
    }
  }
}

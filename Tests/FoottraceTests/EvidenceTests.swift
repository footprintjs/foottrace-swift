import Foundation
import Foottrace
import Testing

struct EvidenceTests {
  private func parse(_ text: String) throws -> Trace {
    try Trace(data: Data(text.utf8))
  }

  @Test func concurrentLookups() throws {
    let trace = try parse(#"""
    {"initialState":{"n":null},"commitLog":[
      {"runtimeStageId":"seed","trace":[{"path":"n","verb":"set"}],"overwrite":{"n":2}},
      {"runtimeStageId":"bump","trace":[{"path":"n","verb":"set"}],"overwrite":{"n":5}},
      {"runtimeStageId":"copy","beganAt":1,"sawUntil":2,
       "trace":[{"path":"copy","verb":"set","readKeys":["n"]}],"overwrite":{"copy":2}}
    ]}
    """#)
    let sources = try trace.readSources(of: ["n"], at: 2)
    #expect(sources.before == 0)
    #expect(sources.during == [1])
    #expect(sources.recorded)
    #expect(sources.initial == .present)
    #expect(sources.gaps.isEmpty)
    #expect(try trace.readSources(of: ["other"], at: 2).initial == .absent)
    #expect(try trace.readSources(of: ["other"], at: 2).gaps == [.unconfirmedRead])
  }

  @Test func retainedKeys() throws {
    let trace = try parse(#"""
    {"runId":"r","logAddress":{"logRunId":"r","drillPath":[]},
     "commitLog":[
      {"runtimeStageId":"load#1","stageId":"load","trace":[{"path":"n","verb":"set"}],"overwrite":{"n":2}},
      {"runtimeStageId":"save#1","stageId":"save","trace":[]},
      {"runtimeStageId":"end#1","stageId":"end","trace":[]}
     ],
     "executionTree":{"runtimeStageId":"save#1","id":"save","stageWrites":{"n":"private"},
       "stageReads":{"z":1,"a":2},"undefinedReadKeys":["z","b"],
       "next":{"runtimeStageId":"end#1","id":"end","stageWrites":{}}}}
    """#)
    let result = try trace.unchangedWrites(to: "n", before: 3)
    #expect(result.writes.count == 1)
    let retained = try #require(result.writes.first)
    #expect(retained.index == 1)
    #expect(retained.runtimeStageID == "save#1")
    #expect(retained.stageID == "save")
    #expect(retained.readKeys == ["a", "b", "z"])
    #expect(result.gaps.map(\.reason) == [.trackingUnverified])
    #expect(result.gaps.first?.index == 2)
    #expect(!String(reflecting: result).contains("private"))
    #expect(try trace.unchangedWrites(to: "n", before: 1).writes.isEmpty)
    #expect(try trace.unchangedWrites(to: "n", before: 2).gaps.isEmpty)
  }
}

extension EvidenceTests {
  @Test func savedCaptureCanRestrictButCannotVerify() throws {
    func lookup(_ channel: String, run: String = "r", from: Int = 0, to: Int = 2,
                target: String = "n", scope: String = "") throws -> UnchangedWrites {
      let trace = try parse(#"""
      {"runId":"r","logAddress":{"logRunId":"r","drillPath":[]},
       "commitLog":[
         {"idx":0,"runtimeStageId":"a","stageId":"a","trace":[]},
         {"idx":1,"runtimeStageId":"b","stageId":"b","trace":[]}
       ],
       "executionTree":[
         {"runtimeStageId":"a","id":"a","stageWrites":{"n":1}},
         {"runtimeStageId":"b","id":"b","stageWrites":{"n":2}}
       ],
       "capture":{\#(scope)"runId":"\#(run)","logAddress":{"logRunId":"r","drillPath":[]},
         "commits":{"from":\#(from),"to":\#(to)},"channels":{"writes":\#(channel)}}}
      """#)
      return try trace.unchangedWrites(to: target, before: 2)
    }

    let hidden = #"{"status":"partial","reasons":["redacted"]}"#
    let off = #"{"status":"disabled","reasons":[]}"#
    let full = #"{"status":"collected","reasons":[]}"#
    let restricted = try lookup(hidden, from: 1)
    #expect(restricted.writes.isEmpty)
    #expect(restricted.gaps.map(\.reason) == [.redacted])
    #expect(restricted.gaps.first?.index == 1)
    let disabled = try lookup(off, to: 1)
    #expect(disabled.writes.map(\.index) == [1])
    #expect(disabled.gaps.map(\.reason) == [.trackingDisabled])
    #expect(try lookup(hidden, run: "other").writes.count == 2)
    #expect(try lookup(hidden, scope: #""scope":"other","#).writes.count == 2)
    #expect(try lookup(hidden, scope: #""scope":"log","#).writes.isEmpty)
    #expect(try lookup(full, target: "other").gaps.map(\.reason) == [.trackingUnverified])
  }

  @Test func gapsAreAtomicAndWindowEndsAreExclusive() throws {
    let trace = try parse(#"""
    {"commitLog":[
      {"runtimeStageId":"a","trace":[{"verb":"delete","path":"x"}]},
      {"runtimeStageId":"bad","trace":[{"verb":"set","path":"x"}]},
      {"runtimeStageId":"pinned","beganAt":1,"trace":[{"verb":"delete","path":"z","readKeys":["x"]}]},
      {"runtimeStageId":"later","trace":[{"verb":"delete","path":"z","readKeys":["x"]}]},
      {"runtimeStageId":"repair","trace":[{"verb":"delete","path":"x"}]},
      {"runtimeStageId":"later","trace":[{"verb":"delete","path":"z","readKeys":["x"]}]}
    ]}
    """#)
    let early = try trace.readSources(of: ["x"], at: 2)
    #expect(early.before == 0)
    #expect(early.gaps.isEmpty)
    let later = try trace.readSources(of: ["x"], at: 3)
    #expect(later.before == nil)
    #expect(later.gaps == [.commitGap])
    let continued = try trace.readSources(of: ["x"], at: 5)
    #expect(!continued.recorded)
    #expect(continued.before == 4)
    #expect(continued.gaps == [.commitGap, .continuation, .unconfirmedRead])
    #expect(continued.initial == .unknown)
  }

  @Test func sparseIndicesAndEarlyRestart() throws {
    func lookup(_ first: Int, _ next: String, _ reader: Int, _ timing: String) throws -> ReadSources {
      let trace = try parse(#"""
      {"commitLog":[
        {"runtimeStageId":"a","idx":\#(first),"trace":[{"verb":"delete","path":"x"}]},
        {"runtimeStageId":"b",\#(next)"trace":[{"verb":"delete","path":"x"}]},
        {"runtimeStageId":"r","idx":\#(reader),\#(timing)
         "trace":[{"verb":"delete","path":"z","readKeys":["x"]}]}
      ]}
      """#)
      return try trace.readSources(of: ["x"], at: 2)
    }
    let start = #""beganAt":2,"#
    let uncertain = try lookup(0, "", 4, start)
    #expect(uncertain.before == 0)
    #expect(uncertain.during == [1])
    #expect(uncertain.gaps.isEmpty)
    let restarted = try lookup(8, #""idx":0,"#, 1, #""beganAt":0,"#)
    #expect(restarted.before == 0)
    #expect(restarted.during.isEmpty)
    let invalid = try lookup(0, "", 2, start)
    #expect(invalid.gaps == [.invalidWindow])
    #expect(invalid.before == nil)
    #expect(invalid.during == [0,1])
    let badEnd = try lookup(0, "", 2, #""beganAt":1,"sawUntil":1,"#)
    #expect(badEnd.before == 0)
    #expect(badEnd.during == [1])
    #expect(badEnd.gaps == [.invalidWindow])
  }

  @Test func parentEffectsAndMasks() throws {
    let trace = try parse(#"""
    {"initialState":{"p":{"x":null}},"commitLog":[
     {"runtimeStageId":"a","trace":[{"verb":"set","path":"p"}],"overwrite":{"p":{"x":null}}},
     {"runtimeStageId":"r","trace":[{"verb":"delete","path":"z","readKeys":["p\u001fx","p.x"]}]},
     {"runtimeStageId":"b","trace":[{"verb":"delete","path":"p"}]},
     {"runtimeStageId":"s","trace":[{"verb":"delete","path":"z","readKeys":["p\u001fx"]}]},
     {"runtimeStageId":"c","trace":[{"verb":"set","path":"p"}],"overwrite":{"p":{"x":"private"}},"redactedPaths":["p"]},
     {"runtimeStageId":"t","trace":[{"verb":"delete","path":"z","readKeys":["p\u001fx"]}]}
    ]}
    """#)
    let same = try trace.readSources(of: ["p","x"], at: 1)
    #expect(same.before == nil)
    #expect(same.initial == .present)
    #expect(same.recorded)
    #expect(try trace.readSources(of: ["p.x"], at: 1).initial == .absent)
    #expect(try trace.readSources(of: ["p","x"], at: 3).before == 2)
    let masked = try trace.readSources(of: ["p","x"], at: 5)
    #expect(masked.gaps == [.redacted])
    #expect(!String(reflecting: masked).contains("private"))
    #expect(try trace.readSources(of: ["other"], at: 5).gaps == [.unconfirmedRead])
  }

  @Test func invalidQueriesThrowAndEvidenceGapsDoNot() throws {
    let trace = try parse(#"{"commitLog":[{"runtimeStageId":"a","trace":[]}]}"#)
    #expect(throws: TraceError.invalidPath) { try trace.readSources(of: [], at: 0) }
    #expect(throws: TraceError.outOfBounds) { try trace.readSources(of: [], at: 1) }
    #expect(throws: TraceError.outOfBounds) { try trace.readSources(of: [], at: -1) }
    #expect(throws: TraceError.invalidPath) { try trace.readSources(of: ["a\u{1f}b"], at: 0) }
    #expect(throws: TraceError.outOfBounds) { try trace.readSources(of: ["n"], at: 1) }
    #expect(throws: TraceError.outOfBounds) { try trace.readSources(of: ["n"], at: -1) }
    #expect(throws: TraceError.outOfBounds) { try trace.unchangedWrites(to: "n", before: -1) }
    #expect(throws: TraceError.outOfBounds) { try trace.unchangedWrites(to: "n", before: 2) }
    #expect(try trace.unchangedWrites(to: "n", before: 1).gaps.map(\.reason) == [.malformed])
  }
}

extension EvidenceTests {
  @Test func effectiveMaskIncludesAnArrayButNotAnObjectSibling() throws {
    func answer(_ items: String) throws -> ReadSources {
      let trace = try parse(#"""
      {"initialState":{"p":{"items":\#(items)}},"commitLog":[
        {"runtimeStageId":"a","trace":[],"redactedPaths":["p\u001fitems\u001f0"]},
        {"runtimeStageId":"b","trace":[{"path":"other","verb":"delete","readKeys":["p\u001fitems\u001f1"]}]}
      ]}
      """#)
      return try trace.readSources(of: ["p","items","1"], at: 1)
    }
    #expect(try answer("[1,2]").gaps == [.redacted])
    #expect(try answer("7").gaps == [.redacted])
    #expect(try answer(#"{"0":1,"1":2}"#).gaps.isEmpty)
  }

  @Test func identifiersAndNamesUseExactUTF8() throws {
    let trace = try parse(#"""
    {"runId":"r","logAddress":{"logRunId":"r","drillPath":[]},
     "commitLog":[
      {"runtimeStageId":"é","stageId":"a","trace":[]},
      {"runtimeStageId":"e\u0301","stageId":"b","trace":[{"path":"other","verb":"delete","readKeys":["é"]}]}
     ],
     "executionTree":[
      {"id":"a","runtimeStageId":"é","stageWrites":{"é":null},"stageReads":{"é":0},"undefinedReadKeys":["e\u0301"]},
      {"id":"b","runtimeStageId":"e\u0301","stageWrites":{"e\u0301":null}}
     ]}
    """#)
    #expect(try trace.readSources(of: ["é"], at: 1).gaps.isEmpty)
    #expect(try trace.readSources(of: ["e\u{301}"], at: 1).gaps == [.unconfirmedRead])
    let retained = try trace.unchangedWrites(to: "é", before: 2)
    #expect(retained.writes.map(\.index) == [0])
    #expect(retained.gaps.map(\.reason) == [.trackingUnverified])
    let names = try #require(retained.writes.first?.readKeys)
    #expect(names.map { Array($0.utf8) } == [[101,204,129],[195,169]])
    #expect(try trace.unchangedWrites(to: "e\u{301}", before: 2).writes.map(\.index) == [1])
  }
}

extension EvidenceTests {
  @Test func unnumberedReaderCanBeBoundedByALaterIndex() throws {
    func lookup(_ end: Int) throws -> ReadSources {
      let trace = try parse(#"""
      {"commitLog":[
        {"runtimeStageId":"a","idx":0,"trace":[{"path":"x","verb":"delete"}]},
        {"runtimeStageId":"b","trace":[{"path":"x","verb":"delete"}]},
        {"runtimeStageId":"r","beganAt":2,"trace":[{"path":"y","verb":"delete","readKeys":["x"]}]},
        {"runtimeStageId":"c","idx":\#(end),"trace":[{"path":"x","verb":"delete"}]}
      ]}
      """#)
      return try trace.readSources(of: ["x"], at: 2)
    }
    let bounded = try lookup(5)
    #expect(bounded.before == 0)
    #expect(bounded.during == [1])
    #expect(bounded.gaps.isEmpty)
    let restart = try lookup(0)
    #expect(restart.before == nil)
    #expect(restart.during == [0,1])
    #expect(restart.gaps == [.invalidWindow])
  }

  @Test func stageIdentityAndChildScopeAreRequired() throws {
    let trace = try parse(#"""
    {"runId":"r","logAddress":{"logRunId":"r","drillPath":[]},
     "commitLog":[
       {"runtimeStageId":"a","stageId":"a","trace":[]},
       {"runtimeStageId":"b","stageId":"b","trace":[]},
       {"runtimeStageId":"c","stageId":"c","trace":[]},
       {"runtimeStageId":"d","stageId":"d","trace":[]},
       {"runtimeStageId":"e","stageId":"e","trace":[]},
       {"runtimeStageId":"a","stageId":"a","trace":[]}
     ],
     "executionTree":[
       {"id":"a","runtimeStageId":"a","stageWrites":{"n":1}},
       {"id":"b","runtimeStageId":"b","stageWrites":{"n":1}},
       {"id":"b","runtimeStageId":"b","stageWrites":{"n":2}},
       {"id":"wrong","runtimeStageId":"c","stageWrites":{"n":3}},
       {"branches":[[{"id":"d","runtimeStageId":"d","stageWrites":{"n":4}}]]},
       {"id":"e","runtimeStageId":"e"}
     ]}
    """#)
    let result = try trace.unchangedWrites(to: "n", before: 6)
    #expect(result.writes.isEmpty)
    #expect(result.gaps.map(\.index) == [0,2,3,4])
    #expect(result.gaps.map(\.reason) == [.repeatedStage, .scopeMismatch, .childNamespace, .writeBagMissing])
    #expect(try trace.unchangedWrites(to: "n", before: 1).gaps.map(\.reason) == [.repeatedStage])
    #expect(try trace.unchangedWrites(to: "x.y", before: 2).gaps.map(\.reason) == [.ambiguousKey])
  }

  @Test func malformedBagsAndBrokenRowsLeaveGaps() throws {
    func answer(_ row: String) throws -> UnchangedWrites {
      let trace = try parse(#"""
      {"runId":"r","logAddress":{"logRunId":"r","drillPath":[]},"initialState":{"a":[]},
       "commitLog":[{"runtimeStageId":"a","stageId":"a","trace":[\#(row)],"overwrite":{"a":{"2":1}}}],
       "executionTree":{"id":"a","runtimeStageId":"a","stageWrites":{"n":1},"stageReads":42}}
      """#)
      return try trace.unchangedWrites(to: "n", before: 1)
    }
    let malformed = try answer("")
    #expect(malformed.writes.isEmpty)
    #expect(malformed.gaps.map(\.reason) == [.trackingUnverified,.malformed])
    let damaged = try answer(#"{"verb":"set","path":"a\u001f2"}"#)
    #expect(damaged.gaps.map(\.reason) == [.commitGap])
    let missing = try answer(#"{"verb":"set","path":"other"}"#)
    #expect(missing.gaps.map(\.reason) == [.commitGap])
  }

  @Test func redactedAtLastChangeAndResetByANewerChange() throws {
    let trace = try parse(#"""
    {"runId":"r","logAddress":{"logRunId":"r","drillPath":[]},
     "commitLog":[
        {"runtimeStageId":"a","stageId":"a","trace":[{"path":"p","verb":"set"}],
         "overwrite":{"p":{"s":1}},"redactedPaths":["p\u001fs"]},
        {"runtimeStageId":"b","stageId":"b","trace":[]},
        {"runtimeStageId":"c","stageId":"c","trace":[{"path":"p","verb":"delete"}]},
        {"runtimeStageId":"d","stageId":"d","trace":[]}
     ],
     "executionTree":[
        {"id":"b","runtimeStageId":"b","stageWrites":{"p":null}},
        {"id":"d","runtimeStageId":"d","stageWrites":{"p":null}}
     ]}
    """#)
    let hidden = try trace.unchangedWrites(to: "p", before: 2)
    #expect(hidden.writes.isEmpty)
    #expect(hidden.gaps.map(\.reason) == [.redacted])
    #expect(hidden.gaps.first?.index == 0)
    let later = try trace.unchangedWrites(to: "p", before: 4)
    #expect(later.gaps.isEmpty)
    #expect(later.writes.map(\.index) == [3])
  }
}

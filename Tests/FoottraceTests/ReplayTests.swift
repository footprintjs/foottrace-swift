import Foundation
import Foottrace
import Testing

private func readTrace(_ source: String) throws -> Trace {
  try Trace(data: Data(source.utf8))
}

@Test func positionsAndImmutableHistory() throws {
  let trace = try readTrace(#"""
  {"initialState":{"n":1},"commitLog":[
    {"runtimeStageId":"empty#9","trace":[]},
    {"runtimeStageId":"copy#1","trace":[{"verb":"set","path":"n"}],"overwrite":{"n":null}},
    {"runtimeStageId":"drop#2","trace":[{"verb":"delete","path":"n"}]}
  ]}
  """#)
  #expect(trace.commitCount == 3)
  let initial = try trace.state(after: 0)
  let saved = try trace.state(after: 2)
  #expect(initial.basis == .initialAndLog)
  #expect(try trace.state(after: 1) == initial)
  #expect(try trace.state(after: 3).state["n"] == nil)
  #expect(saved.state["n"] == .null)
  #expect(initial.state["n"] == .number(1))
  #expect(try trace.lastWriter(of: ["n"], after: 0).writer == nil)
  let deletion = try #require(trace.lastWriter(of: ["n"], after: 3).writer)
  #expect(deletion.index == 2)
  #expect(deletion.verb == .delete)
  #expect(deletion.runtimeStageID == "drop#2")
  #expect(throws: TraceError.outOfBounds) { try trace.state(after: -1) }
  #expect(throws: TraceError.outOfBounds) { try trace.lastWriter(of: ["n"], after: 4) }
  #expect(throws: TraceError.invalidPath) { try trace.lastWriter(of: [], after: 1) }
  #expect(throws: TraceError.invalidPath) { try trace.lastWriter(of: ["a\u{1f}b"], after: 1) }
}

@Test func invalidBundlesAreAtomicAndEraseWriterCertainty() throws {
  let trace = try readTrace(#"""
  {"commitLog":[
    {"runtimeStageId":"a#0","trace":[{"verb":"set","path":"n"}],"overwrite":{"n":1}},
    {"runtimeStageId":"b#1","trace":[{"verb":"set","path":"n"},{"verb":"set","path":"x"}],"overwrite":{"n":8}},
    {"runtimeStageId":"c#2","trace":[{"verb":"delete","path":"n"},{"verb":"unknown","path":"z"}]},
    {"runtimeStageId":"d#3","trace":[{"verb":"set","path":"x"}],"overwrite":{"x":2}}
  ]}
  """#)
  let snapshot = try trace.state(after: 4)
  #expect(snapshot.basis == .logOnly)
  #expect(snapshot.state == ["n": .number(1), "x": .number(2)])
  #expect(snapshot.skipped.map(\.index) == [1,2])
  #expect(snapshot.skipped.map(\.reason) == [.missingPayload, .invalidVerb])
  let earlier = try trace.lastWriter(of: ["n"], after: 4)
  #expect(earlier.skipped == snapshot.skipped)
  #expect(earlier.writer == nil)
  #expect(try trace.lastWriter(of: ["x"], after: 4).writer?.index == 3)
}

@Test func malformedEnvelopeAndTraceDoNotPreventRecovery() throws {
  let trace = try readTrace(#"""
  {"commitLog":[null,{"trace":[]},{"runtimeStageId":"a","trace":false},
    {"runtimeStageId":"b","trace":[{"verb":"delete","path":0}]},
    {"runtimeStageId":"c","trace":[],"updates":[]},
    {"runtimeStageId":"d","trace":[],"redactedPaths":[false]},
    {"runtimeStageId":"e","trace":[{"path":"","verb":"set"}],"overwrite":{"":true}}]}
  """#)
  let result = try trace.state(after: 7)
  #expect(result.skipped.map(\.index) == Array(0..<6))
  #expect(result.state[""] == .bool(true))
  #expect(try trace.lastWriter(of: [""], after: 7).writer?.index == 6)
}

@Test func nestedEditsAndLiteralDotsAreIndependent() throws {
  let trace = try readTrace(#"""
  {"commitLog":[
    {"runtimeStageId":"a","trace":[{"verb":"set","path":"p.x"},{"verb":"set","path":"p\u001fx"}],
      "overwrite":{"p.x":7,"p":{"x":1}}},
    {"runtimeStageId":"b","trace":[{"verb":"merge","path":"p"}],"updates":{"p":{"y":true}}},
    {"runtimeStageId":"c","trace":[{"verb":"set","path":"p"}],"overwrite":{"p":{"x":2}}},
    {"runtimeStageId":"d","trace":[{"verb":"delete","path":"p"},{"verb":"delete","path":"unused\u001fz"}]}
  ]}
  """#)
  #expect(try trace.lastWriter(of: ["p","x"], after: 2).writer?.index == 0)
  #expect(try trace.lastWriter(of: ["p"], after: 1).writer?.index == 0)
  #expect(try trace.lastWriter(of: ["p","x"], after: 3).writer?.index == 2)
  #expect(try trace.lastWriter(of: ["p","x"], after: 4).writer?.index == 3)
  #expect(try trace.lastWriter(of: ["p.x"], after: 4).writer?.index == 0)
  #expect(try trace.state(after: 2).state["p"] == .object(["x": .number(1), "y": .bool(true)]))
  #expect(try trace.state(after: 4).state == ["p.x": .number(7)])
}

@Test func mergeArraysAndAppendUseDifferentRules() throws {
  let trace = try readTrace(#"""
  {"initialState":{"a":[1],"b":{"x":[1],"y":5}},"commitLog":[
    {"runtimeStageId":"a","trace":[{"verb":"append","path":"a"},{"verb":"merge","path":"b"}],
      "overwrite":{"a":[1,2]},"updates":{"b":{"x":[1,true,2,2,null,null,{},{}]}}}
  ]}
  """#)
  let result = try trace.state(after: 1)
  #expect(result.state["a"] == .array([.number(1),.number(1),.number(2)]))
  #expect(result.state["b"] == .object(["y":.number(5), "x":.array([
    .number(1),.bool(true),.number(2),.null,.object([:]),.object([:])
  ])]))
}

@Test func redactionAndUntrustedPayload() throws {
  let trace = try readTrace(#"""
  {"commitLog":[
    {"runtimeStageId":"a","trace":[{"verb":"set","path":"profile"}],
      "overwrite":{"profile":{"name":"private-example","ok":1}},"redactedPaths":["profile\u001fname"]},
    {"runtimeStageId":"b","trace":[{"verb":"set","path":"profile\u001fname"}],
      "overwrite":{"profile":{"name":"public"}}},
    {"runtimeStageId":"c","trace":[{"verb":"append","path":"a"}],
      "overwrite":{"a":"REDACTED"},"redactedPaths":["a"]}]}
  """#)
  let first = try trace.state(after: 1)
  #expect(first.state["profile"] == .object(["name":.string("REDACTED"), "ok":.number(1)]))
  let later = try trace.state(after: 3)
  #expect(later.state["profile"] == .object(["name":.string("public"), "ok":.number(1)]))
  #expect(later.state["a"] == .string("REDACTED"))
  #expect(later.skipped.isEmpty)
  #expect(later.redactedPaths == ["profile\u{1f}name","a"])
  #expect(!String(reflecting: trace).contains("private-example"))
  let attribution = try trace.lastWriter(of: ["profile"], after: 1)
  #expect(!String(reflecting: attribution).contains("private-example"))
}

@Test func arrayMergeHandlesExistingAndNewValues() throws {
  let trace = try readTrace(#"""
  {"initialState":{"clear":[1,2],"old":[2,2,1],"indexed":[1,{"x":true}]},"commitLog":[
    {"runtimeStageId":"patch","trace":[
       {"verb":"merge","path":"clear"},{"verb":"merge","path":"old"},
       {"verb":"merge","path":"indexed"},{"verb":"merge","path":"new"}],
     "updates":{"clear":[],"old":[1,3],"indexed":{"1":{"y":4}},"new":[1,1]}}
  ]}
  """#)
  let result = try trace.state(after: 1)
  #expect(result.state["clear"] == .array([]))
  #expect(result.state["old"] == .array([.number(2),.number(1),.number(3)]))
  #expect(result.state["indexed"] == .object([
    "0":.number(1), "1":.object(["x":.bool(true),"y":.number(4)])
  ]))
  #expect(result.state["new"] == .array([.number(1),.number(1)]))
}

@Test func literalMarkerIsDataAndBrokenMaskCannotExposeAPayload() throws {
  let trace = try readTrace(#"""
  {"commitLog":[
    {"runtimeStageId":"a","trace":[{"verb":"set","path":"x"}],"overwrite":{"x":"REDACTED"}},
    {"runtimeStageId":"b","trace":[{"verb":"set","path":"x"}],"overwrite":{"x":37},"redactedPaths":["x"]},
    {"runtimeStageId":"c","trace":[{"verb":"set","path":"data"}],"overwrite":{"data":[1,2]},
      "redactedPaths":["data\u001f0"]}]}
  """#)
  let first = try trace.state(after: 1)
  #expect(first.state["x"] == .string("REDACTED"))
  #expect(first.redactedPaths.isEmpty)
  let final = try trace.state(after: 3)
  #expect(final.state["x"] == .string("REDACTED"))
  #expect(final.state["data"] == .string("REDACTED"))
  #expect(final.redactedPaths == ["x","data\u{1f}0"])
}

@Test func boundaryParentMustChangeChildAcrossWholeCommit() throws {
  let trace = try readTrace(#"""
  {"commitLog":[
    {"runtimeStageId":"seed","trace":[{"verb":"set","path":"p"}],"overwrite":{"p":{"x":1}}},
    {"runtimeStageId":"same","trace":[{"verb":"set","path":"p"}],"overwrite":{"p":{"x":1,"y":2}}},
    {"runtimeStageId":"merge","trace":[{"verb":"merge","path":"p"}],"updates":{"p":{"x":1}}},
    {"runtimeStageId":"restore","trace":[{"verb":"delete","path":"p"},{"verb":"set","path":"p"}],"overwrite":{"p":{"x":1}}},
    {"runtimeStageId":"direct","trace":[{"verb":"set","path":"p\u001fx"}],"overwrite":{"p":{"x":1}}},
    {"runtimeStageId":"remove","trace":[{"verb":"set","path":"p"}],"overwrite":{"p":{}}},
    {"runtimeStageId":"restore-null","trace":[{"verb":"set","path":"p"}],"overwrite":{"p":{"x":null}}}
  ]}
  """#)
  for (i, expected) in [0,0,0,0,4,5,6].enumerated() {
    #expect(try trace.lastWriter(of: ["p", "x"], after: i + 1).writer?.index == expected)
  }
}

@Test func boundaryParentMaskCoversAppendedPayload() throws {
  let trace = try readTrace(#"""
  {"commitLog":[{"runtimeStageId":"hide","trace":[{"path":"p\u001fx","verb":"append"}],
    "overwrite":{"p":{"x":"masked"}},"redactedPaths":["p"]}]}
  """#)
  let point = try trace.state(after: 1)
  #expect(point.skipped.isEmpty)
  #expect(point.state == ["p": .string("REDACTED")])
}

@Test func boundaryDepthCountsEmptyContainers() throws {
  func record(_ count: Int) -> Data {
    Data((#"{"commitLog":[],"other":"# + String(repeating: "[", count: count)
          + String(repeating: "]", count: count) + "}").utf8)
  }
  _ = try Trace(data: record(119))
  #expect(throws: TraceError.tooDeep) { try Trace(data: record(120)) }
}

@Test func mergeArraysMatchTheRecordReader() throws {
  // Five one-commit records checked against Foottrace 4.6.3.
  let cases = [
    ("{}", "[1,1,2]", "[1,1,2]"),
    (#"{"a":[0,0]}"#, "[1,1,2]", "[0,1,2]"),
    (#"{"a":[1,2]}"#, "[]", "[]"),
    (#"{"a":[1,2]}"#, #"{"extra":3}"#, #"{"0":1,"1":2,"extra":3}"#),
    (#"{"a":{"x":1}}"#, #"{"extra":3}"#, #"{"x":1,"extra":3}"#)
  ]
  for (initial, patch, expected) in cases {
    let trace = try readTrace(#"""
    {"initialState":\#(initial),"commitLog":[{
      "runtimeStageId":"stage#0","trace":[{"path":"a","verb":"merge"}],"updates":{"a":\#(patch)}
    }]}
    """#)
    let point = try trace.state(after: 1)
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(expected.utf8))
    #expect(point.skipped.isEmpty)
    #expect(point.state == ["a": value])
  }
}

@Test func writerDependsOnlyOnVisibleChanges() throws {
  for mask in ["p", #"p\u001fx"#] {
    for hidden in [1, 2] {
      let trace = try readTrace(#"""
      {"commitLog":[
        {"runtimeStageId":"seed","trace":[{"verb":"set","path":"p"}],"overwrite":{"p":{"x":1}}},
        {"runtimeStageId":"hide","trace":[{"verb":"set","path":"p"}],
         "overwrite":{"p":{"x":\#(hidden)}},"redactedPaths":["\#(mask)"]},
        {"runtimeStageId":"repeat","trace":[{"verb":"set","path":"p"}],
         "overwrite":{"p":{"x":3}},"redactedPaths":["\#(mask)"]}
      ]}
      """#)
      for count in [2, 3] {
        let answer = try trace.lastWriter(of: ["p", "x"], after: count)
        #expect(answer.writer?.index == 1)
      }
    }
  }
}

@Test func overlapAlwaysHidesTheSubtree() throws {
  for masks in [#"["p","p\u001fx"]"#, #"["p\u001fx","p"]"#] {
    for value in ["{}", #"{"x":"REDACTED"}"#, #"{"x":1}"#] {
      let trace = try readTrace(#"""
      {"commitLog":[
        {"runtimeStageId":"seed","trace":[{"verb":"set","path":"p"}],"overwrite":{"p":{"x":"REDACTED"}}},
        {"runtimeStageId":"hide","trace":[{"path":"p","verb":"set"},{"path":"p","verb":"merge"}],
         "overwrite":{"p":\#(value)},"updates":{"p":{"x":1}},"redactedPaths":\#(masks)}
      ]}
      """#)
      #expect(try trace.state(after: 2).state == ["p": .string("REDACTED")])
      let writer = try #require(trace.lastWriter(of: ["p","x"], after: 2).writer)
      #expect(writer.index == 1)
      #expect(writer.verb == .set)
    }
  }
}

@Test func overlapUnrelatedTransientSpellingIsNotAnAmbiguousPair() throws {
  let trace = try readTrace(#"""
  {"initialState":{"p":{"é":1}},"commitLog":[
    {"runtimeStageId":"change","trace":[{"path":"q","verb":"set"},{"path":"p","verb":"set"}],
     "overwrite":{"q":2,"p":{"e\u0301":3}},"redactedPaths":["p\u001fe\u0301"]}
  ]}
  """#)
  #expect(try trace.state(after: 1).state["p"] == .object(["e\u{301}": .string("REDACTED")]))
  #expect(try trace.lastWriter(of: ["q"], after: 1).writer?.index == 0)
}

@Test func denseIndicesAndUnrepresentableHoles() throws {
  let trace = try readTrace(#"""
  {"commitLog":[
    {"runtimeStageId":"numbers","trace":[{"path":"a","verb":"set"}],"overwrite":{"a":[1,2]}},
    {"runtimeStageId":"update","trace":[{"path":"a\u001f1","verb":"set"}],"overwrite":{"a":{"1":3}}},
    {"runtimeStageId":"extend","trace":[{"path":"a\u001f2","verb":"set"}],"overwrite":{"a":[0,0,4]}},
    {"runtimeStageId":"skip","trace":[{"path":"n","verb":"set"},{"path":"a\u001f0","verb":"delete"}],"overwrite":{"n":1}},
    {"runtimeStageId":"sparse","trace":[{"path":"a\u001f8","verb":"set"}],"overwrite":{"a":{"8":4}}},
    {"runtimeStageId":"named","trace":[{"path":"a\u001fother","verb":"set"}],"overwrite":{"a":{"other":42}}},
    {"runtimeStageId":"nested","trace":[{"path":"b","verb":"set"}],"overwrite":{"b":[{"item":[3]}]}},
    {"runtimeStageId":"extend-inner","trace":[{"path":"b\u001f0\u001fitem","verb":"append"}],"overwrite":{"b":{"0":{"item":[7]}}}}
  ]}
  """#)
  #expect(try trace.state(after: 2).state["a"] == .array([.number(1),.number(3)]))
  #expect(try trace.lastWriter(of: ["a","1"], after: 1).writer?.index == 0)
  #expect(try trace.lastWriter(of: ["a","1"], after: 2).writer?.index == 1)
  let end = try trace.state(after: 8)
  #expect(end.state == [
    "a": .array([.number(1), .number(3), .number(4)]),
    "b": .array([.object(["item": .array([.number(3),.number(7)])])])
  ])
  #expect(end.skipped.map(\.index) == [3,4,5])
  #expect(try trace.lastWriter(of: ["a","1"], after: 8).writer == nil)
}

@Test func overlappingMasksCheckSpellingBeforeHidingTheParent() throws {
  for key in ["é", "e\u{301}"] {
    for field in ["é", "e\u{301}"] {
      let child = "p\u{1f}inner\u{1f}" + field
      for marks in [["p", child], [child, "p"]] {
        let encoded = String(decoding: try JSONEncoder().encode(marks), as: UTF8.self)
        let trace = try readTrace(#"""
        {"commitLog":[{"runtimeStageId":"save","trace":[{"path":"p","verb":"set"}],
          "overwrite":{"p":{"inner":{"\#(key)":1}}},"redactedPaths":\#(encoded)}]}
        """#)
        #expect(try trace.state(after: 0).state.isEmpty)
        if key.utf8.elementsEqual(field.utf8) {
          let result = try trace.state(after: 1)
          #expect(result.state == ["p": .string("REDACTED")])
          #expect(result.redactedPaths.map { Array($0.utf8) } == marks.map { Array($0.utf8) })
          #expect(try trace.lastWriter(of: ["p"], after: 1).writer?.index == 0)
        } else {
          #expect(throws: TraceError.conflictingKeys) { try trace.state(after: 1) }
          #expect(throws: TraceError.conflictingKeys) { try trace.lastWriter(of: ["p"], after: 1) }
        }
      }
    }
  }
}

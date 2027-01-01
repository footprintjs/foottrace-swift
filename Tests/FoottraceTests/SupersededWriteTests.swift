import Foundation
import Foottrace
import Testing

struct SupersededWriteTests {
  @Test func replacingParentPreservesEvidenceAndUnrelatedChanges() throws {
    let trace = try Trace(data: Data(#"""
    {"initialState":{"a":{"x":3},"input":7},"commitLog":[
      {"runtimeStageId":"change","trace":[
        {"path":"a\u001fx","verb":"set","readKeys":["input"]},
        {"path":"b","verb":"set"},{"path":"a","verb":"set"}
      ],"overwrite":{"a":{},"b":2}},
      {"runtimeStageId":"reader","trace":[{"path":"result","verb":"set","readKeys":["a\u001fx"]}],
       "overwrite":{"result":null}}
    ]}
    """#.utf8))
    let snapshot = try trace.state(after: 1)
    #expect(snapshot.skipped.isEmpty)
    #expect(snapshot.state == ["a": .object([:]), "b": .number(2), "input": .number(7)])
    #expect(try trace.state(after: 0).state["a"] == .object(["x": .number(3)]))
    #expect(try trace.lastWriter(of: ["a", "x"], after: 1).writer?.index == 0)
    #expect(try trace.readSources(of: ["input"], at: 0).recorded)
    let sources = try trace.readSources(of: ["a", "x"], at: 1)
    #expect(sources.before == 0)
    #expect(sources.gaps.isEmpty)
  }

  @Test func supersededTailKeepsDirectWriterEvenWhenChildRemainsAbsent() throws {
    let trace = try Trace(data: Data(#"""
    {"initialState":{"a":{}},"commitLog":[
      {"runtimeStageId":"change","trace":[
        {"path":"a\u001fx\u001flist","verb":"append"},{"path":"a\u001fx","verb":"set"},
        {"path":"a","verb":"delete"}
      ]}
    ]}
    """#.utf8))
    let snapshot = try trace.state(after: 1)
    #expect(snapshot.skipped.isEmpty)
    #expect(snapshot.state.isEmpty)
    let writer = try trace.lastWriter(of: ["a", "x", "list"], after: 1).writer
    #expect(writer?.index == 0)
    #expect(writer?.verb == .append)
  }

  @Test func invalidOperandsStillRejectEntireCommit() throws {
    let trace = try Trace(data: Data(#"""
    {"initialState":{"a":{},"keep":1},"commitLog":[
      {"runtimeStageId":"earlier","trace":[{"path":"a","verb":"set"},{"path":"a\u001fx","verb":"set"}],"overwrite":{"a":{}}},
      {"runtimeStageId":"sibling","trace":[{"path":"ab\u001fx","verb":"set"},{"path":"a","verb":"set"}],"overwrite":{"a":{}}},
      {"runtimeStageId":"merge","trace":[{"path":"a\u001fx","verb":"set"},{"path":"a","verb":"merge"}],"updates":{"a":{}}},
      {"runtimeStageId":"append","trace":[{"path":"a\u001fx","verb":"set"},{"path":"a","verb":"append"}],"overwrite":{"a":[]}},
      {"runtimeStageId":"parent","trace":[{"path":"keep","verb":"delete"},{"path":"a\u001fx","verb":"set"},{"path":"a","verb":"set"}]},
      {"runtimeStageId":"delta","trace":[{"path":"a\u001fx","verb":"merge"},{"path":"a","verb":"delete"}]},
      {"runtimeStageId":"spelling","trace":[{"path":"e\u0301\u001fx","verb":"append"},{"path":"\u00e9","verb":"delete"}]}
    ]}
    """#.utf8))
    let snapshot = try trace.state(after: 7)
    #expect(snapshot.state == ["a": .object([:]), "keep": .number(1)])
    #expect(snapshot.skipped.map(\.index) == Array(0..<7))
    #expect(snapshot.skipped.allSatisfy { $0.reason == .missingPayload })
  }

  @Test func retainedChildAndExplicitNullAreValidValues() throws {
    let trace = try Trace(data: Data(#"""
    {"commitLog":[
      {"runtimeStageId":"change","trace":[{"path":"a\u001fx","verb":"set"},{"path":"a","verb":"set"}],
       "overwrite":{"a":{"x":null}}}
    ]}
    """#.utf8))
    let snapshot = try trace.state(after: 1)
    #expect(snapshot.skipped.isEmpty)
    #expect(snapshot.state["a"] == .object(["x": .null]))
  }

  @Test func replacementScalarDoesNotDescribeAnEarlierAppendTail() throws {
    let trace = try Trace(data: Data(#"""
    {"commitLog":[
      {"runtimeStageId":"change","trace":[{"path":"a\u001fx","verb":"append"},{"path":"a","verb":"set"}],
       "overwrite":{"a":{"x":1}}},
      {"runtimeStageId":"broken","trace":[{"path":"a\u001fx","verb":"append"}],"overwrite":{"a":{"x":2}}}
    ]}
    """#.utf8))
    let snapshot = try trace.state(after: 2)
    #expect(snapshot.state["a"] == .object(["x": .number(1)]))
    #expect(snapshot.skipped.map(\.index) == [1])
    #expect(snapshot.skipped.map(\.reason) == [.invalidAppend])
  }

  @Test func finalArrayAppliesOnceWithoutInventingIntermediateHoles() throws {
    let trace = try Trace(data: Data(#"""
    {"initialState":{"a":[]},"commitLog":[
      {"runtimeStageId":"replace","trace":[{"path":"a\u001f1","verb":"set"},{"path":"a","verb":"set"}],
       "overwrite":{"a":[null,9]}},
      {"runtimeStageId":"sparse","trace":[{"path":"a\u001f3","verb":"set"}],"overwrite":{"a":{"3":7}}}
    ]}
    """#.utf8))
    let snapshot = try trace.state(after: 2)
    #expect(snapshot.state["a"] == .array([.null, .number(9)]))
    #expect(snapshot.skipped.map(\.index) == [1])
    #expect(snapshot.skipped.map(\.reason) == [.invalidPath])
  }
}

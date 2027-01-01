import Foundation
import Foottrace
import Testing

struct PortableTests {
  @Test func fullModeParentMergePreservesSiblingAndChildEvidence() throws {
    let trace = try Trace(data: Data(#"""
    {"initialState":{"c":{"y":{}},"b":0},"commitLog":[
      {"runtimeStageId":"change","trace":[
        {"path":"c\u001fy","verb":"merge","readKeys":["input"]},
        {"path":"c","verb":"merge"},{"path":"b","verb":"set"}
      ],"updates":{"c":[1]},"overwrite":{"b":2}},
      {"runtimeStageId":"read","trace":[{"path":"v","verb":"set","readKeys":["c\u001fy"]}],
       "overwrite":{"v":null}}
    ]}
    """#.utf8))
    let snapshot = try trace.state(after: 1)
    #expect(snapshot.skipped.isEmpty)
    #expect(snapshot.state == ["c": .array([.number(1)]), "b": .number(2)])
    #expect(try trace.lastWriter(of: ["c", "y"], after: 1).writer?.verb == .merge)
    #expect(try trace.readSources(of: ["input"], at: 0).recorded)
    #expect(try trace.readSources(of: ["c", "y"], at: 1).before == 0)
  }

  @Test func nestedReplacementRecognizesScalarsNullAndArrayClears() throws {
    let trace = try Trace(data: Data(#"""
    {"initialState":{"a":{"keep":1,"x":[2]}},"commitLog":[
      {"runtimeStageId":"clear","trace":[{"path":"a\u001fx\u001f0","verb":"merge"},{"path":"a","verb":"merge"}],"updates":{"a":{"x":[]}}},
      {"runtimeStageId":"null","trace":[{"path":"a\u001fx\u001fy","verb":"merge"},{"path":"a","verb":"merge"}],"updates":{"a":{"x":null}}},
      {"runtimeStageId":"scalar","trace":[{"path":"a\u001fx\u001fy","verb":"merge"},{"path":"a","verb":"merge"}],"updates":{"a":{"x":false}}}
    ]}
    """#.utf8))
    let expected: [JSONValue] = [.array([]), .null, .bool(false)]
    for (offset, value) in expected.enumerated() {
      let snapshot = try trace.state(after: offset + 1)
      #expect(snapshot.skipped.isEmpty)
      #expect(snapshot.state["a"] == .object(["keep": .number(1), "x": value]))
    }
  }

  @Test func missingMergeNeedsProofOfALaterReplacementInUpdates() throws {
    let trace = try Trace(data: Data(#"""
    {"initialState":{"a":[4,5],"b":0},"commitLog":[
      {"runtimeStageId":"union","trace":[{"path":"b","verb":"set"},{"path":"a\u001f1","verb":"merge"},{"path":"a","verb":"merge"}],"updates":{"a":[9]},"overwrite":{"b":1}},
      {"runtimeStageId":"insideUnion","trace":[{"path":"a\u001f0\u001fk","verb":"merge"},{"path":"a","verb":"merge"}],"updates":{"a":[9]}},
      {"runtimeStageId":"field","trace":[{"path":"a\u001fx","verb":"merge"},{"path":"a","verb":"merge"}],"updates":{"a":{"y":1}}},
      {"runtimeStageId":"order","trace":[{"path":"a","verb":"merge"},{"path":"a\u001fx","verb":"merge"}],"updates":{"a":false}},
      {"runtimeStageId":"prefix","trace":[{"path":"ab\u001fx","verb":"merge"},{"path":"a","verb":"merge"}],"updates":{"ab":true,"a":false}},
      {"runtimeStageId":"wrong","trace":[{"path":"a\u001fx","verb":"merge"},{"path":"a","verb":"set"}],"updates":{"a":false},"overwrite":{"a":null}},
      {"runtimeStageId":"absent","trace":[{"path":"a\u001fx","verb":"merge"},{"path":"a","verb":"merge"}]},
      {"runtimeStageId":"spelling","trace":[{"path":"e\u0301\u001fx","verb":"merge"},{"path":"\u00e9","verb":"merge"}],"updates":{"\u00e9":null}}
    ]}
    """#.utf8))
    let snapshot = try trace.state(after: 8)
    #expect(snapshot.skipped.map(\.index) == Array(0..<8))
    #expect(snapshot.skipped.allSatisfy { $0.reason == .missingPayload })
    #expect(snapshot.state == ["a": .array([.number(4), .number(5)]), "b": .number(0)])
  }

  @Test func anAvailableChildMergeIsAppliedBeforeTheParentUnion() throws {
    let trace = try Trace(data: Data(#"""
    {"initialState":{"a":[1]},"commitLog":[
      {"runtimeStageId":"available","trace":[{"path":"a\u001f0","verb":"merge"},{"path":"a","verb":"merge"}],"updates":{"a":[9]}}
    ]}
    """#.utf8))
    let snapshot = try trace.state(after: 1)
    #expect(snapshot.skipped.isEmpty)
    #expect(snapshot.state["a"] == .array([.number(9)]))
  }

  @Test func invalidListKeysAndTailsSkipTheWholeCommit() throws {
    let trace = try Trace(data: Data(#"""
    {"initialState":{"a":[1],"b":0},"commitLog":[
      {"runtimeStageId":"noncanonical","trace":[{"path":"b","verb":"set"},{"path":"a\u001f01","verb":"set"}],"overwrite":{"a":{"01":3},"b":9}},
      {"runtimeStageId":"named","trace":[{"path":"a\u001fnote","verb":"set"}],"overwrite":{"a":{"note":3}}},
      {"runtimeStageId":"badTail","trace":[{"path":"b","verb":"set"},{"path":"a","verb":"append"}],"overwrite":{"a":2,"b":9}},
      {"runtimeStageId":"goodTail","trace":[{"path":"a","verb":"append"}],"overwrite":{"a":[2]}}
    ]}
    """#.utf8))
    let snapshot = try trace.state(after: 4)
    #expect(snapshot.skipped.map(\.index) == [0, 1, 2])
    #expect(snapshot.skipped.map(\.reason) == [.invalidPath, .invalidPath, .invalidAppend])
    #expect(snapshot.state == ["a": .array([.number(1), .number(2)]), "b": .number(0)])
  }
}

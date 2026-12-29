import Foundation
import Foottrace
import Testing

@Test(arguments: [
  #"{"commitLog":[],"commitLog":[]}"#,
  #"{"commitLog":[],"initialState":{"a":0,"\u0061":1}}"#,
  #"{"commitLog":[],"initialState":{"\u00e9":1,"e\u0301":2}}"#,
  #"{"commitLog":[{"extra":[{"x":1,"x":2}]}]}"#,
  #"{"commitLog":[{"a":{"q\"":0,"q\u0022":1}}]}"#,
  #"{"commitLog":[],"extra":{"\ud83d\ude00":0,"😀":1}}"#
])
func rejectsAmbiguousKeys(_ json: String) {
  #expect(throws: TraceError.conflictingKeys) { try Trace(data: Data(json.utf8)) }
}

@Test(arguments: [
  "{}", "[]", "null", #"{"commitLog":null}"#, #"{"commitLog":[],"initialState":null}"#,
  #"{"commitLog":[],}"#, #"{"commitLog":[1,]}"#, #"{"commitLog":[]}{}"#,
  #"{"commitLog":[],"initialState":{"x":"\uD800"}}"#,
  #"{"commitLog":[],"initialState":{"x":1e500}}"#,
  #"{"commitLog":[],"initialState":{"x":9007199254740993}}"#,
  #"{"commitLog":[],"initialState":{"x":01}}"#
])
func rejectsMalformedOrLossyJSON(_ json: String) {
  #expect(throws: TraceError.self) { try Trace(data: Data(json.utf8)) }
}

@Test func verbatimUnicodeAndPortableNumbers() throws {
  let bytes = Data(#"""
  {"commitLog":[],"initialState":{"e\u0301":0.25,"n":9007199254740991,"x":[{"q":1},{"q":2}]}}
  """#.utf8)
  let state = try Trace(data: bytes).state(after: 0).state
  #expect(state["n"] == .number(9_007_199_254_740_991))
  #expect(state.keys.contains { $0.utf8.elementsEqual("e\u{301}".utf8) })
  #expect(JSONValue.string("e\u{301}") != .string("é"))
  #expect(JSONValue.object(["é": .null]) != .object(["e\u{301}": .null]))
}

@Test func twoDifferentSpellingsMustNeverCollapseDuringReplay() throws {
  let bytes = Data(#"""
  {"initialState":{"é":1},"commitLog":[{"runtimeStageId":"stage#0",
    "trace":[{"verb":"set","path":"e\u0301"}],"overwrite":{"e\u0301":2}}]}
  """#.utf8)
  let trace = try Trace(data: bytes)
  #expect(throws: TraceError.conflictingKeys) { try trace.state(after: 1) }
  #expect(try trace.state(after: 0).state == ["é": .number(1)])
}

@Test func resourceAndEncodingLimits() {
  let deep = #"{"commitLog":[],"initialState":{"v":"#
    + String(repeating: "[", count: 130) + "0" + String(repeating: "]", count: 130) + "}}"
  #expect(throws: TraceError.tooDeep) { try Trace(data: Data(deep.utf8)) }
  let invalid = Data(Array(#"{"commitLog":[],"v":""#.utf8) + [0xff, 0x22, 0x7d])
  #expect(throws: TraceError.invalidJSON) { try Trace(data: invalid) }
  let underflow = Data(#"{"commitLog":[],"initialState":{"n":1e-500}}"#.utf8)
  #expect(throws: TraceError.numberOutOfRange) { try Trace(data: underflow) }
}

@Test func coincidentSpellingIsNeverMistakenForARecordedWrite() throws {
  let bytes = Data(#"""
  {"commitLog":[{"runtimeStageId":"one","trace":[{"verb":"set","path":"e\u0301"}],
    "overwrite":{"e\u0301":1}}]}
  """#.utf8)
  let trace = try Trace(data: bytes)
  #expect(try trace.lastWriter(of: ["é"], after: 1).writer == nil)
  #expect(try trace.lastWriter(of: ["e\u{301}"], after: 1).writer?.index == 0)
}

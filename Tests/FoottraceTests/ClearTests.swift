import Foottrace
import Foundation
import Testing

struct ClearTests {
  private let clear = #"""
    {"runtimeStageId":"clear","trace":[
      {"path":"x","verb":"set","cleared":true},
      {"path":"list\u001f0","verb":"set","cleared":true},
      {"path":"total","verb":"set"}],"overwrite":{"list":[null],"total":1}}
    """#

  private func record(_ entries: [String]) throws -> Trace {
    let log = entries.joined(separator: ",")
    return try Trace(data: Data(#"{"initialState":{"x":2,"list":[7,8]},"commitLog":[\#(log)]}"#.utf8))
  }

  @Test func clearsPreserveOtherWritesAndListPositions() throws {
    let trace = try record([clear])
    let snapshot = try trace.state(after: 1)
    #expect(snapshot.skipped.isEmpty)
    #expect(snapshot.state == ["list": .array([.null, .number(8)]), "total": .number(1)])
    #expect(try trace.lastWriter(of: ["x"], after: 1).writer?.verb == .set)
  }

  @Test func missingOrConflictingEvidenceRefusesTheWholeStep() throws {
    let missing = clear.replacingOccurrences(of: #","cleared":true"#, with: "")
    let conflict = clear.replacingOccurrences(of: #""total":1"#, with: #""total":1,"x":null"#)
    for bad in [missing, conflict] {
      let trace = try record([bad])
      let snapshot = try trace.state(after: 1)
      #expect(snapshot.skipped.count == 1)
      #expect(snapshot.state == ["x": .number(2), "list": .array([.number(7), .number(8)])])
      #expect(try trace.lastWriter(of: ["total"], after: 1).writer == nil)
    }
  }

  @Test func aLaterMaskSeesAClearButDoesNotReviveADelete() throws {
    let mask = #"{"runtimeStageId":"mask","trace":[],"redactedPaths":["x\u001fchild"]}"#
    let delete = #"{"runtimeStageId":"delete","trace":[{"path":"x","verb":"delete"}]}"#
    let hidden = try record([clear, mask])
    #expect(try hidden.state(after: 2).state["x"] == .string("REDACTED"))
    let removed = try record([clear, delete, mask])
    #expect(try removed.state(after: 3).state["x"] == nil)
  }

  @Test func listClearsStayDistinctFromNullUntilExport() throws {
    let parentLast = #"""
      {"runtimeStageId":"first","trace":[
        {"path":"list\u001f0","verb":"set","cleared":true},
        {"path":"list","verb":"set"}],"overwrite":{"list":[null,7]}}
      """#
    let union = #"{"runtimeStageId":"union","trace":[{"path":"list","verb":"merge"}],"updates":{"list":[null,9]}}"#
    let trace = try record([parentLast, union])
    let view = try trace.state(after: 2)
    #expect(view.skipped.isEmpty)
    #expect(view.state["list"] == .array([.null, .number(7), .null, .number(9)]))
    #expect(try trace.lastWriter(of: ["list", "0"], after: 2).writer?.index == 0)
    let bytes = try JSONEncoder().encode(view.state)
    #expect(try JSONDecoder().decode([String: JSONValue].self, from: bytes) == view.state)

    let replace = #"{"runtimeStageId":"set","trace":[{"path":"list","verb":"set"}],"overwrite":{"list":[null,7]}}"#
    let explicit = try record([parentLast, replace])
    #expect(try explicit.lastWriter(of: ["list", "0"], after: 2).writer?.index == 1)
    let fields = #"{"runtimeStageId":"merge","trace":[{"path":"list","verb":"merge"}],"updates":{"list":{"y":1}}}"#
    let object = try record([parentLast, fields])
    #expect(try object.state(after: 2).state["list"] == .object(["1": .number(7), "y": .number(1)]))
  }

  @Test func laterMaskUsesTheSharedTreeEvenForSupersededChildren() throws {
    let child = #"{"path":"box\u001fx","verb":"set","cleared":true}"#
    let parent = #"{"path":"box","verb":"set"}"#
    let mask = #"""
      {"runtimeStageId":"masked","trace":[{"path":"box","verb":"merge"}],
       "updates":{"box":{"y":3}},"redactedPaths":["box\u001fx"]}
      """#
    for rows in [[child, parent], [parent, child]] {
      let edits = rows.joined(separator: ",")
      let start = #"{"runtimeStageId":"first","trace":[\#(edits)],"overwrite":{"box":{"y":2}}}"#
      let trace = try record([start, mask])
      #expect(try trace.state(after: 1).state["box"] == .object(["y": .number(2)]))
      #expect(try trace.state(after: 2).state["box"] == .object(["x": .string("REDACTED"), "y": .number(3)]))
      #expect(try trace.lastWriter(of: ["box", "x"], after: 2).writer?.index == 1)
    }
  }

  @Test func repeatedRowsUseTheSameFinalClear() throws {
    let marked = #"{"path":"x","verb":"set","cleared":true}"#
    let plain = #"{"path":"x","verb":"set"}"#
    for rows in [[marked, plain], [plain, marked], [marked, marked]] {
      let edits = rows.joined(separator: ",")
      let trace = try record([#"{"runtimeStageId":"repeat","trace":[\#(edits)],"overwrite":{}}"#])
      let view = try trace.state(after: 1)
      #expect(view.skipped.isEmpty)
      #expect(view.state["x"] == nil)
      #expect(try trace.lastWriter(of: ["x"], after: 1).writer?.index == 0)
    }
  }

  @Test func missingAndClearedNestedFieldsCompareAlikeButNullDiffers() throws {
    let first = #"""
      {"runtimeStageId":"clear","trace":[{"path":"root\u001fbox\u001fx","verb":"set","cleared":true}],
       "overwrite":{"root":{"box":{}}}}
      """#
    let replace = #"{"runtimeStageId":"set","trace":[{"path":"root","verb":"set"}],"overwrite":{"root":{"box":{}}}}"#
    let explicit = replace.replacingOccurrences(of: #""box":{}"#, with: #""box":{"x":null}"#)
    for key in [["root", "box"], ["root", "box", "x"]] {
      let omitted = try record([first, replace])
      #expect(try omitted.lastWriter(of: key, after: 2).writer?.index == 0)
      let present = try record([first, explicit])
      #expect(try present.lastWriter(of: key, after: 2).writer?.index == 1)
    }
  }

  @Test func inputCannotForgeAClearUsingAnOverflowingNumber() {
    let bad = clear.replacingOccurrences(of: "[null]", with: "[1e500]")
    #expect(throws: TraceError.numberOutOfRange) { try record([bad]) }
  }
}

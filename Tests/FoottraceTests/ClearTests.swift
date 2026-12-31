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
}

import Foundation
import Foottrace
import Testing

private struct Sample: Decodable {
  struct Stop: Decodable {
    let after: Int
    let state: [String: JSONValue]
  }

  struct Query: Decodable {
    let path: [String]
    let after: Int
    let writer: String?
  }

  let id: String
  let record: String
  let count: Int
  let basis: String
  let gaps: [Int]
  let redacted: [String]
  let points: [Stop]
  let queries: [Query]
}

@Test func sharedRecordReplay() throws {
  let url = try #require(Bundle.module.url(forResource: "shared", withExtension: "json", subdirectory: "Cases"))
  let rows = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: url))
  let groups = ["core", "optional", "companion", "edge", "order"]
  var counts = [Int](repeating: 0, count: groups.count)
  var checks = counts
  var charts = Set<String>()
  var queries = 0
  #expect(Set(rows.map(\.id)).count == rows.count)
  for row in rows {
    let id = row.id
    let group = try #require(groups.firstIndex(where: { id.hasPrefix($0 + "/") }))
    if group == 0 { charts.insert(id.split(separator: "/").dropLast().joined(separator: "/")) }
    counts[group] += 1
    let trace = try Trace(data: Data(row.record.utf8))
    #expect(trace.commitCount == row.count, "\(id)")
    #expect(throws: TraceError.outOfBounds) { try trace.state(after: row.count + 1) }
    let expectedCount = group == 3 ? 1 : row.count + 1
    #expect(row.points.count == expectedCount, "\(id)")

    // Reverse order catches implementations that reuse a later state at an earlier stop.
    for (slot, point) in row.points.enumerated().reversed() {
      let n = point.after
      #expect(n == (group == 3 ? row.count : slot))
      let view = try trace.state(after: n)
      #expect(view.basis.rawValue == row.basis, "\(id) at \(n)")
      #expect(JSONValue.object(view.state) == .object(point.state), "\(id) at \(n)")
      #expect(view.skipped.map(\.index) == row.gaps, "\(id) at \(n)")
      #expect(view.redactedPaths == row.redacted, "\(id) at \(n)")
      checks[group] += 1
    }
    for query in row.queries {
      let answer = try trace.lastWriter(of: query.path, after: query.after)
      #expect(answer.skipped.isEmpty, "\(id)")
      #expect(answer.writer?.runtimeStageID == query.writer, "\(id) at \(query.after)")
      queries += 1
    }
  }
  #expect(charts.count == 36)
  #expect(counts == [40, 71, 91, 17, 6])
  #expect(checks == [168, 289, 379, 17, 42])
  #expect(queries == 40)
  print("Verified 36 chart comparisons, 895 state checks and 40 writer queries")
}

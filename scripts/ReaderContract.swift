import Foottrace
import Foundation

// Local conformance adapter. Expected answers never enter this process.
private struct Request: Decodable {
  let id: String
  let record: String
  let question: Question
}

private struct Question: Decodable {
  enum Kind: String, Decodable { case readSources, unchangedWrites, state, lastWriter }
  let kind: Kind
  let path: [String]?
  let key: String?
  let at: Int?
  let after: Int?
  let before: Int?
}

private func position(_ value: Int?) -> JSONValue {
  value.map { .number(Double($0)) } ?? .null
}

private func answer(_ request: Request) throws -> JSONValue {
  let trace = try Trace(data: Data(request.record.utf8))
  let q = request.question
  switch q.kind {
  case .readSources:
    guard let path = q.path, let at = q.at else { throw TraceError.invalidPath }
    let result = try trace.readSources(of: path, at: at)
    return .object([
      "before": position(result.before), "during": .array(result.during.map { position($0) }),
      "initial": .string(result.initial.rawValue), "recorded": .bool(result.recorded),
      "gaps": .array(result.gaps.map { .string($0.rawValue) })
    ])
  case .unchangedWrites:
    guard let key = q.key, let before = q.before else { throw TraceError.invalidPath }
    let result = try trace.unchangedWrites(to: key, before: before)
    return .object([
      "writes": .array(result.writes.map {
        .object(["index": position($0.index), "stageId": .string($0.stageID),
                 "runtimeStageId": .string($0.runtimeStageID), "readKeys": .array($0.readKeys.map(JSONValue.string))])
      }),
      "gaps": .array(result.gaps.map {
        .object(["reason": .string($0.reason.rawValue), "index": position($0.index)])
      })
    ])
  case .state:
    guard let after = q.after else { throw TraceError.outOfBounds }
    let result = try trace.state(after: after)
    return .object([
      "state": .object(result.state), "basis": .string(result.basis.rawValue),
      "gaps": .array(result.skipped.map { position($0.index) }),
      "redacted": .array(result.redactedPaths.map(JSONValue.string))
    ])
  case .lastWriter:
    guard let path = q.path, let before = q.before else { throw TraceError.invalidPath }
    let result = try trace.lastWriter(of: path, after: before)
    return .object(["writer": result.writer.map { .string($0.runtimeStageID) } ?? .null])
  }
}

private func response(_ request: Request) -> JSONValue {
  let value: JSONValue
  do { value = try answer(request) }
  catch TraceError.invalidPath { value = .object(["error": .string("invalid-path")]) }
  catch TraceError.outOfBounds { value = .object(["error": .string("out-of-bounds")]) }
  catch { value = .object(["error": .string("invalid-record")]) }
  return .object(["id": .string(request.id), "answer": value])
}

do {
  let input = FileHandle.standardInput.readDataToEndOfFile()
  let questions = try JSONDecoder().decode([Request].self, from: input)
  let result = try JSONEncoder().encode(questions.map(response))
  FileHandle.standardOutput.write(result)
} catch {
  FileHandle.standardError.write(Data("Invalid reader contract exchange\n".utf8))
  exit(EXIT_FAILURE)
}

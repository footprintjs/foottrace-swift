# Foottrace for Swift

Open a saved JSON record, replay any number of commits and find the last
recorded write to a key. This Swift 6 library runs without the original
flowchart, a JavaScript runtime or external packages. The Swift Package
Manager product is `Foottrace`. Deployment targets are iOS 16 and macOS 13.

In Xcode, add `https://github.com/footprintjs/foottrace-swift` as a package.
Choose Exact Version `0.2.0` and select the `Foottrace` library product.

## Read a saved run

The second stage saves a copy of the quantity. After the third stage,
the quantity has changed to five and the copy still holds two.

```swift
import Foundation
import Foottrace

func checkRun() throws {
  let data = Data(#"""
  {"initialState":{},"commitLog":[
    {"runtimeStageId":"load#0","trace":[{"path":"units","verb":"set"}],"overwrite":{"units":2}},
    {"runtimeStageId":"save#1","trace":[{"path":"before","verb":"set","readKeys":["units"]}],"overwrite":{"before":2}},
    {"runtimeStageId":"bump#2","trace":[{"path":"units","verb":"set","readKeys":["units"]}],"overwrite":{"units":5}}
  ]}
  """#.utf8)
  let trace = try Trace(data: data)
  let saved = try trace.state(after: 2)
  let final = try trace.state(after: trace.commitCount)
  let answer = try trace.lastWriter(of: ["units"], after: trace.commitCount)
  assert(saved.state["units"] == .number(2))
  assert(final.state["units"] == .number(5))
  assert(final.state["before"] == .number(2))
  assert(answer.skipped.isEmpty && answer.writer?.runtimeStageID == "bump#2")
}
```

## Interpret the result

- A `Trace` represents one scope. Load a child record separately. Zero commits
  gives the supplied base, or an empty object with `basis == .logOnly` when
  the record omitted it. A restored record can start partway through a run.
- A count includes empty and skipped commits. Writer and gap positions are
  zero-based. The log order determines replay, including concurrent branches.
- Check `skipped` before using an answer. A damaged bundle is skipped in full,
  with an index and reason. A later gap clears writer certainty until a new
  recorded write to that key. The state still contains earlier visible values.
- The writer includes only the stage identifier, index and verb. An edit to a
  child contributes to a parent, and a parent replacement or deletion can
  change a child. A direct write counts even if the value stays the same.
  A parent write counts only if the visible child changes across the complete commit.
  Masked data cannot establish whether the underlying value changed.
  The last recorded write cannot prove what a concurrent stage actually read.
- Use `["profile", "name"]` for a nested key and `["profile.name"]` for a
  literal dot. The wire separator U+001F cannot appear inside a segment.
  A missing key returns nil. A recorded JSON null is `.null`.

## Read sources and unchanged writes

Version 0.2.0 adds `readSources` and `unchangedWrites` for inspecting saved
records. Both return immutable, Sendable evidence without field values and
follow the [saved-record reader contract](https://github.com/footprintjs/footprint-spec/tree/reader-v0.1.0/reader).

```swift
import Foundation
import Foottrace

func investigate(_ data: Data) throws {
  let trace = try Trace(data: data)
  let sources = try trace.readSources(of: ["units"], at: 2)
  let retained = try trace.unchangedWrites(to: "units", before: 3)

  if sources.recorded && sources.gaps.isEmpty {
    print("Earlier writer", sources.before as Any, "Possible later writers", sources.during)
  }
  for write in retained.writes {
    print(write.index, write.stageID, write.readKeys)
  }
  print("Evidence gaps", sources.gaps, retained.gaps)
}
```

### Which writes might a stage have seen?

Use `readSources(of:at:)` with the zero-based position of the stage's first
commit. Suppose two writers at positions 0 and 1 both set `units`. A reader
commits at position 2.

| Timing on the reader | `before` | `during` | What the record supports |
| --- | --- | --- | --- |
| No stamps | 1 | `[]` | Commit order is the fallback. Timing is unverified. |
| `beganAt: 1` | 0 | `[]` | The reader looked before the second write. |
| `beganAt: 1, sawUntil: 2` | 0 | `[1]` | Either write could have supplied the read. |

`before` is the last writer strictly before the earliest look. `during`
lists writers up to the exclusive end of the window. Producer counts are
mapped back to positions in the supplied log, including filtered logs and
index restarts. The reader itself is excluded. An inconsistent window
widens the range and adds `.invalidWindow`. A skipped commit clears prior
attribution and adds `.commitGap`. A relevant mask adds `.redacted`.

`initial` reports whether the initial state held the path. An explicit null
counts as `.present`. Without an initial state, the result is `.unknown`.
Check `recorded` separately. Only the exact path named in a trace row's
`readKeys` confirms a read. A missing name yields `.unconfirmedRead`.
A second commit with the same runtime stage ID also gets `.continuation`.
Such queries can locate possible writers but cannot confirm a new read.

### Did a stage keep a write that did not appear in the log?

Use `unchangedWrites(to:before:)` for a root key. The cutoff ranges from
zero through `commitCount`, exclusive of the position supplied. The reader
checks the interval after the last recorded edit of this key or a child.
It joins an unambiguous root commit to its execution-tree stage by runtime
and stage IDs. A retained `stageWrites` key can identify an attempted write.
The result includes read names from `stageReads` and `undefinedReadKeys`
in UTF-8 order. It makes no comparison between private values and cannot
prove a calculation.

Check `gaps` even when there are examples. Each reason appears once, with
the first affected index or `nil` for a problem with the whole query.
Missing stage data, a repeated stage ID, a child scope, a mismatched run
or a broken log can leave evidence unavailable. A dot or wire separator
in the root key yields `.ambiguousKey`. An empty write bag can mean
`.trackingUnverified`. Saved capture metadata cannot establish complete
live tracking. Matching capture restrictions still apply within their
recorded interval. A relevant redaction suppresses the examples.

## Input and privacy

Pass UTF-8 bytes directly to `Trace(data:)`. Duplicate keys, including escaped
aliases, cause a `TraceError`. Swift dictionaries treat some distinct Unicode
spellings as equal. The reader rejects a pair that would collapse in one
object, including conflicts introduced during replay. A single spelling
is preserved. Path matching uses exact UTF-8 bytes. Native Swift dictionary
subscripts still use Swift string equality.

The reader accepts finite binary64 numbers within ±9,007,199,254,740,991.
Fractions follow binary64 rounding. Nonzero input that rounds to zero fails.
The maximum JSON depth and path length are 120. Each query replays the
requested prefix in memory. Choose an appropriate input size and thread
for your app. Records and snapshots are immutable and Sendable.

Use the [delta record rules](https://github.com/footprintjs/footprint-spec/blob/v1.0.0/rules/contract.md).
Set and append use `overwrite`, merge uses `updates`, and delete requires
no payload. Append retains duplicates.
A merge of two arrays combines unique primitives in first-seen order while
keeping each object and array. An empty patch array clears the destination.

**Migration:** Each commit stores one final overwrite tree. If a later row
sets or deletes a parent, earlier sets and appends below it still count as
recorded writes. Replay applies the replacement and needs no separate value
for those earlier rows. For example, setting a child and then replacing its
parent with an empty object leaves the empty object. A missing value still
causes a gap for a surviving write, including a merge with a missing patch.

The shared `updates` tree can also lose a child patch when a later merge
replaces a parent. The reader keeps the child writer if a scalar, null,
or an empty array replaces the branch. A nonempty array replaces named
fields, but its union can preserve an indexed child. A missing object
field or a missing indexed patch in that union still causes a gap.
An available child patch always runs in order.

On a list, `0` is an index. Names like `01` and `note` are valid on
objects only. An unmasked append needs an array tail. Invalid list
writes or tails leave the entire commit unapplied.

`redactedPaths` lists historical marks, including paths later rewritten.
The reader masks marked values with `"REDACTED"` even when a bundle supplied
an ordinary value. A path through an array or scalar masks that whole value.
Use the same Unicode spelling in a mask and its stored key. If their spellings
conflict, both state and writer queries reject the record at that commit,
even when an earlier mask in the same commit covers the whole parent.
An unmarked literal marker is ordinary data. Protect the original record,
earlier snapshots, keys and metadata. The reader cannot identify unmarked
private values. It does not provide encryption or erase input bytes.

## Development

Run `swift test` and `swift test -c release`. The library includes no test
fixtures in its product. The test target checks saved examples from
[Footprint Spec 1.0.0](https://github.com/footprintjs/footprint-spec/releases/tag/v1.0.0)
and malformed inputs. The [record contract](https://github.com/footprintjs/foottrace/blob/0d50d8c394cb17dd9d6aef7cc8737e3ff2e57bd4/docs/guides/record-contract.md)
also describes causal queries and stored logs, which are outside this
reader's scope. See the [reader contract adapter](scripts/README.md) to
run questions from the shared companion against this checkout.

[MIT license](LICENSE)

## Array positions and initial values

A segment such as `"1"` addresses the second element in an existing array.
It remains an ordinary key on an object. A write can update an element or
extend the array by one. A named array property or a hole created by a write
or deletion cannot be preserved in JSON. The reader reports an invalid path
and skips that whole commit. Use a whole-array set to remove or reorder items.

When an initial state is supplied, a write above a child is compared against
that starting value. A log-only query can give a different answer because
it has no evidence of the previous value. For example, deleting a parent
that was present only in the initial state removes its child, even if no
earlier commit wrote the child.

## Cleared values in saved records

A JavaScript recorder can mark a retained `set` with `cleared: true`.
In JSON, a cleared object field disappears and a cleared list item stays
in place as null. The writer still counts, and a later mask can hide the
cleared slot. A delete removes the slot. An ordinary null remains a value.

The mark requires an existing parent in `overwrite` and either an omitted
object field or a null list item. Conflicting evidence or an unexplained
missing value leaves a gap for the whole step. Keep the original record
when a snapshot alone would lose the distinction.

## Shared tests

The native test suite includes the same JSON examples in [Rust](https://github.com/footprintjs/foottrace-rust) and [Swift](https://github.com/footprintjs/foottrace-swift). The dataset has SHA-256 `4742b80c4bffd74e0e16248f6bab18554b8dad1fe01863f8de9ddb3139ace778`. It contains only synthetic records. Each row keeps the record as a JSON string so the reader sees its original path spelling and each commit in the order supplied.

| Source of the expectations | Records | State checks |
| --- | ---: | ---: |
| [Footprint Spec 1.0.0](https://github.com/footprintjs/footprint-spec/tree/v1.0.0) core charts | 40 | 168 |
| Optional scenarios | 71 | 289 |
| Failure and recovery scenarios | 91 | 379 |
| Boundary cases | 17 | 17 |
| All six legal fork orders | 6 | 42 |

The nine core charts are each represented by the fixture, FootPrintJS 17.0.1, Rust 0.2.0 and Swift 0.1.0. These 36 chart comparisons include four separate child records. The remaining scenarios check replay of visible history. Execution policy belongs to the engines. Of the optional positions, 150 came solely from TypeScript Foottrace 4.6.3. Tests also ask 40 last-writer questions.

Two deliberately inconsistent records exercise stricter behavior than the historical TypeScript reference in Foottrace 4.6.3. A missing set payload produces a gap. A value marked as redacted is masked even when the producer left its original payload in place. Review [the record contract](https://github.com/footprintjs/foottrace/blob/0d50d8c394cb17dd9d6aef7cc8737e3ff2e57bd4/docs/guides/record-contract.md) before writing your own records.

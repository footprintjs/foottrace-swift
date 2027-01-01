/// Map producer counts to positions in a possibly filtered, concatenated log.
/// The result is half-open. Commits strictly before the lower bound are
/// visible at the earliest look. Those inside may be visible at a later look.
struct ReadWindow {
  let range: Range<Int>
  let invalid: Bool

  init(_ commits: [Commit], at position: Int) {
    let reader = commits[position]
    if reader.beganAt == .omitted && reader.sawUntil == .omitted {
      range = position..<position
      invalid = false
      return
    }

    // Only the current increasing stretch can locate a producer stamp.
    // An unstamped index is at least one past the previous one. A later
    // explicit index can also bound it from above, even past the reader.
    var low = 0
    var earliest = [Int]()
    var previous = -1
    for i in 0...position {
      let index = commits[i].index.anchor ?? (previous + 1)
      if index <= previous { low = i }
      earliest.append(index)
      previous = index
    }

    var latest = earliest
    if commits[position].index.anchor == nil,
       let next = commits.indices.dropFirst(position + 1).first(where: { commits[$0].index.anchor != nil }),
       let anchor = commits[next].index.anchor {
      let bound = anchor - (next - position)
      // A restart leaves the unindexed tail without an upper bound.
      latest[position] = bound < earliest[position] ? Int.max : bound
    }
    for i in (low..<position).reversed() where commits[i].index.anchor == nil {
      latest[i] = latest[i + 1] == Int.max ? Int.max : latest[i + 1] - 1
    }

    let own = latest[position]
    guard case let .count(start) = reader.beganAt, start < own, own != Int.max else {
      range = (latest[low] == 0 ? low : 0)..<position
      invalid = true
      return
    }
    if low > 0 && latest[low] > start {
      range = 0..<position
      invalid = true
      return
    }

    let first = (low..<position).first { latest[$0] >= start } ?? position
    let end: Int
    switch reader.sawUntil {
    case .omitted: end = start
    case let .count(value) where start < value && value <= own: end = value
    default:
      range = first..<position
      invalid = true
      return
    }
    let last = (first..<position).first { earliest[$0] >= end } ?? position
    range = first..<last
    invalid = false
  }
}

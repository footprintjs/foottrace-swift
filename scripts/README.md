# Reader contract adapter

`ReaderContract.swift` is a local test program for the shared reader cases.
It calls the same Swift APIs as an app. It has no expected answers or
language-specific exceptions. The package product does not include it.

From the package root on macOS, use the SwiftPM Xcode build layout.

```sh
swift test --disable-xctest --scratch-path .build -Xswiftc -warnings-as-errors
products=.build/out/Products/Debug
swiftc -swift-version 6 -warnings-as-errors -I "$products" \
  "$products/libFoottrace.a" scripts/ReaderContract.swift -o .build/reader-contract
```

Pass a JSON array on standard input. Each item contains an ID, the original
record as a JSON string, and one question. Standard output contains a single
array of matching IDs and normalized answers. The shared test driver checks
the answers separately. Use synthetic records since `state` returns visible
snapshot values.

```sh
.build/reader-contract <<'JSON'
[{"id":"first","record":"{\"initialState\":{},\"commitLog\":[{\"runtimeStageId\":\"a\",\"trace\":[]}]}","question":{"kind":"readSources","path":["units"],"at":0}}]
JSON
```

The first commit has no preceding writer. The answer includes `before: null`,
`during: []`, `initial: "absent"`, `recorded: false` and an `unconfirmed-read`
gap. The other question kinds are `unchangedWrites` with `key` and `before`,
`state` with `after`, and `lastWriter` with `path` and `before`.

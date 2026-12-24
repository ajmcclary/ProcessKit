# ProcessKit

Neutral POSIX process primitives shared by
[RepoPrompt](https://github.com/ajmcclary/RepoPrompt) and
[CodeEditorKit](https://github.com/ajmcclary/CodeEditorKit) — the
"proof-of-two" consumers this package was promoted for.

- **`ProcessLauncher` / `SpawnedProcess`** — `posix_spawnp` launcher with
  pipe/CLOEXEC/SIGPIPE setup. `SpawnedProcess` carries explicit
  single-reaper ownership semantics: exactly one owner may reap the PID.
- **`ProcessTermination` + `ProcessTerminationPolicy`** — `waitpid`-based
  cooperative lifecycle with SIGTERM→SIGKILL escalation. Callers own
  policy; ProcessKit carries no mutable application-wide termination mode.
- **`FileHandleChunkChannel`** — ordered, single-consumer
  `AsyncStream<Data>` over `readabilityHandler` chunks (per-chunk `Task`s
  do not preserve byte-arrival order; this does).
- **`FDWriteSupport`** — low-level FD write seam (EPIPE/EINTR/EBADF aware,
  no-SIGPIPE configuration).

## `ProcessStreamFraming` (separate product)

The neutral byte-framing layer that sits directly above those chunk
streams, promoted out of RepoPromptCore on 2026-07-24 so a second package
([CodexAppServerKit](https://github.com/ajmcclary/CodexAppServerKit))
could share one implementation instead of copying it:

- **`LineFramer`** — NDJSON line splitting that tracks JSON string
  state, so literal newlines inside string values do not split a record.
  Quote tracking only engages for JSON candidates (`{`/`[`); carry limits
  are configurable and overflow is reported as a diagnostic with a
  retained tail.
- **`JSONStreamFramer`** — string/escape-aware brace-depth splitting of
  concatenated top-level JSON objects, returning both the frames and the
  unconsumed remainder.
- **Raw-byte helpers** — `appendTail`, `makeUTF8Sample`,
  `isASCIIWhitespace`, `trimmedASCIIWhitespace`, and
  `repairJSONStringControlCharacters`.

### Buffering across reads

A pipe read can end anywhere, even inside a UTF-8 scalar. Choose the framer by
how the producer separates records:

| | `LineFramer` | `JSONStreamFramer` |
|---|---|---|
| Record ends at | `\n` (an optional `\r` before it is removed) | the `}` that closes a top-level object |
| Text between records | delivered; an empty line is empty `Data` | discarded |
| Incomplete record | held by the framer | returned as `remainder`; you hold it |
| Read ends inside a UTF-8 scalar | nothing to do | no frames and no remainder: keep your buffer |
| End of stream | call `flush` for an unterminated last line | leftover bytes are a truncated object, noise, or invalid UTF-8 (which can hide a complete object) |

Here both framers receive the same kind of output in two reads that split 👋:

```swift
import Foundation
import ProcessStreamFraming

// Newline-delimited: the framer holds the incomplete line.
let ndjson = Data("{\"text\":\"say \\\"hi\\\" 👋\"}\n\n{\"last\":1}".utf8)
let lineSplit = ndjson.firstIndex(of: 0xF0)! + 2 // 👋 is F0 9F 91 8B
var framer = LineFramer()
var lines: [String] = []
for read in [ndjson[..<lineSplit], ndjson[lineSplit...]] {
    framer.feed(read) { lines.append(String(decoding: $0, as: UTF8.self)) }
}
framer.flush { lines.append(String(decoding: $0, as: UTF8.self)) }
// lines == [#"{"text":"say \"hi\" 👋"}"#, "", #"{"last":1}"#]

// Concatenated objects: you hold the buffer.
let concatenated = Data(#"{"text":"say \"hi\" 👋"}{"next":"#.utf8)
let objectSplit = concatenated.firstIndex(of: 0xF0)! + 2
var buffer = Data()
var objects: [String] = []
for read in [concatenated[..<objectSplit], concatenated[objectSplit...]] {
    buffer.append(read)
    let result = JSONStreamFramer.splitConcatenatedObjects(buffer)
    objects += result.frames.map { String(decoding: $0, as: UTF8.self) }
    // Both empty: only noise so far, or an incomplete scalar. Keep the bytes.
    if !result.frames.isEmpty || !result.remainder.isEmpty {
        buffer = result.remainder
    }
}
// objects == [#"{"text":"say \"hi\" 👋"}"#]
// buffer == Data(#"{"next":"#.utf8), waiting for the next read
```

Limit the size of `buffer` in production: an object that never closes, or bytes
that never become valid UTF-8, would keep it growing. `LineFramer` limits what
it holds through `LineFramer.Limits` and reports the loss as `.overflow`.

It is a **separate target and product**: it has no dependency on the
`ProcessKit` target, and consumers that only spawn and reap processes
never link it.

Deliberately **out** of scope: *protocol* framing and decoding — LSP
Content-Length lives in CodeEditorLSP's `LSPFrameCodec`, and the
Codex/Claude JSON-RPC decoders live in their provider packages
(`CodexAppServerKit.CodexJSONStreamDecoder`) — plus executable resolution
and login-shell PATH policy, environment composition policy, and
application logging (functions accept a plain `(String) -> Void` logger).

## Requirements

- Swift 6.3+ (Swift 6 language mode, strict concurrency)
- macOS 15+. iOS 18+ compiles the module (spawning itself is a macOS
  capability, gated `#if canImport(AppKit)`), so macOS+iOS consumers can
  depend on it unconditionally.

## Installation

```swift
dependencies: [
    // 0.1.0-beta.8 is a prerelease identifier — SwiftPM only resolves
    // prerelease tags when the lower bound itself names one.
    .package(url: "https://github.com/ajmcclary/ProcessKit.git", .upToNextMinor(from: "0.1.0-beta.8"))
]
```

## Usage

```swift
import ProcessKit

let child = try ProcessLauncher.spawn(
    command: "/usr/bin/some-server",
    arguments: ["--stdio"],
    environment: ProcessInfo.processInfo.environment,
    workingDirectory: nil
)

// Ordered stdout consumption:
let channel = FileHandleChunkChannel()
child.stdout.readabilityHandler = { handle in
    let data = handle.availableData
    if data.isEmpty { channel.finish() } else { channel.yield(data) }
}
Task { for await chunk in channel.stream { handle(chunk) } }

// Framed/blob writes to stdin:
if let fd = child.stdinDescriptor {
    try FDWriteSupport.writeAll(payload, to: fd)
}

// Cooperative teardown (the child's single reaper):
let exitCode = await ProcessTermination.terminateAndReap(
    pid: child.pid,
    policy: .default
)
```

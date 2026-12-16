# Zig 0.17.1 notes for this codebase

This page records the Zig 0.17.1 rules applied in `jig` and the pitfalls hit in practice.
The deprecated-API scanner is vendored under `scripts/`.

## Entry point and I/O

- `pub fn main(init: std.process.Init) !void`; pass `init.io` (an `std.Io.Threaded`) down explicitly. `std.Io.Evented` does not compile on 0.17.x.
- `init.gpa` is `SafeAllocator` in Debug/ReleaseSafe: it reports every leak at exit and never reuses memory. All tests and E2E runs are leak-clean.
- Files use `std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max))` and `writeFile(io, .{ .sub_path, .data })`; paths use `std.Io.Dir.path` / `Io.Dir` (`std.fs` is deprecated).
- HTTP uses `std.http.Client` (`{ .allocator, .io }`) with `req.sendBodyUnflushed`, `receiveHead`, and `response.readerDecompressing`; SSE responses are read chunk-by-chunk. Non-SSE 2xx bodies are delivered as one `message` event.
- Subprocesses use `std.process.spawn(io, .{ .argv, .cwd, .environ_map, .stdin/stdout/stderr })`; `Child.Term` is switched exhaustively (`.exited`, `.signal`, …).

## Containers, JSON, and formatting

- `std.ArrayList(T)` is unmanaged: `.empty`, `append(allocator, item)`, `deinit(allocator)`.
- `std.StringHashMapUnmanaged(V)` / `std.AutoHashMapUnmanaged(K, V)` start as `.empty`; `std.array_hash_map.String` replaces old string array maps.
- Formatting: `allocator.print(fmt, args)` / `std.mem.print(buf, fmt, args)` instead of `std.fmt.allocPrint`/`bufPrint`; `std.mem.find*` replaces `indexOf*`.
- JSON helpers in `src/json.zig` wrap `std.json.Value`/`ObjectMap`/`Array`. Object keys are serialized in sorted order for stable prompt/request prefixes.
- Removed syntax avoided: no `[1]T{v} ** n` (use `@splat`), no `errdefer |err|`, no `@cImport`, no `void{}`/`i0`. `catch continue` is only legal inside loops; optional expressions use `catch null`.

## Arena ownership pitfalls (the ones that actually bit)

1. **Never copy an `ArenaAllocator` before all allocations through its allocator are done.**
   ```zig
   var arena: std.heap.ArenaAllocator = .init(gpa);
   const a = arena.allocator();
   const x = try a.dupe(u8, "x");     // chunk lives in local arena state
   self.* = .{ .arena = arena, .x = x };
   // BUG for any later `try a.dupe(...)`: chunks attach to the stack copy.
   self.arena = arena;                // copy state AFTER every allocation through `a`
   ```
   `Agent.init`, `Session.init`, and `Session.load` follow this rule.
2. **Tool results must be copied into the history arena before the step arena dies.**
   Trusted tool output (e.g. `skill`) is duplicated into the Agent arena; untrusted output is wrapped by `taintWrap`, which allocates in the Agent arena. A missing copy produced a use-after-free that manifested as a JSON serialization crash.
3. **Local buffers passed to `http.Client.request` must outlive the request.** `extra_headers` allocated in a function-local list that is freed on return leaves `Request` with a dangling slice; allocate header lists in the caller's arena.

## Threading and cancellation

- Shared UI state uses `std.Io.Mutex` with `lockUncancelable(io)` / `unlock(io)`.
- Cancellation is a `std.atomic.Value(bool)` checked between SSE chunks in `http.postSseCancel`; closing the connection is handled by `close_conn = true` in the request defer.
- `std.Thread.spawn(.{}, fn, args)` creates workers; `join()` before destroying any arena they use.

## Build system

- `zig build check -Dtarget=...` compiles an executable without installing it, so cross-target checks never overwrite `zig-out/bin/jig`.
- Do **not** mutate `check_exe.root_module` after reusing the same module for the installed executable: modules are shared pointers, and setting `.strip = true` there silently stripped the debug binary (breaking stack traces during development). Give the check target its own module or leave module fields unchanged.
- `.fingerprint` in `build.zig.zon` is required and fixed once generated.

## Verification gate

```bash
zig fmt --check src/
zig build test
python3 tests/e2e.py
zig build -Doptimize=ReleaseFast
zig build check -Dtarget=x86_64-windows
zig build check -Dtarget=x86_64-linux
zig build check -Dtarget=aarch64-linux
zig build check -Dtarget=aarch64-macos
zig build check -Dtarget=x86_64-macos
python3 <zig-skill>/scripts/check_deprecated.py src
```

The vendored `scripts/check_deprecated.py` scanner is run in CI-style verification; findings are fixed rather than suppressed.

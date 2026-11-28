# Agent Guide

## Workflow

Use these commands without modification:

- build: `zig build`
- format: `zig fmt .` (it aborts on vendored `zig-pkg/` sources that still use the removed `**`; when it does, run `zig fmt` on the touched files and do not edit `zig-pkg/` to fix it)
- measure size: `zig fmt --check --complexity <files or dirs>` prints per-file `tokens=`/`nodes=` (AST nodes) and a total to stderr without modifying files. Counts ignore formatting, so net token count (not line count) is the hard requirement for "simpler/smaller" in the simplify, prune, and improve-anything skills; node count is informational.
- run to the menu: `zig build run`
- run into a game: `export VK_LOADER_LAYERS_ENABLE="*validation" && zig build run -Dtest_play=[seconds, 5-10 is a good default]`
- tests: `zig build test --summary all`, or scoped with `-Dtest_filter="substring"` (see Testing)

Do not gate every micro-edit. Batch related edits and run the gates the `verify-change` skill selects at a checkpoint (a feature or fix is complete, or before reporting back): always `zig fmt .` + `zig build`, tests per environment, and the play test only when the change is user-visible.

Do not git stash, commit, checkout, or reset; read-only git (`diff`, `log`, `status`) is fine.

**Verify before writing.** When a scout or audit proposes a change, independently verify its claim before implementing it: grep callers including vendored deps, check framework dispatch and call order, prove ordering or equivalence, or write a ~10-line scratch test on this toolchain. A claim without its check goes back.

**Adding to this file.** Whenever you learn something useful for the future, add it here. State each rule once in the section it belongs to, compress instances, and drop anything that restates an existing rule.

## Skills and logs

Repo skills live in `.agents/skills/`; the trigger list decides, not guesswork. `concurrency-io`: background tasks, locks, upload/staging, entity registry, `Io`. `generator-plugin`: generators, `generator_api`, config trees, config editor UI. `verify-change`: which gates to run at a checkpoint. `profile-tracy`: frame times, zones, contention. `prune`: dead-code scan, one candidate per turn. `debate`: competing designs. `fanout-orchestrate`: parallel workers. `simplify`: run on newly written code to fix its style and enforce every guideline in this file, in one session without sub-agents; function and design changes go to `redesign`. `redesign`: work back from a system's outputs to the cheapest design that produces them, then remove unneeded or shared state and pick better data structures without raising token or node count; the design-level partner of `simplify`. `improve-anything`: open-ended improvement modes. `asd-ste100`: disambiguating agent-consumed English.

`ideas.md` is an append-only research log plus periodic triage: `research` mode appends one short entry with links and never reorders; `triage` mode merges duplicates, drops done items, and sorts by benefit-to-effort.

# Naming, Style & Code Quality

Core philosophy: **meaning dictates casing**. Code must be self-documenting — structure, names, and logic communicate intent without external explanation.

## Naming

| Element                          | Casing                   | Example                                     |
| :------------------------------- | :----------------------- | :------------------------------------------ |
| **Variables, fields, constants** | `snake_case`             | `model_weights`, `is_active`                |
| **Functions**                    | `camelCase`              | `parseData(input: []const u8)`              |
| **Functions returning `type`**   | `PascalCase`             | `CreateGraphNode(comptime T: type)`         |
| **Types & aliases**              | `PascalCase`             | `NeuralNetwork`, `Dataset`                  |
| **Namespaces** (0-field structs) | `snake_case`             | `math_utils`, `tensor_ops`                  |
| **Files**                        | type: `PascalCase`, namespace: `snake_case` | `AttentionLayer.zig`, `matrix_helpers.zig` |
| **Directories**                  | `snake_case`             | `data_loaders/`                             |

Acronyms are normal words, never fully capitalized (`parseHttp`, `JsonParser`, `io_stream`). A file with top-level fields is a type; functions/constants only make it a namespace.

## Comments

Use comments sparingly: the _why_ behind a non-obvious decision, `TODO` items, or logic that cannot be clarified by renaming. One or two plain sentences; a paragraph means the code is too complex. No decorative characters, ASCII art, or banner separators. Doc comments (`///`) are expected on public declarations, same plain style.

```zig
// ✗ WRONG — stating the obvious
// increment i by 1
i += 1;

// ✓ CORRECT — explains why
// The order matters here: upstream expects sorted keys.
std.sort.insertion(Key, keys, {}, Key.lessThan);
```

## Structure and control flow

- **Single responsibility:** one thing per function; conjunctions in the name mean it does too much. A body that needs visual dividers, or does not fit on one screen, should be split into private helpers.
- **Minimal signatures:** group related args into a context struct instead of a long argument list.
- **Guard clauses:** early returns over nesting; the happy path runs down the left side.
- **Fail fast:** handle or propagate errors; unrecoverable failure fails loudly. `catch {}` only for operations whose failure does not matter (e.g. `yield`). An error that cannot occur (`Canceled` in an uncancelable block, a `std.mem.print` that cannot practically overflow) takes `catch unreachable`, never `catch {}`.
- **Inlining:** let the compiler decide, except to change stack-frame count for debugging, to force comptime-ness to propagate, or when measurements demand it.

## State and mutation

- **Float precision is not sacred:** reordering or reassociating float math, and results that differ by a few ULPs or lose a little precision, are acceptable unless the code documents an exactness requirement (such as the erosion pipeline's build-stability rule).
- Declare variables in the deepest scope, close to first use. Never rely on hidden state; a mutating function's name and signature must make that obvious. Bind magic numbers to named constants.
- **Minimize unsafe casts:** `@bitCast` over `@ptrCast`/`@alignCast`; `@ptrCast` is almost only for opaque pointers.
- **Never use `std.mem.zeroes`:** it bypasses field defaults, so a later non-zero default silently changes every zeroed site. Use `.{}` with defaulted fields, `@splat(0)`, or a named `fn zeroed() T`.
- **Initialize before use; prefer optionals over undefined.** An optional set to undefined cannot be null-checked. A value always overwritten before any read (scratch buffer, out-param) is `= undefined`, so safety-checked builds catch a missed write; never substitute a plausible dummy value that hides that bug.
- **Handles over pointers in hot structures:** relations live in flat arrays referenced by compact integer handles (`u32`/`u16`), not raw pointers — denser, cache-friendly, immune to realloc invalidation, and snapshot by plain copy. Pointers are for out-params, `p_next` chains, and C APIs.
- **Reserve first, then mutate infallibly:** a mutation touching two or more structures reserves all capacity up front (`ensureUnusedCapacity`), then inserts with `...AssumeCapacity`. A mid-operation OOM must never leave half-updated state.
- **Intern repeated strings/ids:** one flat byte buffer plus a table mapping slice to index; compare by handle.

## Idioms

- **`std.enums` containers** for enum-keyed data instead of hash maps or bool bags: `EnumMap` (sparse), `EnumSet` (flags), `EnumArray` (dense). Iterating an enum's `@typeInfo(E).@"enum".field_names` plus an `EnumSet` of active states replaces ad-hoc bool clusters and stays exhaustive.
- **Captures over indexing:** zip parallel arrays with multi-captures, mutate with `|*item|`, unwrap with `if (maybe) |value|`. Use a numeric index only when it is meaningful, via the `, 0..` capture — never `for (0..x.len) |i|`.
- **Array literals:** annotate the binding instead of repeating the type: `const formats: [2]vk.Format = .{ .r16g16b16a16_sfloat, .r16g16b16a16_sfloat };`.

```zig
// ✗ WRONG
for (0..count) |i| {
    arr[i] = f(others[i]);
}

// ✓ CORRECT — zip with captures
for (arr, others[0..count]) |*dest, src| {
    dest.* = f(src);
}
```

# Zig Toolchain

The project targets Zig 0.17.

## Changes in 0.17

- Reflection is parallel arrays: `@typeInfo(T).@"struct"`/`.@"enum"` expose `field_names`/`field_types`/`field_attrs`/`field_values`, zipped with `inline for (info.field_names, info.field_types) |name, F|`; `std.meta.fields` is gone and `Fn.params` is `param_types`. `field_values` are `comptime_int`, so loops over them must be comptime.
- `std.builtin` is `std.lang`; optimize modes are lowercase (`.debug`, `.safe`, `.fast`, `.small`).
- `@Type` is replaced by `@Enum`/`@Struct`/`@Union`/`@Fn`/`@Pointer`/`@Int`, which take parallel arrays (`@Enum(TagInt, .exhaustive, &names, &values)`).
- The `**` array repeat is gone: use `@splat` (`@as([N]u32, @splat(0))` to concatenate).
- Extern structs cannot hold `@Vector`; GPU-mirrored vec4s are `[4]f32 align(16)`, which keeps std430 offsets.
- `std.zon.parse.fromSlice(T, .{ .gpa, .arena, .source, .diagnostics })`: results go to `arena` (discard it whole, never free field-by-field), scratch to `gpa`; call `diagnostics.log(name)` on `error.ParseZon`.
- Renamed std APIs: `std.mem.print` (was `fmt.bufPrint`), `allocator.print` (`fmt.allocPrint`), `std.mem.find*` (`indexOf*`), `std.ArrayList` (`ArrayListUnmanaged`), `std.Io.Dir.path` (`fs.path`), `std.heap.SafeAllocator` (`DebugAllocator`), `std.heap.BufferFirstAllocator`, `@memmove` (`mem.copyForwards`); default-initialized hash maps use `.empty`.
- `zig-pkg/` holds local 0.17 patches (SDL2 `build.zig` sysroot, dvui's Vulkan renderer) that a refetch or cache wipe discards.

## `std.Io`

Anything that can block or introduce nondeterminism takes an `Io` instance.

- **`Future(T)`:** `io.async(func, args)` (infallible) or `io.concurrent(func, args)` (can fail); `future.await(io)` retrieves, `future.cancel(io)` cancels. Defer-cancel right after creating a task: `defer if (file_task.cancel(io)) |file| file.close(io) else |_| {};`.
- **`Group`:** `var group: std.Io.Group = .init;`, `group.async(io, func, args)`, `group.await(io)`. **`Batch`** groups concurrent operations (e.g. batched file reads), not functions.
- Subsystems take `Io` directly: `std.Io.Dir`/`File` (`file.close(io)`), `std.Io.net`, `std.process.spawn(io, ...)`, `std.Io.Timestamp.now(io)`, `io.sleep(duration, clock)`.
- Mutexes suspend via the runtime: `lock(io)`, `tryLock()`, `unlock(io)`. Canceled operations return `error.Canceled`.
- **`async` runs inline on a full pool:** `Io.Threaded` runs `io.async`/`Group.async` on the caller once `busy_count` reaches `async_limit` (cpu count − 1), which chunk streaming keeps saturated. A task the frame thread starts that can take milliseconds (an item use's edit flush took 20-55 ms) goes through `concurrent` with an `async` fallback (`Game.groupConcurrent`).
- **Worker priority:** `Game`'s group tasks lower their worker thread's nice value once (`lowerWorkerPriority`, Linux only) and never touch the frame thread. At equal priority, streaming's saturated pool descheduled the frame thread for 2-24 ms inside lock-free code. This cut frames over 12 ms from 47 to 1 in a streaming test play, with unchanged load throughput.

## Pointer safety

- **`@embedFile` alignment:** it returns `*const [N:0]u8` with alignment 1; `@alignCast` must apply to the original comptime-known pointer. A non-inline helper taking `[]const u8` loses the metadata and panics at runtime — cast at the call site (`.p_code = @ptrCast(@alignCast(spv.ptr))`) or in an `inline fn`.
- **Single-item slices:** pass one value as a many-pointer with `(&x)[0..1]`, writing directly into the destination (`(&sets[i])[0..1]`) — never `@ptrCast(&x)`, `&[1]T{x}`, or a `[1]` array. Real arrays use `arr[0..n]` (add `.ptr` for `?[*]const T`). Exceptions: `p_next` chains (`@ptrCast`) and `*T` output params.

## Footguns

- **`std.atomic.Value(i128)` fails codegen in Debug** (seen on 0.16). Never pad non-power-of-2 atomics (i96 timestamps) to i128; lock the plain integer or truncate to i64.
- **`@bitCast` to or from a nested array inside any generic function segfaults the 0.17 compiler in ReleaseFast and ReleaseSafe** (Debug compiles, so a Debug-only gate misses it). This includes a call site like `Interp.init(@bitCast(flat))` inside a `comptime`-parameterized function. Always reinterpret with `std.mem.bytesAsValue(T, std.mem.asBytes(&x)).*`.
- **Never `@splat` a runtime bool into a bool vector** (silent lane garbage in Debug on 0.16). Splat a comptime bool or build the mask from a vector comparison; verify against a scalar reference.
- **Dead code hides bugs:** uninstantiated functions are never analyzed, so a removed API can survive in an uncalled function.
- **`@typeInfo` has no `.slice`:** slices are `.pointer` with `size == .slice`.
- **`std.meta.eql` compares slices by pointer identity**, not content.
- **`std.Io.Writer` has a field named `end`**, so `writer.end()` exists only on file writers.
- **Comptime tables:** runtime code cannot point into an anonymous struct literal's fields (they are comptime fields); give a comptime-built table a named struct type.
- **GLSL buffer references:** never select a buffer reference with a ternary or return one from a function. glslang emits a temporary without the `AliasedPointer` decoration; spirv-val on the module passes, but the validation layer rejects the specialized pipeline. Select a `uvec2` address (`GL_EXT_buffer_reference_uvec2`) and construct into a declared local.

# Build & Testing

## Build

- **glslc `#include`s must be registered as build inputs.** glslc resolves includes internally, but an include the Zig build graph doesn't know about never invalidates the glslc cache, so the SPIR-V goes stale while Zig layouts recompile — a silent mismatch (e.g. no shadows; the `.spv` mtime predates your edit). Register it: `frag_cmd.addFileArg(b.path(".../fragshader.frag"));` plus `frag_cmd.addFileInput(b.path(".../shadow.glsl"));`. After layout changes, check `spirv-dis <spv> | grep "OpMemberDecorate %ShadowParamsBuffer"` against the Zig `@offsetOf` asserts.

## Running tests

- The full suite has pre-existing wio/wayland crashes in headless environments; there, use `zig build` plus `-Dtest_filter` for the touched areas. Never substitute a filter for the suite where the suite runs.
- `-Dtest_filter` substring-matches the fully-qualified name (`module.file.test.name`) and only sees files reachable from `main.zig`'s import graph or, per generator kind, from `generator_root.zig` (the `test` step runs one test artifact per kind) — a new file's tests are invisible until something reachable references it. A generator that exports `generator_api_vtable` must guard the export with `if (!builtin.is_test)`, or the generator test artifacts collide on the symbol. Unnamed `test {}` blocks always run; name a test that must be filterable. A file that is its own build module (`b.addModule`, like `fastnoise`) runs its tests only through its own `addTest` artifact in `build.zig`, never through a module that imports it.
- Tests are slow, so before each run decide whether it is necessary. Run the suite once after all edits are done, not between edits or as an extra filtered pass. ReleaseFast test runs are very slow: run them almost never, only when a change hits a known ReleaseFast-only compiler bug (see Footguns) or after a large optimization is finished.
- A test that writes to stdout (benchmarks) makes `zig build test` report a failed command on success: ignore a failed-step summary with no `error:` and no failing test.

## Writing tests

Write few tests: just enough to cover real failure modes, not restatements of the implementation. Every file gets a `refAllDecls` test. Fallible allocation paths that must survive OOM get one `std.testing.checkAllAllocationFailures` each:

```zig
fn stagingRingAllocDeinit(alloc: std.mem.Allocator) !void {
    var ring = try StagingRing.init(alloc, alloc, 16);
    ring.deinit(alloc);
}

test "StagingRing checkAllAllocationFailures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, stagingRingAllocDeinit, .{});
}
```

**Noise vector-vs-scalar tolerance:** vectorized noise/warp paths match their scalar counterparts bit-exact in Debug but differ ~1 ULP in ReleaseFast. Use `expectApproxEqAbs(expected, actual, 1e-5)` — never `expectEqual`, never relative tolerance (values near zero explode it).

## Fuzz tests

Fuzz with `std.testing.fuzz` + `std.testing.Smith` when the input space is too large to enumerate (meshing, chunk encoding, allocator internals). Callbacks find crashes — never `try std.testing.expect*` inside them; use `std.debug.assert`/`@panic`. Always clean up with `defer` (leaks accumulate across runs). Put `@disableInstrumentation()` in allocators/fakes so the fuzzer tracks the code under test. Write single-threaded first; add multi-threaded only for thread-safe code.

```zig
test "FuzzMesh" {
    try std.testing.fuzz({}, testOne, .{});
}

fn testOne(_: void, smith: *std.testing.Smith) !void {
    var grid: [ChunkSize][ChunkSize][ChunkSize]Block align(Chunk.Encoding.GridAlignment) = undefined;
    const main_grid: Chunk.Encoding = .fuzzerMakeEncoding(&grid, smith);
    const neighbor_faces: [6]Chunk.Encoding.Face = smith.value([6]Chunk.Encoding.Face);

    var output: Mesher.Output = .{};
    defer output.deinit(std.testing.allocator);

    try Mesher.mesh(std.testing.allocator, main_grid, &neighbor_faces, &output);
}
```

Context-rich form (allocator/Io/state passed in a struct):

```zig
fn fuzzChunkLoad(context: Context, smith: *std.testing.Smith) !void {
    var generator: FuzzGenerator = try .init(smith);
    context.world.chunk_sources = .{ generator.getSource(), null, null, null };

    const test_chunk = try context.world.loadChunk(
        context.io, context.allocator,
        .{ .level = smith.value(i32), .position = smith.value(@Vector(3, i32)) },
        smith.value(bool),
    );
    test_chunk.release();
}
```

- **`fuzzerMake*` helpers** live on the type so every test can use them, and randomly choose a representation (grid vs uniform encoding) so the fuzzer explores all paths.
- **Weighted generation:** `smith.valueWeighted` biases toward edge cases; `smith.boolWeighted(31, 1)` gives ~3% OOM. Weights multiply within a call; comment the intent.
- **Concurrent fuzz tests:** the main callback pre-generates all ops, parameters, and OOM sequences; workers grab op indexes by atomic CAS. Coordinate with `MemoryDependency` (`std.Io.Event` + `?[]u8`; producer `set`s, consumer `get`s via `waitUncancelable`) and a toggling packed-struct `Run` (`io.futexWait`/`futexWake`; main flips and waits for `running` to reach zero). Fake backing allocators never reuse memory (atomic bump fill), fill new memory with a pattern verified on free/resize/remap, and set up once outside `std.testing.fuzz`.

# Concurrency

## ConcurrentHashMap compound ops

`Bucket.get` releases the shard lock before returning, so never read-modify-write through it. For locked compound sequences use `getBucket(key)` plus explicit `bucket.lock` / `bucket.hash_map` access, holding one bucket lock at a time and never nesting.

## Mesh upload backpressure

`MeshUploader.reserveUpload` acquires everything an upload needs (command pool, both staging slices via `StagingRing.allocPair`, both face regions) atomically under `admission_mutex`. Invariant: any thread holding upload resources outside that section is fully provisioned and on a non-blocking path to `submitBatch`, so flush-and-wait backpressure always waits on GPU progress, never on another blocked CPU thread. Never add acquisition after `reserveUpload` in the `addMesh` path — hold-and-wait reintroduces the deadlock (the staging ring retires FIFO and stops at the first unbound entry, so an unbound slice held by a blocked thread wedges the ring permanently).

Mesh replacements must reach `pending_uploads_queue` in call order, or a clear that overtakes its position's upload strands a mesh the streamer thinks is gone. So clears (`removeChunk`) join `submission_batch` as entries without a command buffer, never pushing to the queue directly, and `submitBatch` holds `submit_order_mutex` from taking the batch until every entry is queued. That mutex is taken outside `admission_mutex` (via the uploader's flush) and before `retire_mutex` and the transfer queue lock.

## Async drain vs. the instance buffer's GPU-idle window

The upload drain (`submitBatch` + `retireCompletedUploads` + `processRetired`) runs on `drain_task`, a `libs/background_task.zig` `BackgroundTask` like `Game`'s stream, save and entity tasks: the frame restarts it only when `is_running` is clear, reaping the finished pass first and then re-dispatching with `io.concurrent(...) catch io.async(...)` — never waiting on a running pass. The frame's draw calls `publishPending` to apply the recorded scene effects.

The culling shaders read `scene.instances` every frame, so CPU writes to it (`writeInstance`/`markInactive`/`releaseInstance`/`growInstances`) are only safe when no GPU command can be reading it. `beginFrame`'s timeline throttle (waits `frame_number - max_frames_in_flight + 1`) does NOT prove the graphics queue idle: the last submitted frame may still run, but it runs earlier on the same queue, so the next frame's barriers (first scope: every earlier-submitted command) order its copies and culls after it. A semaphore wait with a `top_of_pipe` stage mask blocks nothing under synchronization2, so frames carry no wait on their predecessor. Host memory the GPU reads is therefore per frame slot (the instances stage through `instance_staging[frame_idx]`), and the frame thread between `beginFrame` and the first recorded cull is the only sound place to touch instances — a background task cannot self-gate this. The drain task therefore only _records_ cheap `Publication` ops (`retire`/`remove`/`free_index`) under `retire_mutex`; `publishPending` (frame thread) applies them, and also marks the shadow tiles under each changed opaque chunk dirty (`ShadowRenderer.markCasterChanged`). `MeshletScene` is thus frame-thread-only: its index pool, `max_allocated_index`, batch totals, and `instance_visibility_clear_frame` are plain values, and growth frees the old instance and visibility buffers right after `waitSubmittedFrames` because the current frame has not recorded yet. A one-shot GPU clear recorded into a frame counts as done only once that frame is submitted (`frame_number` advances only on submit), so an abandoned frame cannot lose it. Worker-thread flush drains (`flushUploads`, full-queue `pushPendingUpload`) record the same way. Teardown stops the drain (`ChunkRenderer.stopDrain`: cancel + await) before the device-idle wait and before draining queues, because the drain submits on the transfer queue; `deviceWaitIdle` holds both queue mutexes (transfer, then graphics), like `deviceWaitIdleLocked`.

The frame calls `publishPending` before `restartDrain`: a pass started first grabs `retire_mutex` in `retireCompletedUploads` (up to 12 ms while streaming) just as the publish needs it. For the same reason `takePublications` only `tryLock`s, skipping the take for up to `max_take_skips` frames in a row before it waits.

`publishPending` must NOT hold `retire_mutex` while applying (the drain task can hold it for a whole pass). Swap the whole `ArrayList` out under the mutex (`std.mem.swap` with a frame-private scratch), or copy it behind a non-empty scratch, and apply lock-free. Stealing a _slice_ is a memory-safety bug: `clearRetainingCapacity` keeps the backing buffer, so the drain task's next appends overwrite it mid-iteration. `retired_meshes` has its own `retired_meshes_mutex` because apply-step appends race the drain's `processRetired` sweep. Lock order: `retire_mutex` → `retired_meshes_mutex`.

Publications apply strictly in record order from one backlog, for `publish_budget_ns` per frame (a time and not a count, so the drain rate follows the cost of what it applies). Streaming records about 9 `remove`s of never-shown keys per mesh (empty chunks and the empty half of most others); applied one locked lookup at a time, they built 50k+ backlogs that delayed meshes and edits by ~4-5 s. So `takePublications` walks the newly taken publications over the frame-thread `shown_keys` (keys that hold a mesh once every taken publication applies) and drops each `remove` of a key that is not shown. With that drop, the backlog peaked at ~90 entries during heavy streaming and an edit showed within 1-2 frames, so edits need no priority lane: one that jumps the queue needs per-key sequence tracking so older publications cannot overwrite it.

## Chunk streaming (ChunkStreamer + ChunkClipmap)

- **Single owner:** only `Game.streamPass` calls `ChunkStreamer.pass`, and `stream_task` (a `BackgroundTask`: running flag plus future) keeps passes from overlapping, so the clipmap's cells are plain values. The frame starts a short pass when `completions.pending` is set or `stream_poll_ms` passed. Never make streaming a long-lived task: `Io.Threaded` counts it against the async limit, so it steals a chunk-load worker, and a saturated pool then runs loads inline on the dispatcher. Never read clipmap state from a task or the editor callback; the callback remeshes only positions in the keep set (`View.keeps`) or already shown by the renderer (`hasMesh`), because meshing any other level flashes a coarse chunk until the streamer removes it. Each pass runs with cancellation blocked, because a canceled pass would drop the completions it took and strand their loads in flight; a pass error goes to `deferred_error`.
- **Reserve before dispatch:** every task's completion slot is reserved (`completions.reserve`) before the task starts, so its `defer push` cannot fail, even during cancel. A dispatched task must push exactly once.
- **One dispatcher per level:** `dispatchLoads` marks every load in flight and reserves its completion on the pass, then hands each level's slice to its own `group.async` dispatcher. On a full `Io.Threaded` pool `async` runs a load inline on its caller, so a single dispatcher would serialize loading; with one per level, the other levels keep feeding freed threads. Dispatchers touch no streamer state.
- **Evict before claim:** `recenter` evicts every level's leaving slab under the old centers first, so coverage bubbles through the windows it was counted in, then moves the centers. A window position's parent always lies in the parent window, so `setCoverage` unwraps parent lookups; the streamer fuzz test panics if that breaks.
- **Work scales with the change:** recentering walks the rows of the old window or keep box but only visits `window(old) \ window(new)` and `keep(new) \ keep(old)`; only a settings change (debounced 300 ms) or a teleport touches the whole window. An active chunk evicted past the margin (`lingering_margin`) keeps its mesh in the `detached` set, which has no cells; `unloadDetached` hands it back to its slot if it re-enters the window, and otherwise drops it once an in-window ancestor is active or it is past `detached_reach`. A late load result for a detached position keeps its mesh.

## Screenshot save

The frame thread only records the swapchain copy; `startPendingScreenshotSave` hands a copied `ScreenshotJob` to a `concurrent` task that waits for the copy's frame, swizzles, resizes, and encodes (an 8K shot takes ~6.5 s in Debug). The task reads the staging buffer in place, so a request while a save runs is skipped with a warning, and `VulkanContext.deinit` cancels and awaits it first. The frame reaps the task via `screenshot_save_done` (`pollScreenshotSave`), never by awaiting a running save; `-Dscreenshot_after` exits only once that poll reports a written file.

## Entity update scheduler (EntityRegistry)

- **Slots:** `spawn` reserves a timer-slab slot before the cache insert; the slab grows lazily, bounded by the cache, so growth fails only with OutOfMemory before any cache mutation. Every resident entity owns exactly one slot (the tests check `usedSlots() == count()`), and `deinit` walks the slab as the census. A slot's `link` (free, parked, overflow, wheel bucket) and `claim` (idle, in flight, or in flight with a recorded re-arm) are tagged unions, so contradictory flag combinations cannot exist.
- **Timers:** a 1024-bucket × 1ms wheel plus an overflow chain; `drain` detaches bounded batches (≤64 per splice, ≤64 splices) and runs each due entity once. `cascadeOverflowLocked` is skipped until `overflow_next_ns` reaches the horizon.
- **Continuations:** `UpdateContext.reschedule`/`delete` record on the in-flight claim and `settleClaim` applies them after the update returns; a re-arm stamps the current `drain_seq`, so zero delay waits for the next pass. An update error ends the pass (the rest of the batch is re-armed) and propagates: `Canceled` unwinds, any other error is fatal.
- **Eviction:** returns the displaced value under the shard lock; the caller frees its slot and unloads it after release. Freeing an in-flight slot is safe because the victim's claim misses the lookup and no-ops on settle (uuid check).
- **Pinned entities:** an entity the caller must keep resident is held by reference (eviction requires refcount 1) and driven with `updateNow`, never scheduled or deleted — the player runs on the frame lane. The frame thread is the player's only owner, so its fields are plain values: a task gets copies taken on that thread (`Item.UseContext`), and stream passes and load tasks read only the published `Game.player_block`.
- **Deletion:** `markDeleted` never postpones the reap past the 5ms retry window, and the reap check shares the shard lock with the cache removal, so a concurrent `getAndAddRef` lands either before (no reap) or after (miss).
- **Ids:** `Entity.Handle` is a 64-bit random id per spawn; a collision fails the spawn loudly (`error.EntityUuidExists`). Stale-claim rejection only needs the id to change on slot reuse.
- Lock order: `scheduler_mutex` before any cache shard lock.

## Body physics (Physics.zig)

- `Physics.Body.update` is the one physics step for every body (player, rolling cubes): with `Rules.gravity` it applies the surrounding fluid's drag and buoyancy, the fall speed cap, then gravity; then it moves with or without collisions. Entities only add their own steering before it (`Player.walk`) or their own kinematic moves (the cube's rolls, which still use `Mover.collides`/`isSupported`). The caller passes its `World.Reader`, so one update shares one chunk cache.
- Fluid data is per block in `Block.fluidProperties`; `Mover.mediumAt` volume-averages every `FluidProperties` field over the overlapped fluid blocks. A dry medium averages to all zeros, so read thresholds through `Medium` helpers (`blocksJump`, `walkSlowdown`) that check `fluid_fraction`, never a raw averaged field.

# Vulkan & Rendering

## vulkan-zig handles and flags

Dispatchable handles (`Instance`, `PhysicalDevice`, `Device`, `Queue`, `CommandBuffer`) are non-null pointers, so "no handle" is `?vk.CommandBuffer = null`; non-dispatchable handles keep `.null_handle`. Flag fields have no `_bit` suffix (`.transfer_dst`, `.@"1"`).

## Frame sync and presentation

- **Per-frame fence wait:** wait for only the current frame's fence, `waitForFences((&self.in_flight_fences[current_frame])[0..1], .true, timeout)`, then `resetFences` on the same slot. Waiting for all fences over-constrains the next frame and can hang after swapchain recreation (new fences start signaled).
- **Persistent `VK_SUBOPTIMAL_KHR`:** some variable-extent platforms keep returning it after a valid recreation. Let the first suboptimal result request recreation and suppress duplicates until a physical-size/configuration change resets the guard. `VK_ERROR_OUT_OF_DATE_KHR` is always handled.

## Validation-layer false positives

- **MangoHud:** its injected `vkCmdBeginRenderPass` loads without a dependency on the app's transition to `PRESENT_SRC_KHR`. Ignore `SYNC-HAZARD-READ-AFTER-WRITE` messages containing `0xe4d96472` and `vkCmdBeginRenderPass`.
- **`deviceWaitIdle` + timeline semaphores:** mixing them confuses the layer into `SYNC-HAZARD-WRITE-RACING-WRITE` on `vkQueueSubmit2`. Ignore messages containing `0x743c6069` in that situation.

## Mesh-shader chunk pipeline (ChunkRenderer + meshlet.glsl)

- **Data:** each chunk mesh is one u32 word stream in the face buffer (meshlet.zig): 16-byte headers sorted by direction, then per meshlet a u16 palette and up to `meshlet.max_faces` (16) packed faces. The GPU reserves mesh output (ISBE) and fragment attribute (TRAM) space for a full meshlet per workgroup, and Nsight showed both limiting warp launches in the opaque pass, so meshlets stay small and mesh outputs minimal: a vertex outputs only `gl_Position`. The fragment stages rebuild the camera-relative position from the pixel and clip w (`viewFragPos` with the main view's `ray_*`, which needs the eye at the origin) and the uv from that position plus the view's per-axis `fract(eye + 0.5)` (`textureShift`, in the `ray_*` w components), which works because face corners are whole block coordinates and textures repeat per block; so the only per-primitive output is one word holding material and direction (`packFaceInfo`). Its top 9 bits carry the meshlet color debug view's hash (nonzero only while `Globals.debug_flags.meshlet_colors` is set; colored voxel faces reuse them, see GPU-voxelized objects), so a debug view that needs per-meshlet data in the fragment stages goes there, never in a new output. Fragment stages therefore read the per-frame views, so the frame-reset barriers include `fragment_shader`. Shaders reach every buffer through device addresses in the per-frame `Globals`; only the push constants (`gpu.PushConstants`) are bound per draw. Every `extern struct` in gpu.zig mirrors meshlet.glsl and is size-asserted; keep both in step.
- **Culling:** `instance_cull.comp` tests instances and splits each one's facing directions into batches of 32 meshlets; `list_finalize.comp` turns batch counts into 2D task dispatches, capping each dimension at 65535 and the product at the guaranteed-minimum `maxTaskWorkGroupTotalCount` (2^22), and flags a list that dropped batches in `ListState.dropped` so the late cull withholds the drawn-early mark; `ListState.dropped` must stay zeroed by the per-frame counter reset, which rewrites the whole `FrameCounters` (a reset that cleared only the count fields would leave a stale mark). `chunk.task` tests each meshlet. Every view runs two-phase occlusion with instance history (`instance_visibility`) and meshlet history (header word 3), both in bit `visibility_bit` (main 0, shadow 1 + cascade). One dispatch culls every shadow tile's early pass (each tile owns a slice of the early region; an overflow only moves draws to the late pass), but tiles of a cascade rewrite its history between a tile's early and late passes, so a shadow late cull takes the drawn-early mark from `shadow_history`, a copy of `instance_visibility` taken at frame reset, never from the live bit. The copy needs no per-tile bits, so the tile count is not tied to a word width: cascade bits change only in the shadow late culls, so the copy holds exactly what the early cull read, and the late cull repeats every other early test. The visibility word is GPU-written inside the face buffer: change it only with atomics, and face-buffer barriers must cover shader writes. Transparent meshlets are never direction-culled: the OIT volume integral needs their back faces.
- **Far from the origin (`gpu.Eye`):** static instance origins are f32 offsets from a whole-block scene anchor (`ChunkRenderer.anchor`), and a view carries the camera as whole blocks from it (`eye.xyz`) plus `eye_fraction`; dynamic brick origins count from anchor + whole blocks (`Eye.wholePosition`). Shaders subtract the whole parts exactly and the fraction last (`instanceWholeOffset`, `precise` in chunk.mesh), so shared corners round identically at any distance. `rebase` moves the anchor once the camera is `rebase_distance` (8192) away and rewrites every origin. Every CPU path that builds camera-relative data (voxel culling, shadow tiles and params) takes `Eye.position`, never the raw or f32-rounded view position.
- **No shader reads system memory:** `cpu_to_gpu` is host-visible memory, which is system RAM on discrete GPUs, so a shader reading it pays PCIe latency on every L2 miss (Nsight: "L2 Misses in System Memory", global-load stalls). CPU-written data a shader reads goes through `gpu.HostMirror`: the CPU writes `host`, a per-frame `recordUpload` copies it into `device`, and descriptors and addresses use only the device copy. That covers the meshlet globals, shadow params, sky params and block materials. The scene instances do the same with a dirty-range upload (`recordInstanceUpload`). The shadow params are a std140 uniform block (layout-identical to std430 because no member is a scalar array), so the warp-uniform cascade loads go through the constant cache; read cascade fields one at a time, because copying a whole `ShadowCascade` into a local keeps all 112 bytes in registers.
- **Depth and ZCULL:** Nsight reported "No ZCULL" when the sky pass cleared depth and the opaque pass loaded it. The opaque early pass clears depth with `loadOp = CLEAR`, the sky pass has no depth attachment, and the format prefers `d32_sfloat` (nothing uses stencil). Keep one compare direction (`greater`/`greater_or_equal`) on the main depth between clears. With MSAA, a resolve reads every sample of the screen, so only the final opaque pass (late with Hi-Z, else early) resolves color and drops the samples (`store_op = dont_care`); the sky writes samples only, and every opaque pass resolves depth because Hi-Z and the transparent pass read it.
- **Layout:** one pipeline layout serves every chunk pipeline, including compute. A layout may hold only one push-descriptor set, so the pushed frame set (set 1) carries the opaque depth, the shadow array, the shadow params, the occlusion pyramid, the opaque color (transparent pass and composite), and the OIT targets (composite only); textures are set 0. Block materials (`BlockMaterials`) have no descriptor: every stage reads them through `Globals.materials`, indexed by block texture. glslc emits `LocalSizeId` for `local_size_x_id`, which needs the `maintenance4` feature; vulkan-zig names the stages `.task_ext`/`.mesh_ext` (shader stage flags) and `.task_shader_ext`/`.mesh_shader_ext` (pipeline stage flags).
- **Device features:** chunk draws use only `vkCmdDrawMeshTasksIndirectEXT` (drawCount 1), and no shader reads `gl_DrawID`/`gl_BaseInstance`/`gl_BaseVertex`, so `multi_draw_indirect`, `draw_indirect_first_instance`, `shader_draw_parameters`, and `draw_indirect_count` are neither required nor enabled — adding them back needlessly rejects devices. `selectPhysicalDevice` queries the one chain (`features2` → `features12` → `features13` → `robustness2` → mesh) and stores the props and queue families `init` reuses.
- **Shadow opacity:** `shadow_strength` 1 is black: a cast shadow on a sun-facing face also takes the daylight share of its ambient light (`mix(1, shadow, sun_day)`). Faces turned from the sun keep their ambient, since the map cannot tell their own block from a caster.
- **Shadow tiles:** each cascade caches a toroidal window over a world-anchored light-space tile grid, valid for one latched light basis and depth anchor. Only dirty tiles redraw, at the frame tail, within `shadow_budget_ms`. A tile costs the larger of its GPU time, from the renderer's own timestamp queries (Tracy's are off in normal builds), and its CPU recording time. Dirty sources are chunk publishes and tiles wrapping into the window as it moves in whole-tile steps; never add per-frame dirty sources such as moving objects, since one far tile spans hundreds of blocks. A dirty tile keeps sampling its old depth; only never-drawn tiles are invalid and fall back to the next coarser cascade in shadow.glsl. A cascade whose basis or anchor falls behind redraws into the spare layer and swaps when every tile is drawn. All window math runs in f64 on the CPU; the shader only sees camera-relative offsets. A window needs at least 2 tiles per side (`Csm.min_tiles_per_side`).

## GPU-voxelized objects (VoxelObjects + voxelize.comp)

- **Flow:** an entity publishes an `Appearance` (a pure function of time) into `EntityRegistry.appearances` (leaf lock, removed on unload); every frame `Game.poseVoxelObjects` has `Appearances.pose` pose them under its lock, at the frame clock, straight into `Renderer.VoxelObject`s (a closed triangle model, rotation, size, `voxel_shift`, block palette) in Game's scratch, which reaches the renderer only as `DrawScene.voxel_objects` for that one `draw`. The renderer keeps only values (`VoxelObjects.PoseKey`, which copies the palette), never a pointer into them. `VoxelObjects.cull` (frame thread, before recording, once `draw` knows the view-projection) keeps the objects whose bricks touch the view frustum, so off-screen objects take no voxelize work, pool space, or scene slots, and places each kept object's posed bounds plus a one-voxel margin on whole 32^3 bricks (`place`) and gives every brick a scene slot, allocating every slot before it activates any. After the frame reset's upload and before the first cull, voxelize.comp runs five passes picked by `pc.phase` (`gpu.VoxelPass`): bin count, bin scan and bin scatter list each triangle under every brick its widened box touches; fill parity-fills and paints each brick; emit counts, claims and writes each brick's meshlets and instance. `activateVoxelInstance` only updates CPU bookkeeping (a nonzero stub meshlet count and the batch reserve) and uploads nothing: the voxelizer writes each brick's whole device instance before the first cull.
- **Bricks and parity carry:** a brick is one dynamic instance in the chunk meshlet format. The fill pass owns a crossing in the brick holding its first flipped voxel and records one parity bit per column; emit inverts a column when the bricks below it hold an odd number of crossings (`finalColumn`), and reads neighbor bricks' facing layers for border exposure. The fill evaluates crossings in object grid coordinates so every brick of a column stack computes the identical crossing; brick-local float math could make two bricks disagree about the owner and corrupt the column. All per-object state lives in the per-frame `VoxelFrame` header, which `Globals.voxel_frame` points at.
- **Shared draw path:** the chunk cull, task, mesh and fragment shaders also draw dynamic instances; they pick the word buffer with `instanceWordsAddress`. Dynamic instances draw only in the main early pass with no occlusion history (their meshlets change every frame) and cast no shadow.
- **Texture lattice:** `VoxelObjects.place` puts voxel corners on the block grid subdivided by `2^voxel_shift`, and the mesh stage packs the shift into the face word, so `faceUv` repeats a block texture per voxel exactly. Moving the bricks by whole voxels never moves a voxel in the world.
- **Skinning:** `posedVertex` in voxelize.comp skins a model vertex by the object's bones, which `VoxelObjects.cull` poses once per frame (`Rigs.pose`). `Rigs.skinPoint` repeats it on the CPU for the rest bounds at load, so change both together.
- **Models and materials:** each `VoxelObject.Model` loads `models/<name>.glb` from the selected pack with zgltf (the default pack writes its embedded copy when missing). Only GLB is read: every buffer view must lie in the binary chunk and every image must be embedded. zgltf panics on malformed input and on accessor type mismatches, so `parseGlb` first checks the header and both chunks against the file length (`checkGlbLayout`) and that the nodes form a forest (`checkNodeTree`), and the loader reads accessors through its own bounds-checked `elementBytes` instead of zgltf's iterators. zgltf still panics on JSON values of the wrong type (a negative or non-integer index), so a pack's `.glb` must come from a conforming exporter. Every mesh node's triangle primitives follow its skin's joints, or the bone of an unskinned node; glTF materials number by first use (a primitive without one gets white). `appendMaterials` turns `baseColorFactor` into an RGBA8 color, and a `baseColorTexture` loads its image into the shared texel buffer, kept raw because block textures load as unorm, with clamping when the sampler clamps both axes; uvs keep glTF's top-left origin. An unreadable texture warns and shows magenta. The fill pass paints each surface voxel (in bricks with binned triangles whose object has a multi-block palette or its own materials, each claiming a page from a pool; a one-block palette needs none, since every voxel yields material 0) with its nearest triangle: an 8-bit distance and a 24-bit model triangle index under `atomicMin`. Emit has one path: it writes each exposed face and its palette value into a scratch pool, then one lane per direction packs it greedily, in scratch order, into meshlets of at most 16 faces. A non-empty `palette` maps materials to blocks, so the value is a block texture index and a meshlet holds up to 16 of them, two per palette word. An empty palette (`VoxelParams.palette_count` 0) paints the model's own materials: the value is the texel at the voxel center's clamped barycentric uv (or the material's color), and a colored meshlet holds up to `meshlet_colors` (8) colors, one RGBA8 per palette word. Either way an object may use any number of materials.
- **Paint and texel choice:** paint adds how far a column lies outside the triangle to the plane distance, so of two coplanar triangles sharing an edge the one holding the voxel wins and its uv needs little clamping. A sampled uv clamps half a texel inside its triangle's uv bounds, since a region's far edge is the first texel of the next region. A colored face samples its center and four corners on the face itself (half a voxel out along its normal, 0.4 voxels along its axes) and keeps the most common color, so a turned model, whose voxel and texel grids misalign, does not shift features by a texel.
- **Buffer-reference arrays after a header:** an array of a 16-byte-aligned struct that follows a header in one buffer (`VoxelFrame` then `VoxelParams`, `Globals` then `View`) starts at the next 16-byte boundary in GLSL, while the CPU writes it at `@sizeOf(header)`. Keep such headers padded to a multiple of 16; comptime checks in gpu.zig enforce both.
- **Colored meshlets:** header info bit 13 (`meshlet.Info.colored`) marks a meshlet whose palette words are RGBA8 colors; chunks never set it. The mesh stage packs a colored face's RGB into `face_info` (red and green in the material bits, bit 23 set, blue in the top 8 bits), so the meshlet color debug view's hash shares those bits: the opaque fragment stage checks `meshletColorsOn()` instead of testing the hash. Alpha is not used yet; colored objects draw opaque.
- **No caps:** the CPU-sized buffers (header, objects, bricks, palettes, occupancy, parity, state, results) grow in `cull`. The GPU-filled pools (bin entries, material pages, two meshlet pools, face scratch) report their demand (`gpu.VoxelDemand`) into a per-frame-slot readback; a claim past a pool's end draws its brick empty for that frame (a material page claim instead draws it unpainted: page claims run in arbitrary workgroup order, so skipping that brick's fill would drop its parity and invert the bricks above it), and `applyFeedback` (frame thread, before recording, after the slot's fence) grows the pool to 1.5 times the demand. A slot's readback holds its previous submission's demand, not the frame being recorded, and a frame without bricks records no copy, so `applyFeedback` clears that slot after reading it. Every growth forgets the reuse records.
- **Pose reuse:** the two meshlet pools alternate by `frame_number % 2`. Each `VoxelObjects.drawn` entry keeps, beside its object, the pose, frame, and first brick its index last wrote; that frame being `frame_number - 1` puts them in the other pool, so a pose unchanged since then sets each brick's `previous`, and emit copies those bricks out of the other pool (header offsets are relative, so the copy needs no fixups) instead of binning and filling them. The copy still rewrites the instance: any chunk slot's dirty-range upload can copy the CPU stub over a dynamic instance.
- **Entity layering:** `Appearance` lives in `EntityTypes.zig` beside the motions it wraps; `Entity.zig` knows no concrete entity type or renderer type.
- **Entity paint:** `Appearance.Style` (saved as `Game.Options.entity_style`) holds the one resolution every entity uses and a `Paint` per model in `Paints`, one named field per `VoxelObject.Model` (a test checks they match). Entities pose through `Style.object`, so a textured paint gives the empty palette (the model's own materials) and an untextured one a static single-block palette. Texturing a model needs only a base color texture embedded in its `.glb`, then its paint's `textured` on; the Entities settings page lists every model.

## Reflective and waving materials (materials.zon + chunk_renderer/water.zig + transparent_frag.frag)

- **Material-driven, never block-specific:** `materials.zon` gives any block `reflectance` (Schlick F0 with exponent 5; above zero its transparent surface is only a reflection, at zero it shows its texture at the texture's own alpha; the old `fresnel_power`/`min_opacity` pair was the same curve with `min_opacity` as F0, so it was removed), `waves` (how strongly the wind waves tilt its top faces), `caustics` (sunlight its waves focus onto the bed below its top faces), and `refraction_index`. No shader or mesher code names a block. Shore foam (white noise patches where the bed lay within a block behind a face) was tried and removed because it looked wrong; do not add it back.
- **Caustics (`causticLight`):** the bed point comes from the opaque depth (`frag_pos` scaled by the depth ratio); the shader follows the refracted sun ray (the material's `refraction_index`) from it back up to the surface and measures the drawn waves' curvature there (the slope's divergence, two extra `waveNormal` samples `caustic_step` apart, blurred more with depth). Focusing is minus (1 - 1/n) times a fixed `caustic_focal_depth` times that divergence, rolled off smoothly (x / (1 + |x|)), so crests brighten the bed in soft, connected ripples that move with the surface and troughs dim it less (`caustic_dark_share`). Tried and rejected: the clamped inverse spread at the true depth (blotches at the clamp limits), the fold lines where the spread passes zero (sparse rings: voxel water, about 0.75 blocks deep, is too shallow for refracted rays to cross, hence the fixed focal depth), and a churning Voronoi web unrelated to the waves (read as a polygon mesh on the bed, not light through water). The surface layer adds the bed's color, attenuated by the volume's own optical depth, times that change, for three wave evaluations per lit water pixel within `caustic_reach`. Known gaps: seen from above, the bed is shadowed only by the surface point's shadow sample, and on a steep underwater wall they land on whatever lies behind each pixel. These shade only transparent faces: the opaque fragment stage reads no material, so `reflectance` on an opaque block does nothing yet.
- **Shading only:** surfaces stay flat block faces. A displaced wave mesh was tried at length and dropped: moving vertices in a block world opened gaps at side faces, cut troughs through shallow beds, and needed a whole background depth and shore field to patch, so never move geometry for waves again. The transparent pass tilts every face of a waving material by the slope of `max_wave_layers` layers of gradient noise (`waveNormal`, analytic derivatives, `wave_octaves` octaves each), like scrolling normal maps; `faceWaveNormal` lays the pattern on the face's own plane, so side faces ripple too. The per-layer lattice offsets are computed for the camera's x and z, so a side face's pattern is exact only along its horizontal axis.
- **Fluid surfaces:** see "Water levels and flow" below. Only fluid surface faces move: the mesher gives each its level, and a surface sits at that level, so only fluid levels lower a surface (a generated sea's top block is `Block.sea_surface_level`, 12, through `Block.sea`). Lowering every exposed face in chunk.mesh instead opened gaps wherever a merged side face ended under fluid above it.
- **Wind-driven layers:** `RenderOptions.wind` (its own Wind settings page) has one field per visual effect, so no setting only zooms the pattern. `wave_size` is the longest layer's length (each next is `layer_length_step` as long). `speed` steepens every layer and raises each one only up to a length of about 0.08 U² blocks: a layer longer than that is weakened in proportion, so a light wind shows only ripples and a gale the full swell. `choppiness` is the octave gain (`WaterParams.octave_gain`). `wave_speed` scales the scroll (half a deep-water wave's speed for each layer's length) and the warp drift. `turbulence` is the warp reach in blocks (`WaterParams.warp_reach`). Each layer's direction steps by the golden angle: the wind has no direction, and the user removed the direction setting, so do not add it back. Each layer's lattice position of the camera's whole block is computed on the CPU in f64 and split into an integer cell and a fraction, and octaves scale the cell in integers, so the pattern stays exact at any time and distance. The layers read their lattice through a drifting warp (`waveNoise`, an integer-hashed value noise from `WaterParams.eye_block`), so they churn instead of sliding rigidly. This replaced a 16-sine Pierson-Moskowitz sum, which read as one uniform, repeating texture even with gust and swell-group patches over it.
- **Filtering:** an octave finer than `water_wave_min_pixels` pixel footprints fades out and adds its slope variance to the glint's Beckmann roughness, so distant water widens the glint instead of shimmering. The footprint comes from derivatives taken before any branch.
- **Lighting:** a reflective surface is only a reflection: Schlick Fresnel from its material's `reflectance` times what the reflected ray meets, plus a shadowed glint, with the Fresnel term as coverage. Screen-space reflections (`sceneReflection`: a growing-step march against the opaque depth, then bisection) give the color wherever the ray meets the opaque scene, and elsewhere the sky pass's own gradient (`skyGradient` in sky/sky.glsl, read from that frame slot's `SkyParams` through `Globals.sky`, with the ray's y clamped to the horizon), so the reflection cannot drift from the sky. There is no separate body or surface color: one made the surface read too blue and hid shallow beds; the block's color comes only from the OIT volume term. A glint roughness floor below about 0.004, or an uncapped glint, saturates into white blobs that read as foam; slopes much steeper than about 0.4 tilt facets toward the sun everywhere, scattering glints off the sun's path, so `waveNormal` eases the summed slope toward `max_wave_slope` (0.45), and the sub-pixel slope variance the glint's roughness takes is capped to match (uncapped, the far glint spread into a white sheet). The frame is not tone mapped, so the glint rolls off toward `glint_max` (0.8 of the sun's light) instead of clipping: a hard cap flattened every glinting pixel to solid white. The transparent pass draws only OIT targets, so it reads the final opaque color (frame set binding 4); it transitions that color to `shader_read_only_optimal` itself, and the composite reads it with no barrier of its own. Water's depth tint comes from its material's density (0.25), so the bed fades within a few blocks.

## Water levels and flow (Block.zig, Mesher.zig, world/FluidSim.zig)

- **Ids:** water is `water_1`…`water_16`, in sixteenths of a block, plus `water_source`, a placed block that never drains. Generators never write a source, so oceans are finite. A source reads as full water everywhere (`fluidLevel` 16, `base` `water_16`), so it draws, merges, and moves bodies like full water; only `resolve` treats it apart (`Block.isFluidSource`: it gives without draining and, being full, takes nothing in). It is an item (`Item.isPlaceable`) but not textured. `water_16` keeps the tag (`transparent_end - 1`) the old single water block had, so saved worlds read as full water, and generators write `water_16`. Use the fluid API (`isFluid`, one wrapping range test since the source sits directly below `water_1`; `fluidLevel`, `isSameFluid`, `base`, `fluidAt`), never compare against one level. Only `water_16` has a texture (`water_16.png`), a `materials.zon` entry, and an item: `Block.isTextured` excludes the lower levels, and every texture, material, and palette index goes through `base()` (`BlockMaterials.materialIndex`, `Mesher.textureIndex`, `VoxelObjects`).
- **Meshing:** exposure compares base blocks (`openMask`, `meshOne`), so no face ever shows between two levels of one fluid, and merging still compares raw tags, so a merged face holds one level. Each face's palette entry (`meshlet.PaletteEntry`) holds the base texture, `drop` (16 - level, 0 for every non-fluid) and `rise`. chunk.mesh lowers a top face by `drop` and a side face's top edge to meet it, so a surface stands at its level and lakes of one level merge into big faces. `appendStepFaces` fills each step: a fluid cell whose side neighbor (across a border through the neighbor faces) is a lower level of the same fluid emits one unmerged wall at its own cell facing that neighbor, with `rise` at the neighbor's level, so it spans exactly the gap and only the higher chunk emits it. `appendCoatingFaces` draws the film of water pouring down a riser, where `FluidSim` pours over an edge: a partial level whose side wall is solid, with the same fluid on top of that wall and air above itself, carries a film (`hasFilm`), a closed sheet `coating_thickness` (meshlet.glsl) thick against the wall from its own surface to its block's top: unmerged faces with `coat` set for its front (facing away from the wall), its top, and each end where the next cell along the riser has no film and is not solid. A film always reaches its block's top, so its `drop` bits name the face instead: 0 the front, which chunk.mesh moves from the block's far side to the sheet's, else 1 plus the wall that chunk.mesh squeezes a top or end against. A film's `drop` must never be the cell's own: that lowered its top edge onto its bottom, at the surface, and left every film with no height. So a staircase reads as one coat of water. `blockNear` reads those diagonal neighbors through a neighbor face when they lie one block outside the chunk on one axis. Known gaps: a step reads the neighbor's own level even where fluid continues above it; a riser whose cells lie past a chunk edge or corner (two axes outside) gets no film; a film's top meets the poured water's side face a sheet's thickness behind its front, leaving a small lip; and `water.eyeMedium` takes the camera column's surface as level.
- **Simulation (`FluidSim`):** each update runs one cellular-automaton pass: every visited fluid block reads only itself, its six direct neighbors, and the blocks below its four sides, falls into any room below, then gives each side neighbor that stands at least `min_difference` (2) levels lower half the difference, at most `Options.water_max_levels_moved` levels each. A one-level difference never moves, since it could only swap sides, so water comes to rest within one level instead of exactly level, and volume is conserved exactly (no snapping, no evaporation). The Infinite Fluid setting (`Rules.infinite`, off by default) breaks that on purpose: a non-source fluid block with at least two sides of the same fluid exactly one level higher rises one level without lowering them. The pass writes in place, so a block visited later sees earlier moves; `orderVisits` visits the lowest layer first, so every block gives into a block below that already passed its own water on, and `reverse` flips the order within each layer every update so blocks competing for the same water take turns. It also drops repeats: a block both seeded and in the frontier would otherwise move twice in one update, past `max_levels_moved`. A side that is air over a drop pours straight into the block below it, so water pours over an edge in one move. A pour is a fall, moving as much as that block has room for (capped by `max_levels_moved`) with no `min_difference`: the block lies a whole block lower, so comparing the two levels as if side by side left one-block cliffs of water at rest whenever the lower surface stood at least as high as the upper one's level. Both rules exist to stop flicker: before them, the air cell beside an edge filled and emptied on alternate updates, and flipping the whole order made every step of a staircase alternate between two levels. Now water running down a staircase holds a steady film on every step (the staircase test checks it). A lone film stays. Only a placed `water_source` feeds a river forever; other water runs down until it settles, and an ocean edited next to a cave drains into it. Every rule is a pure function over a `get(BlockPos) ?Block` view, tested without a world.
- **Work follows the water:** an update never scans a whole chunk. Chunks are marked through `FluidSim.markChunk` (any thread). On every fresh load, before the empty-chunk early return, `Game.markLoadedFluid` marks the chunk if it contains fluid and every cached neighbor whose face toward it contains fluid, because a chunk that loads beside fluid (most often air) gives that fluid room to move across the border; a neighbor that loads later marks itself. It covers every load, from cache, disk, or the generator, and skips coarser levels before reading anything. A chunk back in the keep set whose mesh never left gets no load, but its fluid stopped while it was out of the set (its frontier blocks read as missing and were dropped), so the streamer calls `keepAgain` on its host for it, from the load filter and from the detached revive, and `Game` marks it as if freshly loaded. One that left the cache meanwhile restarts only when an edit or load brings it back. `Game.editorCallback` marks an edited chunk and the six chunks touching it (`Game.markFluid`). Chunks outside the streamer's keep set are never marked, and each update's `Snapshot` reads a chunk outside the keep set (`update`'s `view`) as missing, so water never moves into, out of, or inside a chunk past the load range, even when the frontier reaches it. The next update seeds every marked chunk (every fluid block of theirs with room below, or a side that is air or the same fluid at another level) into the frontier. Seeding is cheap for the common cases: a chunk uniform in air or one fluid level seeds nothing, and so does one whose six neighbors are uniform in the same block; any other chunk, uniform ones included, is scanned as 32-block `@Vector` z rows against their five neighbor rows (`roomBits`), comparing raw block ids (a superset of the exact rule, exact where it matters) instead of levels, so each block is seeded at most once, in x, y, z order. The frontier is a `BlockSet` of block positions; every move adds the blocks whose visits read it (itself, the block above, and the four sides), so it crosses chunk borders in the same update instead of a pass later, and a settled block adds nothing, so the frontier empties and updates stop. The update's own flush reports `EditSource.own`, so it does not reseed the chunks it just moved: only loads and outside edits do. An update visits the whole frontier over one `Snapshot` that copies each chunk on its first read, from the cache only (never loading). Never read blocks through a `World.Reader` during an update: it holds no chunk between reads, so an evicted chunk read as a block while planning and null while resolving (a crash). The update writes every changed block through one `World.Editor` flush. `Game.startFluidUpdate` runs `fluid_task` at most `Options.water_update_hz` times a second (the Water Flow setting, 0 pauses) while `queuedChunks` reports marked or frontier chunks; it samples that count every frame for the debug menu's "fluid chunks queued". The count includes the chunks the running update took (`in_flight`), or it read 0 for the length of every update. The game has no fixed tick. Known gap: an edit landing between an update's read and its flush is overwritten by that flush.

## OIT volume term (transparent_frag.frag / composite_frag.frag)

The water volume integrates in a reference frame: each face adds `density * absorption * (bg - frag)` entering and subtracts it exiting, so thickness only survives if entry and exit faces integrate against the same background distance.

- Sky pixels hold cleared depth 0.0, whose linearization `near / depth` is infinite, so a pair would cancel to zero. `sky_dist` (256) substitutes the reference only for those pixels. Never clamp real backgrounds: volumes sit up to ~100,000 blocks away. `sky_dist_max` (2048) clamps sky-referenced distances symmetrically so distant sky pairs cancel cleanly. The surface term's gate uses the unclamped value so water past `sky_dist` keeps its fresnel surface.
- Precision is bounded by f16 quantization (~1/1024 of the write magnitude): finite backgrounds write ~the local segment (correct at any distance); sky-backed volumes are exact to roughly a thousand blocks. Stacked saturated faces can overflow to Inf, so the composite gates scatter on `td_scalar < 65504`.
- Absorption stays position-independent (`mediumAbsorption`: `1 - volume_color`, no light term), since entry/exit faces sample light at different points. Day/night scatter is applied in the composite (`volumeScatterLight`). Every volume, wave, and caustic formula both passes use lives once in chunk_renderer/water.glsl; add new shared shading there, never as a copy in either pass.
- Thickness is ray length: multiply by the slant `length(frag_pos) / fragment_depth` (off-axis pixels otherwise undercount by up to ~0.58x).
- `near_plane` must match core.zig's projection near (0.01); the linearization assumes infinite reverse-Z.
- **Downwelling:** a front top face also adds, unpaired, the depth from its surface down to the bed behind it, the depth the sunlight lighting that bed crossed; exit faces behind the bed fail the depth test. The composite adds the same for a bed below the camera's surface, so a bed looks the same from just above and just below.

## Camera inside a medium (water.zig `eyeMedium` + composite_frag.frag)

- **Medium test:** the frame thread hands the renderer the camera's block column (`DrawScene.camera_column`, from one block below the camera's block up), and `water.eyeMedium` finds the medium: a visible transparent block with `density > 0`, by material, never by block. It follows the mesher's surface rule exactly: only a top face bordering a different transparent block exists and sits at its block's fluid level, so the camera is in air between a lowered surface and its block's top, and a flooded space with an opaque ceiling has no surface. Use the render camera position (third person orbits away from the eye). `Game.cameraColumn` loads blocks with `getBlock` like the physics step, never `getCachedBlock`: a spectator's step reads no blocks, so its chunks left the cache while their meshes still drew, and the water read as air.
- **Near-plane surface:** never move the camera off a surface. A surface within about a centimeter of the camera lies closer than the near plane over part of the screen, and without that face the implicit entry below fogs the sky black. Pushing the camera out of a band around the plane froze it, because a floating player's eye rests about 2.5 cm above the lowered surface (physics treats water blocks as whole cubes). Instead `EyeMedium` carries the column's nearest open surface (`surface_material`, signed `height`) even when the camera is above it, and the composite adds `faceOpticalDepth` for that plane in exactly the pixels whose ray crosses it closer than the near plane. Those pixels lose only the surface's shading, never its volume.
- **Implicit entry:** with the camera inside a volume, the composite counts the camera as an entry face at distance 0 against the same background reference (`sky_dist`/`sky_dist_max` included), adding it to both the absorption and the volume weight. Every exit and re-entry face then cancels to the part of the ray inside the volume, for any layout (seabed, air pocket, water running off the loaded area into solid fog). The composite therefore shares the chunk pipeline layout: it reads the globals, the shadows, and the OIT targets (frame set bindings 5-7) through the pushed frame set.
- **Inside surfaces:** an exit face of the camera's own reflective medium (`insideSurfaceColor`) has coverage 1: it shows the scene beyond refracted by the material's `refraction_index` (Snell's window, with the sun as a lobe through it), and past the critical angle it mirrors the inside, where a miss sees the medium's scattered light. Coverage 1 hides the background, so the transparent pass fogs every surface by the camera's medium over `frag_len` itself; the composite fogs only the background, never both. Known gaps: a face past the first exit (glass above water seen through the window) is fogged over its whole distance, and transparent faces past the surface vanish from the window, which samples only the opaque scene. Every back face of the camera's material counts as its inside surface, so a separate body of the same material seen past an air pocket also gets coverage 1.
- **Light:** `eyeMediumLight` dims the sky's ambient and the sun by the medium above the camera (`EyeMedium.height`), and a run past the 64-block column counts as open water, not a ceiling, and the sun reaches it only through an open surface, along its refracted direction, with Henyey-Greenstein forward scattering. Caustics on a bed seen from inside use the camera's surface plane for every pixel (wrong for a second water body at another height) and the bed's own shadow sample.

## Matrix layout for GLSL push/params (CSM)

zm matrices are row-vector (`v · M`, translation in the last column of each row). Bit-casting `zm.data` into a GLSL `mat4` is fine for an origin-eye camera view, but a light/projection matrix with a non-origin eye gets a huge projective `w` and is silently wrong. Build light view-projection **directly in GLSL column-major layout** (`w == 1`):

```
flat[i*4+j] = M[i][j];   // column-major GLSL: M[c][r] = flat[c*4+r]
row0: (s.x/r, u.x/r, f.x/fnf, 0)
row1: (s.y/r, u.y/r, f.y/fnf, 0)
row2: (s.z/r, u.z/r, f.z/fnf, 0)
row3: (s·t/r, u·t/r, (f·t - near)/fnf, 1)
```

`s,u,f` = light basis, `r` = box half-extent, `fnf = far - near`, `t = view_pos - center`. Vulkan NDC depth is `[0,1]`, with no OpenGL `z * 0.5 + 0.5`. Verify with a CPU helper `out[i] = sum_j flat[j*4+i]·v[j]` against ground truth (the Csm tests do this). Prefer building these matrices by hand over zm's `lookAtRH`/`orthographicRH`.

The camera's right axis is `front × world up` everywhere (`core.computeViewProjection` and the sky's `assembleParams` must agree). `Game.max_pitch_degrees` keeps `front` off the vertical, so never swap the up axis near the poles: a swap freezes yaw there and splits the sky from the scene.

# Worldgen & Terrain

## Runevision erosion filter (Terrain.zig + libs/phacelle.zig + libs/erosion.zig)

- **Units (all normalized):** `p` into `erosionFilter` is the noise-grid base coordinate _divided_ by `erosion_scale`. Height input is raw `shaped` (≈[-1,1]). The base field takes the asymmetric envelope `|bounds| * scale`, but deltas must not (it doubles them at the shoreline): both deltas convert with symmetric `max(|min|, |max|) * scale` through `composeErodedHeight`, and amplitudes stay normalized so saved configs keep magnitude. Downhill slope is the negated central-difference gradient of `shaped` at ±one sample spacing.
- **Cell size is a locked ratio:** inside `phacelleNoise` the phase ramps at `cell_scale * TAU` per unit cell, and octave `freq` scales stripe frequency and cell grid together — no per-octave tuning. `cell_scale` is a unitless ratio on `erosion_scale`.
- **Load-bearing order:** each octave steers off the `gully` slope accumulated by the previous one (`State.apply`); `side *= -freq` is the chain rule for the caller's `p * freq` scaling plus the downhill sign flip, applied exactly once.
- **Mask chain:** `mask = powInv(mask, detail) * new_mask` with `powInv(x, p) = x^(1/p)` (`powInv(0)` latches closed, so flats stay uncarved). `smoothStart(t, smoothing)` must return a step for `smoothing <= 0`. Per-octave `new_mask` gates on the wave's slope (`|sin|`).
- **Steepness fade:** the first-octave mask seeds with `1 - (1 - steepness)^2`, so flat ground has exactly zero delta. `fade_slope` is the steepness of a fully open mask; `<= 0` disables the fade. Steepness comes from a wide-stencil average (`fadeSteepness`), or fine-noise flicker strobes the mask.
- **LOD consistency:** effective octaves = `max(1, erosion_octaves -| level)`; octaves stay absolute in world space. The level-1 vs box-filtered level-0 test tolerance is 40% of `filter_strength / (1 - gain) * gully_weight` plus 128 blocks.
- **Hashing:** the reference's `fract` cell jitter loses precision far from origin; `phacelle.zig` uses `fastnoise.hash2D`/`hash2DVec`, exact at ±100,000 blocks.
- **Cost (Debug, Xeon):** base `genTerrainHeight` ≈ 540 µs/chunk, with filter ≈ 6.4 ms/chunk; Phacelle's 16 cells × 4 octaves of transcendentals dominate. Done levers: polynomial `bellWeight`, LOD octave drop, `@Vector(16, f32)` cell loop.
- **Build stability:** gradient accumulators are zero-initialized and use `@mulAdd` so no build mode contracts them differently, and the seeded direction blends toward the assumed slope below the 1e-4 noise floor (`gradient_floor`), because fastnoise fills run `@setFloatMode(.optimized)`. Any FP reassociation in this pipeline changes the terrain; keep operation order when refactoring.

## JitteredGrid placement (Planet generator)

- `getStructure` only finds a structure from positions **at or below** it, and negative cells fail the in-range check silently. Shift the grid by a large positive constant so every used cell index is positive.
- Querying position = `cell` with `scale == box_size` lands on the cell origin, reducing the check to `jitter < scale` — the O(1) "which structure owns this cell" lookup.
- Clamp the structure position inside its cell (`clamp(jitter, radius, box_size - radius)`) so a whole sphere stays in its owning cell and is found from every side.

## Noise

- **`Noise.invert`** negates values at the entry points (`genNoise2D`/`genNoise3D`, `fillGridDispatch`), so every grid fill flips. Domain warp is a displacement, not a value: warp-only uses ignore the toggle, and never invert the warp instead. The field lives on the shared `Noise` struct, so every generator's noise group gets the checkbox; old configs parse via the declaration default.
- **`terrain_noise_balance`** crossfades in `shapedRow` (0 = continental only, 1 = mountain only) before `height_power`. It replaced an additive `(large + b*small)/(1+b)` blend, so an old value `b` maps to `b/(1+b)`. Surface detail, erosion, and caves apply at any balance.

# Config, Persistence, Plugins & UI

## Config compat

`std.zon.parse` only tolerates missing fields that carry a **declaration default**, so every `Params` field keeps one (`.default` is just `Params{}`) or old saved configs break. Superseded fields stay declared with `.skip = true` in `field_specs` (`erosion_strength`, `erosion_fade_altitude`). `loadConfig` returns `error.InvalidConfig` instead of falling back, so a broken config fails loudly without being overwritten. `Keymap.zon` follows the same rules: `Key.Action` is `FieldEnum(Key.Keymap)`, so an action is added, renamed, or reordered by editing a defaulted `Keymap` field.

## Clearing RocksDB chunk storage

Clear persisted chunks through the open database: a `WriteBatch` range tombstone per chunk column family, then flush both families. Stop background saves and finish the final save first; never remove the database directory while RocksDB owns it.

## Generator shared libraries

Generators are shared libraries loaded with `std.DynLib`. The exe embeds each built `.so` (`addAnonymousImport` + `@embedFile`) and writes it into `generators/` at startup.

- **C ABI:** `export`/`@export` need a machine calling convention and cannot take auto-layout structs by value (`Allocator`, `Io`, slices, error unions). Export one `extern struct` vtable of function pointers (`@export(&vtable, .{ .name = "..." })`); pointers cross as data and host and plugins share one compiler. Return nullable pointers (`?*T`, null = failure) instead of error unions.
- **Module scope:** a module's import scope is its root file's directory, so one shared root `src/generator_root.zig` is compiled once per generator, selected by a `generator_select` options module. Add a generator with a `.kind` arm in `build.zig`'s `GeneratorKind` plus an `@import` arm in `generator_root.zig`.
- **Config metadata:** `Spec` presentation fields (`label`, `description`) are borrowed from the loaded library, so keep it loaded while its config tree is used; keys, values, and choice entries are owned by the config allocator. Changing shared config-tree layouts bumps `generator_api.ApiVersion` (minor for additions, major for breaks) and rebuilds every plugin.

## dvui

- `dvui.Window.end` calls `backend.setCursor` and `backend.textInputRect` every frame (`manage_backend`); never call them from the main loop.
- Widget ids collide when one `@src()` line runs for several params: pass `.id_extra`. Derive config widget ids from the stable parameter path, not traversal order.
- `dvui.dropdown` and other `*T` choice widgets write the selection in place during the draw call, so capture `const previous = my_choice;` before drawing and compare against `previous`.

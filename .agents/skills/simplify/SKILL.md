---
name: simplify
description: Bring code to the best possible style while keeping all functionality - make it read simply and follow every AGENTS.md guideline (naming, comments, control flow, idioms, std usage, toolchain facts, footguns, test conventions), in one session without sub-agents. It changes how code reads, not what it does or how it is designed; design changes go to `redesign`. Invoke on the files you just wrote, or on a directory, with an optional time budget (e.g. `src/world 2h`); with a budget it MUST keep working until the budget is used up, and without a budget it runs until the target is guideline-clean. Use after writing code, and when asked to simplify, clean up, tidy, review style, or check code against the guidelines.
---

# Simplify

Bring code to the best possible style while preserving all functionality: easy to read, and compliant with every AGENTS.md guideline. The priority order is:

1. **Correctness** — never change observable behavior
2. **Guideline compliance** — every rule in AGENTS.md (principle 8)
3. **Readability** — simpler must mean easier to understand, not terser for its own sake
4. **Simplicity** — fewer branches, shallower nesting, smaller functions
5. **Performance** — do not sacrifice speed for style

**Style, not function.** The unit of work is how code reads inside the design it has: names, comments, control-flow shape, function size, idioms, std and builtin usage, and the form of tests. Changes to what the code does or how it is designed are out of scope: what state exists and who owns it, data structures, a `pub` signature that other files call, which types exist. When the cleanest style fix needs one of these, leave the code and list it as a `redesign` candidate in the report.

**No sub-agents.** Do all the work in this session: never spawn sub-agents, fan out to workers, or hand work to another session, including for the review pass. One reader who holds the whole target keeps one name per concept across files, and style findings are too small to repay a hand-off.

**Fix, do not report.** When a principle or a guideline applies, rewrite the code; never just note it. The only findings that go into the report unfixed are behavior-changing bugs (see below), `redesign` candidates, and items that need human judgment.

**Bugs found along the way.** Simplifying often exposes a bug, usually through a name that does not match its value. If the bug only affects diagnostic output that no program parses (benchmark printouts, log text, test messages), fix it in the same edit and flag it in the report. Any other bug changes observable behavior: leave the code as it is and report it with its location and evidence.

## Invocation

`simplify <files or dir> [time]`

- `<files or dir>` — the files just written, or a target directory. Every code file under it is in scope, not just Zig. With no target, use the files changed in `git status`.
- `[time]` — optional budget such as `45m`, `2h`, or `1h30m`. A budget in plain words ("for 10 minutes", "keep going for an hour") is the same budget.

**A time budget is STRICT.** It is a hard requirement, not an estimate, and it applies to every budget size, including short ones. As the first action, run `date +%s` and record the start and the deadline (start + budget). Use only `date` to measure time; never estimate elapsed time. Run `date +%s` again before each pass and before every report.

- **With a time budget, the run MUST last until the budget is used up.** Do not stop, report, or ask the user anything before the deadline. Nothing ends the run early: a review that finds nothing, deeper passes that find nothing, or a sense that the code is already good do not count.
  - Reserve the last ~10% of the budget (at least 10 minutes, or half of a budget under 20 minutes) for the final verification. Do not start a pass that the previous pass's duration says cannot finish before that reserve.
  - When the review finds nothing before the reserve, run deeper passes (see Deeper Passes), each with a new angle, until the reserve begins.
  - If the final verification finishes before the deadline, use the remaining time for another pass on the angle most likely to pay off, then run the final verification again. Repeat until the deadline.
  - Before writing the final report, run `date +%s` and confirm that the deadline has passed. If it has not, continue working. The report states the start time, the deadline, and the finish time.
- **Without a time budget:** run passes until the review finds nothing. A file that goes two consecutive passes with review findings you cannot fix without changing function or design is done; list its open findings in the report as `redesign` candidates or items for human judgment.
- **Large targets:** work file by file in `@import` order, so a file's callers are read after it. Keep one running list of names and their meanings for the whole target (principle 6).

## Signature boundary

A pass may change a private declaration freely. It changes a `pub` declaration only in two ways:

- **Renames** required by the AGENTS.md casing rules or principle 6, with every use updated in the same edit (grep the whole repo, including `build.zig` and `zig-pkg/`). A file rename updates every `@import` path the same way.
- **Deleting** a `pub` declaration that a whole-repo grep finds no use of outside its own file, when inlining it into its in-file users is simpler; report each deletion. A `pub` declaration with no users at all is a prune candidate, listed in the report and left in place.

Every other `pub` signature change (parameters, return type, splitting or merging functions that other files call) is a `redesign` candidate.

## Simplification Principles

Every change must preserve observable behavior.

### 1. Structural Hygiene

**Single Responsibility:** Split functions that do more than one thing. If a function's name or description contains conjunctions ("and", "or"), it is likely doing too much.

**Visual Chunking:** If a function requires visual dividers or heavy blank-line padding to separate different phases of internal logic, break it into smaller, private helper functions.

**Function Length:** If a function body cannot fit comfortably on one screen without scrolling (~60 lines), refactor it.

**Parameter Limits:** Group many related arguments of a private function into a dedicated context struct. Prefer `processUserData(context: UserContext)` over `processUserData(name: []const u8, age: u8, id: u32, is_active: bool)`. For a `pub` function, see Signature boundary.

### 2. Control Flow

**Guard Clauses and Flat Hierarchy:** Replace deeply nested conditionals with early returns and guard clauses. The primary "happy path" should run straight down the left side at the lowest possible indentation level.

### 3. State and Mutation

**Proximity of State:** Move variable declarations to the deepest scope where they are used, as close to their first usage as possible.

**Constants Over Magic Values:** Replace magic numbers and hardcoded string literals with named constants.

**Undefined Over Dummy Values:** When a value is always overwritten before any read, declare it `= undefined`, never a dummy zero or random filler. `undefined` signifies "no defined value" and lets safety-checked builds catch a missed write; a plausible placeholder hides that bug.

### 4. Preserve Load-Bearing Differences

Do not extract a shared helper just because two blocks look similar. When the difference is load-bearing for correctness, keeping them separate is the simpler, safer form; a parameterized helper that unifies them hides the invariant and can silently apply one site's rule to the other. In `Ui.zig`, `texturePackField` and `configTextString` both draw a text entry over a config string, but the pack field commits only a name that opens a real pack directory, while the other dupes every edit immediately. A shared helper would tempt a caller to drop the pack check and save a name the next startup must reject. Pattern: if two blocks differ by a condition required for correctness at one site, leave them apart rather than add a parameter.

### 5. Prefer the Language and the Standard Library

Hand-written code that duplicates a builtin or a std function is extra code to read and to trust. Before keeping a helper, loop, or per-axis expression, ask whether the language or std already does it, and grep the installed std for the operation (`grep -rn "pub fn " ~/.zvm/0.17.0/lib/std/<area>`).

- **Vector idioms:** per-component code on a `@Vector` (`v[0] ... v[1] ... v[2]`, `inline for (0..3)`) usually collapses to one vector expression plus `@reduce(.And/.Or/.Min/.Max/.Add, ...)`. Remember the IEEE rules when you fold checks: every comparison with NaN is false, so `@abs(x) < limit` already rejects NaN and infinity.
- **Std replacements:** replace hand-written code with a `std` function or type when one does the same job, for example a hand-rolled random generator with `std.Random`, or a hand-written search with `std.mem.find*`. More areas: searching and comparing (`std.mem.find*`, `eql`, `startsWith`), sorting (`std.sort`), formatting (`std.mem.print`, `allocator.print`), math (`std.math.clamp`, `cast`, `divCeil`), and local copies of std types. Check the signature in the installed toolchain (`~/.zvm/0.17.0/lib/std`) before using it, never from memory. Replace only when the std version has the same behavior on every input the code sees, including edge cases, error sets, and allocation. Keep the hand-written version when it is measurably faster on a hot path or carries a load-bearing difference (principle 4), and leave a one-line comment saying why. Swapping a container or allocator for a different one changes the data structure; that is a `redesign` candidate.

### 6. Names and Comments in ASD-STE100

Apply the `asd-ste100` skill (`.agents/skills/asd-ste100/SKILL.md`) to every identifier and comment the pass touches; use strict mode for doc comments, log strings, and error messages, and STE-flavored mode for other comments.

- **One word, one meaning:** one concept gets one name across the target. Rename synonyms (`chunk_pos`/`chunk_coord`/`cpos` for the same thing) to the single clearest name. Names stay inside the AGENTS.md casing rules.
- **Names say what the thing is:** no vague nouns (`data`, `info`, `handle`, `manager`) where a specific noun exists, and no abbreviations a reader must decode.
- **Comments:** active voice, simple tenses, short sentences, no hedges or marketing words. Delete comments that restate the code; keep and sharpen the ones that give the reason. A comment is one or two plain sentences; a paragraph means the code is too complex. No decorative characters, separators, banners, or ASCII art.
- **Comments must be true:** a short, plain comment can still be wrong. Check every comment and doc comment against the code it describes and against its real consumer: a stated reason the code never acts on, a performance or memory claim the code contradicts, or a range or contract the code does not implement is a finding to fix, not a cosmetic nit. For example, a comment that justifies skipping `.air` above `if (block == .null) continue;` names a distinction the code never makes.
- **Doc comments:** every `pub` declaration gets a `///` doc comment in strict STE, unless its name already says everything.
- **Moved code gets a real name:** a helper that moves from an inline struct to file scope loses its context, so `next`/`unit`/`run` become names that say what they produce (`nextRandom`, `randomUnit`).
- Run `.agents/skills/simplify/scripts/lint-comments.sh <files>` for a mechanical first pass. It lints only comment text, with real file line numbers; running `ste-lint.py` on a source file lints the code and reports every `;` as a violation.

### 7. Tests Stay Independent

Tests are in scope, but a simpler test must not be a weaker test. A differential or property test is only worth something because its reference ("oracle") is computed independently of the code under test. Never replace a test's own check with a call to the function it tests, even when the two look identical; that turns the test into a tautology. Incidental test data may change freely: switching a test's random generator to `std.Random` changes which cases run but keeps the coverage, so it is fine. Coverage itself may not shrink — keep every case class (edge cases, degenerate inputs, failure paths).

### 8. Follow Every AGENTS.md Guideline

Read the project's `AGENTS.md` completely and make the target comply with every rule that applies to it. Walk it section by section so nothing is skipped:

- **Naming, Style & Code Quality:** casing table, acronyms, comments, structure and control flow, state and mutation, idioms (captures over indexing, `std.enums` containers, annotated array literals).
- **Zig Toolchain:** the 0.17 API changes, `std.Io`, pointer safety, and every footgun.
- **Project patterns** for the systems the target touches: concurrency, Vulkan and rendering, worldgen and terrain, config, persistence, plugins, and UI. Read these to keep each invariant intact while restyling, not to change the design they record.
- **Writing tests:** every file has a `refAllDecls` test, each fallible allocation path that must survive OOM has one `checkAllAllocationFailures` test, and tolerances follow the stated rules.

A guideline fix may raise the token count (a missing `refAllDecls` test, a required doc comment, an assert that makes a contract explicit). List those edits separately in the report; they are exempt from the token rule.

## Measuring Complexity

`zig fmt --check --complexity <files or dirs>` prints `tokens=N nodes=M` (AST nodes) per file plus a total, on stderr as `info:` lines, without modifying files (plain `zig fmt --complexity` also reformats in place). Counts are per file and ignore formatting and line wrapping, so they cannot be gamed by joining lines. Net token count is the size metric; node count is informational.

- Record every target file's token count before the first pass.
- A pass must not raise the target's net token count. Style fixes often keep it level (a guard clause, a capture instead of an index), and that passes; a pass that removes duplication or a hand-written std copy should lower it. If a pass raises the count, revert or redo its edits.
- Renames and comment rewrites never change token counts, because an identifier is one token and comments are not tokens.
- Guideline fixes (principle 8) are measured apart. Subtract their tokens before applying the rule, and list them in the report.
- Lower counts are not the goal: readability and the load-bearing-differences rule win over a smaller number.

## Pass Loop

### Step 1: Survey

Read every file in the target completely, then read `.agents/skills/simplify/references/patterns.md` and the project's `AGENTS.md`. Grep the callers of each `pub` declaration across the repo, so renames and deletions follow the Signature boundary. Then write the **survey checklist**: one line for every principle, every pattern-catalog entry, and every AGENTS.md section, each marked either with the locations where it applies or with `n/a: <reason>`. No entry may be skipped, and "not applicable" needs a reason a reader can check. Earlier runs read the catalog and then applied a handful of entries from memory; the checklist exists to stop that. Walk library code *and* every test, benchmark, and test helper; test and benchmark code is where earlier runs left the most behind. Later passes update the checklist instead of rewriting it.

### Step 2: Apply

1. **Apply the largest safe wins first.** Skip any change whose equivalence you cannot argue.
2. **Argue equivalence for every change.** Name the inputs where the old and new code could differ — NaN and infinity, integer overflow, rounding, empty inputs, error sets, allocation and failure paths, iteration order — and say why they agree. If they differ, do not make the change. Floats are the exception: reordered, reassociated, or fused float math that differs by a few ULPs or loses a little precision counts as equivalent, unless the code documents an exactness requirement. For numeric code, back the argument with a scratch differential test against the old version (see the catalog's verification habits).
3. **Names and comments.** Comments do not count as tokens, so the token metric never rewards this step; that is why it is a separate step rather than something to fit in. After the code edits, run `.agents/skills/simplify/scripts/lint-comments.sh <files>` and fix every finding in the touched comments (rewrite, split, or delete the comment), then check identifiers against principle 6. Re-run the lint until the remaining findings are ones you can justify (for example a quoted identifier the linter misreads).
4. **Self-check cheaply.** Run `zig fmt --check --ast-check --complexity <files>`; it catches syntax errors and unused variables and reports the new token counts without a full build.

Use precise, targeted edits with the edit tool.

### Step 3: Format and Build

Run `zig fmt .`, then `zig build`. If the build fails, fix the errors (or revert the offending edits) and rebuild. Tests wait for the final verification.

### Step 4: Review

Re-read every file the pass changed from top to bottom as a hostile reviewer who did not write it. Argue that the code can read more simply or still breaks a guideline: check each changed region against the principles, every pattern-catalog entry, and every AGENTS.md section; check that every comment is true to the code; and re-check every checklist entry marked `n/a` or left open, asking whether its reason holds. Write the findings as a table:

| File | Line or function | Principle violated | Suggested change |
|------|-----------------|--------------------|-------------------|

Findings that stay within style go into the next pass. Findings that need a function or design change go to the report as `redesign` candidates. A review with no findings ends the loop (or starts a deeper pass when budget remains).

### Step 5: Continue or Finish

Check the clock and the review result against the Invocation rules, then start the next pass or move to Final Verification.

## Deeper Passes

Time budget only, after a review finds nothing. Take the next unused angle and cycle when the list runs out: one name per concept across every file of the target; every comment checked against the code from scratch; the std and builtin sweep from principle 5 redone; duplication across files; helpers and wrappers that no longer earn their keep; captures, `std.enums` containers, and annotated literals in every loop and table; guard clauses and nesting depth in the longest functions; tests and benchmarks read with the full catalog; the target's highest-token functions. Then run a review as usual.

## Final Verification

Run the `verify-change` skill gates:

- `zig fmt .`
- `zig build`
- the test gate, once (filtered tests for touched areas; full suite where the environment supports it)
- ReleaseFast tests and benchmarks only when a change touched a known ReleaseFast-only footgun (AGENTS.md Footguns) or reshaped a hot loop; compare benchmarks against the code before the first pass and revert any change that makes a case more than ~5% slower
- the play test only when a user-visible path changed
- `zig fmt --check --complexity <dir>`, compared against the counts recorded before the first pass

Report:

- the start time, the finish time, and, when a budget was given, the deadline (the finish time must be at or after it)
- the number of passes run and the deeper-pass angles used
- the token totals before → after, overall and per file
- the guideline fixes made with their token cost, and any guideline findings left open with the reason
- the comment-lint finding counts before → after
- bugs found (fixed or reported, per the bug rule), `pub` deletions, and prune candidates
- `redesign` candidates: each function or design change a style fix needed, with its location

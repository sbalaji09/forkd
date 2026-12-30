# M13: work trees

Goal: split one task across a tree of sandboxes, run an agent in each leaf, and merge the results back up level by level, with the tests run after every merge, so a conflict or regression shows up at the level where it appeared. README's "Work trees (planned, M13)" section promises this, and also "search instead of split" (race repeated as a beam search).

forkd is not an agent framework (README, Non-goals). It never decides how to split a task. The split comes from the user, as a file of subtasks, or from an agent command whose output forkd reads. forkd provides the tree of sandboxes, the agent and test runs, the merges and the report.

## Why now

`race` (M7) already runs one agent command in N sandboxes, tests each in a fresh VM with `--protect`, applies timeouts, writes logs and ranks. A work tree is the same machinery pointed at N different subtasks instead of one task N times, plus one thing forkd can't do today: merge siblings back into their parent. Today `merge` applies a patch (LIMITS, diff/merge): it refuses edits within 3 lines of each other even when they don't overlap, and two siblings that both changed the parent's files after one is merged refuse each other. Merging siblings into a parent needs a real three-way merge.

## Design

1. **Three-way merge, in `forkd merge` itself.** Merging sandbox C into its target T (its parent sandbox, or the repo for a created sandbox) is a three-way merge whose base is the snapshot C started from, which C's `meta` already records (`snapshot=`). `diff` already snapshots each side into a throwaway git repo (`git add -A` + `write-tree`, `.gitignore` respected); merge does the same for base, T and C, makes a commit of each (base the parent of the other two), and runs `git merge-tree --write-tree` on them. That is git's own merge over the whole tree, so it handles what a per-file `git merge-file` loop would have to rebuild: edits to the same file that don't overlap, adds on both sides, modify against delete, renames. Prototyped 2026-12-16 with git 2.50.1 (Apple Git-155, what Xcode's tools ship): edits two lines apart combined, and add/add and modify/delete came back as named conflicts. The result is applied to T as the diff from T's tree to the merged tree, so nothing T changed since is touched.
   - **On a conflict, by default nothing changes**: `merge` lists each conflicting path and why (content, add/add, modify/delete), and exits 1, as it does now.
   - **`--markers`** applies the merge anyway, with git's conflict markers in the conflicting files (labelled with the two sandbox names), and exits 1. It is for a sandbox where a person or an agent will resolve them; it is refused when the target is the user's repo, so a half-merged state never lands in the repo by accident.
   - **Merging into the user's repo is careful about what's already there.** Uncommitted edits and ignored files (`.env`, `node_modules`) in the repo survive: the repo's side of the merge is its files as they are, and only the diff from that to the merged tree is applied. After computing the merge, forkd snapshots the repo again and refuses if anything changed since the first snapshot, rather than overwrite it. Every applied change is saved as `~/.forkd/merges/<time>-<sandbox>.patch`, and `merge` prints the command that reverses it (`git apply -R`). `merge` checks for git 2.38 or later (the first with `merge-tree --write-tree`) and says so if it's older.
   - This replaces the patch path entirely; there is no flag for the old behaviour. It closes four LIMITS items: not a true three-way merge, no conflict resolution, "already merged" detected by reversing the patch (merging twice is now naturally a no-op: T already has C's changes, so the merge result is T), and edits near each other refused.
2. **`forkd tree`**, one new command, with race's flags:
   ```
   forkd tree <base> --tasks FILE --agent "<command>" --test "<command>" [--resolve "<command>"]
              [--setup CMD] [--name N] [--jobs N] [--test-jobs N] [--agent-timeout S] [--test-timeout S]
              [--allow-host H]... [--secret NAME[=host]]... [--protect PATH]...
   ```
   - `--expect-passes N` (2026-12-30) requires that count from runs of `--test`; a line's own `| test:` command is judged by its exit status, since its count differs.
   - **The tasks file** has one subtask per line; two spaces of indentation make a line a child of the line above it. Blank lines and lines starting with `#` are ignored. `--tasks -` reads it from standard input, which is how the split comes from an agent: `forkd run planner -- sh -c 'claude -p "split this into subtasks, one per line"' | forkd tree my-app --tasks - ...`. The planner runs in a sandbox like any agent; forkd only reads its lines. Example:
     ```
     # text helpers
     slugify: implement src/slug.js so test/slug.test.js passes
     words: implement src/words.js so test/words.test.js passes
     money: implement src/money.js so test/money.test.js passes
     ```
     A line with children is a group: it runs no agent of its own; its children are merged into it and the test runs there. A line without children is a leaf: it runs the agent.
   - **Sandboxes**: the root is `<name>` (`tree` by default), created from the base, where `--setup` runs once. Each node with children is forked into one sandbox per child, named by path: `tree-1`, `tree-2`, `tree-2-1`. Each is an ordinary forked sandbox (`parent=`, `snapshot=`), so `diff`, `merge`, `list` and `rm` work on any node by hand.
   - **Task text is untrusted** (with `--tasks -` it comes from an agent). It reaches commands only through the `FORKD_TASK` environment variable, never inside the `sh -c` string or any other command forkd builds.
   - **Leaves** run `sh -c "<agent>"` with `FORKD_TASK` set to the line's text and `FORKD_TASK_PATH` to its path (`2-1`), then the test, exactly as a racer does: the VM is stopped and the test runs on a throwaway copy of a grade sandbox made from the starting snapshot, the diff and the `--protect` paths as they were (M7-RACE.md). A leaf's test result is reported but doesn't gate: a leaf did only part of the work, and the whole test suite may fail until its siblings are merged in.
   - **Merging up**: when all of a group's children are done, their grade sandboxes are merged into it one by one in file order with the three-way merge, then the test runs on a copy of a grade sandbox of the group. A group passes when every merge was clean and its test passed; then its own parent can merge it. The root is a group too: when it passes, `forkd merge <name>.grade` applies the whole result to the base, in one command.
   - **When a level fails** (a conflict, or the test failing after the merges), without `--resolve`, that group stops: it isn't merged upward, and nothing above it can pass. Siblings elsewhere in the tree keep going, since their work is independent and may be wanted. The report names the group, the conflicting paths or the test log, and the commands to look (`forkd diff`, the logs under `race/`).
   - **With `--resolve "<command>"`**, a failing group gets one more step: the merges are redone with `--markers`, the resolve command runs in the group with `FORKD_RESOLVE=conflict` or `FORKD_RESOLVE=test` and `FORKD_TASK` set to the group's line (the root's is empty), then the test runs again on a new grade sandbox. If it passes and no conflict markers remain in the merged files, the group passes; otherwise it stops as above. One attempt, no loop: a loop is a policy, and policies belong to the agent command.
   - **Concurrency**: all leaves are queued at once, at most `--jobs` agents and `--test-jobs` tests running (race's defaults); a group merges as soon as its last child finishes. Timeouts, logs (`sandboxes/<node>/race/agent.log`, `test.log`, and `merge.log` for groups) and the `--secret` and `--allow-host` handling are race's.
   - **Output**: one line per event, as race prints, then the tree with each node's state (leaf: agent exit, test, diff size; group: merges, test), and the next command: `forkd merge <name>.grade` when the root passed, or where it stopped. Exit 0 when the root passed, 1 when not, 2 on a usage error. Every sandbox is kept until the user removes it.
3. **Conflicts: stop and report by default, an agent only if asked.** A conflict between siblings usually means the split was wrong (two subtasks needed the same file), and the cheapest fix is often a better split, which only the user or the planner can make. Handing every conflict to an agent by default would spend money silently and could hide that. `--resolve` is there for splits where conflicts are expected (both siblings adding to an index file).
4. **Beam search is not in M13.** It's `race` repeated from the best few results, and it needs two things this milestone doesn't: `race` starting from a sandbox instead of a base, and a ranking finer than pass/fail (with pass/fail alone, a beam of passing results has nothing to choose between). The race trial on 2026-12-16 also found that with enough turns a single Haiku agent passes tasks a race at a tight budget splits on, so a beam's value is unmeasured. Next step after M13: `race --from <sandbox>` (small), then measure whether rounds of it beat one race of the same total spend before building a `--rounds` loop.
5. **MCP: left out**, for race's reason: a tree runs for minutes and MCP calls are synchronous.

## Done when (each is a test that fails before the change)

`tests/merge/run.sh` (new, no VM needed for most checks) and `tests/tree/run.sh` (fake agents, no model, like `tests/race`):

- Edits two lines apart in the same file, one in the parent after the fork and one in the child, merge cleanly (refused today).
- Edits to the same line conflict: nothing changes, the path is listed with "content", exit 1. Add/add and modify/delete conflicts are listed as such.
- Merging the same sandbox twice reports it already merged, even after the parent edited the same file in between (a conflict today).
- `merge --markers` into a sandbox writes the conflict markers labelled with both sandbox names and exits 1; into a repo it is refused.
- A three-level tree (root, two groups, three leaves) whose fake agents each fix one module: every group's test runs after its merges, the root passes, and `forkd merge tree` applies all three fixes to the base.
- Two sibling leaves that edit the same line: their group stops with the conflict named, its parent never runs its test, and the sibling group elsewhere still finishes.
- A leaf that breaks a test its group needs: the group's test fails and the tree stops there, with the group named.
- `--resolve` with a fake resolver that keeps one side: the conflicting group passes and the root passes. With a resolver that leaves markers: the group stops.
- A task line holding `$(touch /tmp/x)`, backticks, quotes and a backslash sequence runs nothing, and the agent's `FORKD_TASK` holds it byte for byte.
- Merging into a repo keeps uncommitted edits in files the sandbox didn't touch, uncommitted edits in a file it did touch that merge cleanly, and ignored files (`.env`, `node_modules`); it refuses if the repo changes between the snapshot and the write; it saves the applied patch and `git apply -R` with it restores the repo.
- A resolver that deletes the failing test doesn't pass the group (`--protect` is restored before the test after the resolver).
- `--tasks -` reads the tasks from standard input; a malformed file (indentation that skips a level, more than 64 leaves or 8 levels) is a usage error before any sandbox is made.
- Existing suites stay green: `make race-test`, `create-test`, `keep-test`, `mcp-test`, `escape-test`, `image-test`, `deps-test`.
- A real tree: a small repo split into 2–3 subtasks along module boundaries, where at least two subtasks touch a shared file (an index or package.json), Claude Code with Haiku 5.5, `--secret ANTHROPIC_API_KEY`, merged up with the test at each level; and the same whole task given to one agent at the same total budget. Pass or fail, wall time, cost and conflicts reported for both, under $3 for the two together.

## Order

1. Three-way `merge`, with `--markers`. Test: `tests/merge/run.sh`; `race-test` still passes (it merges a racer into the base).
2. Move race's per-sandbox step (agent, stop the VM, restore `--protect`, test, logs) into one function that both commands call, with no change to race's behaviour. Test: `race-test` unchanged.
3. `forkd tree` with a tasks file: the sandbox tree, leaves, merging up, the test at each level, stop and report. Test: the tree, conflict and failing-group checks.
4. `--resolve`. Test: the two resolver checks.
5. `--tasks -` and the usage errors. Test: stdin and malformed files.
6. Docs: README Work trees section (built, with the example), Quickstart line, Roadmap, LIMITS (diff/merge items closed, new `tree` section).
7. The real tree with Haiku 5.5, then README with the result, or why it didn't work.

## Risks

- **Splits that share files conflict.** The most common shared files (package.json, an index that re-exports modules, a changelog) are exactly what parallel subtasks each touch. That's the case for `--resolve`, and the report should make it obvious; it's also why splits along module boundaries are the documented advice.
- **The test at a group sees a partial program.** If siblings' changes only work together with a sibling elsewhere in the tree, the lower group's test fails even though the split is fine. The user picks the tree shape; the report says which level failed so the fix is a better grouping.
- **The merged tree comes from git, not the files.** Both sides are read through `git add -A`, so ignored files are never merged (same as today) and git's own rules for renames and binary files apply. Binary files that both sides changed are a conflict, never markers.
- **Merge cost grows with the tree.** Each merge hashes three trees; a tree of 64 leaves over a large repo pays that ~70 times. The persistent object store in LIMITS is the fix if it matters; measure first.
- **Secrets and spending.** Every leaf and resolver gets its own placeholder through `fork`, as racers do. Spend is N agents plus resolvers, bounded only by the agent command's own flags, as in race.
- **Depth and width.** At most 64 leaves (as race) and 8 levels; both checked before any sandbox exists.

## Status: built (2026-12-16)

Steps 1 to 5 are built and tested: `tests/merge/run.sh` (22 checks, 13 failed before step 1) and `tests/tree/run.sh` (28 checks). Steps 3 to 5 landed in one commit: `--resolve` and `--tasks -` are a few lines each inside the same group step.

What differed from the plan:

- **A failing group test doesn't always stop the tree.** One `--test` runs at every level, so a group usually fails while subtasks elsewhere in the tree aren't merged in yet. A group stops on its test only when every child passed its own test: then the merge itself broke something, which is the regression to catch at that level. When a child was already failing, the failure isn't new, and the group goes on up for the levels above (finally the root) to decide. Conflicts always stop the group. `--resolve` runs on a conflict, on a failure the merge caused, and on a failing root.
- **With `--setup`, the root's diff starts after the setup.** The setup runs in the root, which is then checkpointed as `<name>-setup` and that checkpoint becomes the root's starting snapshot, so `forkd merge <root>.grade` never carries what setup changed (race does the same with its racers).
- **Task text on the terminal** has control characters shown as `?`, so a task line can't send escape sequences to the user's terminal.

## Per-node tests (2026-12-18)

With one `--test` for the whole tree, a group's test failed whenever other groups weren't merged yet, so in practice only the root gated, and the promise above (a regression shows up at the level where it appeared) didn't hold. A task line can now end in `| test: <command>`:

```
first group | test: node --test test/a.test.js test/b.test.js
  fix a | test: node --test test/a.test.js
  fix b
```

- The last `| test:` in a line splits it; the task text (all an agent sees in `FORKD_TASK`) is what's before it, the node's test what's after. A `| test:` with nothing on either side is a usage error.
- A node without its own test uses `--test`; the root has no line, so it always does.
- A group whose own test fails stops, as this plan first said, whatever its children did. `--resolve` gets its one attempt there, and a failure after it stops the group too. A group on `--test` keeps the rule above.
- A leaf with its own test is judged by it, which also decides whether its group counts it as passing.
- The test text is untrusted like the task text. It reaches the VM only as the argument of `sh -c` in the test's `forkd run`, exactly where `--test` goes, and is shown on the terminal with control characters replaced.

Tests: `tests/tree/run.sh` (a group whose own test passes where the whole suite fails, and goes on up; a group whose own test fails stops though a child was already failing; the test text reaching the guest's `sh -c` byte for byte with nothing in it run on the Mac; an empty test as a usage error).

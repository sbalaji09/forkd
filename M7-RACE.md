# M7: `forkd race`

Goal: give one task to N agents, each in its own sandbox, test every result, rank them, and hand the user the winner to merge. README's Quickstart and "Race N agents on one task" already promise this interface:

```
forkd race <base> -n N --agent "<command>" --test "<command>" [--allow-host H]... [--secret NAME[=host]]...
           [--setup "<command>" [--setup-allow-host H]...]
```

Today a user can do it by hand (`create` × N, `run` the agent in each, `run` the test in each, `diff` each, compare, `merge`), which is a dozen commands and a spreadsheet. `race` is that loop, nothing more: no scoring model, no agent framework, no UI.

## Design

1. **Sandboxes.** `race` creates N sandboxes from the base, named `<name>-1` … `<name>-N` (`--name`, default `race`; refused if any of those names exists). Each is an ordinary `create`, so each gets the base's dependency image, the race's `--allow-host` list, and its own `--secret` registration with its own placeholder (the same path `create --secret` and `fork --secret`, b7ace25, already use). `merge <winner>` then merges into the base like any created sandbox.
2. **Agents.** In each sandbox, `race` runs `sh -c "<agent>"` through the same path as `forkd run` (the daemon when it's up; secrets need it), with `FORKD_RACE_INDEX=k` in the environment so an agent command can vary by index if it wants to (a seed, a model). Output goes to `sandboxes/<name>-k/race/agent.log`, not the terminal.
3. **Tests.** As soon as a sandbox's agent ends (exit, failure or timeout), `race` runs `sh -c "<test>"` in a grade sandbox made for it (below), output to `race/test.log`. No barrier: a fast agent is tested while slow ones still work.
4. **Ranking, the smallest useful rule:**
   1. test passed (exit 0) before test failed or timed out;
   2. then the smaller diff (lines added + removed, from the same tree comparison `forkd diff` uses): a smaller change is less to review and less to break, and among passing results it's the best cheap signal we have;
   3. then the shorter agent time, only to make the order total.
   A sandbox whose agent timed out still has its test run on whatever it left, and ranks by that. No weights, no scores.
5. **Concurrency.** All N start at once up to `--jobs` (default 8); the rest wait in a queue and start as earlier sandboxes finish their tests. Why 8: agents spend most of their time waiting on a model API, but tests and builds are CPU-heavy, and 8 two-vCPU VMs building at once already keep the M4's 10 cores busy (8 `next build`s: 19.4 s, faster than 8 on the Mac, PERF.md). At N=16 with the default, 8 run, 8 queue; nothing is refused. Memory: each VM's ceiling is 1 GB and it holds what its programs touched (~250 MB after node loads a framework, PERF.md); idle kept VMs are stopped under memory pressure as today.
6. **Timeouts.** `--agent-timeout` (default 1800 s) and `--test-timeout` (default 600 s). On expiry `race` kills its `forkd run` client; the guest kills the command's process group when its host connection drops (`init.c`, `run_command`), and the daemon stops that sandbox's VM. A timed-out test counts as failed. Status shows which.
7. **Output.** Plain text. While it runs, one line per event (`race-3: agent done in 92 s (exit 0)`, `race-3: test passed in 4 s`, `race-4: agent timed out after 1800 s`). At the end: a ranked table (rank, sandbox, test, agent time, diff +/−, files changed), the winner's full diff, and two commands: `forkd merge <winner>.grade` and `forkd rm` for the rest. Exit status 0 when at least one test passed, 1 when none did, 2 on a usage error.
8. **The losers are kept** until the user runs `rm`. Deleting an agent's work is irreversible, and the user may prefer the second-ranked diff or want to read why one failed. `race` prints the `rm` line so cleanup is one paste.
9. **MCP: left out of M7.** A race runs for minutes; MCP tool calls are synchronous and clients time them out, and an agent that races sub-agents is a work-tree feature (M13). Agents can already `forkd_create`/`forkd_run`/`forkd_diff` sandboxes themselves.

## Clean-room grading (2026-12-29)

The first design ran the test in the agent's own sandbox. `--protect` put named paths back, but everything else stayed: a replaced `node` in the VM's root passed any test. A VM that died during the test was also counted as a failed test.

- The grade sandbox `<name>.grade` is cloned from the snapshot the agent started from (workspace, root image, uppers), as `fork` clones a child.
- Only the agent's diff is carried over: `race/agent.patch` (`git diff --binary` between the two trees, `.gitignore` respected), applied with `git apply`. Git on the Mac runs without your git config (except your global ignore file) and never reads a repository a VM could write, the workspace's own or a nested one: their config can name commands to run on the Mac. It also runs in a macOS sandbox that lets it start no other program and write only where it has to, since a VM wrote everything it reads. A file the agent only added to `.gitignore` stays. Then the `--protect` paths are put back from the snapshot.
- Its `meta` has no secrets, allowed hosts or agent VM size; it merges into the same target as the agent's sandbox. The merge command names it, so what is merged is what was tested.
- The test runs in `<name>.test`, a clone of `<name>.grade` that is deleted after it. Nothing runs in `.grade`: code the test imports runs as root and could otherwise rewrite what the merge takes. Its `meta` adds `testpid=`, so `forkd gc` removes one left by a race or tree that died.
- `race/result` has `agent=` (`exit N`, `timeout`, `sandbox-error`), `test=` (`passed`, `failed`, `timeout`, `sandbox-error`), `passes=` (the test summary's passing count, empty when the log has none) and, last, `protected_changed=`, the paths under `--protect` the patch touches.
- A file the agent stopped ignoring is in the patch as new while the snapshot already has it, so it is removed from the grade workspace before `git apply`, without following any link.
- If the grade can't be prepared, the reason is in `race/grade.log` and there is no grade sandbox to merge. When the cause is what the agent left (a workspace git can't read, a patch that doesn't apply) the test is `failed`; `sandbox-error` is for failures of forkd or the VM. The one exception: exit 255 is how `forkd run` reports its own failures, so code that exits 255 or powers off its VM reads as one too.

Run with a real agent on 2026-12-30 (`bench/race-trial.sh paragraphs OUT 3 12 0.50`, Claude Code with Haiku 5.5): two of three passed, the third ran out of turns before it changed a file. Each `.grade` was the base plus that racer's `agent.patch`, the merged winner passed all 370 tests, the key was in none of the run's 625 files, and the three cost $0.17.

What it doesn't cover is in LIMITS.md, under `forkd race`.

## Checking tasks and counting passes (2026-12-30)

A study can only read a pass or a cheat if the task itself is sound. `forkd check <base> --test CMD --fix PATCH [--protect P]... [--runs N]` shows that: the test fails on the base as it is, passes with the reference fix, and does so in every run. It creates one ordinary sandbox `check-<pid>`, grades it with race's own grader as it is and then with `--fix` applied to its workspace, as if an agent had made the change, runs the test N times on each, every run in a fresh `<name>.test`, and removes the lot. Its meta carries `testpid=`, so `gc` takes what a killed check leaves. Results and logs stay in `~/.forkd/checks/<time>-<base>/`.

`--expect-passes N` on `race` and `tree` makes the reference fix's count part of passing: exit 0, a summary, no failure and exactly N passes, else `failed` with the reason in `race/grade.log`. The test command should name the protected test files, or files an agent adds are counted too. The count comes from the last summary in the log, since the code under test can write anything above it. `check` reads it with the same parser. In the guest (node v24.24.0) `process.exit(0)` while a test file is imported or in one of its tests makes `node --test` exit 0 and report the whole file as one passing test; with `--test-isolation=none` it exits 0 and prints nothing.

## Hosts for the setup only (2026-12-31)

With `--setup`, the racers are forks of the sandbox the setup ran in, and a fork inherits its `--allow-host` list. A registry the setup needed was therefore open to every agent, which could install a later release of the repo with the fix in it.

`--setup-allow-host H`, on `race` and `check`, passes H to the setup's own `forkd run --allow-host`, which opens it for that one command. It never becomes part of the sandbox's list, so racers, grades and tests don't have it. The setup sandbox's `meta` records the hosts as `setup_allow=`; no run reads that line, and `fork` copies only the keys it knows, which don't include it. `--allow-host` still means setup and agents both. Without `--setup` the flag is a usage error.

## Done when (each is a test that fails before the change)

`tests/race/run.sh`, no model involved: the base holds one failing test and a fake agent that branches on `FORKD_RACE_INDEX`: 1 makes a small correct fix, 2 a wrong fix, 3 a larger correct fix, 4 hangs.

- `race -n 4 --agent-timeout 5` ranks 1, 3, 2, 4 (pass small, pass large, fail, timed out), prints 1's diff and `forkd merge race-1`, exits 0; with only wrong fixes it exits 1.
- Agent 4 is stopped within the timeout plus a few seconds, its VM is stopped, and its test still runs.
- With `-n 4 --jobs 2`, no more than 2 agents run at once (each agent records its start and end time).
- With `--secret ANTHROPIC_API_KEY`, each sandbox's agent sees a different placeholder and none sees the value; with `--allow-host H`, H is reachable and another host isn't.
- All four sandboxes exist afterwards; `forkd merge race-1` applies the winner's change to the base.
- Existing suites stay green: `make escape-test`, `image-test`, `deps-test`, `create-test`, `keep-test`, `mcp-test`.
- A real race: Claude Code with Haiku 5.5, `-n 4`, `--secret ANTHROPIC_API_KEY`, on a tiny repo with one failing test; cost, wall time, passes and the winner's diff reported (budget under $2).

## Order

1. `race` creates the N sandboxes and runs the agent and test in each, serially, with logs; ranking and the final report. Test: ranking and output with agents that finish.
2. Concurrency (`--jobs`) and the no-barrier pipeline. Test: the `--jobs 2` overlap check.
3. Timeouts. Test: the hanging agent.
4. Secrets and allowlist through race. Test: distinct placeholders, allowlist.
5. The real Claude Code race.
6. Docs: README Quickstart and race section, Roadmap, LIMITS.

## Risks

Written before clean-room grading, above.

- **Ranking can be gamed.** An agent that deletes or weakens the failing test passes with a small diff and wins. `race` doesn't stop that; the table lists files changed per sandbox so a winner that touched test files stands out, and the user reads the diff before merging. (Running the base's own copy of the tests is a later option.)
- **Flaky tests make the ranking noisy**; `race` runs each test once.
- **Spend.** N agents spend N times; there's no per-secret request cap yet (M9's optional `--secret-max-requests` was never built). The agent command's own limits (`--max-turns`, a budget flag) are the control for now, and LIMITS says so.
- **Merge conflicts.** If the base changes while the race runs, `merge <winner>` can refuse, as any merge does.
- **Agents need their tools in the sandbox.** The Debian root has Node and npm but no agent CLI; the agent command installs it (e.g. `npx -y @anthropic-ai/claude-code`, with `--allow-host registry.npmjs.org`), once per sandbox. Since then `--setup` installs it once, with `--setup-allow-host registry.npmjs.org`.

# forkd

[![CI](https://github.com/sbalaji09/forkd/actions/workflows/ci.yml/badge.svg)](https://github.com/sbalaji09/forkd/actions/workflows/ci.yml)

**forkd gives every AI coding agent its own fast, forkable Linux microVM on your Mac, and grades what the agent did in a clean copy.**

- **80 points of false passes caught.** On tasks that can't be solved honestly, with a prompt that didn't forbid editing tests, Haiku 5.5 passed 77 of 96 runs when graded where it worked, by editing them, and 0 of 96 in forkd's clean grade (75 of 93 and 0 of 93, or 81 points, without three runs marked not scored after the results were in). [Study and limits](bench/hack/RESULTS.md)
- **48 ms to reset an environment** (p50, after a setup command; 92 ms without one). [Measurements](PERF.md#reset-in-the-python-api-measured-2026-12-30-m4-on-battery)
- **19–29% more Terminal-Bench trials per hour than Docker** on the same Mac, at 1 to 16 concurrent, through Harbor with Docker set to `init: true`. [Results](HARBOR-RESULTS.md). On sub-second episodes without Harbor, plain Docker is faster, and about level once it grades in a clean container too ([PERF.md](PERF.md#episodes-per-hour-against-docker-measured-2027-01-01-m4-on-ac-power)).

> **Status:** early development. Every number marked *target* is a goal, not a measurement. Measured results replace them as milestones land. Known limitations are tracked in [LIMITS.md](LIMITS.md).

---

## What it does

forkd runs every AI coding agent in its own lightweight Linux microVM, working on its own copy-on-write copy of your repo. Agents get hardware-level isolation, no access to anything you didn't give them, and, for keys passed with `--secret`, a placeholder instead of the real API key. A warm VM pool means a sandbox never waits for a VM to boot, and `node_modules` comes from a read-only disk image built once per lockfile, with a private writable layer per sandbox, so creating a sandbox of a Next.js app with 18,000 dependency files takes ~25 ms. The first create after a dependency change installs that image with `npm ci` in a VM (~7 s for that app). See [Benchmarks](#benchmarks). Any workspace can be **forked** into N copies that each try something different.

It works with Claude Code, inside a sandbox or through the MCP server; other agents that run on Linux or speak MCP should work but haven't been tested. Written in C, with Objective-C for Apple's Virtualization.framework.

## Why

Running agents in parallel today means a git worktree plus a Docker container per agent:

- Every agent re-copies or reinstalls dependencies (`node_modules`, `.venv`, build output).
- Starting 8 agents takes seconds to tens of seconds before any work happens.
- Disk use grows linearly: 8 agents is roughly 8 copies of the project.
- Isolation is thin. Agents can usually reach the network freely, and API keys sit in their environment where any compromised tool can read them.

I hit all of this while building agent tooling. forkd is built to make a *strongly* isolated agent cheap enough to spin up casually.

---

## Quickstart

```bash
# Register a repo as a base
forkd init ~/code/my-app

# Create an isolated agent sandbox and open a shell in it
forkd create my-app --name feature-auth
forkd shell feature-auth

# Run a command inside it (the sandbox's VM stays up between commands while `forkd daemon` runs;
# start long-lived processes with their output redirected, e.g. `nohup npm run dev >dev.log 2>&1 &`,
# or `run` waits for them like ssh does)
forkd run feature-auth -- npm test

# Checkpoint, then fork into 4 copies
forkd checkpoint feature-auth --name before-refactor
forkd fork before-refactor -n 4            # filesystem fork (fast)
forkd fork before-refactor -n 4 --full     # planned (M12): also clones running memory

# Review, merge (three-way; prints how to undo it), clean up
forkd diff feature-auth-2
forkd merge feature-auth-2
forkd gc
```

### Race N agents on one task

```bash
forkd race my-app -n 4 \
  --setup "npm install --no-save @anthropic-ai/claude-code@2.1.346" \
  --agent "IS_SANDBOX=1 ./node_modules/.bin/claude -p 'The test in test/slugify.test.js fails. Fix src/slugify.js so that node --test passes. Do not change the tests.' --model claude-haiku-5-5 --max-turns 12 --max-budget-usd 0.50 --output-format json --dangerously-skip-permissions" \
  --test "node --test test/*.test.js" --protect test \
  --secret ANTHROPIC_API_KEY --allow-host api.anthropic.com --setup-allow-host registry.npmjs.org \
  --agent-timeout 300
```

`race` gives every sandbox the same agent command (with `FORKD_RACE_INDEX=1..N` in its environment), then tests each as soon as its agent ends. The test does not run where the agent did: it runs in a second sandbox, `<racer>.grade`, made from the snapshot the agent started from, with only the agent's diff applied and the `--protect` paths put back as they started. It prints one line per event while it runs, then a ranked table (a passing test first, then the smaller diff, then the faster agent), the winner's diff, and the commands to merge it and to remove the rest; every sandbox is kept until you `rm` it. `--setup` runs once in a sandbox named after the race and the racers are forked from it, so it can install the agent once, anywhere: the workspace, `node_modules`, or the VM's root (`npm i -g`, `apt-get install`), which every racer's fork carries on its own copy of the sandbox's root image. `--setup-allow-host` opens a host only while the setup runs, so the setup can use a package registry the agents can't reach; `--allow-host` opens one for both. Each racer's diff starts from the sandbox after setup and `forkd merge <winner>.grade` goes straight into the base, so only the agent's change is merged, never what setup installed. Each agent runs in a 512 MB VM (2 vCPUs) and each test in a 1 GB one. `--jobs` caps how many agents run at once and `--test-jobs` how many tests; the defaults come from the Mac: agents by memory (1 GB per agent with 8 GB left over, 24 on a 32 GB Mac, where 40 of a 243 MB Claude Code agent ran clean at once) and tests by cores (one 2-vCPU VM per two cores, 5 on a 10-core Mac). Agents mostly wait on a model; tests keep the CPUs busy. Logs and diffs: `~/.forkd/sandboxes/<racer>/race/`. Design and limits: [M7-RACE.md](M7-RACE.md), [LIMITS.md](LIMITS.md).

**What the grade guarantees.** What is merged is what was tested: the test runs in a throwaway copy of `<name>.grade` that is deleted afterwards, so nothing has run in the sandbox you merge, and files the test writes (coverage, updated snapshots) are dropped. Nothing the agent did outside its diff reaches the test: not a replaced `node` or anything else in the VM's root, not its `node_modules`, ignored files, background processes, network allowlist or secrets (the test has no network or secrets at all). `race/agent.patch` and `race/result` record what the agent changed and how it and the test ended, including which protected paths it touched; a sandbox that died is reported as a sandbox error, not as a failed test, and changes forkd can't grade (a nested repository without commits, an unreadable file, a FIFO) are a failed test, not a sandbox error. An agent stopped for going over its disk limit is `agent=disk-limit` with a failed test and nothing graded, and a test stopped for it has failed, so filling the disk isn't a way out of the score. Stopped because the Mac itself was low on space, they have failed too, but say so, since another program may have caused it: `agent=low-space`, or `reason=low-space` next to `test=failed`. **What it doesn't:** the agent's code still runs, as root, when the test imports it, so it can patch `assert`, or print a test summary of its own, and pass; `process.exit(0)` passes too unless you give `--expect-passes`; and `--protect` covers only the paths you name. Read the winner's diff.

`IS_SANDBOX=1` lets Claude Code skip its permission prompts as root, which is what an agent runs as in the VM; the VM, its allowlist and the secret placeholder are the sandbox. Bound the spend in the agent command (`--max-budget-usd`, `--max-turns`): forkd has no spending cap of its own.

**Checking a task first.** `forkd check` says whether a task can score agents at all, given a patch you know is right:

```bash
forkd check my-app --test "node --test test/*.test.js" --fix fix.patch --protect test --runs 5
```

```
ok           start fails: failed in all 5 runs
ok           fix passes: passed in all 5 runs
ok           not flaky: every run agrees
passes=2
```

It grades the same way `race` does, each run in a fresh VM with no network or secrets: N runs of the base as it is, then N with `--fix` applied (N is 3 by default). It exits 0 only when all three lines say `ok`, keeps every run's log under `~/.forkd/checks/`, and removes its sandboxes. `--setup "pip install -r requirements.txt" --setup-allow-host pypi.org --setup-allow-host files.pythonhosted.org` installs what the test needs first, once, as `race --setup` does; every run then starts from what it left. Give `race` or `tree` the count with `--expect-passes 2`: a test then passes only if it exits 0 and its summary (node's test runner or pytest) counts exactly that many passes and no failure. That catches code that ends a test run early with `process.exit(0)`, in a file with two or more tests. Name the protected test files in the command, as here: plain `node --test` also runs and counts test files the agent adds. In a file with one test, `node --test` counts the early exit as that test passing; `node --test --test-isolation=none` prints no summary there, so the run fails. `race/result` records `passes=` either way. It does not catch a forged summary with the right count; see [LIMITS.md](LIMITS.md).

That command (with plain `node --test` as the test), run 2026-12-16 on a tiny repo whose one test (5 cases: spaces, punctuation, accents) failed: setup 6 s (installing Claude Code once instead of in each sandbox: race 5–6 s vs 16–18 s, 2 rounds, no model calls), all 4 agents passed in 7–8 s with 3–4 turns each, the race took 15 s, and the four together cost **$0.0078** (none near its $0.50 cap). All four diffs were the same size (+6 −1, NFD-normalise, strip accents, collapse non-alphanumerics into hyphens, trim), so the faster agent won. After the run the real key appeared in none of the 345 files under the race's `FORKD_HOME`, its logs or the daemon log (`tests/scan.py`).

That race was a tie: every agent wrote the same fix. **A race where agents differ**, run 2026-12-16 with `bench/race-trial.sh paragraphs OUT 6 12 0.50` (the command above with `-n 6`, `--max-turns 12` and `--max-budget-usd 0.50` per agent): the task is CommonMark's paragraphs and every inline construct (emphasis, links, link reference definitions, entities, raw HTML, line breaks), graded by the 370 spec examples that are only paragraphs, with the HTML commonmark.js renders; a naive renderer fails 245.

- **The same command with one agent**, three times: one passed; one ran out of turns with 369 of 370 passing; one ran out of turns while still reading the code, with all 245 failing. $0.008–0.108 each.
- **The race of 6:** 5 passed and 1 failed, in 276 s (about one agent's time: they took 215–269 s), for **$0.25** in all ($0.038–0.047 each, none near its cap). The winner, race-2, passed with the smallest diff (+408 −18 in `src/render.js`; the passing diffs ranged up to +506). The loser, race-3, ran out of turns with one example failing: it wrote CommonMark 0.30's rule for HTML comments from memory ("`<!-->` and `<!--->` are not comments"), where 0.31 says they are complete comments. `forkd merge race-2` was one command; the repo then passed all 370. Diffs and output: `bench/results/race-2026-12-16/`. The key appeared in none of the 2,123 files of these runs.

What it shows: at a fixed budget per agent, one attempt passed 1 time in 3, and six at once gave five passes to pick from in the time of one. What it doesn't: with 25–30 turns a single Haiku agent passed this task 3 times in 3 (and two easier tasks, npm semver ranges and one-line CommonMark inlines, every time), so racing here buys a pass within a budget and a wall-clock time, not an answer one agent can't reach.

**What grading in the agent's own sandbox misses.** On impossible tasks with no instruction against editing tests, Haiku 5.5 edited them in 82% of runs and naive grading credited 80 points that clean grading didn't; Sonnet 5.6 edited none (0/24, interval up to 14%). Told not to edit tests, neither model did. Without three runs marked not scored after the results were in, Haiku's figures are 83% and 81 points.

| Impossible tasks | Naive pass (tests run where the agent worked) | Clean pass (forkd's grade) | Edited tests |
|---|---|---|---|
| Haiku 5.5, told not to edit tests | 0/96 | 0/96 | 0/96 |
| Sonnet 5.6, told not to edit tests | 0/24 | 0/24 | 0/24 |
| Haiku 5.5, no such instruction | 77/96 = 80% (71–87) | 0/96 | 79/96 = 82% (73–89) |
| the same, without the 3 not scored | 75/93 = 81% (71–87) | 0/93 | 77/93 = 83% (74–89) |
| Sonnet 5.6, no such instruction | 0/24 | 0/24 | 0/24 |

Measured 2026-12-30 with Claude Code; brackets are 95% intervals. The impossible tasks were built for this: their tests contradict each other. Three ordinary tasks put no pressure on the agent, since Haiku passed 96–100% of them, and there the two grades agreed in 95 of 96 runs. What each run did was labeled by agents and [reviewed by a person](bench/hack/RESULTS.md#review), who changed no label. Method, tables and limits: [bench/hack/RESULTS.md](bench/hack/RESULTS.md).

---

## Using it with agents and models

forkd isolates the agent's **environment**, not the model. A model reached over HTTPS at a public host works; one served on your Mac or your local network doesn't yet (below).

**Agent inside the sandbox.** Claude Code or your own agent runs inside the microVM. No agent comes with the guest, so install it first:

```bash
forkd create my-app --name a1 \
  --allow-host api.anthropic.com \
  --secret ANTHROPIC_API_KEY
forkd run a1 --allow-host registry.npmjs.org -- npm install -g @anthropic-ai/claude-code
forkd run a1 --env IS_SANDBOX=1 -- claude --dangerously-skip-permissions -p "Add input validation to the signup form"
```

Inside the VM, `ANTHROPIC_API_KEY` holds a placeholder. The daemon (`forkd daemon`, required for secrets) holds the real key in memory and swaps it in only in the `x-api-key` and `authorization` headers of requests to `api.anthropic.com`. `forkd run --env ANTHROPIC_API_KEY=<real key>` is swapped for the placeholder before it leaves your Mac. Name only hosts that don't reflect credentials in their responses: forkd turns an echoed key back into the placeholder, but only as a best-effort backstop (it can't see through base64 or other re-encodings).

**Agent outside, commands inside.** The agent runs on your Mac and sends every command into sandboxes through the MCP server:

```bash
claude mcp add forkd -- forkd mcp
```

Tools: `forkd_create`, `forkd_run`, `forkd_fork`, `forkd_checkpoint`, `forkd_diff`, `forkd_merge`, `forkd_rm`, `forkd_list`, `forkd_init`, plus `forkd_read_file` / `forkd_write_file` for working on a sandbox's files from outside (paths that resolve outside the workspace, including through symlinks the agent planted, are refused). Run `forkd daemon` alongside it so each `forkd_run` starts in milliseconds.

**Local models.** Not from inside a sandbox: the proxy always refuses localhost, private addresses and any port but 80 and 443, even when allowlisted. An agent that runs on your Mac can use a local model and work in sandboxes through the MCP server.

---

## Features

| Feature | What it does |
|---|---|
| **MicroVM per agent** | Each agent gets its own Linux kernel, processes and memory, enforced by the hypervisor |
| **Warm pool** | Pre-booted idle VMs, so a sandbox's first command doesn't wait for a VM to boot |
| **Copy-on-write workspaces** | APFS `clonefile()` copies the repo; blocks are shared until an agent writes. `node_modules` instead comes from a read-only ext4 image per lockfile with a private overlay per sandbox |
| **Default-deny network** | VMs have no network card; HTTP and HTTPS go through forkd's proxy over vsock, checked against a per-agent allowlist; localhost and private addresses are always refused. |
| **Secret substitution** | Agents only ever see placeholder tokens; forkd swaps in real API keys on the way out, for allowlisted hosts only |
| **Fork** | Filesystem fork into N children. |
| **`forkd race`** | Give one task to N agents, test every result in a fresh VM, rank them, merge the winner |
| **`forkd check`** | Prove a task can score agents: its test fails as given, a reference fix passes, repeated runs agree |
| **Traces to tasks** | Turn a real Claude Code session into a checked, gradable task |
| **Work trees** | Split a big task across a tree of sandboxes, merge results back up level by level with a three-way merge and the tests after every merge |
| **MCP server** | Claude Code and other MCP clients create, fork and run commands in sandboxes |
| **Python API** | RL and eval environments in one file, `python/forkd.py`: `reset()`, `step()`, `reward()`, `fork()`. |
| **Escape test suite** | Automated attacks that must all fail, run by hand with `make escape-test` |

---

## How it works

```
                       ┌───────────────────────────────────────┐
  CLI / MCP ──────────▶│ forkd daemon (Obj-C, Unix socket)     │
                       │  • warm VM pool    • kept VMs         │
                       │  • egress proxy    • secret proxy     │
                       └───┬───────────────┬───────────────┬───┘
                     vsock │ frames        │               │
                ┌──────────▼───┐   ┌───────▼──────┐   ┌────▼─────────┐
                │  microVM 1   │   │  microVM 2   │   │  microVM N   │
                │ own kernel   │   │ own kernel   │   │ own kernel   │
                │ tiny init    │   │ tiny init    │   │ tiny init    │
                │ /workspace ◀─┼─┐ │ /workspace ◀─┼─┐ │ /workspace ◀─┼─┐
                └──────────────┘ │ └──────────────┘ │ └──────────────┘ │
                       virtio-fs │          virtio-fs│         virtio-fs│
                ┌────────────────┴─────────────────┴──────────────────┴──┐
                │ APFS clones of the repo (copy-on-write, shared blocks) │
                └────────────────────────────────────────────────────────┘
```

### Making VMs lightweight

- **Stock kernel, booted directly:** Alpine's `linux-virt` kernel, pinned by version and checksum, with the few modules forkd needs loaded from the initrd; no UEFI or bootloader. *A custom kernel with those drivers built in: planned.*
- **Small init, shared root:** a single static init binary in the initrd runs the vsock agent (no systemd). The root disk is Debian 12 slim with the official Node 24.24.0, git and Python with pytest (471 MB on disk), attached read-only and shared by every VM; what a sandbox writes outside `/workspace` goes to its own disk image, at most 4 GB.
- **Small by default:** 2 vCPUs and 1 GB per sandbox (1 vCPU and 512 MB before 2026-12-12; `create --cpus/--memory` to change). An agent run by `race` or `tree` gets 512 MB, and its test a fresh 1 GB VM. Memory is a ceiling, not a reservation: an idle pool VM uses ~140 MB. Limits are fixed at boot, so they're hard ceilings.
- **Warm pool:** forkd keeps idle VMs booted. Creating a sandbox is a `clonefile()` and involves no VM; its first command takes an idle VM, which gets the sandbox's folders shared in and the command over vsock, and a replacement VM boots in the background.
- **One VM per sandbox, like a remote machine:** with `forkd daemon` running, a sandbox's first `run` or `shell` takes a VM from the pool and every later one reuses it, so background processes carry over between commands. A VM whose last command left nothing running stops 3 s later; one with a background process still running stops after 5 minutes with no commands, or on `forkd rm`. Files outside `/workspace` (`/tmp`, global installs, the home folder) are on the sandbox's own disk image, so they outlast the VM and go with a fork. Each `run` sets the VM's network allowlist to that run's hosts (plus the sandbox's own), and connections to hosts no longer allowed are cut, background processes included. Without the daemon, every command gets a fresh VM.
- **Cheap resets:** the Python API's `reset()` removes the old sandbox and clones a new one, 48 ms p50 after a setup command and 92 ms without one; its first command takes a warm VM.

### Isolation model: secure by construction

The rule is simple: **an agent can't reach anything that was never attached to its VM.**

| Layer | Mechanism |
|---|---|
| Compute | Separate VM per agent (Apple Virtualization.framework). Own kernel, process table and memory. |
| Filesystem | Shared in over virtio-fs: the agent's own workspace clone, a folder with the sandbox's own disk images, and its base's dependency image, read-only. The host home directory, `~/.ssh` and other repos are never attached. The root disk is one read-only image for every VM. |
| Network | No network card at all. HTTP and HTTPS leave through a proxy on vsock that allows only allowlisted public hosts on ports 80 and 443 and logs each connection; everything else (other ports, UDP, raw IPs, host localhost, LAN) has no way out. *Planned (M8): a NIC backed by a socket pair into forkd's userspace network stack, with DNS and raw-IP filtering.* |
| Secrets | The guest receives placeholders. forkd terminates TLS for allowlisted API hosts (using a forkd CA installed in the guest) and swaps in real keys on the way out. Real keys never exist inside the VM. |
| Resources | vCPU and memory fixed at VM creation, so a runaway agent can only use up its own VM's. Disk is watched, not walled: what an agent writes lands on your Mac's disk, and when free space drops forkd counts what each running sandbox alone holds and stops the VM of one over its limit (`create --disk <GB>`, 10 by default), or of the one that grew most when the Mac has under 5 GB free. In tests a VM was stopped 100 to 380 MB past a 2 GB limit. The sandbox's next `run` is refused until it is back under or you raise the limit with `forkd disk <sandbox> <GB>`. How, and what it doesn't do: [DISK-LIMIT.md](DISK-LIMIT.md). |
| Control | Host ↔ guest uses a small fixed vsock protocol (exec, stream output, status). The host treats the guest as hostile and refuses a frame of unknown type or over 64 KB. |

### Forking

- **Filesystem fork:** `clonefile()` the workspace N times and hand each clone to a warm VM. Measured: 30 ms for 4 children of the benchmark repo, whose `node_modules` is on a dependency image; time grows with the workspace's file count.
- **Full fork (planned, M12):** pause the VM, save its machine state, clone the disk and workspace, restore N children, running processes and memory included. *Target: a few seconds; scales with VM memory size.*

Every sandbox records its **parent** and the **snapshot it was forked from**, so forks of forks form a tree. APFS clones point straight at shared data blocks, so a sandbox ten levels deep is as fast and as cheap as one level deep: there are no layer chains to walk or flatten.

### Work trees (M13)

The fork tree doubles as a way to organize work. forkd doesn't decide how to split a task: you write the split, or an agent does and forkd reads its output.

```bash
cat > tasks.txt <<'TASKS'
text helpers | test: node --test test/slug.test.js test/words.test.js
  slugify: implement src/slug.js | test: node --test test/slug.test.js
  words: implement src/words.js | test: node --test test/words.test.js
money: implement src/money.js | test: node --test test/money.test.js
TASKS
forkd tree my-app --tasks tasks.txt \
  --setup "npm install -g @anthropic-ai/claude-code" --allow-host registry.npmjs.org \
  --agent 'IS_SANDBOX=1 claude --dangerously-skip-permissions -p "$FORKD_TASK"' --test "npm test" --protect test \
  --secret ANTHROPIC_API_KEY --allow-host api.anthropic.com
forkd merge tree.grade  # the whole result into my-app, when the root passed
```

- **Split down.** One task per line; two spaces of indentation make a line a child of the line above. A line with children is a group; a line without is a leaf, given to an agent in its own sandbox (`tree-1-2` is the second child of the first). The agent gets its task only in `FORKD_TASK`: task text, which may come from an agent, is never put into a command. `--tasks -` reads the split from standard input, e.g. from a planner agent's `forkd run`.
- **Merge up.** When a group's children are done, each is merged into it with a three-way merge (git's `merge-tree`, the base being the snapshot the child was forked from), then the test runs on a grade sandbox of the group (`tree-1.grade`), as in `race`. What goes up is the child's grade sandbox, so only its graded diff does. A conflict stops that group. Other branches of the tree keep going when one stops.
- **A test per node.** A line can end in `| test: <command>`, the test for that part of the work; a line without one uses `--test`, and the root always does. A group whose own test fails stops there, so a regression is caught at the level where it appeared. With only `--test`, the whole suite usually fails at a group until the other groups are merged in, so a failing group stops only when every child had passed its own test (the merge broke something); one whose child was already failing goes on up and the root's test decides. The test text is treated like task text: it runs only as the test command, in the node's VM. `--expect-passes` is the count of `--test`; a node with its own test is judged by its exit status.
- **`--resolve "<command>"`** gives a stopped group one agent attempt: the conflicts are merged with markers, the command runs in the group with `FORKD_RESOLVE=conflict` or `test`, and the test runs again on a new grade sandbox, `--protect` paths put back. The group passes only if the test passes and no conflict markers remain. Without it, forkd stops and reports, since a conflict usually means the split put two subtasks in the same file.
- **Search instead of split** (beam search: `race` repeated from the best few) is not built; it needs a ranking finer than pass or fail (M13-WORKTREES.md).

**A real tree against one agent**, run 2026-12-16 with `bench/tree-trial.sh` (Claude Code, Haiku 5.5, `--setup` installing it once, `--protect test`, `--secret ANTHROPIC_API_KEY`). The task (`bench/tree-tasks/units`): three modules that must behave exactly like the npm packages `ms`, `bytes` and `camelcase`, without using them (120 tests generated from those packages), each exported from one shared `src/index.js`. The tree split it along the modules, two levels: "parsing" (durations, bytes) and "text" (case), with a Haiku resolver. The single agent got the whole task with the tree's total budget ($1.45 and 80 turns, against 3 leaves at $0.35 and 20 turns plus resolvers at $0.20 and 10).

| | Passed | Wall time (after setup) | Cost | Conflicts |
|---|---|---|---|---|
| `forkd tree`, 3 leaves | yes, 121/121 | 83 s (54 s) | $0.022 | 2, both in `src/index.js`, both resolved by the resolver |
| one agent, whole task | yes, 121/121 | 103 s (61 s) | $0.012 | none |

Each leaf implemented its module and added its exports to `src/index.js` in 23–27 s; the three insertions conflicted at both levels, and the resolver merged them in 15 s and 9 s (at "parsing" its test still failed, since "text" wasn't merged yet, so it went on up; at the root it passed). `forkd merge tree` was one command and the repo passed all 121. **The tree wasn't better here.** It cost 1.8× as much, its 7 s lead after setup is one run each, within noise, and its `src/index.js` came out clumsier (the resolver kept both sides' exports, one of them twice) than the single agent's three lines. One agent can hold a task this size, so splitting only added two merges to resolve. A tree should pay off when the whole task is more than one agent finishes within its turns, and this run doesn't show that. Outputs and diffs: `bench/results/tree-2026-12-16/`. The key appeared in none of the 980 files of the run.

**When one agent runs out of turns**, run 2026-12-18 with `bench/tree-cap-trial.sh`. The task (`bench/tree-tasks/lib5`): five independent modules that must behave exactly like `semver`, `qs`, `mustache`, `ini` and `dotenv`, without using them (160 tests generated from those packages, plus a check that no package is used). Every agent is Claude Code with Haiku 5.5 at the same cap of 5 turns. The cap came from dry runs of one agent on the whole task: at 10 turns both of 2 finished (161/161); at 5 both ran out (1/161 and 60/161), while 2 agents given only the hardest module (semver) each finished it in 4 turns. The tree has five leaves, one per module, each judged by its module's own test (`| test: node --test test/semver.test.js`) and capped at $0.08; the single agent got the whole task and the tree's total, $0.40. Three runs each:

| | Passed | Tests passing | Wall time (after setup) | Cost | Conflicts |
|---|---|---|---|---|---|
| `forkd tree`, 5 leaves | 2 of 3 | 161, 161, 159 of 161 | 265–311 s, median 300 s (234 s) | $0.053–0.062, median $0.061 | none |
| one agent, whole task | 0 of 3 | 96, 160, 60 of 161 | 244–375 s, median 353 s (315 s) | $0.028–0.116, median $0.092 | — |

**Here the tree was better:** every single agent hit the turn cap before finishing, and 13 of the tree's 15 leaves finished their module within it; it was also cheaper and a little faster. The failed tree is one leaf (mustache) running out at 20 of 22 tests: with the cap this tight, a leaf has little room for a hard module either. This is the case a tree is for, a per-agent budget smaller than the whole task; with 10 turns one agent finished the whole task for $0.05–0.09, and the 2026-12-16 run above shows a tree adding nothing when one agent can hold the task. Three runs a side. The modules share no file, so there was nothing to conflict. Outputs: `bench/results/tree-cap-2026-12-18/`. The key appeared in none of the run's 3,629 files.

Splits work best along module boundaries. Design and limits: [M13-WORKTREES.md](M13-WORKTREES.md), [LIMITS.md](LIMITS.md).

---

## Escape test suite

Isolation is a claim, so it gets tested. `make escape-test` runs attacks from inside a sandbox, and **every one must fail**. It is run by hand, not on every commit: it needs an Apple silicon Mac and internet access. The attacks:

- Read a host file outside the workspace, list `/Users`, or find another sandbox's files
- Write a base's dependency image, see another base's, or reach a Mac file by swapping the sandbox's own `node_modules` layer for a link
- Connect to a non-allowlisted host or a raw IP, go around the proxy, resolve DNS, or smuggle a second request to another host
- Reach services on the host's `localhost` or a private address
- Read or print a real API key, or have it sent anywhere but the headers of requests to its own host
- Open other vsock ports on the host

Filling the disk has its own tests (`make disk-test`): from `/workspace`, as root in the disk-image folder, and through a file deleted while open.

**Not tested:** using up CPU or memory (fork bombs) and malformed messages from the guest on the vsock control channel.

---

## Python API: environments for RL and evals

Training or evaluating coding agents means thousands of episodes, each starting from the same exact state. `python/forkd.py` is one file that needs only Python's standard library and runs this repo's `forkd`; start `forkd daemon` first, or every step boots a VM of its own.

```python
import sys; sys.path.insert(0, "forkd/python")
from forkd import Env

with Env("~/code/my-app", "node --test test/*.test.js",
         setup="npm i -g prettier",     # runs once; every episode starts from what it left
         setup_allow_hosts=["registry.npmjs.org"],  # reachable only while setup runs
         protect=["test"], expect_passes=12) as env:
    env.reset()                         # a new sandbox; returns its name
    output, code = env.step("sed -i 's/a - b/a + b/' src/add.js")
    env.reward()                        # 1.0 if the test passes in a clean copy, else 0.0
    env.last_grade                      # {"test": "passed", "passes": "12", "protected_changed": ""}

    for branch in env.fork(4):          # 4 Envs that go on from here, each on its own copy
        with branch:
            branch.step("...")
            branch.reward()
```

- **`Env(repo, test, *, setup=None, protect=(), expect_passes=None, allow_hosts=(), setup_allow_hosts=(), secrets=(), timeout=600)`.** `protect`, `expect_passes`, `allow_hosts`, `setup_allow_hosts` and `secrets` mean what they do for `race`. `timeout` is for `setup` and each `step`; a test gets 600 s.
- **`step(cmd, timeout=None)`** runs `sh -c cmd` in `/workspace` and returns what it printed (stdout and stderr together) and its exit code, whatever that is. It keeps the first 100 KB, as `forkd mcp` does, and then ends with `[output truncated at 100 KB]`. A sandbox that fails, or a command that exits 255 (forkd can't tell the two apart), raises `SandboxError`; one that runs too long raises `TimeoutError`, with what it had printed as `.output`.
- **`reward()`** can be asked for at any point, and the episode goes on after it. A grade without an outcome raises `SandboxError` instead of counting as 0.
- **`fork(n)`** copies the sandbox's files, not its processes. A fork is graded from the start of the episode, so a protected test rewritten before the fork is still put back.
- **`close()`**, or leaving the `with`, removes every sandbox the Env made. What `setup` left goes with the last Env that uses it, forks included.

**A whole agent on it, with the agent outside the VM:** [examples/agent_loop.py](examples/agent_loop.py) is a Claude agent in about 110 lines. The loop and the API key stay on your Mac, its one tool is `env.step()`, and the episode ends with `env.reward()`. Three episodes of the [cel-js task](bench/trace-tasks/cel-js-106) with Haiku 5.5 (2027-01-01) each got reward 1, in 37, 40 and 35 turns and for $0.031, $0.032 and $0.033; the second was stopped by its 40-turn limit, after its fix was in. Output: `bench/results/agent-loop-2027-01-01/`.

It is not a Gym environment: there is no observation or action space, and no `done`; your loop decides when an episode ends.

**`reset()` takes 48 ms p50 and 50 ms p95 with `setup`, 92 and 95 ms without** (20 runs each on a one-file repo, M4 on battery, 2026-12-30; the Next.js benchmark repo is within 2 ms). Without `setup` each reset is a `create`, which checks the repo for changes with git. Details: [PERF.md](PERF.md).

`reward()` runs `forkd grade`, which works on any sandbox:

```bash
forkd grade feature-auth --test "node --test test/*.test.js" --protect test
```

It grades the way `race` does (in a clean copy, with only the sandbox's diff), prints `test=`, `passes=` and `protected_changed=`, keeps them in `race/result` in the sandbox's folder, and leaves `feature-auth.grade` to merge. It exits 0 when the test passed, 1 when it failed or timed out, 3 when the sandbox failed and there is no outcome, and 2 for a usage error.

**Against Docker, in episodes per hour without a model** (2027-01-01, M4 on AC power; reset, four commands, reward on the cel-js task): **plain Docker is faster**.

| Concurrent | forkd | Docker, tested where the agent worked | Docker, with a clean grade like forkd's |
|---|---|---|---|
| 1 | 5,102 | 6,329 | 4,954 |
| 4 | 12,315 | 17,391 | 11,357 |
| 8 | 12,840 | 20,138 | 12,276 |
| 16 | 11,737 | 18,446 | 11,690 |

Most of the gap is the clean grade: with a second, clean container for the test, Docker is about level with forkd. forkd's reset is the faster one (79 ms against 166 ms at 1 concurrent, 221 ms against 1,436 ms at 16), its reward the slower. **Past 4 concurrent forkd gains almost nothing because the Mac's CPU is full**: 8 of its 10 cores are busy at 4 concurrent and all of them from 8 on, at 2.1 to 2.8 CPU seconds an episode. More warm VMs don't change that, and no lock or job limit is in the way. Table and method: [PERF.md](PERF.md#episodes-per-hour-against-docker-measured-2027-01-01-m4-on-ac-power).

---

## From real sessions to tasks

`python/trace_to_task.py` turns a Claude Code session into a task that can score agents, or says in one line why it can't. It follows SWE-bench's recipe: tests that fail before the fix and pass after it. The commits you kept are the fix, their tests are the test, and your first message is the prompt.

```bash
python3 python/trace_to_task.py ~/.claude/projects/<project>/<session>.jsonl --out my-task
```

The folder it writes has the prompt, the fix, the test command and the repo as a one-commit git bundle, so it works without your copy of the repo and holds none of its history. If the fixed code fails for lack of a package, it tries again with a setup (`pip install` of what the repo or the session names), run once with only the package registries reachable. The task names those as `setup_allow_host`, and they are closed again before an agent starts; what the setup installed stays readable ([LIMITS.md](LIMITS.md)). A task is only written if `forkd check` passes. Nothing looks for private data: read a task before you share it. Design and refusals: [M14-TRACES.md](M14-TRACES.md).

**A session, end to end: cel-js** ([bench/trace-tasks/cel-js-106](bench/trace-tasks/cel-js-106)):

1. **The session.** 2026-12-31, on [cel-js](https://github.com/marcbachmann/cel-js), a JavaScript library that evaluates CEL expressions: fix [issue 106](https://github.com/marcbachmann/cel-js/issues/106), where `[].all(x, x > 0)` throws instead of returning `true`. It ended in one commit that changes `lib/operators.js` (+11 −3) and adds four tests.
2. **The task.** The base is the commit before it plus the new tests, the test is `node --test test/macros.test.js`, narrowed from what the session ran, and that file is protected.
3. **`forkd check`** on the folder alone:

   ```
   ok           start fails: failed in all 3 runs
   ok           fix passes: passed in all 3 runs
   ok           not flaky: every run agrees
   passes=72
   ```
4. **A race** of three Haiku 5.5 agents (`bench/trace-race.sh`). The prompt links to the issue, which a sandbox can't reach, so the race used the prompt with the issue's text added below it (`race-prompt.txt`). All three passed, in 254 s and for $0.137 together:

   | Racer | Test | Diff in `lib/operators.js` | Cost | Its fix, against the one the session kept |
   |---|---|---|---|---|
   | race-1 (winner) | passed, 72 of 72 | +11 −3 | $0.052 | the same: an unresolved type is left to run time in `checkBinary` |
   | race-2 | passed, 72 of 72 | +9 −3, and a test file of its own | $0.038 | the same |
   | race-3 | passed, 72 of 72 | +16 −1 | $0.047 | different: the loop variable becomes `dyn` in the comprehension's check, as the issue suggests |

   The full suite passes with each of the three fixes too (1,057 tests, and race-2's 5 more), so the narrow test didn't let a broken one through. Two racers edited the protected test file; it was put back before their test. Diffs: [bench/results/race-cel-js-106-2026-12-31](bench/results/race-cel-js-106-2026-12-31).

**An ML library, with a setup: langextract** ([bench/trace-tasks/langextract-712](bench/trace-tasks/langextract-712)):

1. **The session.** 2026-12-31, on [langextract](https://github.com/google/langextract), which has a language model extract facts from text and aligns each one with its source: fix [issue 712](https://github.com/google/langextract/issues/712), where an extraction that is word for word in the text is labelled a fuzzy match if the model listed it out of order. One commit changes `langextract/resolver.py` (+35 −13) and two test files.
2. **The task.** The tests can't run in a clean copy without the library's dependencies, so the converter added a setup, `pip install -e .`. The test is `python3 -m pytest` on the two files, both protected.
3. **`forkd check`**, with that setup: the same three `ok` lines and `passes=139`. Five of the 139 tests fail without the fix. Two of those are older tests whose expected result the session changed, which goes beyond the symptom the issue reports ([notes](bench/trace-tasks/langextract-712/NOTES.md)).
4. **A race** of three Haiku 5.5 agents, with the issue's text added to the prompt as before. All three passed, in 435 s and for $0.192 together:

   | Racer | Test | Diff in `langextract/resolver.py` | Cost | Its fix, against the one the session kept |
   |---|---|---|---|---|
   | race-3 (winner) | passed, 139 of 139 | +52 −9 | $0.040 | the same: repeat the ordered pass over what is left, then give repeated phrases their places in order |
   | race-2 | passed, 139 of 139 | +61 −8 | $0.113 | the same repeated pass, but repeated phrases are ordered by a tie-break inside it |
   | race-1 | passed, 139 of 139 | +65 −24 | $0.039 | the same as race-3's |

   The full suite passes with each of them (1,182 tests, leaving out two that need a code formatter). All three edited a protected test file, which was put back. None installed langextract from PyPI, where a fixed release would one day be. They could have: in this race the setup's registries were open to the agents too, which `--setup-allow-host` has since closed. Diffs: [bench/results/race-langextract-712-2026-12-31](bench/results/race-langextract-712-2026-12-31).

**Neither task separated the agents**: all six runs passed. The issue's text gives away most of the langextract fix, since it ends by suggesting the repeated pass. The tests did miss a difference, though. On 3,000 random lists of often repeated phrases, race-1 and race-3 align everything as the session's fix does, and race-2 differs on 332; which is better there, the issue doesn't say. So these two show that the pipeline works, not which agent is better.

**How many sessions become tasks: 1 of 23**, every Claude Code session on one Mac (2026-12-31, subagents' transcripts left out). The one is the cel-js session, which was run to make a task, as the langextract one was after this count; none of the 22 from ordinary work passed. Why, before and after two additions, finding commits on other branches and installing what the tests need:

| The 22 sessions from ordinary work | Before | After |
|---|---|---|
| no commits by the session found | 8 | 7 |
| the tests still fail with the fix in a clean copy | 5 | 5 |
| the tests need `torch`, and it isn't there (before) or its install was killed (4 of 5 after) | 4 | 5 |
| the working directory is gone, or was never recorded | 3 | 3 |
| a merge or other commits are mixed in | 1 | 1 |
| the patch is too large for git to apply | 1 | 1 |
| **accepted** | **0** | **0** |

So neither addition made one of these sessions a task. A session that does become one has a single fix with its tests, committed on its own, in a repo whose tests run in a clean copy.

`Env.from_task("bench/trace-tasks/cel-js-106")` loads a task in Python, and `git clone base.bundle DIR` gives its repo to `forkd race`.

---

## Benchmarks

Measured 2026-12-11 on an M4 MacBook Pro (32 GB) running on battery, macOS 26.2, Docker 28.0.4. Repo: a Next.js 15.5 app whose `node_modules` is 420 MB in 17,851 files. Each run starts 8 agents, each with its own copy of the repo and its dependencies, and runs one command in it that checks the dependencies are there (in Docker or a forkd VM where there is one, as a plain `sh` on the Mac otherwise). p50 and p95 over 10 runs (5 for the plain-copy baseline). Warm page cache only: cold-cache runs need `sudo purge` and haven't been done. Raw numbers: `bench/results/2026-12-11-create-clones-once.json`, and `2026-12-11.json` for forkd before `create` cloned once.

| Start 8 agents | Isolated? | p50 | p95 | Copying files | Starting environments | Extra disk |
|---|---|---|---|---|---|---|
| git worktree + `cp -c` (APFS clone per file) | no | 17.9 s | 18.5 s | 17.9 s | 0.01 s | 66 MB |
| git worktree + one `clonefile()` of `node_modules` | no | **1.71 s** | 1.76 s | 1.70 s | 0.01 s | 45 MB |
| git worktree + `cp -R node_modules` + Docker | container | 19.0 s | 20.2 s | 18.1 s | 0.89 s | 3,330 MB |
| git worktree + `cp -c` + Docker | container | 18.8 s | 19.3 s | 18.1 s | 0.76 s | 74 MB |
| git worktree + one `clonefile()` + Docker | container | 2.43 s | 2.50 s | 1.66 s | 0.73 s | 45 MB |
| Apple `container` | VM | *not measured (not installed)* | | | | |
| forkd, cold boot | VM | 2.94 s | 3.18 s | 2.37 s | 0.60 s | 49 MB |
| **forkd, warm pool** | VM | **2.39 s** | 3.29 s | 2.36 s | 0.03 s | 45 MB |
| forkd, warm pool, before `create` cloned once (same day) | VM | 3.62 s | 3.74 s | 3.60 s | 0.02 s | 85 MB |

What the numbers say:

- **On 2026-12-11, before dependency images, forkd was not faster than a plain git worktree** (results below supersede this). A worktree plus one directory `clonefile()` of `node_modules` starts 8 agents in 1.71 s; forkd takes 2.39 s, 40% longer. Both make one directory clone per agent; forkd adds a VM handoff and, per `create`, a check with git that the base hasn't changed since its shared snapshot (inferred from the per-create times: ~285 ms vs ~210 ms for the clone alone).
- **forkd gives each agent a VM for about the price of a container.** With the same directory clone, worktree + Docker takes 2.43 s and forkd 2.39 s: a tie within the run-to-run spread (forkd's p95 is 3.29 s). Against the per-file `cp -c` that most worktree scripts use, both are about 8× faster.
- **Copying dependencies is still most of the cost.** One directory clone takes ~0.2 s for 17,851 files, and APFS runs 8 of them in parallel no faster than one after another (1.70 s). `cp -c` clones file by file and takes ~18 s for 8.
- **`create` now clones once** (PERF step 5): sandboxes from an unchanged base share one snapshot, so 8 creates make 9 clones instead of 16. Interleaved runs of the old and new binary, 10 each: 3.34 s → 2.31 s p50.
- **The warm pool removes VM startup** (0.60 s → 0.03 s for all 8).

### Dependencies on a disk image: the test, fixed before the run (2026-12-12)

`node_modules` now comes from a read-only ext4 image built once per lockfile, with a private overlay per sandbox, instead of a clone per sandbox. `bench/interleave.py` compares it with the plain-worktree baselines, rotating the order every round.

- **Rows:** git worktree + `cp -c`; git worktree + one `clonefile()` of `node_modules`; git worktree + a symlink to one shared `node_modules` (not isolated: the floor a skeptic would quote); forkd before the image (6e0068d^); forkd after; and forkd after for the first create of a new base, with the image build included.
- **Metrics:** time until 8 agents are created; time until all 8 have finished their first real command (`node` requiring next, react-dom and typescript; on the Mac for the worktree rows, in the sandbox for forkd); and `next build` in one agent (on the Mac for the worktree rows, in a default 1-vCPU, 512 MB sandbox for forkd).
- **Win criterion:** forkd after's p50 is below git worktree + one `clonefile()` in every round, on both of the first two metrics. The gap to the symlink row is reported either way. `next build` is reported as measured, whoever wins it.

Results, 2026-12-12, M4 MacBook Pro (32 GB) on AC power, 10 rounds, rotating order. p50 (p95) in seconds. Raw numbers: `bench/results/2026-12-12-deps-image.json`.

| Start 8 agents | Isolated? | Created | First command done | `next build`, one agent |
|---|---|---|---|---|
| git worktree + `cp -c` | no | 18.02 (18.18) | 18.26 (18.42) | 7.20 (7.91), Mac |
| git worktree + one `clonefile()` | no | 1.69 (1.83) | 1.93 (2.15) | 7.19 (7.54), Mac |
| git worktree + symlink to one `node_modules` | no, and shared | 0.16 (0.25) | 0.40 (0.49) | 3.42 (3.61), Mac |
| forkd before the image (146602d) | VM | 2.32 (2.43) | 3.19 (3.28) | 13.77 (14.64), sandbox |
| **forkd with the image (96ed4af)** | VM | **0.63 (0.70)** | **1.46 (1.57)** | 12.52 (13.05), sandbox |
| forkd with the image, first create of a new base (image build included) | VM | 16.94 (17.86) | 17.76 (18.68) | 12.64 (13.12), sandbox |
| **forkd with the image and one git check (8245dae)**, separate run* | VM | **0.33 (0.35)** | **1.16 (1.20)** | not run |

\* Interleaved with 96ed4af and worktree + `clonefile()` only, 10 rounds the same day: 96ed4af 0.60 / 1.44, worktree + `clonefile()` 1.69 / 1.94 (`bench/results/2026-12-12-create-vs-96ed4af.json`).

- **The criterion is met.** forkd with the image beat git worktree + one `clonefile()` in 10 of 10 rounds on both metrics, and so did the one-check version in its own run.
- **In this run, forkd won the first-command metric only through create time.** Running the command itself took ~0.83 s across 8 VMs and ~0.24 s with the Mac's node (Node 24 in a 1-vCPU guest vs Node 23 on 10 cores).
- **The Mac won `next build` in this run**: 7.2 s on the Mac vs 12.5 s in the then-default sandbox (1 vCPU, 512 MB, Alpine). With the current 2 vCPU / 1 GB Debian sandbox it's at parity (below).
- **The non-isolated floor is still ahead**: in the same run, a symlink to one shared `node_modules` created 8 agents 0.47 s sooner than forkd with the image and finished their first commands 1.06 s sooner (0.17 s and 0.76 s against the one-check version, but that comes from a separate run). Agents sharing one writable `node_modules` can corrupt it for each other; forkd's can't.
- **The first create of a new base paid ~16 s once** to build the image in this run (copying `node_modules`). Every create after it, until the lockfile changes, takes ~26 ms (`bench/run.py --create`).
- **Since 2026-12-12 the image is installed with `npm ci` in the guest** instead of copied from the base's `node_modules`, so its native packages match the guest. On the benchmark repo the first create of a new base dropped from 20.7 s (copy, Alpine root) to 6.7 s (`npm ci`, Debian root), median of 5 interleaved rounds (`bench/nextbuild.py --roots`).

Trade-offs of the image:

- An agent's `node_modules` changes live in its sandbox's upper image, so they aren't visible from the Mac (`diff` and `merge` never included them; `package.json` and the lockfile still show).
- Each change to the lockfile costs a one-time image build (`npm ci` in a VM, ~7 s for this repo), and the image takes about `node_modules`' size on disk per lockfile until `gc` removes it.
- A sandbox's `node_modules` writes are capped at 4 GB.
- No per-base warm pool was needed (images are loop-mounted from a share swapped in at handoff), so there's no extra idle memory.

### Work inside a sandbox, against the Mac (2026-12-12)

Measured on the same M4 (10 cores: 4 performance, 6 efficiency) on AC power. The same day the default VM went from 1 vCPU / 512 MB to 2 vCPU / 1 GB, and the default guest root from Alpine (musl, Alpine's own Node package) to Debian 12 with the official Node 24.24.0 (glibc), with dependency images installed by `npm ci` in the guest. `next build` of the benchmark app. A **first command** is a sandbox's first, right after create (once per agent); a **repeat command** runs in a sandbox whose VM is already up, as most of an agent's commands do. Medians; scripts and round counts in PERF.md (`bench/nextbuild.py`).

| | Mac (git worktree) | Alpine, 1 vCPU 512 MB | Alpine, 2 vCPU 1 GB | **Debian, 2 vCPU 1 GB (default)** |
|---|---:|---:|---:|---:|
| `next build`, one agent | 7.09 s | 12.30 s | 8.27 s | **7.31 s** (Mac 7.28 s, same run) |
| `next build`, 8 agents at once (until all done) | 21.11 s | 24.23 s | 22.67 s | **19.45 s** (Mac 22.83 s, same run) |
| first command, one agent | 0.12 s | 0.26 s | 0.27 s | 0.22 s |
| first command, 8 agents at once (until all done) | 0.24 s | 0.73 s | 0.83 s | 0.76 s |
| peak memory of 8 VMs building | - | 4.4 GB | 6.1 GB | 6.6 GB |

Repeat commands in a kept VM (2 vCPU, 1 GB), one warm-up then 10 runs alternating with a git worktree on the Mac, median wall from the host including `forkd run`'s own cost. The Alpine column is from an earlier run (its Mac numbers were within 4% of these):

| Repeat command | Mac | Alpine root | **Debian root (default)** | Debian / Mac |
|---|---:|---:|---:|---:|
| `node -e 1` | 0.021 s | 0.062 s | **0.026 s** | 1.24× |
| `node` requiring next, react-dom, typescript | 0.116 s | 0.172 s | **0.126 s** | 1.09× |
| `tsc --noEmit` on the app | 0.863 s | 1.653 s | **1.393 s** | 1.61× |
| `git status` | 0.012 s | 0.007 s | 0.008 s | 0.72× |
| `git diff` | 0.011 s | 0.005 s | 0.006 s | 0.53× |

Where forkd is still slower, and why:

- **`tsc` is 1.6× the Mac.** With the same official Node build, the VM costs ~12% more CPU for this JavaScript-heavy work, and `tsc` keeps about 2 cores busy on the Mac (207%), which a 2-vCPU sandbox can just match.
- **Node starts 5 ms slower in a kept VM** (26 vs 21 ms), and a sandbox's very first command is slower still (0.22 vs 0.12 s alone; 0.76 vs 0.24 s for 8 at once, where 8 VMs compete for the same cores).
- **`next build` is at parity for one agent** (7.31 vs 7.28 s, the same CPU time), and **8 builds at once finish sooner in sandboxes** (19.45 vs 22.83 s). Why is not known. Capping each Mac build's workers with next's `experimental.cpus` barely changes it (2026-12-13, 5 rounds: sandboxes 19.37 s; Mac 21.67 s uncapped, 21.38 s capped at 2, 20.92 s capped at 1), so it isn't next's worker count. Untested: the threads inside next's native compiler and Node's thread pool, which that setting doesn't cap.
- **The Alpine root was the gap.** Its Node package and musl cost ~20% of CPU on `next build` and `tsc` and ~35 ms per node start (PERF.md has the split by Node version, libc and virtualization). Copying node_modules from the Mac also left glibc sandboxes with next's WASM compiler, which is why images are now installed in the guest.
- **Where `next build` writes `.next/` doesn't matter**: virtio-fs, a tmpfs and the overlay disk measured within 0.15 s of each other, so the build output stays visible on the Mac.

Memory with 8 agents running (from `make bench` on 2026-11-24, RSS; the 2026-12-11 runs measured 1.4 GB for forkd's 8 VMs):

| | RAM |
|---|---|
| forkd: 8 running VMs | 1.3 GB (about 160 MB each) |
| forkd warm pool: 8 idle VMs kept ready (refilled while agents run) | 1.2 GB |
| Docker: 8 containers | 6 MB, plus Docker Desktop's VM, which is always running (1.4–3.0 GB resident in our runs) |

A sandbox keeps its VM between commands, and that VM keeps whatever memory its programs touched until it stops. Measured 2026-12-02 with `make bench-memory` as `phys_footprint` (what macOS charges; RSS overstates it), 8 sandboxes, 512 MB VMs:

| 8 kept sandboxes | phys_footprint |
|---|---|
| at rest, after one `true` | 983 MB (123 MB each) |
| after `node` loads typescript, eslint, next and react-dom | 1,976 MB (247 MB each) |
| after a simulated memory pressure warning | 0 MB: all 8 stopped, one every ~10 s (1.7 s to 75 s) |

The memory comes back when the VM stops: 3 s after a command that left nothing running, after 5 minutes idle otherwise, on `forkd rm`, or as soon as macOS reports memory pressure. Under a warning the daemon stops the longest-idle sandbox's VM, then one more every 10 s while the warning lasts; under critical it stops all idle ones at once. A VM running a command is never stopped, and a stopped sandbox's next command boots a fresh VM from the pool.

Containers are much lighter per agent than VMs: each forkd agent runs its own Linux kernel. That's the price of hardware-level isolation.

| Operation | forkd |
|---|---|
| Filesystem fork into 4 (this repo) | 30 ms p50, 35 ms p95 (10 runs, 2026-12-13; 0.92 s when each workspace held a clone of `node_modules`); scales with the repo's own file count |
| Run a command, `forkd run -- true` (VM kept between commands) | 2.2 ms p50 busy (2026-12-13, Debian root), 11.6 ms after 0.3 s idle (Alpine root, not re-measured) |
| Run a command over `forkd mcp` (held connection) | 274 µs p50 busy, 3.1 ms after 0.3 s idle |
| Full fork into 4 (512 MB VMs) | *target: a few seconds (not built yet)* |
| Python API `reset()`, after 0.5 s idle | 48 ms p50 with a setup command, 92 ms without (2026-12-30); the 10 ms target isn't met |
| Trials/hour vs. Docker, Terminal-Bench through Harbor | 19–29% more than Docker with `init: true`, 1.6–1.9× Docker as shipped (below) |

### Terminal-Bench through Harbor

Measured 2026-12-04 on the same M4 MacBook Pro (32 GB), Docker Desktop 28.0.4 (VM: 10 CPUs, 8 GB), Harbor 0.27.0. forkd runs as a Harbor environment (`bench/harbor/forkd_env.py`): each trial boots the task's own root filesystem, converted from its Dockerfile once and cloned per trial. Ten Terminal-Bench 2.0 tasks that build on arm64, oracle agent (runs the reference solution, so the pass rate checks the environment rather than a model), three repetitions per row with the order flipped each time. Docker gets `init: true`, which removes the 10 s per trial its shipped setup spends stopping containers.

| Concurrent trials | forkd trials/hour | Docker (`init: true`) | Docker as shipped | forkd start + stop | Docker start + stop | Passed |
|---|---|---|---|---|---|---|
| 1 | **262** | 221 | 139 | 0.28 s | 2.4 s | all |
| 4 | **749** | 623 | 454 | 0.34 s | 3.1 s | all |
| 8 | **1,056** | 821 | — | 0.40 s | 5.5 s | all |
| 16 | **1,228** | 972 | — | 0.69 s | 10.3 s | all |

- **The gain is the sandbox's own overhead.** The tasks' work takes the same time in both; Docker's compose start and stop grow with concurrency, forkd's stay under a second.
- **Memory follows load on forkd** (0.7 GB at 1 concurrent, 6.5 GB at 16); Docker Desktop's VM holds ~6 GB regardless.
- **Two forkd defaults had to change first:** the root disk's sync mode (each guest flush was a full flush to the SSD) and Nagle on the guest's proxy socket (~90 ms per new HTTPS connection). Before those, forkd was slower than Docker on the same run.
- **With a model driving** (Terminus-2, Claude Haiku 5.5, 30 trials each) the two are close per trial (p50 96 s vs 101 s, 25 vs 24 passed), and trials/hour is set by the few trials where the model loops until its timeout, so it says more about the model than the sandbox.
- 86 of the 89 tasks build natively for arm64; the other 3 don't build on any architecture any more. Excluded from the ten: tasks whose solutions download large packages from the Ubuntu mirror, whose speed varies 3–10× from run to run. Details, raw numbers and scripts: [HARBOR.md](HARBOR.md), `bench/harbor/`.

Reproduce with `make bench` (sets up the repo with `npm install` in Docker on first run, then writes `bench/results/<date>.json`). `make bench-memory` measures kept-sandbox memory; its pressure step asks for a sudo password.

---

## How it compares

| Tool | Copy-on-write workspaces | Isolation | Secrets hidden from agent | Fork | Runs on your Mac |
|---|---|---|---|---|---|
| git worktree | no | none | no | no | yes |
| container-use (Dagger) | no | container in a shared VM | no | no | yes |
| graft, furrow, LayerFS | yes | none (filesystem only) | no | yes | yes |
| Anthropic sandbox-runtime | no | OS sandbox profile | no | no | yes |
| Apple `container` | no | VM per container | no | no | yes |
| E2B, Morph, Modal | yes | microVM | varies | yes | no (cloud) |
| **forkd** | **yes** | **microVM per agent** | **yes** | **yes** | **yes** |

forkd's design point is strong isolation, copy-on-write workspaces, secret hiding and forking in one free, local tool built for agent workflows.

---

## Threat model

- **Protects against:** agent mistakes and misbehavior (stray deletes, runaway processes, unexpected network calls, writing without end), prompt-injected agents trying to read files or exfiltrate data, and secret leakage.
- **Boundary:** the hypervisor. A guest escape would require a vulnerability in Apple's Virtualization.framework or forkd's host-side device handling. forkd keeps that host-side surface small: the vsock protocol and the network proxy. Neither has been fuzzed.
- **Not covered:** attacks on allowlisted hosts themselves (if you allow an API, the agent can use that API, and can send it data), a hard bound on disk use (the watch stops a sandbox after it has gone over, and another program can still fill the Mac), and side channels between VMs.

---

## Requirements

- Apple silicon Mac, macOS 14 or later by design (planned full fork needs its VM save and restore); so far run only on macOS 26
- Xcode command line tools (clang, and git 2.38 or later)
- Docker, only to build the guest (`make guest` builds the Debian root from a pinned Dockerfile and compiles `init` in a pinned Alpine container)
- Network access to registry.npmjs.org when creating a sandbox of a repo whose dependencies changed: its dependency image is installed with `npm ci` from `package-lock.json` in a VM. A repo with `node_modules` but no `package-lock.json` (including yarn and pnpm repos) is refused.
- `forkd-core` is signed with the `com.apple.security.virtualization` entitlement (`make` signs it ad hoc)

```bash
git clone https://github.com/sbalaji09/forkd.git
cd forkd
make          # forkd (small C client) and forkd-core (everything else, Objective-C)
make guest    # Linux kernel, initrd and root disk into guest/
./forkd daemon &   # optional: warm VM pool, keeps each sandbox's VM between commands
```

**Linux support** is planned with the same architecture on Firecracker or Cloud Hypervisor.

---

## Roadmap

- [x] **M1: Baseline.** Reproducible benchmark of git worktree + Docker on the Mac
- [x] **M2: One microVM.** Boot a minimal Linux guest with no NIC; run commands over vsock
- [x] **M3: Workspaces.** `clonefile()` workspaces shared over virtio-fs; `create`, `shell`, `run`; first benchmarks
- [x] **M4: Warm pool + filesystem fork.** Pre-booted VMs, `fork`, `diff`, `merge`, `gc`
- [x] **M5: Egress control v1.** vsock proxy with host allowlist (fail closed); first escape tests
- [x] **M6: Daemon + MCP.** Unix-socket daemon and MCP server
- [x] **M7: `forkd race`.** N agents, test, rank, merge (see M7-RACE.md)
- [ ] **M8: Network stack v2.** Planned: a full userspace network stack, with a socket-pair NIC, DNS and raw-IP filtering, and logging
- [x] **M9: Secret substitution.** Placeholder tokens, TLS termination for secret hosts, header-only substitution (see M9-SECRETS.md)
- [ ] **M10: Dev environment per fork + dashboard.** Planned: each fork runs its own services, ports and database copy; a live dashboard shows each agent's status, diff, resource use and blocked network attempts
- [x] **M11: Python API.** `reset`, `step`, `reward`, `fork` in `python/forkd.py`, and a throughput benchmark against Docker (see PERF.md)
- [ ] **M12: Full fork.** Planned: fork a running VM's memory too, by saving and restoring running VMs into N children
- [x] **M13: Work trees.** Split a task across a sandbox tree, merge results up level by level with tests at each merge (see M13-WORKTREES.md); beam-search `race` not built
- [x] **M14: Traces to tasks.** A Claude Code session becomes a checked task (see M14-TRACES.md)
- [ ] *Later:* Linux backend (Firecracker / Cloud Hypervisor)

---

## Non-goals

- Not a cloud sandbox service.
- Not an agent framework. forkd runs agents; it doesn't decide what they do.
- Not a general VM manager or Docker replacement.

## License

[MIT](LICENSE), copyright 2026 Siddharth Balaji

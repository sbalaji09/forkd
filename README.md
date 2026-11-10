# forkd

**Instant, isolated, forkable workspaces for parallel AI coding agents.**

forkd gives every AI coding agent its own isolated copy of your repo, with its own filesystem, processes, network rules and resource limits. Creating one takes milliseconds and almost no disk. Any workspace can be **forked** mid-task into N branches that each try something different, and the best result can be merged back.

It works with Claude Code, Codex, any MCP-compatible agent, and local models. It's written in C++ for Linux.

> **Status:** early development. Every number below marked *target* is a goal, not a measurement. Measured results replace them as each milestone lands.

---

## Why

Running agents in parallel is slow and wasteful today. The usual setup gives each agent a git worktree plus a Docker container:

- Every agent re-copies or reinstalls dependencies (`node_modules`, `.venv`, build output).
- Starting 8 agents takes seconds to tens of seconds before any work happens.
- Disk use grows linearly: 8 agents means roughly 8 copies of the project.
- Worktrees only isolate files. A rogue `rm -rf`, a runaway process or an unexpected network call still reaches your machine.

I hit all of this while building agent tooling. forkd is built from the syscalls up to make an isolated agent workspace cost about as much as a `fork()`.

---

## Features

| Feature | What it does |
|---|---|
| **Instant workspaces** | Copy-on-write view of a repo: unchanged files are shared, each agent stores only what it changes |
| **Real isolation** | Separate filesystem, process tree and network per agent, with CPU, memory and process limits |
| **Fork and checkpoint** | Snapshot a workspace at any point and branch it into N independent copies |
| **Dev environment per fork** | Each fork gets its own ports, running services and database copy, so agents can run and test the app |
| **Egress allowlist** | Agents reach only the hosts you permit (for example, the model API), and nothing else |
| **`forkd race`** | Give one task to N agents, test every result in its own sandbox, rank them, merge the winner |
| **MCP server** | Claude Code, Codex and other MCP clients create, fork and run commands in workspaces directly |
| **Live dashboard** | Watch each agent's status, diff, resource use and blocked network calls |
| **`forkd.gym`** | RL and eval environment API: `reset()` forks a fresh sandbox from a snapshot in milliseconds |

---

## Quickstart (planned interface)

```bash
# Register a repo as a base
forkd init ~/code/my-app

# Create an isolated workspace and open a shell in it
forkd create my-app --name feature-auth
forkd shell feature-auth

# Run a command inside a workspace
forkd run feature-auth -- npm test

# Checkpoint, then branch into 4 copies
forkd checkpoint feature-auth --name before-refactor
forkd fork before-refactor -n 4

# See what changed, merge the one you want, clean up the rest
forkd diff feature-auth-2
forkd merge feature-auth-2
forkd gc
```

### Race N agents on one task

```bash
forkd race my-app -n 4 \
  --agent "claude -p 'Fix the failing auth tests'" \
  --test "npm test"
# → runs 4 agents in 4 forks, tests each result, ranks them, prints diffs
forkd merge <winner>
```

---

## Using it with agents and models

forkd isolates the agent's **environment**, not the model, so any model works.

**Agent inside the fork.** Claude Code, Codex or your own agent runs inside the sandbox. The egress allowlist permits only the model's API host:

```bash
forkd create my-app --name a1 \
  --allow-host api.anthropic.com \
  --secret ANTHROPIC_API_KEY
forkd run a1 -- claude -p "Add input validation to the signup form"
```

API keys are injected at start time and never written into snapshots, so forks can't leak them.

**Agent outside, commands inside.** The agent runs on your machine and sends every command into forks through the MCP server:

```bash
claude mcp add forkd -- forkd mcp
```

**Local models.** Forks call a model server on the host (for example, mini-vLLM or an MLX server) over the allowed network route.

---

## forkd.gym: environments for RL and evals

Training or evaluating coding agents means running thousands of episodes, each starting from the same exact state. forkd makes reset nearly free: every episode is a fresh fork of a snapshot.

```python
import forkd.gym as fg

env = fg.make(
    repo="~/code/my-app",
    setup="npm ci",                 # run once, then snapshotted
    reward="npm test -- --json",    # parsed into a reward
)

obs = env.reset()                   # fork from the snapshot (target: ~5 ms)
obs, reward, done, info = env.step("sed -i 's/foo/bar/' src/auth.ts")
```

The success metric is **environment throughput** (resets per second, rollouts per hour versus Docker), not model accuracy. Policies can be served from any OpenAI-compatible endpoint, including mini-vLLM.

---

## How it works

```
                     ┌──────────────────────────────┐
  CLI / MCP / gym ──▶│  forkd daemon (Unix socket)  │
                     └──────────────┬───────────────┘
                                    │
        ┌───────────────────────────┼───────────────────────────┐
        ▼                           ▼                           ▼
  ┌────────────┐             ┌────────────┐              ┌────────────┐
  │ workspace  │             │ workspace  │     ...      │ workspace  │
  │  agent 1   │             │  agent 2   │              │  agent N   │
  ├────────────┤             ├────────────┤              ├────────────┤
  │ upper layer│             │ upper layer│              │ upper layer│  ← only this agent's changes
  └─────┬──────┘             └─────┬──────┘              └─────┬──────┘
        └─────────────┬────────────┴─────────────┬─────────────┘
                      ▼                          ▼
              checkpoint layers            base repo layer       ← shared, read-only
```

- **Filesystem:** overlayfs. The base repo and checkpoints are read-only lower layers shared by everyone. Each workspace writes only to its own upper layer. Forking freezes the current upper layer as a new checkpoint and stacks fresh upper layers on top for each child.
- **Isolation:** each workspace runs in its own user, mount, PID, UTS and network namespaces (`clone()` + `pivot_root`), with cgroup v2 limits on CPU, memory and process count, and a seccomp filter on dangerous syscalls.
- **Network:** each workspace gets its own network namespace connected by a veth pair. Outbound traffic goes through an allowlist; everything else is dropped and logged.
- **Dev environments:** ports inside a fork are mapped to unique host ports, and services such as a database run inside the fork on top of its own copy-on-write data directory.
- **Lifecycle:** the daemon tracks workspaces and checkpoints, reference-counts layers, and garbage-collects abandoned branches.

---

## Benchmarks

Methodology: a real repo with heavy dependencies (a Next.js app, about 1 GB with `node_modules`), measured on the same machine. Reported as p50 and p95 over repeated runs, with cold and warm page cache reported separately.

| Start 8 isolated agents | Time | Extra disk |
|---|---|---|
| git worktree + Docker | *to be measured* | *to be measured* |
| container-use | *to be measured* | *to be measured* |
| furrow | *to be measured* | *to be measured* |
| **forkd** | *target: ~40 ms* | *target: ~15 MB* |

| Operation | forkd (target) |
|---|---|
| Fork a workspace into 4 | ~5 ms |
| gym `reset()` | ~5 ms |
| Rollouts/hour vs. Docker environments | *to be measured* |

The harness lives in `bench/` so every number is reproducible with one command.

---

## How it compares

forkd isn't the first tool in this space. Here's where it sits:

| Tool | Copy-on-write workspaces | Process + network isolation | Fork mid-task | Runs locally |
|---|---|---|---|---|
| git worktree | no | no | no | yes |
| container-use (Dagger) | no (containers + worktrees) | yes | no | yes |
| graft, furrow, LayerFS | yes | no (filesystem only) | yes | yes |
| Anthropic sandbox-runtime | no | yes | no | yes |
| E2B, Morph, Modal | yes (VM snapshots) | yes (microVMs) | yes | no (cloud) |
| **forkd** | **yes** | **yes** | **yes** | **yes** |

forkd's design point is all three (copy-on-write, isolation, fork) in one local, free tool built for agent workflows.

---

## Security model

- forkd uses Linux namespaces, not virtual machines. Workspaces share the host kernel.
- It protects your machine from **mistakes and misbehavior** by agents: stray deletes, runaway processes, unexpected network calls, leaked secrets.
- It is **not** a boundary against a deliberately hostile attacker with a kernel exploit. For untrusted multi-tenant code, use a microVM-based sandbox.

---

## Requirements

- Linux kernel 5.11+ (overlayfs inside user namespaces), cgroup v2, unprivileged user namespaces enabled
- C++20 compiler, CMake 3.20+
- **macOS:** run forkd inside a Linux VM (OrbStack or Lima)

```bash
git clone https://github.com/sbalaji09/forkd.git
cd forkd
cmake -B build && cmake --build build
./build/forkd doctor   # checks kernel features
```

---

## Roadmap

- [ ] **M1: Baseline.** Reproducible benchmark of git worktree + Docker
- [ ] **M2: Workspaces.** overlayfs + namespaces + `pivot_root`; `create`, `shell`, `run`
- [ ] **M3: Limits and teardown.** cgroup v2 limits, clean destroy, comparison against container-use and furrow
- [ ] **M4: Fork.** checkpoints, stacked layers, `fork`, `diff`, `merge`, `gc`
- [ ] **M5: Daemon + MCP.** Unix-socket daemon and MCP server for Claude Code and Codex
- [ ] **M6: Network + safety.** per-workspace network namespace, egress allowlist, seccomp, secret injection
- [ ] **M7: Dev environment per fork.** port mapping, services and database copies
- [ ] **M8: `forkd race`.** N agents, test, rank, merge
- [ ] **M9: Dashboard.** live status, diffs, resource use, blocked calls
- [ ] **M10: `forkd.gym`.** Python environment API, throughput benchmark vs. Docker
- [ ] *Stretch:* fork running process memory (CRIU / userfaultfd)

---

## Non-goals

- Not a cloud sandbox service or a VM manager.
- Not an agent framework. forkd runs agents; it doesn't decide what they do.
- No macOS-native or Windows support (use a Linux VM).

## License

MIT

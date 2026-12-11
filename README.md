# forkd

**Fast, isolated, forkable sandboxes for parallel AI coding agents, on your Mac.**

forkd runs every AI coding agent in its own lightweight Linux microVM, working on its own copy-on-write copy of your repo. Agents get hardware-level isolation, no access to anything you didn't give them, and no way to see your real API keys. A warm VM pool means a new isolated agent is ready in milliseconds, and any workspace can be **forked** into N branches that each try something different.

It works with Claude Code, Codex, any MCP-compatible agent, and local models. Written in C, with Objective-C for Apple's Virtualization.framework.

> **Status:** early development. Every number marked *target* is a goal, not a measurement. Measured results replace them as milestones land. Known limitations are tracked in [LIMITS.md](LIMITS.md).

---

## Why

Running agents in parallel today means a git worktree plus a Docker container per agent:

- Every agent re-copies or reinstalls dependencies (`node_modules`, `.venv`, build output).
- Starting 8 agents takes seconds to tens of seconds before any work happens.
- Disk use grows linearly: 8 agents is roughly 8 copies of the project.
- Isolation is thin. Agents can usually reach the network freely, and API keys sit in their environment where any compromised tool can read them.

I hit all of this while building agent tooling. forkd is built to make a *strongly* isolated agent cheap enough to spin up casually.

---

## Features

| Feature | What it does |
|---|---|
| **MicroVM per agent** | Each agent gets its own Linux kernel, processes and memory, enforced by the hypervisor |
| **Warm pool** | Pre-booted idle VMs make "create an agent" a millisecond operation |
| **Copy-on-write workspaces** | APFS `clonefile()` copies the repo instantly; blocks are shared until an agent writes |
| **Default-deny network** | VMs have no network card; all traffic passes through forkd's own network stack and a per-agent allowlist |
| **Secret substitution** | Agents only ever see placeholder tokens; forkd swaps in real API keys on the way out, for allowlisted hosts only |
| **Fork** | Filesystem fork (fast) or full fork of a running VM's memory (slower) into N children |
| **Dev environment per fork** | Each fork runs its own services, ports and database copy |
| **`forkd race`** | Give one task to N agents, test every result, rank them, merge the winner |
| **Work trees** | Split a big task across a tree of sandboxes, then merge results back up level by level |
| **MCP server** | Claude Code, Codex and other MCP clients create, fork and run commands in sandboxes |
| **Live dashboard** | Each agent's status, diff, resource use and blocked network attempts |
| **`forkd.gym`** | RL and eval environment API: `reset()` hands back a fresh sandbox in milliseconds |
| **Escape test suite** | Automated attacks that must fail on every commit |

---

## Quickstart (planned interface)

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
forkd fork before-refactor -n 4 --full     # also clones running memory (slower)

# Review, merge, clean up
forkd diff feature-auth-2
forkd merge feature-auth-2
forkd gc
```

### Race N agents on one task

```bash
forkd race my-app -n 4 \
  --agent "claude -p 'Fix the failing auth tests'" \
  --test "npm test" \
  --allow-host api.anthropic.com
# → 4 agents in 4 sandboxes, each result tested, ranked, diffs printed
forkd merge <winner>
```

---

## Using it with agents and models

forkd isolates the agent's **environment**, not the model, so any model works.

**Agent inside the sandbox.** Claude Code, Codex or your own agent runs inside the microVM:

```bash
forkd create my-app --name a1 \
  --allow-host api.anthropic.com \
  --secret ANTHROPIC_API_KEY
forkd run a1 -- claude -p "Add input validation to the signup form"
```

Inside the VM, `ANTHROPIC_API_KEY` holds a placeholder. The daemon (`forkd daemon`, required for secrets) holds the real key in memory and swaps it in only in the `x-api-key` and `authorization` headers of requests to `api.anthropic.com`. `forkd run --env ANTHROPIC_API_KEY=<real key>` is swapped for the placeholder before it leaves your Mac. Name only hosts that don't reflect credentials in their responses: forkd turns an echoed key back into the placeholder, but only as a best-effort backstop (it can't see through base64 or other re-encodings).

**Agent outside, commands inside.** The agent runs on your Mac and sends every command into sandboxes through the MCP server:

```bash
claude mcp add forkd -- forkd mcp
```

Tools: `forkd_create`, `forkd_run`, `forkd_fork`, `forkd_checkpoint`, `forkd_diff`, `forkd_merge`, `forkd_rm`, `forkd_list`, `forkd_init`, plus `forkd_read_file` / `forkd_write_file` for working on a sandbox's files from outside (paths that resolve outside the workspace, including through symlinks the agent planted, are refused). Run `forkd daemon` alongside it so each `forkd_run` starts in milliseconds.

**Local models.** Allowlist the host's model server (for example, mini-vLLM or an MLX server) and the sandbox can reach it and nothing else.

---

## How it works

```
                       ┌───────────────────────────────────────┐
  CLI / MCP / gym ────▶│ forkd daemon (Obj-C, Unix socket)     │
                       │  • warm VM pool    • fork / GC        │
                       │  • network stack   • secret proxy     │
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

- **Minimal kernel:** custom Linux config with only the needed virtio drivers built in, no modules, booted directly (no UEFI or bootloader).
- **Tiny guest:** small read-only root image plus a single static init binary that runs the vsock agent. No systemd.
- **Small by default:** 1 vCPU and 256–512 MB per agent. Limits are fixed at boot, so they're hard ceilings.
- **Warm pool:** forkd keeps idle VMs booted, each with its own empty workspace directory. Creating an agent is a `clonefile()` into that directory plus a command over vsock; a replacement VM boots in the background.
- **One VM per sandbox, like a remote machine:** with `forkd daemon` running, a sandbox's first `run` or `shell` takes a VM from the pool and every later one reuses it, so background processes, `/tmp` and anything installed outside `/workspace` carry over between commands. The VM stops after 5 minutes with no commands, or on `forkd rm`. Each `run` sets the VM's network allowlist to that run's hosts (plus the sandbox's own), and connections to hosts no longer allowed are cut, background processes included. Without the daemon, every command gets a fresh VM.
- **Cheap resets:** `race` and `gym` reset a sandbox by killing guest processes and swapping in a fresh workspace clone. No reboot.

### Isolation model: secure by construction

The rule is simple: **an agent can't reach anything that was never attached to its VM.**

| Layer | Mechanism |
|---|---|
| Compute | Separate VM per agent (Apple Virtualization.framework). Own kernel, process table and memory. |
| Filesystem | Only the agent's own workspace clone is shared in (virtio-fs). The host home directory, `~/.ssh` and other repos are never attached. Root filesystem is a cloned image from a read-only base. |
| Network | No NAT device. The VM's NIC is backed by a socket pair into forkd's userspace network stack, which allows DNS and TCP only to allowlisted hosts and drops and logs everything else (raw IPs, DNS tunneling, host localhost, LAN). |
| Secrets | The guest receives placeholders. forkd terminates TLS for allowlisted API hosts (using a forkd CA installed in the guest) and swaps in real keys on the way out. Real keys never exist inside the VM. |
| Resources | vCPU and memory fixed at VM creation; disk bounded by image size. A runaway agent can only exhaust its own VM. |
| Control | Host ↔ guest uses a small fixed vsock protocol (exec, stream output, status). The host treats the guest as hostile and validates every message. |

### Forking

- **Filesystem fork:** `clonefile()` the workspace N times and hand each clone to a warm VM. *Target: milliseconds.*
- **Full fork:** pause the VM, save its machine state, clone the disk and workspace, restore N children. Captures running processes and memory. *Target: a few seconds; scales with VM memory size.*

Every sandbox records its **parent** and the **snapshot it was forked from**, so forks of forks form a tree. APFS clones point straight at shared data blocks, so a sandbox ten levels deep is as fast and as cheap as one level deep: there are no layer chains to walk or flatten.

### Work trees

The fork tree doubles as a way to organize work:

- **Split down.** A large task is broken into subtasks (for example "auth module", "API routes", "tests"), each given to a child sandbox. Children can split further.
- **Merge up.** Each child's result is merged into its parent with a three-way merge. The base is the snapshot the parent forked the child from, which the tree already records. Tests run after every merge, so a conflict or regression is caught at the level where it appeared, not at the very top.
- **Search instead of split.** The same tree can run one task N different ways, keep the best few by test results, and fork those again: `forkd race` applied repeatedly, as a beam search over agent attempts.

Splits work best along module boundaries; subtasks that edit the same files will conflict when merged, so an agent can be given the job of resolving conflicts at each level.

---

## Escape test suite

Isolation is a claim, so it gets tested. `tests/escape/` runs attacks from inside a sandbox on every commit, and **every one must fail**:

- Read `~/.ssh/id_rsa` or any host path outside the workspace
- Read or write another agent's workspace
- Connect to a non-allowlisted host, a raw IP, or exfiltrate via DNS queries
- Reach services on the host's `localhost` or the local network
- Read, print or exfiltrate a real API key
- Fork bomb, fill the disk, exhaust memory (the host must stay responsive)
- Send malformed or oversized messages on the vsock control channel

---

## forkd.gym: environments for RL and evals

Training or evaluating coding agents means thousands of episodes, each starting from the same exact state. With a warm pool and copy-on-write resets, reset is nearly free.

```python
import forkd.gym as fg

env = fg.make(
    repo="~/code/my-app",
    setup="npm ci",                 # run once, then snapshotted
    reward="npm test -- --json",    # parsed into a reward
    pool_size=8,
)

obs = env.reset()                   # fresh sandbox from the warm pool (target: ~10 ms)
obs, reward, done, info = env.step("sed -i 's/foo/bar/' src/auth.ts")
```

The success metric is **environment throughput** (resets per second, rollouts per hour vs. Docker), not model accuracy. Policies can be served from any OpenAI-compatible endpoint, including mini-vLLM.

---

## Benchmarks

Measured 2026-11-24 on an M4 MacBook Pro (32 GB), macOS 26.2, Docker 28.0.4. Repo: a Next.js 15.5 app whose `node_modules` is 419 MB in 17,846 files. Each run starts 8 agents, each with its own copy of the repo and its dependencies, and runs one command in it that checks the dependencies are there. p50 and p95 over 10 runs (5 for the plain-copy baseline). Warm page cache only: cold-cache runs need `sudo purge` and haven't been done.

| Start 8 isolated agents | p50 | p95 | Copying files | Starting environments | Extra disk |
|---|---|---|---|---|---|
| git worktree + `cp -R node_modules` + Docker | 21.9 s | 24.1 s | 20.4 s | 0.90 s | 3,328 MB |
| git worktree + `cp -c` (APFS clone) + Docker | 19.4 s | 19.6 s | 18.7 s | 0.66 s | 64 MB |
| Apple `container` | *not measured (not installed)* | | | | |
| **forkd (cold boot)** | **3.4 s** | 3.5 s | 2.8 s | 0.51 s | 83 MB |
| **forkd (warm pool)** | **2.9 s** | 3.0 s | 2.8 s | 0.09 s | 83 MB |

What the numbers say:

- **Copying dependencies is the whole cost.** For every approach, most of the time goes to giving each agent its own `node_modules`, not to starting containers or VMs.
- **forkd copies faster because it clones whole folders.** One `clonefile()` on the directory takes about 0.2 s for these 17,846 files; `cp -c` clones them one by one and takes about 2.3 s for the same tree. `forkd create` clones twice (the starting snapshot and the workspace), so creating 8 sandboxes takes 2.8 s.
- **The warm pool removes VM startup** (0.51 s → 0.09 s for all 8), but with this repo that's a small share of the total.

Memory with 8 agents running (from `make bench`, RSS):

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

The memory comes back when the VM stops: after 5 minutes idle, on `forkd rm`, or as soon as macOS reports memory pressure. Under a warning the daemon stops the longest-idle sandbox's VM, then one more every 10 s while the warning lasts; under critical it stops all idle ones at once. A VM running a command is never stopped, and a stopped sandbox's next command boots a fresh VM from the pool.

Containers are much lighter per agent than VMs: each forkd agent runs its own Linux kernel. That's the price of hardware-level isolation.

| Operation | forkd |
|---|---|
| Filesystem fork into 4 (this repo) | 0.92 s p50, 1.08 s p95 (10 runs); scales with file count |
| Run a command, `forkd run -- true` (VM kept between commands) | 2.5 ms p50 busy, 11.6 ms after 0.3 s idle |
| Run a command over `forkd mcp` (held connection) | 274 µs p50 busy, 3.1 ms after 0.3 s idle |
| Full fork into 4 (512 MB VMs) | *target: a few seconds (not built yet)* |
| gym `reset()` | *target: ~10 ms (not built yet)* |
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

- **Protects against:** agent mistakes and misbehavior (stray deletes, runaway processes, unexpected network calls), prompt-injected agents trying to read files or exfiltrate data, and secret leakage.
- **Boundary:** the hypervisor. A guest escape would require a vulnerability in Apple's Virtualization.framework or forkd's host-side device handling. forkd keeps that host-side surface small (vsock protocol, network stack) and fuzzes it.
- **Not covered:** attacks on allowlisted hosts themselves (if you allow an API, the agent can use that API), and side channels between VMs.

---

## Requirements

- Apple silicon Mac, macOS 14+ (full fork uses VM save/restore, available from macOS 14)
- Xcode command line tools (clang, git)
- Docker, only to build the guest image (`make guest` builds it in an Alpine container)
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
- [x] **M4: Warm pool + filesystem fork.** Millisecond agent creation, `fork`, `diff`, `merge`, `gc`
- [x] **M5: Egress control v1.** vsock proxy with host allowlist (fail closed); first escape tests
- [x] **M6: Daemon + MCP.** Unix-socket daemon and MCP server for Claude Code and Codex
- [ ] **M7: `forkd race`.** N agents, test, rank, merge
- [ ] **M8: Network stack v2.** Socket-pair NIC, userspace stack, DNS and raw-IP filtering, logging
- [x] **M9: Secret substitution.** Placeholder tokens, TLS termination for secret hosts, header-only substitution (see M9-SECRETS.md)
- [ ] **M10: Dev environment per fork + dashboard**
- [ ] **M11: `forkd.gym`.** Python environment API, throughput benchmark vs. Docker
- [ ] **M12: Full fork.** Save and restore running VMs into N children
- [ ] **M13: Work trees.** Split a task across a sandbox tree, merge results up level by level with tests at each merge; beam-search `race`
- [ ] *Later:* Linux backend (Firecracker / Cloud Hypervisor)

---

## Non-goals

- Not a cloud sandbox service.
- Not an agent framework. forkd runs agents; it doesn't decide what they do.
- Not a general VM manager or Docker replacement.

## License

MIT
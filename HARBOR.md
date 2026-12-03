# Running public agent benchmarks on forkd (Terminal-Bench through Harbor)

Goal: run a public agent benchmark with forkd as the sandbox and show, on the same Mac, that it finishes more trials per hour than the harness's default Docker environment, with the same pass rate.

Status: plan only (2026-12-02). Nothing below has been built or checked against Harbor's source yet.

## Why Terminal-Bench through Harbor

- Harbor is the harness Terminal-Bench runs on, and its sandbox is a swappable backend. Vercel Sandbox, Tensorlake, LangSmith and third-party plugins (`agent-sandbox-harbor`, `sandbox-cloud-harbor-environment` on PyPI) already plug in, so a forkd backend has precedent and something to copy from.
- A custom backend is a Python class implementing `BaseEnvironment` (`src/harbor/environments/base.py`), loaded with `--env module.path:ClassName` (some docs say `--environment-import-path`). From mirrored docs, not verified: `exec` (cwd, env dict, timeout), `upload_file` / `upload_dir`, `download_file`, plus start/stop. Harbor's `_validate_definition()` can reject tasks missing `environment/Dockerfile`.
- The fair claim is local against local: Harbor's Docker environment and forkd, same Mac, same tasks, same agent. Cloud sandbox numbers (E2B, Modal, Daytona) include a network round trip and are not comparable; report them only as labelled context.
- SWE-bench comes later. Its official harness is Docker-based, x86-first (arm64 experimental), and has no sandbox plug-in point; Harbor can run SWE-bench-style tasks itself.

## The obstacle: each task brings its own image

Every Terminal-Bench task has an `environment/Dockerfile` that installs what the task needs into the root filesystem. forkd boots one fixed guest: Alpine aarch64 with Node, npm, git, Python, bash, make (`guest/rootfs.img`, read-only, with an in-memory writable overlay on top), and only the sandbox's workspace folder is shared in. So forkd needs a per-sandbox root image. That is a forkd feature, not just a Harbor adapter.

Likely shape (to verify, step 1): build the task's image with Docker for arm64, `docker export` its filesystem, write it into an ext4 image file once per task, and boot the sandbox's VM with that image in place of `guest/rootfs.img`. Each trial then clones the task image file (one `clonefile()`, ~2 ms for 1 GB per PERF.md). Open questions:
- Does `init` work as PID 1 on an arbitrary distro's root (Debian/Ubuntu task images, glibc)? It is static, so probably, but its overlay and mount setup assume the Alpine layout.
- Kept VMs and the warm pool assume one root image. A pool per task image, or boot cold for tasks (≈0.3 s per VM) and measure whether that already wins.
- Task images built for x86 only can't run (no emulation in the guest). Count how many Terminal-Bench tasks build on arm64.
- The writable overlay is RAM, inside 512 MB (LIMITS.md). Tasks that install packages or build may need more memory or a disk-backed writable layer.
- Network: tasks may need hosts beyond forkd's allow list; Harbor's Docker environment allows everything. Decide per task or allow-all for the benchmark, and say so in the results.

## Steps

Each step ends in something checkable. Revise this file if a step's result changes the plan.

1. **Read Harbor's source** (`BaseEnvironment`, the Docker environment, how a task's Dockerfile is built and started, how the agent and the verifier run commands). Output: the exact interface and the list of operations forkd must support, added to this file. Also count how many Terminal-Bench tasks build on linux/arm64.
2. **Measure the baseline**: run a small fixed subset of Terminal-Bench (e.g. 10 tasks that build on arm64) with Harbor's Docker environment and the oracle agent (runs the reference solution, so the pass rate tests the environment, not a model). Record wall-clock per trial, trials/hour, pass rate. This is the number to beat.
3. **Per-task root images in forkd**: `docker export` → ext4 image, and a way to create a sandbox that boots from it. Done when one task's container filesystem boots in a forkd VM and runs its own commands.
4. **forkd Harbor environment** (`BaseEnvironment` subclass calling the `forkd` CLI, or `forkd mcp` for lower per-command cost). Done when the oracle agent passes the step-2 subset on forkd.
5. **Compare**: same subset, same oracle agent, Docker vs forkd, 3 runs each, p50/p95 per trial, trials/hour at a few concurrency levels, pass rate. Then one model-driven agent for a realistic mix of commands.
6. **Write up** in README Benchmarks and PERF.md, with what was measured, on what machine, which tasks were excluded and why. Add the new limits to LIMITS.md.

## forkd numbers to have in mind (PERF.md, README)

`create` of a 17,846-file repo ~350 ms; first `run` on a sandbox 4.3 ms busy / 13.5 ms after idle; repeat run 2.5 / 11.6 ms; `forkd mcp` repeat 274 µs / 3.1 ms; pool refill ~0.32 s per VM; 8 agents started in 2.9 s against 19.4 s for git worktree + APFS clone + Docker. Kept VM: 123 MB footprint at rest, grows with use, stopped after 5 min idle or under memory pressure.

## Sources

- Harbor on Vercel Sandbox: https://vercel.com/docs/sandbox/ecosystem/harbor
- Terminal-Bench on Vercel Sandbox: https://vercel.com/kb/guide/run-terminal-bench-harbor-benchmarks-vercel-sandbox
- Tensorlake Harbor provider: https://tensorlake.ai/blog/accelerating-harbor-with-tensorlake
- Harbor sandboxes as a swappable backend: https://pub.towardsai.net/harbor-turns-agent-eval-sandboxes-into-a-swappable-backend-4d8ef6c06a87
- Harbor `BaseEnvironment` (mirror): https://www.mintlify.com/harbor-framework/harbor/api/base-environment
- Harbor custom sandboxes (mirror): https://mintlify.wiki/harbor-framework/harbor/core-concepts/sandboxes/custom-sandboxes
- Plugins: https://pypi.org/project/agent-sandbox-harbor/ , https://pypi.org/project/sandbox-cloud-harbor-environment/
- SWE-bench harness: https://www.swebench.com/SWE-bench/reference/harness/
- Cloud sandbox latency (context only): https://blog.logrocket.com/comparing-ai-agent-sandbox-platforms-e2b-modal-daytona-and-more/ , https://blog.skypilot.co/skypilot-llm-sandbox/

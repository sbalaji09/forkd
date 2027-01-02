# AGENTS.md

<!-- Every line should prevent a specific mistake. If you can't name the failure a line prevents, delete it.
     Don't describe the architecture or file layout; agents read the repo. Keep this under ~60 lines. -->

## Commands
- Build: `make` (`forkd`, the C client, and `forkd-core`, everything else, signed for virtualization). Rebuild before any test: the suites run the binaries.
- Guest: `make guest`, once per clone and after a change to `build-guest.sh` or `init/`. Needs Docker; nothing else in normal use does.
- Fast check: `.claude/check.sh` (compiles with -Werror, protocol test, scripts parse; no VMs). Run it before every commit.
- One suite: `make race-test` (also `check-`, `grade-`, `tree-`, `py-`, `trace-`, `create-`, `merge-`, `keep-`, `mcp-`, `handoff-`, `persist-`, `idle-`, `disk-`, `deps-`, `image-`, `escape-test`). `make test` is only the protocol test.
- There is no target for all suites. Run the ones your change touches, and `make escape-test` after any change to the proxy, secrets or what a VM can see.
- Suites use their own `FORKD_HOME` and daemon, so they can run side by side. A few check timing; rerun one alone before you call it flaky.

## Conventions agents can't infer
- A sandbox's or snapshot's state is its `meta` file, `key=value` lines. `fork` and `checkpoint` copy only the keys in `vmMeta` (`forkd.m`), so a new key stays behind unless you add it there. Decide which you want, and test it.
- `allow=` in `meta` is the sandbox's own network. A host for one command goes on `forkd run --allow-host`, never into `meta`.
- Clean grading is the only grader: `race`, `tree`, `check`, `grade` and `Env.reward()` all go through `gradeAgent` and `testGrade`. Never score a test run in the sandbox the agent used, and don't add a second path.
- Treat everything a VM wrote as hostile. Git on the Mac reads it only through the wrappers in `forkd.m`, which ignore its config and hooks.
- After each step, put its limits in `LIMITS.md` (what it can't do, why it matters, a likely fix), and tick what it fixed.
- A number in the docs has its date, machine, script and raw results under `bench/results/`. Labels and rules of a study are fixed before its first run.
- Tests are shell scripts with `check "what" "got" "want"`; `tests/check/run.sh` is a good one to copy. See a new check fail before the change.
- Python is standard library only (`bench/harbor`, which plugs into Harbor, is the exception).
- Commit each working step to `main` and push.

## Gotchas
- Secrets need `forkd daemon`. It holds the values in memory only, so after a restart sandboxes made with `--secret` are refused until they are created again.
- Without a daemon every `run` boots its own VM: it works, only slower, so a slow suite may just have no daemon.
- `forkd run` exits 255 for its own failures. A command that exits 255 looks like a lost sandbox.
- This laptop sleeps when its lid is closed, which freezes VMs and ruins timings and timeouts. Ask how long it stays awake before a run over 20 minutes, and use `caffeinate -i`. Hour-long gaps mean sleep, not the network.
- Benchmarks differ on battery and on AC. Say which.
- Bulk `docker build`s fill the disk through the build cache. Docker Hub rate-limits this machine; use `mirror.gcr.io`.
- Model runs cost money: ask first, cap them (`--max-budget-usd`), and scan the output for the key with `tests/scan.py`.

## Learned from mistakes
<!-- Add one line each time you correct the agent on the same thing twice. Prune quarterly. -->
- Check a count or quote against the raw file before writing it down; a cut-off excerpt once put a wrong note in the study's labels.

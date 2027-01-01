# M14: from a Claude Code session to a task

Goal: turn a real session into a task that can score agents: a repo with a failing test, the request that was made, and the fix that was kept. `python/trace_to_task.py SESSION.jsonl [--out DIR]` reads one session file from `~/.claude/projects/` and writes a task folder, or says in one line why it can't. Most sessions can't.

The recipe is SWE-bench's: tests that fail before the fix and pass after it.

1. **Repo.** The session's first `cwd`. It must still be a git repo.
2. **Commits.** Those whose author time is inside the session, on its branch (the one most of its records name). If none of them changes a file the session edited with Edit or Write and commits on other branches do, those are used instead, on the line of first parents with the most of them. Base is the parent of the first; the fix is the diff from base to the last. The session's own edits are not replayed: the commits are what the user kept.
3. **Request.** The first message a person sent goes to `prompt.txt`. Commands, their output, tool results and injected text are skipped. Text the person pasted counts, since many requests are pasted whole.
4. **Split.** Files under `test/` or `tests/`, `test_*.py`, `*_test.py`, `*.test.*` and `*.spec.*` are tests. The task's base is the original base plus the test changes, `fix.patch` is the rest, and `--protect` names the test files.
5. **Test command.** The runner the session used most on those files (`pytest`, `node --test`, or a test script run directly), given only those files, in the folder it ran in. Its other options are dropped, and so are environment variables except `PYTHONPATH`, which could hold a key. If it ran none, the command is guessed from the file names and marked `test_source=guessed`.
6. **Check.** `forkd check` runs on a clone of the task's own bundle, 3 runs each way, no network. Its pass count becomes `expect_passes`.
7. **Setup, only if the fixed code fails that check.** The check is repeated with a setup command: `pip install` of the root's `requirements*.txt`, or else of its `pyproject.toml`, then the `pip` and `npm` installs the session ran (those that name a URL or a path outside the repo are left out). It runs once, reaches only pypi.org, files.pythonhosted.org and registry.npmjs.org, and every run starts from what it left. Those hosts go into the task as `setup_allow_host` and are open only for the setup, not for an agent. The tests still have no network. A `package-lock.json` needs no setup: `forkd create` installs from it.

## The folder

- `task`: `key=value` lines: `repo` (the origin URL, or the folder's name), `base_commit`, `commits`, `session_id`, `test`, `test_source`, `expect_passes` (empty if forkd can't count the runner's passes), `setup` if it needs one with a `setup_allow_host` line per host it may reach, and one `protect` line per file.
- `prompt.txt`, `fix.patch`.
- `base.bundle`: one commit without history, so the bundle holds neither old versions of files nor the fix. `git clone base.bundle DIR` gives the repo to `forkd race`; `Env.from_task(dir)` does it in Python.

## Refusals

- no working directory, or it is gone, or not a git repo
- no such commits, or the first one has no parent
- other commits between the session's, or a merge: the fix would hold work the session didn't do
- uncommitted changes in the files the commits touch
- the commits change no tests, or only tests
- no request from a person
- no way to run the tests
- the setup fails
- `forkd check` fails: its reason, or the network, GPU or module that the test log shows the fixed code failing without

## What it can't do

- **Tell sessions apart by anything but time.** Two sessions on one branch at once each get the other's commits. On other branches a commit also has to change a file the session edited.
- **Split a session.** A day of work is one task with one large fix, and its first request may cover only the start of it.
- **Install anything but pip and npm packages**, or what a subfolder's own files ask for.
- **Judge the prompt.** Whether it asks for what the tests check is for a person to read, and so is whether anything in the folder is private.
- **Write tests** for sessions that have none.

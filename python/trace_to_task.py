#!/usr/bin/env python3
"""Turns one Claude Code session into a task forkd can grade, or says in one line why it can't (M14-TRACES.md).

usage: python/trace_to_task.py SESSION.jsonl [--out DIR] [--dry-run]

Sessions are in ~/.claude/projects/. DIR is ./task-<start of the session id> by default and must not exist.
--dry-run does everything, forkd check included, but writes no task. forkd check keeps its logs either way.
"""

import argparse
import collections
import datetime
import fnmatch
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

from forkd import FORKD

SETUP_HOSTS = ("pypi.org", "files.pythonhosted.org", "registry.npmjs.org")  # all that a task's setup may reach

# text Claude Code puts in a person's message, and messages that are only a command, its output or a notice
INJECTED = re.compile(r"<(system-reminder|ide_opened_file|ide_selection|browser_instruction)\b.*?</\1\b[^>]*>", re.S)
NOT_A_REQUEST = re.compile(r"<(command-|local-command-|bash-|task-notification)|\[Request interrupted")

# why a test fails in a clean copy without network, from its log
CAUSES = [
    ("network", r"ENOTFOUND|EAI_AGAIN|ENETUNREACH|ECONNREFUSED|getaddrinfo|[Cc]ould not resolve host|name resolution|"
                r"Network is unreachable"),
    ("a GPU", r"CUDA is not available|not compiled with CUDA|No CUDA GPUs|Found no NVIDIA driver|"
                r"nvidia-smi: (command )?not found|not linked with support for mps|MPS backend (is )?not (available|supported)"),
]
MISSING_MODULE = re.compile(r"No module named '([\w]+)|Cannot find (?:module|package) '([^./'][^/']*)")


def refuse(why):
    sys.exit(f"refused: {why}")


def git(repo, *args, stdin=None, env=None):
    done = subprocess.run(["git", "-C", repo, *args], input=stdin, capture_output=True,
                          # without it git status rewrites the index of a repo the user may be working in
                          env={**os.environ, "GIT_OPTIONAL_LOCKS": "0", **(env or {})})
    if done.returncode != 0:
        raise RuntimeError(f"git {args[0]}: {os.fsdecode(done.stderr).strip()}")
    return done.stdout


def git_line(repo, *args, **more):
    return os.fsdecode(git(repo, *args, **more)).strip()


def diff(repo, base, last, paths):
    # spelled out, since the user's git config can change what a diff looks like
    return git(repo, "diff", "--binary", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color",
               "--src-prefix=a/", "--dst-prefix=b/", "-U3", "--inter-hunk-context=0", "--submodule=short",
               base, last, "--", *(f":(top,literal){p}" for p in paths))


def read_session(path):
    records = []
    with open(path, encoding="utf-8", errors="replace") as lines:
        for line in lines:
            try:
                records.append(json.loads(line))
            except ValueError:
                pass  # a session that is still being written can end in half a line
    return records


def find_prompt(records):
    for r in records:
        if r.get("type") != "user" or r.get("isMeta") or r.get("isSidechain") or r.get("isCompactSummary"):
            continue
        # versions of Claude Code that don't write origin are left to the text checks below
        if "toolUseResult" in r or (r.get("origin") or {}).get("kind", "human") != "human":
            continue
        content = r["message"]["content"]
        if not isinstance(content, str):
            if any(block["type"] == "tool_result" for block in content):
                continue
            content = "\n".join(block["text"] for block in content if block["type"] == "text")
        text = re.sub(r"</?pasted_content\b[^>]*>", "", INJECTED.sub("", content)).strip()
        if text and not NOT_A_REQUEST.match(text):
            return text + "\n"
    refuse("no request from a person in the session")


def find_repo(records):
    cwd = next((r["cwd"] for r in records if r.get("cwd")), None)
    if cwd is None:
        refuse("the session has no working directory")
    if not os.path.isdir(cwd):
        refuse("the session's working directory is gone")
    try:
        return git_line(cwd, "rev-parse", "--show-toplevel")
    except RuntimeError:
        refuse("the session's working directory is not a git repo")


def edited_paths(records):
    """The full path of every file the session wrote with a tool made for it."""
    return {block["input"].get("file_path") or "" for r in records if r.get("type") == "assistant"
            for block in r["message"]["content"] if isinstance(block, dict) and block.get("type") == "tool_use"
            and block.get("name") in ("Edit", "Write", "MultiEdit")}


def find_commits(records, repo):
    """The session's commits, oldest first, and the parent of the first.

    Those are the commits authored while it ran on its own branch, the one most of its records name. If none of them
    changes a file it edited and commits on other branches do, they are those, on the line of history with the most.
    """
    branches = collections.Counter(r["gitBranch"] for r in records if r.get("gitBranch") not in (None, "", "HEAD"))
    try:
        branch = branches.most_common(1)[0][0]
        on_branch = set(git_line(repo, "rev-list", "--first-parent", f"refs/heads/{branch}", "--").splitlines())
    except (IndexError, RuntimeError):
        on_branch = set()  # it was on none, or the branch is gone
    # a file is matched by how its path ends, since a session often edits in a worktree that is gone by now
    edited = {"/".join(parts[i:]) for parts in (path.split("/") for path in edited_paths(records)) for i in range(1, len(parts))}
    times = [datetime.datetime.fromisoformat(r["timestamp"].replace("Z", "+00:00")).timestamp()
             for r in records if r.get("timestamp")]
    log = git_line(repo, "log", "--exclude=refs/stash", "--all", "--topo-order", "--reverse", "--format=%H %at %P")
    parents, on_own, edits = {}, set(), set()
    for commit, time, *above in (line.split() for line in log.splitlines()):
        parents[commit] = above
        if int(min(times)) <= int(time) <= max(times) and len(above) < 2:
            changed = os.fsdecode(git(repo, "diff-tree", "--root", "--no-commit-id", "--name-only", "-r", "-z", commit))
            if commit in on_branch:
                on_own.add(commit)
            if edited & set(changed.split("\0")):
                edits.add(commit)
    own = on_own if on_own & edits or not edits else edits
    if not own:
        refuse("no commits on the session's branch, or to files it edited on another, while it ran")
    count = {}  # of the session's commits on the line up to each one
    for commit, above in parents.items():
        count[commit] = (commit in own) + (count[above[0]] if above and above[0] in count else 0)
    # of equal lines the one whose last commit comes last in the log
    commit = max(reversed([c for c in parents if c in own]), key=count.get)
    line = []
    for _ in range(count[commit]):
        # the fix is one diff over the whole line, so what others did in between would be in it
        if commit not in own:
            refuse("the session's commits have a merge between them, which brings in other work" if len(parents[commit]) > 1
                   else "other commits are mixed in with the session's")
        line.insert(0, commit)
        commit = (parents[commit] or [None])[0]
    if commit is None:
        refuse("the session's first commit has no parent to start from")
    return line, commit


def is_test(path):
    *folders, name = path.split("/")
    return "test" in folders or "tests" in folders or any(
        fnmatch.fnmatch(name, pattern) for pattern in ("test_*.py", "*_test.py", "*.test.*", "*.spec.*"))


def split_fix(repo, base, last):
    changed = os.fsdecode(git(repo, "diff", "--name-only", "--no-renames", "-z", base, last)).split("\0")[:-1]
    if changed and git(repo, "status", "--porcelain", "--", *(f":(top,literal){p}" for p in changed)):
        refuse("uncommitted changes in files the session committed")
    tests = [p for p in changed if is_test(p)]
    code = [p for p in changed if not is_test(p)]
    if not tests:
        refuse("the commits change no tests")
    if not code:
        refuse("the commits change only tests")
    return tests, code


def session_commands(records, repo):
    """Every simple command the session gave Bash, as words, and the folder of the repo it ran in."""
    for r in records:
        content = (r.get("message") or {}).get("content")
        if r.get("type") != "assistant" or not isinstance(content, list):
            continue
        for block in content:
            if block.get("type") != "tool_use" or block.get("name") != "Bash":
                continue
            folder = r.get("cwd") or repo
            for part in re.split(r"&&|\|\||[;|\n]", block["input"].get("command", "")):
                try:
                    words = shlex.split(re.sub(r"\d?>+(?!=)\s*&?\S+", "", part))
                except ValueError:
                    continue  # a piece of a quoted string or a heredoc
                if words[:1] == ["cd"] and len(words) == 2:
                    folder = os.path.join(folder, os.path.expanduser(words[1]))
                elif words:
                    inside = os.path.relpath(folder, repo)
                    # outside the repo is most often another copy of it, and cd "$VAR" could be anywhere
                    yield words, "." if inside.startswith("..") or not os.path.isdir(folder) else inside


def names_a_test(args, files, folder):
    """Whether a runner given args runs one of files: by name, folder or pattern, or because args name no path."""
    paths = [os.path.normpath(a.split("::")[0]) for a in args if not a.startswith("-") and
             ("/" in a or "." in a or any(f.startswith(os.path.normpath(os.path.join(folder, a)) + "/") for f in files))]
    if not paths:
        return folder == "." or any(f.startswith(folder + "/") for f in files)
    # an absolute path is matched by how it ends, since it can be in another copy of the repo
    return any(f == p or p == "." or f.startswith(p + "/") or p.endswith("/" + f) or fnmatch.fnmatch(f, p)
               for p in (p if os.path.isabs(p) else os.path.normpath(os.path.join(folder, p)) for p in paths) for f in files)


def in_folder(folder, words, files=()):
    command = shlex.join([*words, *(os.path.relpath(f, folder) for f in files)])
    return command if folder == "." else f"cd {shlex.quote(folder)} && {command}"


def find_test_command(records, repo, last, tests):
    """The command that runs the test files, and whether the session ran it or it is a guess."""
    kept = set(os.fsdecode(git(repo, "ls-tree", "-r", "--name-only", "-z", last)).split("\0"))
    present = [t for t in tests if t in kept]
    python = [t for t in present if fnmatch.fnmatch(os.path.basename(t), "test_*.py") or t.endswith("_test.py")]
    script = [t for t in present if re.search(r"\.[cm]?[jt]sx?$", t)]
    script = [t for t in script if re.search(r"\.(test|spec)\.", os.path.basename(t))] or script
    pytest, node = ["python3", "-m", "pytest"], ["node", "--test"]

    ran = collections.Counter()
    for words, folder in session_commands(records, repo):
        pythonpath = []
        while words and (words[0] == "env" or re.match(r"\w+=", words[0])):
            # other variables are dropped: they can hold a key, and the task is meant to be shared
            if re.fullmatch(r"PYTHONPATH=[\w.-][\w./-]*(:[\w.-][\w./-]*)*", words[0]):
                pythonpath = ["env", words[0]]
            words = words[1:]
        programs = [os.path.basename(w) for w in words]
        at = programs.index("pytest") if "pytest" in programs else -1
        if python and (at == 0 or at > 0 and words[at - 1] in ("-m", "run")):
            if names_a_test(words[at + 1:], python, folder):
                ran[in_folder(folder, pythonpath + pytest, python)] += 1
        elif script and programs[:1] == ["node"] and "--test" in words:
            if names_a_test(words[words.index("--test") + 1:], script, folder):
                ran[in_folder(folder, node, script)] += 1
        elif words:
            shell = re.fullmatch(r"sh|bash|node|python[\d.]*", programs[0]) and len(words) > 1
            path = os.path.normpath(os.path.join(folder, words[1] if shell else words[0]))
            if path.removeprefix(repo + "/") in present:
                path = os.path.relpath(path.removeprefix(repo + "/"), folder)
                ran[in_folder(folder, [*pythonpath, re.sub(r"^python.*", "python3", programs[0]), path] if shell
                              else [os.path.join(".", path)])] += 1
    if ran:
        return ran.most_common(1)[0][0], "session"
    if python:
        return in_folder(".", pytest, python), "guessed"
    if script:
        return in_folder(".", node, script), "guessed"
    refuse("none of the changed test files can be run on its own")


def find_setup(records, repo, start):
    """The command that installs what the repo in start asks for and then what the session installed, or None.

    A package-lock.json needs none: forkd create installs from it.
    """
    names = os.listdir(start)
    steps = []
    requirements = sorted(fnmatch.filter(names, "requirements*.txt"))
    if requirements:
        steps.append(shlex.join(["pip", "install", *(word for name in requirements for word in ("-r", name))]))
    elif "pyproject.toml" in names:
        with open(os.path.join(start, "pyproject.toml"), encoding="utf-8", errors="replace") as f:
            if re.search(r"^\[(project|build-system)\]", f.read(), re.M):  # others only configure tools
                steps.append("pip install -e .")
    for words, folder in session_commands(records, repo):
        words = [os.path.basename(words[0]), *words[1:]]
        if re.fullmatch(r"python[\d.]*", words[0]) and words[1:2] == ["-m"]:
            words = words[2:]
        if not (re.fullmatch(r"pip[\d.]*", words[0]) and words[1:2] == ["install"] or
                words[0] == "npm" and words[1:2] in (["install"], ["i"], ["add"], ["ci"])):
            continue
        # packages by name and files of the repo: a URL can hold a key, and other paths are only on this Mac
        if "--dry-run" not in words and all(re.fullmatch(r"--?[\w-]+|(?!.*(://|\.\.))[\w@.][\w@./\[\],=<>~!*+-]*", word) for word in words[2:]):
            step = in_folder(folder, [re.sub(r"^pip.*", "pip", words[0]), *words[1:]])
            if step not in steps:
                steps.append(step)
    return " && ".join(steps) or None


def write_base(repo, base, last, tests, work, bundle):
    """Bundles one commit: base with the session's test changes. It has no parent, so no history leaves the repo."""
    git(work, "clone", "-q", "--shared", "--no-checkout", repo, "objects")
    copy = os.path.join(work, "objects")
    git(copy, "read-tree", base)
    git(copy, "apply", "--cached", "--whitespace=nowarn", stdin=diff(repo, base, last, tests))
    who = {f"GIT_{role}_{key}": value for role in ("AUTHOR", "COMMITTER")
           for key, value in (("NAME", "forkd"), ("EMAIL", "forkd@localhost"), ("DATE", "2000-01-01T00:00:00Z"))}
    commit = git_line(copy, "commit-tree", git_line(copy, "write-tree"), "-m", "base", env=who)
    git(copy, "update-ref", "refs/heads/forkd-task", commit)
    git(copy, "symbolic-ref", "HEAD", "refs/heads/forkd-task")
    git(copy, "bundle", "create", "-q", bundle, "HEAD", "refs/heads/forkd-task")


def check(base, test, fix, tests, setup=None):
    """Runs forkd check. Returns the fix's pass count, empty when forkd can't count the runner's passes, and why it failed."""
    args = [arg for t in tests for arg in ("--protect", t)]
    if setup:
        args += ["--setup", setup, *(arg for host in SETUP_HOSTS for arg in ("--setup-allow-host", host))]
    done = subprocess.run([FORKD, "check", base, "--test", test, "--fix", fix, *args, "--runs", "3"],
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    out = done.stdout.decode("utf-8", "replace")
    if done.returncode == 0:
        return re.search(r"^passes=(\d*)", out, re.M)[1], None
    last = out.strip().splitlines()[-1] if out.strip() else f"exit {done.returncode}"
    if "the setup command failed" in out:
        return "", f"the setup fails ({setup}): {last}"
    failed = [m[1] for m in re.finditer(r"^(?:FAIL|can't check) +(.*)", out, re.M)]
    if not failed:
        return "", f"forkd check: {last}"
    kept = re.search(r"^kept in (.*)", out, re.M)
    log = os.path.join(kept[1], "fix-1.log") if kept else ""
    if any(line.startswith("fix passes") for line in failed) and os.path.isfile(log):
        with open(log, encoding="utf-8", errors="replace") as f:
            text = f.read()
        missing = MISSING_MODULE.search(text)
        module = missing and (missing[1] or missing[2])
        in_repo = {part for f in os.fsdecode(git(base, "ls-files", "-z")).split("\0") for part in f.split("/")}
        if module and not {module, f"{module}.py"} & in_repo:
            return "", f"the tests need a module a clean copy doesn't have: {module} (forkd check: {failed[0]})"
        for need, pattern in CAUSES:
            if re.search(pattern, text):
                return "", f"the tests need {need} (forkd check: {failed[0]})"
    return "", f"forkd check: {failed[0]}"


def repo_name(repo):
    try:
        url = git_line(repo, "remote", "get-url", "origin")
    except RuntimeError:
        url = ""
    # a URL can carry a token, and a path says where the user keeps things
    return re.sub(r"://[^/]*@", "://", re.split(r"[?#]", url)[0]) if re.match(r"(https?|ssh)://|[\w.-]+@[\w.-]+:", url) \
        else os.path.basename(repo)


def convert(session, out, dry_run):
    records = read_session(session)
    repo = find_repo(records)
    commits, base = find_commits(records, repo)
    tests, code = split_fix(repo, base, commits[-1])
    prompt = find_prompt(records)
    test, source = find_test_command(records, repo, commits[-1], tests)
    session_id = next(r["sessionId"] for r in records if r.get("sessionId"))
    out = out or f"task-{session_id[:8]}"
    if not dry_run and os.path.exists(out):
        sys.exit(f"{out} already exists")

    with tempfile.TemporaryDirectory(prefix="forkd-trace.") as work:
        task = os.path.join(work, "task")
        os.mkdir(task)
        bundle, fix, start = (os.path.join(work, p) for p in ("task/base.bundle", "task/fix.patch", "base"))
        write_base(repo, base, commits[-1], tests, work, bundle)
        with open(fix, "wb") as f:
            f.write(diff(repo, base, commits[-1], code))
        git(work, "clone", "-q", bundle, start)
        setup = None
        passes, why = check(start, test, fix, tests)
        if why and "fix passes: failed" in why:
            # only a task that needs an install gets one, so the others don't depend on a registry
            setup = find_setup(records, repo, start)
            if setup:
                passes, why = check(start, test, fix, tests, setup)
        if why:
            refuse(why)
        fields = [("repo", repo_name(repo)), ("base_commit", base), ("commits", ",".join(commits)),
                  ("session_id", session_id), ("test", test), ("test_source", source), ("expect_passes", passes),
                  *([("setup", setup), *(("setup_allow_host", host) for host in SETUP_HOSTS)] if setup else []),
                  *(("protect", t) for t in tests)]
        with open(os.path.join(task, "task"), "w") as f:
            f.writelines(f"{key}={value}\n" for key, value in fields)
        with open(os.path.join(task, "prompt.txt"), "w", encoding="utf-8", errors="replace") as f:
            f.write(prompt)
        if not dry_run:
            shutil.copytree(task, out)
    print(f"accepted: {len(commits)} commits, {len(tests)} test files, {len(code)} others, test_source={source}, "
          f"expect_passes={passes}" + (f", setup={setup}" if setup else "") + ("" if dry_run else f", in {out}"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Turns a Claude Code session into a task forkd can grade.")
    parser.add_argument("session")
    parser.add_argument("--out")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if not os.path.isfile(args.session):
        parser.error(f"no session file {args.session}")
    convert(args.session, args.out, args.dry_run)

#!/usr/bin/env python3
"""Turns one Claude Code session into a task forkd can grade, or says in one line why it can't (M14-TRACES.md).

usage: python/trace_to_task.py SESSION.jsonl [--out DIR] [--dry-run]

Sessions are in ~/.claude/projects/. DIR is ./task-<start of the session id> by default and must not exist.
--dry-run does everything, forkd check included, but keeps nothing.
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

# text Claude Code puts in a person's message, and messages that are only a command, its output or a notice
INJECTED = re.compile(r"<(system-reminder|ide_opened_file|ide_selection|browser_instruction)\b.*?</\1>", re.S)
NOT_A_REQUEST = re.compile(r"<(command-|local-command-|bash-|task-notification)|\[Request interrupted")

# why a test fails in a clean copy without network, from its log
CAUSES = [
    ("a module a clean copy doesn't have", r"No module named|Cannot find (module|package) '[^./]"),
    ("network", r"ENOTFOUND|EAI_AGAIN|ENETUNREACH|ECONNREFUSED|getaddrinfo|[Cc]ould not resolve host|name resolution|"
                r"Network is unreachable"),
    ("a GPU", r"CUDA|nvidia-smi|MPS backend|No GPU"),
]


def refuse(why):
    sys.exit(f"refused: {why}")


def git(repo, *args, stdin=None, env=None):
    done = subprocess.run(["git", "-C", repo, *args], input=stdin, capture_output=True, env={**os.environ, **(env or {})})
    if done.returncode != 0:
        raise RuntimeError(f"git {args[0]}: {os.fsdecode(done.stderr).strip()}")
    return done.stdout


def git_line(repo, *args, **more):
    return os.fsdecode(git(repo, *args, **more)).strip()


def diff(repo, base, last, paths):
    # spelled out, since the user's git config can change what a diff looks like
    return git(repo, "diff", "--binary", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color",
               "--src-prefix=a/", "--dst-prefix=b/", base, last, "--", *(f":(top,literal){p}" for p in paths))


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


def find_commits(records, repo):
    """The commits made on the session's branch while it ran, oldest first, and the parent of the first."""
    branches = collections.Counter(r["gitBranch"] for r in records if r.get("gitBranch") not in (None, "", "HEAD"))
    if not branches:
        refuse("the session was on no branch")
    branch = branches.most_common(1)[0][0]
    try:
        log = git_line(repo, "log", "--first-parent", "--format=%H %at %P", f"refs/heads/{branch}", "--")
    except RuntimeError:
        refuse("the session's branch is gone")
    times = [datetime.datetime.fromisoformat(r["timestamp"].replace("Z", "+00:00")).timestamp()
             for r in records if r.get("timestamp")]
    rows = [line.split() for line in log.splitlines()]
    rows = [row for row in rows if int(min(times)) <= int(row[1]) <= max(times)][::-1]
    if not rows:
        refuse("no commits on the session's branch while it ran")
    if len(rows[0]) < 3:
        refuse("the session's first commit has no parent to start from")
    return [row[0] for row in rows], rows[0][2]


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


def session_commands(records):
    """Every simple command the session gave Bash, as words."""
    for r in records:
        content = (r.get("message") or {}).get("content")
        if r.get("type") != "assistant" or not isinstance(content, list):
            continue
        for block in content:
            if block.get("type") != "tool_use" or block.get("name") != "Bash":
                continue
            for part in re.split(r"&&|\|\||[;|\n]", block["input"].get("command", "")):
                try:
                    words = shlex.split(re.sub(r"\d?>+\s*&?\S+", "", part))
                except ValueError:
                    continue  # a piece of a quoted string or a heredoc
                if words:
                    yield words


def names_a_test(args, files, repo):
    """Whether a runner given args runs one of files: by name, folder or pattern, or because args name no path."""
    paths = [os.path.normpath(a.split("::")[0].removeprefix(repo + "/")) for a in args
             if not a.startswith("-") and ("/" in a or "." in a or any(f.startswith(a + "/") for f in files))]
    return not paths or any(p == "." or f == p or f.startswith(p + "/") or f.endswith("/" + p) or fnmatch.fnmatch(f, p)
                            for p in paths for f in files)


def find_test_command(records, repo, last, tests):
    """The command that runs the test files, and whether the session ran it or it is a guess."""
    kept = set(os.fsdecode(git(repo, "ls-tree", "-r", "--name-only", "-z", last)).split("\0"))
    present = [t for t in tests if t in kept]
    python = [t for t in present if fnmatch.fnmatch(os.path.basename(t), "test_*.py") or t.endswith("_test.py")]
    script = [t for t in present if re.search(r"\.[cm]?[jt]sx?$", t)]
    script = [t for t in script if re.search(r"\.(test|spec)\.", os.path.basename(t))] or script
    pytest = shlex.join(["python3", "-m", "pytest", *python])
    node = shlex.join(["node", "--test", *script])

    ran = collections.Counter()
    for words in session_commands(records):
        pythonpath = ""
        while words and re.match(r"\w+=", words[0]):
            # other variables are dropped: they can hold a key, and the task is meant to be shared
            if re.fullmatch(r"PYTHONPATH=[\w.][\w./:-]*", words[0]):
                pythonpath = words[0] + " "
            words = words[1:]
        programs = [os.path.basename(w) for w in words]
        at = programs.index("pytest") if "pytest" in programs else -1
        if python and (at == 0 or at > 0 and words[at - 1] in ("-m", "run")):
            if names_a_test(words[at + 1:], python, repo):
                ran[pythonpath + pytest] += 1
        elif script and programs[:1] == ["node"] and "--test" in words:
            if names_a_test(words[words.index("--test") + 1:], script, repo):
                ran[node] += 1
        elif programs[:1] and re.fullmatch(r"sh|bash|node|python[\d.]*", programs[0]) and len(words) > 1:
            path = os.path.normpath(words[1].removeprefix(repo + "/"))
            if path in present:
                ran[pythonpath + shlex.join([re.sub(r"^python.*", "python3", programs[0]), path])] += 1
        elif words and os.path.normpath(words[0].removeprefix(repo + "/")) in present:
            ran[shlex.join(["./" + os.path.normpath(words[0].removeprefix(repo + "/"))])] += 1
    if ran:
        return ran.most_common(1)[0][0], "session"
    if python:
        return pytest, "guessed"
    if script:
        return node, "guessed"
    refuse("no way to run the changed tests: the session ran none, and they are neither Python nor JavaScript")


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


def check(base, test, fix, tests):
    """Runs forkd check and returns the fix's pass count, empty when forkd can't count the runner's passes."""
    protect = [arg for t in tests for arg in ("--protect", t)]
    done = subprocess.run([FORKD, "check", base, "--test", test, "--fix", fix, *protect, "--runs", "3"],
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    out = done.stdout.decode("utf-8", "replace")
    if done.returncode == 0:
        return re.search(r"^passes=(\d*)", out, re.M)[1]
    failed = [m[1] for m in re.finditer(r"^(?:FAIL|can't check) +(.*)", out, re.M)]
    if not failed:
        refuse(f"forkd check: {out.strip().splitlines()[-1] if out.strip() else f'exit {done.returncode}'}")
    kept = re.search(r"^kept in (.*)", out, re.M)
    log = os.path.join(kept[1], "fix-1.log") if kept else ""
    if any(line.startswith("fix passes") for line in failed) and os.path.isfile(log):
        with open(log, encoding="utf-8", errors="replace") as f:
            text = f.read()
        for need, pattern in CAUSES:
            if re.search(pattern, text):
                refuse(f"the tests need {need} (forkd check: {failed[0]})")
    refuse(f"forkd check: {failed[0]}")


def repo_name(repo):
    try:
        url = git_line(repo, "remote", "get-url", "origin")
    except RuntimeError:
        url = ""
    # a URL can carry a token, and a path says where the user keeps things
    return re.sub(r"://[^/@]*@", "://", url) if re.match(r"\w+://|[\w.-]+@[\w.-]+:", url) else os.path.basename(repo)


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
        passes = check(start, test, fix, tests)
        fields = [("repo", repo_name(repo)), ("base_commit", base), ("commits", ",".join(commits)),
                  ("session_id", session_id), ("test", test), ("test_source", source), ("expect_passes", passes),
                  *(("protect", t) for t in tests)]
        with open(os.path.join(task, "task"), "w") as f:
            f.writelines(f"{key}={value}\n" for key, value in fields)
        with open(os.path.join(task, "prompt.txt"), "w") as f:
            f.write(prompt)
        if not dry_run:
            shutil.copytree(task, out)
    print(f"accepted: {len(commits)} commits, {len(tests)} test files, {len(code)} others, test_source={source}, "
          f"expect_passes={passes}" + ("" if dry_run else f", in {out}"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Turns a Claude Code session into a task forkd can grade.")
    parser.add_argument("session")
    parser.add_argument("--out")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    convert(args.session, args.out, args.dry_run)

"""Makes git repos and Claude Code session files for tests/trace/run.sh. usage: sessions.py DIR

DIR/<name>.jsonl is a session in the repo DIR/<name>.
"""

import json
import os
import subprocess
import sys

DIR = os.path.realpath(sys.argv[1])
BUG, FIXED = "module.exports.add = (a, b) => a - b;\n", "module.exports.add = (a, b) => a + b;\n"
TEST = """const test = require('node:test'), assert = require('node:assert');
test('two and three', () => assert.strictEqual(require('../src').add(2, 3), 5));
test('one and one', () => assert.strictEqual(require('../src').add(1, 1), 2));
"""
PASSING = "require('node:test')('zero', () => require('node:assert').strictEqual(require('../src').add(0, 0), 0));\n"


def commit(name, hour, files):
    repo = os.path.join(DIR, name)
    for path, text in files.items():
        full = os.path.join(repo, path)
        if text is None:
            os.remove(full)
            continue
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w") as f:
            f.write(text)
    git(name, "add", "-A")
    # the committer's time is outside every session, as after a rebase: only the author's counts
    git(name, "commit", "-qm", f"at {hour}", GIT_AUTHOR_DATE=f"2026-01-01T{hour}:00:00Z", GIT_COMMITTER_DATE="2026-02-01T00:00:00Z")


def git(name, *args, **env):
    subprocess.run(["git", "-C", os.path.join(DIR, name), "-c", "user.name=t", "-c", "user.email=t@localhost", *args],
                   check=True, env={**os.environ, **env})


def repo(name, files):
    os.makedirs(os.path.join(DIR, name))
    git(name, "init", "-q", "-b", "main")
    commit(name, "08", files)


def person(text, **more):
    return {"type": "user", "origin": {"kind": "human"}, "message": {"role": "user", "content": text}, **more}


def ran(command):
    return {"type": "assistant", "message": {"content": [{"type": "tool_use", "name": "Bash", "input": {"command": command}}]}}


def edited(path):
    return {"type": "assistant", "message": {"content": [{"type": "tool_use", "name": "Edit", "input": {"file_path": path}}]}}


def session(name, *records, files=("src.js", "test/add.test.js")):
    """A session on main from 09:00 to 17:00 that edited files."""
    records = [edited(os.path.join(DIR, name, path)) for path in files] + list(records)
    common = {"cwd": os.path.join(DIR, name), "gitBranch": "main", "sessionId": f"{name}-0000"}
    with open(os.path.join(DIR, f"{name}.jsonl"), "w") as f:
        f.write(json.dumps({"type": "file-history-snapshot", "snapshot": {}}) + "\n")
        for i, record in enumerate(records):
            hour = "17" if i == len(records) - 1 else "09"
            f.write(json.dumps({**common, "timestamp": f"2026-01-01T{hour}:00:00.500Z", **record}) + "\n")
        f.write('{"type": "assistant", "mess')  # cut off, as in a session still being written


ASK = person("add() is wrong, fix it")

# two commits in the session, with one before it and one after it
repo("valid", {"src.js": BUG, "old.txt": "secret of the past\n"})
commit("valid", "08", {"old.txt": None})
commit("valid", "10", {"test/add.test.js": TEST})
commit("valid", "11", {"src.js": FIXED})
commit("valid", "18", {"src.js": FIXED + "// later\n"})
git("valid", "remote", "add", "origin", "https://user:to@ken@example.com/me/calc.git?private_token=abc")
session("valid",
        person("<command-name>/clear</command-name>\n<command-message>clear</command-message>", origin=None),
        person("<local-command-stdout>done</local-command-stdout>", origin=None),
        person("<bash-input>ls</bash-input>"),
        person("a caveat", isMeta=True),
        person("a background task ended", origin={"kind": "task-notification"}),
        person("what a subagent was told", isSidechain=True),
        person([{"type": "tool_result", "tool_use_id": "x", "content": "tool output"}], origin=None),
        person("<system-reminder>be good</system-reminder>"),
        person([{"type": "text", "text": "<ide_opened_file>src.js</ide_opened_file>"},
                {"type": "text", "text": '<pasted_content id="1">\nadd() is wrong\n</pasted_content>\nfix it'}]),
        person("and now something else"),
        ran("pytest -q"),
        ran("node --test test/other.test.js"),
        ran("cd /x && API_KEY=k node --test --test-reporter=tap test/*.test.js 2>&1 | tail -5"),
        ran("echo \"it's"))

repo("nocommits", {"src.js": BUG})
commit("nocommits", "18", {"src.js": FIXED, "test/add.test.js": TEST})
session("nocommits", ASK, ran("node --test"))

repo("passing", {"src.js": BUG})
commit("passing", "10", {"src.js": FIXED, "test/zero.test.js": PASSING})
session("passing", ASK, ran("node --test"))

repo("onlytests", {"src.js": BUG})
commit("onlytests", "10", {"test/add.test.js": TEST})
session("onlytests", ASK, ran("node --test"), files=["test/add.test.js"])

repo("notests", {"src.js": BUG})
commit("notests", "10", {"src.js": FIXED})
session("notests", ASK, ran("node --test"))

repo("guessed", {"calc.py": "def add(a, b): return a - b\n", ".gitignore": "__pycache__/\n.pytest_cache/\n"})
commit("guessed", "10", {"calc.py": "def add(a, b): return a + b\n",
                         "tests/test_calc.py": "from calc import add\n\ndef test_add(): assert add(2, 3) == 5\n"})
session("guessed", ASK, ran("git status"), files=["calc.py"])

repo("dirty", {"src.js": BUG})
commit("dirty", "10", {"src.js": FIXED, "test/add.test.js": TEST})
with open(os.path.join(DIR, "dirty", "src.js"), "a") as f:
    f.write("// not committed\n")
session("dirty", ASK, ran("node --test"))

repo("network", {"src.js": BUG})
commit("network", "10", {"src.js": FIXED, "test/net.test.js":
       "require('node:test')('net', async () => { require('../src'); await require('node:dns/promises').lookup('example.com'); });\n"})
session("network", ASK, ran("node --test"))

PYBUG, PYFIXED = "def add(a, b): return a - b\n", "def add(a, b): return a + b\n"
PYTEST = "from calc import add\n\ndef test_add(): assert add(2, 3) == 5\n"

repo("folder", {"backend/calc.py": PYBUG, ".gitignore": "__pycache__/\n.pytest_cache/\n"})
commit("folder", "10", {"backend/calc.py": PYFIXED, "backend/tests/test_calc.py": PYTEST})
git("folder", "remote", "add", "origin", "file:///Users/someone/private/calc.git")
git("folder", "config", "diff.context", "0")
session("folder", person("fix add \ud83d"), ran("cd backend && env PYTHONPATH=. KEY=k pytest tests/test_calc.py"),
        ran("cd backend && env PYTHONPATH=. pytest -q"), ran("PYTHONPATH=.:/Users/someone/lib pytest backend/tests"), files=["backend/calc.py"])

repo("mixed", {"src.js": BUG})
commit("mixed", "10", {"test/add.test.js": TEST})
commit("mixed", "07", {"src.js": BUG + "// older work\n"})
commit("mixed", "11", {"src.js": FIXED})
session("mixed", ASK, ran("node --test"))

repo("merge", {"src.js": BUG})
git("merge", "checkout", "-qb", "other")
commit("merge", "07", {"other.js": "// older work\n"})
git("merge", "checkout", "-q", "main")
commit("merge", "10", {"src.js": FIXED, "test/add.test.js": TEST})
git("merge", "merge", "-q", "--no-ff", "-m", "merge", "other", GIT_AUTHOR_DATE="2026-01-01T11:00:00Z")
commit("merge", "12", {"src.js": FIXED + "// more\n"})
session("merge", ASK, ran("node --test"))

repo("cuda", {"src.js": BUG})
commit("cuda", "10", {"src.js": FIXED, "test/cuda.test.js": "require('node:test')('names the CUDA backend', () => { throw new Error('no'); });\n"})
session("cuda", ASK, ran("node --test"))

# test scripts, for which no command can be guessed. run.sh makes DIR the home folder
repo("tilde", {"sub/src.sh": "exit 1\n"})
commit("tilde", "10", {"sub/src.sh": "exit 0\n", "sub/tests/run.sh": "sh src.sh\n"})
session("tilde", ASK, ran("cd ~/tilde/sub && sh tests/run.sh"), files=["sub/src.sh"])

repo("variable", {"src.sh": "exit 1\n"})
commit("variable", "10", {"src.sh": "exit 0\n", "tests/run.sh": "sh src.sh\n"})
session("variable", ASK, ran('cd "$REPO" && sh tests/run.sh'), files=["src.sh"])

repo("module", {"calc.py": PYBUG})
commit("module", "10", {"calc.py": PYFIXED, "test_calc.py": "import nosuchmodule\n" + PYTEST})
session("module", ASK, ran("pytest"), files=["calc.py"])

repo("data", {"src.js": BUG, "test/run.test.js": TEST})
commit("data", "10", {"src.js": FIXED, "test/cases.json": "[]\n"})
session("data", ASK, ran("node --test"))

# the session's commits are on a branch that isn't checked out, made in a worktree that is gone. While it ran, someone
# else committed to main and to a third branch, and a stash holds the session's file
repo("branch", {"src.js": BUG, "docs.md": "docs\n"})
git("branch", "checkout", "-qb", "fix")
commit("branch", "10", {"src.js": FIXED, "test/add.test.js": TEST})
commit("branch", "11", {"src.js": FIXED + "// checked\n"})
git("branch", "checkout", "-q", "main")
commit("branch", "12", {"docs.md": "better docs\n"})
git("branch", "checkout", "-qb", "third")
commit("branch", "13", {"docs.md": "other docs\n"})
git("branch", "checkout", "-q", "main")
with open(os.path.join(DIR, "branch", "src.js"), "a") as f:
    f.write("// stashed\n")
git("branch", "stash", "-q", GIT_AUTHOR_DATE="2026-01-01T14:00:00Z")
session("branch", ASK, edited("/gone/worktree/src.js"), ran("node --test"), files=[])

# a line of commits to the same file on another branch is longer than the session's own
repo("ownfirst", {"src.js": BUG})
git("ownfirst", "checkout", "-qb", "other")
for n in ("10", "11", "12"):
    commit("ownfirst", n, {"src.js": BUG + f"// {n}\n", "test/other.test.js": TEST})
git("ownfirst", "checkout", "-q", "main")
commit("ownfirst", "13", {"src.js": FIXED, "test/add.test.js": TEST})
session("ownfirst", ASK, ran("node --test"))

repo("others", {"src.js": BUG, "docs.md": "docs\n"})
git("others", "checkout", "-qb", "theirs")
commit("others", "10", {"docs.md": "better docs\n", "test/add.test.js": TEST})
session("others", ASK, ran("node --test"), files=["src.js"])

repo("gpu", {"src.js": BUG})
commit("gpu", "10", {"src.js": FIXED, "test/gpu.test.js":
       "require('node:test')('gpu', () => { throw new Error('No CUDA GPUs are available'); });\n"})
session("gpu", ASK, ran("node --test"))

# tests that need an install: from requirements.txt, pyproject.toml and what the session ran, or a package-lock.json
IGNORE = "__pycache__/\n.pytest_cache/\nnode_modules/\n*.egg-info/\n"
USES_TOOLZ = "import toolz\n"
repo("requirements", {"calc.py": USES_TOOLZ + PYBUG, "requirements.txt": "toolz==1.0.0\n", ".gitignore": IGNORE})
commit("requirements", "10", {"calc.py": USES_TOOLZ + PYFIXED, "test_calc.py": PYTEST})
session("requirements", ASK, ran("pytest"), files=["calc.py"])

repo("pyproject", {"src/calc/__init__.py": PYBUG, ".gitignore": IGNORE, "pyproject.toml":
     '[build-system]\nrequires = ["setuptools"]\nbuild-backend = "setuptools.build_meta"\n[project]\nname = "calc"\nversion = "1"\n'})
commit("pyproject", "10", {"src/calc/__init__.py": PYFIXED, "test_calc.py": PYTEST})
session("pyproject", ASK, ran("pytest"), files=["src/calc/__init__.py"])

LEFT_PAD = {"name": "npm", "lockfileVersion": 3, "packages": {"": {"dependencies": {"left-pad": "1.3.0"}}, "node_modules/left-pad":
      {"version": "1.3.0", "resolved": "https://registry.npmjs.org/left-pad/-/left-pad-1.3.0.tgz"}}}
repo("npm", {"src.js": "require('left-pad');\n" + BUG, ".gitignore": IGNORE, "package.json": '{"dependencies": {"left-pad": "1.3.0"}}\n',
             "package-lock.json": json.dumps(LEFT_PAD)})
commit("npm", "10", {"src.js": "require('left-pad');\n" + FIXED, "test/add.test.js": TEST})
session("npm", ASK, ran("node --test"))

repo("npminstall", {"src.js": "require('left-pad');\n" + BUG, ".gitignore": IGNORE})
commit("npminstall", "10", {"src.js": "require('left-pad');\n" + FIXED, "test/add.test.js": TEST})
session("npminstall", ASK, ran("npm install --no-save left-pad@1.3.0 && node --test"))

repo("installed", {"calc.py": USES_TOOLZ + PYBUG, ".gitignore": IGNORE})
commit("installed", "10", {"calc.py": USES_TOOLZ + PYFIXED, "test_calc.py": PYTEST})
session("installed", ASK, ran("pip install --index-url https://me:key@example.com/simple toolz"), ran("pip install /Users/someone/lib"),
        ran("pip install --dry-run -e ."),
        ran(".venv/bin/python -m pip install -q 'toolz>=1.0' 2>&1 | tail -1"), ran("pytest"), files=["calc.py"])

repo("badsetup", {"calc.py": USES_TOOLZ + PYBUG, "requirements.txt": "toolz==0.0.0.1\n", ".gitignore": IGNORE})
commit("badsetup", "10", {"calc.py": USES_TOOLZ + PYFIXED, "test_calc.py": PYTEST})
session("badsetup", ASK, ran("pytest"), files=["calc.py"])

session("gone", ASK, ran("node --test"))

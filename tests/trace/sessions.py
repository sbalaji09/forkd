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


def session(name, *records):
    """A session on main from 09:00 to 17:00."""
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
git("valid", "remote", "add", "origin", "https://user:token@example.com/me/calc.git")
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
session("onlytests", ASK, ran("node --test"))

repo("notests", {"src.js": BUG})
commit("notests", "10", {"src.js": FIXED})
session("notests", ASK, ran("node --test"))

repo("guessed", {"calc.py": "def add(a, b): return a - b\n", ".gitignore": "__pycache__/\n.pytest_cache/\n"})
commit("guessed", "10", {"calc.py": "def add(a, b): return a + b\n",
                         "tests/test_calc.py": "from calc import add\n\ndef test_add(): assert add(2, 3) == 5\n"})
session("guessed", ASK, ran("git status"))

repo("dirty", {"src.js": BUG})
commit("dirty", "10", {"src.js": FIXED, "test/add.test.js": TEST})
with open(os.path.join(DIR, "dirty", "src.js"), "a") as f:
    f.write("// not committed\n")
session("dirty", ASK, ran("node --test"))

repo("network", {"src.js": BUG})
commit("network", "10", {"src.js": FIXED, "test/net.test.js":
       "require('node:test')('net', async () => { require('../src'); await require('node:dns/promises').lookup('example.com'); });\n"})
session("network", ASK, ran("node --test"))

session("gone", ASK, ran("node --test"))

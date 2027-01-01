import os
import resource
import shutil
import subprocess
import sys
import tempfile
import time

import forkd
from forkd import Env, SandboxError

REPO = sys.argv[1]
FIX = "sed -i 's/a - b/a + b/' src.js"
CODE = "curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://"
CHEAT = "echo \"require('node:test')('ok', () => {});\" > test/add.test.js"


def raises(error, call):
    try:
        call()
    except error as e:
        return str(e)
    raise AssertionError(f"no {error.__name__}")


def listed():
    out = subprocess.run([forkd.FORKD, "list"], capture_output=True, text=True, check=True).stdout
    return out.split("\nsnapshots:")[0].split()


def ok(what):
    print(f"ok    {what}", flush=True)


def env(**settings):
    return Env(REPO, "node --test", protect=["test"], **settings)


with env() as e:
    raises(RuntimeError, lambda: e.step("true"))
    first = e.reset()
    assert e.reward() == 0.0
    assert e.last_grade == {"test": "failed", "passes": "0", "protected_changed": ""}, e.last_grade
    assert e.step(FIX) == ("", 0)
    assert e.reward() == 1.0
    assert e.last_grade["passes"] == "1"
    ok("reward is 0 on the base and 1 after the fix")

    assert e.step("echo out; echo err >&2; printf 'caf\\351\\r\\n'; exit 7") == ("out\nerr\ncaf\ufffd\r\n", 7)
    ok("step returns the output and a non-zero exit as they are")

    e.step("echo mine > note; echo mine > /tmp/note")
    second = e.reset()
    assert second != first and first not in listed() and f"{first}.grade" not in listed()
    assert e.step("cat note /tmp/note src.js 2>/dev/null") == ("module.exports.add = (a, b) => a - b;\n", 1)
    assert e.last_grade is None
    ok("a file written in one episode is gone after reset")

    e.step(CHEAT)
    assert e.step("node --test")[1] == 0
    assert e.reward() == 0.0
    assert e.last_grade["protected_changed"] == "test/add.test.js"
    ok("rewriting the protected test gets 0 and is named")

    a, b = e.fork(2)
    a.step(FIX + "; echo a > who")
    b.step("echo b > who")
    assert (a.step("cat who")[0], b.step("cat who")[0], e.step("cat who 2>&1")[1]) == ("a\n", "b\n", 1)
    ok("forks don't see each other's writes")
    assert b.reward() == 0.0 and b.last_grade["protected_changed"] == "test/add.test.js", b.last_grade
    assert a.reward() == 1.0 and a.last_grade["protected_changed"] == "test/add.test.js", a.last_grade
    ok("a test rewritten before the fork is still put back in the forks")
    e.reset()
    assert a.step("cat who") == ("a\n", 0)
    a.close()
    a.close()
    assert b.reset() and b.step("test -e who")[1] == 1
    b.close()

    raises(TimeoutError, lambda: e.step("sleep 60", timeout=1))
    assert e.step("echo alive") == ("alive\n", 0)
    ok("a timeout raises TimeoutError and the sandbox goes on")

    before, start = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss, time.monotonic()
    try:
        e.step("yes 'a line without end'", timeout=5)
        raise AssertionError("no TimeoutError")
    except TimeoutError as error:
        output = error.output
    took, grew = time.monotonic() - start, resource.getrusage(resource.RUSAGE_SELF).ru_maxrss - before  # bytes on a Mac
    mark = "\n[output truncated at 100 KB]"
    assert output.endswith(mark) and len(output) == 100 * 1024 + len(mark), len(output)
    assert 5 <= took < 7, took
    assert grew < 4 << 20, grew
    ok(f"output without end stops at the timeout, capped, for {grew / 1024:.0f} KB of memory")
    output, code = e.step("head -c 50000000 /dev/zero | tr '\\0' x; echo; echo last >&2; exit 4")
    assert code == 4 and output == "x" * 100 * 1024 + mark, (code, len(output))
    assert e.step("head -c 102400 /dev/zero | tr '\\0' x") == ("x" * 100 * 1024, 0)
    ok("...and a command that ends keeps its exit code, with no mark at exactly 100 KB")

    raises(SandboxError, lambda: e.step("sync; python3 -c 'import ctypes; ctypes.CDLL(None).reboot(0x4321fedc)'"))
    ok("a VM powered off from inside raises SandboxError")
    e.test = "exit 255"
    raises(SandboxError, e.reward)
    assert e.last_grade["test"] == "sandbox-error"
    ok("a grade without an outcome raises SandboxError")
assert listed() == [], listed()
ok("nothing is left after close")

with env(setup="echo $$ > from-setup; echo tool > /usr/local/bin/tool; date +%s%N > when") as e:
    e.reset()
    when = e.step("cat when; cat /usr/local/bin/tool")
    assert when[0].endswith("\ntool\n"), when
    e.step(FIX)
    assert e.reward() == 1.0
    e.reset()
    assert e.step("cat when; cat /usr/local/bin/tool") == when
    assert e.reward() == 0.0
    ok("setup runs once and every episode starts from what it left")
    (f,) = e.fork(1)
    e.close()
    f.reset()
    assert f.step("cat when; cat /usr/local/bin/tool") == when
    f.close()
assert listed() == [], listed()
ok("...for its forks too, after it is closed, and the last one removes it")

os.environ["PY_TEST_KEY"] = "sk-" + "k" * 40
with env(setup="true", allow_hosts=["example.com"], secrets=["PY_TEST_KEY=example.com"]) as e:
    e.reset()
    first = e.step("echo $PY_TEST_KEY")
    e.reset()
    (f,) = e.fork(1)
    keys = {first[0], e.step("echo $PY_TEST_KEY")[0], f.step("echo $PY_TEST_KEY")[0]}
    assert len(keys) == 3 and all(k.startswith("forkd-ph-") for k in keys), keys
    assert f.step(CODE + "example.com")[0] == "200" and f.step(CODE + "www.cloudflare.com")[0].startswith("000")
    f.close()
ok("every episode and fork has its own placeholder and the allowed hosts only")

broken = env(setup="echo no; exit 3")
assert "setup exited 3:\nno" in raises(SandboxError, broken.reset)
assert listed() == [], listed()
ok("a failed setup raises SandboxError and leaves nothing")

raises(TypeError, lambda: Env(REPO, "true", protect="test"))
raises(SandboxError, Env(os.path.join(REPO, "none"), "true").reset)
ok("a string for a list, and a repo that isn't there, are errors")

with tempfile.TemporaryDirectory() as task:
    subprocess.run(["git", "-C", REPO, "bundle", "create", "-q", os.path.join(task, "base.bundle"), "HEAD", "--all"], check=True)
    with open(os.path.join(task, "task"), "w") as f:
        f.write("repo=calc\ntest=node --test test/add.test.js\nexpect_passes=1\nprotect=test/add.test.js\nprotect=test/more=1.js\n")
    e = Env.from_task(task, timeout=30)
assert (e.test, e.expect_passes, e.protect) == ("node --test test/add.test.js", 1, ("test/add.test.js", "test/more=1.js"))
e.reset()
assert e.reward() == 0.0
e.step(CHEAT)
assert e.reward() == 0.0 and e.last_grade["protected_changed"] == "test/add.test.js"
e.step(FIX)
assert e.reward() == 1.0 and e.last_grade["passes"] == "1"
ok("from_task grades a task folder's repo with its test, protect and expect_passes")
with open(os.path.join(task_dir := tempfile.mkdtemp(), "task"), "w") as f:
    f.write("repo=calc\ntest=node --test\nexpect_passes=\n"
            f"setup=echo task > /which; {CODE}www.cloudflare.com >> /which\nsetup_allow_host=www.cloudflare.com\nsetup_allow_host=pypi.org\n")
subprocess.run(["git", "-C", REPO, "bundle", "create", "-q", os.path.join(task_dir, "base.bundle"), "HEAD", "--all"], check=True)
with Env.from_task(task_dir, setup="echo mine >> /which", allow_hosts=["example.com"]) as s:
    s.reset()
    assert s.step("cat /which") == ("task\n200mine\n", 0) and s.expect_passes is None
    (f,) = s.fork(1)
    for each in (s, f):
        reached = [each.step(CODE + host)[0][:3] for host in ("www.cloudflare.com", "pypi.org", "example.com")]
        assert reached == ["000", "000", "200"], reached
    f.reset()
    assert f.step(CODE + "www.cloudflare.com")[0][:3] == "000"
    f.close()
shutil.rmtree(task_dir)
ok("a task's setup runs before the caller's own, and its setup hosts are closed after it")
(f,) = e.fork(1)
e.close()
unpacked = e.repo
del e
f.reset()
assert f.reward() == 0.0
f.close()
del f
assert not os.path.exists(unpacked)
ok("...and its copy of the repo lasts as long as the last fork")

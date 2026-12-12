"""~/forkd-bench/venv/bin/python bench/harbor/test_forkd_scan.py   (forkd_env imports harbor)"""

import asyncio
import os
import subprocess
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).parent))
import forkd_env
from forkd_env import _contains_any, _pinned_version, _snapshot_leaks
from setup_wait import Setup

KEY = b"sk-test-" + b"k" * 40
CHUNK = 8 << 20

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)

    def write(name: str, data: bytes) -> Path:
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    assert not _contains_any(write("clean", b"x" * (3 * CHUNK)), [KEY])
    assert _contains_any(write("start", KEY + b"x" * CHUNK), [KEY])
    assert _contains_any(write("end", b"x" * CHUNK + KEY), [KEY])
    # every split of the value across the first chunk edge
    for cut in (1, len(KEY) // 2, len(KEY) - 1):
        assert _contains_any(write(f"edge{cut}", b"x" * (CHUNK - cut) + KEY + b"y" * 9), [KEY]), cut
    assert not _contains_any(write("partial", b"x" * (CHUNK - 5) + KEY[:5] + b"y" * 9), [KEY])

    os.environ["ANTHROPIC_API_KEY"] = KEY.decode()
    write("snap/root.img", b"\0" * 1000)
    write("snap/workspace/a/log", b"nothing here")
    assert _snapshot_leaks(root / "snap") == []
    write("snap/workspace/a/leak", b"token " + KEY)
    assert _snapshot_leaks(root / "snap") == ["workspace/a/leak"]
    write("snap/root.img", b"\0" * 10 + KEY)
    assert _snapshot_leaks(root / "snap") == ["root.img", "workspace/a/leak"]
    del os.environ["ANTHROPIC_API_KEY"]
    assert _snapshot_leaks(root / "snap") == []

agent = lambda **kw: SimpleNamespace(kwargs=kw)
assert _pinned_version(agent(version="2.1.337")) == "2.1.337"
assert _pinned_version(agent(version="latest")) is None
assert _pinned_version(agent()) is None
assert _pinned_version(agent(version=2)) is None

os.environ["ANTHROPIC_API_KEY"] = KEY.decode()
assert forkd_env._secret_args() == ["--secret", "ANTHROPIC_API_KEY"]
del os.environ["ANTHROPIC_API_KEY"]
assert forkd_env._secret_args() == []

# credentials that reach the guest raw: anything credential-named that is not a registered secret's value
os.environ["ANTHROPIC_API_KEY"] = KEY.decode()
raw = forkd_env._raw_credentials(
    {"ANTHROPIC_API_KEY": KEY.decode(), "OPENAI_API_KEY": "sk-o", "hf_token": "hf-x", "SSH_AUTH_SOCK": "/s", "PATH": "/bin", "DB_PASSWORD": ""}
)
assert raw == {"sk-o", "hf-x", "/s"}, raw

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    os.environ["FORKD_HOME"] = tmp
    (root / "snap").mkdir()
    (root / "snap" / "root.img").write_bytes(b"\0" * 10 + b"sk-o" + b"\0")
    assert _snapshot_leaks(root / "snap") == []
    assert _snapshot_leaks(root / "snap", {"sk-o"}) == ["root.img"]

    # the keep decision, with forkd stubbed out: a checkpoint of a pinned pair's builder
    calls = []

    async def fake_run(*args, check=True):
        calls.append(args[1:3])
        if args[1] == "checkpoint":
            (root / "snapshots" / args[4]).mkdir(parents=True, exist_ok=True)
        return SimpleNamespace(return_code=0, stdout="", stderr="")

    forkd_env._run = fake_run
    cls = forkd_env.ForkdEnvironment
    event = SimpleNamespace(config=SimpleNamespace(trial_name="t"))
    sandbox = forkd_env._sandbox_name("t")

    def checkpoint(name: str, creds: set[str]):
        snap = root / "snapshots" / name
        cls._setups.clear(); cls._kept.clear(); cls._locks.clear(); cls._setup_creds.clear()
        cls._setups[name] = Setup(builder=sandbox)
        cls._kept.add(name)
        cls._locks[name] = forkd_env._try_lock(name)
        if creds:
            cls._setup_creds[sandbox] = creds
        asyncio.run(forkd_env.SetupSnapshots()._checkpoint(event))
        return snap, name in cls._kept, (snap / "scanned-clean").exists(), name in cls._locks

    assert checkpoint("clean", set()) == (root / "snapshots/clean", True, True, False)  # kept, marked, lock released
    snap, kept, marked, locked = checkpoint("rawcred", {"sk-o"})
    assert (kept, marked, locked) == (False, False, True) and cls._setups["rawcred"].ready  # job-only, lock held to job end
    del os.environ["ANTHROPIC_API_KEY"]
    snap, kept, marked, locked = checkpoint("noneedle", set())
    assert (kept, marked) == (False, False)
    os.environ["ANTHROPIC_API_KEY"] = KEY.decode()
    cls._setups.clear(); cls._kept.clear()

    # a trial that is building records the raw credentials it passes in; one that is not, or a registered value, adds nothing
    cls._setup_creds.clear()
    cls._setups["x"] = Setup(builder=sandbox)
    env = object.__new__(cls)
    env._sandbox = sandbox
    env._note_credentials({"OPENAI_API_KEY": "sk-o", "ANTHROPIC_API_KEY": KEY.decode(), "HOME": "/root"})
    assert cls._setup_creds == {sandbox: {"sk-o"}}
    cls._setup_creds.clear()
    env._sandbox = "someone-else"
    env._note_credentials({"OPENAI_API_KEY": "sk-o"})
    assert cls._setup_creds == {}
    cls._setups.clear()

    # a credential of this process's environment reaching the guest by any route makes the snapshot not keepable
    saved = dict(os.environ)
    for k in forkd_env._environ_credentials():
        del os.environ[k]
    os.environ["OPENAI_API_KEY"] = "sk-openai-secret"
    os.environ["NOTE_TOKEN"] = "short"
    os.environ["HOME_DIR_PATH"] = "/Users/someone/long-path"
    needles = forkd_env._environ_credentials()
    assert needles == {"OPENAI_API_KEY": "sk-openai-secret"}, needles
    (root / "snap" / "root.img").write_bytes(b"\0" * 10 + b"sk-openai-secret")
    assert _snapshot_leaks(root / "snap") == ["root.img"]

    def noted(call) -> bool:
        cls._setup_creds.clear()
        cls._setups["x"] = Setup(builder=sandbox)
        call()
        cls._setups.clear()
        return bool(cls._setup_creds)

    env._sandbox = sandbox
    up = root / "up"; up.mkdir()
    (up / "a.txt").write_text("export OPENAI_API_KEY=sk-openai-secret\n")
    (root / "clean.txt").write_text("nothing")
    (root / "link").symlink_to(up / "a.txt")
    assert noted(lambda: env._note_credentials({"HOME": "/root"}, "echo 'export K=sk-openai-secret' >> ~/.bashrc", ""))
    assert noted(lambda: env._note_credentials({"HOME": "/root"}, "ls", "/work/sk-openai-secret"))
    assert noted(lambda: env._note_upload(up / "a.txt"))
    assert noted(lambda: env._note_upload(up))
    assert not noted(lambda: env._note_upload(root / "link"))
    assert not noted(lambda: env._note_upload(root / "clean.txt"))
    assert not noted(lambda: env._note_credentials({"HOME": "/root"}, f"echo {KEY.decode()}", ""))  # registered: forkd swaps it
    assert not noted(lambda: env._note_credentials({"HOME": "/root"}, "echo short", "/w"))
    assert not noted(lambda: env._note_credentials({"HOME": "/root"}, "echo /Users/someone/long-path", ""))
    os.environ.clear(); os.environ.update(saved)

    # a second process cannot take a name this one holds, and can once it is released
    fd = forkd_env._try_lock("pair")
    other = [sys.executable, "-c", "import sys; sys.path.insert(0, %r); import forkd_env; fd = forkd_env._try_lock('pair'); print(fd is None)" % str(Path(__file__).parent)]
    assert subprocess.run(other, capture_output=True, text=True).stdout.strip() == "True"
    os.close(fd)
    assert subprocess.run(other, capture_output=True, text=True).stdout.strip() == "False"

    # an image rebuilt under the same file name is a different pair
    img = root / "t-abc.img"
    img.write_bytes(b"a")
    d1 = forkd_env._reuse_digest(img, "k", "1.2.3")
    assert d1 == forkd_env._reuse_digest(img, "k", "1.2.3") != forkd_env._reuse_digest(img, "k", "1.2.4")
    img.write_bytes(b"bb")
    assert forkd_env._reuse_digest(img, "k", "1.2.3") != d1
    os.utime(img, ns=(1, 1))
    assert forkd_env._reuse_digest(img, "k", "1.2.3") not in (d1,)

print("ok")

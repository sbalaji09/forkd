"""~/forkd-bench/venv/bin/python bench/harbor/test_forkd_scan.py   (forkd_env imports harbor)"""

import os
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).parent))
import forkd_env
from forkd_env import _contains_any, _pinned_version, _snapshot_leaks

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
print("ok")

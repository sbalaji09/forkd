"""Environments for RL and evals on forkd sandboxes: reset, step, reward, fork.

    from forkd import Env

    with Env("~/code/my-app", "node --test test/*.test.js", protect=["test"]) as env:
        env.reset()
        output, code = env.step("sed -i 's/a - b/a + b/' src.js")
        print(env.reward())

Runs the forkd built in this repo. Start `forkd daemon` first: without it every step boots a VM of its own.
"""

from __future__ import annotations

import os
import secrets as random
import selectors
import subprocess
import tempfile
import time

FORKD = os.path.join(os.path.dirname(os.path.dirname(os.path.realpath(__file__))), "forkd")


OUTPUT_LIMIT = 100 * 1024  # bytes kept of each stream, as in forkd mcp


class SandboxError(Exception):
    """forkd or the sandbox failed, which says nothing about the command or the change."""


class Env:
    def __init__(self, repo, test, *, setup=None, protect=(), expect_passes=None, allow_hosts=(), setup_allow_hosts=(),
                 secrets=(), timeout=600):
        for name, value in (("protect", protect), ("allow_hosts", allow_hosts), ("setup_allow_hosts", setup_allow_hosts),
                            ("secrets", secrets)):
            if isinstance(value, str):
                raise TypeError(f"{name} takes a list of strings, not a string")
        self.repo, self.test, self.setup, self.expect_passes, self.timeout = repo, test, setup, expect_passes, timeout
        self.protect, self.secrets = tuple(protect), tuple(secrets)
        self.allow_hosts, self.setup_allow_hosts = tuple(allow_hosts), tuple(setup_allow_hosts)
        self.sandbox = None
        self.last_grade = None
        self._name = f"env-{random.token_hex(4)}"
        self._episodes = 0
        self._start = None  # what setup left, shared with this Env's forks: {"sandbox", "checkpoint", "envs"}
        self._unpacked = None  # from_task's copy of the repo, deleted with the last Env that holds it

    @classmethod
    def from_task(cls, task, **settings) -> Env:
        """An Env for a folder trace_to_task.py wrote. settings are Env's other arguments; a setup runs after the task's own."""
        with open(os.path.join(task, "task")) as f:
            fields = [line.rstrip("\n").split("=", 1) for line in f]
        values = dict(fields)
        if "setup" in values:
            settings["setup"] = " && ".join(filter(None, (values["setup"], settings.get("setup"))))
            hosts = [value for key, value in fields if key == "setup_allow_host"]
            settings["setup_allow_hosts"] = (*hosts, *settings.get("setup_allow_hosts", ()))
        unpacked = tempfile.TemporaryDirectory(prefix="forkd-task.")
        repo = os.path.join(unpacked.name, "repo")
        subprocess.run(["git", "clone", "-q", os.path.join(task, "base.bundle"), repo], check=True)
        env = cls(repo, values["test"], protect=[value for key, value in fields if key == "protect"],
                  expect_passes=int(values["expect_passes"]) if values["expect_passes"] else None, **settings)
        env._unpacked = unpacked
        return env

    def reset(self) -> str:
        """Starts an episode: a new sandbox from the repo, or from what setup left. Returns its name."""
        self._remove_sandbox()
        if self.setup is None:
            self._episodes += 1
            name = f"{self._name}-{self._episodes}"
            _forkd("create", os.path.expanduser(self.repo), "--name", name, *self._create_args())
        else:
            if self._start is None:
                self._run_setup()
            name = _forkd("fork", self._start["checkpoint"], *_each("--secret", self.secrets)).strip()
        self.sandbox = name
        return name

    def step(self, cmd: str, timeout: float | None = None) -> tuple[str, int]:
        """Runs cmd with sh -c in /workspace. Returns what it printed, stdout and stderr together, and its exit code.

        At most 100 KB is kept, and then a last line says so. A TimeoutError has what was printed until then as .output.
        """
        return _run(self._current(), cmd, self.timeout if timeout is None else timeout)

    def reward(self) -> float:
        """1.0 if the sandbox's changes pass the test in a clean copy of the start, else 0.0; last_grade says more."""
        name = self._current()
        self.last_grade = None
        args = ["grade", name, "--test", self.test, *_each("--protect", self.protect)]
        if self.expect_passes is not None:
            args += ["--expect-passes", str(self.expect_passes)]
        done = _call(args)
        if done.returncode in (0, 1, 3) and done.stdout:
            self.last_grade = dict(line.split("=", 1) for line in _text(done.stdout).split("\n") if line)
        if done.returncode not in (0, 1) or self.last_grade is None:
            raise SandboxError(_text(done.stderr).strip() or f"forkd grade exited {done.returncode}")
        return 1.0 if done.returncode == 0 else 0.0

    def fork(self, n: int) -> list[Env]:
        """n Envs that each go on from a copy of the sandbox as it is now. They are graded from this episode's start."""
        done = _call(["fork", self._current(), "-n", str(n), "--same-start", *_each("--secret", self.secrets)])
        names = _text(done.stdout).split()
        if done.returncode != 0:
            for name in names:
                _call(["rm", name])
            raise SandboxError(_text(done.stderr).strip())
        envs = []
        for name in names:
            env = Env(self.repo, self.test, setup=self.setup, protect=self.protect, expect_passes=self.expect_passes,
                      allow_hosts=self.allow_hosts, setup_allow_hosts=self.setup_allow_hosts, secrets=self.secrets,
                      timeout=self.timeout)
            env.sandbox = name
            env._start, env._unpacked = self._start, self._unpacked
            if self._start:
                self._start["envs"] += 1
            envs.append(env)
        return envs

    def close(self) -> None:
        """Removes this Env's sandboxes. What setup left goes with the last Env that uses it."""
        self._remove_sandbox()
        start, self._start = self._start, None
        if start:
            start["envs"] -= 1
            if start["envs"] == 0:
                _forkd("rm", start["checkpoint"], start["sandbox"])

    def __enter__(self) -> Env:
        return self

    def __exit__(self, *exc) -> None:
        self.close()

    def _current(self):
        if self.sandbox is None:
            raise RuntimeError("no sandbox: call reset() first")
        return self.sandbox

    def _create_args(self):
        return [*_each("--allow-host", self.allow_hosts), *_each("--secret", self.secrets)]

    def _run_setup(self):
        sandbox, checkpoint = f"{self._name}-setup", f"{self._name}-start"
        _forkd("create", os.path.expanduser(self.repo), "--name", sandbox, *self._create_args())
        try:
            output, code = _run(sandbox, self.setup, self.timeout, self.setup_allow_hosts)
            if code != 0:
                raise SandboxError(f"setup exited {code}:\n{output}")
            _forkd("checkpoint", sandbox, "--name", checkpoint)
        except BaseException:
            _call(["rm", sandbox])
            raise
        self._start = {"sandbox": sandbox, "checkpoint": checkpoint, "envs": 1}

    def _remove_sandbox(self):
        if self.sandbox is None:
            return
        # there is a grade only if reward() ran and could build one, so forkd may say it has none
        done = _call(["rm", f"{self.sandbox}.grade", self.sandbox])
        errors = _text(done.stderr)
        if f"removed sandbox {self.sandbox}\n" not in _text(done.stdout) and f"named '{self.sandbox}'" not in errors:
            raise SandboxError(errors.strip())
        self.sandbox = self.last_grade = None


def _each(flag, values):
    return [arg for value in values for arg in (flag, value)]


def _text(data):
    return data.decode("utf-8", "replace")


def _call(args):
    return subprocess.run([FORKD, *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def _forkd(*args):
    done = _call(args)
    if done.returncode != 0:
        raise SandboxError(_text(done.stderr).strip() or f"forkd {args[0]} exited {done.returncode}")
    return _text(done.stdout)


def _run(sandbox, cmd, timeout, allow_hosts=()):
    # the command's stdout and stderr are joined in the VM: they come out of it through a pipe each, which doesn't keep
    # their order. The client's stderr is then only forkd's own messages, which no amount of output can crowd out.
    args = [FORKD, "run", sandbox, *_each("--allow-host", allow_hosts), "--", "sh", "-c", 'exec sh -c "$1" 2>&1', "sh", cmd]
    deadline = time.monotonic() + timeout
    truncated = timed_out = False
    with subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as client, \
            selectors.DefaultSelector() as pipes:
        kept = {client.stdout: bytearray(), client.stderr: bytearray()}
        for pipe in kept:
            pipes.register(pipe, selectors.EVENT_READ)
        try:
            while pipes.get_map() and not timed_out:
                for key, _ in pipes.select(max(0, deadline - time.monotonic())):
                    chunk = os.read(key.fd, 65536)
                    if not chunk:
                        pipes.unregister(key.fileobj)
                    room = OUTPUT_LIMIT - len(kept[key.fileobj])
                    kept[key.fileobj] += chunk[:room]
                    truncated = truncated or len(chunk) > room
                timed_out = bool(pipes.get_map()) and time.monotonic() >= deadline
        except BaseException:
            client.kill()
            raise
        if timed_out:
            client.kill()
        code = client.wait()
    output, messages = (_text(data) for data in kept.values())
    if messages:
        output += ("\n" if output and not output.endswith("\n") else "") + messages
    if truncated:
        output += f"\n[output truncated at {OUTPUT_LIMIT // 1024} KB]"
    if timed_out:
        error = TimeoutError(f"no exit after {timeout} s: {cmd}")
        error.output = output
        raise error
    # forkd run exits 255 for every failure of its own; below 0, the client itself was killed
    if code == 255 or code < 0:
        raise SandboxError(messages.strip() or output.strip() or "forkd run failed")
    return output, code

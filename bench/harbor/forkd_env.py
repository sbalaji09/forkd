import asyncio
import asyncio.subprocess
import contextlib
import fcntl
import hashlib
import logging
import math
import os
import re
import shlex
import shutil
import socket
import tempfile
import uuid
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any, override

from harbor.environments.base import BaseEnvironment, ExecResult
from harbor.environments.capabilities import EnvironmentResourceCapabilities
from harbor.environments.definition import (
    environment_content_hash,
    require_agent_environment_definition,
)
from harbor.trial.hooks import TrialEvent, TrialHookEvent
from setup_wait import Setup, abandon, acquire, building, finish

_REPO = Path(__file__).resolve().parents[2]
_BENCH = Path.home() / "forkd-bench"
_log = logging.getLogger(__name__)


def _sandbox_name(trial_name: str) -> str:
    return re.sub(r"[^A-Za-z0-9_.-]", "-", f"{trial_name}__env")


def _forkd_home() -> Path:
    return Path(os.environ.get("FORKD_HOME") or _BENCH / "home")


def _forkd_bin() -> Path:
    return _REPO / "forkd"


# env vars whose values forkd keeps in the daemon (each has a default host); the trial's sandboxes and forks get a
# placeholder for each one set in this process
_SECRET_ENVS = ("ANTHROPIC_API_KEY",)
# an env var with one of these in its name is treated as a credential
_CREDENTIAL_NAME = re.compile(r"KEY|TOKEN|SECRET|PASSWORD|AUTH|CREDENTIAL", re.I)
_PINNED_VERSION = re.compile(r"\d+\.\d+\.\d+\S*")
_CLEAN_MARK = "scanned-clean"  # in a kept snapshot's dir: its scan found no secret, so a later job may fork it


def _secret_args() -> list[str]:
    return [arg for name in _SECRET_ENVS if os.environ.get(name) for arg in ("--secret", name)]


def _registered_values() -> set[str]:
    """The real values of the secrets forkd holds (the sandbox only ever sees placeholders for them)."""
    return {v for name in _SECRET_ENVS if (v := os.environ.get(name))}


def _raw_credentials(env: dict[str, str]) -> set[str]:
    """Values in `env` that look like credentials and are not registered secrets: forkd passes these into the guest as they are."""
    registered = _registered_values()
    return {v for k, v in env.items() if v and _CREDENTIAL_NAME.search(k) and v not in registered}


def _environ_credentials() -> dict[str, str]:
    """name -> value of the credentials in this process's environment that forkd does not hold. Anything the agent is handed or told to write could be one of these."""
    registered = _registered_values()
    return {
        k: v for k, v in os.environ.items()
        if len(v) >= 8 and _CREDENTIAL_NAME.search(k) and v not in registered
    }


def _reuse_digest(image: Path, key: str, version: str | None) -> str:
    """Names a (task image, agent) pair. The image's size and mtime are in it, so a rebuilt image under the same file name gets a new digest."""
    st = image.stat()
    parts = f"{image.name}\0{st.st_size}\0{st.st_mtime_ns}\0{key}\0{version or ''}"
    return hashlib.sha256(parts.encode()).hexdigest()[:16]


def _try_lock(name: str) -> int | None:
    """An exclusive lock on the kept snapshot `name`, shared across processes; None if another process holds it. Close the fd to release."""
    path = _forkd_home() / "setup-locks" / f"{name}.lock"
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        return None
    return fd


def _pinned_version(agent: Any) -> str | None:
    """The agent version a trial asks for, or None when it takes whatever is latest (so its install can differ per job)."""
    version = agent.kwargs.get("version")
    return version if isinstance(version, str) and _PINNED_VERSION.fullmatch(version) else None


def _contains_any(path: Path, needles: list[bytes]) -> bool:
    """True when `path` holds any needle. Streams in chunks and carries the last len-1 bytes over, so a match across a chunk edge is found."""
    keep = max(len(n) for n in needles) - 1
    tail = b""
    with path.open("rb") as f:
        while chunk := f.read(8 << 20):
            data = tail + chunk
            if any(n in data for n in needles):
                return True
            tail = data[-keep:] if keep else b""
    return False


def _snapshot_leaks(snapshot_dir: Path, extra: set[str] = frozenset()) -> list[str]:
    """Names of the files of a snapshot (root.img and the workspace tree) that hold a registered secret's value or one of `extra`."""
    needles = [v.encode() for v in _registered_values() | extra | set(_environ_credentials().values())]
    if not needles:
        return []
    files = [snapshot_dir / "root.img"]
    files += [Path(d, f) for d, _, fs in os.walk(snapshot_dir / "workspace") for f in fs]
    return [
        str(f.relative_to(snapshot_dir))
        for f in files
        if f.is_file() and not f.is_symlink() and _contains_any(f, needles)
    ]


async def _run(*args: str | Path, check: bool = True) -> ExecResult:
    process = await asyncio.create_subprocess_exec(
        *map(str, args),
        stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
        env={**os.environ, "FORKD_HOME": str(_forkd_home())},
    )
    out, err = await process.communicate()
    result = ExecResult(
        stdout=out.decode(errors="replace"),
        stderr=err.decode(errors="replace"),
        return_code=process.returncode or 0,
    )
    if check and result.return_code != 0:
        raise RuntimeError(
            f"{' '.join(map(str, args))} failed ({result.return_code}): "
            f"{result.stdout} {result.stderr}"
        )
    return result


class ForkdEnvironment(BaseEnvironment):
    """One forkd sandbox (one Linux VM) per trial, booted from the task's own Dockerfile.

    Images are cached by environment content hash, so `force_build` does not
    rebuild a cached image. Files cross through the sandbox's shared workspace.
    """

    _image_build_locks: dict[str, asyncio.Lock] = {}

    # Set up by SetupSnapshots; one Harbor job per process, so class-level is enough.
    _job_tag: str | None = None
    _agent_keys: dict[str, tuple[str, str | None]] = {}  # sandbox -> (agent identity, pinned agent version)
    _kept: set[str] = set()  # snapshots that outlive the job
    _setups: dict[str, Setup] = {}  # snapshot name -> its builder, and whether it is ready
    _pair_names: dict[str, str] = {}  # pair digest -> the snapshot name this job uses for it
    _locks: dict[str, int] = {}  # kept snapshot name -> fd of the lock this job holds on it
    _setup_creds: dict[str, set[str]] = {}  # builder sandbox -> raw credential values it passed into the guest

    @classmethod
    @override
    def preflight(cls, kwargs: dict[str, Any] | None = None) -> None:
        super().preflight(kwargs)
        if not _forkd_bin().exists():
            raise SystemExit(f"forkd binary not found at {_forkd_bin()}; run make")
        with socket.socket(socket.AF_UNIX) as sock:
            try:
                sock.connect(str(_forkd_home() / "daemon.sock"))
            except OSError:
                raise SystemExit(
                    f"forkd daemon is not running for FORKD_HOME={_forkd_home()}; "
                    "start it with `FORKD_HOME=... forkd daemon --pool 1`"
                ) from None

    def __init__(self, *args: Any, **kwargs: Any) -> None:
        super().__init__(*args, **kwargs)
        self._sandbox = re.sub(r"[^A-Za-z0-9_.-]", "-", self.session_id)
        self._forked = False
        self._source_dir: Path | None = None

    @staticmethod
    @override
    def type() -> str:
        return "forkd"

    @classmethod
    @override
    def resource_capabilities(cls) -> EnvironmentResourceCapabilities:
        return EnvironmentResourceCapabilities(cpu_limit=True, memory_limit=True)

    @override
    def _validate_definition(self):
        require_agent_environment_definition(
            self.environment_dir,
            docker_image=self.task_env_config.docker_image,
        )

    @property
    def _workspace(self) -> Path:
        return _forkd_home() / "sandboxes" / self._sandbox / "workspace"

    async def _ensure_image(self) -> Path:
        task = self.environment_name
        digest = environment_content_hash(self.environment_dir)
        image = _BENCH / "images" / f"{task}-{digest}.img"
        async with self._image_build_locks.setdefault(task, asyncio.Lock()):
            if image.exists():
                return image
            tag = f"forkd-tb__{task.lower()}"
            await _run(
                "docker", "build", "--platform", "linux/arm64", "--pull=false",
                "-t", tag, self.environment_dir.resolve(),
            )  # fmt: skip
            image.parent.mkdir(parents=True, exist_ok=True)
            await _run(_REPO / "image-from-docker.sh", tag, image)
        return image

    @override
    async def start(self, force_build: bool):
        image = await self._ensure_image()
        cls = ForkdEnvironment
        agent = cls._agent_keys.get(self._sandbox)
        snapshot = setup = None
        if cls._job_tag and agent:
            key, version = agent
            digest = _reuse_digest(image, key, version)
            snapshot = cls._pair_names.get(digest)
            if snapshot is None:
                snapshot = cls._pair_names[digest] = self._snapshot_name(digest, version)
            if snapshot in cls._kept:
                await self._adopt_kept(snapshot)
            if snapshot in cls._setups and not cls._setups[snapshot].ready:
                self.logger.info(f"waiting for {snapshot} to be built")
            setup = await acquire(cls._setups, snapshot, self._sandbox)
            self.logger.info(f"{snapshot}: {'forking' if setup.ready else 'building'}")

        if setup and setup.ready:
            # the checkpoint's source may be gone, so each fork registers its own secrets from this environment
            result = await _run(_forkd_bin(), "fork", snapshot, *_secret_args())
            self._sandbox = result.stdout.strip()
            self._forked = True
            # the checkpoint holds the first trial's logs; this trial must not inherit them
            await self._guest(
                "for d in /logs/agent /logs/verifier /logs/artifacts; do "
                '[ -d "$d" ] && find "$d" -mindepth 1 -delete; done; true'
            )
        else:
            self._source_dir = Path(tempfile.mkdtemp(prefix="forkd-src-"))
            create = [
                _forkd_bin(), "create", self._source_dir,
                "--name", self._sandbox,
                "--image", image,
                "--allow-host", "*",
                "--keep-vm",
            ]  # fmt: skip
            # The daemon holds the key; the sandbox gets a placeholder. Harbor still passes the real key in every
            # exec's environment, and `forkd run` swaps it for the placeholder before it reaches the guest.
            create += _secret_args()
            if (cpus := self._effective_cpus) is not None:
                create += ["--cpus", str(math.ceil(cpus))]
            if (memory_mb := self._effective_memory_mb) is not None:
                create += ["--memory", str(memory_mb)]
            try:
                await _run(*create)
            except BaseException:
                abandon(cls._setups, self._sandbox)
                raise

        await self.ensure_dirs(self._mount_targets(writable_only=True))
        await self._upload_environment_dir_after_start()

    @staticmethod
    def _snapshot_name(digest: str, version: str | None) -> str:
        """Pinned: the install is the same in every job, so the snapshot is named without the job and kept, if this process
        can lock the name or the name already holds a scanned-clean snapshot. Otherwise it is per-job and deleted at job end."""
        cls = ForkdEnvironment
        name = f"setup-{digest}"
        if version:
            if (fd := _try_lock(name)) is not None:
                cls._locks[name] = fd
                cls._kept.add(name)
                return name
            if (_forkd_home() / "snapshots" / name / _CLEAN_MARK).exists():
                cls._kept.add(name)
                return name
        return f"setup-{cls._job_tag}-{digest}"

    async def _adopt_kept(self, snapshot: str) -> None:
        """A kept snapshot from an earlier job counts as ready only if its scan passed. Anything else on disk is removed and
        rebuilt, which only the process holding the snapshot's lock may do (another job may be building it)."""
        cls = ForkdEnvironment
        if snapshot in cls._setups:
            return
        dir = _forkd_home() / "snapshots" / snapshot
        if (dir / _CLEAN_MARK).exists():
            cls._setups[snapshot] = Setup(builder="disk", ready=True)
            _unlock(cls._locks, snapshot)
        elif dir.exists() and snapshot in cls._locks:
            self.logger.warning(f"{snapshot} on disk was never scanned clean; removing it")
            await _run(_forkd_bin(), "rm", "--force", snapshot, check=False)

    @override
    async def stop(self, delete: bool):
        for name in (self._sandbox, f"{self._sandbox}.0"):
            if self._forked and name.endswith(".0"):
                continue
            result = await _run(_forkd_bin(), "rm", "--force", name, check=False)
            if result.return_code != 0:
                self.logger.warning(f"forkd rm {name} failed: {result.stderr}")
        if self._source_dir is not None:
            shutil.rmtree(self._source_dir, ignore_errors=True)

    @override
    async def exec(
        self,
        command: str,
        cwd: str | None = None,
        env: dict[str, str] | None = None,
        timeout_sec: int | None = None,
        user: str | int | None = None,
    ) -> ExecResult:
        user = self._resolve_user(user)
        if user not in (None, "root", 0):
            raise ValueError(f"forkd runs commands as root only, got user={user!r}")

        args: list[str | Path] = [_forkd_bin(), "run", self._sandbox]
        if effective_cwd := cwd or self.task_env_config.workdir:
            args += ["--cwd", effective_cwd]
        merged = {**self._startup_env(), **(self._merge_env(env) or {})}
        self._note_credentials(merged, command, effective_cwd or "")
        for key, value in merged.items():
            args += ["--env", f"{key}={value}"]
        args += ["--", "bash", "-c", command]

        process = await asyncio.create_subprocess_exec(
            *map(str, args),
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            env={**os.environ, "FORKD_HOME": str(_forkd_home())},
        )
        try:
            out, err = await asyncio.wait_for(process.communicate(), timeout_sec)
        except asyncio.TimeoutError:
            process.kill()
            await process.wait()
            raise RuntimeError(
                f"Command timed out after {timeout_sec} seconds"
            ) from None
        except BaseException:
            process.kill()
            await process.wait()
            raise
        return ExecResult(
            stdout=out.decode(errors="replace"),
            stderr=err.decode(errors="replace"),
            return_code=process.returncode or 0,
        )

    def _note_credentials(self, env: dict[str, str], *texts: str) -> None:
        """While this trial builds a setup snapshot, remember the raw credentials that reach the guest: env passed to exec, or a credential of this process's environment found in the env values or `texts` (command, cwd)."""
        cls = ForkdEnvironment
        if building(cls._setups, self._sandbox) is None:
            return
        haystack = [*texts, *env.values()]
        seen = {n: v for n, v in _environ_credentials().items() if any(v in t for t in haystack)}
        self._record(_raw_credentials(env) | set(seen.values()), list(seen))

    def _note_upload(self, path: Path | str) -> None:
        """Like _note_credentials, for the bytes of an uploaded file or directory (symlinks skipped; task files are small)."""
        if building(ForkdEnvironment._setups, self._sandbox) is None:
            return
        root = Path(path)
        files = [root] if root.is_file() else [Path(d, f) for d, _, fs in os.walk(root) for f in fs]
        seen = {
            n: v for n, v in _environ_credentials().items()
            if any(f.is_file() and not f.is_symlink() and _contains_any(f, [v.encode()]) for f in files)
        }
        self._record(set(seen.values()), list(seen))

    def _record(self, values: set[str], names: list[str]) -> None:
        if values:
            if names:
                _log.warning(f"setup snapshot will not be kept: the guest was given the value of {', '.join(names)}")
            ForkdEnvironment._setup_creds.setdefault(self._sandbox, set()).update(values)

    @contextlib.asynccontextmanager
    async def _staging(self) -> AsyncIterator[tuple[Path, str]]:
        stage = self._workspace / ".harbor" / uuid.uuid4().hex
        stage.mkdir(parents=True)
        try:
            yield stage, f"/workspace/.harbor/{stage.name}"
        finally:
            shutil.rmtree(stage, ignore_errors=True)

    async def _guest(self, command: str) -> None:
        result = await self.exec(command, user="root")
        if result.return_code != 0:
            raise RuntimeError(f"{command} failed: {result.stdout} {result.stderr}")

    @override
    async def upload_file(self, source_path: Path | str, target_path: str):
        self._note_upload(source_path)
        async with self._staging() as (stage, guest_stage):
            shutil.copy2(source_path, stage / "f")
            target = shlex.quote(target_path)
            await self._guest(
                f"mkdir -p \"$(dirname {target})\" && cp -a {guest_stage}/f {target}"
            )

    @override
    async def upload_dir(self, source_dir: Path | str, target_dir: str):
        self._note_upload(source_dir)
        async with self._staging() as (stage, guest_stage):
            shutil.copytree(source_dir, stage / "d", symlinks=True)
            target = shlex.quote(target_dir)
            await self._guest(f"mkdir -p {target} && cp -a {guest_stage}/d/. {target}/")

    @override
    async def download_file(self, source_path: str, target_path: Path | str):
        async with self._staging() as (stage, guest_stage):
            await self._guest(f"cp -a {shlex.quote(source_path)} {guest_stage}/f")
            Path(target_path).parent.mkdir(parents=True, exist_ok=True)
            # the guest wrote stage/f; following a symlink there would read a host file
            shutil.copy2(stage / "f", target_path, follow_symlinks=False)

    @override
    async def download_dir(self, source_dir: str, target_dir: Path | str):
        async with self._staging() as (stage, guest_stage):
            await self._guest(
                f"mkdir -p {guest_stage}/d && cp -a {shlex.quote(source_dir)}/. {guest_stage}/d/"
            )
            shutil.copytree(
                stage / "d", target_dir, symlinks=True, dirs_exist_ok=True
            )


def _unlock(locks: dict[str, int], name: str) -> None:
    if (fd := locks.pop(name, None)) is not None:
        os.close(fd)


class SetupSnapshots:
    """Harbor job plugin: the first trial of each (task, agent) pair checkpoints its sandbox
    after the agent's install, and later trials of that pair fork from the checkpoint.

    `harbor run --plugin forkd_env:SetupSnapshots --env forkd_env:ForkdEnvironment`
    """

    async def on_job_start(self, job: Any) -> None:
        cls = ForkdEnvironment
        cls._job_tag = uuid.uuid4().hex[:8]
        cls._pair_names.clear()
        job.add_hook(TrialEvent.START, self._note_agent)
        job.add_hook(TrialEvent.AGENT_START, self._checkpoint)
        job.add_hook(TrialEvent.END, self._release)

    async def _note_agent(self, event: TrialHookEvent) -> None:
        agent = event.config.agent
        ForkdEnvironment._agent_keys[_sandbox_name(event.config.trial_name)] = (
            agent.concurrency_key,
            _pinned_version(agent),
        )

    async def _checkpoint(self, event: TrialHookEvent) -> None:
        cls = ForkdEnvironment
        sandbox = _sandbox_name(event.config.trial_name)
        snapshot = building(cls._setups, sandbox)
        if snapshot is None:
            return
        result = await _run(_forkd_bin(), "checkpoint", sandbox, "--name", snapshot, check=False)
        ok = result.return_code == 0
        if not ok:
            _log.warning(f"forkd checkpoint {sandbox} failed: {result.stderr}")
        else:
            # a snapshot is only reusable if no real secret value got into its disk or workspace
            snapshot_dir = _forkd_home() / "snapshots" / snapshot
            raw = cls._setup_creds.pop(sandbox, set())
            leaks = await asyncio.to_thread(_snapshot_leaks, snapshot_dir, raw)
            if leaks:
                _log.warning(f"{snapshot} holds a real secret value in {', '.join(leaks)}; removing it, not using it")
                ok = False
            elif snapshot in cls._kept and (raw or not _registered_values()):
                # the scan finds only plain copies; with a raw credential in the guest, or nothing to scan for, it can't vouch for the snapshot
                _log.warning(f"{snapshot} not kept: the scan can't vouch for it (the agent's setup received credentials forkd does not hold, or there was no secret to scan for); it lasts for this job only")
                cls._kept.discard(snapshot)
            elif snapshot in cls._kept:
                (snapshot_dir / _CLEAN_MARK).touch()
                _unlock(cls._locks, snapshot)
            else:
                (snapshot_dir / _CLEAN_MARK).touch()
        if not ok:
            await _run(_forkd_bin(), "rm", "--force", snapshot, check=False)
        finish(cls._setups, snapshot, sandbox, ok)

    async def _release(self, event: TrialHookEvent) -> None:
        # a builder whose agent never started would leave its waiters hanging; the next one builds instead
        abandon(ForkdEnvironment._setups, _sandbox_name(event.config.trial_name))

    async def on_job_end(self, job_result: Any) -> None:
        # a setup can leave credentials on disk, so checkpoints must not outlive the job; the exception is a pinned
        # agent's, which was scanned for the real secret values and holds only placeholders that died with their sandbox
        for snapshot in ForkdEnvironment._setups:
            if snapshot in ForkdEnvironment._kept:
                continue
            await _run(_forkd_bin(), "rm", "--force", snapshot, check=False)
        for name in list(ForkdEnvironment._locks):
            _unlock(ForkdEnvironment._locks, name)

import asyncio
import asyncio.subprocess
import contextlib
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
    _agent_keys: dict[str, str] = {}  # sandbox -> agent identity
    _setups: dict[str, Setup] = {}  # snapshot name -> its builder, and whether it is ready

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
        agent_key = cls._agent_keys.get(self._sandbox)
        snapshot = setup = None
        if cls._job_tag and agent_key:
            digest = hashlib.sha256(f"{image.name}\0{agent_key}".encode()).hexdigest()[:16]
            snapshot = f"setup-{cls._job_tag}-{digest}"
            if snapshot in cls._setups and not cls._setups[snapshot].ready:
                self.logger.info(f"waiting for {snapshot} to be built")
            setup = await acquire(cls._setups, snapshot, self._sandbox)
            self.logger.info(f"{snapshot}: {'forking' if setup.ready else 'building'}")

        if setup and setup.ready:
            result = await _run(_forkd_bin(), "fork", snapshot)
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
            if os.environ.get("ANTHROPIC_API_KEY"):
                create += ["--secret", "ANTHROPIC_API_KEY"]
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
        async with self._staging() as (stage, guest_stage):
            shutil.copy2(source_path, stage / "f")
            target = shlex.quote(target_path)
            await self._guest(
                f"mkdir -p \"$(dirname {target})\" && cp -a {guest_stage}/f {target}"
            )

    @override
    async def upload_dir(self, source_dir: Path | str, target_dir: str):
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


class SetupSnapshots:
    """Harbor job plugin: the first trial of each (task, agent) pair checkpoints its sandbox
    after the agent's install, and later trials of that pair fork from the checkpoint.

    `harbor run --plugin forkd_env:SetupSnapshots --env forkd_env:ForkdEnvironment`
    """

    async def on_job_start(self, job: Any) -> None:
        cls = ForkdEnvironment
        cls._job_tag = uuid.uuid4().hex[:8]
        job.add_hook(TrialEvent.START, self._note_agent)
        job.add_hook(TrialEvent.AGENT_START, self._checkpoint)
        job.add_hook(TrialEvent.END, self._release)

    async def _note_agent(self, event: TrialHookEvent) -> None:
        ForkdEnvironment._agent_keys[_sandbox_name(event.config.trial_name)] = (
            event.config.agent.concurrency_key
        )

    async def _checkpoint(self, event: TrialHookEvent) -> None:
        cls = ForkdEnvironment
        sandbox = _sandbox_name(event.config.trial_name)
        snapshot = building(cls._setups, sandbox)
        if snapshot is None:
            return
        result = await _run(_forkd_bin(), "checkpoint", sandbox, "--name", snapshot, check=False)
        if result.return_code != 0:
            _log.warning(f"forkd checkpoint {sandbox} failed: {result.stderr}")
            await _run(_forkd_bin(), "rm", "--force", snapshot, check=False)
        finish(cls._setups, snapshot, sandbox, result.return_code == 0)

    async def _release(self, event: TrialHookEvent) -> None:
        # a builder whose agent never started would leave its waiters hanging; the next one builds instead
        abandon(ForkdEnvironment._setups, _sandbox_name(event.config.trial_name))

    async def on_job_end(self, job_result: Any) -> None:
        # a setup can leave credentials on disk, so checkpoints must not outlive the job
        for snapshot in ForkdEnvironment._setups:
            await _run(_forkd_bin(), "rm", "--force", snapshot, check=False)

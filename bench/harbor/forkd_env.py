import asyncio
import asyncio.subprocess
import contextlib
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

_REPO = Path(__file__).resolve().parents[2]
_BENCH = Path.home() / "forkd-bench"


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
        self._source_dir = Path(tempfile.mkdtemp(prefix="forkd-src-"))
        create = [
            _forkd_bin(), "create", self._source_dir,
            "--name", self._sandbox,
            "--image", image,
            "--allow-host", "*",
            "--keep-vm",
        ]  # fmt: skip
        if (cpus := self._effective_cpus) is not None:
            create += ["--cpus", str(math.ceil(cpus))]
        if (memory_mb := self._effective_memory_mb) is not None:
            create += ["--memory", str(memory_mb)]
        await _run(*create)

        await self.ensure_dirs(self._mount_targets(writable_only=True))
        await self._upload_environment_dir_after_start()

    @override
    async def stop(self, delete: bool):
        for name in (self._sandbox, f"{self._sandbox}.0"):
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

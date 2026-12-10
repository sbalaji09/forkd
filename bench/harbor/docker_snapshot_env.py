import asyncio
import asyncio.subprocess
import hashlib
import logging
import uuid
from typing import Any, override

from harbor.environments.docker.docker import (
    DockerEnvironment,
    _sanitize_docker_compose_project_name,
)
from harbor.trial.hooks import TrialEvent, TrialHookEvent
from setup_wait import Setup, abandon, acquire, building, finish

_log = logging.getLogger(__name__)


async def _docker(*args: str) -> tuple[int, str, str]:
    process = await asyncio.create_subprocess_exec(
        "docker", *args,
        stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )  # fmt: skip
    out, err = await process.communicate()
    return process.returncode or 0, out.decode(errors="replace"), err.decode(errors="replace")


class DockerSnapshotEnvironment(DockerEnvironment):
    """Harbor's Docker environment, except that later trials of a (task, agent) pair start from
    an image `docker commit`ted from the first trial's container after the agent's install.
    This is the Docker counterpart of forkd_env.SetupSnapshots, for a fair comparison.
    """

    # Set up by DockerSetupSnapshots; one Harbor job per process, so class-level is enough.
    _job_tag: str | None = None
    _agent_keys: dict[str, str] = {}  # session_id -> agent identity
    _setups: dict[str, Setup] = {}  # image -> its builder, and whether it is ready

    def _snapshot_image(self) -> str | None:
        cls = DockerSnapshotEnvironment
        agent_key = cls._agent_keys.get(self.session_id)
        if not (cls._job_tag and agent_key):
            return None
        digest = hashlib.sha256(f"{self._main_image_name}\0{agent_key}".encode()).hexdigest()[:16]
        return f"harbor-setup-{cls._job_tag}:{digest}"

    @override
    async def start(self, force_build: bool):
        cls = DockerSnapshotEnvironment
        image = self._snapshot_image()
        setup = None
        if image:
            if image in cls._setups and not cls._setups[image].ready:
                self.logger.info(f"waiting for {image} to be built")
            setup = await acquire(cls._setups, image, self.session_id)
            self.logger.info(f"{image}: {'starting from it' if setup.ready else 'building'}")
        if setup and setup.ready:
            # the config may be shared between trials, so copy rather than mutate
            self.task_env_config = self.task_env_config.model_copy(update={"docker_image": image})
            self._env_vars.prebuilt_image_name = image
            force_build = False
        try:
            await super().start(force_build)
        except BaseException:
            abandon(cls._setups, self.session_id)
            raise


class DockerSetupSnapshots:
    """Harbor job plugin: the first trial of each (task, agent) pair is committed to an image
    after the agent's install, and later trials of that pair start from the image.

    `harbor run --plugin docker_snapshot_env:DockerSetupSnapshots --env docker_snapshot_env:DockerSnapshotEnvironment`
    """

    async def on_job_start(self, job: Any) -> None:
        DockerSnapshotEnvironment._job_tag = uuid.uuid4().hex[:8]
        job.add_hook(TrialEvent.START, self._note_agent)
        job.add_hook(TrialEvent.AGENT_START, self._commit)
        job.add_hook(TrialEvent.END, self._release)

    @staticmethod
    def _session(event: TrialHookEvent) -> str:
        return f"{event.config.trial_name}__env"

    async def _note_agent(self, event: TrialHookEvent) -> None:
        DockerSnapshotEnvironment._agent_keys[self._session(event)] = (
            event.config.agent.concurrency_key
        )

    async def _commit(self, event: TrialHookEvent) -> None:
        cls = DockerSnapshotEnvironment
        session = self._session(event)
        image = building(cls._setups, session)
        if image is None:
            return
        project = _sanitize_docker_compose_project_name(session)
        code, out, err = await _docker(
            "ps", "-q",
            "--filter", f"label=com.docker.compose.project={project}",
            "--filter", "label=com.docker.compose.service=main",
        )  # fmt: skip
        container = out.split()[0] if code == 0 and out.split() else ""
        if container:
            # commit copies the container's compose labels; with the project label left on,
            # the first trial's `compose down --rmi local` would delete the image
            code, _, err = await _docker(
                "commit",
                "--change", 'LABEL com.docker.compose.project=""',
                "--change", 'LABEL com.docker.compose.service=""',
                container, image,
            )  # fmt: skip
            if code == 0:
                finish(cls._setups, image, session, ready=True)
                return
        _log.warning(f"docker commit for {session} failed: {err or 'no container'}")
        finish(cls._setups, image, session, ready=False)

    async def _release(self, event: TrialHookEvent) -> None:
        # a builder whose agent never started would leave its waiters hanging; the next one builds instead
        abandon(DockerSnapshotEnvironment._setups, self._session(event))

    async def on_job_end(self, job_result: Any) -> None:
        # a setup can leave credentials on disk, so images must not outlive the job
        for image in DockerSnapshotEnvironment._setups:
            await _docker("rmi", "--force", image)

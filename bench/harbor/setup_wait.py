"""Who builds each setup snapshot, shared by forkd_env.SetupSnapshots and docker_snapshot_env.DockerSetupSnapshots.

The first trial to start for a snapshot name is its builder. Trials of the same pair that start while the builder
is still setting up wait in `acquire` instead of installing again, and are released when the snapshot is ready or
when the builder gave up, in which case the first waiter becomes the next builder.
"""

import asyncio
from dataclasses import dataclass, field


@dataclass
class Setup:
    builder: str  # session of the trial that builds the snapshot
    done: asyncio.Event = field(default_factory=asyncio.Event)  # set when ready, or when the builder gave up
    ready: bool = False


async def acquire(setups: dict[str, Setup], name: str, me: str) -> Setup:
    """Returns once `me` is the builder (setup.builder == me) or the snapshot is ready (setup.ready)."""
    while True:
        setup = setups.get(name)
        if setup is None:
            setups[name] = setup = Setup(me)
            return setup
        if setup.ready:
            return setup
        await setup.done.wait()


def finish(setups: dict[str, Setup], name: str, me: str, ready: bool) -> None:
    """The builder reports its snapshot taken (ready) or abandoned. Anyone else, or a repeat, is ignored."""
    setup = setups.get(name)
    if setup is None or setup.builder != me or setup.ready:
        return
    if ready:
        setup.ready = True
    else:
        del setups[name]
    setup.done.set()


def building(setups: dict[str, Setup], me: str) -> str | None:
    """The snapshot `me` is still building, if any."""
    return next((n for n, s in setups.items() if s.builder == me and not s.ready), None)


def abandon(setups: dict[str, Setup], me: str) -> None:
    """`me` is done (its trial ended or its start failed): release whatever it was still building."""
    for name in list(setups):
        finish(setups, name, me, ready=False)

"""python3 -I bench/harbor/test_setup_wait.py"""

import asyncio
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from setup_wait import abandon, acquire, building, finish


async def main() -> None:
    setups = {}
    order = []

    async def trial(me: str) -> None:
        setup = await acquire(setups, "snap", me)
        order.append((me, "fork" if setup.ready else "build"))

    # a ready snapshot releases every waiter, and nobody else builds
    a, b, c = (asyncio.create_task(trial(m)) for m in "abc")
    await asyncio.sleep(0)
    assert order == [("a", "build")] and building(setups, "a") == "snap", order
    finish(setups, "snap", "a", ready=True)
    await asyncio.gather(a, b, c)
    assert sorted(order) == [("a", "build"), ("b", "fork"), ("c", "fork")], order

    # a builder that gave up releases waiters, and exactly one of them builds next
    setups.clear()
    order.clear()
    a, b, c = (asyncio.create_task(trial(m)) for m in "abc")
    await asyncio.sleep(0)
    abandon(setups, "b")  # not the builder: nothing happens
    await asyncio.sleep(0)
    assert order == [("a", "build")], order
    abandon(setups, "a")
    await asyncio.sleep(0.01)
    assert order == [("a", "build"), ("b", "build")], order
    finish(setups, "snap", "b", ready=True)
    await asyncio.gather(a, b, c)
    assert order[-1] == ("c", "fork"), order

    # finishing twice, or after becoming ready, changes nothing
    abandon(setups, "b")
    assert setups["snap"].ready


asyncio.run(main())
print("ok")

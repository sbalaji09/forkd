"""Terminus-2 without the model: replays a recorded trajectory's commands, step by step, through Terminus-2's own
tmux session and command execution (same keystrokes, same waits, same screen reads). Time differences between two
environments then come from the sandbox, not from the model.

Load with `-a replay_agent:ReplayAgent --ak replay_dir=<dir>` (PYTHONPATH=bench/harbor); `<dir>/<task>.json` is a list
of steps, each a list of {"keystrokes", "duration"}. `python3 replay_agent.py <job_dirs...> <out_dir>` builds that from
Terminus-2 runs: per task, the trajectory with the most commands among trials that finished without an exception.
"""
import json
import sys
from pathlib import Path

try:
    from harbor.agents.terminus_2.terminus_2 import Command, Terminus2, Terminus2Options
    from harbor.agents.terminus_2.tmux_session import TmuxSession
except ImportError:  # building replays doesn't need Harbor
    Terminus2 = object


def recorded_steps(trajectory: dict) -> list[list[dict]]:
    steps = []
    for step in trajectory["steps"]:
        if step.get("source") != "agent":
            continue
        calls = [c["arguments"] for c in step.get("tool_calls") or [] if c.get("function_name") == "bash_command"]
        if calls:
            steps.append([{"keystrokes": a.get("keystrokes", ""), "duration": float(a.get("duration") or 1.0)} for a in calls])
    return steps


if Terminus2 is not object:

    class ReplayOptions(Terminus2Options):
        replay_dir: str

    class ReplayAgent(Terminus2):
        options_model = ReplayOptions

        @classmethod
        def check_model_credentials(cls, connection, *, kwargs, env, explicit_env=None):
            return None

        async def run(self, instruction, environment, context) -> None:
            if self._session is None:
                raise RuntimeError("Session is not set")
            task = environment.environment_name
            steps = json.loads((Path(self.options.replay_dir) / f"{task}.json").read_text())
            await self._session.get_incremental_output()
            for step in steps:
                await self._execute_commands(
                    [Command(keystrokes=c["keystrokes"], duration_sec=c["duration"]) for c in step], self._session
                )


def build(job_dirs: list[str], out_dir: str) -> None:
    best: dict[str, list] = {}
    for job in job_dirs:
        for result in Path(job).glob("*/result.json"):
            r = json.loads(result.read_text())
            trajectory = result.parent / "agent" / "trajectory.json"
            if r.get("exception_info") or not trajectory.exists():
                continue
            task = r["task_name"].split("/")[-1]
            steps = recorded_steps(json.loads(trajectory.read_text()))
            if sum(map(len, steps)) > sum(map(len, best.get(task, []))):
                best[task] = steps
    Path(out_dir).mkdir(parents=True, exist_ok=True)
    for task, steps in best.items():
        (Path(out_dir) / f"{task}.json").write_text(json.dumps(steps))
        print(f"{task}: {len(steps)} steps, {sum(map(len, steps))} commands, waits {sum(c['duration'] for s in steps for c in s):.0f} s")


if __name__ == "__main__":
    build(sys.argv[1:-1], sys.argv[-1])

"""examples/agent_loop.py with a scripted model in place of the API: the loop, its stops, its cost and a real reward."""
import os
import sys
from types import SimpleNamespace as NS

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.realpath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "examples"))
import agent_loop
from forkd import Env

USAGE = NS(input_tokens=1000, cache_creation_input_tokens=2000, cache_read_input_tokens=3000, output_tokens=4000)
EACH = (1000 * 0.10 + 2000 * 0.125 + 3000 * 0.01 + 4000 * 0.50) / 1e6


class Scripted:
    """Answers each request with the next list of commands, and ends the turn after the last."""

    def __init__(self, *turns, stop="end_turn"):
        self.turns, self.stop, self.requests, self.messages = list(turns), stop, [], self

    def create(self, **request):
        self.requests.append([*request["messages"]])
        commands = self.turns.pop(0) if self.turns else []
        calls = [NS(type="tool_use", id=f"t{len(self.requests)}-{i}", input={"command": c}) for i, c in enumerate(commands)]
        return NS(content=[NS(type="thinking"), *calls], stop_reason="tool_use" if calls else self.stop, usage=USAGE)

    def results(self):
        return [r for message in self.requests[-1][1:] if message["role"] == "user" for r in message["content"]]


assert abs(agent_loop.cost(USAGE) - EACH) < 1e-12
assert abs(agent_loop.cost(NS(**{**vars(USAGE), "cache_read_input_tokens": 98_000})) - (500 + 1250 + 4900 + 10_000) / 1e6) < 1e-12
print("ok    the cost has both price lists")

with Env(sys.argv[1], "node --test", protect=["test"]) as env:
    env.reset()
    model = Scripted(["echo one", "cat none"], ["sed -i 's/a - b/a + b/' src.js", "seq 9999"])
    turns, spent, stopped = agent_loop.episode(model, env, "fix it", 10, 1.0)
    assert (turns, stopped) == (3, "end_turn") and abs(spent - 3 * EACH) < 1e-12, (turns, spent, stopped)
    one, none, fixed, long = model.results()
    assert (one["tool_use_id"], one["content"], one["is_error"]) == ("t1-0", "one\n", False), one
    assert none["content"].endswith("[exit code 1]") and not none["is_error"] and fixed["content"] == "[no output]"
    assert len(long["content"]) < agent_loop.SHOWN + 100 and "characters left out" in long["content"]
    assert env.reward() == 1.0
    print("ok    the model's commands run in the sandbox, and the fix gets reward 1")

    env.reset()
    assert env.reward() == 0.0
    assert agent_loop.episode(Scripted(stop="refusal"), env, "fix it", 10, 1.0)[::2] == (1, "refusal")
    assert agent_loop.episode(Scripted(*[["true"]] * 9), env, "fix it", 3, 1.0)[::2] == (3, "max_turns")
    assert agent_loop.episode(Scripted(["touch ran"]), env, "fix it", 10, EACH)[::2] == (1, "budget")
    assert env.step("test -e ran")[1] == 1
    print("ok    it stops at a refusal, the turn limit and the budget")

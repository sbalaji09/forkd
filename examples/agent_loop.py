#!/usr/bin/env python3
"""A minimal coding agent outside the VM: the loop and the API key stay on the Mac, every command runs in a sandbox.

usage: examples/agent_loop.py [TASK_DIR] [--episodes N] [--turns N] [--max-usd USD]
Needs `pip install anthropic`, credentials (`ant auth login` or ANTHROPIC_API_KEY), ./forkd built, guest/, and
`forkd daemon` running. TASK_DIR is a folder python/trace_to_task.py wrote, by default the cel-js task.

Each episode resets the sandbox, lets the model call one tool, bash, until it stops, and asks env.reward() for the score:
the task's own test, run in a clean copy with only the agent's diff. The VM has no network and never sees the key.
"""
import argparse
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "python"))
from forkd import Env, SandboxError

MODEL = "claude-haiku-5-5"
# USD per million tokens: input, cache write, cache read, output. The second row is for prompts over 100,000 tokens.
PRICES = ((0.10, 0.125, 0.01, 0.50), (0.50, 0.625, 0.05, 2.50))
SYSTEM = ("You are fixing a bug in the repository in /workspace. Work only through the bash tool. There is no network. "
          "Stop calling tools when the fix is done, and say in a sentence or two what you changed.")
BASH = {
    "name": "bash",
    "description": "Runs a shell command in the sandbox and returns its stdout and stderr together, and its exit code if "
                   "it isn't 0. Every call is a new shell in /workspace: files stay, but cd and variables don't carry over.",
    "input_schema": {"type": "object", "properties": {"command": {"type": "string"}}, "required": ["command"]},
}
SHOWN = 20_000  # characters of a command's output the model gets to see


def cost(usage):
    written, read = usage.cache_creation_input_tokens or 0, usage.cache_read_input_tokens or 0
    prices = PRICES[usage.input_tokens + written + read > 100_000]
    return sum(n * price for n, price in zip((usage.input_tokens, written, read, usage.output_tokens), prices)) / 1e6


def run_bash(env, command):
    """What the model sees of a command, and whether it is an error."""
    try:
        output, code = env.step(command, timeout=120)
    except TimeoutError as error:
        output, code = f"{error.output}\n[stopped after 120 s]", None
    except SandboxError as error:
        output, code = f"[the sandbox failed: {error}]", None
    if len(output) > SHOWN:
        output = f"{output[:SHOWN // 2]}\n[{len(output) - SHOWN} characters left out]\n{output[-SHOWN // 2:]}"
    if code:
        output += f"\n[exit code {code}]"
    return output or "[no output]", code is None


def episode(client, env, prompt, max_turns, budget):
    """One attempt. Returns its turns, its cost and why it stopped; what it did is in env's sandbox."""
    messages = [{"role": "user", "content": prompt}]
    spent = 0.0
    for turn in range(1, max_turns + 1):
        response = client.messages.create(
            model=MODEL, max_tokens=16_000, system=SYSTEM, tools=[BASH], messages=messages,
            output_config={"effort": "medium"},
            cache_control={"type": "ephemeral"},  # the next turn reads this conversation from the cache
        )
        spent += cost(response.usage)
        # a call may only run when the model stopped to make it: after max_tokens or a refusal it can be cut off
        if response.stop_reason != "tool_use":
            return turn, spent, response.stop_reason
        if spent >= budget:
            return turn, spent, "budget"
        messages.append({"role": "assistant", "content": response.content})
        results = []
        for block in response.content:
            if block.type == "tool_use":
                output, failed = run_bash(env, block.input["command"])
                results.append({"type": "tool_result", "tool_use_id": block.id, "content": output, "is_error": failed})
        messages.append({"role": "user", "content": results})
    return max_turns, spent, "max_turns"


def read_prompt(task):
    """race-prompt.txt, when there is one, has what the task's own prompt only links to."""
    name = "race-prompt.txt" if os.path.exists(os.path.join(task, "race-prompt.txt")) else "prompt.txt"
    with open(os.path.join(task, name), encoding="utf-8") as f:
        return f.read()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("task", nargs="?", default=os.path.join(ROOT, "bench/trace-tasks/cel-js-106"))
    parser.add_argument("--episodes", type=int, default=1)
    parser.add_argument("--turns", type=int, default=40, help="per episode")
    parser.add_argument("--max-usd", type=float, default=0.30, help="for all episodes; the request that crosses it is the last")
    args = parser.parse_args()
    import anthropic  # here, so that the loop can be tested without it
    client = anthropic.Anthropic()
    total = 0.0
    with Env.from_task(args.task) as env:
        for number in range(1, args.episodes + 1):
            if total >= args.max_usd:
                print(f"stopping: ${total:.4f} of ${args.max_usd:.2f} spent")
                break
            env.reset()
            turns, spent, stopped = episode(client, env, read_prompt(args.task), args.turns, args.max_usd - total)
            total += spent
            reward = env.reward()
            print(f"episode {number}: reward {reward:.0f}, {turns} turns, ${spent:.4f}, stopped: {stopped}, "
                  f"grade: {env.last_grade}", flush=True)
    print(f"total ${total:.4f}")


if __name__ == "__main__":
    main()

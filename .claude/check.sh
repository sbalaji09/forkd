#!/usr/bin/env bash
# Copy to <repo>/.claude/check.sh and replace the commands with this repo's real ones.
# Runs every time Claude stops with uncommitted changes, so keep it FAST (aim < 60s).
# Full and slow suites belong in battletest/CI, not here.
set -euo pipefail

# Examples (delete what doesn't apply):
# npx prettier --check . && npx eslint . && npx tsc --noEmit && npx vitest run --changed
# ruff format --check . && ruff check . && mypy . && pytest -x -q tests/unit
# cmake --build build -j && ctest --test-dir build -L fast --output-on-failure
# cargo fmt --check && cargo clippy -q -- -D warnings && cargo test -q

echo "check.sh: replace me with real commands" >&2
exit 1

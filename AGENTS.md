# AGENTS.md

<!-- Every line should prevent a specific mistake. If you can't name the failure a line prevents, delete it.
     Don't describe the architecture or file layout; agents read the repo. Keep this under ~60 lines. -->

## Commands
- Install: <cmd>
- Build: <cmd>
- Run one test: <cmd path/to/test>
- Full tests: <cmd>
- Lint / format / typecheck: <cmd>

## Conventions agents can't infer
- <e.g. errors go through src/errors.*; never throw raw strings>
- Canonical example of a good <handler/module/test>: <path>

## Gotchas
- <e.g. legacy/ is still live; don't copy its patterns>
- <e.g. integration tests need X running; see .env.example>

## Learned from mistakes
<!-- Add one line each time you correct the agent on the same thing twice. Prune quarterly. -->

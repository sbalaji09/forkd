# cel-js issue 106

Made by `python/trace_to_task.py` from a real Claude Code session on [cel-js](https://github.com/marcbachmann/cel-js) (MIT, its licence is in the bundle), about [issue 106](https://github.com/marcbachmann/cel-js/issues/106).

- `prompt.txt` is the session's first message, unchanged. It links to the issue, which a sandbox can't reach.
- `race-prompt.txt` is the same message with the issue's text below it, for races. The converter didn't write it.
- One protected test, "should resolve operators by runtime type when the list gains elements", checks the exact text of an error (`no such overload: dyn<string> > int`). A right fix that words it differently fails that test.

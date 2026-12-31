# langextract issue 712

Made by `python/trace_to_task.py` from a real Claude Code session on [langextract](https://github.com/google/langextract) (Apache-2.0, its licence is in the bundle), about [issue 712](https://github.com/google/langextract/issues/712).

- `prompt.txt` is the session's first message, unchanged. It links to the issue, which a sandbox can't reach.
- `race-prompt.txt` is the same message with the issue's text below it, without its comments, for races. The converter didn't write it.
- The issue's text ends with a possible fix (repeat the order-preserving pass over the extractions it left unplaced), and the session's fix does that. An agent given `race-prompt.txt` is told the approach.
- The session changed the expected results of two existing tests, `test_extraction_alignment_shuffled_order_of_last_two_extractions` (ibuprofen) and `test_extraction_alignment_test_interleaved_extractions` (Naprosyn), from unmatched to an exact match. Those cases run with fuzzy alignment off, where the same bug left the extraction unaligned, so the change follows from the issue's possible fix. It goes beyond the symptom the issue reports, a wrong `MATCH_FUZZY`, so a fix of that symptom alone can fail these two.

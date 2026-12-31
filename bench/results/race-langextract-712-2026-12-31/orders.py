"""Prints how the langextract in this folder aligns 3,000 random lists of phrases, to compare two fixes with diff.

The texts repeat a few words, so that repeated and overlapping phrases, where fixes can differ, are common.
"""

import json, random
from langextract import resolver
from langextract.core import data
rng = random.Random(712)
words = "Lee Cho aspirin insulin gave took daily ten".split()
for case in range(3000):
    src = [rng.choice(words) for _ in range(rng.randint(4, 14))]
    texts = []
    for _ in range(rng.randint(2, 6)):
        i = rng.randrange(len(src)); texts.append(" ".join(src[i:i + rng.randint(1, 3)]))
    out = resolver.WordAligner().align_extractions([[data.Extraction("x", t) for t in texts]], " ".join(src))[0]
    spans = [(e.extraction_text, e.alignment_status and e.alignment_status.name, e.char_interval and [e.char_interval.start_pos, e.char_interval.end_pos]) for e in out]
    print(json.dumps([" ".join(src), texts, spans]))

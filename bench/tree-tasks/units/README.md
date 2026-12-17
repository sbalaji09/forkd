# units

A small library of three modules, each of which should behave exactly like a well-known npm package, without using it
or any other package:

- `src/duration.js`: `parseDuration(text)` and `formatDuration(ms, options)`, like `ms` 2.1.3 (`ms(text)`, and
  `ms(number, { long })`); `parseDuration` returns `null` where `ms` returns `undefined`.
- `src/bytes.js`: `formatBytes(n, options)` and `parseBytes(text)`, like `bytes` 3.1.2 (`bytes.format`, `bytes.parse`).
- `src/case.js`: `camelCase(input, options)`, like `camelcase` 6.3.0.

`src/index.js` re-exports every module's functions. The tests in `test/` hold expected values taken from those
packages. Run them with `node --test`.

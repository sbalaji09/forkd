# lib5

Five independent modules, each of which should behave exactly like a well-known npm package, without using it or any
other package (Node's built-in `node:` modules are fine):

- `src/semver.js`: `valid(version)`, `compare(a, b)`, `satisfies(version, range)` and `inc(version, release, identifier)`,
  like `semver` 7.6.3 (`semver.valid`, `semver.compare`, `semver.satisfies`, `semver.inc`), with its default options.
- `src/qs.js`: `parse(string)` and `stringify(object)`, like `qs` 6.13.0 with its default options.
- `src/mustache.js`: `render(template, view, partials)`, like `mustache` 4.2.0 (`Mustache.render`).
- `src/ini.js`: `parse(string)` and `stringify(object)`, like `ini` 4.1.3.
- `src/dotenv.js`: `parse(string)`, like `dotenv` 16.4.5 (`dotenv.parse`).

The tests in `test/` hold expected values taken from those packages, compared as JSON (so `undefined` is `null`). Run
one module's tests with `node --test test/<module>.test.js`, or all of them with `node --test`.

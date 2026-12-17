// Writes the tests of bench/tree-tasks/units from the packages each module must match: ms 2.1.3, bytes 3.1.2 and
// camelcase 6.3.0. Kept outside the task so the agents don't see it.
// usage: npm i ms@2.1.3 bytes@3.1.2 camelcase@6.3.0 in a scratch folder, then NODE_PATH=<it>/node_modules node gen-units.js
const fs = require('fs');
const ms = require('ms'), bytes = require('bytes'), camelcase = require('camelcase');

function write(file, requireLine, cases) {
  const lines = ["const test = require('node:test');", "const assert = require('node:assert');", requireLine, '',
    'const cases = [', ...cases.map((c) => `  ${JSON.stringify(c)},`), '];', '',
    'for (const [fn, args, expected] of cases) {',
    '  test(`${fn}(${args.map((a) => JSON.stringify(a)).join(", ")})`, () => {',
    '    assert.deepStrictEqual(m[fn](...args), expected);', '  });', '}', ''];
  fs.writeFileSync(`${__dirname}/units/test/${file}`, lines.join('\n'));
}
const call = (fn, f) => (...args) => [fn, args, f(...args) ?? null];

const parse = call('parseDuration', (s) => (Number.isNaN(ms(s)) ? null : ms(s)));
const fmt = call('formatDuration', (n, o) => ms(n, o));
write('duration.test.js', "const m = require('../src/duration');", [
  ...['100', '2 days', '1d', '10h', '2.5 hrs', '2h', '1m', '5s', '1y', '100ms', '-3 days', '-1h', '-200', '.5ms', '1 week',
      '3 weeks', '1.5H', '53 milliseconds', '17 msecs', '1 sec', '1 min', '1 hr', '2 yrs', '☃', '10-.5', 'ms', '1 lightyear',
      ' 1 h'].map((s) => parse(s)),
  ...[500, 1000, 10000, 60000, 3600000, 86400000, 604800000, 31557600000, -1000, 1500, 89999, 90000, 234234234]
      .flatMap((n) => [fmt(n), fmt(n, { long: true })]),
]);

const fb = call('formatBytes', (n, o) => bytes.format(n, o));
const pb = call('parseBytes', (s) => bytes.parse(s));
write('bytes.test.js', "const m = require('../src/bytes');", [
  ...[0, 1, 1000, 1024, 1536, 1048576, 1073741824, 1099511627776, 1125899906842624, -1536, 1.5, 123456789].map((n) => fb(n)),
  fb(1536, { decimalPlaces: 0 }), fb(1000, { fixedDecimals: true }), fb(1024 * 1024 * 3.123, { thousandsSeparator: ',' }),
  fb(1536, { unitSeparator: ' ' }), fb(1024, { unit: 'B' }), fb(1048576, { unit: 'kb', thousandsSeparator: ',' }),
  ...['1KB', '1kb', '1.5MB', '1 GB', '1TB', '1PB', '100', '-1.5KB', '1.5', 'abc', '1Mb', ' 2 kb '].map((s) => pb(s)),
]);

const cc = call('camelCase', (s, o) => camelcase(s, o));
write('case.test.js', "const m = require('../src/case');", [
  ...['foo', 'foo-bar', 'foo-bar-baz', 'foo--bar', '--foo-bar', '--foo--bar', 'FOO-BAR', 'FOÈ-BAR', '-foo-bar-', '--foo.bar',
      'foo_bar', '__foo__bar__', 'foo bar', 'fooBar', 'XMLHttpRequest', 'ajaxXMLHttpRequest', 'h2w', 'A::a', 'Hello1World',
      'hello1world', 'mGridCol6@md', 'A::b', 'foo bar?', 'foo bar!', 'foo bar$', 'foo-bar#', '', '-'].map((s) => cc(s)),
  cc(['foo', 'bar']), cc(['__foo__', '--bar']), cc('foo-bar', { pascalCase: true }), cc('XMLHttpRequest', { pascalCase: true }),
  cc('fooBAR', { preserveConsecutiveUppercase: true }), cc('XMLHttpRequest', { preserveConsecutiveUppercase: true }),
  cc('foo-bar-BAZ', { pascalCase: true, preserveConsecutiveUppercase: true }),
]);

fs.writeFileSync(`${__dirname}/units/test/index.test.js`, [
  "const test = require('node:test');", "const assert = require('node:assert');", '',
  "test('src/index.js exports every function', () => {",
  "  const m = require('../src');",
  "  for (const fn of ['parseDuration', 'formatDuration', 'formatBytes', 'parseBytes', 'camelCase']) {",
  "    assert.strictEqual(typeof m[fn], 'function', fn);", '  }', '});', '',
  "test('src/ uses no packages, only its own files', () => {",
  "  const fs = require('fs'), path = require('path');",
  "  for (const f of fs.readdirSync(path.join(__dirname, '../src'))) {",
  "    const code = fs.readFileSync(path.join(__dirname, '../src', f), 'utf8');",
  "    for (const [, name] of code.matchAll(/require\\(\\s*['\"`]([^'\"`]+)/g)) assert.ok(name.startsWith('.'), `${f} requires ${name}`);",
  '  }', '});', ''].join('\n'));
console.log('wrote the tests');

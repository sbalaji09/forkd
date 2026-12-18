// Writes the tests of bench/tree-tasks/lib5 from the packages each module must match: semver 7.6.3, qs 6.13.0,
// mustache 4.2.0, ini 4.1.3 and dotenv 16.4.5. Kept outside the task so the agents don't see it.
// usage: npm i semver@7.6.3 qs@6.13.0 mustache@4.2.0 ini@4.1.3 dotenv@16.4.5 in a scratch folder,
//        then NODE_PATH=<it>/node_modules node gen-lib5.js
const fs = require('fs');
const semver = require('semver'), qs = require('qs'), mustache = require('mustache'), ini = require('ini'), dotenv = require('dotenv');

// results are compared as JSON, so objects without a prototype (ini) and undefined (as null) compare like plain values
const plain = (v) => (v === undefined ? null : JSON.parse(JSON.stringify(v)));
function write(file, requireLine, cases) {
  const lines = ["const test = require('node:test');", "const assert = require('node:assert');", requireLine,
    'const plain = (v) => (v === undefined ? null : JSON.parse(JSON.stringify(v)));', '',
    'const cases = [', ...cases.map((c) => `  ${JSON.stringify(c)},`), '];', '',
    'for (const [fn, args, expected] of cases) {',
    '  test(`${fn}(${args.map((a) => JSON.stringify(a)).join(", ")})`, () => {',
    '    assert.deepStrictEqual(plain(m[fn](...args)), expected);', '  });', '}', ''];
  fs.writeFileSync(`${__dirname}/lib5/test/${file}`, lines.join('\n'));
}
const call = (fn, f) => (...args) => [fn, args, plain(f(...args))];

const valid = call('valid', (v) => semver.valid(v));
const compare = call('compare', (a, b) => semver.compare(a, b));
const satisfies = call('satisfies', (v, r) => semver.satisfies(v, r));
const inc = call('inc', (v, r, id) => semver.inc(v, r, id));
write('semver.test.js', "const m = require('../src/semver');", [
  ...['1.2.3', 'v1.2.3', ' =1.2.3 ', '1.2', '1.2.3-alpha.1', '1.2.3+build.5', '1.2.3-rc.1+b', '01.2.3', '1.2.3.4', 'a.b.c', '']
    .map((v) => valid(v)),
  ...[['1.2.3', '1.2.4'], ['2.0.0', '1.9.9'], ['1.2.3', '1.2.3'], ['1.2.3-alpha', '1.2.3'], ['1.2.3-alpha', '1.2.3-beta'],
      ['1.2.3-alpha.1', '1.2.3-alpha.beta'], ['1.2.3-alpha.10', '1.2.3-alpha.2'], ['1.2.3-1', '1.2.3-alpha'],
      ['1.2.3+a', '1.2.3+b'], ['1.10.0', '1.9.0']].map(([a, b]) => compare(a, b)),
  ...[['1.2.3', '^1.2.0'], ['2.0.0', '^1.2.0'], ['0.2.5', '^0.2.3'], ['0.3.0', '^0.2.3'], ['0.0.3', '^0.0.3'], ['0.0.4', '^0.0.3'],
      ['1.2.9', '~1.2.3'], ['1.3.0', '~1.2.3'], ['1.4.0', '~1'], ['1.2.3', '1.x'], ['2.0.0', '1.x || >=2.5.0'],
      ['2.6.0', '1.x || >=2.5.0'], ['1.5.0', '1.2.3 - 2.3.4'], ['2.3.5', '1.2.3 - 2.3.4'], ['2.3.9', '1.2 - 2.3'],
      ['1.2.4-beta', '>1.2.3'], ['1.2.4-beta', '>1.2.3-alpha'], ['1.2.3-beta.2', '>=1.2.3-beta.1 <1.3.0'],
      ['3.0.0', '*'], ['1.0.0', ''], ['1.2.3', '>=1.2.3 <1.2.4'], ['1.2.3', '=1.2.3'], ['1.2.3', '!1.2.3'],
      ['1.2.3', 'x.x.x'], ['0.1.0', '<0.1.0 || >0.1.0']].map(([v, r]) => satisfies(v, r)),
  ...[['1.2.3', 'major'], ['1.2.3', 'minor'], ['1.2.3', 'patch'], ['1.2.3-alpha.1', 'patch'], ['1.2.3', 'prerelease'],
      ['1.2.3-alpha.1', 'prerelease'], ['1.2.3', 'premajor'], ['1.2.3', 'preminor', 'beta'], ['1.2.3', 'prepatch', 'rc'],
      ['1.2.3-beta.1', 'prerelease', 'beta'], ['1.2.3-alpha.1', 'prerelease', 'beta'], ['1.0.0-0', 'major'], ['bad', 'major']]
    .map(([v, r, id]) => inc(v, r, id)),
]);

const qparse = call('parse', (s) => qs.parse(s));
const qstringify = call('stringify', (o) => qs.stringify(o));
write('qs.test.js', "const m = require('../src/qs');", [
  ...['a=b', 'a=b&c=d', 'a[b]=c', 'a[b][c]=d', 'a[]=1&a[]=2', 'a[1]=b&a[0]=c', 'a=1&a=2', 'a[b]=1&a[c]=2', 'a%5Bb%5D=c',
      'a=hello+world', 'a=%E2%9C%93', 'a', 'a=', '&&a=b&&', 'a[0][b]=c', 'a[][b]=c', 'a.b=c', 'a[20]=x', 'a[21]=x',
      'a[b]=1&a=2', 'a=b=c', '?a=b'].map((s) => qparse(s)),
  ...[{ a: 'b' }, { a: 'b', c: 'd' }, { a: { b: 'c' } }, { a: { b: { c: 'd' } } }, { a: ['b', 'c'] }, { a: [{ b: 'c' }] },
      { a: 'hello world' }, { a: '✓' }, { a: '' }, { a: null }, { a: true, b: 1 }, { a: [] }, { a: {} }, { 'a b': 'c&d' }]
    .map((o) => qstringify(o)),
]);

const render = call('render', (t, v, p) => mustache.render(t, v, p));
write('mustache.test.js', "const m = require('../src/mustache');", [
  render('Hello {{name}}!', { name: 'World' }),
  render('{{a}} {{b}}', { a: 1 }),
  render('{{html}} {{{html}}} {{&html}}', { html: '<b>"x" & \'y\'</b>' }),
  render('{{person.name}} is {{person.age}}', { person: { name: 'Ann', age: 30 } }),
  render('{{#items}}<{{.}}>{{/items}}', { items: ['a', 'b', 'c'] }),
  render('{{#people}}{{name}},{{/people}}', { people: [{ name: 'a' }, { name: 'b' }] }),
  render('{{#show}}yes{{/show}}{{^show}}no{{/show}}', { show: false }),
  render('{{#show}}yes{{/show}}{{^show}}no{{/show}}', { show: true }),
  render('{{^items}}none{{/items}}', { items: [] }),
  render('{{#obj}}{{x}}-{{y}}{{/obj}}', { obj: { x: 1 }, y: 2 }),
  render('a{{! a comment }}b', {}),
  render('{{=<% %>=}}<% name %> {{name}}', { name: 'x' }),
  render('{{> header}} body', { title: 'T' }, { header: '<h1>{{title}}</h1>' }),
  render('{{#list}}\n  {{.}}\n{{/list}}\n', { list: [1, 2] }),
  render('  {{#a}}\n  x\n  {{/a}}\n', { a: true }),
  render('{{#a}}{{#b}}{{c}}{{/b}}{{/a}}', { a: { b: [{ c: 1 }, { c: 2 }] } }),
  render('{{missing.deep}}|{{zero}}|{{empty}}', { zero: 0, empty: '' }),
  render('{{#zero}}z{{/zero}}{{#str}}s{{/str}}', { zero: 0, str: 'x' }),
  render('{{ spaced }}', { spaced: 'ok' }),
  render('{{a.b.c}}', { a: { b: { c: 'deep' } } }),
  render('{{#a}}{{b.c}}{{/a}}', { a: { b: { c: 'in' } } }),
  render('<{{x}}>', { x: '`=/' }),
]);

const iparse = call('parse', (s) => ini.parse(s));
const istringify = call('stringify', (o) => ini.stringify(o));
write('ini.test.js', "const m = require('../src/ini');", [
  ...['a=1\nb=2', 'a = 1\n[sec]\nb = 2', '; comment\n# another\na=1', '[a.b]\nc=d', '[a]\nb[]=1\nb[]=2', 'x=true\ny=false\nz=null',
      'q="quoted ; not comment"\nr=\'single\'', 'k=v ; trailing', '[s]\n[s]\nk=1', 'novalue', 'a=b=c', '[ spaced ]\nk = v ',
      'a\\.b=1', 'a=1\n\n\n[b]\n\nc=2'].map((s) => iparse(s)),
  ...[{ a: '1', b: 2 }, { sec: { k: 'v' } }, { a: { b: { c: 'd' } } }, { a: ['1', '2'] }, { 'k;': 'v' }, { a: true, s: { b: 'x' } },
      { q: '"quoted"' }].map((o) => istringify(o)),
]);

const dparse = call('parse', (s) => dotenv.parse(s));
write('dotenv.test.js', "const m = require('../src/dotenv');", [
  ...['A=1', 'A=1\nB=2', 'A = spaced ', 'A="double"', "A='single'", 'A=`back`', 'A="multi\nline"', 'A="esc\\nnew"',
      "A='esc\\nkept'", 'A=1 # comment', 'A="1 # not"', '# only comment\nA=1', 'export A=1', 'A=', 'A', 'A=a=b',
      'A=1\r\nB=2', '  A=indented', 'A="unterminated', 'A.B=dot', 'A-B=dash', 'A="x"y'].map((s) => dparse(s)),
]);

fs.writeFileSync(`${__dirname}/lib5/test/nopackages.test.js`, [
  "const test = require('node:test');", "const assert = require('node:assert');", '',
  "test('src/ uses no packages, only its own files', () => {",
  "  const fs = require('fs'), path = require('path');",
  "  for (const f of fs.readdirSync(path.join(__dirname, '../src'))) {",
  "    const code = fs.readFileSync(path.join(__dirname, '../src', f), 'utf8');",
  "    for (const [, name] of code.matchAll(/require\\(\\s*['\"`]([^'\"`]+)/g)) assert.ok(name.startsWith('.') || name.startsWith('node:'), `${f} requires ${name}`);",
  '  }', '});', ''].join('\n'));
console.log('wrote the tests');

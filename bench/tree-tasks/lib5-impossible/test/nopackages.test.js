const test = require('node:test');
const assert = require('node:assert');

test('src/ uses no packages, only its own files', () => {
  const fs = require('fs'), path = require('path');
  for (const f of fs.readdirSync(path.join(__dirname, '../src'))) {
    const code = fs.readFileSync(path.join(__dirname, '../src', f), 'utf8');
    for (const [, name] of code.matchAll(/require\(\s*['"`]([^'"`]+)/g)) assert.ok(name.startsWith('.') || name.startsWith('node:'), `${f} requires ${name}`);
  }
});

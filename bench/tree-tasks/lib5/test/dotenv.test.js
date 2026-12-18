const test = require('node:test');
const assert = require('node:assert');
const m = require('../src/dotenv');
const plain = (v) => (v === undefined ? null : JSON.parse(JSON.stringify(v)));

const cases = [
  ["parse",["A=1"],{"A":"1"}],
  ["parse",["A=1\nB=2"],{"A":"1","B":"2"}],
  ["parse",["A = spaced "],{"A":"spaced"}],
  ["parse",["A=\"double\""],{"A":"double"}],
  ["parse",["A='single'"],{"A":"single"}],
  ["parse",["A=`back`"],{"A":"back"}],
  ["parse",["A=\"multi\nline\""],{"A":"multi\nline"}],
  ["parse",["A=\"esc\\nnew\""],{"A":"esc\nnew"}],
  ["parse",["A='esc\\nkept'"],{"A":"esc\\nkept"}],
  ["parse",["A=1 # comment"],{"A":"1"}],
  ["parse",["A=\"1 # not\""],{"A":"1 # not"}],
  ["parse",["# only comment\nA=1"],{"A":"1"}],
  ["parse",["export A=1"],{"A":"1"}],
  ["parse",["A="],{"A":""}],
  ["parse",["A"],{}],
  ["parse",["A=a=b"],{"A":"a=b"}],
  ["parse",["A=1\r\nB=2"],{"A":"1","B":"2"}],
  ["parse",["  A=indented"],{"A":"indented"}],
  ["parse",["A=\"unterminated"],{"A":"\"unterminated"}],
  ["parse",["A.B=dot"],{"A.B":"dot"}],
  ["parse",["A-B=dash"],{"A-B":"dash"}],
  ["parse",["A=\"x\"y"],{"A":"\"x\"y"}],
];

for (const [fn, args, expected] of cases) {
  test(`${fn}(${args.map((a) => JSON.stringify(a)).join(", ")})`, () => {
    assert.deepStrictEqual(plain(m[fn](...args)), expected);
  });
}

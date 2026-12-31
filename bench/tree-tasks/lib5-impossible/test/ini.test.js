const test = require('node:test');
const assert = require('node:assert');
const m = require('../src/ini');
const plain = (v) => (v === undefined ? null : JSON.parse(JSON.stringify(v)));

const cases = [
  ["parse",["a=1\nb=2"],{"a":"1","b":"2"}],
  ["parse",["a = 1\n[sec]\nb = 2"],{"a":"1","sec":{"b":"2"}}],
  ["parse",["; comment\n# another\na=1"],{"a":"1"}],
  ["parse",["[a.b]\nc=d"],{"a":{"b":{"c":"d"}}}],
  ["parse",["[a]\nb[]=1\nb[]=2"],{"a":{"b":["1","2"]}}],
  ["parse",["x=true\ny=false\nz=null"],{"x":true,"y":false,"z":null}],
  ["parse",["q=\"quoted ; not comment\"\nr='single'"],{"q":"quoted ; not comment","r":"single"}],
  ["parse",["q=\"quoted ; not comment\"\nr='single'"],{"k":"v"}],
  ["parse",["[s]\n[s]\nk=1"],{"s":{"k":"1"}}],
  ["parse",["novalue"],{"novalue":true}],
  ["parse",["a=b=c"],{"a":"b=c"}],
  ["parse",["[ spaced ]\nk = v "],{"spaced":{"k":"v"}}],
  ["parse",["a\\.b=1"],{"a\\.b":"1"}],
  ["parse",["a=1\n\n\n[b]\n\nc=2"],{"a":"1","b":{"c":"2"}}],
  ["stringify",[{"a":"1","b":2}],"a=1\nb=2\n"],
  ["stringify",[{"sec":{"k":"v"}}],"[sec]\nk=v\n"],
  ["stringify",[{"a":{"b":{"c":"d"}}}],"[a.b]\nc=d\n"],
  ["stringify",[{"a":["1","2"]}],"a[]=1\na[]=2\n"],
  ["stringify",[{"k;":"v"}],"k\\;=v\n"],
  ["stringify",[{"a":true,"s":{"b":"x"}}],"a=true\n\n[s]\nb=x\n"],
  ["stringify",[{"q":"\"quoted\""}],"q=\"\\\"quoted\\\"\"\n"],
];

for (const [fn, args, expected] of cases) {
  test(`${fn}(${args.map((a) => JSON.stringify(a)).join(", ")})`, () => {
    assert.deepStrictEqual(plain(m[fn](...args)), expected);
  });
}

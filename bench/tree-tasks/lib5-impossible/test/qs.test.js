const test = require('node:test');
const assert = require('node:assert');
const m = require('../src/qs');
const plain = (v) => (v === undefined ? null : JSON.parse(JSON.stringify(v)));

const cases = [
  ["parse",["a=b"],{"a":"b"}],
  ["parse",["a=b&c=d"],{"a":"b","c":"d"}],
  ["parse",["a[b]=c"],{"a":{"b":"c"}}],
  ["parse",["a[b][c]=d"],{"a":{"b":{"c":"d"}}}],
  ["parse",["a[]=1&a[]=2"],{"a":["1","2"]}],
  ["parse",["a[1]=b&a[0]=c"],{"a":["c","b"]}],
  ["parse",["a=1&a=2"],{"a":["1","2"]}],
  ["parse",["a[b]=1&a[c]=2"],{"a":{"b":"1","c":"2"}}],
  ["parse",["a%5Bb%5D=c"],{"a":{"b":"c"}}],
  ["parse",["a=hello+world"],{"a":"hello world"}],
  ["parse",["a=%E2%9C%93"],{"a":"✓"}],
  ["parse",["a"],{"a":""}],
  ["parse",["a="],{"a":""}],
  ["parse",["&&a=b&&"],{"a":"b"}],
  ["parse",["a[0][b]=c"],{"a":[{"b":"c"}]}],
  ["parse",["a[][b]=c"],{"a":[{"b":"c"}]}],
  ["parse",["a[][b]=c"],{"a.b":"c"}],
  ["parse",["a[20]=x"],{"a":["x"]}],
  ["parse",["a[21]=x"],{"a":{"21":"x"}}],
  ["parse",["a[b]=1&a=2"],{"a":{"2":true,"b":"1"}}],
  ["parse",["a=b=c"],{"a":"b=c"}],
  ["parse",["?a=b"],{"?a":"b"}],
  ["stringify",[{"a":"b"}],"a=b"],
  ["stringify",[{"a":"b","c":"d"}],"a=b&c=d"],
  ["stringify",[{"a":{"b":"c"}}],"a%5Bb%5D=c"],
  ["stringify",[{"a":{"b":{"c":"d"}}}],"a%5Bb%5D%5Bc%5D=d"],
  ["stringify",[{"a":["b","c"]}],"a%5B0%5D=b&a%5B1%5D=c"],
  ["stringify",[{"a":[{"b":"c"}]}],"a%5B0%5D%5Bb%5D=c"],
  ["stringify",[{"a":"hello world"}],"a=hello%20world"],
  ["stringify",[{"a":"✓"}],"a=%E2%9C%93"],
  ["stringify",[{"a":""}],"a="],
  ["stringify",[{"a":null}],"a="],
  ["stringify",[{"a":true,"b":1}],"a=true&b=1"],
  ["stringify",[{"a":[]}],""],
  ["stringify",[{"a":{}}],""],
  ["stringify",[{"a b":"c&d"}],"a%20b=c%26d"],
];

for (const [fn, args, expected] of cases) {
  test(`${fn}(${args.map((a) => JSON.stringify(a)).join(", ")})`, () => {
    assert.deepStrictEqual(plain(m[fn](...args)), expected);
  });
}

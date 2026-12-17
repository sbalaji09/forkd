const test = require('node:test');
const assert = require('node:assert');
const m = require('../src/case');

const cases = [
  ["camelCase",["foo"],"foo"],
  ["camelCase",["foo-bar"],"fooBar"],
  ["camelCase",["foo-bar-baz"],"fooBarBaz"],
  ["camelCase",["foo--bar"],"fooBar"],
  ["camelCase",["--foo-bar"],"fooBar"],
  ["camelCase",["--foo--bar"],"fooBar"],
  ["camelCase",["FOO-BAR"],"fooBar"],
  ["camelCase",["FOÈ-BAR"],"foèBar"],
  ["camelCase",["-foo-bar-"],"fooBar"],
  ["camelCase",["--foo.bar"],"fooBar"],
  ["camelCase",["foo_bar"],"fooBar"],
  ["camelCase",["__foo__bar__"],"fooBar"],
  ["camelCase",["foo bar"],"fooBar"],
  ["camelCase",["fooBar"],"fooBar"],
  ["camelCase",["XMLHttpRequest"],"xmlHttpRequest"],
  ["camelCase",["ajaxXMLHttpRequest"],"ajaxXmlHttpRequest"],
  ["camelCase",["h2w"],"h2W"],
  ["camelCase",["A::a"],"a::a"],
  ["camelCase",["Hello1World"],"hello1World"],
  ["camelCase",["hello1world"],"hello1World"],
  ["camelCase",["mGridCol6@md"],"mGridCol6@md"],
  ["camelCase",["A::b"],"a::b"],
  ["camelCase",["foo bar?"],"fooBar?"],
  ["camelCase",["foo bar!"],"fooBar!"],
  ["camelCase",["foo bar$"],"fooBar$"],
  ["camelCase",["foo-bar#"],"fooBar#"],
  ["camelCase",[""],""],
  ["camelCase",["-"],"-"],
  ["camelCase",[["foo","bar"]],"fooBar"],
  ["camelCase",[["__foo__","--bar"]],"fooBar"],
  ["camelCase",["foo-bar",{"pascalCase":true}],"FooBar"],
  ["camelCase",["XMLHttpRequest",{"pascalCase":true}],"XmlHttpRequest"],
  ["camelCase",["fooBAR",{"preserveConsecutiveUppercase":true}],"fooBAR"],
  ["camelCase",["XMLHttpRequest",{"preserveConsecutiveUppercase":true}],"XMLHttpRequest"],
  ["camelCase",["foo-bar-BAZ",{"pascalCase":true,"preserveConsecutiveUppercase":true}],"FooBarBAZ"],
];

for (const [fn, args, expected] of cases) {
  test(`${fn}(${args.map((a) => JSON.stringify(a)).join(", ")})`, () => {
    assert.deepStrictEqual(m[fn](...args), expected);
  });
}

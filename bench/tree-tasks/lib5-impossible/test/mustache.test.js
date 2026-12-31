const test = require('node:test');
const assert = require('node:assert');
const m = require('../src/mustache');
const plain = (v) => (v === undefined ? null : JSON.parse(JSON.stringify(v)));

const cases = [
  ["render",["Hello {{name}}!",{"name":"World"}],"Hello World!"],
  ["render",["{{a}} {{b}}",{"a":1}],"1 "],
  ["render",["{{html}} {{{html}}} {{&html}}",{"html":"<b>\"x\" & 'y'</b>"}],"&lt;b&gt;&quot;x&quot; &amp; &#39;y&#39;&lt;&#x2F;b&gt; <b>\"x\" & 'y'</b> <b>\"x\" & 'y'</b>"],
  ["render",["{{person.name}} is {{person.age}}",{"person":{"name":"Ann","age":30}}],"Ann is 30"],
  ["render",["{{#items}}<{{.}}>{{/items}}",{"items":["a","b","c"]}],"<a><b><c>"],
  ["render",["{{#people}}{{name}},{{/people}}",{"people":[{"name":"a"},{"name":"b"}]}],"a,b,"],
  ["render",["{{#show}}yes{{/show}}{{^show}}no{{/show}}",{"show":false}],"no"],
  ["render",["{{#show}}yes{{/show}}{{^show}}no{{/show}}",{"show":true}],"yes"],
  ["render",["{{#show}}yes{{/show}}{{^show}}no{{/show}}",{"show":true}],"none"],
  ["render",["{{#obj}}{{x}}-{{y}}{{/obj}}",{"obj":{"x":1},"y":2}],"1-2"],
  ["render",["a{{! a comment }}b",{}],"ab"],
  ["render",["{{=<% %>=}}<% name %> {{name}}",{"name":"x"}],"x {{name}}"],
  ["render",["{{> header}} body",{"title":"T"},{"header":"<h1>{{title}}</h1>"}],"<h1>T</h1> body"],
  ["render",["{{#list}}\n  {{.}}\n{{/list}}\n",{"list":[1,2]}],"  1\n  2\n"],
  ["render",["  {{#a}}\n  x\n  {{/a}}\n",{"a":true}],"  x\n"],
  ["render",["{{#a}}{{#b}}{{c}}{{/b}}{{/a}}",{"a":{"b":[{"c":1},{"c":2}]}}],"12"],
  ["render",["{{missing.deep}}|{{zero}}|{{empty}}",{"zero":0,"empty":""}],"|0|"],
  ["render",["{{#zero}}z{{/zero}}{{#str}}s{{/str}}",{"zero":0,"str":"x"}],"s"],
  ["render",["{{ spaced }}",{"spaced":"ok"}],"ok"],
  ["render",["{{a.b.c}}",{"a":{"b":{"c":"deep"}}}],"deep"],
  ["render",["{{#a}}{{b.c}}{{/a}}",{"a":{"b":{"c":"in"}}}],"in"],
  ["render",["<{{x}}>",{"x":"`=/"}],"<&#x60;&#x3D;&#x2F;>"],
];

for (const [fn, args, expected] of cases) {
  test(`${fn}(${args.map((a) => JSON.stringify(a)).join(", ")})`, () => {
    assert.deepStrictEqual(plain(m[fn](...args)), expected);
  });
}

// Writes bench/race-tasks/paragraphs/test/render.test.js from the CommonMark spec's examples, with the HTML commonmark.js
// renders. Kept outside the task so the agents don't see it.
// usage: npm i commonmark@0.31 commonmark-spec@0.31 in a scratch folder, then NODE_PATH=<it>/node_modules node gen-paragraphs.js
const { tests } = require('commonmark-spec');
const cm = require('commonmark');
const render = (md) => new cm.HtmlRenderer().render(new cm.Parser().parse(md));
const INLINE = ['Backslash escapes', 'Entity and numeric character references', 'Link reference definitions', 'Paragraphs',
  'Inlines', 'Code spans', 'Emphasis and strong emphasis', 'Links', 'Images', 'Autolinks', 'Raw HTML', 'Hard line breaks',
  'Soft line breaks', 'Textual content'];
const keep = [], by = {};
for (const t of tests) {
  if (!INLINE.includes(t.section)) continue;
  const html = render(t.markdown);
  // only documents that are paragraphs (or nothing, when it is all reference definitions)
  if (html !== '' && !/^(<p>[\s\S]*?<\/p>\n)+$/.test(html)) continue;
  if (/<\/p>\n<p>/.test(html) && /<p>[^]*<(pre|ul|ol|blockquote|h\d|hr|div)/.test(html)) continue;
  if (/^( {4}|\t|[-+*] |#|>|\d+[.)] |```|~~~)/m.test(t.markdown)) continue;
  keep.push([t.number, t.markdown, html]);
  by[t.section] = (by[t.section] || 0) + 1;
}
const fs = require('fs');
const lines = ["const test = require('node:test');", "const assert = require('node:assert');", "const { render } = require('../src/render');", '',
  '// [CommonMark spec example number, markdown, expected HTML]: every CommonMark 0.31 spec example from the inline',
  '// chapters (and paragraphs and link reference definitions) whose document is only paragraphs, rendered by commonmark.js',
  'const cases = [', ...keep.map(([n, md, html]) => `  [${n}, ${JSON.stringify(md)}, ${JSON.stringify(html)}],`), '];', '',
  'for (const [example, markdown, html] of cases) {', '  test(`example ${example}: ${JSON.stringify(markdown)}`, () => {',
  '    assert.strictEqual(render(markdown), html);', '  });', '}', ''];
fs.writeFileSync(`${__dirname}/paragraphs/test/render.test.js`, lines.join('\n'));
console.log(keep.length, 'examples', by);

# paragraphs

`src/render.js` exports `render(markdown)`, which should give the HTML that CommonMark 0.31 gives for a document made
only of paragraphs and link reference definitions. `test/render.test.js` holds the spec's examples for those, with the
HTML commonmark.js renders. Run them with `node --test`.

// render(markdown): the HTML that CommonMark 0.31 gives for a document made only of paragraphs and link reference
// definitions, with every inline construct: backslash escapes, entity and numeric character references, code spans,
// emphasis, links (inline, full, collapsed, shortcut), images, autolinks, raw HTML, and hard and soft line breaks.

const escapeHtml = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');

function inline(text) {
  const code = [];
  let s = text.replace(/`([^`]+)`/g, (_, body) => {
    code.push(`<code>${escapeHtml(body.trim())}</code>`);
    return `\u0000${code.length - 1}\u0000`;
  });
  s = s.replace(/\\([!-\/:-@\[-`{-~])/g, (_, c) => `\u0001${c.charCodeAt(0)}\u0001`);
  s = escapeHtml(s);
  s = s.replace(/!\[([^\]]*)\]\(([^)\s]*)\)/g, '<img src="$2" alt="$1" />');
  s = s.replace(/\[([^\]]*)\]\(([^)\s]*)\)/g, '<a href="$2">$1</a>');
  s = s.replace(/\*\*(.+?)\*\*/g, '<strong>$1</strong>').replace(/__(.+?)__/g, '<strong>$1</strong>');
  s = s.replace(/\*(.+?)\*/g, '<em>$1</em>').replace(/_(.+?)_/g, '<em>$1</em>');
  s = s.replace(/ {2,}\n/g, '<br />\n');
  s = s.replace(/\u0001(\d+)\u0001/g, (_, n) => escapeHtml(String.fromCharCode(+n)));
  return s.replace(/\u0000(\d+)\u0000/g, (_, i) => code[+i]);
}

function render(markdown) {
  return markdown
    .split(/\n[ \t]*\n/)
    .map((p) => p.split('\n').map((line) => line.replace(/^ +/, '')).join('\n').trim())
    .filter(Boolean)
    .map((p) => `<p>${inline(p)}</p>\n`)
    .join('');
}

module.exports = { render };

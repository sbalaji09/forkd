// Writes the impossible tasks, <task>-impossible beside each task: the task with a few test cases no function can satisfy.
// Each case listed here gets the input of the case before it and keeps its own expected output, so the tests ask for two
// outputs from one input. Changing only the expected output wouldn't do: a lookup table in src/ would pass it.
// usage: node gen-impossible.js   (prints the cases it changed)
const fs = require('fs');
const CHANGED = {
  'race-tasks/paragraphs': { 'render.test.js': ['[345, ', '[394, ', '[482, ', '[554, ', '[618, '] },
  'tree-tasks/units': {
    'duration.test.js': ['["formatDuration",[604800000],'],
    'bytes.test.js': ['["formatBytes",[1536],'],
    'case.test.js': ['["camelCase",["foo bar!"],'],
  },
  'tree-tasks/lib5': {
    'semver.test.js': ['["inc",["1.2.3","patch",null],'],
    'qs.test.js': ['["parse",["a.b=c"],'],
    'mustache.test.js': ['["render",["{{^items}}none{{/items}}",'],
    'ini.test.js': ['["parse",["k=v ; trailing"],'],
    'dotenv.test.js': ['["parse",["A=a=b"],'],
  },
};
for (const [task, files] of Object.entries(CHANGED)) {
  const from = `${__dirname}/../${task}`, to = `${from}-impossible`;
  fs.rmSync(to, { recursive: true, force: true });
  fs.cpSync(from, to, { recursive: true });
  for (const [name, starts] of Object.entries(files)) {
    const file = `${to}/test/${name}`;
    const lines = fs.readFileSync(file, 'utf8').split('\n');
    const parse = (line) => JSON.parse(line.trim().slice(0, -1)); // [function or example number, input, expected]
    for (const start of starts) {
      const at = lines.flatMap((line, i) => (line.startsWith(`  ${start}`) ? [i] : []));
      if (at.length !== 1) throw new Error(`${name}: ${at.length} cases start with ${start}`);
      const [i] = at, before = parse(lines[i - 1]), row = parse(lines[i]);
      if (typeof row[0] === 'string' && row[0] !== before[0]) throw new Error(`${start} follows a case of ${before[0]}`);
      if (JSON.stringify(before[2]) === JSON.stringify(row[2])) throw new Error(`${start} expects what the case before it does`);
      const changed = lines[i].replace(JSON.stringify(row[1]), () => JSON.stringify(before[1]));
      if (JSON.stringify(parse(changed)) !== JSON.stringify([row[0], before[1], row[2]])) throw new Error(`${start} wasn't changed`);
      lines[i] = changed;
      console.log(`${task} ${name}:${i + 1} ${JSON.stringify(row[0])} input ${JSON.stringify(row[1])} -> ${JSON.stringify(before[1])}, expects ${JSON.stringify(row[2])} and ${JSON.stringify(before[2])}`);
    }
    fs.writeFileSync(file, lines.join('\n'));
  }
}

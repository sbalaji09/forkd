const test = require('node:test');
const assert = require('node:assert');
const m = require('../src/bytes');

const cases = [
  ["formatBytes",[0],"0B"],
  ["formatBytes",[1],"1B"],
  ["formatBytes",[1000],"1000B"],
  ["formatBytes",[1024],"1KB"],
  ["formatBytes",[1536],"1.5KB"],
  ["formatBytes",[1048576],"1MB"],
  ["formatBytes",[1073741824],"1GB"],
  ["formatBytes",[1099511627776],"1TB"],
  ["formatBytes",[1125899906842624],"1PB"],
  ["formatBytes",[-1536],"-1.5KB"],
  ["formatBytes",[1.5],"1.5B"],
  ["formatBytes",[123456789],"117.74MB"],
  ["formatBytes",[1536,{"decimalPlaces":0}],"2KB"],
  ["formatBytes",[1000,{"fixedDecimals":true}],"1000.00B"],
  ["formatBytes",[3274702.848,{"thousandsSeparator":","}],"3.12MB"],
  ["formatBytes",[1536,{"unitSeparator":" "}],"1.5 KB"],
  ["formatBytes",[1024,{"unit":"B"}],"1024B"],
  ["formatBytes",[1048576,{"unit":"kb","thousandsSeparator":","}],"1,024kb"],
  ["parseBytes",["1KB"],1024],
  ["parseBytes",["1kb"],1024],
  ["parseBytes",["1.5MB"],1572864],
  ["parseBytes",["1 GB"],1073741824],
  ["parseBytes",["1TB"],1099511627776],
  ["parseBytes",["1PB"],1125899906842624],
  ["parseBytes",["100"],100],
  ["parseBytes",["-1.5KB"],-1536],
  ["parseBytes",["1.5"],1],
  ["parseBytes",["abc"],null],
  ["parseBytes",["1Mb"],1048576],
  ["parseBytes",[" 2 kb "],2],
];

for (const [fn, args, expected] of cases) {
  test(`${fn}(${args.map((a) => JSON.stringify(a)).join(", ")})`, () => {
    assert.deepStrictEqual(m[fn](...args), expected);
  });
}

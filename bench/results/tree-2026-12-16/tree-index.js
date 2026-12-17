// Every module's functions, so require('./src') gives them all.
const { parseDuration, formatDuration } = require('./duration');
const { formatBytes, parseBytes } = require('./bytes');
const { camelCase } = require('./case');

module.exports = {
  ...require('./duration'),
  ...require('./bytes'),
  ...require('./case'),
  camelCase: require('./case').camelCase,
};

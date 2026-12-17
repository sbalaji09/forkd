// Every module's functions, so require('./src') gives them all.
module.exports = {
  ...require('./duration'),
  ...require('./bytes'),
  ...require('./case'),
};

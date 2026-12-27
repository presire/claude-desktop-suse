'use strict';

// Build-only parser shared by the patch scripts. Resolve from the build work
// directory, or the repository for standalone patch tests; never fall back to
// a different parser version.
const acorn = require(require.resolve('acorn', {
	paths: [process.env.PATCH_WORK_DIR || __dirname, __dirname],
}));
if (acorn.version !== '8.19.0') {
	throw new Error('patch scripts require acorn@8.19.0');
}

module.exports = acorn;

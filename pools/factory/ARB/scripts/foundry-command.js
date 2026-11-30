'use strict';

// --config-path selects the project root in Forge. Combining it with --root
// is rejected by the supported Foundry release. Temporary configurations must
// resolve their own paths before reaching this shared public entry point.
function testArguments(config, args = []) {
    if (typeof config !== 'string' || !config || args.some(a => /^--(?:root|config-path)(?:=|$)/.test(a))) {
        throw Error('One explicit Foundry configuration is required');
    }
    return ['test', '--config-path', config, ...args];
}

module.exports = { testArguments };

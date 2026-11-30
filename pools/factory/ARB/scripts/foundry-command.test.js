'use strict';
const test = require('node:test'), assert = require('node:assert/strict');
const fs = require('node:fs'), path = require('node:path'), os = require('node:os');
const { spawnSync } = require('node:child_process');
const { testArguments } = require('./foundry-command');
const { temporaryFoundryConfig } = require('./validate-native-gas');
const { forkReadConfig, childEnvironment } = require(fs.existsSync(path.resolve(__dirname, '../../../../scripts/range-strategy/public-calibration.js'))
    ? '../../../../scripts/range-strategy/public-calibration' : '../../../../calibration/lib/public-calibration');

test('both public temporary configurations compile and run a remapped dependency with actual Forge', { timeout: 90000 }, () => {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'public-forge-'));
    try {
        for (const dir of ['src', 'test', 'deps', 'campaign', 'gas']) fs.mkdirSync(path.join(root, dir));
        fs.writeFileSync(path.join(root, 'deps/Answer.sol'), 'pragma solidity 0.8.38; library Answer { function value(uint unused) internal pure returns(uint) { return 42; } }');
        fs.writeFileSync(path.join(root, 'test/Fixture.t.sol'), 'pragma solidity 0.8.38; import {Answer} from "fixture/Answer.sol"; contract FixtureTest { function testAnswer() public pure { require(Answer.value(10) == 42); } }');
        const original = '[profile.default]\nsrc = "src"\ntest = "test"\nlibs = []\nsolc_version = "0.8.38"\nremappings = ["fixture/=deps/"]\nignored_warnings_from = ["deps/"]\nignored_error_codes = ["license"]\ndeny = "warnings"\nfs_permissions = [{ access = "read", path = "." }]\n';
        fs.writeFileSync(path.join(root, 'foundry.toml'), original);
        const configs = [forkReadConfig(root, path.join(root, 'campaign')), { file: path.join(root, 'gas/foundry.toml'), close() {} }];
        fs.writeFileSync(configs[1].file, temporaryFoundryConfig(original, root, path.join(root, 'gas')));
        try {
            for (const config of configs) {
                const run = spawnSync('forge', testArguments(config.file, ['--offline', '--match-contract', '^FixtureTest$', '--json']), {
                    cwd: root, encoding: 'utf8', timeout: 60000,
                    env: { ...childEnvironment(path.join(root, 'profile.json')), FOUNDRY_OUT: path.join(root, 'out'), FOUNDRY_CACHE_PATH: path.join(root, 'cache') }
                });
                assert.equal(run.status, 0, run.stderr + run.stdout);
                const result = Object.values(JSON.parse(run.stdout));
                assert.equal(result.length, 1);
                assert.equal(result[0].test_results['testAnswer()'].status, 'Success');
            }
        } finally { configs.forEach(c => c.close()); }
        assert.throws(() => testArguments('foundry.toml', ['--root', root]), /explicit Foundry/);
    } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

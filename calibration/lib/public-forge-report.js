'use strict';
const fs = require('node:fs');
const path = require('node:path');
const { execFile } = require('node:child_process');

function reportSpec(kind, profile) {
    if (!['EXPOSED', 'DN', 'STABLE'].includes(profile)) throw Error('Unknown calibration profile');
    if (kind === 'parity') return {
        suite: 'test/RangeStrategyForkParity.t.sol:RangeStrategyForkParityTest',
        tests: ['testHistoricalForkParity()'],
    };
    if (kind === 'candidate') return {
        suite: 'calibration/PublicCalibrationCandidate.t.sol:PublicCalibrationCandidateTest',
        tests: ['testCandidateExactNativeInstallation()', 'testCandidateKeeperFirstMintAndDepositorPartialThenFullExit()'],
    };
    if (kind !== 'execution') throw Error('Unknown calibration report');
    const contract = profile === 'DN' ? 'PublicCalibrationDnExecutionTest' : 'PublicCalibrationExecutionTest';
    const cases = ['Deposit', 'FirstMint', 'Conversion', 'PartialWithdraw', 'FullWithdraw', 'Rebalance',
        'DepthShock', 'AggregateCapacity', 'Depeg', 'StaleOracle', 'WithdrawalRun'];
    if (profile === 'DN') cases.push('HfRepair', 'AdjustHedge', 'DebtInterest', 'AaveLiquidity');
    return { suite: 'calibration/PublicCalibrationExecution.t.sol:' + contract, tests: cases.map(name => 'testAutomatic' + name + '()') };
}

// Forge's raw JSON can include environment values in traces and absolute local paths in suite names.
// Only locally defined identifiers and confirmed successful statuses may cross the publication boundary.
function publicResult(report, kind, profile) {
    const spec = reportSpec(kind, profile);
    const suites = Object.entries(report || {});
    if (suites.length !== 1 || !(suites[0][0] === spec.suite || suites[0][0].endsWith('/' + spec.suite))) {
        throw Error('Unexpected Forge suite in calibration evidence');
    }
    const results = Object.entries(suites[0][1]?.test_results || {});
    if (results.length !== spec.tests.length || results.some(([name, result]) =>
        !spec.tests.includes(name) || result?.status !== 'Success')) throw Error('Forge evidence incomplete, failed or skipped');
    return { [spec.suite]: { test_results: Object.fromEntries(results.map(([name]) => [name, { status: 'Success' }])) } };
}

function requirePublicResult(report, kind, profile) {
    const projected = publicResult(report, kind, profile);
    if (JSON.stringify(projected) !== JSON.stringify(report)) {
        throw Error('Raw Forge fields in public evidence. Regenerate the dossier with the public calibration runner.');
    }
    return Object.keys(Object.values(projected)[0].test_results);
}

async function runPublicForge({ args, cwd, env, output, kind, profile }) {
    if (fs.existsSync(output)) throw Error('Forge evidence already exists');
    const raw = await new Promise((resolve, reject) => {
        execFile('forge', args, { cwd, env, timeout: 1800000, killSignal: 'SIGKILL', maxBuffer: 32 * 1024 * 1024 },
            (error, stdout) => error ? reject(Error('Forge execution failed. No public result was created.')) : resolve(stdout));
    });
    let parsed;
    try { parsed = JSON.parse(raw); } catch { throw Error('Invalid JSON from Forge'); }
    const result = publicResult(parsed, kind, profile);
    const temp = fs.mkdtempSync(path.join(path.dirname(output), '.forge-result-'));
    try {
        const file = path.join(temp, 'summary.json');
        fs.writeFileSync(file, JSON.stringify(result, null, 2) + '\n', { flag: 'wx', mode: 0o600 });
        fs.linkSync(file, output);
    } finally { fs.rmSync(temp, { recursive: true, force: true }); }
    return Object.keys(Object.values(result)[0].test_results);
}

module.exports = { reportSpec, publicResult, requirePublicResult, runPublicForge };

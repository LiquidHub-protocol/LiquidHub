'use strict';
// No signer or private configuration loader. All writes go to disposable
// localhost Anvil nodes; upstream access uses the same read-only provider.
const fs = require('node:fs'), path = require('node:path'), crypto = require('node:crypto');
const { reportSpec, publicResult, requirePublicResult, runPublicForge } = require('./public-forge-report');
const { ethers } = require('ethers');
const { PublicArchiveProvider, readRpcSettings } = require('./public-rpc');
const { readOnlyProxy, NODE_INTERFACE, NODE_ABI } = require('../../pools/factory/ARB/scripts/rpc-preflight');
const { startAnvil, importFixtureState } = require('../../pools/factory/ARB/scripts/installation-gas');
const networkFees = require('../../pools/factory/ARB/scripts/network-fees');
const ROOT = path.resolve(__dirname, '../../pools/factory/ARB');
const FLASH_TOPIC = ethers.id('FlashLoan(address,address,address,uint256,uint8,uint256,uint16)');
// Arbitrum RPC heights are L2; its EVM NUMBER uses the L1 height. A tiny
// read-only creation call observes NUMBER without installing any contract.
const EVM_NUMBER = '0x4360005260206000f3';
const MAX_FILE = 32 * 1024 * 1024;
const sha = f => crypto.createHash('sha256').update(fs.readFileSync(f)).digest('hex');
const api = () => require('./public-calibration');
const json = file => { const s = fs.lstatSync(file); if (!s.isFile() || s.isSymbolicLink() || s.size < 1 || s.size > MAX_FILE) throw Error('Invalid bounded execution artifact'); return JSON.parse(fs.readFileSync(file, 'utf8')); };
const write = (root, name, value) => fs.writeFileSync(api().safeFile(root, name), JSON.stringify(value, (_, v) => typeof v === 'bigint' ? v.toString() : v, 2) + '\n', { flag: 'wx', mode: 0o600 });
const same = (a, b) => String(a).toLowerCase() === String(b).toLowerCase();

function requirements(profile) {
    if (!['EXPOSED', 'DN', 'STABLE'].includes(profile)) throw Error('Unsupported automatic execution family');
    return {
        tests: reportSpec('execution', profile).tests,
        cases: ['deposit', 'firstMint', 'conversion', 'partialWithdraw', 'fullWithdraw', 'rebalance',
            ...(profile === 'DN' ? ['adjustHedge', 'repairHealthFactor'] : [])],
        scenarios: ['depthShock', 'aggregateCapacity', 'depeg', 'staleOracle', 'withdrawalRun',
            ...(profile === 'DN' ? ['hfRepair', 'debtInterest', 'aaveLiquidity'] : [])],
    };
}
function verifyForge(report, profile) {
    return Object.keys(Object.values(publicResult(report, 'execution', profile))[0].test_results);
}
function capitalCases(config, plan) {
    const values = plan.capitalCasesUsd === undefined
        ? [(BigInt(config.minDepositUsdE8) + (BigInt(config.maxDepositUsdE8) - BigInt(config.minDepositUsdE8)) / 4n).toString()]
        : plan.capitalCasesUsd.map(n => ethers.parseUnits(String(n), 8).toString());
    if (!values.length || values.length > 3 || new Set(values).size !== values.length || values.some(n => BigInt(n) < BigInt(config.minDepositUsdE8) || BigInt(n) > BigInt(config.maxDepositUsdE8))) throw Error('Supply one to three distinct capital cases inside this pool deposit limits');
    return values;
}
function validateCase(c, subject, configuration) {
    if (c.schema !== 'liquidhub.public-calibration-transaction-case.v1' || !requirements(subject.profile).cases.includes(c.action)
        || c.stateFile !== c.action + '.state.json' || c.configuration !== configuration
        || c.configurationHash !== subject.configurationHash || ethers.keccak256(c.configuration) !== subject.configurationHash
        || !ethers.isAddress(c.from) || !ethers.isAddress(c.to) || c.value !== 0
        || !ethers.isHexString(c.data) || !ethers.isHexString(c.runtimeHash, 32)
        || !Number.isSafeInteger(c.timestamp) || c.timestamp < 1 || !Number.isSafeInteger(c.blockNumber)
        || !Array.isArray(c.checks) || c.checks.length !== 2) throw Error('Invalid or changed exact transaction case');
    const methods = { deposit: ['vault', 'deposit(uint256,uint256)'], firstMint: ['vault', 'processDepositPermissionless(uint256[],uint256[],address,address)'],
        partialWithdraw: ['vault', 'withdrawPercentage(uint256)'], fullWithdraw: ['vault', 'withdrawPercentage(uint256)'],
        conversion: ['treasury', 'convertFeesToUSDC(address)'], rebalance: ['rangeManager', 'rebalance(bytes32,uint256[],uint256[],address,address)'],
        adjustHedge: ['hedge', 'adjustHedge()'], repairHealthFactor: ['hedge', 'repairHealthFactor()'] };
    const [target, method] = methods[c.action];
    if (!same(c.to, c[target]) || c.data.slice(0, 10) !== ethers.id(method).slice(0, 10)
        || c.requiresFlashLoan !== (c.action === 'repairHealthFactor')
        || !same(c.checks[0].to, c.vault) || c.checks[0].data !== ethers.id('totalShares()').slice(0, 10)
        || !same(c.checks[1].to, c.rangeManager) || c.checks[1].data !== ethers.id('getOwnerPositions()').slice(0, 10)
        || c.checks.some(k => !ethers.isHexString(k.result))) throw Error('Transaction target, selector, flash requirement or postcondition changed');
    return c;
}
function subjectFor(c, frozen) {
    return { chainId: Number(c.env.CHAINID), dexPool: frozen.config.dexPool, profile: c.campaign.profile,
        feePips: Number(frozen.config.fee), configurationHash: frozen.instance.configurationHash,
        sourceDigest: frozen.f.contractFingerprint, modelId: frozen.config.modelId };
}
function l1Cost(raw) {
    const [units, baseFee, l1BaseFeeEstimate] = NODE_ABI.decodeFunctionResult('gasEstimateL1Component', raw);
    if (units <= 0n || baseFee <= 0n || l1BaseFeeEstimate <= 0n) throw Error('Native Arbitrum L1 quote is unavailable');
    return { gasUnits: units.toString(), l2BaseFeeWei: baseFee.toString(), l1BaseFeeEstimate: l1BaseFeeEstimate.toString(), wei: (units * baseFee).toString() };
}
function measuredCost(receipt, l1) {
    if (!receipt || BigInt(receipt.status ?? 0) !== 1n || BigInt(receipt.gasUsed ?? 0) <= 0n || BigInt(receipt.effectiveGasPrice ?? 0) <= 0n) throw Error('A successful measured local transaction receipt is required');
    const l2 = BigInt(receipt.gasUsed) * BigInt(receipt.effectiveGasPrice);
    return { gasUsed: BigInt(receipt.gasUsed).toString(), gasPriceWei: BigInt(receipt.effectiveGasPrice).toString(),
        l2Wei: l2.toString(), l1Wei: l1.wei, totalWei: (l2 + BigInt(l1.wei)).toString(),
        method: l1.method || 'cold local transaction receipt plus native Arbitrum L1-only quote exactly once' };
}
async function waitForReceipt(send, hash, { clock = Date.now, pause = ms => new Promise(r => setTimeout(r, ms)) } = {}) {
    // A cold DN transaction can still be fetching archive storage after its
    // hash is returned. Keep a bounded wall-clock deadline instead of assuming
    // that fifty short polls mean a mined failure.
    const deadline = clock() + 180000;
    for (let i = 0; i < 600 && clock() <= deadline; ++i) {
        const receipt = await send('eth_getTransactionReceipt', [hash]);
        if (receipt) return receipt;
        await pause(250);
    }
    return null;
}
async function replayCase({ sandbox, c, directory, subject, configuration, provider, feeBlock, feeHash }) {
    validateCase(c, subject, configuration);
    const state = api().safeFile(directory, c.stateFile);
    const feeInput = { chainId: subject.chainId, blockNumber: feeBlock, from: c.from, to: c.to, data: c.data, gasUsed: 32000000, request: (m, p) => provider.request(m, p) };
    let publication = await networkFees.quotePublication(feeInput);
    const l1Data = publication.calls[0]?.transaction.data, l1Raw = publication.calls[0]?.response;
    const l1 = subject.chainId === 42161 ? l1Cost(l1Raw) : { wei: publication.wei,
        l2BaseFeeWei: String(BigInt(await provider.request('eth_gasPrice', []))), method: 'cold local execution plus ' + publication.adapter + ' publication/operator quote exactly once' };
    if (BigInt(l1.l2BaseFeeWei) <= 0n) throw Error('Execution gas price unavailable');
    const send = sandbox.request;
    await importFixtureState(send, state);
    if (ethers.keccak256(await send('eth_getCode', [c.to, 'latest'])) !== c.runtimeHash) throw Error('Exported target runtime changed');
    const height = Number(BigInt(await send('eth_blockNumber')));
    const evmHeight = Number(BigInt(await send('eth_call', [{ data: EVM_NUMBER }, 'latest'])));
    const advance = c.blockNumber - evmHeight;
    if (advance < 1 || advance > 10000) throw Error('Invalid local EVM replay block interval');
    if (advance > 1) {
        // Set the first empty block before bulk mining; otherwise Anvil can
        // use elapsed wall-clock time and make an exact replay timestamp past.
        await send('evm_setNextBlockTimestamp', [c.timestamp]);
        await send('anvil_mine', [ethers.toQuantity(advance - 1), '0x0']);
    }
    await send('evm_setNextBlockTimestamp', [c.timestamp]);
    await send('anvil_setNextBlockBaseFeePerGas', [ethers.toQuantity(BigInt(l1.l2BaseFeeWei))]);
    await send('anvil_impersonateAccount', [c.from]);
    await send('anvil_setBalance', [c.from, ethers.toQuantity(1000n * 10n ** 18n)]);
    const tx = { from: c.from, to: c.to, data: c.data, value: '0x0', gas: ethers.toQuantity(32000000), gasPrice: ethers.toQuantity(BigInt(l1.l2BaseFeeWei)) };
    const hash = await send('eth_sendTransaction', [tx]);
    const receipt = await waitForReceipt(send, hash);
    if (!receipt || BigInt(receipt.status ?? 0) !== 1n) {
        let trace;
        if (receipt) try { trace = await send('debug_traceTransaction', [hash, { tracer: 'callTracer' }]); } catch {}
        const text = JSON.stringify(trace ?? null);
        if (Buffer.byteLength(text) > 2 * 1024 * 1024) trace = { truncated: true, sha256: crypto.createHash('sha256').update(text).digest('hex'), error: trace?.error, output: trace?.output };
        for (let i = 1; i <= 8; ++i) {
            const name = c.action + '.failure-' + i + '.json';
            if (!fs.existsSync(path.join(directory, name))) {
                write(directory, name, { action: c.action, configurationHash: subject.configurationHash, transaction: tx, receipt: receipt ?? null, trace: trace ?? null, networkBroadcast: false });
                throw Error(`${c.action}: cold transaction failed; original receipt/trace retained in ${name}; rerun execution to resume`);
            }
        }
        throw Error('Archive repeated failed cold measurements before retrying');
    }
    if (subject.chainId !== 42161) { publication = await networkFees.quotePublication({ ...feeInput, gasUsed: BigInt(receipt.gasUsed) }); l1.wei = publication.wei; }
    const cost = measuredCost(receipt, l1);
    if (receipt.transactionHash !== hash || !same(receipt.to, c.to) || !same(receipt.from, c.from) || Number(BigInt(receipt.blockNumber)) !== height + advance
        || Number(BigInt(await send('eth_call', [{ data: EVM_NUMBER }, 'latest']))) !== c.blockNumber) throw Error('Measured receipt envelope or EVM block differs');
    for (const check of c.checks) if (!same(await send('eth_call', [{ to: check.to, data: check.data }, 'latest']), check.result)) throw Error('Cold transaction replay disagrees with the native postcondition');
    if (c.requiresFlashLoan && !(receipt.logs || []).some(log => same(log.address, json(api().safeFile(directory, 'configuration.json')).aavePool) && log.topics?.[0] === FLASH_TOPIC)) throw Error('Cold receipt does not contain the required Aave flash loan');
    return { action: c.action, configurationHash: subject.configurationHash, calldataHash: ethers.keccak256(c.data),
        caseSha256: sha(api().safeFile(directory, c.action + '.case.json')), stateSha256: sha(state),
        transaction: tx, receipt, cost, ...(subject.chainId !== 42161 ? { publication } : {}), l1: { ...l1, blockNumber: feeBlock, blockHash: feeHash, callData: l1Data, response: l1Raw },
        replayContext: { rpcBlockNumber: height + advance, evmBlockNumber: c.blockNumber },
        postconditionsMatched: true, requiresFlashLoan: c.requiresFlashLoan, networkBroadcast: false };
}
function originalFiles(root, files) { return files.map(name => ({ path: name, sha256: sha(api().safeFile(root, name)) })); }
function requiredKeeperBudget(profile, cases) {
    const actions = ['firstMint', 'rebalance', ...(profile === 'DN' ? ['adjustHedge', 'repairHealthFactor'] : [])];
    let largest = 0n;
    for (const action of actions) {
        const rows = cases.filter(row => row.action === action);
        if (rows.length !== 1 || BigInt(rows[0].cost.totalWei) <= 0n) throw Error('Missing measured keeper cost: ' + action);
        const cost = BigInt(rows[0].cost.totalWei);
        if (cost > largest) largest = cost;
    }
    // Same 30% buffer as the installation gas tooling. Includes L1 publication on rollups.
    return (largest * 130n + 99n) / 100n;
}
function validateAutomatedReview(r, kind, base) {
    if (r.automation?.schema !== 'liquidhub.public-automatic-execution.v1') throw Error('Unsupported automatic execution proof');
    const folder = r.automation.directory;
    const raw = json(api().safeFile(base, folder + '/forge-execution.json'));
    const tests = verifyForge(raw, r.subject.profile);
    if (kind === 'stress') {
        const original = json(api().safeFile(base, folder + '/stress-results.json'));
        if (original.schema !== 'liquidhub.public-calibration-stress-results.v1' || JSON.stringify(original.subject) !== JSON.stringify(r.subject)
            || JSON.stringify(original.tests) !== JSON.stringify(tests)
            || JSON.stringify(original.scenarios) !== JSON.stringify(r.scenarios)
            || JSON.stringify(r.scenarios) !== JSON.stringify(requirements(r.subject.profile).scenarios)) throw Error('Automatic stress coverage changed');
        return tests;
    }
    const costs = json(api().safeFile(base, folder + '/costs.json'));
    const configuration = json(api().safeFile(base, 'instance.json')).configuration;
    const expected = requirements(r.subject.profile).cases;
    if (costs.schema !== 'liquidhub.public-calibration-operating-costs.v1' || JSON.stringify(costs.subject) !== JSON.stringify(r.subject)
        || !Array.isArray(costs.cases) || costs.cases.length !== expected.length) throw Error('Incomplete automatic operating costs');
    for (const action of expected) {
        const c = validateCase(json(api().safeFile(base, folder + '/' + action + '.case.json')), r.subject, configuration);
        const rows = costs.cases.filter(x => x.action === action); if (rows.length !== 1) throw Error('Missing or duplicated measured action');
        const row = rows[0], extra = r.subject.chainId === 42161 ? null : networkFees.verifyPublication(row.publication, { chainId: r.subject.chainId, from: c.from, to: c.to, data: c.data, gasUsed: BigInt(row.receipt.gasUsed) });
        const recomputedL1 = extra ? { wei: extra.wei, method: 'cold local execution plus ' + extra.adapter + ' publication/operator quote exactly once' } : l1Cost(row.l1.response), recomputed = measuredCost(row.receipt, recomputedL1);
        if (row.calldataHash !== ethers.keccak256(c.data) || row.caseSha256 !== sha(api().safeFile(base, folder + '/' + action + '.case.json'))
            || row.stateSha256 !== sha(api().safeFile(base, folder + '/' + c.stateFile)) || row.postconditionsMatched !== true
            || !same(row.receipt.to, c.to) || !same(row.receipt.from, c.from) || row.transaction.data !== c.data
            || JSON.stringify(recomputed) !== JSON.stringify(row.cost) || (!extra && row.l1.callData !== NODE_ABI.encodeFunctionData('gasEstimateL1Component', [c.to, false, c.data]))
            || (extra && row.l1.wei !== extra.wei) || !ethers.isHexString(row.l1.blockHash, 32) || row.l1.blockNumber !== costs.feeAnchor?.blockNumber || row.l1.blockHash !== costs.feeAnchor?.blockHash
            || (c.requiresFlashLoan && !(row.receipt.logs || []).some(l => l.topics?.[0] === FLASH_TOPIC))) throw Error('Automatic transaction measurement changed or is incomplete');
    }
    const actions = [...expected, ...(r.subject.profile === 'DN' ? ['flashLoan'] : [])];
    const author = require('../../pools/factory/ARB/contract_commands').readAuthorTerms(configuration);
    if (author) {
        const minimum = requiredKeeperBudget(r.subject.profile, costs.cases);
        if (BigInt(author.nativeGasBudget) < minimum) throw Error('Keeper gas budget below the measured profile minimum of ' + minimum + ' native base units. Update the dossier and renew its proof.');
    }
    if (JSON.stringify(r.actions) !== JSON.stringify(actions)) throw Error('Automatic action coverage changed');
    return tests;
}
async function forgeExecution(c, directory, provider, frozen, capitals) {
    const name = c.campaign.profile === 'DN' ? 'PublicCalibrationDnExecutionTest' : 'PublicCalibrationExecutionTest';
    const proxy = await readOnlyProxy({ label: 'public-calibration', request: async (method, params) => ({ chainId: BigInt(c.env.CHAINID), result: await provider.request(method, params) }) }, c.env.CHAINID);
    let config;
    try {
        config = api().forkReadConfig(ROOT, c.root, { testDirectory: 'calibration', writeDirectory: directory });
        const args = require('../../pools/factory/ARB/scripts/foundry-command').testArguments(config.file,
            ['--match-contract', '^' + name + '$', '--match-test', '^testAutomatic', '--threads', '1', '--no-storage-caching', '--json']);
        const env = { ...api().childEnvironment(path.join(c.root, 'profile.json')), AUDIT_FORK_RPC: proxy.url,
            PUBLIC_CALIBRATION_INSTANCE: path.join(c.root, 'instance.json'), CALIBRATION_PROFILE: String({ EXPOSED: 0, DN: 1, STABLE: 2 }[c.campaign.profile]),
            CALIBRATION_FORK_BLOCK: String(json(path.join(c.root, 'operational-plan.json')).forkBlock), LIQUIDHUB_FULL_TESTS: 'true',
            FACTORY_GAS_FIXTURE_DIR: directory, PUBLIC_CALIBRATION_CAPITAL_USD_E8: capitals[0], PUBLIC_CALIBRATION_CAPITAL_CASES: capitals.join(',') };
        return await runPublicForge({ args, cwd: ROOT, env, output: path.join(directory, 'forge-execution.json'),
            kind: 'execution', profile: c.campaign.profile });
    } finally {
        try { config?.close(); } finally { await proxy.close(); }
    }
}
async function execute(c, rpcFile, deps = {}) {
    const frozen = api().verifyFreeze(c), subject = subjectFor(c, frozen), plan = json(api().safeFile(c.root, 'operational-plan.json'));
    networkFees.adapter(subject.chainId); // Unknown fee semantics require a received adapter, never a zero-fee guess.
    const settings = readRpcSettings(rpcFile), provider = deps.provider || new PublicArchiveProvider(settings, subject.chainId);
    let sandbox;
    try {
        await api().checkModel(c, provider, { writeReport: false });
        const check = json(api().safeFile(c.root, 'model-check.json'));
        if (!check.passed || check.configurationHash !== subject.configurationHash) throw Error('Exact model check required');
        const header = await provider.getBlock(plan.forkBlock);
        if (!header || header.hash !== plan.forkBlockHash) throw Error('Frozen execution fork hash changed');
        const feeBlock = plan.feeQuoteBlock ?? plan.forkBlock;
        if (!Number.isSafeInteger(feeBlock) || feeBlock < 1 || feeBlock > plan.forkBlock) throw Error('Invalid explicit data-fee anchor');
        const feeHeader = await provider.getBlock(feeBlock);
        if (plan.feeQuoteBlockHash && feeHeader.hash !== plan.feeQuoteBlockHash) throw Error('Data-fee quote anchor changed');
        const capitals = capitalCases(frozen.config, plan);
        let directory, relative, tests;
        for (let i = 1; i <= 32; ++i) {
            relative = 'execution-' + String(i).padStart(3, '0'); directory = api().safeFile(c.root, relative);
            if (!fs.existsSync(directory)) { fs.mkdirSync(directory, { mode: 0o700 }); break; }
            try {
                const received = json(api().safeFile(directory, 'attempt.json'));
                if (received.configurationHash === subject.configurationHash && received.toolingDigest === frozen.f.toolingDigest) {
                    tests = requirePublicResult(json(api().safeFile(directory, 'forge-execution.json')), 'execution', subject.profile); break;
                }
            } catch {}
            if (i === 32) throw Error('Archive failed attempts before starting another bounded campaign');
        }
        if (!tests) {
            write(directory, 'attempt.json', { configurationHash: subject.configurationHash, toolingDigest: frozen.f.toolingDigest, capitalsUsdE8: capitals });
            tests = await (deps.forgeExecution || forgeExecution)(c, directory, provider, frozen, capitals);
        }
        if (!fs.existsSync(path.join(directory, 'configuration.json'))) write(directory, 'configuration.json', frozen.config);
        const rpc = { label: 'public-calibration', request: async (method, params) => ({ chainId: BigInt(subject.chainId), result: await provider.request(method, params) }) };
        const cases = [];
        for (const action of requirements(subject.profile).cases) {
            const cse = json(api().safeFile(directory, action + '.case.json'));
            validateCase(cse, subject, frozen.instance.configuration);
            const name = action + '.receipt.json';
            let row;
            if (fs.existsSync(path.join(directory, name))) {
                row = json(api().safeFile(directory, name));
                if (row.caseSha256 !== sha(api().safeFile(directory, action + '.case.json')) || row.stateSha256 !== sha(api().safeFile(directory, cse.stateFile))) throw Error('Resumed transaction input changed');
            } else {
                // One fresh node per action avoids any state/clock/cache left
                // by earlier action replay. Completed receipts need no node.
                sandbox = await (deps.startAnvil || startAnvil)({ rpc, chainId: subject.chainId, blockNumber: plan.forkBlock, blockHash: plan.forkBlockHash, startupAttempts: 150, rpcTimeoutMs: settings.timeoutMs });
                try {
                    row = await (deps.replayCase || replayCase)({ sandbox, c: cse, directory, subject, configuration: frozen.instance.configuration, provider, feeBlock, feeHash: feeHeader.hash });
                    write(directory, name, row);
                } finally { await sandbox.close(); sandbox = undefined; }
            }
            cases.push(row);
        }
        const costs = { schema: 'liquidhub.public-calibration-operating-costs.v1', subject, cases,
            feeAnchor: { blockNumber: feeBlock, blockHash: feeHeader.hash },
            capitalUsdE8: capitals[0], withdrawalStressCapitalsUsdE8: capitals, localProtocolFixtures: true, networkBroadcast: false,
            note: 'L2 gas is measured in cold local transactions; L1-only fees are native NodeInterface quotes at the committed archived fee block. No upstream transaction fee is paid. Bounties are not deducted again from LP principal.' };
        if (!fs.existsSync(path.join(directory, 'costs.json'))) write(directory, 'costs.json', costs);
        const scenarios = requirements(subject.profile).scenarios;
        if (!fs.existsSync(path.join(directory, 'stress-results.json'))) write(directory, 'stress-results.json', { schema: 'liquidhub.public-calibration-stress-results.v1', subject, tests, scenarios, capitalCasesUsdE8: capitals,
            fixtures: ['Local protocol authorities and test-wallet funding.', 'Future oracle heartbeat timestamps preserve archived answers.', 'Coherent market rebalance uses a real V3 swap; its controlled price change is not historical evidence.',
                'Depth loss, oracle depeg/staleness and Aave flash-liquidity outage are explicitly injected stresses.', 'Aggregate-capital stress donates capital to the real registered vault NAV; no limit is added across unrelated markets.',
                'HF repair uses an explicitly impersonated local collateral withdrawal, not a public right to withdraw user collateral.', 'Conversion uses a labelled Treasury-only fee buffer, not invented LP revenue.'], networkBroadcast: false });
        const automation = { schema: 'liquidhub.public-automatic-execution.v1', directory: relative };
        const failures = fs.readdirSync(directory).filter(name => /^[A-Za-z]+\.failure-[1-8]\.json$/.test(name));
        if (failures.length > 12) throw Error('Too many failed measurements for a bounded public dossier; retain them and start a new campaign');
        const files = [relative + '/forge-execution.json', relative + '/costs.json', ...requirements(subject.profile).cases.flatMap(action => [relative + '/' + action + '.case.json', relative + '/' + action + '.state.json']), ...failures.map(name => relative + '/' + name)];
        const transactions = api().signReport({ schema: 'liquidhub.factory-transactions-evidence.v1', subject, automation,
            files: originalFiles(c.root, files), passed: true, gasAndDataFeesMeasured: true, environment: 'archive-fork', actions: [...requirements(subject.profile).cases, ...(subject.profile === 'DN' ? ['flashLoan'] : [])] });
        const stress = api().signReport({ schema: 'liquidhub.factory-stress-evidence.v1', subject, automation,
            files: originalFiles(c.root, [relative + '/forge-execution.json', relative + '/stress-results.json']), passed: true, environment: 'archive-fork', scenarios });
        validateAutomatedReview(transactions, 'transactions', c.root); validateAutomatedReview(stress, 'stress', c.root);
        for (const [name, report] of [['transactions.json', transactions], ['stress.json', stress]]) {
            if (fs.existsSync(path.join(c.root, name))) {
                if (JSON.stringify(json(api().safeFile(c.root, name))) !== JSON.stringify(report)) throw Error('Existing measured evidence differs; preserve it and use a new campaign');
            } else write(c.root, name, report);
        }
        return { action: 'automatic-transactions-and-stress-received', tests: tests.length, measuredTransactions: cases.length, scenarios: scenarios.length, directory: relative,
            economicAdmission: false, next: 'evidence and bundle retain the full historical/economic gates', ...provider.stats(), networkDeployment: false };
    } finally { if (sandbox) await sandbox.close(); provider.destroy(); }
}
module.exports = { execute, requirements, verifyForge, capitalCases, validateCase, l1Cost, measuredCost, waitForReceipt, replayCase, validateAutomatedReview, requiredKeeperBudget };

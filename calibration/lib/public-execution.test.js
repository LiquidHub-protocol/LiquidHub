'use strict';
const test = require('node:test'), assert = require('node:assert/strict');
const fs = require('node:fs'), path = require('node:path'), os = require('node:os');
const { ethers } = require('ethers');
const x = require('./public-execution');
const { NODE_ABI } = require('../../pools/factory/ARB/scripts/rpc-preflight');
const addr = n => ethers.getAddress('0x' + String(n).padStart(40, '0'));
test('the member keeper budget covers the largest operation for its profile including publication and margin', () => {
    const rows = ['firstMint','rebalance','adjustHedge','repairHealthFactor'].map((action,i) => ({action,cost:{totalWei:String([10,31,50,97][i])}}));
    for (const profile of ['EXPOSED','STABLE']) assert.equal(x.requiredKeeperBudget(profile,rows),41n);
    assert.equal(x.requiredKeeperBudget('DN',rows),127n);
    assert.throws(()=>x.requiredKeeperBudget('DN',rows.slice(0,-1)),/repairHealthFactor/);
});
function suite(profile) { const contract = profile === 'DN' ? 'PublicCalibrationDnExecutionTest' : 'PublicCalibrationExecutionTest'; return { ['calibration/PublicCalibrationExecution.t.sol:' + contract]: { test_results: Object.fromEntries(x.requirements(profile).tests.map(name => [name, { status: 'Success' }])) } }; }
function cse() {
    const configuration = '0x1234', hash = ethers.keccak256(configuration);
    return { subject: { chainId: 42161, profile: 'EXPOSED', configurationHash: hash }, configuration,
        c: { schema: 'liquidhub.public-calibration-transaction-case.v1', action: 'deposit', stateFile: 'deposit.state.json',
            from: addr(1), to: addr(2), vault: addr(2), rangeManager: addr(3), treasury: addr(4), hedge: ethers.ZeroAddress,
            data: new ethers.Interface(['function deposit(uint256,uint256)']).encodeFunctionData('deposit', [0, 10]), value: 0,
            runtimeHash: ethers.keccak256('0x6000'), configuration, configurationHash: hash, timestamp: 1000, blockNumber: 10,
            requiresFlashLoan: false, checks: [{ to: addr(2), data: ethers.id('totalShares()').slice(0, 10), result: '0x1234' },
                { to: addr(3), data: ethers.id('getOwnerPositions()').slice(0, 10), result: '0x1234' }] } };
}
test('exact mandatory native operations and stresses differ by family without false skipped DN successes', () => {
    for (const p of ['EXPOSED', 'DN', 'STABLE']) assert.equal(x.verifyForge(suite(p), p).length, p === 'DN' ? 15 : 11);
    assert.throws(() => x.requirements('UNKNOWN'));
    assert.ok(x.requirements('DN').cases.includes('repairHealthFactor'));
    assert.ok(!x.requirements('STABLE').cases.includes('adjustHedge'));
});
test('missing, failed, skipped, renamed and extra tests all prevent automatic evidence', () => {
    for (const mutate of [r => { delete Object.values(r)[0].test_results['testAutomaticRebalance()']; },
        r => { Object.values(r)[0].test_results['testAutomaticDepthShock()'].status = 'Failure'; },
        r => { Object.values(r)[0].test_results['testAutomaticDepthShock()'].status = 'Skipped'; },
        r => { Object.values(r)[0].test_results['unrelated()'] = { status: 'Success' }; }]) {
        const r = suite('EXPOSED'); mutate(r); assert.throws(() => x.verifyForge(r, 'EXPOSED'));
    }
    assert.throws(() => x.verifyForge(suite('EXPOSED'), 'DN'));
});
test('public Forge reports accept only exact completed cases and drop every non-public field',()=>{
    const {reportSpec, publicResult, requirePublicResult}=require('./public-forge-report');
    for(const profile of ['EXPOSED','DN','STABLE']) for(const kind of ['execution','parity','candidate']){
        const spec=reportSpec(kind,profile), results=Object.fromEntries(spec.tests.map(name=>[name,{status:'Success',traces:['internal-marker'],decoded_logs:['internal-marker']}]));
        const raw={['/private/test/'+spec.suite]:{duration:10,test_results:results}};
        const summary=publicResult(raw,kind,profile);
        assert.deepEqual(requirePublicResult(summary,kind,profile),spec.tests);
        assert.ok(!JSON.stringify(summary).includes('internal-marker'));assert.ok(!JSON.stringify(summary).includes('/private'));
        assert.throws(()=>requirePublicResult(raw,kind,profile),/Raw Forge fields/);
        results[spec.tests[0]].status='Skipped';assert.throws(()=>publicResult(raw,kind,profile),/incomplete/);
    }
});
test('failed Forge invocation leaves a retryable destination and successful output cannot be overwritten',async t=>{
    const {runPublicForge,reportSpec}=require('./public-forge-report');
    const root=fs.mkdtempSync(path.join(os.tmpdir(),'lh-forge-export-'));
    t.after(()=>fs.rmSync(root,{recursive:true,force:true}));
    const bin=path.join(root,'forge'),output=path.join(root,'summary.json');
    const args={args:[],cwd:root,env:{PATH:root},output,profile:'STABLE',kind:'parity'};
    const spec=reportSpec('parity','STABLE'), input={['/private/example/'+spec.suite]:{test_results:{[spec.tests[0]]:{status:'Success',traces:['internal-marker']}}}};
    fs.writeFileSync(bin,'#!/bin/sh\nexit 1\n',{mode:0o700});
    await assert.rejects(runPublicForge(args),/Forge execution failed/);assert.equal(fs.existsSync(output),false);
    fs.writeFileSync(bin,'#!/bin/sh\nprintf \'%s\\n\' \''+JSON.stringify(input)+'\'\n');
    const outcomes=await Promise.allSettled([runPublicForge(args),runPublicForge(args)]);
    assert.equal(outcomes.filter(r=>r.status==='fulfilled').length,1);assert.equal(fs.statSync(output).mode & 0o777,0o600);
    assert.deepEqual(JSON.parse(fs.readFileSync(output)),{[spec.suite]:{test_results:{[spec.tests[0]]:{status:'Success'}}}});
    await assert.rejects(runPublicForge(args),/already exists/);
});
test('capital cases use this pool deposit limits, never a blockchain-wide deposit cap', () => {
    const config = { minDepositUsdE8: '1000000000', maxDepositUsdE8: '10000000000' };
    assert.deepEqual(x.capitalCases(config, {}), ['3250000000']);
    assert.deepEqual(x.capitalCases(config, { capitalCasesUsd: [10, 50, 100] }), ['1000000000', '5000000000', '10000000000']);
    for (const values of [[], [9], [101], [10, 10], [10, 20, 30, 40]]) assert.throws(() => x.capitalCases(config, { capitalCasesUsd: values }));
});
test('exact frozen config, target, selector, state path and postconditions bind every measured call', () => {
    const { subject, configuration, c } = cse(); assert.equal(x.validateCase(c, subject, configuration), c);
    for (const patch of [{ to: addr(99) }, { action: 'arbitrary' }, { data: '0x1234' }, { stateFile: '../state.json' },
        { configuration: '0x1235' }, { configurationHash: ethers.ZeroHash }, { requiresFlashLoan: true }, { checks: [] }, { value: 1 }]) {
        assert.throws(() => x.validateCase({ ...c, ...patch }, subject, configuration));
    }
});
test('Arbitrum native quote is L1 only; measured receipt L2 fees are added exactly once', () => {
    const l1 = x.l1Cost(NODE_ABI.encodeFunctionResult('gasEstimateL1Component', [20, 10, 100]));
    assert.equal(l1.wei, '200');
    const result = x.measuredCost({ status: '0x1', gasUsed: '0x64', effectiveGasPrice: '0xa' }, l1);
    assert.equal(result.l2Wei, '1000'); assert.equal(result.totalWei, '1200');
    for (const r of [{ status: '0x0', gasUsed: 100, effectiveGasPrice: 10 }, { status: 1, gasUsed: 0, effectiveGasPrice: 10 }, { status: 1, gasUsed: 100, effectiveGasPrice: 0 }]) assert.throws(() => x.measuredCost(r, l1));
    assert.throws(() => x.l1Cost('0x')); assert.throws(() => x.l1Cost(NODE_ABI.encodeFunctionResult('gasEstimateL1Component', [0, 10, 100])));
});
test('cold execution on Ethereum and Base uses the received fee adapter without an Arbitrum precompile', async t => {
    const { OP_ABI } = require('../../pools/factory/ARB/scripts/network-fees');
    for (const chainId of [1, 8453]) {
        const fixture = replayFixture(t); fixture.subject.chainId = chainId;
        const calls = [];
        fixture.provider.request = async (method, params) => {
            calls.push(method);
            if (method === 'eth_gasPrice') return '0xa';
            assert.equal(params[0].to.toLowerCase(), '0x420000000000000000000000000000000000000f');
            const name = OP_ABI.getFunction(params[0].data.slice(0, 10)).name;
            return OP_ABI.encodeFunctionResult(name, [name === 'getL1FeeUpperBound' ? 1000 : 200]);
        };
        const row = await x.replayCase(fixture);
        assert.equal(row.cost.l1Wei, chainId === 1 ? '0' : '1200');
        assert.equal(row.cost.totalWei, chainId === 1 ? '1000' : '2200');
        assert.equal(calls.filter(m => m === 'eth_call').length, chainId === 1 ? 0 : 4);
    }
});
test('execution write permission is confined to a dedicated campaign subdirectory', t => {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'lh-auto-policy-')); t.after(() => fs.rmSync(root, { recursive: true, force: true }));
    fs.writeFileSync(path.join(root, 'foundry.toml'), '[profile.default]\nsrc = "src"\nfs_permissions = [{ access = "read", path = "." }]\n');
    const api = require('./public-calibration');
    assert.throws(() => api.forkReadConfig(root, '/campaign', { writeDirectory: '/outside' }));
    assert.throws(() => api.forkReadConfig(root, '/campaign', { writeDirectory: '/campaign' }));
    const c = api.forkReadConfig(root, '/campaign', { writeDirectory: '/campaign/execution-001' });
    assert.match(fs.readFileSync(c.file, 'utf8'), /access = "read-write", path = "\/campaign\/execution-001"/); c.close();
});
function replayFixture(t, patch = {}) {
    const f = cse(), directory = fs.mkdtempSync(path.join(os.tmpdir(), 'lh-cold-replay-'));
    t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
    fs.writeFileSync(path.join(directory, 'deposit.case.json'), JSON.stringify(f.c));
    fs.writeFileSync(path.join(directory, 'deposit.state.json'), JSON.stringify({ schema: 'liquidhub.native-test-state.v1', accounts: [{ address: f.c.to, code: '0x6000', nonce: 1, balance: '0', storage: [] }] }));
    const calls = [], hash = ethers.id('synthetic local transaction');
    let evmHeight=8;
    const rpcHeight=patch.rpcHeight??8;
    const receipt = { status: '0x1', gasUsed: '0x64', effectiveGasPrice: '0xa', to: f.c.to, from: f.c.from, transactionHash: hash, blockNumber: ethers.toQuantity(rpcHeight+2), logs: [] };
    const sandbox = { request: async (method, params = []) => {
        calls.push({ method, params });
        if (method === 'eth_getCode') return '0x6000';
        if (method === 'eth_blockNumber') return ethers.toQuantity(rpcHeight);
        if (method === 'eth_sendTransaction') { evmHeight=10;return hash; }
        if (method === 'eth_getTransactionReceipt') return { ...receipt, ...patch.receipt };
        if (method === 'eth_call') return params[0].data==='0x4360005260206000f3'?ethers.toBeHex(evmHeight,32):patch.check ?? '0x1234';
        return true;
    } };
    const provider = { request: async (method, params) => {
        assert.equal(method, 'eth_call'); assert.equal(params[1], '0x7');
        return patch.l1Raw ?? NODE_ABI.encodeFunctionResult('gasEstimateL1Component', [20, 10, 100]);
    } };
    return { ...f, directory, sandbox, calls, provider, feeBlock: 7, feeHash: ethers.id('synthetic block') };
}
test('cold replay sends only to the disposable local node, measures its receipt and verifies native postconditions', async t => {
    const f = replayFixture(t); const r = await x.replayCase(f);
    assert.equal(r.cost.totalWei, '1200'); assert.equal(r.networkBroadcast, false); assert.equal(r.postconditionsMatched, true);
    assert.ok(f.calls.some(c => c.method === 'anvil_impersonateAccount'));
    assert.equal(f.calls.filter(c => c.method === 'eth_sendTransaction').length, 1);
    assert.equal(r.calldataHash, ethers.keccak256(f.c.data));
    assert.equal(f.calls.find(c => c.method === 'evm_setNextBlockTimestamp').params[0], f.c.timestamp);
    assert.ok(f.calls.findIndex(c=>c.method==='evm_setNextBlockTimestamp')<f.calls.findIndex(c=>c.method==='anvil_mine'));
});
test('reverted receipts, differing replay state or unavailable native data fees never become measured evidence', async t => {
    for (const patch of [{ receipt: { status: '0x0' } }, { check: '0x00' }, { l1Raw: '0x' }]) {
        const f = replayFixture(t, patch); await assert.rejects(x.replayCase(f));
    }
});
test('Arbitrum L2 receipt height is distinct from the EVM L1 block number during cold replay',async t=>{
    const f=replayFixture(t,{rpcHeight:500});const row=await x.replayCase(f);
    assert.deepEqual(row.replayContext,{rpcBlockNumber:502,evmBlockNumber:10});
});
test('cold archive receipt polling tolerates delayed mining and remains bounded without resubmitting', async () => {
    let now = 0, polls = 0;
    const receipt = { status: '0x1' };
    const controls = { clock: () => now, pause: async ms => { now += ms; } };
    const send = async method => { assert.equal(method, 'eth_getTransactionReceipt'); return ++polls > 60 ? receipt : null; };
    assert.equal(await x.waitForReceipt(send, '0xhash', controls), receipt);
    assert.equal(polls, 61);
    polls = 0; now = 0;
    assert.equal(await x.waitForReceipt(async () => { ++polls; return null; }, '0xhash', controls), null);
    assert.ok(polls <= 600); assert.ok(now <= 180000);
});

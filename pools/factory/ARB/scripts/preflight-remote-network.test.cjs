'use strict';
const test = require('node:test'), assert = require('node:assert/strict');
const { ethers } = require('../contract_commands');
const { preflightPackage, simulatePackage, verifyPublicPoolRpcs, verifyTreasuryOraclePolicy } = require('./preflight-remote-network.cjs');
const A = '0x' + '11'.repeat(20), B = '0x' + '22'.repeat(20), H = ethers.id('canonical block');
const plan = { chainId: 1, builder: A, config: {}, jobs: [{ id: 'deploy', transaction: { from: A, to: B, data: '0x1234', value: '0' }, completion: { codeAddress: B, reads: [] } }] };
test('new-network handoff requires the settlement wrapper approved on finalized Arbitrum', async () => {
    const { genesis, input } = require('./fixtures/remote-network.cjs');
    const { prepareNetwork } = require('./prepare-remote-network.cjs');
    const bundle = prepareNetwork({ genesis: genesis(), input: input() });
    const manifest = { contracts: { networkPolicies: { address: A, codeHash: ethers.keccak256('0x6000') } } };
    const abi = new ethers.Interface(['function assertTreasuryOracles(uint256,address,address,address,bytes32,bytes) view']);
    const provider = { getNetwork: async () => ({ chainId: 42161n }), getBlock: async () => ({ number: 100, hash: H }),
        getCode: async () => '0x6000', call: async ({ to, data, blockTag }) => {
            assert.equal(to, A); assert.equal(blockTag, 100);
            assert.equal(abi.decodeFunctionData('assertTreasuryOracles', data)[3], bundle.config.settlementUsdFeed);
            return '0x';
        } };
    assert.equal((await verifyTreasuryOraclePolicy(bundle, manifest, provider)).blockHash, H);
    await assert.rejects(verifyTreasuryOraclePolicy(bundle, manifest, { ...provider, call: async () => { throw Error('oracle unregistered'); } }), /unregistered/);
    const incomplete = structuredClone(bundle);
    incomplete.components.settlementUsdFeed = B;
    await assert.rejects(verifyTreasuryOraclePolicy(incomplete, manifest, provider), /Bootstrap jobs/);
});
function setup({ lowBalance = false, disagree = false } = {}) {
    const rpcs = { PUBLIC_A: 'https://a.invalid', PUBLIC_B: 'https://b.invalid' };
    const clients = Object.fromEntries(Object.keys(rpcs).map(name => [name, { request: async method => ({ chainId: 1n,
        result: { eth_blockNumber: '0x100', eth_getBalance: lowBalance ? '0x1' : '0x100000000', eth_getCode: '0x', eth_gasPrice: '0xa' }[method] }) }]));
    const providers = Object.fromEntries(Object.keys(rpcs).map(name => [name, { getBlock: async () => ({ number: 236, hash: H }), name }]));
    return { args: { plan, rpcs }, deps: { clients, providers,
        publicFetch: async (_, options) => Response.json({ id: 1, result: JSON.parse(options.body).method === 'eth_chainId' ? '0x1' : '0x100' }),
        inspectReadiness: async (_plan, p) => ({ blockNumber: (await p.getBlock('latest')).number, blockHash: disagree && p.name === 'PUBLIC_B' ? ethers.id('wrong') : H, status: 'ready-for-fork-preflight', jobs: [{ id: 'deploy', status: 'pending' }] }),
        simulatePackage: async () => ({ steps: [{ method: 'deploy', to: B, data: '0x1234', calldataHash: ethers.keccak256('0x1234'), estimatedL2Gas: '100000', budgetedL2Gas: '100000' }] }) } };
}
test('source package requires matching independent RPCs and enough funding for all remaining steps plus margin', async () => {
    const f = setup(), result = await preflightPackage(f.args, f.deps);
    assert.equal(result.publicPoolRpcCount, 3);
    assert.equal(result.status, 'ready-to-sign'); assert.equal(result.checkedBlock, 236); assert.equal(result.gas.marginBps, 3000);
    assert.equal(result.gas.minimumWithMarginWei, '1300000'); assert(!JSON.stringify(result).includes('https://'));
    const low = setup({ lowBalance: true }); await assert.rejects(preflightPackage(low.args, low.deps), /reserve insufficient/);
    const wrong = setup({ disagree: true }); await assert.rejects(preflightPackage(wrong.args, wrong.deps), /differ/);
    await assert.rejects(preflightPackage({ plan: { ...plan, chainId: 999999 }, rpcs: {} }), /unreceived-chain-gas-adapter/);
});
test('new-chain public RPC qualification requires three distinct endpoints answering for that chain and does not use inspection RPCs', async () => {
    const chainId = 987654, target = { ...plan, chainId };
    const urls = ['https://first.example', 'https://second.example', 'https://third.example'];
    const contexts = list => ({ [chainId]: { public: true, publicRpcUrls: list, explorerUrl: 'https://explorer.example' } });
    const calls = [];
    const fetchRpc = async (url, opts) => {
        const method = JSON.parse(opts.body).method;
        calls.push([url, method]);
        return Response.json({ id: 1, result: method === 'eth_chainId' ? ethers.toQuantity(chainId) : '0x100' });
    };
    assert.equal(await verifyPublicPoolRpcs(target, contexts(urls), fetchRpc), 3);
    for (const url of urls) assert.deepEqual(calls.filter(([endpoint]) => endpoint === url).map(([,method]) => method), ['eth_chainId','eth_blockNumber']);
    calls.length = 0;
    for (const list of [urls.slice(0, 2), [urls[0], urls[0] + '/', urls[2]], [urls[0], 'https://www.first.example', urls[2]]]) {
        await assert.rejects(verifyPublicPoolRpcs(target, contexts(list), fetchRpc), /Three distinct/);
    }
    assert.equal(calls.length, 0);
    await assert.rejects(verifyPublicPoolRpcs(target, contexts(urls), (url, opts) =>
        url === urls[1] ? Response.json({ id: 1, result: '0x1' }) : fetchRpc(url, opts)), /RPC 2 failed eth_chainId/);
    await assert.rejects(verifyPublicPoolRpcs(target, contexts(urls), (url, opts) =>
        url === urls[2] && JSON.parse(opts.body).method === 'eth_blockNumber' ? Response.json({ id: 1, error: {} }) : fetchRpc(url, opts)), /RPC 3 failed eth_blockNumber/);
});
test('source package simulation sends only the pending exact local transactions and verifies completion', async () => {
    let closed = false; const calls = [];
    const deps = { startAnvil: async () => ({ close: async () => { closed = true; }, request: async (method, params) => {
        calls.push({ method, params });
        if (method === 'eth_estimateGas') return '0x186a0';
        if (method === 'eth_sendTransaction') return H;
        if (method === 'eth_getTransactionReceipt') return { status: '0x1', gasUsed: '0x16000' };
        if (method === 'eth_getCode') return '0x6000';
    } }) };
    const input = { plan, readiness: { blockNumber: 1, blockHash: H, jobs: [{ id: 'deploy', status: 'pending' }] }, gasPrice: 10n };
    const simulation = await simulatePackage(input, deps); assert(closed); assert.equal(simulation.steps.length, 1);
    assert.equal(calls.find(c => c.method === 'eth_sendTransaction').params[0].data, '0x1234');
    calls.length = 0; input.readiness.jobs[0].status = 'complete'; await simulatePackage(input, deps);
    assert(!calls.some(c => c.method === 'eth_sendTransaction'));
});
test('source package never accepts a reverted local transaction or leaves its fork running', async () => {
    let closed = false;
    await assert.rejects(simulatePackage({ plan, readiness: { jobs: [{ id: 'deploy', status: 'pending' }] }, gasPrice: 10n }, {
        startAnvil: async () => ({ close: async () => { closed = true; }, request: async m => m === 'eth_estimateGas' ? '0x10000' : m === 'eth_getTransactionReceipt' ? { status: '0x0' } : H })
    }), /Package job failed/); assert(closed);
    closed = false;
    const wrong = structuredClone(plan); wrong.jobs[0].completion.codeHash = ethers.ZeroHash;
    await assert.rejects(simulatePackage({ plan: wrong, readiness: { jobs: [{ id: 'deploy', status: 'pending' }] }, gasPrice: 10n }, {
        startAnvil: async () => ({ close: async () => { closed = true; }, request: async m => m === 'eth_estimateGas' ? '0x10000'
            : m === 'eth_getTransactionReceipt' ? { status: '0x1', gasUsed: '0x10000' } : m === 'eth_getCode' ? '0x6000' : H })
    }), /runtime mismatch/); assert(closed);
});

if (process.env.LIQUIDHUB_CI_ABI !== 'false') test('package gas runner measures real sequential transactions on disposable Anvil', { timeout: 30000 }, async () => {
    const net = require('node:net'), { spawn } = require('node:child_process');
    const server = net.createServer(); await new Promise(r => server.listen(0, '127.0.0.1', r));
    const port = server.address().port; await new Promise(r => server.close(r));
    const child = spawn('anvil', ['--host', '127.0.0.1', '--port', String(port), '--chain-id', '1', '--silent'], { stdio: 'ignore' });
    const provider = new ethers.JsonRpcProvider(`http://127.0.0.1:${port}`, 1, { staticNetwork: true, batchMaxCount: 1 });
    try {
        let ready = false;
        for (let i = 0; i < 80; ++i) {
            try { await provider.send('eth_blockNumber', []); ready = true; break; } catch { await new Promise(r => setTimeout(r, 50)); }
        }
        assert(ready, 'Anvil must start');
        // Test-only runtime: store calldata's first word in slot zero.
        await provider.send('anvil_setCode', [B, '0x60003560005500']);
        const jobs = [1, 2].map(n => ({ ...structuredClone(plan.jobs[0]), id: 'step-' + n,
            transaction: { ...plan.jobs[0].transaction, data: ethers.zeroPadValue(ethers.toBeHex(n), 32) } }));
        const simulation = await simulatePackage({ plan: { ...plan, jobs }, gasPrice: 1000000000n,
            readiness: { jobs: jobs.map(j => ({ id: j.id, status: 'pending' })) } }, {
            startAnvil: async () => ({ request: (m, p) => provider.send(m, p), close: async () => {} })
        });
        assert.equal(simulation.steps.length, 2);
        assert(simulation.steps.every(s => BigInt(s.usedL2Gas) > 21000n));
        assert.equal(BigInt(await provider.send('eth_getStorageAt', [B, ethers.ZeroHash, 'latest'])), 2n);
        // Compile and deploy an actual viaIR library. A mocked byte array
        // alone did not expose the compiler's library_deploy_address patch.
        const fs = require('node:fs'), path = require('node:path'), os = require('node:os'), { spawnSync } = require('node:child_process');
        const folder = fs.mkdtempSync(path.join(os.tmpdir(), 'portable-viair-'));
        try {
            fs.mkdirSync(path.join(folder, 'src'));
            fs.writeFileSync(path.join(folder, 'src/Guarded.sol'), 'pragma solidity 0.8.38; library Guarded { function set(uint x) external { assembly { sstore(0,x) } } function value() external pure returns(uint) { return 42; } }');
            fs.writeFileSync(path.join(folder, 'foundry.toml'), '[profile.default]\nsolc = "0.8.38"\nvia_ir = true\noptimizer = true\nevm_version = "paris"\n');
            const compiled = spawnSync('forge', ['build', '--root', folder, '--offline'], { encoding: 'utf8', timeout: 60000 });
            assert.equal(compiled.status, 0, compiled.stderr);
            const artifact = JSON.parse(fs.readFileSync(path.join(folder, 'out/Guarded.sol/Guarded.json')));
            assert(artifact.deployedBytecode.immutableReferences.library_deploy_address.length > 0);
            const { portableLibraries, UNIVERSAL_CREATE2 } = require('./prepare-extension-genesis.cjs');
            const { UNIVERSAL_RUNTIME } = require('./prepare-remote-network.cjs');
            const job = portableLibraries({ Guarded: artifact }).jobs[0];
            await provider.send('anvil_setCode', [UNIVERSAL_CREATE2, UNIVERSAL_RUNTIME]);
            await provider.send('evm_setAutomine', [false]);
            const hash = await provider.send('eth_sendTransaction', [{ from: A, ...job.transaction, value: '0x0', gas: '0x1e8480' }]);
            // Mine explicitly so the assertion also works before Anvil's background
            // autominer has processed the transaction on a busy runner.
            await provider.send('evm_mine', []);
            const receipt = await provider.send('eth_getTransactionReceipt', [hash]);
            assert.ok(receipt, 'Fixture deployment receipt is missing');
            assert.equal(BigInt(receipt.status), 1n);
            assert.equal(await provider.send('eth_getCode', [job.address, 'latest']), job.runtime);
            const abi = new ethers.Interface(artifact.abi);
            assert.equal(abi.decodeFunctionResult('value', await provider.call({ to: job.address, data: abi.encodeFunctionData('value') }))[0], 42n);
            const mutable = new ethers.Interface(['function set(uint256)']);
            await assert.rejects(provider.call({ to: job.address, data: mutable.encodeFunctionData('set', [1]) }));
        } finally { fs.rmSync(folder, { recursive: true, force: true }); }
    } finally {
        provider.destroy(); const stopped = new Promise(r => child.once('exit', r)); child.kill('SIGTERM'); await stopped;
    }
});

'use strict';
const fs = require('node:fs');
const { ethers } = require('../contract_commands');
const { inspectReadiness } = require('./prepare-remote-network.cjs');
const { createRpc, read, rpcUrls, providerNames, assertDistinctEndpoints, cascadeRpc, quoteL1, hex, stableHash } = require('./rpc-preflight');
const { startAnvil, gasBudget } = require('./installation-gas');
const { publicPoolRpcUrls } = require('../../../governance/ARB/scripts/public-pool-rpcs.cjs');

// Read the independently received Arbitrum policy before marking a new network ready to sign.
async function verifyTreasuryOraclePolicy(plan, manifest, provider) {
    const policy = manifest?.contracts?.networkPolicies;
    if (!provider || !policy || !ethers.isAddress(policy.address) || !ethers.isHexString(policy.codeHash, 32)
        || BigInt((await provider.getNetwork()).chainId) !== 42161n) throw Error('Received Arbitrum manifest and read-only governance RPC required');
    const block = await provider.getBlock('finalized');
    if (!block?.hash || !Number.isSafeInteger(block.number)) throw Error('Missing finalized Arbitrum block');
    const runtime = await provider.getCode(policy.address, block.number);
    if (runtime === '0x' || ethers.keccak256(runtime) !== policy.codeHash) throw Error('Arbitrum oracle policy runtime differs from the received manifest');
    const cfg = plan.config, parts = plan.components;
    const ci = new ethers.Interface(require('../../../governance/ARB/abi.json').RemotePoolCoordinator);
    const init = plan.jobs.find(job => job.id === 'network/initialize')?.transaction;
    const handoff = plan.jobs.find(job => job.id === 'finality/admissions')?.transaction;
    const actualInit = ci.encodeFunctionData('initialize', [parts, plan.certificates, plan.homePolicy]);
    const store = new ethers.Interface(['function configureRemoteAdmissions(address,bytes32)']);
    const expectedHandoff = store.encodeFunctionData('configureRemoteAdmissions', [plan.coordinator, ethers.keccak256(actualInit)]);
    if (init?.to !== plan.coordinator || init.data !== actualInit || handoff?.to !== cfg.finalityStore || handoff.data !== expectedHandoff
        || parts.settlementUsdFeed !== cfg.settlementUsdFeed || (cfg.wrappedNative === cfg.settlementUsdc && parts.nativeUsdFeed !== parts.settlementUsdFeed))
        throw Error('Bootstrap jobs differ from the committed network package');
    const cert = plan.certificates.find(c => c.role === ethers.encodeBytes32String('NATIVE_USD_FEED') && c.component === parts.nativeUsdFeed);
    if (!cert) throw Error('Missing native/USD wrapper certificate');
    const abi = new ethers.Interface(['function assertTreasuryOracles(uint256,address,address,address,bytes32,bytes) view']);
    const data = abi.encodeFunctionData('assertTreasuryOracles', [cfg.chainId, cfg.wrappedNative, cfg.settlementUsdc,
        cfg.settlementUsdFeed, cfg.nativeOraclePolicyHash, cert.arguments]);
    await provider.call({ to: policy.address, data, blockTag: block.number });
    if ((await provider.getBlock(block.number))?.hash !== block.hash) throw Error('Arbitrum policy reference changed');
    return { blockNumber: block.number, blockHash: block.hash, policyBook: policy.address, settlementUsdFeed: cfg.settlementUsdFeed };
}

async function verifyPublicPoolRpcs(plan, contexts = {}, fetchRpc = fetch) {
    // A deployment certificate is bound on reception. At preflight the chain
    // and network identity are already known, including for a future network.
    const context = contexts[plan.chainId];
    if (context && (context.public !== true || !Array.isArray(context.publicRpcUrls) || context.publicRpcUrls.length > 5
        || context.network && String(context.network).toLowerCase() !== String(plan.config.network).toLowerCase())) {
        throw Error('Invalid public RPC context for chain ' + plan.chainId);
    }
    const urls = publicPoolRpcUrls(plan.chainId, context?.publicRpcUrls || []);
    await Promise.all(urls.map(async (url, index) => {
        for (const method of ['eth_chainId', 'eth_blockNumber']) {
            const response = await fetchRpc(url, { method: 'POST', redirect: 'error', signal: AbortSignal.timeout(8000),
                headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params: [] }) });
            const chunks = [];
            let bytes = 0;
            if (response.ok && response.body) for await (const chunk of response.body) {
                bytes += chunk.length;
                if (bytes > 4096) throw Error('Oversized public pool RPC response');
                chunks.push(chunk);
            }
            const body = bytes > 0 && JSON.parse(Buffer.concat(chunks).toString('utf8'));
            if (body?.id !== 1 || body.error || !/^0x[0-9a-f]+$/i.test(body.result)
                || (method === 'eth_chainId' && BigInt(body.result) !== BigInt(plan.chainId))) {
                throw Error(`Public pool RPC ${index + 1} failed ${method} for chain ${plan.chainId}`);
            }
        }
    }));
    return urls.length;
}

async function simulatePackage({ plan, readiness, rpc, gasPrice }, deps = {}) {
    const sandbox = await (deps.startAnvil || startAnvil)({ rpc, chainId: plan.chainId,
        blockNumber: readiness.blockNumber, blockHash: readiness.blockHash });
    const send = sandbox.request;
    try {
        await send('anvil_setBalance', [plan.builder, hex(1000n * 10n ** 18n)]);
        await send('anvil_impersonateAccount', [plan.builder]);
        const steps = [], pending = new Set(readiness.jobs.filter(j => j.status !== 'complete').map(j => j.id));
        for (const job of plan.jobs.filter(j => pending.has(j.id))) {
            const tx = job.transaction;
            if (!tx || tx.from.toLowerCase() !== plan.builder.toLowerCase() || BigInt(tx.value) !== 0n || !ethers.isAddress(tx.to)
                || !ethers.isHexString(tx.data)) throw Error('Invalid canonical package transaction');
            await send('anvil_setNextBlockBaseFeePerGas', [hex(gasPrice)]);
            const envelope = { from: plan.builder, to: tx.to, data: tx.data, value: '0x0', gasPrice: hex(gasPrice) };
            const estimate = BigInt(await send('eth_estimateGas', [envelope]));
            const limit = (estimate * 110n + 99n) / 100n + 10000n;
            if (estimate < 1n || limit > 32000000n) throw Error('Package job exceeds bounded transaction gas');
            const hash = await send('eth_sendTransaction', [{ ...envelope, gas: hex(limit) }]);
            let receipt;
            const until = Date.now() + 180000;
            while (!receipt && Date.now() < until) {
                receipt = await send('eth_getTransactionReceipt', [hash]);
                if (!receipt) await new Promise(r => setTimeout(r, 250));
            }
            if (!receipt || BigInt(receipt.status) !== 1n || BigInt(receipt.gasUsed) > limit) throw Error(`Package job failed: ${job.id}`);
            const used = BigInt(receipt.gasUsed);
            const runtime = await send('eth_getCode', [job.completion.codeAddress, 'latest']);
            if (runtime === '0x') throw Error(`Missing package result: ${job.id}`);
            if (job.completion.codeHash && ethers.keccak256(runtime) !== job.completion.codeHash) throw Error(`Package runtime mismatch: ${job.id}`);
            for (const check of job.completion.reads) {
                const actual = await send('eth_call', [{ to: check.to, data: check.data }, 'latest']);
                if (actual.toLowerCase() !== check.expectedReturnData.toLowerCase()) throw Error(`Package postcondition failed: ${job.id}`);
            }
            steps.push({ method: job.id, to: tx.to, data: tx.data, calldataHash: ethers.keccak256(tx.data),
                estimatedL2Gas: String(estimate), usedL2Gas: String(used), budgetedL2Gas: String(used > estimate ? used : estimate) });
        }
        return { chainId: plan.chainId, blockNumber: readiness.blockNumber, blockHash: readiness.blockHash,
            sequenceHash: stableHash(plan.jobs.filter(j => pending.has(j.id))), fundingOverride: 'local-only', stateOverlay: false, steps };
    } finally { await sandbox.close(); }
}
async function preflightPackage({ plan, rpcs, contexts = {}, manifest }, deps = {}) {
    require('./network-fees').adapter(plan.chainId);
    assertDistinctEndpoints(rpcs);
    const newNetwork = plan.mode === 'new-network' || plan.jobs.some(j => j.id === 'network/initialize' || j.id === 'finality/admissions');
    const oraclePolicy = newNetwork ? await verifyTreasuryOraclePolicy(plan, manifest, deps.governanceProvider) : undefined;
    const publicPoolRpcCount = await verifyPublicPoolRpcs(plan, contexts, deps.publicFetch);
    const labels = providerNames(rpcs), clients = Object.fromEntries(labels.map(n => [n, deps.clients?.[n] || createRpc(rpcs[n], n)]));
    const providers = [];
    try {
        // Both inspectors use a common confirmed height, not their own latest
        // blocks. Their complete readiness observations must agree.
        const heights = await Promise.all(labels.map(n => read(clients[n], plan.chainId, 'eth_blockNumber').then(v => Number(BigInt(v)))));
        const height = Math.min(...heights) - 20;
        if (height < 1 || Math.max(...heights) - Math.min(...heights) > 240) throw Error('Divergent package RPC heads');
        for (const name of labels) {
            const provider = deps.providers?.[name] || new ethers.JsonRpcProvider(rpcs[name], undefined, { batchMaxCount: 1 });
            providers.push(provider);
        }
        const inspected = await Promise.all(providers.map(p => (deps.inspectReadiness || inspectReadiness)(plan,
            new Proxy(p, { get(target, key) { if (key === 'getBlock') return n => target.getBlock(n === 'latest' ? height : n); const v = target[key]; return typeof v === 'function' ? v.bind(target) : v; } }))));
        if (inspected.some(r => r.status === 'blocked') || inspected.some(r => stableHash(r) !== stableHash(inspected[0]))) throw Error('Package dependencies differ or are unavailable');
        const readiness = inspected[0], primary = clients[labels[0]];
        const balances = await Promise.all(labels.map(n => read(clients[n], plan.chainId, 'eth_getBalance', [plan.builder, hex(height)])));
        if (balances.some(b => BigInt(b) !== BigInt(balances[0]))) throw Error('Providers disagree on builder balance');
        if (await read(primary, plan.chainId, 'eth_getCode', [plan.builder, hex(height)]) !== '0x') throw Error('Contract builder requires its own transaction envelope');
        const prices = await Promise.all(labels.map(n => read(clients[n], plan.chainId, 'eth_gasPrice')));
        const gasPrice = prices.reduce((m, p) => BigInt(p) > m ? BigInt(p) : m, 0n);
        if (!gasPrice) throw Error('Gas price unavailable');
        const simulation = await (deps.simulatePackage || simulatePackage)({ plan, readiness, rpc: cascadeRpc(clients, plan.chainId), gasPrice });
        const l1 = await (deps.quoteL1 || quoteL1)({ clients, chainId: plan.chainId, blockNumber: height, executor: plan.builder,
            steps: simulation.steps.map(s => ({ ...s, estimatedL2Gas: s.budgetedL2Gas })) });
        const gas = gasBudget({ simulation, l1, gasPrice, balance: BigInt(balances[0]) });
        if (!gas.sufficient) throw Error('Builder native reserve insufficient for remaining package plus 30% margin');
        return { schema: 'liquidhub.remote-network-preflight.v1', status: 'ready-to-sign', chainId: plan.chainId,
            packageDigest: stableHash(plan), checkedBlock: height, blockHash: readiness.blockHash, providers: labels,
            publicPoolRpcCount, oraclePolicy, gas, simulation, readiness, networkBroadcast: false };
    } finally { providers.forEach(p => p.destroy?.()); Object.values(clients).forEach(p => p.close?.()); }
}
async function main(argv = process.argv.slice(2), env = process.env) {
    if (argv.length !== 2) throw Error('Usage: public-network-package.json new-preflight-receipt.json; set FACTORY_RPC_URLS');
    const contexts = env.GOVERNANCE_REMOTE_CONTEXTS_FILE ? JSON.parse(fs.readFileSync(env.GOVERNANCE_REMOTE_CONTEXTS_FILE, 'utf8')) : {};
    const plan = JSON.parse(fs.readFileSync(argv[0], 'utf8'));
    const manifest = env.GOVERNANCE_MANIFEST && JSON.parse(fs.readFileSync(env.GOVERNANCE_MANIFEST, 'utf8'));
    const governanceProvider = env.GOVERNANCE_RPC_URL && new ethers.JsonRpcProvider(env.GOVERNANCE_RPC_URL, undefined, { batchMaxCount: 1 });
    try {
        const result = await preflightPackage({ plan, rpcs: rpcUrls(env), contexts, manifest }, { governanceProvider });
        fs.writeFileSync(argv[1], JSON.stringify(result, null, 2) + '\n', { flag: 'wx', mode: 0o600 }); return result;
    } finally { governanceProvider?.destroy?.(); }
}
if (require.main === module) main().catch(e => { process.stderr.write(String(e.message).replace(/https?:\/\/[^\s]+/g, '[RPC]') + '\n'); process.exitCode = 1; });
module.exports = { preflightPackage, simulatePackage, verifyPublicPoolRpcs, verifyTreasuryOraclePolicy, main };

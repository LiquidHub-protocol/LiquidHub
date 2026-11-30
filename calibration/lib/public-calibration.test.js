'use strict';
const test = require('node:test'), assert = require('node:assert/strict');
const fs = require('node:fs'), path = require('node:path'), os = require('node:os');
const { spawnSync } = require('node:child_process');
const { ethers } = require('ethers');
const { fixture } = require('./public-test-fixture');
const { sha256, canonicalJson, parseStrategyConfig } = require('./io');
const { readPublicProfile, admittedDnCandidate } = require('./public-profile');
const api = require('./public-calibration');
const { buildTemplate } = require('../../pools/factory/ARB/scripts/build-template');
const profileDir = fs.existsSync(path.join(__dirname, 'public-examples')) ? path.join(__dirname, 'public-examples') : path.resolve(__dirname, '../examples');
function campaign(t, name = 'EXPOSED', commissionBps = 1000) {
    const f = fixture(t, name), root = f.dir;
    const save = (file, value) => fs.writeFileSync(path.join(root, file), JSON.stringify(value));
    const read = file => JSON.parse(fs.readFileSync(path.join(root, file)));
    const p = JSON.parse(fs.readFileSync(path.join(profileDir, name.toLowerCase() + '-profile.json')));
    Object.assign(p.environment, { POOL_ADDRESS: f.input.dexPool, TOKEN0_ADDRESS: f.d[0].source.token0,
        TOKEN1_ADDRESS: f.d[0].source.token1, FEE: '500', TAUX_PRELEV_BPS: String(commissionBps) });
    save('profile.json', p);
    const strategy = { ...parseStrategyConfig(p.environment), tickSpacing: 10 };
    // This unit market uses fee=500 / spacing=10 even for its synthetic STABLE
    // family; it is not the real fee=100 / spacing=1 USDC/USDT0 market.
    strategy.minHalfRangeTicks = Math.max(50, strategy.minHalfRangeTicks);
    strategy.maxHalfRangeTicks = Math.max(300, strategy.maxHalfRangeTicks);
    strategy.fallbackRangeUpTicks = Math.max(50, strategy.fallbackRangeUpTicks);
    strategy.fallbackRangeDownTicks = Math.max(50, strategy.fallbackRangeDownTicks);
    const files = ['development-1.json', 'development-2.json', 'development-3.json', 'holdout.json'];
    // Holdout result is copied before its old filename becomes the dataset.
    const h = read('holdout.json');
    if (name === 'DN') {
        h.selected.strategyConfig = strategy;
        h.selected.hedgeConfig = { adjustThresholdBps: 2000, criticalHedgeBps: 2475, cooldownSeconds: 14400, operationalHfBufferBps: 5000 };
    } else h.selected.config = strategy;
    // Re-sign after replacing the selected synthetic configuration.
    { const { integrity, ...body } = h; save('holdout-validation.json', api.signReport(body)); }
    f.d.forEach((d, i) => save(files[i], { ...d, source: { ...d.source, poolName: p.poolName,
        feed0: p.environment.TOKEN0_ORACLE_RAW, feed1: p.environment.TOKEN1_ORACLE_RAW }, strategyConfig: strategy }));
    const fixtureJson = read('fixture.json'); fixtureJson.strategyConfig = strategy;
    fixtureJson.provenance.strategyConfigSha256 = sha256(strategy);
    { const { integrity, ...body } = fixtureJson; save('fork-fixture.json', api.signReport(body)); }
    save('campaign.json', { schema: 'liquidhub.public-calibration-campaign.v1', profile: name,
        windows: f.d.map(d => ({ from: new Date(d.source.fromTimestamp * 1000).toISOString(), to: new Date(d.source.toTimestamp * 1000).toISOString() })), workers: 1 });
    const candidate = name === 'DN'
        ? { strategyConfig: strategy, hedgeConfig: h.selected.hedgeConfig, robustness: { qualifiesFeeAndSafety: true } }
        : { config: strategy, robustness: { qualifiesRangeEfficiency: true } };
    const candidateId = name === 'DN' ? require('./optimize-dn-development').candidateKey(candidate).slice(0, 16) : 'frozen-candidate';
    candidate.id = candidateId;
    const optimization = api.signReport({ schema: name === 'DN' ? 'liquidhub.range-strategy-dn-development-optimization.v1'
        : 'liquidhub.range-strategy-development-optimization.v1', syntheticUnitTest: true,
        methodology: { holdoutDatasetRead: false }, primaryCandidateId: candidateId, primaryCandidate: candidate,
        developmentDatasets: f.d.slice(0, 3).map(d => ({ observationsSha256: d.integrity.observationsSha256 })) });
    save('optimization.json', optimization);
    Object.assign(h.optimization, { primaryCandidateId: candidateId, payloadSha256: optimization.integrity.payloadSha256 });
    if (name !== 'DN') h.selected.id = candidateId;
    { const { integrity, ...body } = h; save('holdout-validation.json', api.signReport(body)); }
    const sensitivity = read('sensitivity.json'); sensitivity.optimization = h.optimization;
    { const { integrity, ...body } = sensitivity; save('sensitivity.json', api.signReport(body)); }
    const profile = { EXPOSED: 0, DN: 1, STABLE: 2 }[name];
    const template = buildTemplate(Array.from({ length: profile === 1 ? 7 : 6 }, (_, i) => ({ name: 'Synthetic' + i,
        artifact: { bytecode: { object: '0x6000' + i.toString(16).padStart(2, '0'), linkReferences: {} } } })), profile, {});
    const address = n => ethers.getAddress('0x' + n.toString(16).padStart(40, '0'));
    const config = { maxPoolTvlUsd: 5000000, instanceId: ethers.id('unit instance'), modelId: f.input.modelId,
        token0: f.d[0].source.token0, token1: f.d[0].source.token1, dexPool: f.input.dexPool,
        feed0: p.environment.TOKEN0_ORACLE_RAW, feed1: p.environment.TOKEN1_ORACLE_RAW,
        maxAge0: 172800, maxAge1: 172800, fee: 500, decimals0: Number(p.environment.TOKEN0_DECIMALS), decimals1: Number(p.environment.TOKEN1_DECIMALS),
        depositCooldown: 14400, depositMaxCacheAge: 900, refundDelay: 86400, dailyBotLimit: 200,
        minDepositUsdE8: '1000000000', maxDepositUsdE8: '10000000000', initMultiSwapTvl: 10000,
        commissionBps, botOperator: address(9), strategyConfig: '0x',
        stableVotingBounds: Array(12).fill(0), aavePool: name === 'DN' ? p.environment.AAVE_POOL_ADDRESS : address(10), aTokenCollateral: address(11), variableDebtVolatile: address(12),
        hedgeParameters: name === 'DN' ? [2000, 100, 15000, 8000] : [0, 0, 0, 0],
        hedgeCriticalBps: name === 'DN' ? 2475 : 0, hedgeAdjustCooldown: name === 'DN' ? 14400 : 0,
        token0Route: '0x', token1Route: '0x', conversionMaxInput: ['0', '0'], conversionMinUsdc: ['0', '0'],
        conversionCooldown: [0, 0], conversionSlippageBps: [0, 0], feed0Proof: [], feed1Proof: [], stablePairProof: [],
        calibrationDigest: ethers.ZeroHash, operationalEvidenceDigest: ethers.ZeroHash };
    const model = { protocolId: ethers.encodeBytes32String('UNISWAP_V3'), modelId: config.modelId, profile, chainId: 42161, templateRoot: template.templateRoot,
        chainBindings: { founder: address(1), treasury: address(2) }, economicHash: '', technicalFingerprint: ethers.id('SYNTHETIC NATIVE SOURCES') };
    model.economicHash = api.economicHash(42161, model.chainBindings, config);
    save('model.json', model); save('base-config.json', config); save('template.json', template);
    save('installer.json', { creationCode: '0x600000' });
    save('manifest.json', { schemaVersion: 1, chainId: 42161, contracts: {
        factory: { address: address(3) }, validator: { address: address(4) },
        catalogue: { address: address(5) }, governance: { address: address(6) } } });
    save('operational-plan.json', { syntheticUnitTest: true, forkBlock: 100, forkBlockHash: ethers.id('synthetic confirmed block'), scenarios: ['withdrawalRun'], noActualForkEvidence: true });
    if (name === 'DN') save('dn-context.json', { syntheticUnitTest: true });
    return { ...f, root, save, read, config, model, c: api.loadCampaign(root) };
}
for (const [name,rate] of [['EXPOSED',1000],['DN',1000],['STABLE',1000],['EXPOSED',1500],['DN',2000],['STABLE',1725]]) test(`${name} at ${rate} bps: freeze, verify, receive and unsigned proposal export in public formats`, t => {
    const f = campaign(t, name, rate);
    const result = api.freeze(f.c);
    assert.equal(result.networkDeployment, false);
    const { instance, config } = api.verifyFreeze(f.c);
    assert.equal(instance.request.evidenceDigest, config.calibrationDigest);
    assert.equal(Number(config.commissionBps),rate);
    fs.copyFileSync(path.join(f.root, 'forge.json'), path.join(f.root, 'forge-parity.json'));
    for (const kind of ['transactions', 'stress']) {
        const r = f.read(kind + '.json'); delete r.integrity;
        Object.assign(r.subject, { configurationHash: instance.configurationHash, sourceDigest: f.model.technicalFingerprint });
        f.save(kind + '.json', api.signReport(r));
    }
    assert.equal(api.receive(f.c).admissionReady, true);
    f.save('model-check.json', { passed: true, configurationHash: instance.configurationHash, modelId: config.modelId, chainId: 42161, syntheticUnitTest: true });
    assert.equal(api.bundle(f.c).action, 'unsigned-proposal-ready');
    const proposal = f.read('proposal.json');
    assert.equal(proposal.proposal.action, 11);
    const iface = new ethers.Interface(require('../../pools/governance/ARB/abi.json').PoolCatalogue);
    assert.equal(iface.parseTransaction(proposal.publishConfiguration).name, 'publishConfiguration');
    const type = iface.getFunction('authorization').outputs[0].components[0];
    const decoded = ethers.AbiCoder.defaultAbiCoder().decode([type], proposal.proposal.payload)[0];
    assert.equal(decoded.configurationHash, instance.configurationHash);
    assert.equal(proposal.automaticApproval, false);
    assert.throws(() => api.freeze(f.c), /EEXIST/);
});
for (const name of ['EXPOSED', 'DN', 'STABLE']) test(`${name}: constructor ABI word count and exact strategy roundtrip`, t => {
    const f = campaign(t, name), c = f.read('holdout.json').strategyConfig;
    const bytes = api.packStrategy(c, name);
    assert.equal(ethers.dataLength(bytes), (name === 'DN' ? 21 : 19) * 32);
    assert.throws(() => api.packStrategy({ ...c, minEdgeBps: 0 }, name), /not deployable/);
});
for (const name of ['EXPOSED', 'DN', 'STABLE']) test(`${name}: automatic measured-proof formats reach a complete unsigned delivery without a company service`, async t => {
    const f = campaign(t, name); api.freeze(f.c);
    const { instance, config } = api.verifyFreeze(f.c);
    fs.copyFileSync(path.join(f.root, 'forge.json'), path.join(f.root, 'forge-parity.json'));
    const subject = { chainId: 42161, dexPool: config.dexPool, profile: name, feePips: Number(config.fee),
        configurationHash: instance.configurationHash, sourceDigest: f.model.technicalFingerprint, modelId: config.modelId };
    require('./public-test-fixture').automaticReviews(f.root, subject, instance.configuration);
    assert.equal(api.receive(f.c).admissionReady, true);
    f.save('model-check.json', { passed: true, configurationHash: instance.configurationHash, modelId: config.modelId, chainId: 42161, syntheticUnitTest: true });
    api.bundle(f.c);
    // Even an accidentally present operator file must never enter the archive.
    f.save('operator-rpc.json', { privateOperatorTestMarker: 'excluded' });
    const delivery = await api.main(['package', '--work', f.root]);
    assert.equal(delivery.admissionReady, true); assert.equal(delivery.automaticApproval, false); assert.equal(delivery.networkDeployment, false);
    const listed = spawnSync('tar', ['-tzf', path.join(f.root, delivery.archive)], { encoding: 'utf8' });
    assert.equal(listed.status, 0); assert.match(listed.stdout, /execution-001\/costs.json/);
    assert.match(listed.stdout, /holdout-validation.json/); assert.doesNotMatch(listed.stdout, /operator-rpc/);
    assert.deepEqual(await api.main(['package', '--work', f.root]), delivery);
    fs.appendFileSync(path.join(f.root, 'execution-001/deposit.state.json'), ' ');
    await assert.rejects(api.main(['package', '--work', f.root]), /checksum|changed/);
});
test('automatic execution resumes only missing measurements after interruption and rejects changed saved inputs', async t => {
    const f = campaign(t); api.freeze(f.c); const frozen = api.verifyFreeze(f.c);
    const subject = { chainId: 42161, dexPool: frozen.config.dexPool, profile: 'EXPOSED', feePips: 500,
        configurationHash: frozen.instance.configurationHash, sourceDigest: f.model.technicalFingerprint, modelId: frozen.config.modelId };
    const plan = f.read('operational-plan.json');
    f.save('operator-test.json', { urls: ['https://operator.invalid'], maxRequests: 1000 });
    f.save('model-check.json', { passed: true, configurationHash: subject.configurationHash });
    const realCheck = api.checkModel; api.checkModel = async () => ({ syntheticUnitTest: true }); t.after(() => { api.checkModel = realCheck; });
    let forgeCalls = 0, replayCalls = 0, closes = 0, shouldInterrupt = true, rows;
    const deps = {
        provider: { getBlock: async () => ({ hash: plan.forkBlockHash }), stats: () => ({ requests: 0 }), destroy() {} },
        forgeExecution: async () => {
            forgeCalls++; require('./public-test-fixture').automaticReviews(f.root, subject, frozen.instance.configuration);
            rows = f.read('execution-001/costs.json').cases;
            fs.unlinkSync(path.join(f.root, 'execution-001/costs.json'));
            fs.unlinkSync(path.join(f.root, 'transactions.json')); fs.unlinkSync(path.join(f.root, 'stress.json'));
            return require('./public-execution').requirements('EXPOSED').tests;
        },
        startAnvil: async () => ({ request: async method => { assert.ok(['evm_snapshot', 'evm_revert'].includes(method)); return true; }, close: async () => { closes++; } }),
        replayCase: async ({ c }) => { replayCalls++; if (shouldInterrupt && replayCalls === 4) throw Error('synthetic interruption'); const row = structuredClone(rows.find(r => r.action === c.action)); row.l1.blockNumber = plan.forkBlock; row.l1.blockHash = plan.forkBlockHash; return row; },
    };
    const execute = () => require('./public-execution').execute(f.c, path.join(f.root, 'operator-test.json'), deps);
    await assert.rejects(execute(), /synthetic interruption/); assert.equal(closes, 4);
    assert.equal(fs.existsSync(path.join(f.root, 'transactions.json')), false);
    assert.equal(fs.readdirSync(path.join(f.root, 'execution-001')).filter(n => n.endsWith('.receipt.json')).length, 3);
    shouldInterrupt = false; const result = await execute();
    assert.equal(result.measuredTransactions, 6); assert.equal(forgeCalls, 1); assert.equal(replayCalls, 7); assert.equal(closes, 7);
    assert.equal(f.read('transactions.json').gasAndDataFeesMeasured, true);
    const saved = f.read('execution-001/deposit.receipt.json'); saved.stateSha256 = '0'.repeat(64); f.save('execution-001/deposit.receipt.json', saved);
    await assert.rejects(execute(), /input changed/); assert.equal(closes, 7);
});
for (const field of ['maxDepositUsdE8', 'maxPoolTvlUsd', 'botOperator', 'commissionBps', 'strategyConfig', 'calibrationDigest']) test(`post-freeze tampering of ${field} is rejected`, t => {
    const f = campaign(t); api.freeze(f.c);
    const cfg = f.read('pool-config.json'); cfg[field] = field === 'botOperator' ? ethers.ZeroAddress : field.endsWith('Digest') ? ethers.ZeroHash : field === 'strategyConfig' ? '0x00' : '2';
    f.save('pool-config.json', cfg); assert.throws(() => api.verifyFreeze(f.c));
});
test('protected model economics, unmatched fee and failed holdout cannot become candidate configurations', t => {
    const f = campaign(t);
    const approvedCeiling = f.config.maxPoolTvlUsd;
    for (const otherCeiling of [approvedCeiling / 2, approvedCeiling * 2]) {
        f.save('base-config.json', { ...f.config, maxPoolTvlUsd: otherCeiling });
        assert.throws(() => api.freeze(f.c), /protected model economics/);
    }
    f.save('base-config.json', f.config);
    f.model.economicHash = ethers.ZeroHash; f.save('model.json', f.model);
    assert.throws(() => api.freeze(f.c), /protected model economics/);
    f.model.economicHash = api.economicHash(42161, f.model.chainBindings, f.config); f.save('model.json', f.model);
    f.config.fee = 3000; f.save('base-config.json', f.config);
    assert.throws(() => api.freeze(f.c), /fee\/commission/);
    f.config.fee = 500; f.save('base-config.json', f.config);
    const h = f.read('holdout-validation.json'); h.configurationApproved = false; delete h.integrity;
    f.save('holdout-validation.json', api.signReport(h)); assert.throws(() => api.freeze(f.c), /Unreceived/);
});
test('DN search keeps protected model settings, changes cannot be hidden after holdout', t => {
    const f = campaign(t, 'DN'), env = f.c.env;
    const good = { hedgeConfig: { criticalHedgeBps: 2475, cooldownSeconds: 14400, operationalHfBufferBps: 5000 } };
    assert.equal(admittedDnCandidate(good, env), true);
    assert.equal(admittedDnCandidate({ hedgeConfig: { ...good.hedgeConfig, criticalHedgeBps: 2500 } }, env), false);
    const h = f.read('holdout-validation.json'); h.selected.hedgeConfig.cooldownSeconds = 3600; delete h.integrity;
    f.save('holdout-validation.json', api.signReport(h)); assert.throws(() => api.freeze(f.c), /protected|retuned/);
});
test('missing exact native evidence never gets replaced by calibration-only success', t => {
    const f = campaign(t); api.freeze(f.c);
    assert.throws(() => api.receive(f.c), /ENOENT/);
    assert.equal(fs.existsSync(path.join(f.root, 'evidence-receipt.json')), false);
});
test('a changed optimization or replaced selected candidate cannot hide behind recomputed report checksums', t => {
    const f = campaign(t), opt = f.read('optimization.json');
    opt.primaryCandidate.config.minEdgeBps = 400; delete opt.integrity;
    f.save('optimization.json', api.signReport(opt));
    assert.throws(() => api.freeze(f.c), /frozen development optimization/);
});
test('DN ordinary threshold cannot change after freeze even if a new instance hash is prepared', t => {
    const f = campaign(t, 'DN'); api.freeze(f.c);
    const config = f.read('pool-config.json'); config.hedgeParameters[0] = 1500;
    f.save('pool-config.json', config);
    assert.throws(() => api.verifyFreeze(f.c), /pool settings changed/);
});
test('original public evidence remains necessary after configuration freeze', t => {
    const f = campaign(t); api.freeze(f.c);
    const h = f.read('sensitivity.json'); h.scenarios.pop(); delete h.integrity;
    f.save('sensitivity.json', api.signReport(h));
    assert.throws(() => api.verifyFreeze(f.c), /Frozen input changed/);
});
test('initialize copies explicit public inputs only and rejects credentials', async t => {
    const f = campaign(t), parent = path.dirname(f.root), target = f.root + '-initialized';
    t.after(() => fs.rmSync(target, { recursive: true, force: true }));
    const input = { schema: 'liquidhub.public-calibration-input.v1', profile: 'profile.json', model: 'model.json',
        manifest: 'manifest.json', configuration: 'base-config.json', template: 'template.json', installer: 'installer.json',
        operationalPlan: 'operational-plan.json', windows: f.c.campaign.windows };
    f.save('inputs.json', input);
    const result = await api.main(['init', '--input', path.join(f.root, 'inputs.json'), '--work', target]);
    assert.equal(result.networkDeployment, false);
    assert.equal(api.loadCampaign(target).campaign.profile, 'EXPOSED');
    for (const rate of [1000, 1500, 1725, 2000]) {
        const work=path.join(f.root,'commission-'+rate);
        await api.main(['init','--input',path.join(f.root,'inputs.json'),'--work',work,'--commission-bps',String(rate)]);
        assert.equal(api.loadCampaign(work).env.TAUX_PRELEV_BPS,String(rate));
        assert.equal(JSON.parse(fs.readFileSync(path.join(work,'base-config.json'))).commissionBps,rate);
    }
    assert.equal(f.read('base-config.json').commissionBps,1000);
    for(const rate of ['999','2001','1500.5'])
        await assert.rejects(api.main(['init','--input',path.join(f.root,'inputs.json'),'--work',path.join(f.root,'bad-rate'),'--commission-bps',rate]),/commission/i);
    await assert.rejects(api.main(['freeze','--work',target,'--commission-bps','1500']),/initialization/);
    assert.equal(fs.existsSync(path.join(target, '.env')), false);
    const bad = f.read('base-config.json'); bad.privateKey = 'must-never-be-copied'; f.save('base-config.json', bad);
    await assert.rejects(api.main(['init', '--input', path.join(f.root, 'inputs.json'), '--work', path.join(parent, path.basename(target) + '-bad')]), /Secret\/operator/);
});
test('public profile mode cannot read a private pool .env or borrow another pool RPC', t => {
    const f = campaign(t), old = process.env.LIQUIDHUB_CALIBRATION_PROFILE;
    process.env.LIQUIDHUB_CALIBRATION_PROFILE = path.join(f.root, 'profile.json');
    t.after(() => { if (old === undefined) delete process.env.LIQUIDHUB_CALIBRATION_PROFILE; else process.env.LIQUIDHUB_CALIBRATION_PROFILE = old; });
    assert.equal(require('./io').loadPoolEnvironment(f.c.profile.poolName).env.POOL_ADDRESS, f.input.dexPool);
    assert.throws(() => require('./io').loadPoolEnvironment('OTHER-POOL'), /Invalid public calibration profile/);
    assert.throws(() => require('./io').collectionEnvironment(f.c.profile.poolName, 'OTHER-POOL'), /does not borrow/);
    const p = f.read('profile.json'); p.environment.RPC_URL = 'https://do-not-export'; f.save('profile.json', p);
    assert.throws(() => readPublicProfile(path.join(f.root, 'profile.json')), /Invalid public field/);
});
test('public factory profiles reject protocol commissions outside 10% to 20%', t => {
    const f = campaign(t);
    for (const rate of ['0', '800', '999', '1000', '2000', '2001']) {
        const p = f.read('profile.json');
        p.environment.TAUX_PRELEV_BPS = rate;
        f.save('profile.json', p);
        if (rate === '1000' || rate === '2000') assert.equal(readPublicProfile(path.join(f.root, 'profile.json')).env.TAUX_PRELEV_BPS, rate);
        else assert.throws(() => readPublicProfile(path.join(f.root, 'profile.json')), /Invalid public economics/);
    }
});
test('path traversal, symlinks, write flags and company environment inheritance are rejected', async t => {
    const f = campaign(t);
    assert.throws(() => api.safeFile(f.root, '../private.env'));
    fs.symlinkSync(path.join(f.root, 'profile.json'), path.join(f.root, 'linked.json'));
    assert.throws(() => api.safeFile(f.root, 'linked.json'), /symlinks/);
    await assert.rejects(api.main(['collect', '--work', f.root, '--send', 'true']), /Unknown/);
    const child = api.childEnvironment('/profile.json', '/operator.json');
    assert.deepEqual(Object.keys(child).filter(k => /AWS|PRIVATE|DATABASE|SECRET|HOME/.test(k)), []);
});
test('public CLI orchestration passes explicit profile and no private pool/RPC switches', async t => {
    const f = campaign(t), calls = [];
    await api.main(['collect', '--work', f.root, '--window', '4', '--rpc-file', '/operator.json'], {
        runner: (bin, args, options) => { calls.push({ bin, args, options }); return { status: 0 }; },
    });
    assert.equal(calls.length, 1);
    assert.equal(calls[0].options.env.LIQUIDHUB_CALIBRATION_PROFILE, fs.realpathSync(path.join(f.root, 'profile.json')));
    assert.equal(calls[0].args.at(-1), 'holdout.json');
    assert.equal(calls[0].args.includes('--rpc-pool'), false);
});
test('AuthorizeInstance enum remains aligned with unsigned payload export', () => {
    const source = fs.readFileSync(path.resolve(__dirname, '../../pools/governance/ARB/src/GovernanceTypes.sol'), 'utf8');
    const actions = source.match(/enum Action\s*\{([^}]+)\}/)[1].replace(/\/\/[^\n]*/g, '').split(',').map(x => x.trim());
    assert.equal(actions.indexOf('AuthorizeInstance'), 11);
});
for (const fault of [null, 'admission', 'runtime', 'oracle', 'configuration', 'linkage']) test(`pre-vote model check uses actual typed read calls: ${fault || 'valid'}`, async t => {
    const f = campaign(t), govAbi = require('../../pools/governance/ARB/abi.json');
    const factoryAbi = require('../../pools/factory/ARB/abi.json');
    const catalogue = new ethers.Interface(govAbi.PoolCatalogue);
    const validator = new ethers.Interface(factoryAbi.UniswapV3SuiteValidator);
    const feeds = new ethers.Interface(['function underlyingFeed() view returns(address)']);
    const links = new ethers.Interface(['function governance() view returns(address)', 'function founder() view returns(address)', 'function catalogue() view returns(address)']);
    const manifest = f.read('manifest.json'), runtime = '0x600000';
    for (const [i, component] of validator.getFunction('chainBindings').outputs[0].components.entries()) {
        f.model.chainBindings[component.name] ||= ethers.getAddress('0x' + (100 + i).toString(16).padStart(40, '0'));
    }
    f.model.chainBindings.governance = manifest.contracts.governance.address;
    for (const component of catalogue.getFunction('model').outputs[0].components) {
        f.model[component.name] ??= component.type === 'address' ? manifest.contracts[component.name]?.address
            : component.type === 'bytes32' ? ethers.id(component.name) : 0;
    }
    f.model.factoryCodeHash = ethers.keccak256(runtime); f.model.validatorCodeHash = ethers.keccak256(runtime);
    f.save('model.json', f.model); api.freeze(f.c);
    const { instance } = api.verifyFreeze(f.c), calls = [];
    const provider = {
        getCode: async () => fault === 'runtime' ? '0xdead' : runtime,
        getBlockNumber: async () => 100,
        getBlock: async () => ({ hash: ethers.id('synthetic confirmed block') }),
        call: async tx => {
            if (tx.to.toLowerCase() === manifest.contracts.catalogue.address.toLowerCase()) {
                const parsed = catalogue.parseTransaction(tx); calls.push(parsed.name);
                if (parsed.name === 'governance') return catalogue.encodeFunctionResult('governance', [f.model.chainBindings.governance]);
                return catalogue.encodeFunctionResult('model', [f.model, fault !== 'admission', 1]);
            }
            if (tx.to.toLowerCase() === manifest.contracts.factory.address.toLowerCase()) {
                const parsed = links.parseTransaction(tx); calls.push(parsed.name);
                return links.encodeFunctionResult(parsed.name, [parsed.name === 'catalogue'
                    ? fault === 'linkage' ? ethers.ZeroAddress : manifest.contracts.catalogue.address : f.model.chainBindings[parsed.name]]);
            }
            if (tx.to.toLowerCase() === manifest.contracts.validator.address.toLowerCase()) {
                const parsed = validator.parseTransaction(tx); calls.push(parsed.name);
                if (parsed.name === 'chainBindings') return validator.encodeFunctionResult(parsed.name, [f.model.chainBindings]);
                assert.equal(parsed.args[0], instance.configuration);
                if (fault === 'configuration') throw Error('InvalidConfiguration');
                return '0x';
            }
            const key = tx.to.toLowerCase() === f.config.feed0.toLowerCase() ? 'TOKEN0_ORACLE_RAW' : 'TOKEN1_ORACLE_RAW';
            calls.push('underlyingFeed');
            return feeds.encodeFunctionResult('underlyingFeed', [fault === 'oracle' ? ethers.ZeroAddress : f.c.env[key]]);
        },
    };
    if (fault) { await assert.rejects(api.checkModel(f.c, provider)); assert.equal(fs.existsSync(path.join(f.root, 'model-check.json')), false); }
    else { const result = await api.checkModel(f.c, provider); assert.equal(result.passed, true); assert.equal(calls.filter(c => c === 'underlyingFeed').length, 2); assert.ok(calls.includes('validateConfiguration')); }
});
module.exports = { campaign };
test('Forge read configuration uses its required filename and absolute paths, without changing compiler settings', t => {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'lh-forge-permissions-'));
    t.after(() => fs.rmSync(root, { recursive: true, force: true }));
    const original = '[profile.default]\nsrc = "src"\ntest = "test"\nout = "out"\nlibs = ["lib"]\nallow_paths = [".."]\nremappings = ["example/=lib/example/"]\nsolc = "0.8.38"\noptimizer_runs = 1\nfs_permissions = [{ access = "read", path = "." }]\n';
    fs.writeFileSync(path.join(root, 'foundry.toml'), original);
    const config = api.forkReadConfig(root, '/public-campaign', { testDirectory: 'calibration' });
    assert.equal(path.basename(config.file), 'foundry.toml');
    const text = fs.readFileSync(config.file, 'utf8');
    assert.ok(text.includes(JSON.stringify(path.join(root, 'src'))));
    assert.ok(text.includes(JSON.stringify(path.join(root, 'calibration'))));
    assert.match(text, /solc = "0.8.38"/); assert.match(text, /optimizer_runs = 1/);
    assert.doesNotMatch(text, /read-write/);
    assert.equal(fs.readFileSync(path.join(root, 'foundry.toml'), 'utf8'), original);
    config.close(); assert.equal(fs.existsSync(config.file), false);
});
test('fixed-preset rehearsal exports a diagnostic dossier and can never become a vote-ready economic receipt', async t => {
    const f = campaign(t), config = f.read('base-config.json');
    config.strategyConfig = api.packStrategy({ ...parseStrategyConfig(f.c.env), tickSpacing: 10 }, 'EXPOSED');
    f.save('base-config.json', config);
    const generator = require('./generate-fork-parity'), original = generator.buildFixture;
    const fixture = f.read('fork-fixture.json'); delete fixture.integrity;
    fs.unlinkSync(path.join(f.root, 'fork-fixture.json'));
    generator.buildFixture = () => structuredClone(fixture);
    t.after(() => { generator.buildFixture = original; });
    const prepared = await api.main(['prepare-rehearsal', '--work', f.root]);
    assert.equal(prepared.admissionReady, false); assert.equal(prepared.calibrationSearchPerformed, false);
    const { instance } = api.verifyFreeze(f.c);
    assert.throws(() => api.receive(f.c), /cannot receive economic/);
    assert.throws(() => api.bundle(f.c), /cannot export a vote-ready/);
    f.save('model-check.json', { passed: true, configurationHash: instance.configurationHash });
    fs.copyFileSync(path.join(f.root, 'forge.json'), path.join(f.root, 'forge-parity.json'));
    const candidate = require('./public-forge-report').reportSpec('candidate', 'EXPOSED');
    const result = { [candidate.suite]: { test_results: Object.fromEntries(candidate.tests.map(name => [name, { status: 'Success' }])) } };
    result[candidate.suite].test_results[candidate.tests[1]].status = 'Skipped';
    f.save('forge-candidate.json', result);
    await assert.rejects(api.main(['export-rehearsal', '--work', f.root]), /incomplete/);
    result[candidate.suite].test_results[candidate.tests[1]].status = 'Success';
    f.save('forge-candidate.json', result);
    assert.equal((await api.main(['export-rehearsal', '--work', f.root])).admissionReady, false);
    const dossier = f.read('rehearsal-dossier.json');
    assert.equal(dossier.purpose, 'functional-rehearsal'); assert.equal(dossier.proposal, undefined);
    assert.equal(dossier.networkDeployment, false);
});

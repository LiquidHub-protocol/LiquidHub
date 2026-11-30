#!/usr/bin/env node
'use strict';

// Read-only research and unsigned proposal preparation. There is deliberately
// no signer, wallet, private environment loader, broadcast or admission bypass.
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { requirePublicResult, runPublicForge } = require('./public-forge-report');
const { spawnSync } = require('node:child_process');
const { ethers } = require('ethers');
const { sha256, canonicalJson, parseStrategyConfig } = require('./io');
const { readPublicProfile } = require('./public-profile');
const { assertStrategyConfigDeployable } = require('./strategy-config-validation');
const { commissionBps, economicHash, encodeConfiguration, prepareInstance, withTemplate } = require('../../pools/factory/ARB/contract_commands');
const FACTORY_ROOT = path.resolve(__dirname, '../../pools/factory/ARB');
const evidence = () => fs.existsSync(path.join(__dirname, 'factory-evidence.cjs'))
    ? require('./factory-evidence.cjs') : require('../governance/factory-evidence.cjs');
const PROFILE = { EXPOSED: 0, DN: 1, STABLE: 2 };
const STRATEGY_FIELDS = ['epochSeconds', 'tacticalHorizonSeconds', 'strategicHorizonSeconds',
    'decisionValiditySeconds', 'rebalanceCooldownSeconds', 'maxOutOfRangeSeconds',
    'fallbackRangeUpTicks', 'fallbackRangeDownTicks', 'minHalfRangeTicks', 'maxHalfRangeTicks',
    'maxSkewBps', 'minEdgeBps', 'tailRiskBps', 'learningInfluenceBps', 'maxLearningInfluenceBps',
    'maxCenterMoveBps', 'maxWidthChangeBps', 'transitionCostBps', 'dnMinStressHfBps',
    'dnHedgeOnlyMinEdgeBps', 'dnMinHedgeDeltaBps'];
const CORE_FILES = ['model.js', 'io.js', 'public-profile.js', 'public-rpc.js', 'public-calibration.js', 'public-rehearsal.js', 'public-execution.js', 'public-dossier.js', 'public-forge-report.js',
    'strategy-config-validation.js', 'optimization-constants.js', 'collect-history.js',
    'replay-history.js', 'calibrate-history.js', 'analyze-historical-economics.js',
    'optimize-development-history.js', 'optimize-dn-development.js',
    'validate-calibration.js', 'validate-development-holdout.js', 'validate-execution-sensitivity.js',
    'validate-dn-projection.js', 'validate-dn-holdout.js', 'validate-dn-execution-sensitivity.js',
    'generate-fork-parity.js'];
const digest = value => '0x' + sha256(value);
function publicInput(value) {
    if (Array.isArray(value)) { value.forEach(publicInput); return value; }
    if (value && typeof value === 'object') for (const [key, v] of Object.entries(value)) {
        if (/private.?key|secret|password|credentials|rpc.?url|database.?url|api.?key/i.test(key)) throw Error('Secret/operator settings are not public inputs');
        publicInput(v);
    }
    return value;
}
function safeFile(root, relative) {
    if (typeof relative !== 'string' || relative.includes('\\') || path.isAbsolute(relative)
        || relative.split('/').some(p => !p || p === '.' || p === '..')) throw Error('A relative campaign path is required');
    let current = root;
    for (const part of relative.split('/')) {
        current = path.join(current, part);
        try { if (fs.lstatSync(current).isSymbolicLink()) throw Error('Campaign symlinks are not allowed'); }
        catch (error) { if (error.code !== 'ENOENT') throw error; }
    }
    return current;
}
const json = file => JSON.parse(fs.readFileSync(file, 'utf8'));
function write(root, name, value) {
    const file = safeFile(root, name);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, JSON.stringify(value, null, 2) + '\n', { flag: 'wx', mode: 0o600 });
    return file;
}
function signReport(body) { return { ...body, integrity: { payloadSha256: sha256(body) } }; }
function rawDigest(file) { return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex'); }
function sourceDigest() {
    const hashes = Object.fromEntries(CORE_FILES.map(f => [f, rawDigest(path.join(__dirname, f))]));
    for (const file of ['contract_commands.js', 'abi.json', 'scripts/build-template.js', 'scripts/rpc-preflight.js', 'scripts/network-fees.js', 'scripts/foundry-command.js', 'scripts/installation-gas.js', 'calibration/PublicCalibrationCandidate.t.sol', 'calibration/PublicCalibrationExecution.t.sol', 'test/NativeFactoryFixture.sol']) {
        hashes['factory/' + file] = rawDigest(path.join(FACTORY_ROOT, file));
    }
    hashes.governanceAbi = rawDigest(path.resolve(FACTORY_ROOT, '../../governance/ARB/abi.json'));
    const receiverFile = fs.existsSync(path.join(__dirname, 'factory-evidence.cjs'))
        ? path.join(__dirname, 'factory-evidence.cjs') : path.resolve(__dirname, '../governance/factory-evidence.cjs');
    hashes.receiver = sha256(fs.readFileSync(receiverFile, 'utf8').replace("require('../range-strategy/io')", "require('./io')"));
    const packageFile = fs.existsSync(path.join(__dirname, 'public-package-lock.json'))
        ? path.join(__dirname, 'public-package-lock.json') : path.resolve(__dirname, '../package-lock.json');
    hashes.dependencies = rawDigest(packageFile);
    return digest(hashes);
}
function childEnvironment(profileFile, rpcFile) {
    // Do not pass company keys, AWS, DATABASE_URL, .env paths or signer settings
    // into public research workers. The operator RPC file is the sole opt-in.
    return Object.fromEntries(Object.entries({ PATH: process.env.PATH, SYSTEMROOT: process.env.SYSTEMROOT,
        TMPDIR: process.env.TMPDIR, LIQUIDHUB_CALIBRATION_PROFILE: profileFile,
        ...(rpcFile ? { LIQUIDHUB_CALIBRATION_RPC_FILE: rpcFile } : {}) }).filter(([, v]) => v !== undefined));
}
function runTool(file, args, root, rpcFile, runner = spawnSync) {
    if (!CORE_FILES.includes(file)) throw Error('Unknown public calibration tool');
    const result = runner(process.execPath, [path.join(__dirname, file), ...args], {
        cwd: root, env: childEnvironment(path.join(root, 'profile.json'), rpcFile), stdio: 'inherit',
    });
    if (result.error || result.status !== 0) throw Error(`Calibration stage failed: ${file}; previous outputs remain available`);
}
function loadCampaign(root) {
    root = fs.realpathSync(root);
    const c = json(safeFile(root, 'campaign.json'));
    if (c.schema !== 'liquidhub.public-calibration-campaign.v1' || !Object.hasOwn(PROFILE, c.profile)
        || !Array.isArray(c.windows) || c.windows.length !== 4) throw Error('Invalid public campaign');
    const p = readPublicProfile(safeFile(root, 'profile.json'));
    const name = p.env.STRATEGY_PROFILE === 'DELTA_NEUTRAL' ? 'DN' : p.env.STRATEGY_PROFILE;
    if (name !== c.profile) throw Error('Campaign/profile mismatch');
    c.windows.forEach((w, i) => {
        const a = Date.parse(w.from), b = Date.parse(w.to);
        if (!Number.isFinite(a) || !Number.isFinite(b) || b - a < 90 * 86400000
            || i && a < Date.parse(c.windows[i - 1].to)) throw Error('Four ordered, disjoint 90-day windows required');
    });
    for (const name of ['model.json', 'manifest.json', 'base-config.json', 'template.json', 'installer.json', 'operational-plan.json']) safeFile(root, name);
    return { root, campaign: c, profile: p.publicProfile, env: p.env };
}
function initialize(inputFile, directory, proposedCommission) {
    const inputRoot = path.dirname(path.resolve(inputFile)), spec = json(inputFile);
    if (spec.schema !== 'liquidhub.public-calibration-input.v1') throw Error('Invalid public calibration input');
    if (fs.existsSync(directory)) throw Error('Choose a new campaign directory');
    // Validate before writing, and only copy explicitly selected public inputs.
    const profile = readPublicProfile(path.resolve(inputRoot, spec.profile));
    const inputs = {};
    for (const [key, name] of Object.entries({ model: 'model.json', manifest: 'manifest.json',
        configuration: 'base-config.json', template: 'template.json', installer: 'installer.json', operationalPlan: 'operational-plan.json' })) {
        inputs[name] = publicInput(json(path.resolve(inputRoot, spec[key])));
    }
    const config = inputs['base-config.json'];
    const rate = commissionBps(proposedCommission === undefined ? (config.commissionBps === undefined ? profile.env.TAUX_PRELEV_BPS : config.commissionBps) : proposedCommission);
    if (proposedCommission === undefined && rate !== Number(profile.env.TAUX_PRELEV_BPS)) throw Error('Candidate fee/commission mismatch');
    config.commissionBps = rate;
    profile.publicProfile.environment.TAUX_PRELEV_BPS = String(rate);
    if (profile.env.STRATEGY_PROFILE === 'DELTA_NEUTRAL') inputs['dn-context.json'] = publicInput(json(path.resolve(inputRoot, spec.dnContext)));
    const root = path.resolve(directory);
    fs.mkdirSync(root, { recursive: false, mode: 0o700 });
    write(root, 'profile.json', profile.publicProfile);
    for (const [name, value] of Object.entries(inputs)) write(root, name, value);
    write(root, 'campaign.json', { schema: 'liquidhub.public-calibration-campaign.v1',
        profile: profile.env.STRATEGY_PROFILE === 'DELTA_NEUTRAL' ? 'DN' : profile.env.STRATEGY_PROFILE,
        windows: spec.windows, workers: spec.workers || 2 });
    loadCampaign(root);
    return { root, action: 'initialized', networkDeployment: false };
}
function packStrategy(config, profile) {
    if (config.profile !== (profile === 'DN' ? 'DELTA_NEUTRAL' : profile)) throw Error('Strategy/factory profile mismatch');
    assertStrategyConfigDeployable(config);
    const fields = STRATEGY_FIELDS.slice(0, profile === 'DN' ? 21 : 19);
    return ethers.AbiCoder.defaultAbiCoder().encode([`tuple(${fields.map((key, i) => `${i < 6 ? 'uint32' : 'uint16'} ${key}`).join(',')})`], [config]);
}
function assertIdentity(c, config, model, manifest) {
    if (String(model.protocolId).toLowerCase() !== ethers.encodeBytes32String('UNISWAP_V3')) throw Error('Unsupported received DEX for native V3 calibration');
    if (Number(model.profile) !== PROFILE[c.campaign.profile] || String(model.chainId) !== c.env.CHAINID
        || String(manifest.chainId) !== c.env.CHAINID || config.modelId !== model.modelId) throw Error('Candidate/model/manifest identity mismatch');
    for (const [field, key] of [['dexPool', 'POOL_ADDRESS'], ['token0', 'TOKEN0_ADDRESS'], ['token1', 'TOKEN1_ADDRESS']]) {
        if (String(config[field]).toLowerCase() !== c.env[key].toLowerCase()) throw Error(`Candidate ${field} mismatch`);
    }
    if (Number(config.fee) !== Number(c.env.FEE) || Number(config.commissionBps) !== Number(c.env.TAUX_PRELEV_BPS)) throw Error('Candidate fee/commission mismatch');
    if (Number(config.decimals0) !== Number(c.env.TOKEN0_DECIMALS) || Number(config.decimals1) !== Number(c.env.TOKEN1_DECIMALS)) throw Error('Candidate decimals mismatch');
    if (c.campaign.profile === 'DN' && String(config.aavePool).toLowerCase() !== c.env.AAVE_POOL_ADDRESS.toLowerCase()) throw Error('Candidate Aave market mismatch');
    if (!ethers.isHexString(model.technicalFingerprint, 32) || model.technicalFingerprint === ethers.ZeroHash) throw Error('Received contract source fingerprint required');
    evidence().feePolicy(c.campaign.profile, Number(config.fee));
    if (BigInt(config.token0) >= BigInt(config.token1)) throw Error('Token order must match the canonical V3 pool');
    if (!ethers.isHexString(config.modelId, 32) || !ethers.isHexString(config.instanceId, 32)
        || [config.modelId, config.instanceId].includes(ethers.ZeroHash)) throw Error('Exact instance/model IDs required');
}
function freeze(c) {
    const root = c.root, paths = ['development-1.json', 'development-2.json', 'development-3.json', 'holdout.json'];
    const receiver = evidence();
    const datasets = paths.map(f => require('./io').readVerifiedDataset(safeFile(root, f)).payload);
    const input = { profile: c.campaign.profile, chainId: Number(c.env.CHAINID), dexPool: c.env.POOL_ADDRESS,
        feePips: Number(c.env.FEE), commissionBps: Number(c.env.TAUX_PRELEV_BPS) };
    receiver.validateWindows(datasets, input.chainId, input.dexPool);
    datasets.forEach(d => receiver.validateHistory(d, input));
    for (const d of datasets) {
        if (d.source.poolName !== c.profile.poolName
            || ['token0', 'token1', 'feed0', 'feed1'].some((key, i) => String(d.source[key]).toLowerCase()
                !== c.env[['TOKEN0_ADDRESS', 'TOKEN1_ADDRESS', 'TOKEN0_ORACLE_RAW', 'TOKEN1_ORACLE_RAW'][i]].toLowerCase())
            || d.strategyConfig.token0Decimals !== Number(c.env.TOKEN0_DECIMALS)
            || d.strategyConfig.token1Decimals !== Number(c.env.TOKEN1_DECIMALS)) throw Error('Historical profile, tokens, feed or decimal identity mismatch');
    }
    const optimization = c.campaign.profile === 'DN'
        ? require('./validate-dn-holdout').readVerifiedDnOptimization(safeFile(root, 'optimization.json')).payload
        : require('./validate-development-holdout').readVerifiedDevelopmentOptimization(safeFile(root, 'optimization.json')).payload;
    const holdout = receiver.verifiedReport(safeFile(root, 'holdout-validation.json'));
    if (holdout.optimization?.payloadSha256 !== optimization.integrity.payloadSha256
        || holdout.optimization.primaryCandidateId !== optimization.primaryCandidateId
        || !Array.isArray(optimization.developmentDatasets) || optimization.developmentDatasets.length !== 3
        || optimization.developmentDatasets.some((d, i) => d.observationsSha256 !== datasets[i].integrity.observationsSha256)) throw Error('Holdout differs from the frozen development optimization');
    const selected = receiver.receiveHoldout(holdout, datasets[3], input);
    const frozenSelection = input.profile === 'DN' ? optimization.primaryCandidate.strategyConfig : optimization.primaryCandidate.config;
    if (Object.entries(frozenSelection).some(([key, value]) => canonicalJson(selected[key]) !== canonicalJson(value))
        || input.profile === 'DN' && canonicalJson(optimization.primaryCandidate.hedgeConfig) !== canonicalJson(holdout.selected.hedgeConfig)) throw Error('Holdout replaced or retuned the development candidate');
    receiver.receiveSensitivity(receiver.verifiedReport(safeFile(root, 'sensitivity.json')), datasets, holdout, input);
    receiver.receiveForkFixture(receiver.verifiedReport(safeFile(root, 'fork-fixture.json')), datasets[3], input, selected);
    const config = json(safeFile(root, 'base-config.json')), model = json(safeFile(root, 'model.json'));
    const manifest = json(safeFile(root, 'manifest.json'));
    const operationalPlan = json(safeFile(root, 'operational-plan.json'));
    if (!Number.isSafeInteger(operationalPlan.forkBlock) || operationalPlan.forkBlock < 1
        || !ethers.isHexString(operationalPlan.forkBlockHash, 32) || operationalPlan.forkBlockHash === ethers.ZeroHash) throw Error('Operational plan needs a fixed confirmed fork block and hash');
    assertIdentity(c, config, model, manifest);
    const strategy = { ...datasets[3].strategyConfig, ...selected };
    config.strategyConfig = packStrategy(strategy, input.profile);
    if (input.profile === 'DN') {
        const h = holdout.selected.hedgeConfig;
        // Preserve the admitted economic fingerprint. Never quietly rewrite a
        // selected candidate after holdout to make it fit an admitted model.
        if (Number(config.hedgeCriticalBps) !== h.criticalHedgeBps || Number(config.hedgeAdjustCooldown) !== h.cooldownSeconds
            || h.operationalHfBufferBps !== 5000 || Number(c.env.HEDGE_OPERATIONAL_HF_BUFFER_BPS) !== 5000
            || Number(config.hedgeParameters[1]) !== Number(c.env.SWAP_SLIPPAGE_BPS)
            || Number(config.hedgeParameters[2]) !== 15000 || Number(c.env.HF_REPAIR_TARGET_BPS) !== 15000
            || Number(c.env.HF_REPAIR_TRIGGER_BPS) !== 14000
            || Number(config.hedgeParameters[3]) !== Number(c.env.LIQ_THRESHOLD_BPS)) throw Error('DN candidate changes protected or unrepresented model settings; prepare a compatible campaign/model');
        config.hedgeParameters[0] = h.adjustThresholdBps;
    }
    if (!model.chainBindings || economicHash(model.chainId, model.chainBindings, config).toLowerCase() !== model.economicHash.toLowerCase()) throw Error('Candidate changes protected model economics');
    const files = ['profile.json', 'campaign.json', 'base-config.json', 'model.json', 'manifest.json',
        'template.json', 'installer.json', 'operational-plan.json', ...paths, 'optimization.json',
        'holdout-validation.json', 'sensitivity.json', 'fork-fixture.json', ...(input.profile === 'DN' ? ['dn-context.json'] : [])];
    const commitments = Object.fromEntries(files.map(f => [f, rawDigest(safeFile(root, f))]));
    const calibration = { schema: 'liquidhub.public-calibration-freeze.v1', ...input,
        strategyConfig: strategy, files: commitments, toolingDigest: sourceDigest(), contractFingerprint: model.technicalFingerprint,
        poolConfiguration: { ...config, calibrationDigest: ethers.ZeroHash, operationalEvidenceDigest: ethers.ZeroHash },
        algorithm: 'sha256 canonical-json', holdoutRetuningAllowed: false };
    config.calibrationDigest = digest(calibration);
    config.operationalEvidenceDigest = digest(json(safeFile(root, 'operational-plan.json')));
    const abis = json(path.join(FACTORY_ROOT, 'abi.json'));
    const installer = json(safeFile(root, 'installer.json'));
    const prepared = withTemplate(prepareInstance(config, model, manifest.contracts.factory.address,
        manifest.contracts.validator.address, installer.bytecode?.object || installer.creationCode, abis),
    json(safeFile(root, 'template.json')), model);
    write(root, 'freeze.json', calibration);
    write(root, 'pool-config.json', config);
    write(root, 'instance.json', prepared);
    return { configurationHash: prepared.configurationHash, calibrationDigest: config.calibrationDigest,
        action: 'frozen-before-vote', networkDeployment: false };
}
function verifyFreeze(c) {
    const f = json(safeFile(c.root, 'freeze.json'));
    if (f.toolingDigest !== sourceDigest()) throw Error('Calibration tool version changed; rerun in a new campaign');
    for (const [name, hash] of Object.entries(f.files)) if (rawDigest(safeFile(c.root, name)) !== hash) throw Error(`Frozen input changed: ${name}`);
    const config = json(safeFile(c.root, 'pool-config.json')), instance = json(safeFile(c.root, 'instance.json'));
    const model = json(safeFile(c.root, 'model.json')), manifest = json(safeFile(c.root, 'manifest.json'));
    assertIdentity(c, config, model, manifest);
    if (config.calibrationDigest !== digest(f) || config.strategyConfig !== packStrategy(f.strategyConfig, c.campaign.profile)
        || config.operationalEvidenceDigest !== digest(json(safeFile(c.root, 'operational-plan.json')))) throw Error('Frozen settings/commitment mismatch');
    const expected = { ...f.poolConfiguration,
        calibrationDigest: config.calibrationDigest, operationalEvidenceDigest: config.operationalEvidenceDigest };
    if (canonicalJson(expected) !== canonicalJson(config)) throw Error('Non-strategy pool settings changed after freeze');
    if (encodeConfiguration(config, json(path.join(FACTORY_ROOT, 'abi.json'))).configurationHash !== instance.configurationHash) throw Error('Encoded configuration changed');
    const installer = json(safeFile(c.root, 'installer.json'));
    const rebuilt = withTemplate(prepareInstance(config, model, manifest.contracts.factory.address,
        manifest.contracts.validator.address, installer.bytecode?.object || installer.creationCode,
        json(path.join(FACTORY_ROOT, 'abi.json'))), json(safeFile(c.root, 'template.json')), model);
    if (canonicalJson(rebuilt) !== canonicalJson(instance)) throw Error('Instance request, component or installation commitment changed');
    return { f, config, instance, model, manifest };
}
function receive(c) {
    const { f, config, instance } = verifyFreeze(c);
    if (f.purpose === 'functional-rehearsal') throw Error('A functional rehearsal cannot receive economic admission evidence');
    const input = { schema: 'liquidhub.factory-evidence-input.v1', profile: c.campaign.profile,
        chainId: Number(c.env.CHAINID), dexPool: config.dexPool, feePips: Number(config.fee),
        commissionBps: Number(config.commissionBps), configurationHash: instance.configurationHash,
        modelId: config.modelId, sourceDigest: f.contractFingerprint,
        datasets: ['development-1.json', 'development-2.json', 'development-3.json', 'holdout.json'],
        holdoutValidation: 'holdout-validation.json', sensitivity: 'sensitivity.json',
        forkFixture: 'fork-fixture.json', forgeReport: 'forge-parity.json', economics: 'economics.json',
        transactionsEvidence: 'transactions.json', stressEvidence: 'stress.json' };
    const receipt = evidence().receiveEvidence(input, c.root);
    write(c.root, 'evidence-input.json', input);
    write(c.root, 'evidence-receipt.json', receipt);
    return receipt;
}
function bundle(c, { dossierHash } = {}) {
    if (dossierHash !== undefined && (!ethers.isHexString(dossierHash, 32) || dossierHash === ethers.ZeroHash)) throw Error('A published signed dossier hash is required');
    const { f, config, instance, manifest } = verifyFreeze(c);
    if (f.purpose === 'functional-rehearsal') throw Error('A functional rehearsal cannot export a vote-ready proposal');
    const input = json(safeFile(c.root, 'evidence-input.json'));
    if (input.configurationHash !== instance.configurationHash
        || input.sourceDigest !== json(safeFile(c.root, 'model.json')).technicalFingerprint
        || input.modelId !== config.modelId || input.commissionBps !== Number(config.commissionBps)
        || input.profile !== c.campaign.profile || input.chainId !== Number(c.env.CHAINID)
        || input.dexPool !== config.dexPool || input.feePips !== Number(config.fee)) throw Error('Evidence subject changed');
    requirePublicResult(json(safeFile(c.root, input.forgeReport)), 'parity', c.campaign.profile);
    for (const kind of ['transactions', 'stress']) {
        const review = json(safeFile(c.root, kind + '.json'));
        if (kind === 'transactions' && config.authorTerms && !review.automation) throw Error('Member keeper funding requires measured operating costs for this profile.');
        if (review.automation) requirePublicResult(json(safeFile(c.root, review.automation.directory + '/forge-execution.json')), 'execution', c.campaign.profile);
    }
    const currentReceipt = evidence().receiveEvidence(input, c.root);
    if (canonicalJson(currentReceipt) !== canonicalJson(json(safeFile(c.root, 'evidence-receipt.json')))) throw Error('Evidence receipt changed');
    const check = json(safeFile(c.root, 'model-check.json'));
    if (check.passed !== true || check.configurationHash !== instance.configurationHash
        || check.modelId !== config.modelId || check.chainId !== Number(c.env.CHAINID)) throw Error('Exact admitted model check is required before proposal export');
    const govRoot = path.resolve(FACTORY_ROOT, '../../governance/ARB');
    const abis = json(path.join(govRoot, 'abi.json'));
    const catalogue = new ethers.Interface(abis.PoolCatalogue);
    const governor = new ethers.Interface(abis.TechnicalGovernance);
    const model = json(safeFile(c.root, 'model.json'));
    const publication = { chainId: Number(c.env.CHAINID), to: manifest.contracts.catalogue.address,
        data: catalogue.encodeFunctionData('publishConfiguration', [instance.configuration]), value: '0' };
    const action = 11; // GovernanceTypes.Action.AuthorizeInstance; checked in tests against source.
    const payloadType = new ethers.Interface(abis.PoolCatalogue).getFunction('authorization').outputs[0].components[0];
    const payload = ethers.AbiCoder.defaultAbiCoder().encode([payloadType], [instance.request]);
    const files = ['freeze.json', 'pool-config.json', 'instance.json', 'evidence-input.json', 'evidence-receipt.json',
        'forge-parity.json', 'transactions.json', 'stress.json', 'model-check.json'];
    const result = { ...instance, schema: 'liquidhub.public-pool-proposal.v1', chainId: Number(c.env.CHAINID),
        profile: c.campaign.profile, modelId: model.modelId, configurationHash: instance.configurationHash,
        calibrationDigest: config.calibrationDigest, instance, publishConfiguration: publication,
        proposal: { action, payload }, files: Object.fromEntries(files.map(f => [f, rawDigest(safeFile(c.root, f))])),
        automaticApproval: false, networkDeployment: false,
        next: 'Publish configuration, submit the exact instance request through Governance. No preflight start before executed authorization and ETA.' };
    // Resolve ABI before exporting so a renamed proposal method cannot produce
    // an apparently complete but unusable dossier.
    const dossier = canonicalJson(result);
    const artifactDigest = ethers.sha256(ethers.toUtf8Bytes(dossier));
    const dossierFile = safeFile(c.root, 'dossier.json');
    fs.writeFileSync(dossierFile, dossier, { flag: 'wx', mode: 0o600 });
    result.artifactDigest = artifactDigest;
    // The portal's signed, author-bound dossier has its own hash. A raw file
    // SHA must never be presented as an already published governance dossier.
    if (dossierHash !== undefined) {
        result.proposal.args = [action, payload, dossierHash];
        result.proposal.to = manifest.contracts.governance.address;
        result.proposal.data = governor.encodeFunctionData('propose', result.proposal.args);
    }
    write(c.root, 'proposal.json', result);
    return { action: 'unsigned-proposal-ready', configurationHash: instance.configurationHash, networkDeployment: false };
}
async function checkModel(c, provider, { writeReport = true } = {}) {
    const { config, model, manifest, instance } = verifyFreeze(c);
    const abis = json(path.resolve(FACTORY_ROOT, '../../governance/ARB/abi.json'));
    const catalogue = new ethers.Contract(manifest.contracts.catalogue.address, abis.PoolCatalogue, provider);
    const [publication, admitted] = await catalogue.model(config.modelId);
    if (!admitted) throw Error('Model is not admitted');
    for (const component of new ethers.Interface(abis.PoolCatalogue).getFunction('model').outputs[0].components) {
        if (String(publication[component.name]).toLowerCase() !== String(model[component.name]).toLowerCase()) throw Error(`Received model differs on chain: ${component.name}`);
    }
    if (publication.factory.toLowerCase() !== manifest.contracts.factory.address.toLowerCase()
        || publication.validator.toLowerCase() !== manifest.contracts.validator.address.toLowerCase()) throw Error('Model targets differ from manifest');
    for (const key of ['factory', 'validator']) {
        const code = await provider.getCode(publication[key]);
        if (code === '0x' || ethers.keccak256(code) !== publication[key + 'CodeHash']) throw Error('Received model code mismatch');
    }
    const validator = new ethers.Contract(publication.validator, json(path.join(FACTORY_ROOT, 'abi.json')).UniswapV3SuiteValidator, provider);
    const bindings = await validator.chainBindings();
    for (const key of Object.keys(model.chainBindings)) if (String(bindings[key]).toLowerCase() !== String(model.chainBindings[key]).toLowerCase()) throw Error('Received chain bindings differ on chain');
    const factory = new ethers.Contract(publication.factory, [
        'function governance() view returns(address)', 'function founder() view returns(address)', 'function catalogue() view returns(address)',
    ], provider);
    if ((await factory.governance()).toLowerCase() !== bindings.governance.toLowerCase()
        || (await factory.founder()).toLowerCase() !== bindings.founder.toLowerCase()
        || (await factory.catalogue()).toLowerCase() !== manifest.contracts.catalogue.address.toLowerCase()
        || (await catalogue.governance()).toLowerCase() !== bindings.governance.toLowerCase()
        || manifest.contracts.governance.address.toLowerCase() !== bindings.governance.toLowerCase()) throw Error('Factory/catalogue/governance linkage mismatch');
    for (const [key, binding] of [['registry', 'registry'], ['depositorVoting', 'voting']]) {
        if (manifest.contracts[key] && manifest.contracts[key].address.toLowerCase() !== bindings[binding].toLowerCase()) throw Error('Manifest protocol binding mismatch');
    }
    await validator.validateConfiguration(instance.configuration, model.profile);
    const feedAbi = ['function underlyingFeed() view returns(address)'];
    for (let i = 0; i < 2; i++) {
        const wrapper = new ethers.Contract(config['feed' + i], feedAbi, provider);
        if ((await wrapper.underlyingFeed()).toLowerCase() !== c.env[`TOKEN${i}_ORACLE_RAW`].toLowerCase()) throw Error('Calibration USD feed differs from the admitted wrapper');
    }
    const blockNumber = await provider.getBlockNumber(), block = await provider.getBlock(blockNumber);
    const report = { schema: 'liquidhub.public-calibration-model-check.v1', passed: true,
        configurationHash: instance.configurationHash, modelId: config.modelId, chainId: Number(c.env.CHAINID),
        blockNumber, blockHash: block.hash, execution: 'read-only eth_call; no instance authorization or deployment',
        limitation: 'State, admission, market capacity and RPC/gas funding are rechecked after the vote before actual factory start.' };
    if (writeReport) write(c.root, 'model-check.json', report);
    return report;
}
async function exportReceivedModel(inputFile, directory, rpcFile) {
    const input = json(inputFile);
    if (!Number.isSafeInteger(input.chainId) || input.chainId < 1 || !ethers.isAddress(input.catalogue)
        || !ethers.isHexString(input.modelId, 32)) throw Error('Explicit chain, catalogue and model ID required');
    const { PublicArchiveProvider, readRpcSettings } = require('./public-rpc');
    const provider = new PublicArchiveProvider(readRpcSettings(rpcFile), input.chainId);
    try {
        const governanceAbi = json(path.resolve(FACTORY_ROOT, '../../governance/ARB/abi.json'));
        const abi = new ethers.Interface(governanceAbi.PoolCatalogue);
        const catalogue = new ethers.Contract(input.catalogue, abi, provider);
        const [received, admitted] = await catalogue.model(input.modelId);
        if (!admitted) throw Error('Model is not admitted');
        const model = Object.fromEntries(abi.getFunction('model').outputs[0].components.map(c =>
            [c.name, typeof received[c.name] === 'bigint' ? Number(received[c.name]) : received[c.name]]));
        const validatorAbi = new ethers.Interface(json(path.join(FACTORY_ROOT, 'abi.json')).UniswapV3SuiteValidator);
        const validator = new ethers.Contract(model.validator, validatorAbi, provider);
        const bindings = await validator.chainBindings();
        model.chainBindings = Object.fromEntries(validatorAbi.getFunction('chainBindings').outputs[0].components.map(c => [c.name, bindings[c.name]]));
        if (model.chainId !== input.chainId) throw Error('Received model chain differs');
        for (const key of ['factory', 'validator']) if (ethers.keccak256(await provider.getCode(model[key])) !== model[key + 'CodeHash']) throw Error('Received model code mismatch');
        const observedBlock = await provider.getBlock(await provider.getBlockNumber());
        model.observation = { blockNumber: observedBlock.number, blockHash: observedBlock.hash };
        const root = path.resolve(directory); fs.mkdirSync(root, { recursive: true, mode: 0o700 });
        const contracts = { catalogue: { name: 'PoolCatalogue', address: input.catalogue },
            factory: { name: 'ApprovedPoolFactory', address: model.factory },
            validator: { name: 'UniswapV3SuiteValidator', address: model.validator },
            governance: { name: 'TechnicalGovernance', address: bindings.governance },
            registry: { name: 'LiquidHubVaultRegistry', address: bindings.registry },
            depositorVoting: { name: 'DepositorVoting', address: bindings.voting } };
        write(root, 'model.json', model);
        write(root, 'manifest.json', { schemaVersion: 1, chainId: input.chainId, contracts });
        return { action: 'admitted-model-read-from-chain', directory: root, ...provider.stats(), networkDeployment: false };
    } finally { provider.destroy(); }
}
function forkReadConfig(project, campaign, { testDirectory = 'test', writeDirectory } = {}) {
    const original = fs.readFileSync(path.join(project, 'foundry.toml'), 'utf8');
    if (!/^fs_permissions\s*=.*$/m.test(original)) throw Error('Missing project filesystem policy');
    if (writeDirectory && (path.relative(campaign, writeDirectory).startsWith('..') || path.resolve(writeDirectory) === path.resolve(campaign))) throw Error('Execution writes must use a dedicated campaign subdirectory');
    const permission = `fs_permissions = [{ access = "read", path = ${JSON.stringify(project)} }, { access = "read", path = ${JSON.stringify(campaign)} }${writeDirectory ? `, { access = "read-write", path = ${JSON.stringify(writeDirectory)} }` : ''}]`;
    // Forge 1.8.x requires this exact basename even with --config-path.
    const directory = fs.mkdtempSync(path.join(project, '.public-calibration-'));
    const file = path.join(directory, 'foundry.toml');
    // --config-path also changes Forge's path anchor in 1.8.x. Resolve path
    // settings explicitly while preserving compiler/optimizer/EVM settings.
    let content = original.replace(/^fs_permissions\s*=.*$/m, permission);
    content = content.replace(/^(src|test|script|out|cache_path)\s*=\s*"([^"]+)"/gm,
        (_, key, value) => `${key} = ${JSON.stringify(path.resolve(project, key === 'test' ? testDirectory : value))}`);
    if (!/^test\s*=/m.test(content)) content = content.replace('[profile.default]', `[profile.default]\ntest = ${JSON.stringify(path.join(project, testDirectory))}`);
    if (!/^cache_path\s*=/m.test(content)) content = content.replace('[profile.default]', `[profile.default]\ncache_path = ${JSON.stringify(path.join(project, 'cache'))}`);
    content = content.replace(/^(libs|allow_paths|remappings|ignored_warnings_from)\s*=\s*(\[[\s\S]*?\])/gm, (_, key, array) => {
        const values = JSON.parse(array.replace(/,\s*\]/g, ']'));
        return `${key} = ${JSON.stringify(values.map(value => {
            if (key !== 'remappings') return path.resolve(project, value);
            const split = value.indexOf('=');
            return value.slice(0, split + 1) + path.resolve(project, value.slice(split + 1)) + (value.endsWith('/') ? '/' : '');
        }))}`;
    });
    fs.writeFileSync(file, content, { flag: 'wx', mode: 0o600 });
    return { file, close: () => { fs.unlinkSync(file); fs.rmdirSync(directory); } };
}
async function main(argv = process.argv.slice(2), deps = {}) {
    const command = argv[0];
    const opts = {};
    for (let i = 1; i < argv.length; i += 2) {
        const key = argv[i];
        if (!['--input', '--work', '--rpc-file', '--window', '--dossier-hash', '--commission-bps'].includes(key) || !argv[i + 1]
            || Object.hasOwn(opts, key.slice(2))) throw Error('Unknown, duplicated or missing public calibration option');
        opts[key.slice(2)] = argv[i + 1];
    }
    if (opts['commission-bps'] !== undefined && command !== 'init') throw Error('Choose the pool commission at campaign initialization');
    if (!command || command === 'help') return { commands: ['model --input model-target.json --work received-model --rpc-file operator-rpc.json',
        'init --input inputs.json --work new-directory [--commission-bps 1000..2000]',
        'collect --work campaign --window 1..4 --rpc-file operator-rpc.json',
        'optimize --work campaign', 'validate --work campaign', 'freeze --work campaign',
        'fork --work campaign --rpc-file operator-rpc.json', 'native --work campaign --rpc-file operator-rpc.json',
        'check-model --work campaign --rpc-file operator-rpc.json',
        'prepare-rehearsal --work campaign', 'export-rehearsal --work campaign',
        'execution --work campaign --rpc-file operator-rpc.json',
        'package --work campaign',
        'evidence --work campaign', 'bundle --work campaign', 'verify --work campaign'] };
    if (command === 'init') return initialize(opts.input, opts.work, opts['commission-bps']);
    if (command === 'model') return exportReceivedModel(opts.input, opts.work, opts['rpc-file']);
    const c = loadCampaign(opts.work), root = c.root;
    if (command === 'prepare-rehearsal') return require('./public-rehearsal').prepare(c);
    if (command === 'export-rehearsal') return require('./public-rehearsal').exportDossier(c);
    if (command === 'execution') return await require('./public-execution').execute(c, opts['rpc-file'], deps);
    if (command === 'package') return require('./public-dossier').packageDossier(c, deps);
    const run = (file, args) => runTool(file, args, root, opts['rpc-file'] && path.resolve(opts['rpc-file']), deps.runner);
    const dn = c.campaign.profile === 'DN';
    const developments = [1, 2, 3].map(i => `development-${i}.json`).join(',');
    if (command === 'collect') {
        const i = Number(opts.window);
        if (!Number.isInteger(i) || i < 1 || i > 4) throw Error('Window must be 1..4');
        run('collect-history.js', ['--pool', c.profile.poolName, '--from', c.campaign.windows[i - 1].from,
            '--to', c.campaign.windows[i - 1].to, '--concurrency', '2', '--allow-large', '--output', i === 4 ? 'holdout.json' : `development-${i}.json`]);
    } else if (command === 'optimize') {
        if (fs.existsSync(safeFile(root, 'freeze.json'))) throw Error('Campaign already frozen');
        run(dn ? 'optimize-dn-development.js' : 'optimize-development-history.js', ['--developments', developments,
            '--workers', String(c.campaign.workers), ...(dn ? ['--dn-context', 'dn-context.json'] : []), '--output', 'optimization.json']);
    } else if (command === 'validate') {
        run(dn ? 'validate-dn-holdout.js' : 'validate-development-holdout.js', ['--optimization', 'optimization.json',
            '--holdout', 'holdout.json', ...(dn ? ['--dn-context', 'dn-context.json'] : []), '--output', 'holdout-validation.json']);
        run(dn ? 'validate-dn-execution-sensitivity.js' : 'validate-execution-sensitivity.js', ['--optimization', 'optimization.json',
            '--datasets', developments + ',holdout.json', ...(dn ? ['--dn-context', 'dn-context.json'] : []), '--output', 'sensitivity.json']);
        run('generate-fork-parity.js', ['--dataset', 'holdout.json', '--approved-validation', 'holdout-validation.json',
            '--cases', '500', ...(dn ? ['--dn-context', 'dn-context.json'] : []), '--output', 'fork-fixture.json']);
        if (!dn) {
            // Preserve the actual accepted holdout metrics, with provenance.
            // They were calculated by analyzeVariant by the holdout validator.
            const h = evidence().verifiedReport(safeFile(root, 'holdout-validation.json'));
            const d = require('./io').readVerifiedDataset(safeFile(root, 'holdout.json')).payload;
            if (h.configurationApproved !== true) throw Error('Holdout rejected');
            write(root, 'economics.json', signReport({ schema: 'liquidhub.range-strategy-historical-economics.v2',
                dataset: { profile: c.env.STRATEGY_PROFILE, observationsSha256: d.integrity.observationsSha256 },
                methodology: { exactEconomicEvidence: false, source: 'Accepted frozen holdout analyzeVariant metrics; no second retuned replay' },
                variants: { hybrid: h.selected.holdoutMetrics } }));
        }
    } else if (command === 'freeze') return freeze(c);
    else if (command === 'check-model') {
        const { PublicArchiveProvider, readRpcSettings } = require('./public-rpc');
        const provider = new PublicArchiveProvider(readRpcSettings(opts['rpc-file']), c.env.CHAINID);
        try { return await checkModel(c, provider); } finally { provider.destroy(); }
    } else if (command === 'fork' || command === 'native') {
        verifyFreeze(c);
        const { PublicArchiveProvider, readRpcSettings } = require('./public-rpc');
        const provider = new PublicArchiveProvider(readRpcSettings(opts['rpc-file']), c.env.CHAINID);
        const { readOnlyProxy } = require('../../pools/factory/ARB/scripts/rpc-preflight');
        let proxy, readConfig;
        try {
            proxy = await readOnlyProxy({ label: 'calibration', request: async (method, params) => ({
                chainId: BigInt(c.env.CHAINID), result: await provider.request(method, params) }) }, c.env.CHAINID);
            const native = command === 'native';
            const pool = dn ? 'UNI-ARB-WETH-USDC-DN' : 'UNI-ARB-WETH-USDC';
            const project = native ? FACTORY_ROOT : path.resolve(FACTORY_ROOT, '../..', pool);
            readConfig = forkReadConfig(project, root, { testDirectory: native ? 'calibration' : 'test' });
            const args = require('../../pools/factory/ARB/scripts/foundry-command').testArguments(readConfig.file, ['--match-contract',
                native ? '^PublicCalibrationCandidateTest$' : '^RangeStrategyForkParityTest$',
                ...(native ? [] : ['--match-test', '^testHistoricalForkParity\\(\\)$']), '--no-storage-caching', '--json']);
            const checked = json(safeFile(root, 'model-check.json'));
            if (checked.configurationHash !== json(safeFile(root, 'instance.json')).configurationHash || checked.passed !== true) throw Error('Exact model check required before native tests');
            const plan = json(safeFile(root, 'operational-plan.json'));
            if (native && (await provider.getBlock(plan.forkBlock)).hash !== plan.forkBlockHash) throw Error('Frozen native fork block hash changed');
            const env = { ...childEnvironment(path.join(root, 'profile.json')), RPC_URL: proxy.url,
                AUDIT_FORK_RPC: proxy.url, PUBLIC_CALIBRATION_INSTANCE: path.join(root, 'instance.json'),
                CALIBRATION_PROFILE: String(PROFILE[c.campaign.profile]), CALIBRATION_FORK_BLOCK: String(plan.forkBlock),
                LIQUIDHUB_FULL_TESTS: 'true', RANGE_STRATEGY_FORK_FIXTURE: path.join(root, 'fork-fixture.json') };
            const output = safeFile(root, native ? 'forge-candidate.json' : 'forge-parity.json');
            await runPublicForge({ args, cwd: project, env, output, kind: native ? 'candidate' : 'parity', profile: c.campaign.profile });
            return { action: native ? 'native-candidate-smoke-passed' : 'native-parity-passed', ...provider.stats(), networkDeployment: false };
        } finally { if (readConfig) readConfig.close(); if (proxy) await proxy.close(); provider.destroy(); }
    } else if (command === 'evidence') return receive(c);
    else if (command === 'bundle') return bundle(c, { dossierHash: opts['dossier-hash'] });
    else if (command === 'verify') { verifyFreeze(c); return { verified: true, networkDeployment: false }; }
    else throw Error('Unknown public calibration command');
    return { action: command, networkDeployment: false };
}
module.exports = { main, initialize, loadCampaign, packStrategy, freeze, verifyFreeze, receive, bundle, checkModel, exportReceivedModel,
    safeFile, sourceDigest, childEnvironment, runTool, economicHash, assertIdentity, forkReadConfig, STRATEGY_FIELDS, CORE_FILES, signReport };

if (require.main === module) main().then(result => process.stdout.write(JSON.stringify(result, null, 2) + '\n')).catch(error => {
    // Research errors can include operator filenames, but never dump RPC URLs,
    // request bodies, process environments or child exception objects.
    process.stderr.write(`Public calibration failed: ${String(error.message).replace(/https?:\/\/\S+/g, '[redacted-rpc]')}\n`);
    process.exitCode = 1;
});

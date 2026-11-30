'use strict';
// Fixed-preset functional rehearsal, deliberately distinct from economic
// admission. It cannot produce an admission receipt or a vote-ready dossier.
const fs = require('node:fs'), path = require('node:path');
const { ethers } = require('ethers');
const io = require('./io');
const rawHash = f => require('node:crypto').createHash('sha256').update(fs.readFileSync(f)).digest('hex');
function write(c, name, value) { fs.writeFileSync(require('./public-calibration').safeFile(c.root, name), JSON.stringify(value, null, 2) + '\n', { flag: 'wx', mode: 0o600 }); }
function prepare(c) {
    const api = require('./public-calibration'), get = name => JSON.parse(fs.readFileSync(api.safeFile(c.root, name)));
    const dataset = io.readVerifiedDataset(api.safeFile(c.root, 'holdout.json')).payload;
    const strategy = { ...io.parseStrategyConfig(c.env), tickSpacing: dataset.strategyConfig.tickSpacing };
    const config = get('base-config.json'), model = get('model.json'), manifest = get('manifest.json'), plan = get('operational-plan.json');
    api.assertIdentity(c, config, model, manifest);
    if (!Number.isSafeInteger(plan.forkBlock) || plan.forkBlock < 1 || !ethers.isHexString(plan.forkBlockHash, 32)) throw Error('A frozen native fork anchor is required');
    const strategyBytes = api.packStrategy(strategy, c.campaign.profile);
    if (config.strategyConfig !== strategyBytes) throw Error('Rehearsal must retain the exact preset, without calibration or retuning');
    if (api.economicHash(model.chainId, model.chainBindings, config) !== model.economicHash) throw Error('Protected model economics changed');
    const { applyPoolEnvironmentConfiguration, buildFixture } = require('./generate-fork-parity');
    const applied = applyPoolEnvironmentConfiguration(dataset, c.profile.poolName, c.env);
    const context = c.campaign.profile === 'DN' ? { ...get('dn-context.json'), ...applied.dnContextOverrides } : null;
    const fixture = buildFixture(applied.dataset, 12, context);
    fixture.provenance = { ...applied.provenance, modelSha256: io.sha256(fs.readFileSync(path.join(__dirname, 'model.js'), 'utf8')),
        strategyConfigSha256: io.sha256(fixture.strategyConfig), purpose: 'functional-rehearsal', configurationApproved: false };
    fixture.integrity = { payloadSha256: io.sha256(fixture) };
    write(c, 'fork-fixture.json', fixture);
    const names = ['campaign.json', 'profile.json', 'base-config.json', 'model.json', 'manifest.json', 'template.json',
        'installer.json', 'operational-plan.json', 'development-1.json', 'development-2.json', 'development-3.json',
        'holdout.json', 'fork-fixture.json', ...(context ? ['dn-context.json'] : [])];
    const frozen = { schema: 'liquidhub.public-calibration-freeze.v1', purpose: 'functional-rehearsal',
        admissionReady: false, calibrationSearchPerformed: false, strategyConfig: strategy,
        files: Object.fromEntries(names.map(n => [n, rawHash(api.safeFile(c.root, n))])), toolingDigest: api.sourceDigest(),
        contractFingerprint: model.technicalFingerprint,
        poolConfiguration: { ...config, calibrationDigest: ethers.ZeroHash, operationalEvidenceDigest: ethers.ZeroHash } };
    config.calibrationDigest = '0x' + io.sha256(frozen);
    config.operationalEvidenceDigest = '0x' + io.sha256(plan);
    const factory = require('../../pools/factory/ARB/contract_commands');
    const installer = get('installer.json'), abis = require('../../pools/factory/ARB/abi.json');
    const instance = factory.withTemplate(factory.prepareInstance(config, model, manifest.contracts.factory.address,
        manifest.contracts.validator.address, installer.bytecode?.object || installer.creationCode, abis), get('template.json'), model);
    write(c, 'freeze.json', frozen); write(c, 'pool-config.json', config); write(c, 'instance.json', instance);
    return { action: 'functional-preset-frozen', configurationHash: instance.configurationHash, admissionReady: false, calibrationSearchPerformed: false, networkDeployment: false };
}
function exportDossier(c) {
    const api = require('./public-calibration'), { f, instance } = api.verifyFreeze(c);
    if (f.purpose !== 'functional-rehearsal') throw Error('Use bundle for an economic-admission campaign');
    const get = n => JSON.parse(fs.readFileSync(api.safeFile(c.root, n)));
    const check = get('model-check.json');
    if (!check.passed || check.configurationHash !== instance.configurationHash) throw Error('Exact model check required');
    const { requirePublicResult } = require('./public-forge-report');
    requirePublicResult(get('forge-parity.json'), 'parity', c.campaign.profile);
    const tests = requirePublicResult(get('forge-candidate.json'), 'candidate', c.campaign.profile);
    const files = ['freeze.json', 'pool-config.json', 'instance.json', 'model-check.json', 'fork-fixture.json', 'forge-parity.json', 'forge-candidate.json'];
    const dossier = { schema: 'liquidhub.public-calibration-functional-dossier.v1', purpose: 'functional-rehearsal',
        admissionReady: false, calibrationSearchPerformed: false, networkDeployment: false, profile: c.campaign.profile,
        configurationHash: instance.configurationHash, instance, fixedSettings: f.strategyConfig,
        files: Object.fromEntries(files.map(n => [n, rawHash(api.safeFile(c.root, n))])),
        verified: { modelAndBindings: true, historicalParityCases: get('fork-fixture.json').source.cases, nativeTests: tests.length },
        limitations: ['Existing histories and fixed presets are reused; this is not a fresh untouched economic holdout.',
            'The local Catalogue and admitted models are fork fixtures, not public network deployments.',
            'No parameter optimization, complete sensitivity matrix, economic admission or live governance action is claimed.'] };
    write(c, 'rehearsal-dossier.json', dossier);
    return { action: 'functional-dossier-exported', configurationHash: instance.configurationHash, admissionReady: false, nativeTests: tests.length, networkDeployment: false };
}
module.exports = { prepare, exportDossier };

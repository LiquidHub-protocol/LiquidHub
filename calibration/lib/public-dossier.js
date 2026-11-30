'use strict';
// Portable public delivery archive. No RPC, signing key, DB or company service.
const fs = require('node:fs'), path = require('node:path'), crypto = require('node:crypto');
const { spawnSync } = require('node:child_process');
const { ethers } = require('ethers');
const { requirePublicResult } = require('./public-forge-report');
const { canonicalJson } = require('./io');
const hash = f => crypto.createHash('sha256').update(fs.readFileSync(f)).digest('hex');
function packageDossier(c, { run = spawnSync } = {}) {
    const api = require('./public-calibration'), { f, instance } = api.verifyFreeze(c);
    if (f.purpose === 'functional-rehearsal') throw Error('A functional rehearsal cannot be packaged as a vote-ready dossier');
    const read = name => JSON.parse(fs.readFileSync(api.safeFile(c.root, name), 'utf8'));
    const receiver = fs.existsSync(path.join(__dirname, 'factory-evidence.cjs')) ? require('./factory-evidence.cjs') : require('../governance/factory-evidence.cjs');
    const input = read('evidence-input.json');
    requirePublicResult(read(input.forgeReport), 'parity', c.campaign.profile);
    const receipt = receiver.receiveEvidence(input, c.root);
    if (!receipt.admissionReady || canonicalJson(receipt) !== canonicalJson(read('evidence-receipt.json'))) throw Error('Original full evidence must still be received before delivery');
    const proposal = read('proposal.json');
    if (proposal.configurationHash !== instance.configurationHash || proposal.artifactDigest !== '0x' + hash(api.safeFile(c.root, 'dossier.json'))) throw Error('Ready proposal or calibration dossier changed');
    for (const [name, digest] of Object.entries(proposal.files || {})) if (hash(api.safeFile(c.root, name)) !== digest) throw Error('Proposal evidence changed before packaging');
    const names = new Set([...Object.keys(f.files), ...Object.keys(proposal.files), 'freeze.json', 'pool-config.json', 'instance.json', 'dossier.json', 'proposal.json']);
    for (const kind of ['transactions', 'stress']) {
        const report = read(kind + '.json');
        for (const file of report.files) names.add(file.path);
    }
    const entries = []; let bytes = 0;
    for (const name of [...names].sort()) {
        if (/(^|\/)(?:\.env|operator(?:[.-]|$)|rpc[-_.]|credentials|secrets)/i.test(name)) throw Error('Operator settings cannot enter a public dossier archive');
        const file = api.safeFile(c.root, name), stat = fs.lstatSync(file);
        if (!stat.isFile() || stat.isSymbolicLink() || stat.size < 1 || stat.size > 32 * 1024 * 1024) throw Error('Invalid bounded public dossier artifact');
        const report = { 'forge-execution.json': 'execution', 'forge-candidate.json': 'candidate', 'forge-parity.json': 'parity' }[path.basename(name)];
        if (report) requirePublicResult(read(name), report, c.campaign.profile);
        bytes += stat.size; if (bytes > 512 * 1024 * 1024 || entries.length >= 160) throw Error('Public dossier exceeds its bounded delivery size');
        entries.push({ path: name, bytes: stat.size, sha256: hash(file) });
    }
    for (let i = 1; i <= 32; ++i) {
        const relative = 'delivery-' + String(i).padStart(3, '0'), directory = api.safeFile(c.root, relative);
        if (fs.existsSync(directory)) {
            const previous = path.join(directory, 'receipt.json');
            if (fs.existsSync(previous)) {
                const r = read(relative + '/receipt.json');
                const index = read(relative + '/INDEX.json');
                if (r.configurationHash !== instance.configurationHash || canonicalJson(index.files) !== canonicalJson(entries)
                    || hash(api.safeFile(c.root, relative + '/dossier.tar.gz')) !== r.archiveSha256) throw Error('Previous public delivery changed');
                return r;
            }
            continue;
        }
        fs.mkdirSync(directory, { mode: 0o700 });
        const index = { schema: 'liquidhub.public-pool-dossier-index.v1', configurationHash: instance.configurationHash,
            toolingDigest: f.toolingDigest, files: entries, unsigned: true, networkDeployment: false,
            note: 'Complete candidate evidence for collective review. Document reception is not governance approval or a deployment.' };
        fs.writeFileSync(path.join(directory, 'INDEX.json'), JSON.stringify(index, null, 2) + '\n', { flag: 'wx', mode: 0o600 });
        // macOS BSD tar and Debian GNU tar both support these basic options.
        // Explicit -- and curated relative files prevent option/path injection.
        const archive = path.join(directory, 'dossier.tar.gz');
        const result = run('tar', ['-czf', archive, '-C', c.root, '--', ...entries.map(e => e.path), relative + '/INDEX.json'],
            { env: Object.fromEntries(Object.entries({ PATH: process.env.PATH, SYSTEMROOT: process.env.SYSTEMROOT, TMPDIR: process.env.TMPDIR }).filter(([, v]) => v !== undefined)), encoding: 'utf8', maxBuffer: 1024 * 1024, timeout: 120000 });
        if (result.error || result.status !== 0 || !fs.existsSync(archive)) throw Error('Public dossier packaging failed; install tar or retry the retained campaign');
        const r = { schema: 'liquidhub.public-pool-dossier-delivery.v1', configurationHash: instance.configurationHash,
            archive: relative + '/dossier.tar.gz', archiveSha256: hash(archive), archiveBytes: fs.statSync(archive).size,
            files: entries.length + 1, admissionReady: true, automaticApproval: false, unsigned: true, networkDeployment: false };
        fs.writeFileSync(path.join(directory, 'receipt.json'), JSON.stringify(r, null, 2) + '\n', { flag: 'wx', mode: 0o600 });
        return r;
    }
    throw Error('Archive incomplete deliveries before starting another bounded packaging attempt');
}
module.exports = { packageDossier };

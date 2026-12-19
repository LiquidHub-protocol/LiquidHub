'use strict';

const fs = require('node:fs');
const { ethers, readAuthorTerms } = require('../contract_commands');
const { safePublicUrl, reportPublicUrls } = require('../../../governance/ARB/scripts/public-pool-rpcs.cjs');
const { keys, readProfile, qualifyServiceRpcs, rpc } = require('./pool-service-rpcs.cjs');

async function qualifyDossier(prepared, publicUrls, options = {}) {
  const request = options.request || rpc;
  const abis = options.abis || require('../abi.json');
  const configurationHash = ethers.keccak256(prepared.configuration);
  const chainId = Number(prepared.request.chainId);
  if (configurationHash !== prepared.request.configurationHash || !Number.isSafeInteger(chainId) || chainId < 1) {
    throw Error('Invalid pool dossier');
  }
  const tuple = new ethers.Interface(abis.UniswapV3SuiteValidator).getFunction('economicHash').inputs[0];
  const [config] = ethers.AbiCoder.defaultAbiCoder().decode([tuple], prepared.configuration);
  if (config.instanceId !== prepared.request.instanceId || !ethers.isAddress(prepared.factory)) throw Error('Dossier binding mismatch');
  const author = readAuthorTerms(prepared.configuration);
  const profile = (options.readProfile || readProfile)(chainId, author ? config.instanceId : null);
  if (!profile) throw Error('Missing private pool service RPC profile');
  if (!Array.isArray(publicUrls) || publicUrls.length !== 3) throw Error('Exactly three public RPCs are required');
  const urls = publicUrls.map(safePublicUrl);
  if (keys.some((key,i) => safePublicUrl(profile[key + '_PUBLIC']) !== urls[i])) throw Error('Public dossier and protected pool configuration differ');
  const hostname = url => new URL(url).hostname.replace(/^www\./, '');
  if (new Set(urls.map(hostname)).size !== 3 || keys.some(k => urls.includes(new URL(profile[k]).href.replace(/\/$/, '')))) {
    throw Error('Distinct public hosts and separate endpoints for each tier are required');
  }
  const heads = await Promise.all(urls.map(async url => {
    const [chain, head] = await Promise.all([request(url, 'eth_chainId', []), request(url, 'eth_blockNumber', [])]);
    if (BigInt(chain) !== BigInt(chainId)) throw Error('Wrong public RPC chain');
    return Number(BigInt(head));
  }));
  const block = options.block ?? Math.min(...heads) - 2;
  if (!Number.isSafeInteger(block) || block < 1 || heads.some(h => !Number.isSafeInteger(h) || h < block)) throw Error('Missing common block');
  const tag = '0x' + block.toString(16);
  const headers = await Promise.all(urls.map(url => request(url, 'eth_getBlockByNumber', [tag, false])));
  const hash = headers[0]?.hash;
  if (!ethers.isHexString(hash, 32) || (options.blockHash && options.blockHash !== hash) ||
      headers.some(h => h?.hash !== hash || BigInt(h.number) !== BigInt(block))) throw Error('Public RPCs disagree on reference block');
  // Exercise an actual token read on all public endpoints, at the same state as the private tier.
  const call = {to:config.token0, data:'0x70a08231' + prepared.factory.slice(2).toLowerCase().padStart(64,'0')};
  const balances = await Promise.all(urls.map(url => request(url, 'eth_call', [call, tag])));
  if (!ethers.isHexString(balances[0], 32) || !balances.every(b => b.toLowerCase() === balances[0].toLowerCase())) throw Error('Public token reads disagree');
  const checks = await qualifyServiceRpcs(profile, chainId, block, hash, config.token0, prepared.factory, request, balances[0]);
  const measurement = { schema:'liquidhub.pool-rpc-coverage.v1', chainId, factory:prepared.factory, instanceId:config.instanceId,
    configurationHash, publicRpcUrls:urls, block, blockHash:hash, privateSources:checks.providers, traceSources:checks.traceSources };
  // The vote pins the original report. Renewal probes the endpoints at a new block
  // while keeping the same signed report and the same public endpoint list.
  const pinned = prepared.request.rpcReportDigest;
  const renewing = Boolean(author && pinned && pinned !== ethers.ZeroHash);
  const report = renewing ? prepared.rpcCoverage : measurement;
  if (!report || (renewing && (
      prepared.rpcCoverageDigest !== pinned || report.schema !== measurement.schema ||
      report.configurationHash !== configurationHash || report.chainId !== chainId ||
      report.factory !== prepared.factory || report.instanceId !== config.instanceId ||
      JSON.stringify(report.publicRpcUrls) !== JSON.stringify(urls) || report.privateSources !== 3 ||
      ![2,3].includes(report.traceSources)))) throw Error('Voted RPC report does not match the dossier');
  reportPublicUrls(report,measurement);
  const reportDigest = ethers.keccak256(ethers.toUtf8Bytes(JSON.stringify(report)));
  if (renewing && reportDigest !== pinned) throw Error('Voted RPC report digest mismatch');
  const keeperAttestation = author && {chainId, from:author.keeper, to:prepared.factory, value:'0',
    data:new ethers.Interface(abis.ApprovedPoolFactory).encodeFunctionData('attestKeeper',[prepared.configuration,ethers.toUtf8Bytes(JSON.stringify(report)),measurement.traceSources])};
  return {report, reportDigest, ...(renewing ? {currentMeasurement:measurement} : {}), ...(keeperAttestation ? {keeperAttestation} : {})};
}

function qualifiedDossier(dossier, result) {
  return {...dossier, request:{...dossier.request,rpcReportDigest:result.keeperAttestation ? result.reportDigest : ethers.ZeroHash},
    rpcCoverage:result.report, rpcCoverageDigest:result.reportDigest,
    ...(result.keeperAttestation ? {keeperAttestation:result.keeperAttestation} : {})};
}

if (require.main === module) (async () => {
  const [proposal, publicFile, output, qualifiedProposal, ...extra] = process.argv.slice(2);
  if (!output || extra.length) throw Error('Usage: qualify-pool-rpcs.cjs proposal.json public-rpcs.json new-report.json [new-qualified-proposal.json]');
  const load = file => JSON.parse(fs.readFileSync(file, 'utf8'));
  const dossier = load(proposal);
  const result = await qualifyDossier(dossier, load(publicFile));
  fs.writeFileSync(output, JSON.stringify(result, null, 2) + '\n', {flag:'wx',mode:0o600});
  if (qualifiedProposal) fs.writeFileSync(qualifiedProposal, JSON.stringify(qualifiedDossier(dossier,result),null,2)+'\n',{flag:'wx',mode:0o600});
})().catch(() => { console.error('RPC qualification failed. Check the dossier, private profile, public URLs and provider capabilities.'); process.exitCode = 1; });

module.exports = {qualifyDossier,qualifiedDossier};

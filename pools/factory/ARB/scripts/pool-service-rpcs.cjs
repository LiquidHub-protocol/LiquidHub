'use strict';

const fs = require('node:fs');
const path = require('node:path');
const {safePublicUrl} = require('../../../governance/ARB/scripts/public-pool-rpcs.cjs');
const keys = ['RPC_URL', 'RPC_BACKUP_1', 'RPC_BACKUP_2'];
const instancePattern = /^0x[0-9a-f]{64}$/i;
const providerRules = [
  ['alchemy', /^(?:[a-z0-9-]+\.)*g\.alchemy\.com$/],
  ['ankr', /^rpc\.ankr\.com$/],
  ['drpc', /^(?:[a-z0-9-]+\.)+drpc\.(?:org|live)$/],
  ['infura', /^(?:[a-z0-9-]+\.)*infura\.io$/],
  ['publicnode', /^(?:[a-z0-9-]+\.)+publicnode\.com$/],
];

// Private host provisioning is the trust boundary. A public manifest must never
// select a URL for a server that reads a depositor's balances.
function validateProfile(profile, chainId, instanceId) {
  if (!Number.isSafeInteger(chainId) || chainId < 1 || profile.chainId !== chainId ||
      profile.instanceId !== instanceId || (instanceId !== null && !instancePattern.test(instanceId))) {
    throw Error('Pool service RPC profile identity mismatch');
  }
  const sources = new Set();
  for (const key of keys) {
    let url;
    try { url = new URL(profile[key]); } catch { throw Error('Invalid pool service RPC'); }
    const known = providerRules.find(([, host]) => host.test(url.hostname));
    // Additional vendors are registered on the read host, outside pool dossiers.
    // An exact hostname can identify a self-hosted node or another EVM provider.
    const extra = JSON.parse(process.env.LIQUIDHUB_RPC_PROVIDER_HOSTS || '{}');
    const custom = Object.hasOwn(extra, url.hostname) && extra[url.hostname];
    const validCustomHost = /^(?:[a-z0-9-]+\.)+[a-z]{2,}$/.test(url.hostname) &&
      !/(^|\.)(?:local|localhost|internal|test|invalid)$/.test(url.hostname);
    const vendor = known ? known[0] : validCustomHost &&
      typeof custom === 'string' && /^[a-z0-9-]{1,60}$/.test(custom) && custom;
    if (url.protocol !== 'https:' || url.username || url.password || url.port || url.hash || !vendor || sources.has(vendor)) {
      throw Error('Three independent RPC providers on trusted HTTPS hosts are required');
    }
    sources.add(vendor);
  }
  const publicUrls = keys.map(key => safePublicUrl(profile[key + '_PUBLIC']));
  const privateUrls = keys.map(key => new URL(profile[key]).href.replace(/\/$/, ''));
  if (new Set(publicUrls.map(url => new URL(url).hostname.replace(/^www\./, ''))).size !== 3 ||
      publicUrls.some(url => privateUrls.includes(url))) throw Error('Three distinct public endpoints separate from the critical tier are required');
  return Object.fromEntries(keys.flatMap((key, index) => [[key,profile[key]],[key + '_PUBLIC',publicUrls[index]]]));
}

function readProfile(chainId, instanceId, directory = process.env.LIQUIDHUB_POOL_RPC_DIR || '/etc/liquidhub/pool-rpc') {
  if (!Number.isSafeInteger(chainId) || chainId < 1 || (instanceId !== null && !instancePattern.test(instanceId)) || !path.isAbsolute(directory)) {
    throw Error('Invalid pool RPC binding');
  }
  const scopes = instanceId === null ? [null] : [instanceId.toLowerCase()];
  for (const scope of scopes) {
    const file = path.join(/* turbopackIgnore: true */ directory, scope ? chainId + '-' + scope + '.json' : chainId + '.json');
    let fd;
    try {
      fd = fs.openSync(/* turbopackIgnore: true */ file, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
    } catch (error) {
      if (error.code === 'ENOENT') continue;
      throw Error('Pool RPC profile could not be opened');
    }
    try {
      const stat = fs.fstatSync(fd);
      if (!stat.isFile() || (stat.mode & 0o037) !== 0 || stat.size > 16384) throw Error();
      const profile = JSON.parse(fs.readFileSync(fd, 'utf8'));
      return validateProfile(profile, chainId, scope);
    } catch {
      // Parsing errors may include fragments of credentials.
      throw Error('Invalid or unprotected pool RPC profile');
    } finally { fs.closeSync(fd); }
  }
  return null;
}

async function rpc(url, method, params) {
  const response = await fetch(url, {method: 'POST', redirect: 'error', signal: AbortSignal.timeout(10000),
    headers: {'content-type': 'application/json'}, body: JSON.stringify({jsonrpc:'2.0', id:1, method, params})});
  if (!response.ok) throw Error('RPC unavailable');
  const chunks = [];
  let size = 0;
  for await (const chunk of response.body) {
    size += chunk.length;
    if (size > 1024 * 1024) throw Error('Oversized RPC response');
    chunks.push(chunk);
  }
  const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
  if (body.id !== 1 || body.jsonrpc !== '2.0' || body.error || body.result == null) throw Error('RPC method unavailable');
  return body.result;
}

async function qualifyServiceRpcs(settings, chainId, block, hash, token, account, request = rpc, expectedBalance) {
  if (!settings) throw Error('Private pool RPC profile required for installation');
  const tag = '0x' + block.toString(16);
  const call = {to: token, data: '0x70a08231' + account.slice(2).padStart(64, '0')};
  const results = await Promise.allSettled(keys.map(async key => {
    const ask = (method, params) => request(settings[key], method, params);
    const [chain, header, balance, logs] = await Promise.all([ask('eth_chainId', []), ask('eth_getBlockByNumber', [tag, false]),
      ask('eth_call', [call, tag]), ask('eth_getLogs', [{address:token,fromBlock:tag,toBlock:tag}])]);
    if (BigInt(chain) !== BigInt(chainId) || header?.hash !== hash || BigInt(header.number) !== BigInt(block) ||
        !/^0x[\da-f]{64}$/i.test(balance) || (!Array.isArray(logs) || (expectedBalance && balance.toLowerCase() !== expectedBalance.toLowerCase()))) throw Error('Invalid RPC observations');
    const [bytecode, nativeBalance, nonce, gas, gasPrice] = await Promise.all([
      ask('eth_getCode', [token, tag]), ask('eth_getBalance', [account, tag]),
      ask('eth_getTransactionCount', [account, tag]), ask('eth_estimateGas', [call, tag]), ask('eth_gasPrice', []),
    ]);
    if (!/^0x(?:[a-f0-9]{2})+$/i.test(bytecode) ||
        [nativeBalance,nonce,gas,gasPrice].some(n => !/^0x[0-9a-f]+$/i.test(n)) ||
        BigInt(gas) <= 0n) throw Error('RPC transaction preparation unavailable');
    try {
      const trace = await ask('debug_traceCall', [call, tag, {tracer:'callTracer',timeout:'5s'}]);
      return {balance, trace: !trace?.error && trace?.type === 'CALL' && trace.to?.toLowerCase() === token.toLowerCase() &&
        trace.input?.toLowerCase() === call.data.toLowerCase() && trace.output?.toLowerCase() === balance.toLowerCase()};
    } catch { return {balance, trace:false}; }
  }));
  if (results.some(r => r.status !== 'fulfilled') || new Set(results.map(r => r.value.balance.toLowerCase())).size !== 1) {
    throw Error('The three pool service RPCs must agree on chain, block and token balance and serve logs');
  }
  const traceSources = results.filter(r => r.value.trace).length;
  if (traceSources < 2) throw Error('Two pool service RPCs must support withdrawal call tracing');
  return {chainId, block, blockHash:hash, providers:3, traceSources};
}
module.exports = {readProfile, validateProfile, qualifyServiceRpcs, keys, rpc};

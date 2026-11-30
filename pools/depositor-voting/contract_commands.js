#!/usr/bin/env node
'use strict';

// Public CLI: no default signer or transaction, no private company API or database.
const fs = require('node:fs');
const cp = require('node:child_process');
const path = require('node:path');

const ADDRESS = /^0x[0-9a-fA-F]{40}$/;
const HASH = /^0x[0-9a-fA-F]{64}$/;
const PARAMS = Object.freeze({ minEdgeBps: 0, rebalanceCooldownSeconds: 1,
  learningInfluenceBps: 2, maxSkewBps: 3, operationalHfBufferBps: 4 });
function address(value, label) {
  if (!ADDRESS.test(value || '') || /^0x0{40}$/i.test(value)) throw new Error(`Invalid ${label}`);
  return value;
}
function uint(value, bits, label) {
  if (value === undefined || value === null || !/^\d+$/.test(String(value))) throw new Error(`Invalid ${label}`);
  const number = BigInt(value);
  if (number >= (1n << BigInt(bits))) throw new Error(`${label} exceeds uint${bits}`);
  return number.toString();
}
function parse(argv) {
  const result = {};
  for (let i = 0; i < argv.length; ++i) {
    const key = argv[i];
    if (!key.startsWith('--')) throw new Error('Only named options are accepted');
    if (['--prepare', '--simulate', '--send', '--help'].includes(key)) result[key.slice(2)] = true;
    else {
      if (!argv[i + 1] || argv[i + 1].startsWith('--')) throw new Error(`Missing value for ${key}`);
      result[key.slice(2)] = argv[++i];
    }
  }
  if (['prepare', 'simulate', 'send'].filter(k => result[k]).length > 1) throw new Error('Choose one execution mode');
  return result;
}
function command(options) {
  const pool = () => address(options.pool, 'pool');
  const id = () => {
    const value = uint(options.id, 256, 'proposal id');
    if (value === '0') throw new Error('Proposal id must be positive');
    return value;
  };
  const parameter = () => {
    const value = Object.prototype.hasOwnProperty.call(PARAMS, options.parameter) ? PARAMS[options.parameter]
      : Number(uint(options.parameter, 8, 'parameter'));
    if (value > 4) throw new Error('Unsupported parameter');
    return String(value);
  };
  const hash = (value, label) => {
    if (!HASH.test(value || '')) throw new Error(`Invalid ${label}`);
    return value;
  };
  switch (options.action) {
    case 'register': return { signature: 'registerPool(address,address,address,bytes32)', args: [pool(),
      address(options.engine, 'engine'), options.hedge ? (ADDRESS.test(options.hedge) ? options.hedge : address(options.hedge, 'hedge')) : '0x0000000000000000000000000000000000000000',
      hash(options.model, 'canonical model id')] };
    case 'process-maturities': {
      const batch = Number(uint(options.batch || '64', 16, 'batch'));
      if (batch < 1 || batch > 256) throw new Error('Batch must be between 1 and 256');
      return { signature: 'processMaturities(address,uint256)', args: [pool(), String(batch)] };
    }
    case 'propose': return { signature: 'propose(address,uint8,uint32,bytes32)', args: [pool(), parameter(),
      uint(options.value, 32, 'value'), hash(options['content-hash'], 'content hash')] };
    case 'vote': {
      const choices = { against: '0', for: '1', abstain: '2' };
      if (!Object.prototype.hasOwnProperty.call(choices, options.choice)) throw new Error('Choice: against, for or abstain');
      return { signature: 'vote(uint256,uint8)', args: [id(), choices[options.choice]] };
    }
    case 'finalize': return { signature: 'finalize(uint256)', args: [id()] };
    case 'execute': return { signature: 'execute(uint256)', args: [id()] };
    case 'invalidate': return { signature: 'invalidate(uint256)', args: [id()] };
    case 'withdraw-queued': return { signature: 'withdrawQueued(uint256)', args: [id()] };
    case 'waiting': return { signature: 'proposalQueue(address)(uint256[5],uint256)', args: [pool()], read: true };
    case 'release': return { signature: 'release(address)', args: [pool()] };
    case 'queue': return { signature: 'maturityQueue(address)(uint256,uint256,uint64)', args: [pool()], read: true };
    case 'eligible': return { signature: 'eligibleAt(uint256,address)(bool)', args: [id(), address(options.wallet, 'wallet')], read: true };
    case 'pending': return { signature: 'pendingProposal(address)(uint256)', args: [pool()], read: true };
    case 'status': return { signature: 'pools(address)(address,address,bytes32,uint64,uint64,uint64,uint64,uint64)', args: [pool()], read: true };
    case 'parameters': return { signature: 'parameterBounds(address,uint8)(uint32,uint32,uint32,uint32,uint256,uint256)', args: [pool(), parameter()], read: true };
    case 'cooldown': return { signature: 'parameterCooldown(address,uint8)(uint64,uint64,uint64)', args: [pool(), parameter()], read: true };
    case 'proposal': return { signature: 'getProposal(uint256)((address,address,bytes32,bytes32,uint256,uint256,uint64,uint64,uint64,uint64,uint64,uint64,uint64,uint64,uint64,uint64,uint32,uint8,uint8))', args: [id()], read: true };
    case 'history': return { signature: 'historicalShares(address,address,uint64)(uint256,uint64)', args: [pool(), address(options.wallet, 'wallet'), uint(options.clock, 64, 'clock')], read: true };
    case 'quorum': return { signature: 'quorum(uint256)(uint256)', args: [uint(options.electorate, 256, 'electorate')], read: true };
    default: throw new Error('Unknown action. Use --help.');
  }
}
function loadManifest(file) {
  const manifest = JSON.parse(fs.readFileSync(path.resolve(file), 'utf8'));
  if (manifest.schemaVersion !== 1) throw new Error('Unsupported manifest schema');
  address(manifest.registry, 'registry'); address(manifest.depositorVoting, 'depositorVoting');
  if (!Number.isSafeInteger(manifest.chainId) || manifest.chainId < 1) throw new Error('Invalid chainId');
  return manifest;
}
function cast(args) {
  try { return cp.execFileSync('cast', args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 4e6 }).trim(); }
  catch { throw new Error('cast failed; check endpoint, contract, sender, simulation and signer locally'); }
}
function main(argv = process.argv.slice(2)) {
  const options = parse(argv);
  if (options.help) {
    console.log('DepositorVoting public CLI\n--manifest FILE --action status|parameters|cooldown|proposal|history|queue|waiting|withdraw-queued|eligible|pending|quorum|register|process-maturities|propose|vote|finalize|execute|invalidate|release\n'
      + '--pool ADDRESS --parameter NAME|0..4 --value UINT --id UINT --choice for|against|abstain\n'
      + 'Default: unsigned calldata. --simulate --from ADDRESS uses read-only eth_call.\n'
      + '--send --from ADDRESS --account KEYSTORE_NAME explicitly signs via a local cast account.\n'
      + 'RPC_URL is used only for reads/simulations/sends. No private key is accepted on this CLI.');
    return;
  }
  const manifest = loadManifest(options.manifest);
  const operation = command(options);
  if (!operation.read && !options.simulate && !options.send) {
    const data = cast(['calldata', operation.signature, ...operation.args]);
    console.log(JSON.stringify({ chainId: manifest.chainId, to: manifest.depositorVoting, value: '0', data }, null, 2));
    return;
  }
  const rpc = process.env.RPC_URL;
  if (!rpc || !/^https?:\/\//.test(rpc)) throw new Error('RPC_URL must be an HTTP(S) endpoint');
  const chainId = BigInt(cast(['chain-id', '--rpc-url', rpc]));
  if (chainId !== BigInt(manifest.chainId)) throw new Error('Wrong RPC chainId');
  const boundRegistry = cast(['call', manifest.depositorVoting, 'registry()(address)', '--rpc-url', rpc]);
  if (boundRegistry.toLowerCase() !== manifest.registry.toLowerCase()) throw new Error('Voting/registry manifest mismatch');
  const args = [manifest.depositorVoting, operation.signature, ...operation.args, '--rpc-url', rpc];
  if (options.send && !operation.read) {
    const sender = address(options.from, 'sender');
    if (!/^[a-zA-Z0-9_-]{1,80}$/.test(options.account || '')) throw new Error('Named local keystore account required');
    console.log(cast(['send', ...args, '--from', sender, '--account', options.account]));
  } else {
    if (!operation.read) args.push('--from', address(options.from, 'simulation sender'));
    console.log(cast(['call', ...args]));
  }
}
module.exports = { parse, command, loadManifest, PARAMS, main };
if (require.main === module) {
  try { main(); } catch (error) { console.error(error.message); process.exitCode = 1; }
}

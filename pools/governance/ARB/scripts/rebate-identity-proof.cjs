'use strict';
const { ethers } = require('../contract_commands');
const { encodeHeader } = require('./prepare-principal-witness');
const EMPTY_CODE = ethers.keccak256('0x');
const heightBlock = (provider, number) => provider.send('eth_getBlockByNumber', [ethers.toQuantity(number), false]);
const hashBlock = (provider, hash) => provider.send('eth_getBlockByHash', [hash, false]);
const packet = (chainId, status, jobs, extra = {}) => ({schema:'liquidhub.multichain.jobs.v1',chainId:Number(chainId),status,jobs,...extra});

async function boundary(provider, cutoff, latest, supplied) {
  let lo = 0n, hi = BigInt(latest.number);
  if (BigInt(latest.timestamp) <= cutoff) throw Error('A later canonical block is required');
  if (supplied !== undefined) lo = BigInt(supplied);
  else {
    while (lo < hi) {
      const mid = (lo + hi + 1n) / 2n;
      if (BigInt((await heightBlock(provider, mid)).timestamp) <= cutoff) lo = mid;
      else hi = mid - 1n;
    }
  }
  const [block, child] = await Promise.all([heightBlock(provider, lo), heightBlock(provider, lo + 1n)]);
  if (!block || !child || child.parentHash.toLowerCase() !== block.hash.toLowerCase()
      || BigInt(block.timestamp) > cutoff || BigInt(child.timestamp) <= cutoff) throw Error('Invalid historical identity boundary');
  return {block, child};
}

async function anchorPacket(provider, witness, block, config, side, chainId) {
  if (await witness.anchored(block.hash)) return null;
  const raw = encodeHeader(block);
  try {
    await witness.anchor.staticCall(raw);
    return packet(chainId, 'anchor-rebate-identity', [{command:'identity/anchor',args:[raw]}]);
  } catch { /* Older headers are recoverable through their canonical children. */ }
  const resumeField = side + 'AnchorHash';
  let head;
  const jobs = [];
  if (config[resumeField]) {
    head = await hashBlock(provider, config[resumeField]);
    if (!head || !await witness.anchored(head.hash)) throw Error('Previously anchored identity backfill header required');
  } else {
    const tip = await provider.send('eth_getBlockByNumber', ['latest', false]);
    head = await hashBlock(provider, tip.parentHash);
    const headRaw = encodeHeader(head);
    await witness.anchor.staticCall(headRaw);
    if (!await witness.anchored(head.hash)) jobs.push({command:'identity/anchor',args:[headRaw]});
  }
  const budget = Number(config.maxIdentityBackfill ?? 256);
  if (!Number.isSafeInteger(budget) || budget < 1 || budget > 2048 || BigInt(head.number) <= BigInt(block.number))
    throw Error('Invalid identity backfill height or budget');
  let count = 0;
  while (BigInt(head.number) > BigInt(block.number) && count < budget) {
    const child = encodeHeader(head), parents = [];
    while (parents.length < 64 && count < budget && BigInt(head.number) > BigInt(block.number)) {
      const expected = head.parentHash;
      head = await hashBlock(provider, expected);
      if (!head || head.hash.toLowerCase() !== expected.toLowerCase()) throw Error('Incomplete identity header ancestry');
      parents.push(encodeHeader(head)); ++count;
    }
    jobs.push({command:'identity/anchor-ancestors',args:[child,parents]});
  }
  if (BigInt(head.number) === BigInt(block.number) && head.hash.toLowerCase() !== block.hash.toLowerCase()) throw Error('Different identity header lineage');
  return packet(chainId, 'backfill-rebate-identity', jobs, {resume:{[resumeField]:head.hash}});
}

async function closingDestination({destination, target, contract, config, wallet, until}) {
  const height = config.endBlock;
  let block;
  if (height !== undefined) {
    const cached = Number(await target.localIdentity(wallet, height, until));
    if (cached === 1 || cached === 2) return {portable:cached === 1, jobs:async () => ({jobs:[]})};
    block = await heightBlock(destination, height);
  } else {
    const latest = await destination.send('eth_getBlockByNumber', ['latest', false]);
    ({block} = await boundary(destination, until, latest));
    if (BigInt(block.number) > 0n && BigInt((await heightBlock(destination, BigInt(block.number)-1n)).timestamp) === until)
      throw Error('Several destination blocks share the close time; supply the escrow and lot or its exact endBlock');
  }
  if (!block || BigInt(block.timestamp) !== until) throw Error('Destination lot closing block mismatch');
  const header = encodeHeader(block);
  const proof = await destination.send('eth_getProof', [wallet, [], ethers.toQuantity(block.number)]);
  if (!ethers.isHexString(proof.codeHash, 32) || !Array.isArray(proof.accountProof)) throw Error('Destination account proof missing');
  const witness = contract(await target.principalWitness(), 'LPPrincipalWitness', destination);
  const portable = proof.codeHash.toLowerCase() === EMPTY_CODE;
  return {portable, async jobs() {
    const anchor = await anchorPacket(destination, witness, block, config, 'destination', config.manifest.chainId);
    if (anchor) return {anchor};
    const args = [wallet, header, proof.accountProof];
    const [provedHeight, provedTime, eoa] = await witness.accountAtBlock(...args);
    if (BigInt(provedHeight) !== BigInt(block.number) || BigInt(provedTime) !== until || eoa !== portable)
      throw Error('Destination account identity proof mismatch');
    const changed = await target.submitLocalIdentity.staticCall(...args);
    return {jobs:changed ? [{command:'multichain/local-identity',args}] : []};
  }};
}

async function publishSourceIdentity({source, exporter, contract, config, wallet, observation, block, chain, key}) {
  const [,from,until] = observation;
  if (await exporter.commitments(key) !== ethers.ZeroHash) return packet(chain,'await-source-identity-finality',[]);
  let args = [wallet,String(observation[1]),String(until),'0x','0x',[]];
  if (!await exporter.nativeRebateIdentity(wallet, from, until)) {
    const close = await boundary(source, BigInt(until), block, config.sourceCloseBlock);
    const witness = contract(await exporter.rebateWitness(), 'LPPrincipalWitness', source);
    const anchor = await anchorPacket(source, witness, close.child, config, 'source', chain);
    if (anchor) return anchor;
    const proof = await source.send('eth_getProof', [wallet, [], ethers.toQuantity(close.block.number)]);
    args = [wallet,String(observation[1]),String(until),encodeHeader(close.block),encodeHeader(close.child),proof.accountProof];
  }
  const [actual] = await exporter.publishRebateIdentity.staticCall(...args);
  if (actual.toLowerCase() !== key.toLowerCase()) throw Error('Canonical rebate identity key mismatch');
  return packet(chain,'publish-rebate-identity-then-wait-for-finality',[{command:'checkpoint/rebate-identity',args}]);
}

module.exports = {boundary,anchorPacket,closingDestination,publishSourceIdentity,packet};

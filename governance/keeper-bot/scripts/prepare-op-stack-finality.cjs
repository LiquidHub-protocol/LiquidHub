'use strict';
const { ethers } = require('../contract_commands');
const { executionRlp } = require('./prepare-ethereum-finality.cjs');
const MESSAGE_PASSER = '0x4200000000000000000000000000000000000016';
const PORTAL_ABI = ['function anchorStateRegistry() view returns (address)'];
const ANCHOR_ABI = ['function anchorGame() view returns (address)', 'function isGameClaimValid(address) view returns (bool)', 'function getAnchorRoot() view returns (bytes32,uint256)'];
const outputRoot = (stateRoot, storageRoot, blockHash) => ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(['bytes32', 'bytes32', 'bytes32', 'bytes32'], [ethers.ZeroHash, stateRoot, storageRoot, blockHash]));

// Provider objects are injectable for tests. Every Ethereum policy read uses
// the same finalized L1 block. An RPC's asserted L2 header is useful only if its
// hash/output exactly matches the canonical, independently finalizable anchor.
async function collect({ l1, l2, portal, chainId, network, contract = (address, abi, provider) => new ethers.Contract(address, abi, provider) }) {
  if (BigInt((await l1.getNetwork()).chainId) !== 1n || BigInt((await l2.getNetwork()).chainId) !== BigInt(chainId)) throw Error('RPC chain mismatch');
  if (!ethers.isHexString(network, 32) || network === ethers.ZeroHash) throw Error('An explicit consensus network identity is required');
  portal = ethers.getAddress(portal);
  const block = await l1.getBlock('finalized');
  if (!block || !Number.isSafeInteger(block.number)) throw Error('Finalized Ethereum block unavailable');
  const tag = { blockTag: block.number };
  const anchor = ethers.getAddress(await contract(portal, PORTAL_ABI, l1).anchorStateRegistry(tag));
  const anchorContract = contract(anchor, ANCHOR_ABI, l1);
  const game = ethers.getAddress(await anchorContract.anchorGame(tag));
  if (game === ethers.ZeroAddress || !(await anchorContract.isGameClaimValid(game, tag))) throw Error('The anchor game is not a valid finalized claim');
  const [claim, height] = await anchorContract.getAnchorRoot(tag);
  const code = await l1.getCode(anchor, block.number);
  if (code === '0x') throw Error('Consensus anchor code is unavailable');
  const header = await l2.send('eth_getBlockByNumber', [ethers.toQuantity(height), false]);
  if (!header || BigInt(header.number) !== BigInt(height)) throw Error('Anchored L2 header unavailable');
  const executionHeader = executionRlp(header);
  if (ethers.keccak256(executionHeader).toLowerCase() !== header.hash.toLowerCase()) throw Error('L2 execution header hash mismatch');
  let messagePasserRoot = header.withdrawalsRoot;
  let method = 'header-withdrawals-root';
  // OP Stack Isthmus commits MessagePasser storage in withdrawalsRoot. Never
  // assume this for an earlier/other schema: first compare the exact output.
  if (!messagePasserRoot || outputRoot(header.stateRoot, messagePasserRoot, header.hash).toLowerCase() !== claim.toLowerCase()) {
    const proof = await l2.send('eth_getProof', [MESSAGE_PASSER, [], ethers.toQuantity(height)]);
    messagePasserRoot = proof.storageHash;
    method = 'eth_getProof';
  }
  if (!ethers.isHexString(messagePasserRoot, 32) || outputRoot(header.stateRoot, messagePasserRoot, header.hash).toLowerCase() !== claim.toLowerCase()) throw Error('L2 output does not match the canonical anchor');
  const result = {
    schema: 'liquidhub.op-finality-fixture.v1', l1Block: block.number, l1BlockHash: block.hash,
    chain: Number(chainId), network, anchor, anchorCodeHash: ethers.keccak256(code), game,
    portal, blockHash: header.hash, l2Block: Number(height), messagePasserRoot, method,
    executionHeader, outputRoot: claim,
    source: { chain: String(chainId), network, kind: 1, anchor, codeHash: ethers.keccak256(code) },
    operation: { function: 'observeOpStack', arguments: ['source', 'executionHeader', 'messagePasserRoot'] }
  };
  result.jobPacket={schema:'liquidhub.multichain.jobs.v1',chainId:1,jobs:[{command:'finality/observe-op',args:[result.source,executionHeader,messagePasserRoot]}]};
  return result;
}

if (require.main === module) {
  const fs = require('node:fs');
  const [l1Rpc, l2Rpc, portal, chainId, network, output] = process.argv.slice(2);
  if (!output) throw Error('Usage: ethereum-rpc l2-rpc canonical-portal chain-id network-id output-file');
  const l1 = new ethers.JsonRpcProvider(l1Rpc, undefined, { batchMaxCount: 1 });
  const l2 = new ethers.JsonRpcProvider(l2Rpc, undefined, { batchMaxCount: 1 });
  collect({ l1, l2, portal, chainId, network }).then(result => {
    fs.writeFileSync(output, JSON.stringify(result, null, 2) + '\n', { flag: 'wx', mode: 0o600 });
    process.stdout.write(JSON.stringify({ file: output, l1Block: result.l1Block, l2Block: result.l2Block, blockHash: result.blockHash, method: result.method }) + '\n');
  }).catch(error => {
    process.stderr.write(String(error.shortMessage || error.message).replace(/https?:\/\/\S+/g, '[RPC]') + '\n');
    process.exitCode = 1;
  }).finally(() => { l1.destroy(); l2.destroy(); });
}
module.exports = { collect, outputRoot };

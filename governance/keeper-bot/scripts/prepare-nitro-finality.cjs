'use strict';
const { ethers } = require('../contract_commands');
const { executionRlp } = require('./prepare-ethereum-finality.cjs');
// BoLD AssertionState/AssertionInputs, as defined by nitro-contracts. The
// collector follows one confirmed assertion to one creation block, never an
// unbounded explorer scan or a candidate-supplied assertion preimage.
const STATE = 'tuple(tuple(bytes32[2] bytes32Vals,uint64[2] u64Vals) globalState,uint8 machineStatus,bytes32 endHistoryRoot)';
const CONFIG = 'tuple(bytes32 wasmModuleRoot,uint256 requiredStake,address challengeManager,uint64 confirmPeriodBlocks,uint64 nextInboxPosition)';
const INPUTS = `tuple(tuple(bytes32 prevPrevAssertionHash,bytes32 sequencerBatchAcc,${CONFIG} configData) beforeStateData,${STATE} beforeState,${STATE} afterState)`;
const ABI = new ethers.Interface([
    'function chainId() view returns(uint256)', 'function latestConfirmed() view returns(bytes32)',
    'function getAssertionCreationBlockForLogLookup(bytes32) view returns(uint256)',
    `event AssertionCreated(bytes32 indexed assertionHash,bytes32 indexed parentAssertionHash,${INPUTS} assertion,bytes32 afterInboxBatchAcc,uint256 inboxMaxCount,bytes32 wasmModuleRoot,uint256 requiredStake,address challengeManager,uint64 confirmPeriodBlocks)`
]);
const STATE_ABI = 'tuple(bytes32[2] hashes,uint64[2] positions,uint8 machineStatus,bytes32 historyRoot)';
function assertionHash(parent, state, accumulator) {
    return ethers.keccak256(ethers.concat([parent, ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode([STATE_ABI], [state])), accumulator]));
}
async function collect({ l1, l2, anchor, chainId, network, contract = (a, abi, p) => new ethers.Contract(a, abi, p) }) {
    if (!Number.isSafeInteger(Number(chainId)) || Number(chainId) <= 1 || BigInt((await l1.getNetwork()).chainId) !== 1n
        || BigInt((await l2.getNetwork()).chainId) !== BigInt(chainId)) throw Error('RPC chain mismatch');
    if (!ethers.isHexString(network, 32) || network === ethers.ZeroHash) throw Error('An explicit consensus network identity is required');
    anchor = ethers.getAddress(anchor);
    const block = await l1.getBlock('finalized');
    if (!block || !Number.isSafeInteger(block.number) || !ethers.isHexString(block.hash, 32)) throw Error('Finalized Ethereum block unavailable');
    const tag = { blockTag: block.number }, rollup = contract(anchor, ABI, l1);
    if (BigInt(await rollup.chainId(tag)) !== BigInt(chainId)) throw Error('Rollup anchor chain mismatch');
    const confirmed = await rollup.latestConfirmed(tag);
    if (!ethers.isHexString(confirmed, 32) || confirmed === ethers.ZeroHash) throw Error('Confirmed assertion unavailable');
    const creation = Number(await rollup.getAssertionCreationBlockForLogLookup(confirmed, tag));
    if (!Number.isSafeInteger(creation) || creation < 1 || creation > block.number) throw Error('Invalid assertion creation block');
    const code = await l1.getCode(anchor, block.number);
    if (!ethers.isHexString(code) || code === '0x') throw Error('Consensus anchor code is unavailable');
    const logs = await l1.getLogs({ address: anchor, fromBlock: creation, toBlock: creation,
        topics: [ABI.getEvent('AssertionCreated').topicHash, confirmed] });
    if (logs.length !== 1) throw Error('Exactly one canonical confirmed assertion event is required');
    const log = logs[0], creationBlock = await l1.getBlock(creation);
    if (log.removed || log.blockNumber !== creation || ethers.getAddress(log.address) !== anchor
        || !creationBlock || log.blockHash?.toLowerCase() !== creationBlock.hash.toLowerCase()) throw Error('Noncanonical assertion event');
    const event = ABI.parseLog(log);
    const after = event.args.assertion.afterState;
    const state = { hashes: Array.from(after.globalState.bytes32Vals), positions: Array.from(after.globalState.u64Vals, String),
        machineStatus: Number(after.machineStatus), historyRoot: after.endHistoryRoot };
    const parent = event.args.parentAssertionHash, accumulator = event.args.afterInboxBatchAcc;
    if (state.machineStatus !== 1 || event.args.assertionHash.toLowerCase() !== confirmed.toLowerCase()
        || assertionHash(parent, state, accumulator).toLowerCase() !== confirmed.toLowerCase()) throw Error('Confirmed Nitro assertion preimage mismatch');
    const header = await l2.send('eth_getBlockByHash', [state.hashes[0], false]);
    if (!header || header.hash?.toLowerCase() !== state.hashes[0].toLowerCase()) throw Error('Confirmed L2 execution header unavailable');
    const executionHeader = executionRlp(header);
    if (ethers.keccak256(executionHeader).toLowerCase() !== state.hashes[0].toLowerCase()
        || !ethers.isHexString(header.stateRoot, 32) || header.stateRoot === ethers.ZeroHash) throw Error('L2 execution header hash mismatch');
    const l2Block = Number(BigInt(header.number));
    if (!Number.isSafeInteger(l2Block) || l2Block < 1 || BigInt(header.timestamp) > BigInt(block.timestamp)) throw Error('Invalid finalized L2 height or time');
    const fresh = await l1.getBlock(block.number);
    if (!fresh || fresh.hash !== block.hash || (await rollup.latestConfirmed(tag)).toLowerCase() !== confirmed.toLowerCase()) throw Error('Finalized anchor changed during collection');
    const result = { schema: 'liquidhub.nitro-finality-fixture.v1', l1Block: block.number, l1BlockHash: block.hash,
        chain: Number(chainId), network, anchor, anchorCodeHash: ethers.keccak256(code), creationBlock: creation, assertion: confirmed,
        blockHash: header.hash, l2Block, executionHeader, parent, afterState: state, inboxAccumulator: accumulator,
        source: { chain: String(chainId), network, kind: 2, anchor, codeHash: ethers.keccak256(code) } };
    result.jobPacket = { schema: 'liquidhub.multichain.jobs.v1', chainId: 1, jobs: [{ command: 'finality/observe-nitro',
        args: [result.source, executionHeader, parent, state, accumulator] }] };
    return result;
}
if (require.main === module) {
    const fs = require('node:fs');
    const [l1Rpc, l2Rpc, anchor, chainId, network, output] = process.argv.slice(2);
    if (!output) throw Error('Usage: ethereum-rpc nitro-rpc canonical-rollup chain-id network-id output-file');
    const l1 = new ethers.JsonRpcProvider(l1Rpc, undefined, { batchMaxCount: 1 });
    const l2 = new ethers.JsonRpcProvider(l2Rpc, undefined, { batchMaxCount: 1 });
    collect({ l1, l2, anchor, chainId, network }).then(result => {
        fs.writeFileSync(output, JSON.stringify(result, null, 2) + '\n', { flag: 'wx', mode: 0o600 });
        process.stdout.write(JSON.stringify({ file: output, l1Block: result.l1Block, l2Block: result.l2Block, blockHash: result.blockHash }) + '\n');
    }).catch(error => { process.stderr.write(String(error.shortMessage || error.message).replace(/https?:\/\/\S+/g, '[RPC]') + '\n'); process.exitCode = 1;
    }).finally(() => { l1.destroy(); l2.destroy(); });
}
module.exports = { collect, assertionHash, ABI };

'use strict';
const fs = require('node:fs');
const { ethers, loadManifest } = require('../contract_commands');
const abis = require('../abi.json');
const { executionRlp } = require('./prepare-ethereum-finality.cjs');
const { closingDestination, publishSourceIdentity, packet } = require('./rebate-identity-proof.cjs');
const EMPTY_CODE = ethers.keccak256('0x');
const EXPOSURE = 'tuple(uint64 checkpointTime,uint64 revision,uint64 generation,uint256 credited,uint256 value,uint256 matured,bool valid,uint64 zeroSeconds)';
const ELIGIBILITY = 'tuple(address wallet,uint64 from,uint64 until,uint64 epoch,bool eligible)';
const abi = ethers.AbiCoder.defaultAbiCoder();
const domains = { exposure: ethers.id('LIQUIDHUB_EXPOSURE_CHECKPOINT_V1'), eligibility: ethers.id('LIQUIDHUB_ELIGIBILITY_PERIOD_V1'), identity: ethers.id('LIQUIDHUB_REBATE_IDENTITY_V1') };
const encode = (types, args) => ethers.keccak256(abi.encode(types, args));
const tuple = value => Array.from(value);
async function collect(config, { source, destination, contract = (address, name, provider) => new ethers.Contract(address, abis[name], provider) }) {
  const { manifest, mode, wallet } = config;
  let blockHash = config.blockHash;
  if (!['exposure', 'eligibility'].includes(mode) || !ethers.isAddress(wallet) || (blockHash !== undefined && !ethers.isHexString(blockHash, 32))) throw Error('Invalid checkpoint request');
  if ((await destination.getNetwork()).chainId !== BigInt(manifest.chainId)) throw Error('Destination network mismatch');
  const targetKey = mode === 'exposure' ? 'exposureHub' : 'eligibilityMirror';
  const entry = manifest.contracts?.[targetKey];
  const targetName = mode === 'exposure' ? 'MultichainExposureHub' : 'GovernanceEligibilityMirror';
  if (entry?.name !== targetName || !ethers.isAddress(entry.address) || !ethers.isHexString(entry.codeHash, 32)) throw Error('Authenticated destination manifest required');
  if (ethers.keccak256(await destination.getCode(entry.address)) !== entry.codeHash) throw Error('Destination runtime mismatch');
  const target = contract(entry.address, targetName, destination);
  const receiverAddress = mode === 'exposure' ? await target.receivers(config.sourceChain) : await target.receiver();
  if (receiverAddress === ethers.ZeroAddress) throw Error('Source chain not admitted');
  const receiver = contract(receiverAddress, 'FinalizedCheckpointReceiver', destination);
  const [chain, network, exporterAddress, codeHash, verifierAddress] = await Promise.all([receiver.sourceChain(), receiver.sourceNetwork(), receiver.sourceJournal(), receiver.sourceCodeHash(), receiver.verifier()]);
  if ((await source.getNetwork()).chainId !== BigInt(chain)) throw Error('Source network mismatch');
  const verifier = contract(verifierAddress, 'FinalizedStateProofVerifier', destination);
  const roots = contract(await verifier.roots(), 'CanonicalFinalityStore', destination);
  if (blockHash === undefined) blockHash = (await roots.latestRollupBlock(chain, network))[1];
  const [stateRoot, finalizedAt] = await roots.finalizedStateRoot(chain, network, blockHash);
  if (stateRoot === ethers.ZeroHash || BigInt(finalizedAt) === 0n) throw Error('Independent finalized root unavailable');
  const block = await source.send('eth_getBlockByHash', [blockHash, false]);
  if (!block || block.stateRoot.toLowerCase() !== stateRoot.toLowerCase() || ethers.keccak256(executionRlp(block)).toLowerCase() !== blockHash.toLowerCase()) throw Error('Source header does not match independent finality');
  const atBlock = ethers.toQuantity(block.number);
  if (ethers.keccak256(await source.getCode(exporterAddress, atBlock)) !== codeHash) throw Error('Canonical exporter runtime mismatch');
  const exporter = contract(exporterAddress, 'GovernanceCheckpointJournal', source);
  if (await exporter.network({ blockTag: atBlock }) !== network) throw Error('Exporter network domain mismatch');
  let key, observation, sourceJob;
  if (mode === 'exposure') {
    const time = BigInt(config.at);
    if (time <= 0n || time % 900n !== 0n || time > BigInt(block.timestamp)) throw Error('Choose a finalized fifteen-minute reference boundary');
    const exposure = contract(await exporter.exposure({ blockTag: atBlock }), 'GovernanceExposureJournal', source);
    observation = tuple(await exposure.historicalExposure(wallet, time, { blockTag: atBlock }));
    if (!observation[6] || BigInt(observation[0]) !== time) throw Error('Source observation is unknown; refresh it and wait for finality');
    key = encode(['bytes32', 'address', 'uint64'], [domains.exposure, wallet, time]);
    sourceJob = { command: 'checkpoint/exposure', args: [wallet, String(time)] };
  } else {
    if (config.escrow !== undefined || config.lot !== undefined) {
      if (!ethers.isAddress(config.escrow) || BigInt(config.lot || 0) <= 0n) throw Error('Valid rebate escrow and lot required');
      const escrow = contract(config.escrow, 'GovernanceFeeRebate', destination);
      const coordinator = manifest.contracts?.coordinator?.address || manifest.contracts?.governance?.address;
      if (!coordinator || ethers.getAddress(await escrow.governance()) !== ethers.getAddress(coordinator)) throw Error('Escrow governance mismatch');
      if (BigInt(config.lot) > await escrow.lotCount()) throw Error('Unknown funded lot');
      const lot = await escrow.lots(config.lot);
      config = {...config, from:lot.startTime, until:lot.endTime, endBlock:lot.endBlock};
    }
    const from = BigInt(config.from), until = BigInt(config.until);
    if (from > until || until >= BigInt(block.timestamp)) throw Error('A complete finalized Unix period is required');
    const result = await exporter.publishEligibility.staticCall(wallet, from, until, { blockTag: atBlock });
    key = result[0]; observation = tuple(result[1]);
    sourceJob = { command: 'checkpoint/eligibility', args: [wallet, String(from), String(until)] };
  }
  const expected = mode === 'exposure' ? encode(['bytes32','uint256','bytes32','address','address',EXPOSURE], [domains.exposure,chain,network,exporterAddress,wallet,observation])
    : encode(['bytes32','uint256','bytes32','address',ELIGIBILITY], [domains.eligibility,chain,network,exporterAddress,observation]);
  const commitment = await exporter.commitments(key, { blockTag: atBlock });
  if (commitment === ethers.ZeroHash) return { schema: 'liquidhub.multichain.jobs.v1', chainId: Number(chain), status: 'publish-source-checkpoint-then-wait-for-finality', jobs: [sourceJob] };
  if (commitment.toLowerCase() !== expected.toLowerCase()) throw Error('Canonical checkpoint commitment mismatch');
  const slot = encode(['bytes32','uint256'], [key, 0]);
  const slots = [slot], jobs = [];
  let identity = 0;
  if (mode === 'eligibility' && observation[4]) {
    const identityKey = encode(['bytes32','address','uint64','uint64','uint64'], [domains.identity,...observation.slice(0,4)]);
    const certified = await exporter.commitments(identityKey,{blockTag:atBlock});
    if (certified !== ethers.ZeroHash) {
      const hashFor = portable => encode(['bytes32','uint256','bytes32','address',ELIGIBILITY,'bool'],[domains.identity,chain,network,exporterAddress,observation,portable]);
      if (certified.toLowerCase() === hashFor(true)) identity = 1;
      else if (certified.toLowerCase() === hashFor(false)) identity = 2;
      else throw Error('Canonical rebate identity commitment mismatch');
      slots.push(encode(['bytes32','uint256'],[identityKey,0]));
    }
    if (identity !== 2) {
      let local;
      try {
        local = await closingDestination({destination,target,contract,config,wallet,until:BigInt(observation[2])});
      } catch (error) {
        if (identity !== 0) throw error;
        // A definitive native source identity may still settle without local evidence.
      }
      if (identity === 0 && (!local || local.portable)) {
        return publishSourceIdentity({source,exporter,contract,config,wallet,observation,block,chain,key:identityKey});
      }
      const outcome = await local.jobs();
      if (outcome.anchor) return outcome.anchor;
      jobs.push(...outcome.jobs);
    }
  }
  const journalProof = await source.send('eth_getProof',[exporterAddress,slots,atBlock]);
  // The RPC may return several storage proofs in a different order.
  const slotProof = (index) => journalProof.storageProof.find(item => item.key != null && BigInt(item.key) === BigInt(slots[index]))?.proof
    ?? (slots.length === 1 && journalProof.storageProof[0]?.key == null ? journalProof.storageProof[0]?.proof : undefined);
  const state = { chainId: String(chain), network, blockHash, account: exporterAddress, codeHash, accountProof: journalProof.accountProof };
  const proof = { state, storageProof: slotProof(0) };
  if (!Array.isArray(proof.storageProof)) throw Error('Storage inclusion proof missing');
  let args;
  if (mode === 'exposure') {
    const walletProof = await source.send('eth_getProof',[wallet,[],atBlock]);
    if (walletProof.codeHash !== EMPTY_CODE || await destination.getCode(wallet) !== '0x') throw Error('Version 2A supports the same EOA only, not inferred contract-account links');
    const account = { chainId: String(chain), network, blockHash, account: wallet, codeHash: EMPTY_CODE, accountProof: walletProof.accountProof };
    args = [String(chain),wallet,observation,proof,account];
  } else {
    const storageProof = identity === 0 ? [] : slotProof(1);
    if (!Array.isArray(storageProof)) throw Error('Source identity proof missing');
    args = [observation,proof,{kind:identity,storageProof}];
  }
  // The destination's real verifier is the authority. A provider's JSON or the
  // script's own reconstructed hashes cannot authorize a transaction alone.
  const changed = mode === 'exposure' ? await target.submitExposure.staticCall(...args) : await target.submit.staticCall(...args);
  if (changed) jobs.push({ command: mode === 'exposure' ? 'multichain/exposure' : 'multichain/eligibility', args });
  return packet(manifest.chainId,jobs.length ? 'ready' : 'already-received',jobs,{referenceBlockHash:blockHash});
}
if (require.main === module) {
  const [requestFile, manifestFile, output] = process.argv.slice(2);
  if (requestFile === '--help') {
    process.stdout.write([
      'node scripts/prepare-checkpoint-proof.cjs request.json destination-manifest.json new-packet.json',
      'Set GOVERNANCE_SOURCE_RPC_URL and GOVERNANCE_RPC_URL to the source and destination read endpoints.',
      'For a funded remote rebate use the keeper proofRequest with mode, wallet, escrow and lot. An exact from, until and endBlock is also accepted.',
      'blockHash selects a finalized source root. Omit it to use the latest received rollup root.',
      'Run the packet with the public multichain runner on the chainId it names. Prepare again after confirmation and source finality.',
      'If a backfill packet includes resume, copy its sourceAnchorHash or destinationAnchorHash to the next request after its jobs confirm.',
      'The destination keeper settles the funded lot after receiving its proofs.'
    ].join('\n')+'\n');
    return;
  }
  if (!output) throw Error('Usage: request-file destination-manifest output-file (operator RPCs from environment)');
  if(!process.env.GOVERNANCE_SOURCE_RPC_URL||!process.env.GOVERNANCE_RPC_URL)throw Error('Operator-selected source and destination RPCs are required');
  const source = new ethers.JsonRpcProvider(process.env.GOVERNANCE_SOURCE_RPC_URL, undefined, { batchMaxCount:1 });
  const destination = new ethers.JsonRpcProvider(process.env.GOVERNANCE_RPC_URL, undefined, { batchMaxCount:1 });
  collect({ ...JSON.parse(fs.readFileSync(requestFile,'utf8')), manifest:loadManifest(manifestFile) }, { source,destination }).then(result => {
    fs.writeFileSync(output,JSON.stringify(result,(_,v)=>typeof v==='bigint'?String(v):v,2)+'\n',{flag:'wx',mode:0o600});
    process.stdout.write(JSON.stringify({file:output,status:result.status,jobs:result.jobs.length})+'\n');
  }).catch(error=>{process.stderr.write(String(error.shortMessage||error.message).replace(/https?:\/\/\S+/g,'[RPC]')+'\n');process.exitCode=1;}).finally(()=>{source.destroy();destination.destroy();});
}
module.exports={collect,EXPOSURE,ELIGIBILITY,domains};

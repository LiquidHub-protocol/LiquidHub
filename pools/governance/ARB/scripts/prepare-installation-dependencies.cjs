'use strict';

const fs = require('node:fs');
const { ethers, loadManifest } = require('../contract_commands');
const abis = require('../abi.json');
const REVIEW = 'tuple(address registry,bytes32 registryCodeHash,uint256 suspensionSlot,bytes32[] keys)';
const abi = ethers.AbiCoder.defaultAbiCoder();
const same = (a,b) => typeof a === 'string' && typeof b === 'string' && a.toLowerCase() === b.toLowerCase();
const rpcContract = (address,name,provider) => new ethers.Contract(address, abis[name], provider);

async function collect({manifest, instance, publicationTx}, {source, destination, contract = rpcContract}) {
  if (!ethers.isHexString(instance,32) || !ethers.isHexString(publicationTx,32)
      || (await source.getNetwork()).chainId !== 42161n
      || (await destination.getNetwork()).chainId !== BigInt(manifest.chainId) || manifest.chainId === 42161)
    throw Error('Provide the Arbitrum publication transaction, remote chain and instance');
  const coordinatorEntry = manifest.contracts.coordinator || manifest.contracts.RemotePoolCoordinator;
  const bookEntry = manifest.contracts.installationBook || manifest.contracts.RemoteInstallationBook;
  for (const [entry,name] of [[coordinatorEntry,'RemotePoolCoordinator'],[bookEntry,'RemoteInstallationBook']]) {
    if (entry?.name !== name || !ethers.isAddress(entry.address) || !ethers.isHexString(entry.codeHash,32)
        || ethers.keccak256(await destination.getCode(entry.address)) !== entry.codeHash) throw Error('Unexpected remote contract identity');
  }
  const coordinator = contract(coordinatorEntry.address,'RemotePoolCoordinator',destination);
  if (!same(await coordinator.installationBook(),bookEntry.address)) throw Error('Installation book differs from coordinator');
  const book = contract(bookEntry.address,'RemoteInstallationBook',destination);
  const cfg = await coordinator['configuration()']();
  const reviewHash = await book.instanceDependencyReview(instance);
  if (reviewHash === ethers.ZeroHash) throw Error('Import the authenticated pool command first');
  const digest = await book.instanceEnvelope(instance);
  const journal = contract(cfg.sourceCommandJournal,'GovernanceCommandJournal',source);
  const receipt = await source.getTransactionReceipt(publicationTx);
  let review;
  for (const log of receipt?.logs || []) {
    if (!same(log.address,cfg.sourceCommandJournal)) continue;
    const event = journal.interface.parseLog(log);
    if (event?.name !== 'InstallationDependencyReview' || !same(event.args.digest,digest)
        || !same(event.args.reviewHash,reviewHash) || !same(ethers.keccak256(event.args.review),reviewHash)) continue;
    const [r] = abi.decode([REVIEW],event.args.review);
    review = {registry:r[0], registryCodeHash:r[1], suspensionSlot:String(r[2]), keys:Array.from(r[3])};
    break;
  }
  if (!review || review.keys.length <= 3 || review.keys.length > 35) throw Error('Missing exact review from the authenticated pool publication');
  const roots = contract(cfg.finalityStore,'CanonicalFinalityStore',destination);
  const [height,blockHash] = await roots.latestRollupBlock(42161,cfg.sourceNetwork);
  const [root,timestamp] = await roots.finalizedStateRoot(42161,cfg.sourceNetwork,blockHash);
  const now = BigInt((await destination.getBlock('latest')).timestamp);
  if (root === ethers.ZeroHash || timestamp === 0n || timestamp > now || now-timestamp > 864000n)
    throw Error('A current finalized Arbitrum root is required');
  const packet = {schema:'liquidhub.multichain.jobs.v1', chainId:manifest.chainId, jobs:[]};
  if (same(await book.dependencyProofBlock(reviewHash),blockHash)) return packet;
  const header = await source.send('eth_getBlockByHash',[blockHash,false]);
  if (!header || !same(header.hash,blockHash) || !same(header.stateRoot,root) || BigInt(header.number)!==height)
    throw Error('Arbitrum header differs from the received root');
  const slots = review.keys.map(key => ethers.keccak256(abi.encode(['bytes32','uint256'],[key,review.suspensionSlot])));
  const raw = await source.send('eth_getProof',[review.registry,slots,ethers.toQuantity(height)]);
  if (!same(raw.address,review.registry) || !same(raw.codeHash,review.registryCodeHash) || !Array.isArray(raw.accountProof)
      || !Array.isArray(raw.storageProof) || raw.storageProof.length !== slots.length) throw Error('Incomplete dependency registry proof');
  const bySlot = new Map(raw.storageProof.map(row => [BigInt(row.key), row.proof]));
  const proofs = slots.map(slot => bySlot.get(BigInt(slot)));
  if (proofs.some(proof => !Array.isArray(proof))) throw Error('Missing dependency slot');
  const state = {chainId:42161,network:cfg.sourceNetwork,blockHash,account:review.registry,codeHash:raw.codeHash,accountProof:raw.accountProof};
  const args = [instance,review,state,proofs];
  await book.refreshDependencyProofs.staticCall(...args);
  packet.jobs.push({command:'installation/refresh-dependencies',args});
  return packet;
}

if (require.main === module) {
  const [manifestPath,instance,publicationTx,output] = process.argv.slice(2);
  if (!output || !process.env.GOVERNANCE_SOURCE_RPC_URL || !process.env.GOVERNANCE_RPC_URL)
    throw Error('Usage: prepare-installation-dependencies.cjs remote-manifest instance Arbitrum-publication-tx output-file');
  const source=new ethers.JsonRpcProvider(process.env.GOVERNANCE_SOURCE_RPC_URL);
  const destination=new ethers.JsonRpcProvider(process.env.GOVERNANCE_RPC_URL);
  collect({manifest:loadManifest(manifestPath),instance,publicationTx},{source,destination}).then(packet => {
    fs.writeFileSync(output,JSON.stringify(packet,null,2)+'\n',{flag:'wx',mode:0o600});
    process.stdout.write(`Prepared ${packet.jobs.length} permissionless dependency proof job(s).\n`);
  }).catch(error => {
    process.stderr.write(String(error.shortMessage || error.message).replace(/https?:\/\/\S+/g,'[RPC]')+'\n');
    process.exitCode=1;
  }).finally(() => { source.destroy(); destination.destroy(); });
}
module.exports={collect,REVIEW};

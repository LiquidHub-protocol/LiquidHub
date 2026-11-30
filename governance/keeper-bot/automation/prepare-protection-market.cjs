'use strict';

const { ethers } = require('../contract_commands');
const abis = require('../abi.json');
const coder = ethers.AbiCoder.defaultAbiCoder();
const proofCommand = 'network/prove-protection-market';

function marketSlot(configurationHash, profile) {
  return ethers.keccak256(coder.encode(['bytes32', 'bytes32', 'uint8'],
    [ethers.id('LIQUIDHUB_PROTECTION_MARKET_V1'), configurationHash, profile]));
}

async function prepareMarket({ hub, source, catalogueAddress, instance, blockHash, contractAt }) {
  const contract = contractAt || ((address, name, provider = hub) => new ethers.Contract(address, abis[name], provider));
  if ((await hub.getNetwork()).chainId !== 42161n) throw Error('Arbitrum One required');
  const catalogue = contract(catalogueAddress, 'PoolCatalogue');
  const at = { blockTag: await hub.getBlockNumber() };
  if (!await catalogue.finalizedInstallation(instance, at)) throw Error('A finalized installation is required');
  const { request } = await catalogue.authorization(instance, at);
  const [local] = await catalogue.model(request.modelId, at);
  const mirror = contract(local.validator, 'GovernanceRemoteFamilyMirror');
  const remote = await mirror.remoteModel(request.modelId, at);
  if (remote.chainId === 42161n || (await source.getNetwork()).chainId !== remote.chainId
    || request.chainId !== remote.chainId) throw Error('Destination chain mismatch');
  const registry = contract(await catalogue.admissionRegistry(at), 'GovernanceAdmissionRegistry');
  const admissions = contract(await registry.networkAdmissions(at), 'GovernanceNetworkAdmissions');
  if (!await admissions.mirrors(local.validator, at)) throw Error('Unregistered remote family mirror');
  const { network } = await registry.chains(remote.chainId, at);
  const hash = request.configurationHash, profile = Number(remote.profile);
  const slot = marketSlot(hash, profile);
  if (!blockHash) {
    const journal = contract(await admissions.commandJournal(at), 'GovernanceCommandJournal');
    const review = await journal.installationDependencyReview(request.modelId, hash, at);
    const raw = await catalogue.configuration(hash, at);
    if (ethers.keccak256(raw) !== hash || ethers.keccak256(await source.getCode(remote.validator)) !== remote.validatorCodeHash)
      throw Error('Installed configuration or source runtime mismatch');
    const validator = contract(remote.validator, 'UniswapV3SuiteValidator', source);
    const risk = contract(await validator.marketRisk(), 'UniswapV3MarketRisk', source);
    const observer = contract(await risk.startupValidation(), 'NativeV3StartupValidation', source);
    const args = [remote.validator, raw, profile, review.toArray(true)];
    await observer.observeProtectionMarket.staticCall(...args);
    return { chainId: remote.chainId, instance, configurationHash: hash, slot,
      transaction: { to: observer.target, value: '0', data: observer.interface.encodeFunctionData('observeProtectionMarket', args) } };
  }
  const block = await source.getBlock(blockHash);
  if (!block || block.hash !== blockHash) throw Error('Unknown destination block');
  const proof = await source.send('eth_getProof', [remote.validator, [slot], ethers.toQuantity(block.number)]);
  if (ethers.getAddress(proof.address) !== remote.validator || proof.codeHash !== remote.validatorCodeHash
    || proof.storageProof.length !== 1 || BigInt(proof.storageProof[0].key) !== BigInt(slot)) throw Error('Proof identity mismatch');
  const state = [remote.chainId, network, block.hash, remote.validator, remote.validatorCodeHash, proof.accountProof];
  const args = [hash, profile, state, proof.storageProof[0].proof];
  const reader = contract(await mirror.publisher(at), 'RemoteFamilyMirrorConstructor');
  const progress = await reader.proveProtectionMarket.staticCall(...args);
  return { chainId: 42161, instance, configurationHash: hash, sourceBlockHash: blockHash,
    jobPacket: { schema: 'liquidhub.multichain.jobs.v1', chainId: 42161, jobs: progress ? [{ command: proofCommand, args, value: '0' }] : [] },
    transaction: progress ? { to: reader.target, value: '0', data: reader.interface.encodeFunctionData('proveProtectionMarket', args) } : null };
}

if (require.main === module) {
  const [catalogueAddress, instance, blockHash] = process.argv.slice(2);
  if (!process.env.ARBITRUM_RPC_URL || !process.env.SOURCE_RPC_URL || !ethers.isAddress(catalogueAddress)
    || !ethers.isHexString(instance, 32) || (blockHash && !ethers.isHexString(blockHash, 32))) {
    console.error('Set ARBITRUM_RPC_URL and SOURCE_RPC_URL; supply catalogue address, instance ID and optional finalized destination block hash.');
    process.exitCode = 1;
  } else {
    prepareMarket({ hub: new ethers.JsonRpcProvider(process.env.ARBITRUM_RPC_URL), source: new ethers.JsonRpcProvider(process.env.SOURCE_RPC_URL),
      catalogueAddress, instance, blockHash })
      .then(packet => console.log(JSON.stringify(packet, (_, value) => typeof value === 'bigint' ? value.toString() : value, 2)))
      .catch(() => { console.error('Could not prepare a valid market observation or fresh irrevocable proof.'); process.exitCode = 1; });
  }
}
module.exports = { marketSlot, prepareMarket };

'use strict';
const { ethers } = require('../contract_commands');
const coder = ethers.AbiCoder.defaultAbiCoder();
const sourceInterface = new ethers.Interface(['function recordDossier(bytes raw,uint8 profile)']);
const SLOT_DOMAIN = ethers.id('LIQUIDHUB_NATIVE_V3_DOSSIER_V2');

function prepareSourceDossier(chainId, validator, raw, profile) {
  const configurationHash = ethers.keccak256(raw);
  const slot = ethers.keccak256(coder.encode(['bytes32', 'bytes32', 'uint8'], [SLOT_DOMAIN, configurationHash, profile]));
  return { chainId: Number(chainId), profile: Number(profile), configurationHash, slot,
    transaction: { to: ethers.getAddress(validator), value: '0', data: sourceInterface.encodeFunctionData('recordDossier', [raw, profile]) } };
}

async function prepareNativeTemplates(role, reader, readerAddress, readerInterface, at) {
  const [templates] = coder.decode(['bytes32[3]'], role.creationCode);
  const existing = await Promise.all(templates.map((_, i) => reader.nativeTemplates(i, at)));
  if (existing.some((root, i) => root !== ethers.ZeroHash && root !== templates[i])) throw Error('Received native profile roots differ from genesis');
  if (existing.every((root, i) => root === templates[i])) return { status: 'received', templates };
  const args = [templates, role.proof];
  await reader.proveNativeTemplates.staticCall(...args, at);
  return { status: 'prepared', templates, transaction: { to: readerAddress, value: '0', data: readerInterface.encodeFunctionData('proveNativeTemplates', args) } };
}

async function prepareDossierProof(spec, model, reader, readerAddress, readerInterface, at, readSourceSlot, account, storage) {
  const { configurationHash, profile, slot } = spec;
  if (await reader.nativeDossierProved(model.chainId, model.validator, model.validatorCodeHash, configurationHash, profile, at)) {
    return { configurationHash, profile, status: 'received' };
  }
  const value = BigInt(await readSourceSlot(model.validator, slot));
  if (value === 0n) return { status: 'awaiting-finalized-source-dossier', source: spec };
  if (value !== 1n) throw Error('Invalid native dossier receipt value');
  const witness = await account(model.validator, [slot]);
  if (witness.state.codeHash !== model.validatorCodeHash) throw Error('Dossier validator differs from the received runtime');
  const verified = await storage(witness, slot, 1n);
  const args = [configurationHash, profile, witness.state, verified.proof];
  await reader.proveNativeDossier.staticCall(...args, at);
  return { configurationHash, profile, sourceBlockHash: witness.state.blockHash, status: 'prepared',
    transaction: { to: readerAddress, value: '0', data: readerInterface.encodeFunctionData('proveNativeDossier', args) } };
}
module.exports = { prepareSourceDossier, prepareNativeTemplates, prepareDossierProof };

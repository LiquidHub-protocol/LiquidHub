'use strict';

const fs = require('node:fs');
const { ethers,loadManifest,buildCommand } = require('../contract_commands');
const abis = require('../abi.json');
const coder = ethers.AbiCoder.defaultAbiCoder();

// Both EIP-1186 proofs refer to one finalized header. The receiving contract
// rechecks its state root, the two accounts and their exact storage slots.
async function witness(source,chain,network,header,account,slot) {
  const p=await source.send('eth_getProof',[account,[slot],ethers.toQuantity(header.number)]);
  const row=p.storageProof?.[0];
  if(p.address?.toLowerCase()!==account.toLowerCase() || !row || BigInt(row.key)!==BigInt(slot) ||
      !Array.isArray(row.proof) || !Array.isArray(p.accountProof))throw Error('Incomplete storage proof from the target chain');
  return [[String(chain),network,header.hash,account,p.codeHash,p.accountProof],row.proof];
}

async function prepare(manifest,dossier,finalizedBlock,home,source) {
  if(manifest.chainId!==42161 || (await home.getNetwork()).chainId!==42161n || !ethers.isHexString(finalizedBlock,32))throw Error('Arbitrum manifest and finalized target block hash required');
  const binding=manifest.contracts.addressReview;
  if(!binding || binding.name!=='PoolExternalAddressReview'||ethers.keccak256(await home.getCode(binding.address))!==binding.codeHash)throw Error('Address review does not match the Arbitrum manifest');
  const review=new ethers.Contract(binding.address,abis.PoolExternalAddressReview,home);
  const r=dossier.request;
  if(!r || BigInt(r.chainId)===(await home.getNetwork()).chainId || BigInt(r.chainId)!==(await source.getNetwork()).chainId ||
      ethers.keccak256(dossier.configuration)!==r.configurationHash)throw Error('Dossier and target chain disagree');
  const trailer=coder.decode(['address','address','uint256','bytes32'],'0x'+dossier.configuration.slice(-256));
  const marker=ethers.id('LIQUIDHUB_POOL_AUTHOR_V1');
  if(trailer[3]!==marker || trailer[1]===ethers.ZeroAddress || !ethers.isHexString(r.rpcReportDigest,32) || r.rpcReportDigest===ethers.ZeroHash)throw Error('Funded keeper commitment required');
  const catalogue=new ethers.Contract(await review.catalogue(),abis.PoolCatalogue,home);
  const [model,admitted]=await catalogue.model(r.modelId);
  if(!admitted || BigInt(r.chainId)!==model.chainId)throw Error('Remote model unavailable');
  const mirror=new ethers.Contract(model.validator,abis.GovernanceRemoteFamilyMirror,home);
  const [remote,bind,identity]=await Promise.all([mirror.remoteModel(r.modelId),mirror.chainBindings(),review.identityOf(r)]);
  const admissions=new ethers.Contract(await catalogue.admissionRegistry(),abis.GovernanceAdmissionRegistry,home);
  const [, ,network]=await admissions.chains(r.chainId);
  const header=await source.send('eth_getBlockByHash',[finalizedBlock,false]);
  if(!header || header.hash.toLowerCase()!==finalizedBlock.toLowerCase())throw Error('Finalized target header unavailable');
  const governor=new ethers.Contract(await catalogue.governance(),['function registry() view returns(address)'],home);
  const registry=new ethers.Contract(await governor.registry(),['function poolIdentitySlot(bytes32) pure returns(bytes32)'],home);
  const keeperSlot=ethers.keccak256(coder.encode(['bytes32','bytes32','address','bytes32'],[marker,r.configurationHash,trailer[1],r.rpcReportDigest]));
  const instanceSlot=await registry.poolIdentitySlot(identity);
  const [[s,proof],[d,absence]]=await Promise.all([witness(source,r.chainId,network,header,remote.factory,keeperSlot),
    witness(source,r.chainId,network,header,bind.registry,instanceSlot)]);
  const args=[r,s,proof,d,absence];
  await review.proveRemoteKeeper.staticCall(...args);
  const command='pool/prove-remote-keeper';
  buildCommand(command,args,manifest,abis);
  return {schema:'liquidhub.multichain.jobs.v1',chainId:42161,jobs:[{command,args}]};
}
async function main(){
  const [manifestFile,dossierFile,block]=process.argv.slice(2);
  if(!block || !process.env.GOVERNANCE_RPC_URL || !process.env.TARGET_RPC_URL)throw Error('Supply manifest, prepared dossier, finalized block hash and both read-only RPCs');
  const home=new ethers.JsonRpcProvider(process.env.GOVERNANCE_RPC_URL),source=new ethers.JsonRpcProvider(process.env.TARGET_RPC_URL);
  try{console.log(JSON.stringify(await prepare(loadManifest(manifestFile),JSON.parse(fs.readFileSync(dossierFile,'utf8')),block,home,source),null,2));}
  finally{home.destroy();source.destroy();}
}
if(require.main===module)main().catch(()=>{console.error('Unable to prove keeper funding history and vacant pool identity at this finalized block.');process.exitCode=1;});
module.exports={prepare,witness};

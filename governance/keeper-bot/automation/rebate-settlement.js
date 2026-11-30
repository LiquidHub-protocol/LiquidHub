// SPDX-License-Identifier: MIT
'use strict';
const { ethers } = require('../contract_commands');
const MAX_SETTLEMENTS = 2;
const MAX_LOTS = 32;
const LOG_BLOCKS = 5000;
const LOG_PAGES = 4;
const MAX_LOGS = 4096;
const EXPOSURE_EVENT = new ethers.Interface(['event ExposureRecorded(address indexed source,address indexed wallet,uint256 shares,uint256 creditedUsdE8,uint64 generation)']);
const REGISTRY_ABI = ['function isRegistered(address) view returns(bool)'];
const VAULT_ABI = ['function feeRebate() view returns(address)', 'function rangeManager() view returns(address)', 'function treasuryAddress() view returns(address)'];
const ESCROW_ABI = ['function pool() view returns(address)', 'function governance() view returns(address)', 'function feeCollector() view returns(address)', 'function treasury() view returns(address)', 'function nextLot(address) view returns(uint256)', 'function lotCount() view returns(uint256)', 'function settle(address,uint256) returns(uint256)',
  'function lots(uint256) view returns(uint64 startBlock,uint64 endBlock,uint64 startTime,uint64 endTime,uint256 shares,uint256 reserve0,uint256 reserve1,uint256 resolvedShares,uint256 allocated0,uint256 allocated1)',
  'function sharesAt(address,uint256) view returns(uint256)', 'function effectiveRate(address,uint256) view returns(bool known,uint256 bps)'];
const escrowInterface = new ethers.Interface(ESCROW_ABI);
const same = (a,b) => String(a).toLowerCase() === String(b).toLowerCase();
const address = value => ethers.isAddress(value) && !same(value,ethers.ZeroAddress);
function initialState(manifest) {
  if (!Number.isSafeInteger(manifest.deploymentBlock) || manifest.deploymentBlock < 0) throw Error('Verified deploymentBlock required for rebate discovery');
  return { schemaVersion:1, chainId:manifest.chainId, exposure:manifest.contracts.exposure.address,
    nextBlock:manifest.deploymentBlock, lastBlock:null, lastHash:null, cursor:0, accounts:[] };
}
/** This cursor is a reconstructable event projection, never membership, balances
 * or a right to payment. Settlement independently checks the funded on-chain lot. */
async function discoverAccounts({manifest,provider,state,block,logBlocks=LOG_BLOCKS,logPages=LOG_PAGES}) {
  if(!Number.isSafeInteger(logBlocks)||logBlocks<1||logBlocks>50000||!Number.isSafeInteger(logPages)||logPages<1||logPages>4)throw Error('Invalid bounded discovery page');
  if (!state || state.schemaVersion!==1 || state.chainId!==manifest.chainId || !same(state.exposure,manifest.contracts.exposure.address)
      || !Number.isSafeInteger(state.nextBlock)||state.nextBlock<manifest.deploymentBlock||!Number.isSafeInteger(state.cursor)||state.cursor<0
      || !Array.isArray(state.accounts)||state.accounts.some(item=>!address(item.vault)||!address(item.wallet))) state=initialState(manifest);
  if(state.lastBlock!==null){const previous=await provider.getBlock(state.lastBlock);if(!previous||previous.hash!==state.lastHash)state=initialState(manifest);}
  const accounts=new Map(state.accounts.map(item=>[`${item.vault.toLowerCase()}:${item.wallet.toLowerCase()}`,item]));
  for(let page=0;page<logPages&&state.nextBlock<=block.number;page++){
    const end=Math.min(block.number,state.nextBlock+logBlocks-1);
    const logs=await provider.getLogs({address:manifest.contracts.exposure.address,topics:[EXPOSURE_EVENT.getEvent('ExposureRecorded').topicHash],fromBlock:state.nextBlock,toBlock:end});
    if(!Array.isArray(logs)||logs.length>MAX_LOGS)throw Error('Rebate event page too large');
    for(const log of logs){
      if(log.removed||!same(log.address,manifest.contracts.exposure.address)||log.blockNumber<state.nextBlock||log.blockNumber>end)throw Error('Invalid rebate event provenance');
      const item=EXPOSURE_EVENT.parseLog(log);const vault=ethers.getAddress(item.args.source),wallet=ethers.getAddress(item.args.wallet);
      if(!address(vault)||!address(wallet))throw Error('Invalid rebate account');
      accounts.set(`${vault.toLowerCase()}:${wallet.toLowerCase()}`,{vault,wallet});
      // Permanent anti-inflation shares carry no premium; resolving them frees
      // only their funded commission fraction back to the existing Treasury.
      accounts.set(`${vault.toLowerCase()}:0x000000000000000000000000000000000000dead`,{vault,wallet:'0x000000000000000000000000000000000000dEaD'});
    }
    const anchor=await provider.getBlock(end);if(!anchor?.hash)throw Error('Rebate event anchor unavailable');
    state={...state,nextBlock:end+1,lastBlock:end,lastHash:anchor.hash};
  }
  const canonical=await provider.getBlock(block.number);if(!canonical||canonical.hash!==block.hash)throw Error('Rebate discovery block changed');
  return {...state,accounts:[...accounts.values()]};
}
async function authenticatedEscrow({vault,governance,registry,provider,at,contract=(to,abi)=>new ethers.Contract(to,abi,provider)}) {
  if(!await registry.isRegistered(vault,at))throw Error('Rebate source is not registered');
  const source=contract(vault,VAULT_ABI);const rebate=await source.feeRebate(at);
  if(!address(rebate)||await provider.getCode(rebate,at.blockTag)==='0x')throw Error('Rebate source has no escrow');
  const escrow=contract(rebate,ESCROW_ABI);
  const [pool,gov,collector,treasury,manager,destination]=await Promise.all([escrow.pool(at),escrow.governance(at),escrow.feeCollector(at),escrow.treasury(at),source.rangeManager(at),source.treasuryAddress(at)]);
  if(!same(pool,vault)||!same(gov,governance)||!same(collector,manager)||!same(treasury,destination))throw Error('Rebate escrow binding mismatch');
  return {rebate,escrow};
}
async function maintainRebates({manifest,provider,governance,governanceAddress=manifest.contracts.governance?.address,state,sender,send=false,contract=(to,abi)=>new ethers.Contract(to,abi,provider),maxSettlements=MAX_SETTLEMENTS,logBlocks=LOG_BLOCKS,logPages=LOG_PAGES}) {
  if(!Number.isSafeInteger(maxSettlements)||maxSettlements<1||maxSettlements>MAX_SETTLEMENTS)throw Error('Invalid settlement cap');
  const latest=await provider.getBlock('latest');const confirmations=Number(manifest.confirmations||12);
  if(!latest||!Number.isSafeInteger(confirmations)||confirmations<1||confirmations>100)throw Error('Confirmed rebate block required');
  const block=await provider.getBlock(Math.max(0,latest.number-confirmations));if(!block?.hash)throw Error('Confirmed rebate block unavailable');
  state=await discoverAccounts({manifest,provider,state,block,logBlocks,logPages});
  const at={blockTag:block.number};const registryAddress=await governance.registry(at);const registry=contract(registryAddress,REGISTRY_ABI);
  const seen=new Set(),results=[];let sent=0;const count=state.accounts.length;
  // At most sixteen account reads per cycle, round-robin; a large backlog never
  // starves normal governance maintenance or the tail of historical depositors.
  for(let checked=0;checked<Math.min(count,16)&&sent<maxSettlements;checked++){
    const index=state.cursor%count;state.cursor=(index+1)%count;const item=state.accounts[index];
    try{
      const received=await authenticatedEscrow({...item,governance:governanceAddress,registry,provider,at,contract});
      const key=`${received.rebate.toLowerCase()}:${item.wallet.toLowerCase()}`;if(seen.has(key))continue;seen.add(key);
      const [cursor,lots]=await Promise.all([received.escrow.nextLot(item.wallet,at),received.escrow.lotCount(at)]);
      if((cursor===0n?1n:cursor)>lots)continue;
      const data=escrowInterface.encodeFunctionData('settle',[item.wallet,MAX_LOTS]);
      const prepare=async()=>{
        const now=await provider.getBlock('latest');const live=await authenticatedEscrow({...item,governance:governanceAddress,registry,provider,at:{blockTag:now.number},contract});
        if(!same(live.rebate,received.rebate))throw Error('Rebate binding changed');
        const output=await provider.call({to:received.rebate,data});const [processed]=escrowInterface.decodeFunctionResult('settle',output);
        return processed===0n?null:{to:received.rebate,data};
      };
      if(!await prepare()){
        if (manifest.contracts.coordinator && same(governanceAddress,manifest.contracts.coordinator.address)) {
          const lot=cursor===0n?1n:cursor;
          const [period,shares,rate]=await Promise.all([received.escrow.lots(lot,at),
            received.escrow.sharesAt(item.wallet,lot,at),received.escrow.effectiveRate(item.wallet,lot,at)]);
          if (BigInt(period.endBlock)<BigInt(block.number) && shares>0n && !rate[0])
            results.push({vault:item.vault,wallet:item.wallet,proofRequest:{mode:'eligibility',escrow:received.rebate,lot:String(lot),wallet:item.wallet}});
        }
        continue;
      }
      if(!send){results.push({vault:item.vault,wallet:item.wallet,simulated:true});sent++;continue;}
      if(!sender)throw Error('Shared signer transaction service required');
      const tx=await sender.execute('rebate:settle',prepare);
      results.push({vault:item.vault,wallet:item.wallet,...(tx.skipped?{skipped:tx.skipped}:{transactionHash:tx.transactionHash})});
      if(!tx.skipped)sent++;
    }catch(error){
      if(/^(GOVERNANCE_|SIGNER_LOCK_)/.test(String(error.code||'')))throw error;
      // One unknown history/bad source cannot prevent other wallets or the
      // normal governance cycle. No claim is paid and no bounty is requested.
      results.push({vault:item.vault,wallet:item.wallet,skipped:'No funded executable settlement or RPC unavailable'});
    }
  }
  return {state,results,observedBlock:block.number};
}
module.exports={MAX_SETTLEMENTS,MAX_LOTS,LOG_BLOCKS,LOG_PAGES,initialState,discoverAccounts,authenticatedEscrow,maintainRebates,EXPOSURE_EVENT,ESCROW_ABI};

'use strict';
require('../runtime-security.cjs').assertPatchedNode();
const fs=require('node:fs'),path=require('node:path');
const {ethers,loadManifest,MULTICHAIN_CONTRACT_NAMES}=require('../contract_commands');
const {GovernanceTransactions,stateDirectory}=require('./signer-transactions');
const {loadJobs,readTasks,executeTasks}=require('./multichain-maintenance');
const {maintainRebates,LOG_BLOCKS}=require('./rebate-settlement');

// Standalone source-chain operator. The ordinary Arbitrum runner uses exactly
// the same tasks. This process never votes or grants a role; the wallet only
// pays its own local gas and an explicitly opted-in one-off relay fee.
async function main(env=process.env,argv=process.argv.slice(2)){
  if(!env.GOVERNANCE_RPC_URL||!env.GOVERNANCE_MANIFEST)throw Error('Operator RPC and manifest required');
  const manifest=loadManifest(env.GOVERNANCE_MANIFEST),abis=JSON.parse(fs.readFileSync(path.join(__dirname,'../abi.json'),'utf8'));
  const provider=new ethers.JsonRpcProvider(env.GOVERNANCE_RPC_URL,undefined,{batchMaxCount:16});
  const send=argv.includes('--send'),once=argv.includes('--once'),cadence=Math.max(60,Number(env.GOVERNANCE_INTERVAL_SECONDS||900));
  if(!Number.isFinite(cadence)||(await provider.getNetwork()).chainId!==BigInt(manifest.chainId))throw Error('Operator network/cadence mismatch');
  const names={...MULTICHAIN_CONTRACT_NAMES,addressReview:'PoolExternalAddressReview',exposure:'GovernanceExposureJournal',membership:'GovernanceMembership',gateway:'GovernanceChainGateway',principalWitness:'LPPrincipalWitness'},contracts={};
  for(const[key,name]of Object.entries(names)){
    const entry=manifest.contracts[key];if(!entry||entry.address===ethers.ZeroAddress)continue;
    if(entry.name!==name||!ethers.isHexString(entry.codeHash,32)||ethers.keccak256(await provider.getCode(entry.address))!==entry.codeHash)throw Error('Port runtime mismatch');
    contracts[key]=new ethers.Contract(entry.address,abis[name],provider);
  }
  const signer=send?new ethers.Wallet(env.GOVERNANCE_PRIVATE_KEY||'',provider):null;
  const sender=send?new GovernanceTransactions({provider,signer,chainId:manifest.chainId,stateDir:stateDirectory(env)}):null;
  let stopped=false,cursor=0,jobCursor=0,wake,rebateState;
  const stop=()=>{stopped=true;wake?.();};process.once('SIGTERM',stop);process.once('SIGINT',stop);
  try{do{
    try{
      await sender?.reconcile();
      const wallets=env.GOVERNANCE_MULTICHAIN_WALLETS_FILE?JSON.parse(fs.readFileSync(env.GOVERNANCE_MULTICHAIN_WALLETS_FILE,'utf8')).wallets:[];
      const jobs=loadJobs(env.GOVERNANCE_MULTICHAIN_JOBS_FILE,manifest.chainId);
      const task=await readTasks({contracts,provider,manifest,wallets,cursor,jobs,jobCursor,allowRelay:env.GOVERNANCE_MULTICHAIN_RELAY==='true',maxRelayFeeWei:env.GOVERNANCE_MAX_RELAY_FEE_WEI||'1000000000000000'});cursor=task.cursor;jobCursor=task.jobCursor;
      const results=await executeTasks(task.actions,{contracts,provider,manifest,abis,signer,sender,send,
        allowRelay:env.GOVERNANCE_MULTICHAIN_RELAY==='true',maxRelayFeeWei:env.GOVERNANCE_MAX_RELAY_FEE_WEI||'1000000000000000'});
      let rebates;
      if (contracts.coordinator && contracts.exposure && env.GOVERNANCE_REBATE_SETTLEMENT !== 'false') {
        try {
          const settled = await maintainRebates({manifest,provider,governance:contracts.coordinator,
            governanceAddress:manifest.contracts.coordinator.address,state:rebateState,sender,send,
            logBlocks:Number(env.GOVERNANCE_REBATE_LOG_BLOCKS || LOG_BLOCKS)});
          rebateState = settled.state;
          rebates = {observedBlock:settled.observedBlock,results:settled.results};
        } catch { rebates = {unavailable:true}; }
      }
      const handoffHistory=task.handoffHistory.length?task.handoffHistory:undefined;
      process.stdout.write(JSON.stringify({mode:send?'send':'simulation',chainId:manifest.chainId,actions:results,handoffHistory,rebates})+'\n');
    }catch{process.stderr.write('Public checkpoint work unavailable; no balance or eligibility was guessed.\n');}
    if(once||stopped)break;
    await new Promise(resolve=>{const timer=setTimeout(resolve,cadence*1000);wake=()=>{clearTimeout(timer);resolve();};});
  }while(!stopped);}finally{provider.destroy();process.removeListener('SIGTERM',stop);process.removeListener('SIGINT',stop);}
}
if(require.main===module)main().catch(()=>{process.stderr.write('Multichain source runner configuration invalid; credentials are not logged.\n');process.exitCode=1;});
module.exports={main};

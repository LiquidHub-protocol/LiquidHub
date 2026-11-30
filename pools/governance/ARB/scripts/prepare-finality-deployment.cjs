#!/usr/bin/env node
'use strict';
const fs=require('node:fs'),path=require('node:path');
const{ethers}=require('../contract_commands');
const FACTORY='0x4e59b44847b379578588920cA78FbF26c0B4956C';
function prepare({oracle,observer,router}){
 if(!ethers.isAddress(router)||router===ethers.ZeroAddress)throw Error('Received Ethereum CCIP router required');
 const jobs=[];function deploy(name,artifact,args,salt){
  const init=ethers.concat([artifact.bytecode.object,new ethers.Interface(artifact.abi).encodeDeploy(args)]);
  if(!ethers.isHexString(init)||ethers.dataLength(init)>49152)throw Error('Invalid or excessive received initcode');
  const address=ethers.getCreate2Address(FACTORY,salt,ethers.keccak256(init));jobs.push({name,address,salt,initCode:init,initCodeHash:ethers.keccak256(init),transaction:{chainId:1,to:FACTORY,value:'0',data:ethers.concat([salt,init])}});return address;
 }
 const finality=deploy('EthereumFinalityOracle',oracle,[],ethers.id('LIQUIDHUB_ETHEREUM_FINALITY_V1'));
 const address=deploy('RollupStateOracle',observer,[finality,router],ethers.id('LIQUIDHUB_ROLLUP_OBSERVER_V1'));
 return{schema:'liquidhub.finality-deployment.v1',chainId:1,ethereumFinality:finality,ethereumStateOracle:address,stateVerifier:ethers.getCreateAddress({from:address,nonce:1}),router,jobs,networkBroadcast:false,
  instructions:'Preserve this exact received initcode bundle before sealing Arbitrum. Ethereum construction is only needed for the first remote chain; do not regenerate pinned addresses from later source changes.'};
}
if(require.main===module){try{const[router,output]=process.argv.slice(2);if(!router||!output)throw Error('Usage: Ethereum-router new-finality-deployment.json');const artifact=n=>JSON.parse(fs.readFileSync(path.join(__dirname,'../out',`${n}.sol`,`${n}.json`)));const result=prepare({oracle:artifact('EthereumFinalityOracle'),observer:artifact('RollupStateOracle'),router});fs.writeFileSync(output,JSON.stringify(result,null,2)+'\n',{flag:'wx'});process.stdout.write(`Counterfactual observer ${result.ethereumStateOracle}; no transaction.\n`);}catch(e){process.stderr.write(e.message+'\n');process.exitCode=1;}}
module.exports={prepare,FACTORY};

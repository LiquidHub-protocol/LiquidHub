'use strict';
const fs=require('node:fs');const path=require('node:path');
const{artifactLayout,envKey}=require('./scripts/runtime-layout');
const contracts=['CanonicalSuiteDeployer','ApprovedPoolFactory','PoolSuiteInstaller','UniswapV3SuiteValidator','PoolDependencyRotation','UniswapV3MarketRisk','NativeV3StartupValidation'];
function exportAbis(root=__dirname,factoryArtifacts=path.join(root,'out')){const result={};for(const name of contracts)result[name]=JSON.parse(fs.readFileSync(path.join(factoryArtifacts,`${name}.sol`,`${name}.json`),'utf8')).abi;
 result.IRemoteValidator=JSON.parse(fs.readFileSync(path.join(factoryArtifacts,'RemotePoolInterfaces.sol','IRemoteValidator.json'),'utf8')).abi;
 fs.writeFileSync(path.join(root,'abi.json'),JSON.stringify(result,null,2)+'\n');
 const poolAbis={},poolLayout={schema:'liquidhub.pool-runtime-layout.v1',schemaVersion:1};
 for(const variant of ['Standard','DN']){
  const folder=variant==='DN'?'UNI-ARB-WETH-USDC-DN':'UNI-ARB-WETH-USDC',nativeRoot=path.resolve(root,'../..',folder,'out');
  const kinds={vault:'MultiUserVault',rangeManager:'RangeManager',engine:'RangeStrategyEngine',module:'SecureBotModule',treasury:'Treasury',pause:'PauseController',...(variant==='DN'?{hedge:'AaveHedgeManager'}:{}),rebate:'GovernanceFeeRebate'};
  const artifact=name=>JSON.parse(fs.readFileSync(path.join(name==='GovernanceFeeRebate'?path.resolve(root,'../../governance/ARB/out'):nativeRoot,`${name}.sol`,`${name}.json`),'utf8'));
  poolAbis[variant]={};const layout={contracts:{},libraries:{}};poolLayout[variant]=layout;const queue=[];
  const addLinks=received=>{for(const[source,names]of Object.entries(received.linkReferences))for(const name of Object.keys(names)){
   if(layout.libraries[name]){if(layout.libraries[name].source!==source)throw Error('Ambiguous native library name');continue;}
   const compiled=artifact(name),lib=artifactLayout(compiled,name);if(lib.source!==source)throw Error('Linked artifact source mismatch');layout.libraries[name]={...lib,envKey:envKey(name),abi:compiled.abi};queue.push(name);
  }};
  for(const[kind,name]of Object.entries(kinds)){const compiled=artifact(name);poolAbis[variant][kind]=compiled.abi;layout.contracts[kind]=artifactLayout(compiled,name);addLinks(layout.contracts[kind]);}
  poolAbis[variant].conversionFallback=artifact('TreasuryConversionFallback').abi;
  for(let i=0;i<queue.length;i++){if(queue.length>32)throw Error('Too many native libraries');addLinks(layout.libraries[queue[i]]);}
 }
 fs.writeFileSync(path.join(root,'pool-abis.json'),JSON.stringify(poolAbis,null,2)+'\n');
 fs.writeFileSync(path.join(root,'pool-layout.json'),JSON.stringify(poolLayout,null,2)+'\n');return result;}
if(require.main===module)exportAbis(__dirname,process.env.FACTORY_ARTIFACTS_DIR||path.join(__dirname,'out'));module.exports={exportAbis,contracts};

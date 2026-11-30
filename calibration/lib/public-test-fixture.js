'use strict';
// Synthetic documents exercise the exact formats. They are not a received audit,
// economic calibration, mainnet receipt or approval of an actual pool.
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),os=require('node:os'),path=require('node:path'),crypto=require('node:crypto');
const {id}=require('ethers');const{sha256}=require('./io');
const {feePolicy,adjustedEconomics,validateWindows,receiveEvidence,PARITY_ARRAYS,receiveHoldout,forgeParityResult}=(require('node:fs').existsSync(require('node:path').join(__dirname,'factory-evidence.cjs'))?require('./factory-evidence.cjs'):require('../governance/factory-evidence.cjs'));
const pool='0x1111111111111111111111111111111111111111',token0='0x2222222222222222222222222222222222222222',token1='0x3333333333333333333333333333333333333333';
const period=90*86400,epoch=900;
const metrics={poolFeePips:500,confirmedShadowFeesUsd8:'10000000000',modeledTransitionCostUsd8:'200000000',estimatedOperationalGasUsd8:'10000000'};
const dnCosts={confirmedLpFeesBase:metrics.confirmedShadowFeesUsd8,rangeExecutionCostBase:metrics.modeledTransitionCostUsd8,cumulativeBorrowInterestBase:'100000000',cumulativeHedgeSwapCostBase:'200000000',cumulativeFlashLoanPremiumBase:'25000000',includedExecutionCostsBase:'525000000',allInFeeEfficiencyBase:'9475000000'};
const dnRobustness=Object.fromEntries(['qualifiesFeeAndSafety','qualifies','positiveAllInFeeEfficiencyInEveryPeriod','respectsExecutionGuardInEveryPeriod','noModeledExecutionFailure','healthFactorRemainsAboveRepairTrigger','criticalDriftResolvedWithinBudget','instantaneousHedgeExposureWithinEmergencyBudget','sustainedHedgeExposureWithinBudget'].map(k=>[k,true]));
const profiles={};
function fixture(t,profile='EXPOSED'){
 const dir=fs.mkdtempSync(path.join(os.tmpdir(),'lh-evidence-'));t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));
 const sign=o=>({...o,integrity:{payloadSha256:sha256(o)}}),save=(file,o)=>fs.writeFileSync(path.join(dir,file),JSON.stringify(o));
 const unsigned=file=>{const{integrity,...o}=JSON.parse(fs.readFileSync(path.join(dir,file)));return o;};
 const patch=(file,mutate)=>{const o=unsigned(file);mutate(o);save(file,sign(o));};
 const p=profile==='DN'?'DELTA_NEUTRAL':profile;
 if(!profiles[p])profiles[p]=Array.from({length:4},(_,i)=>{const start=1700000000+i*period;const observations=Array.from({length:period/epoch+1},(_,j)=>({timestamp:start+j*epoch,blockNumber:100000+i*100000+j,price0:'200000000000',price1:'100000000',spotTick:10,tacticalTwapTick:10,strategicTwapTick:10}));return{schema:'liquidhub.range-strategy-history.v1',source:{chainId:'42161',poolAddress:pool,token0,token1,poolFeePips:500,fromTimestamp:start,toTimestamp:start+period},strategyConfig:{profile:p,epochSeconds:epoch,tickSpacing:10,token0Decimals:18,token1Decimals:6},collection:{noLookAhead:true,sampleEveryEpochs:1},observations,eventIntervals:[],integrity:{observationsSha256:sha256(observations),eventIntervalsSha256:sha256([])}};});
 const d=profiles[p];d.forEach((o,i)=>save(`d${i}.json`,o));
 const candidate={minEdgeBps:300,...(profile==='DN'||profile==='STABLE'?{profile:p}:{})};
 const h={schema:profile==='DN'?'liquidhub.range-strategy-dn-untouched-holdout-validation.v1':'liquidhub.range-strategy-untouched-holdout-validation.v1',methodology:{candidateFrozenBeforeHoldout:true,holdoutUsedForRetuning:false,candidateReplacementAllowed:false,noRetuningOnHoldout:true},optimization:{primaryCandidateId:'frozen-candidate',payloadSha256:'a'.repeat(64)},holdout:{chainId:'42161',poolAddress:pool,observationsSha256:d[3].integrity.observationsSha256},selected:profile==='DN'?{strategyConfig:candidate,hedgeConfig:{operationalHfBufferBps:5000},robustness:{...dnRobustness},periods:[{metrics:{...metrics},dnEconomics:{...dnCosts}}]}:{id:'frozen-candidate',config:candidate,holdoutMetrics:{...metrics}},checks:{...dnRobustness},holdoutAccepted:true,configurationApproved:true,acceptance:{passed:true}};
 save('holdout.json',sign(h));
 const scenarios=[];for(const share of [10,100,500])for(const impact of [10000,20000,30000])for(const adverse of [0,5,10])scenarios.push({liquidityShareBps:share,impactMultiplierBps:impact,additionalAdverseExecutionBps:adverse,periods:d.map(()=>({metrics:{...metrics},...(profile==='DN'?{dnEconomics:{...dnCosts}}:{})}))});
 save('sensitivity.json',sign({schema:profile==='DN'?'liquidhub.range-strategy-dn-execution-sensitivity.v1':'liquidhub.range-strategy-execution-sensitivity.v1',methodology:{candidateFrozen:true,candidateRetuned:false},optimization:{...h.optimization},datasets:d.map(x=>({observationsSha256:x.integrity.observationsSha256})),scenarios}));
 const strategyConfig={...d[3].strategyConfig,...candidate};const arrays=Object.fromEntries(PARITY_ARRAYS.map(k=>[k,Array(500).fill(0)]));arrays.blockNumbers=d[3].observations.slice(0,500).map(o=>o.blockNumber);arrays.timestamps=d[3].observations.slice(0,500).map(o=>o.timestamp);
 save('fixture.json',sign({schema:'liquidhub.range-strategy-fork-fixture.v2',profile:p,provenance:{strategyConfigSha256:sha256(strategyConfig)},source:{cases:500,poolAddress:pool,observationsSha256:d[3].integrity.observationsSha256},strategyConfig,arrays}));
 save('forge.json',{'test/RangeStrategyForkParity.t.sol:RangeStrategyForkParityTest':{test_results:{'testHistoricalForkParity()':{status:'Success'}}}});
 save('economics.json',sign({schema:'liquidhub.range-strategy-historical-economics.v2',dataset:{profile:p,observationsSha256:d[3].integrity.observationsSha256},methodology:{exactEconomicEvidence:false},variants:{hybrid:{...metrics}}}));
 const input={schema:'liquidhub.factory-evidence-input.v1',chainId:42161,dexPool:pool,profile,feePips:500,commissionBps:1000,datasets:d.map((_,i)=>`d${i}.json`),holdoutValidation:'holdout.json',sensitivity:'sensitivity.json',forkFixture:'fixture.json',forgeReport:'forge.json',economics:'economics.json',configurationHash:id('synthetic config'),sourceDigest:id('synthetic source'),modelId:id('synthetic model')};
 const subject={chainId:42161,dexPool:pool,profile,feePips:500,configurationHash:input.configurationHash,sourceDigest:input.sourceDigest,modelId:input.modelId};
 for(const kind of ['audit','transactions','stress']){const bytes=Buffer.from(`SYNTHETIC UNIT TEST ${kind}. No actual audit or transaction.`);save(`original-${kind}.json`,{unitTestOnly:true,contents:bytes.toString()});const file=fs.readFileSync(path.join(dir,`original-${kind}.json`));const review={schema:`liquidhub.factory-${kind}-evidence.v1`,subject,files:[{path:`original-${kind}.json`,sha256:crypto.createHash('sha256').update(file).digest('hex')}],independent:true,reviewer:'Synthetic Reviewer',scopeIncludesAllLinkedLibraries:true,unresolved:{critical:0,high:0},passed:true,gasAndDataFeesMeasured:true,environment:'archive-fork',actions:['firstMint','deposit','partialWithdraw','fullWithdraw','rebalance','conversion','adjustHedge','repairHealthFactor','flashLoan'],scenarios:['depthShock','depeg','staleOracle','withdrawalRun','aggregateCapacity','debtInterest','aaveLiquidity','hfRepair']};save(`${kind}.json`,sign(review));input[`${kind}Evidence`]=`${kind}.json`;}
 return{dir,input,d,save,sign,patch,unsigned,run:opts=>receiveEvidence(input,dir,opts)};
}

module.exports={fixture,metrics,dnCosts};

// SYNTHETIC ONLY: format integration for automatic receipts and delivery. Real
// executions are received separately; this helper never supplies production data.
function automaticReviews(root, subject, configuration) {
 const {ethers}=require('ethers'),x=require('./public-execution'),{NODE_ABI}=require('../../pools/factory/ARB/scripts/rpc-preflight');
 const directory='execution-001';fs.mkdirSync(path.join(root,directory),{recursive:true});
 const save=(name,value)=>fs.writeFileSync(path.join(root,name),JSON.stringify(value));
 const file=n=>({path:n,sha256:rawFileHash(path.join(root,n))});
 const address=n=>ethers.getAddress('0x'+n.toString(16).padStart(40,'0'));
 const contract=subject.profile==='DN'?'PublicCalibrationDnExecutionTest':'PublicCalibrationExecutionTest';
 const tests=x.requirements(subject.profile).tests;
 save(directory+'/forge-execution.json',{['calibration/PublicCalibrationExecution.t.sol:'+contract]:{test_results:Object.fromEntries(tests.map(n=>[n,{status:'Success'}]))}});
 const kinds={deposit:['vault','deposit(uint256,uint256)',[0,1]],firstMint:['vault','processDepositPermissionless(uint256[],uint256[],address,address)',[[],[],address(1),address(2)]],conversion:['treasury','convertFeesToUSDC(address)',[address(1)]],partialWithdraw:['vault','withdrawPercentage(uint256)',[50]],fullWithdraw:['vault','withdrawPercentage(uint256)',[100]],rebalance:['rangeManager','rebalance(bytes32,uint256[],uint256[],address,address)',[ethers.id('synthetic decision'),[],[],address(1),address(2)]],adjustHedge:['hedge','adjustHedge()',[]],repairHealthFactor:['hedge','repairHealthFactor()',[]]};
 const l1Raw=NODE_ABI.encodeFunctionResult('gasEstimateL1Component',[20,10,100]),l1=x.l1Cost(l1Raw),feeAnchor={blockNumber:1,blockHash:ethers.id('synthetic fee anchor')};
 const cases=[];
 for(const action of x.requirements(subject.profile).cases){
  const[target,method,args]=kinds[action],iface=new ethers.Interface(['function '+method]);
  const c={schema:'liquidhub.public-calibration-transaction-case.v1',syntheticUnitTest:true,action,stateFile:action+'.state.json',from:address(9),vault:address(2),rangeManager:address(3),hedge:address(4),treasury:address(5),data:iface.encodeFunctionData(method,args),value:0,runtimeHash:ethers.id('synthetic runtime'),configuration,configurationHash:subject.configurationHash,timestamp:1000,blockNumber:2,requiresFlashLoan:action==='repairHealthFactor',checks:[{to:address(2),data:ethers.id('totalShares()').slice(0,10),result:'0x00'},{to:address(3),data:ethers.id('getOwnerPositions()').slice(0,10),result:'0x00'}]};c.to=c[target];
  save(directory+'/'+action+'.case.json',c);save(directory+'/'+c.stateFile,{syntheticUnitTest:true,accounts:[{address:address(1),storage:[]}]});
  const receipt={status:'0x1',gasUsed:'0x64',effectiveGasPrice:'0xa',to:c.to,from:c.from,logs:c.requiresFlashLoan?[{address:address(10),topics:[ethers.id('FlashLoan(address,address,address,uint256,uint8,uint256,uint16)')]}]:[]};
  cases.push({action,configurationHash:subject.configurationHash,calldataHash:ethers.keccak256(c.data),caseSha256:rawFileHash(path.join(root,directory,action+'.case.json')),stateSha256:rawFileHash(path.join(root,directory,c.stateFile)),postconditionsMatched:true,transaction:{data:c.data},receipt,cost:x.measuredCost(receipt,l1),l1:{...l1,...feeAnchor,response:l1Raw,callData:NODE_ABI.encodeFunctionData('gasEstimateL1Component',[c.to,false,c.data])}});
 }
 save(directory+'/costs.json',{schema:'liquidhub.public-calibration-operating-costs.v1',syntheticUnitTest:true,subject,cases,feeAnchor});
 const scenarios=x.requirements(subject.profile).scenarios;
 save(directory+'/stress-results.json',{schema:'liquidhub.public-calibration-stress-results.v1',syntheticUnitTest:true,subject,tests,scenarios});
 const automation={schema:'liquidhub.public-automatic-execution.v1',directory};
 const sign=body=>({...body,integrity:{payloadSha256:sha256(body)}});
 for(const kind of ['transactions','stress']){
  const names=kind==='transactions'?[directory+'/forge-execution.json',directory+'/costs.json',...x.requirements(subject.profile).cases.flatMap(a=>[directory+'/'+a+'.case.json',directory+'/'+a+'.state.json'])]:[directory+'/forge-execution.json',directory+'/stress-results.json'];
  save(kind+'.json',sign({schema:`liquidhub.factory-${kind}-evidence.v1`,syntheticUnitTest:true,subject,automation,files:names.map(file),passed:true,environment:'archive-fork',...(kind==='transactions'?{gasAndDataFeesMeasured:true,actions:[...x.requirements(subject.profile).cases,...(subject.profile==='DN'?['flashLoan']:[])]}:{scenarios})}));
 }
}
function rawFileHash(f){return crypto.createHash('sha256').update(fs.readFileSync(f)).digest('hex');}
module.exports.automaticReviews=automaticReviews;

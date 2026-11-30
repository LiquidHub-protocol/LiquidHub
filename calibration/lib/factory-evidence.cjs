#!/usr/bin/env node
'use strict';
// File integrity and candidate-scoped reception. This never audits code, approves
// a model, alters parameters, sends a transaction, or treats a shadow model as gas evidence.
const fs=require('node:fs'),path=require('node:path'),crypto=require('node:crypto');
const{keccak256,toUtf8Bytes,isAddress,isHexString}=require('ethers');
const{readVerifiedDataset,sha256}=require('./io');
const rawSha=bytes=>crypto.createHash('sha256').update(bytes).digest('hex');
const profileName=p=>p==='DN'?'DELTA_NEUTRAL':p;
const equal=(a,b)=>String(a).toLowerCase()===String(b).toLowerCase();
const integer=(n,label)=>{if(!/^(0|[1-9]\d*)$/.test(String(n))||typeof n==='number'&&!Number.isSafeInteger(n))throw Error(`Missing or invalid ${label}`);return BigInt(n);};
function verifiedReport(file){const payload=JSON.parse(fs.readFileSync(file,'utf8'));const{integrity,...body}=payload;if(integrity?.payloadSha256!==sha256(body))throw Error('Report integrity mismatch');return payload;}
function feePolicy(profile,fee){const cap=profile==='EXPOSED'?3000:['DN','STABLE'].includes(profile)?1000:0;if(!cap||!Number.isInteger(fee)||fee<=0||fee>cap)throw Error('Fee tier is outside its received profile');return cap;}
function adjustedEconomics(metrics,normalBps,{dnEconomics=null}={}){
 if(!Number.isInteger(normalBps)||normalBps<1000||normalBps>2000)throw Error('Protocol commission must be between 1000 and 2000 bps');
 const gross=integer(metrics.confirmedShadowFeesUsd8,'confirmed LP fees'),range=integer(metrics.modeledTransitionCostUsd8,'range execution costs');
 let borrow=0n,hedge=0n,flash=0n;
 if(dnEconomics){
  if(integer(dnEconomics.confirmedLpFeesBase,'DN confirmed fees')!==gross||integer(dnEconomics.rangeExecutionCostBase,'DN range costs')!==range)throw Error('DN economics do not match the received range metrics');
  borrow=integer(dnEconomics.cumulativeBorrowInterestBase,'Aave borrow interest');hedge=integer(dnEconomics.cumulativeHedgeSwapCostBase,'hedge execution');flash=integer(dnEconomics.cumulativeFlashLoanPremiumBase,'flash-loan premium');
  if(integer(dnEconomics.includedExecutionCostsBase,'DN included costs')!==range+borrow+hedge+flash||BigInt(dnEconomics.allInFeeEfficiencyBase)!==gross-range-borrow-hedge-flash)throw Error('Inconsistent DN cost sum');
 }
 const commission=gross*BigInt(normalBps)/10000n,costs=range+borrow+hedge+flash;
 const gas=metrics.estimatedOperationalGasUsd8===undefined?null:String(integer(metrics.estimatedOperationalGasUsd8,'estimated caller gas'));
 return{grossConfirmedFeesUsd8:String(gross),normalCommissionUsd8:String(commission),userNetConfirmedFeesUsd8:String(gross-commission),rangeExecutionCostsUsd8:String(range),aaveBorrowInterestUsd8:String(borrow),hedgeExecutionCostsUsd8:String(hedge),flashLoanPremiumUsd8:String(flash),lpExecutionCostsUsd8:String(costs),callerEstimatedGasUsd8:gas,userFeesLessExecutionUsd8:String(gross-commission-costs),gasEvidence:'Estimate only; actual gas/data-fee receipts are a separate required artifact.',bountyFundingNote:'Bounties are funded from protocol commission, never subtracted again from LP principal or net LP fees; caller gas and rewards are evaluated separately.'};
}
function validateWindows(datasets,chainId,poolAddress){
 if(datasets.length!==4)throw Error('Three development windows and one untouched holdout are required');
 const windows=datasets.map((d,index)=>{if(String(d.source.chainId)!==String(chainId)||!equal(d.source.poolAddress,poolAddress))throw Error('Market mismatch');const start=Number(d.source.fromTimestamp),end=Number(d.source.toTimestamp),epoch=d.strategyConfig?.epochSeconds||0;if(!Number.isSafeInteger(start)||!Number.isSafeInteger(end)||end-start<90*86400-epoch)throw Error('Each historical window must cover at least 90 days (one sample interval tolerance)');return{start,end,hash:d.integrity.observationsSha256,role:index===3?'holdout':'development'};});
 for(let i=1;i<windows.length;i++)if(windows[i].start<windows[i-1].end||windows[i].hash===windows[i-1].hash)throw Error('Overlapping or duplicated historical windows');
 return windows;
}
function validateHistory(d,input){
 const c=d.strategyConfig,s=d.source,obs=d.observations;
 if(c.profile!==profileName(input.profile)||s.poolFeePips!==input.feePips)throw Error('Wrong strategy family or historical DEX fee');
 if(!isAddress(s.token0)||!isAddress(s.token1)||equal(s.token0,s.token1)||!Number.isInteger(c.epochSeconds)||c.epochSeconds<=0||d.collection?.noLookAhead!==true)throw Error('Incomplete historical identity or no-lookahead policy');
 const step=c.epochSeconds*Number(d.collection?.sampleEveryEpochs||1),expected=Math.floor((s.toTimestamp-s.fromTimestamp)/step)+1;
 if(!Number.isSafeInteger(step)||step<1||!Array.isArray(obs)||obs.length<500||obs.length<Math.floor(expected*.95))throw Error('Incomplete historical observation coverage');
 for(let i=0;i<obs.length;i++){const o=obs[i];if(!Number.isSafeInteger(o.timestamp)||!Number.isSafeInteger(o.blockNumber)||o.blockNumber<1||o.timestamp<s.fromTimestamp||o.timestamp>s.toTimestamp||integer(o.price0,'USD price0')===0n||integer(o.price1,'USD price1')===0n)throw Error('Invalid historical observation');if(i&&(o.timestamp<=obs[i-1].timestamp||o.blockNumber<=obs[i-1].blockNumber))throw Error('Historical observations are not strictly ordered');}
 if(obs[0].timestamp!==s.fromTimestamp||obs.at(-1).timestamp!==s.toTimestamp)throw Error('Historical endpoints do not match the actual observations');
}
function receiveHoldout(holdout,d,input){
 const dn=input.profile==='DN';const schema=dn?'liquidhub.range-strategy-dn-untouched-holdout-validation.v1':'liquidhub.range-strategy-untouched-holdout-validation.v1';
 if(holdout.schema!==schema||holdout.methodology?.candidateFrozenBeforeHoldout!==true||holdout.holdout?.observationsSha256!==d.integrity.observationsSha256||String(holdout.holdout.chainId)!==String(input.chainId)||!equal(holdout.holdout.poolAddress,input.dexPool))throw Error('Wrong untouched holdout candidate or dataset');
 const selected=dn?holdout.selected?.strategyConfig:holdout.selected?.config;
 if(!selected||(selected.profile!==undefined&&selected.profile!==profileName(input.profile))||(input.profile==='STABLE'&&selected.profile!=='STABLE')||typeof holdout.optimization?.primaryCandidateId!=='string')throw Error('Missing frozen candidate identity');
 if(dn){
  const r=holdout.selected?.robustness;
  const mandatory=['qualifiesFeeAndSafety','qualifies','positiveAllInFeeEfficiencyInEveryPeriod','respectsExecutionGuardInEveryPeriod','noModeledExecutionFailure','healthFactorRemainsAboveRepairTrigger','criticalDriftResolvedWithinBudget','instantaneousHedgeExposureWithinEmergencyBudget','sustainedHedgeExposureWithinBudget'];
  if(holdout.holdoutAccepted!==true||holdout.methodology.noRetuningOnHoldout!==true||!holdout.selected?.hedgeConfig||mandatory.some(key=>r?.[key]!==true)||mandatory.some(key=>holdout.checks?.[key]!==true))throw Error('DN untouched holdout did not pass fee, Aave safety and freeze gates');
  if(!Array.isArray(holdout.selected.periods)||holdout.selected.periods.length!==1||!holdout.selected.periods[0].dnEconomics)throw Error('DN holdout must retain its distinct borrow, hedge and flash economics');
 }else if(holdout.configurationApproved!==true||holdout.acceptance?.passed!==true||holdout.methodology.holdoutUsedForRetuning!==false||holdout.methodology.candidateReplacementAllowed!==false||holdout.selected.id!==holdout.optimization.primaryCandidateId)throw Error('Unreceived untouched holdout');
 return selected;
}
const PARITY_ARRAYS=['actions','admissibleCandidateCounts','analyticalAnchorTicks','aaveVariableBorrowRateRay','blockNumbers','candidateCounts','currentScores','expectedFees','edges','fastVolatilityTicks','forecastFeeRates','forecastTrendTicks','forecastVolatilityTicks','learningUpdated','price0','price1','reasons','riskPenalties','slowVolatilityTicks','spotTicks','strategicTicks','tacticalTicks','targetScores','targetTickLower','targetTickUpper','thresholds','timestamps','transitionCosts','uncertainties'];
function receiveForkFixture(fixture,d,input,selected){
 const n=fixture.source?.cases;
 if(fixture.schema!=='liquidhub.range-strategy-fork-fixture.v2'||fixture.profile!==profileName(input.profile)||!Number.isSafeInteger(n)||n<500||fixture.source.observationsSha256!==d.integrity.observationsSha256||!equal(fixture.source.poolAddress,input.dexPool)||PARITY_ARRAYS.some(key=>!Array.isArray(fixture.arrays?.[key])||fixture.arrays[key].length!==n))throw Error('A complete 500-case native v2 fork fixture is required');
 if(fixture.provenance?.strategyConfigSha256!==sha256(fixture.strategyConfig)||Object.entries(selected).some(([key,value])=>sha256(fixture.strategyConfig?.[key])!==sha256(value)))throw Error('Fork fixture does not replay the frozen candidate');
 const points=new Map(d.observations.map(o=>[o.blockNumber,o.timestamp]));for(let i=0;i<n;i++)if(points.get(fixture.arrays.blockNumbers[i])!==fixture.arrays.timestamps[i]||(i&&fixture.arrays.timestamps[i]<=fixture.arrays.timestamps[i-1]))throw Error('Fork cases do not refer to ordered real observations');
 return n;
}
function receiveSensitivity(report,datasets,holdout,input){
 const expected=input.profile==='DN'?'liquidhub.range-strategy-dn-execution-sensitivity.v1':'liquidhub.range-strategy-execution-sensitivity.v1';
 if(report.schema!==expected||report.methodology?.candidateFrozen!==true||report.methodology?.candidateRetuned!==false||report.optimization?.primaryCandidateId!==holdout.optimization.primaryCandidateId||report.optimization?.payloadSha256!==holdout.optimization.payloadSha256||!Array.isArray(report.scenarios)||report.scenarios.length<27)throw Error('The frozen 27-scenario native sensitivity matrix is required');
 if(!Array.isArray(report.datasets)||datasets.some(d=>!report.datasets.some(ref=>ref.observationsSha256===d.integrity.observationsSha256)))throw Error('Sensitivity datasets differ from the received campaign');
 const seen=new Set();for(const scenario of report.scenarios){const triple=[scenario.liquidityShareBps,scenario.impactMultiplierBps,scenario.additionalAdverseExecutionBps];if(triple.some(n=>!Number.isSafeInteger(n)||n<0)||triple[0]===0||triple[1]===0)throw Error('Invalid sensitivity scenario');const key=triple.join(':');if(seen.has(key))throw Error('Duplicated sensitivity scenario');seen.add(key);if(!Array.isArray(scenario.periods)||scenario.periods.length!==4)throw Error('Sensitivity must retain all four periods');for(const period of scenario.periods){if(period.metrics?.poolFeePips!==input.feePips)throw Error('Sensitivity used a different DEX fee');if(input.profile==='DN')adjustedEconomics(period.metrics,input.commissionBps,{dnEconomics:period.dnEconomics});}}
 return report.scenarios.length;
}
function forgeParityResult(report){
 let passed=0,parity=0;
 for(const [suiteName,suite]of Object.entries(report)){for(const [name,r]of Object.entries(suite.test_results||{})){if(r.status!=='Success')throw Error('Unsuccessful or skipped fork test');passed++;if(/RangeStrategyForkParity/.test(suiteName)&&/^testHistoricalForkParity\(/.test(name))parity++;}}
 if(parity!==1)throw Error('The exact successful historical fork-parity result is required');return passed;
}
function scopedReview(file,kind,input,base){
 const r=verifiedReport(file),subject=r.subject;
 if(r.schema!==`liquidhub.factory-${kind}-evidence.v1`||!subject||String(subject.chainId)!==String(input.chainId)||!equal(subject.dexPool,input.dexPool)||subject.profile!==input.profile||subject.feePips!==input.feePips||!isHexString(input.configurationHash,32)||subject.configurationHash!==input.configurationHash||!isHexString(input.sourceDigest,32)||subject.sourceDigest!==input.sourceDigest||!isHexString(input.modelId,32)||subject.modelId!==input.modelId)throw Error('Review artifact does not bind the exact candidate, source, profile and fee');
 if(!Array.isArray(r.files)||r.files.length<1||r.files.length>32)throw Error('Original review artifacts are required');
 const files=r.files.map(f=>{if(typeof f.path!=='string'||!/^[0-9a-f]{64}$/.test(f.sha256))throw Error('Invalid artifact reference');const p=path.resolve(base,f.path),stat=fs.statSync(p);if(!stat.isFile()||stat.size<1||stat.size>32*1024*1024||rawSha(fs.readFileSync(p))!==f.sha256)throw Error('Original review artifact checksum mismatch');return{sha256:f.sha256,bytes:stat.size};});
 // An external audit is optional operator documentation, never an installation
 // permission. If supplied, authenticate its bytes and exact declared scope as
 // for any artifact; do not invent an independent reviewer or an audit verdict.
 if(kind==='transactions'&&(r.passed!==true||r.gasAndDataFeesMeasured!==true||!['archive-fork','mainnet'].includes(r.environment)||!Array.isArray(r.actions)||['firstMint','deposit','partialWithdraw','fullWithdraw','rebalance','conversion',...(input.profile==='DN'?['adjustHedge','repairHealthFactor','flashLoan']:[])].some(k=>!r.actions.includes(k))))throw Error('Missing measured transaction, gas, data-fee or withdrawal evidence');
 if(kind==='stress'&&(r.passed!==true||!Array.isArray(r.scenarios)||['depthShock','depeg','staleOracle','withdrawalRun','aggregateCapacity',...(input.profile==='DN'?['debtInterest','aaveLiquidity','hfRepair']:[])].some(k=>!r.scenarios.includes(k))))throw Error('Missing candidate market, capacity or DN safety stress evidence');
 if(r.automation){const automatic=fs.existsSync(path.join(__dirname,'public-execution.js'))?require('./public-execution'):require('../range-strategy/public-execution');automatic.validateAutomatedReview(r,kind,base);}
 return{payloadSha256:r.integrity.payloadSha256,files,environment:r.environment||null,documentIntegrityOnly:true};
}
function receiveEvidence(input,base,{calibrationOnly=false}={}){
 if(input.schema!=='liquidhub.factory-evidence-input.v1'||!Number.isSafeInteger(input.chainId)||input.chainId<1||!isAddress(input.dexPool)||!Array.isArray(input.datasets))throw Error('Invalid evidence input');feePolicy(input.profile,input.feePips);
 const resolve=file=>{if(typeof file!=='string'||!file)throw Error('Evidence file required');return path.resolve(base,file);};
 const datasets=input.datasets.map(file=>readVerifiedDataset(resolve(file)).payload),windows=validateWindows(datasets,input.chainId,input.dexPool);datasets.forEach(d=>validateHistory(d,input));
 if(datasets.some(d=>!equal(d.source.token0,datasets[0].source.token0)||!equal(d.source.token1,datasets[0].source.token1)||d.strategyConfig.tickSpacing!==datasets[0].strategyConfig.tickSpacing))throw Error('Historical token order or tick spacing mismatch');
 const holdout=verifiedReport(resolve(input.holdoutValidation)),selected=receiveHoldout(holdout,datasets[3],input);
 const sensitivity=verifiedReport(resolve(input.sensitivity)),scenarioCount=receiveSensitivity(sensitivity,datasets,holdout,input);
 const fixture=verifiedReport(resolve(input.forkFixture)),cases=receiveForkFixture(fixture,datasets[3],input,selected);
 const forgeBytes=fs.readFileSync(resolve(input.forgeReport)),passed=forgeParityResult(JSON.parse(forgeBytes));
 let economics,metrics,dn=null;
 if(input.profile==='DN'){
  const period=holdout.selected.periods[0];metrics=period.metrics;dn=period.dnEconomics;economics=holdout;
 }else{
  economics=verifiedReport(resolve(input.economics));if(economics.schema!=='liquidhub.range-strategy-historical-economics.v2'||economics.dataset?.profile!==profileName(input.profile)||economics.dataset.observationsSha256!==datasets[3].integrity.observationsSha256||economics.methodology?.exactEconomicEvidence!==false)throw Error('Wrong native historical-economic dataset');metrics=economics.variants?.hybrid;
  const approved=holdout.selected.holdoutMetrics;if(!approved||['confirmedShadowFeesUsd8','modeledTransitionCostUsd8','poolFeePips'].some(key=>String(metrics?.[key])!==String(approved[key])))throw Error('Economic report differs from the frozen holdout candidate');
 }
 if(!metrics||metrics.poolFeePips!==input.feePips)throw Error('Economic metrics use a different pool fee');
 const adjusted=adjustedEconomics(metrics,input.commissionBps,{dnEconomics:dn});if(BigInt(adjusted.userFeesLessExecutionUsd8)<=0n)throw Error('Received fees do not cover commission and modeled execution costs');
 const missing=['transactions','stress'].filter(kind=>!input[`${kind}Evidence`]);
 if(missing.length&&!calibrationOnly)throw Error(`Admission blocked: original ${missing.join(', ')} evidence is still required`);
 const reviews={};for(const kind of ['audit','transactions','stress'])if(input[`${kind}Evidence`])reviews[kind]=scopedReview(resolve(input[`${kind}Evidence`]),kind,input,base);
 return{schema:'liquidhub.factory-evidence-receipt.v1',status:missing.length?'calibration-only':'documents-received',admissionReady:missing.length===0,automaticApproval:false,externalAuditRequired:false,externalAuditInformationalOnly:true,chainId:input.chainId,dexPool:input.dexPool,profile:input.profile,feePips:input.feePips,windows,holdoutSha256:holdout.integrity.payloadSha256,sensitivitySha256:sensitivity.integrity.payloadSha256,sensitivityScenarios:scenarioCount,fixturePayloadSha256:fixture.integrity.payloadSha256,forgeReportSha256:rawSha(forgeBytes),forgeTests:passed,forkCases:cases,economicsSha256:economics.integrity.payloadSha256,adjustedEconomics:adjusted,reviewArtifacts:reviews,missingEvidence:missing,limitations:['Checksums establish document integrity and declared candidate scope; they do not independently authenticate an auditor or certify safety.','Shadow economics and estimated caller gas are not transaction-level quotes or measured network/data-fee evidence.','Review internal tests, traces, stress results and the exact fork invocation before admission; a passing unrelated test is not fork parity. External audit arrangements are the operator responsibility and are not a deployment prerequisite.','Model publication, admission votes and on-chain market/capacity checks remain mandatory.']};
}
if(require.main===module){try{const file=process.argv[2],output=process.argv[3],calibrationOnly=process.argv.includes('--calibration-only');if(!file||!output)throw Error('Input/output required');const result=receiveEvidence(JSON.parse(fs.readFileSync(file,'utf8')),path.dirname(path.resolve(file)),{calibrationOnly});const content=JSON.stringify(result,null,2)+'\n';fs.writeFileSync(output,content,{flag:'wx'});console.log(JSON.stringify({output:path.resolve(output),evidenceDigest:keccak256(toUtf8Bytes(content)),admissionReady:result.admissionReady}));if(!result.admissionReady)process.exitCode=2;}catch{console.error('Factory evidence was not received: verify native history/holdout/sensitivity/500-case parity, measured transactions and stress artifacts. No configuration is approved automatically.');process.exitCode=1;}}
module.exports={verifiedReport,feePolicy,adjustedEconomics,validateWindows,validateHistory,receiveHoldout,receiveForkFixture,receiveSensitivity,forgeParityResult,receiveEvidence,PARITY_ARRAYS,scopedReview};

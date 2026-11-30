'use strict';
const test=require('node:test'),assert=require('node:assert/strict');
const {readConversionBounty}=require('../src/keeper');
test('local Treasury conversion keeper reads the current Safe-adjusted source setting',async()=>{
 let legacy=0;const treasury={sourceBounty:async(source,kind)=>{assert.equal(source,'treasury');assert.equal(kind,4);return[2000000n,8000000n];},conversionBountyEnabled:async()=>{legacy++;return true;}};
 assert.deepEqual(await readConversionBounty(treasury,'treasury'),{enabled:true,amount:2000000n,cap:8000000n});assert.equal(legacy,1);
});
test('SwapTreasury remains supported without a source-policy interface',async()=>{
 const treasury={conversionBountyEnabled:async()=>true,conversionBountyAmount:async()=>500000n};assert.deepEqual(await readConversionBounty(treasury,'swap'),{enabled:true,amount:500000n,cap:null});
});

test('conversion reward receipt is attributed only to this Treasury and caller',()=>{
 const {ethers}=require('ethers'),{decodeConversionBounty}=require('../src/keeper');
 const treasury='0x'+'1'.repeat(40),other='0x'+'2'.repeat(40),keeper='0x'+'3'.repeat(40);
 const iface=new ethers.Interface(['event ConversionBountyPaid(address indexed keeper,uint256 amount)']);
 const event=(address,recipient,amount)=>({address,...iface.encodeEventLog(iface.getEvent('ConversionBountyPaid'),[recipient,amount])});
 assert.equal(decodeConversionBounty({logs:[event(other,keeper,999000000n),event(treasury,other,999000000n),event(treasury,keeper,500000n)]},{target:treasury,interface:iface},keeper),500000n);
});

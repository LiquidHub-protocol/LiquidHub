'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const {ZeroAddress} = require('ethers');
const {authorCoverageMonitor} = require('../src/utils/author-coverage');

test('only the registered keeper confirms, after a daily interval and a fresh signer-side read', async () => {
  const vault = {target:'vault'}, wallet = {address:'keeper',connect:()=>'signer'};
  let escrowAddress = 'escrow', keeper = 'keeper', source = 'vault', now = 172800, proof = 86400n, refresh = false, prepared = 0;
  const provider = {getBlock:async()=>({timestamp:now,number:100})};
  const contract = target => target === vault.target ? {feeRebate:async()=>escrowAddress} : {
    pool:async()=>source, authorKeeper:async()=>keeper, lastKeeperProof:async()=>proof,
    confirmKeeper:{staticCall:async()=>{},populateTransaction:async()=>({to:'escrow'})}
  };
  const rpc = {executeConsensusRead:fn=>fn(provider), executeSignedTxWithRetry:async fn=>{
    if(refresh) proof = BigInt(now);
    assert.equal((await fn(provider)).request.to,'escrow'); ++prepared;
  }};
  const run = () => authorCoverageMonitor(contract)(rpc,wallet,vault);
  now--; await run(); assert.equal(prepared,0);
  now++; await run(); assert.equal(prepared,1);
  keeper = 'third'; await run(); assert.equal(prepared,1);
  keeper = ZeroAddress; await run(); assert.equal(prepared,1);
  keeper = 'keeper'; refresh = true; await assert.rejects(run,/no longer due/);
  source = 'other'; await assert.rejects(run,/escrow mismatch/);
  escrowAddress = ZeroAddress; await run();
  assert.equal(prepared,1);
});

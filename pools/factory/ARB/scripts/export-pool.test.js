'use strict';const test=require('node:test'),assert=require('node:assert/strict');const{publicEnvironment,decodeTuple,installationBinding}=require('./export-pool');const{ethers,encodeConfiguration}=require('../contract_commands');const abis=require('../abi.json');
test('every exported native Treasury policy exposes the approved oracle origin fingerprint', () => {
  const policies = require('../pool-abis.json');
  for (const [family, abis] of Object.entries(policies)) {
    const policy = new ethers.Interface(abis.conversionFallback);
    const getter = policy.getFunction('approvedFallbackOrigins(address)');
    assert.ok(getter, `Missing oracle origin getter for ${family}`);
    assert.equal(getter.stateMutability, 'view');
    assert.deepEqual(getter.outputs.map(output => output.type), ['bytes32']);
  }
});
test('the public installer receipt binds a real address to its observed runtime hash',()=>{
 const address='0x'+'1'.repeat(40);const code='0x60016000';
 assert.deepEqual(installationBinding(address,code),{name:'PoolSuiteInstaller',address,codeHash:ethers.keccak256(code)});
 for(const [target,runtime] of [[ethers.ZeroAddress,code],[address,'0x'],['not-an-address',code]])assert.throws(()=>installationBinding(target,runtime));
});
test('public descriptor keeps empty proofs as arrays and matches its exact configuration hash', () => {
  const type = new ethers.Interface(abis.UniswapV3SuiteValidator).getFunction('economicHash').inputs[0];
  const [defaults] = ethers.AbiCoder.defaultAbiCoder().getDefaultValue([type]);
  const config = Object.fromEntries(type.components.map((field, index) => [field.name, defaults[index]]));
  config.commissionBps = 1_000;
  const first = encodeConfiguration(config, abis);
  const decoded = decodeTuple(type, first.configuration);

  assert.equal(decoded.commissionBps, 1_000n);
  assert.deepEqual(decoded.feed0Proof, []);
  assert.equal(encodeConfiguration(decoded, abis).configurationHash, first.configurationHash);
});
test('public environment contains no credential/RPC/operator settings',()=>{const a='0x0000000000000000000000000000000000000001';const b={treasury:a,registry:a,positionManager:a,uniswapFactory:a,swapRouter:a,nativeUsdFeed:a,settlementUsdc:a};const c={profile:'EXPOSED',dexPool:a,token0:a,token1:a,decimals0:18,decimals1:6,feed0:a,feed1:a,fee:500,commissionBps:1000};const s={vault:a,rangeManager:a,engine:a,module:a,pause:a,rebate:a,hedge:ethers.ZeroAddress};const env=publicEnvironment(c,s,b,42161,{epochSeconds:900});assert.equal(env.STRATEGY_EPOCH_SECONDS,'900');assert.equal(env.RANGEMANAGER_ADDRESS,a);assert.ok(Object.keys(env).every(k=>!/(RPC|PRIVATE|SECRET|AWS|BUDGET)/.test(k)));});
test('STABLE descriptor preserves 6/6 decimals, settlement USDC token0, distinct native USD feed and numeric profile2',()=>{const a=n=>'0x'+n.toString(16).padStart(40,'0');const b={treasury:a(10),registry:a(11),positionManager:a(12),uniswapFactory:a(13),swapRouter:a(14),nativeUsdFeed:a(15),settlementUsdc:a(1)};const c={profile:2,dexPool:a(20),token0:a(1),token1:a(2),decimals0:6,decimals1:6,feed0:a(3),feed1:a(4),fee:100,commissionBps:1000};const s={vault:a(21),rangeManager:a(22),engine:a(23),module:a(24),pause:a(25),rebate:a(26),hedge:ethers.ZeroAddress};const env=publicEnvironment(c,s,b,42161,{epochSeconds:900});assert.equal(env.STRATEGY_PROFILE,'STABLE');assert.equal(env.TOKEN0_DECIMALS,'6');assert.equal(env.TOKEN1_DECIMALS,'6');assert.equal(env.TREASURY_USDC_ADDRESS,env.TOKEN0_ADDRESS);assert.notEqual(env.NATIVE_ORACLE_ADDRESS,env.TOKEN0_ORACLE_ADDRESS);assert.equal(env.FEE,'100');assert.equal(env.AAVE_POOL_ADDRESS,undefined);assert.throws(()=>publicEnvironment({...c,profile:'UNKNOWN'},s,b,42161,{}));});

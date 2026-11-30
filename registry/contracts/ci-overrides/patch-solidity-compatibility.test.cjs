'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const {compatibleSource}=require('./patch-solidity-compatibility.cjs');
test('pinned compiler compatibility retains assembly operations and custom errors',()=>{
 const source='pragma solidity >=0.6.2;\npragma experimental ABIEncoderV2;\ninterface Vm { function expectRevert(bytes calldata error) external; error Custom(); }\nlibrary X { function x() internal {\n    /// @solidity memory-safe-assembly\n    assembly { let n := mload(0) mstore(0,n) }\n} }\n';
 const result=compatibleSource(source);
 assert.ok(!result.includes('pragma experimental'));
 assert.ok(result.includes('bytes calldata expectedError'));
 assert.ok(result.includes('error Custom();'));
 assert.ok(result.includes('assembly ("memory-safe") { let n := mload(0) mstore(0,n) }'));
 assert.equal(compatibleSource(result),result);
});
test('OpenZeppelin compatibility changes only the existing memory-safe assertion',()=>{
 const source='pragma solidity ^0.8.0;\nerror Custom();\nfunction f(bytes memory error) pure {\n    /// @solidity memory-safe-assembly\n    assembly { revert(0, 0) }\n}\n';
 const expected=source.replace('/// @solidity memory-safe-assembly\n    assembly {','assembly ("memory-safe") {');
 assert.equal(compatibleSource(source,'openzeppelin'),expected);
 assert.equal(compatibleSource(expected,'openzeppelin'),expected);
 assert.throws(()=>compatibleSource(source,'unknown'),/Unknown dependency/);
});

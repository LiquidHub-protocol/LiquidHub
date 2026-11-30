#!/usr/bin/env node
'use strict';
// Compiler spelling compatibility for pinned dependencies. No version upgrade.
const fs=require('node:fs');
const path=require('node:path');
function compatibleSource(source,dependency='forge-std'){
  const assembly=source.replace(/(^[ \t]*)\/\/\/ @solidity memory-safe-assembly\r?\n\s*assembly\s*\{/gm,'$1assembly ("memory-safe") {');
  if(dependency==='openzeppelin')return assembly;
  if(dependency!=='forge-std')throw Error('Unknown dependency');
  return assembly.replace(/^pragma experimental ABIEncoderV2;\r?\n/gm,'')
    .replace(/(\b(?:calldata|memory|bytes4|bytes)\s+)error\b/g,'$1expectedError');
}
function patch(directory,dependency='forge-std'){
  const root=fs.realpathSync(directory);
  if(dependency==='forge-std'){
    if(!fs.existsSync(path.join(root,'Vm.sol'))||!fs.existsSync(path.join(root,'Test.sol')))throw Error('Expected a pinned forge-std src directory');
  }else if(dependency==='openzeppelin'){
    if(!fs.existsSync(path.join(root,'utils/Address.sol'))||!fs.existsSync(path.join(root,'access/Ownable.sol')))throw Error('Expected pinned OpenZeppelin contracts');
  }else throw Error('Unknown dependency');
  let changed=0;
  function visit(folder){for(const item of fs.readdirSync(folder,{withFileTypes:true})){
    const file=path.join(folder,item.name);
    if(item.isSymbolicLink())throw Error('Symlink inside dependency source');
    if(item.isDirectory())visit(file);
    else if(item.isFile()&&item.name.endsWith('.sol')){
      const before=fs.readFileSync(file,'utf8'),after=compatibleSource(before,dependency);
      if(after!==before){fs.writeFileSync(file,after);changed++;}
    }
  }}
  visit(root);return changed;
}
if(require.main===module)console.log(JSON.stringify({patchedFiles:patch(process.argv[2],process.argv[3])}));
module.exports={compatibleSource,patch};

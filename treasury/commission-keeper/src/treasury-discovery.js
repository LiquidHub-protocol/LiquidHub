// SPDX-License-Identifier: MIT
'use strict';

const { ethers } = require('ethers');
const PAGE_SIZE = 16;
const TREASURY_DISCOVERY_ABI = [
  'function governancePolicy() view returns(address governance,address catalogue,address registry)',
  'function usdc() view returns(address)',
  'function sourceOf(address) view returns(address)',
  'function revenueSourceSealed(address) view returns(bool)',
  'function assetSealed(address) view returns(bool)',
];
const REGISTRY_DISCOVERY_ABI = [
  'function vaultCount() view returns(uint256)',
  'function getVaults(uint256,uint256) view returns(tuple(address vault,address rangeManager,address dexPool,address token0,address token1,bytes32 protocolId,bytes32 strategyId,uint32 interfaceVersion,uint64 registeredAtBlock,uint64 updatedAtBlock,bool active)[])',
];
const VAULT_DISCOVERY_ABI = [
  'function treasuryAddress() view returns(address)',
  'function governanceRegistry() view returns(address)',
  'function installationSealed() view returns(bool)',
];
const same = (a, b) => String(a).toLowerCase() === String(b).toLowerCase();

/** Discover only sealed sources of this deployed Treasury. The registry page
 * cursor is an optimization; it never authorizes a route, recipient or reward.
 * Inactive pools remain included because their commissions may still settle. */
async function discoverTreasuryConversions(address, provider, offset = 0) {
  if (!Number.isSafeInteger(offset) || offset < 0) throw Error('Invalid Treasury discovery cursor');
  const block = await provider.getBlock('latest');
  if (!Number.isSafeInteger(block?.number) || !block.hash) throw Error('Treasury discovery block unavailable');
  const at = { blockTag: block.number };
  const treasury = new ethers.Contract(address, TREASURY_DISCOVERY_ABI, provider);
  const policy = await treasury.governancePolicy(at);
  if (same(policy.registry, ethers.ZeroAddress)) return { conversions: [], nextOffset: 0, skipped: 0 };
  const registry = new ethers.Contract(policy.registry, REGISTRY_DISCOVERY_ABI, provider);
  const [rawCount, stable] = await Promise.all([registry.vaultCount(at), treasury.usdc(at)]);
  if (rawCount > BigInt(Number.MAX_SAFE_INTEGER)) throw Error('Invalid registry size');
  const count = Number(rawCount), start = offset < count ? offset : 0;
  const rows = await registry.getVaults(start, PAGE_SIZE, at);
  if (rows.length !== Math.min(PAGE_SIZE, count - start)) throw Error('Incomplete registry discovery page');
  const conversions = new Map();
  let skipped = 0;
  for (const row of rows) {
    try {
      const vault = new ethers.Contract(row.vault, VAULT_DISCOVERY_ABI, provider);
      const [destination, boundRegistry, sealed, source, sourceSealed] = await Promise.all([
        vault.treasuryAddress(at), vault.governanceRegistry(at), vault.installationSealed(at),
        treasury.sourceOf(row.vault, at), treasury.revenueSourceSealed(row.vault, at),
      ]);
      if (!same(destination, address) || !same(boundRegistry, policy.registry) || !sealed
          || !same(source, row.vault) || !sourceSealed) { skipped++; continue; }
      for (const token of new Set([row.token0, row.token1])) {
        if (same(token, stable) || same(token, ethers.ZeroAddress)) continue;
        if (!await treasury.assetSealed(token, at)) { skipped++; continue; }
        for (const source of [row.vault, address]) {
          conversions.set(`${source.toLowerCase()}:${token.toLowerCase()}`, { source, token });
        }
      }
    } catch { skipped++; } // One unreadable source cannot starve the other pools.
  }
  return { conversions: [...conversions.values()], nextOffset: start + rows.length < count ? start + rows.length : 0, skipped };
}

module.exports = { discoverTreasuryConversions, PAGE_SIZE, TREASURY_DISCOVERY_ABI, REGISTRY_DISCOVERY_ABI, VAULT_DISCOVERY_ABI };

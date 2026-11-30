'use strict';

const { ethers } = require('../contract_commands');
const presets = require('./treasury-conversion-presets.json');
const zero = ethers.ZeroAddress;
const iface = new ethers.Interface(['function approveConversionFallback(address token,address usdFeed,address router,uint24 fee)']);

function address(value, label) {
  if (!ethers.isAddress(value) || ethers.getAddress(value) === zero) throw Error('Invalid ' + label);
  return ethers.getAddress(value);
}

function chain(value) {
  if (!/^[1-9]\d*$/.test(String(value)) || !Number.isSafeInteger(Number(value))) throw Error('Invalid conversion chain ID');
  return Number(value);
}

function fields(row, allowed) {
  if (!row || typeof row !== 'object' || Array.isArray(row) || Object.keys(row).some(key => !allowed.includes(key))) {
    throw Error('Unknown or invalid Treasury conversion manifest field');
  }
}

// Produces unsigned local Safe calls. Neither a DEX family name nor a member's
// proposed pool determines which venue the chain Treasury uses for its fees.
function treasuryBackups(chainId, treasury, settlement, manifest) {
  const network = chain(chainId);
  const target = address(treasury, 'Treasury');
  const usdc = address(settlement, 'settlement USDC');
  const preset = presets.find(p => p.chainId === network && ethers.getAddress(p.usdc) === usdc);
  const rows = new Map();
  for (const entry of preset?.assets || []) {
    // This feed is created by the Arbitrum Treasury policy for its USD₮0.
    const feed = entry.usdFeed === 'treasury-stable-market-feed'
      ? ethers.getCreateAddress({ from: ethers.getCreateAddress({ from: target, nonce: 1 }), nonce: 1 })
      : address(entry.usdFeed, 'preset USD feed');
    const token = address(entry.token, 'preset token');
    rows.set(token, { symbol: entry.symbol, token, usdFeed: feed, router: entry.router ? address(entry.router, 'preset router') : zero, fee: entry.fee ?? 0 });
  }

  if (manifest !== undefined) {
    fields(manifest, ['chainId', 'usdc', 'assets']);
    if (chain(manifest.chainId) !== network || address(manifest.usdc, 'manifest USDC') !== usdc || !Array.isArray(manifest.assets)) {
      throw Error('Treasury conversion manifest must match the target chain and settlement token');
    }
    const seen = new Set();
    for (const entry of manifest.assets) {
      fields(entry, ['token', 'symbol', 'usdFeed', 'router', 'fee']);
      const token = address(entry.token, 'backup token');
      if (seen.has(token)) throw Error('Duplicate backup token in the conversion manifest');
      seen.add(token);
      const prior = rows.get(token);
      const row = { symbol: prior?.symbol ?? token, token, usdFeed: prior?.usdFeed ?? zero, router: prior?.router ?? zero, fee: prior?.fee ?? 0 };
      if (Object.hasOwn(entry, 'symbol')) {
        if (typeof entry.symbol !== 'string' || !entry.symbol.trim() || entry.symbol.length > 32 || /[\u0000-\u001f\u007f]/u.test(entry.symbol)) throw Error('Invalid backup token label');
        row.symbol = entry.symbol.trim();
      }
      const hasFeed = Object.hasOwn(entry, 'usdFeed');
      const hasRoute = Object.hasOwn(entry, 'router');
      if ((!hasFeed && !hasRoute) || hasRoute !== Object.hasOwn(entry, 'fee')) throw Error('Supply a backup USD feed or a router and fee together');
      if (hasFeed) {
        row.usdFeed = address(entry.usdFeed, 'backup USD feed');
        if (prior && prior.usdFeed !== row.usdFeed) throw Error('Backup USD feed conflicts with the on-chain canonical feed');
      }
      if (hasRoute) {
        if (token === usdc) throw Error('The settlement token needs no conversion route');
        if (!Number.isSafeInteger(entry.fee) || entry.fee <= 0 || entry.fee >= 1_000_000) throw Error('Invalid conversion fee in millionths');
        row.router = address(entry.router, 'backup router');
        row.fee = entry.fee;
      }
      rows.set(token, row);
    }
  }
  return [...rows.values()].map(row => ({
    ...row,
    transaction: { to: target, value: '0', data: iface.encodeFunctionData('approveConversionFallback', [row.token, row.usdFeed, row.router, row.fee]) },
  }));
}

module.exports = { treasuryBackups };

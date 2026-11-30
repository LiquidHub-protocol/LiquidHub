'use strict';

// The factory CLI and standalone governance keeper both use this directory.
// These public endpoints are connection settings, not on-chain authorities.
const KNOWN_CONTEXTS = Object.freeze({
  8453: { public: true, publicRpcUrls: ['https://mainnet.base.org', 'https://base-rpc.publicnode.com', 'https://public.1rpc.io/base'], explorerUrl: 'https://basescan.org', confirmations: 12 },
  1: { public: true, publicRpcUrls: ['https://ethereum-rpc.publicnode.com', 'https://public.1rpc.io/eth', 'https://eth.drpc.org'], explorerUrl: 'https://etherscan.io', confirmations: 12 },
  10: { public: true, publicRpcUrls: ['https://mainnet.optimism.io', 'https://optimism-rpc.publicnode.com', 'https://public.1rpc.io/op'], explorerUrl: 'https://optimistic.etherscan.io', confirmations: 12 },
});

function safePublicUrl(raw) {
  const url = new URL(raw);
  const host = url.hostname.toLowerCase().replace(/\.$/, '');
  if (url.protocol !== 'https:' || url.username || url.password || url.search || url.hash) throw Error('Credential-free public RPC required');
  if (host === 'localhost' || host.endsWith('.localhost') || host.endsWith('.local') || host.includes(':')
    || /^(0\.|10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(host)) throw Error('Public network endpoints cannot target private hosts');
  if (/(^|\.)alchemy\.(com|io)$/.test(host) && /\/v2\//.test(url.pathname)
    || /(^|\.)infura\.io$/.test(host) && /\/v3\//.test(url.pathname)
    || /(^|\.)ankr\.com$/.test(host) && url.pathname.split('/').filter(Boolean).length > 1) {
    throw Error('Private provider credentials do not belong in public contexts');
  }
  url.hostname = host;
  return url.href.replace(/\/$/, '');
}

function publicPoolRpcUrls(chainId, candidates, privateUrls = []) {
  const forbidden = new Set(privateUrls.filter(Boolean).map(url => new URL(url).href.replace(/\/$/, '')));
  const byHost = new Map();
  for (const candidate of [...candidates, ...(KNOWN_CONTEXTS[chainId]?.publicRpcUrls || [])].filter(Boolean)) {
    const url = safePublicUrl(candidate);
    if (forbidden.has(url)) throw Error('Public and private factory RPC endpoints must be separate');
    const host = new URL(url).hostname.replace(/^www\./, '');
    if (!byHost.has(host)) byHost.set(host, url);
    if (byHost.size === 3) return [...byHost.values()];
  }
  throw Error('Three distinct public pool RPC endpoints are required for chain ' + chainId);
}

module.exports = { KNOWN_CONTEXTS, safePublicUrl, publicPoolRpcUrls };

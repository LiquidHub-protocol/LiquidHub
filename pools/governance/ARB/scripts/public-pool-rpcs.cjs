'use strict';

// The factory CLI and standalone governance keeper both use this directory.
// These public endpoints are connection settings, not on-chain authorities.
const KNOWN_CONTEXTS = Object.freeze({
  8453: { public: true, publicRpcUrls: ['https://mainnet.base.org', 'https://base-rpc.publicnode.com', 'https://public.1rpc.io/base'], explorerUrl: 'https://basescan.org', confirmations: 12 },
  1: { public: true, publicRpcUrls: ['https://ethereum-rpc.publicnode.com', 'https://public.1rpc.io/eth', 'https://eth.drpc.org'], explorerUrl: 'https://etherscan.io', confirmations: 12 },
  10: { public: true, publicRpcUrls: ['https://mainnet.optimism.io', 'https://optimism-rpc.publicnode.com', 'https://public.1rpc.io/op'], explorerUrl: 'https://optimistic.etherscan.io', confirmations: 12 },
});

function safePublicUrl(raw) {
  let url;
  try { url = new URL(raw); } catch { throw Error('Invalid public RPC URL'); }
  const host = url.hostname.toLowerCase().replace(/\.$/, '');
  if (url.protocol !== 'https:' || url.username || url.password || url.search || url.hash) throw Error('Credential-free public RPC required');
  if (host === 'localhost' || host.endsWith('.localhost') || host.endsWith('.local') || host.includes(':')
    || /^(0\.|10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(host)) throw Error('Public network endpoints cannot target private hosts');
  // A path on an arbitrary provider may itself be an API key. Only publish
  // origins or documented credential-free paths. New origins can use root.
  const path = url.pathname;
  const networkPath = /^\/(?:arb|arbitrum|eth|ethereum|base|op|optimism|bsc|bnb|polygon|avax|avalanche|gnosis|fantom|linea|scroll|zksync|mantle|blast|celo)$/;
  const publicPath = path === '/' ||
    (host === 'arb1.arbitrum.io' && path === '/rpc') ||
    (['rpc.ankr.com', 'public.1rpc.io', '1rpc.io'].includes(host) && networkPath.test(path));
  if (!publicPath || url.port || !host.includes('.') || /^\d+(?:\.\d+){3}$/.test(host)) {
    throw Error('Public RPC must use a credential-free HTTPS origin or a known public network path');
  }
  url.hostname = host;
  return url.href.replace(/\/$/, '');
}

// Allow only public capability fields before signing, emitting or displaying the report.
function reportPublicUrls(report, expected) {
  const fields = ['schema', 'chainId', 'factory', 'instanceId', 'configurationHash', 'publicRpcUrls',
    'block', 'blockHash', 'privateSources', 'traceSources'];
  if (!report || Object.keys(report).length !== fields.length || !fields.every(k => Object.hasOwn(report, k)) ||
      report.schema !== 'liquidhub.pool-rpc-coverage.v1' || report.privateSources !== 3 ||
      ![2, 3].includes(report.traceSources) || !Number.isSafeInteger(report.block) || report.block < 1 ||
      !/^0x[0-9a-f]{64}$/i.test(report.blockHash) || !Number.isSafeInteger(report.chainId) ||
      report.chainId !== Number(expected.chainId) || !/^0x[0-9a-f]{40}$/i.test(report.factory) ||
      report.factory.toLowerCase() !== expected.factory.toLowerCase() ||
      report.instanceId !== expected.instanceId || report.configurationHash !== expected.configurationHash ||
      !Array.isArray(report.publicRpcUrls) || report.publicRpcUrls.length !== 3)
    throw Error('Invalid public RPC capability report');
  const urls = report.publicRpcUrls.map(raw => {
    if (typeof raw !== 'string' || raw.length > 240 || safePublicUrl(raw) !== raw)
      throw Error('Invalid public RPC URL in signed report');
    return raw;
  });
  if (new Set(urls.map(url => new URL(url).hostname.replace(/^www\./, ''))).size !== 3)
    throw Error('Three distinct public RPC hosts are required');
  return urls;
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

module.exports = { reportPublicUrls, KNOWN_CONTEXTS, safePublicUrl, publicPoolRpcUrls };

'use strict';
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { ethers } = require('ethers');
const { createRpc } = require('../../pools/factory/ARB/scripts/rpc-preflight');

const METHODS = new Set(['eth_chainId', 'net_version', 'eth_blockNumber', 'eth_getBlockByNumber',
    'eth_getBlockByHash', 'eth_getCode', 'eth_call', 'eth_getLogs', 'eth_getStorageAt',
    'eth_getBalance', 'eth_getTransactionCount', 'eth_getTransactionByHash',
    'eth_getTransactionReceipt', 'eth_getProof', 'eth_gasPrice', 'eth_estimateGas']);
function readRpcSettings(file) {
    const s = JSON.parse(fs.readFileSync(file, 'utf8'));
    if (!s || Object.keys(s).some(k => !['urls', 'maxRequests', 'confirmations', 'cacheDirectory', 'timeoutMs'].includes(k))
        || !Array.isArray(s.urls) || s.urls.length < 1 || s.urls.length > 3
        || new Set(s.urls).size !== s.urls.length) throw Error('Invalid operator RPC settings');
    for (const url of s.urls) {
        let u; try { u = new URL(url); } catch { throw Error('Invalid operator RPC URL'); }
        if (!(u.protocol === 'https:' || u.protocol === 'http:' && ['localhost', '127.0.0.1', '[::1]'].includes(u.hostname))
            || u.username || u.password || u.hash) throw Error('HTTPS or local RPC required');
    }
    for (const [key, fallback, max] of [['maxRequests', 200000, 5000000], ['confirmations', 20, 10000]]) {
        s[key] ??= fallback;
        if (!Number.isSafeInteger(s[key]) || s[key] < 1 || s[key] > max) throw Error(`Invalid RPC ${key}`);
    }
    s.timeoutMs ??= 45000;
    if (!Number.isSafeInteger(s.timeoutMs) || s.timeoutMs < 1000 || s.timeoutMs > 60000) throw Error('Invalid bounded RPC timeoutMs');
    if (s.cacheDirectory) s.cacheDirectory = path.resolve(path.dirname(path.resolve(file)), s.cacheDirectory);
    return s;
}
class PublicArchiveProvider extends ethers.JsonRpcProvider {
    constructor(settings, chainId, deps = {}) {
        // The inert local address is never contacted: every method uses _send.
        super('http://127.0.0.1:1', Number(chainId), { staticNetwork: true, batchMaxCount: 1, cacheTimeout: -1 });
        this.expectedChain = BigInt(chainId);
        this.settings = settings;
        this.clients = settings.urls.map((url, i) => createRpc(url, `calibration-rpc-${i + 1}`, { timeoutMs: settings.timeoutMs ?? 45000, ...deps }));
        this.requests = 0; this.cacheHits = 0; this.memory = new Map();
        this.anchor = null;
    }
    async raw(method, params) {
        if (!METHODS.has(method)) throw Error('Calibration RPC permits read methods only');
        for (const client of this.clients) {
            if (this.requests + 2 > this.settings.maxRequests) throw Error('Calibration RPC request budget exhausted; reuse cache or explicitly raise the budget');
            this.requests += 2; // chain identity + requested method in each batch
            try {
                const r = await client.request(method, params);
                if (r.chainId !== this.expectedChain) throw Error('Calibration RPC chain mismatch');
                return r.result;
            } catch (error) {
                if (error.message === 'Calibration RPC chain mismatch') throw error;
            }
        }
        throw Error(`Calibration archive read failed (${method}); use an archive-capable operator RPC`);
    }
    async head() {
        if (!this.anchor) this.anchor = this.raw('eth_blockNumber', []).then(value => {
            const height = Number(BigInt(value)) - this.settings.confirmations;
            if (!Number.isSafeInteger(height) || height < 1) throw Error('Invalid confirmed RPC head');
            return ethers.toQuantity(height);
        });
        return this.anchor;
    }
    async request(method, params = []) {
        if (!METHODS.has(method)) throw Error('Calibration RPC permits read methods only');
        if (method === 'eth_blockNumber') return this.head();
        const p = structuredClone(params);
        if (method === 'eth_getBlockByNumber' && p[0] === 'latest') p[0] = await this.head();
        const blockIndex = ['eth_call', 'eth_getCode', 'eth_getBalance', 'eth_getTransactionCount'].includes(method) ? 1
            : ['eth_getStorageAt', 'eth_getProof'].includes(method) ? 2 : -1;
        if (blockIndex >= 0 && (!p[blockIndex] || p[blockIndex] === 'latest')) p[blockIndex] = await this.head();
        const block = method === 'eth_getBlockByNumber' ? p[0] : blockIndex >= 0 ? p[blockIndex]
            : method === 'eth_getLogs' ? p[0]?.toBlock : null;
        // Only confirmed block-number-addressed reads are persisted. No mutable
        // latest/pending value, RPC credential, URL or response error is cached.
        const cacheable = typeof block === 'string' && /^0x[0-9a-f]+$/i.test(block)
            && BigInt(block) <= BigInt(await this.head());
        const key = crypto.createHash('sha256').update(JSON.stringify([String(this.expectedChain), method, p])).digest('hex');
        const file = cacheable && this.settings.cacheDirectory ? path.join(this.settings.cacheDirectory, key + '.json') : null;
        if (cacheable && this.memory.has(key)) { ++this.cacheHits; return this.memory.get(key); }
        if (file) {
            try {
                if (fs.lstatSync(file).isSymbolicLink()) throw Error('RPC cache symlink rejected');
                const stored = JSON.parse(fs.readFileSync(file, 'utf8'));
                const hash = crypto.createHash('sha256').update(JSON.stringify(stored.result)).digest('hex');
                if (stored.key !== key || stored.sha256 !== hash) throw Error('RPC cache integrity mismatch');
                ++this.cacheHits; return stored.result;
            } catch (error) { if (error.code !== 'ENOENT') throw error; }
        }
        const result = await this.raw(method, p);
        if (cacheable) {
            if (this.memory.size >= 10000) this.memory.delete(this.memory.keys().next().value);
            this.memory.set(key, result);
            if (file) {
                fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
                const content = JSON.stringify({ key, result, sha256: crypto.createHash('sha256').update(JSON.stringify(result)).digest('hex') });
                try { fs.writeFileSync(file, content, { flag: 'wx', mode: 0o600 }); } catch (error) { if (error.code !== 'EEXIST') throw error; }
            }
        }
        return result;
    }
    async _send(payload) {
        return Promise.all((Array.isArray(payload) ? payload : [payload]).map(async p => ({
            id: p.id, jsonrpc: '2.0', result: await this.request(p.method, p.params),
        })));
    }
    stats() { return { requests: this.requests, cacheHits: this.cacheHits, maxRequests: this.settings.maxRequests, policy: 'operator-read-only-archive' }; }
    destroy() { this.clients.forEach(c => c.close()); super.destroy(); }
}
module.exports = { PublicArchiveProvider, readRpcSettings, METHODS };

// SPDX-License-Identifier: MIT
'use strict';

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { acquireSignerFileLock, assertSignerFileLock } = require('./signer-file-lock');
const { durableWriteFileSync, durableUnlinkSync } = require('./durable-file');

const JOURNAL_OWNER = 'technical-governance';
const MAX_JOURNAL_BYTES = 256 * 1024;

function failure(code, message) {
  const error = new Error(message);
  error.code = code;
  return error;
}

function stateDirectory(env = process.env) {
  const selected = String(env.GOVERNANCE_STATE_DIR || env.KEEPER_STATE_DIR || path.join(os.homedir(), '.liquidhub-keeper-state'));
  return path.resolve(selected === '~' ? os.homedir() : selected.startsWith('~/') ? path.join(os.homedir(), selected.slice(2)) : selected);
}

function integer(value, label) {
  let n;
  try { n = BigInt(value); } catch { throw failure('GOVERNANCE_SIGNER_RPC_INVALID', `Invalid ${label}`); }
  if (n < 0n || n > BigInt(Number.MAX_SAFE_INTEGER)) throw failure('GOVERNANCE_SIGNER_RPC_INVALID', `Invalid ${label}`);
  return Number(n);
}

/** Public runners share the exact chain+signer lock/journal names used by pool
 * keepers. A signed transaction is made durable before any broadcast. Recovery
 * only replays those same bytes; ambiguous failures never authorize a new nonce.
 * No membership status or private application service participates in signing. */
class GovernanceTransactions {
  constructor({ provider, signer, chainId, ethers: ethersApi, stateDir = stateDirectory(), lockTimeoutMs = 30_000,
    rpcTimeoutMs = 20_000, receiptTimeoutMs = 60_000, receiptPollMs = 1_000, authorizeSend = () => {} }) {
    if (!provider || !signer || !/^\d+$/.test(String(chainId)) || BigInt(chainId) === 0n) {
      throw failure('GOVERNANCE_SIGNER_CONFIGURATION', 'Provider, signer and positive chainId required');
    }
    for (const duration of [lockTimeoutMs, rpcTimeoutMs, receiptTimeoutMs, receiptPollMs]) {
      if (!Number.isSafeInteger(duration) || duration < 1) throw failure('GOVERNANCE_SIGNER_CONFIGURATION', 'Invalid signer timeout');
    }
    this.provider = provider;
    this.signer = signer;
    // Factory CLI supplies its own installed ethers instance. This shared
    // helper never needs the private app or a sibling package's node_modules.
    this.ethers = ethersApi || require('../contract_commands').ethers;
    this.chainId = String(BigInt(chainId));
    this.stateDir = path.resolve(stateDir);
    this.lockTimeoutMs = lockTimeoutMs;
    this.rpcTimeoutMs = rpcTimeoutMs;
    this.receiptTimeoutMs = receiptTimeoutMs;
    this.receiptPollMs = receiptPollMs;
    if (typeof authorizeSend !== 'function') throw failure('GOVERNANCE_SIGNER_CONFIGURATION', 'Invalid send authorization');
    this.authorizeSend = authorizeSend;
  }

  async _rpc(method, params) {
    let timer;
    try {
      return await Promise.race([
        Promise.resolve().then(async () => {
          if (method === 'eth_sendRawTransaction') await this.authorizeSend();
          return this.provider.send(method, params);
        }),
        new Promise((_, reject) => { timer = setTimeout(() => reject(failure('GOVERNANCE_SIGNER_RPC_UNAVAILABLE', 'Signer RPC timeout')), this.rpcTimeoutMs); }),
      ]);
    } catch (error) {
      if (String(error.code || '').startsWith('GOVERNANCE_')) throw error;
      // RPC exceptions can include credential-bearing URLs and cannot establish
      // whether a broadcast was accepted. Keep the recovery journal untouched.
      throw failure('GOVERNANCE_SIGNER_RPC_UNAVAILABLE', 'Signer RPC unavailable');
    } finally { clearTimeout(timer); }
  }

  async _identity() {
    const ethers = this.ethers;
    const raw = await this._rpc('eth_chainId', []);
    let actual;
    try { actual = String(BigInt(raw)); } catch { throw failure('GOVERNANCE_SIGNER_CHAIN_MISMATCH', 'Invalid RPC chain identity'); }
    if (actual !== this.chainId) throw failure('GOVERNANCE_SIGNER_CHAIN_MISMATCH', 'RPC chain does not match manifest');
    const address = this.signer.getAddress ? await this.signer.getAddress() : this.signer.address;
    if (!ethers.isAddress(address) || address === ethers.ZeroAddress) throw failure('GOVERNANCE_SIGNER_CONFIGURATION', 'Signer address required');
    const normalized = address.toLowerCase();
    if (this.address && this.address !== normalized) throw failure('GOVERNANCE_SIGNER_CONFIGURATION', 'Signer identity changed');
    this.address = normalized;
    this.lockFile = path.join(this.stateDir, `signer-${this.chainId}-${normalized}.lock`);
    this.pendingFile = path.join(this.stateDir, `pending-${this.chainId}-${normalized}.json`);
  }

  async _locked(fn) {
    await this._identity();
    const lock = await acquireSignerFileLock(this.lockFile, { timeoutMs: this.lockTimeoutMs, pollMs: Math.min(250, this.lockTimeoutMs) });
    try {
      return await lock.run(async () => {
        await this._identity(); // Reauthenticate after waiting for another process.
        return await fn();
      });
    } finally { lock.release(); }
  }

  _assertOwned() { assertSignerFileLock(this.lockFile); }

  _readPending() {
    const ethers = this.ethers;
    this._assertOwned();
    let stat;
    try { stat = fs.lstatSync(this.pendingFile); } catch (error) { if (error.code === 'ENOENT') return null; throw error; }
    if (!stat.isFile() || stat.isSymbolicLink() || stat.nlink !== 1 || stat.size < 1 || stat.size > MAX_JOURNAL_BYTES
      || (stat.mode & 0o077) !== 0 || (typeof process.getuid === 'function' && stat.uid !== process.getuid())) {
      throw failure('GOVERNANCE_SIGNER_JOURNAL_INVALID', 'Unsafe signer transaction journal');
    }
    const fd = fs.openSync(this.pendingFile, fs.constants.O_RDONLY | (fs.constants.O_NOFOLLOW || 0));
    let journal;
    try {
      const opened = fs.fstatSync(fd);
      if (opened.dev !== stat.dev || opened.ino !== stat.ino) throw new Error('Journal changed');
      journal = JSON.parse(fs.readFileSync(fd, 'utf8'));
      const tx = ethers.Transaction.from(journal.rawTx);
      if (journal.schemaVersion !== 2 || !ethers.isHexString(journal.txHash, 32)
        || String(journal.chainId) !== this.chainId || String(journal.signer).toLowerCase() !== this.address
        || !Number.isSafeInteger(journal.nonce) || journal.nonce < 0
        || String(tx.chainId) !== this.chainId || tx.from?.toLowerCase() !== this.address || tx.nonce !== journal.nonce
        || ethers.keccak256(journal.rawTx).toLowerCase() !== journal.txHash.toLowerCase()) throw new Error('Journal identity mismatch');
    } catch {
      throw failure('GOVERNANCE_SIGNER_JOURNAL_INVALID', 'Invalid signer transaction identity, hash or payload');
    } finally { fs.closeSync(fd); }
    return journal;
  }

  _clearPending(hash) {
    this._assertOwned();
    const journal = this._readPending();
    if (!journal || journal.txHash.toLowerCase() !== hash.toLowerCase()) {
      throw failure('GOVERNANCE_SIGNER_JOURNAL_INVALID', 'Refusing to clear another transaction journal');
    }
    durableUnlinkSync(this.pendingFile);
  }

  async _nonces() {
    const [latest, pending] = await Promise.all([
      this._rpc('eth_getTransactionCount', [this.address, 'latest']),
      this._rpc('eth_getTransactionCount', [this.address, 'pending']),
    ]);
    const result = { latest: integer(latest, 'confirmed nonce'), pending: integer(pending, 'pending nonce') };
    if (result.pending < result.latest) throw failure('GOVERNANCE_SIGNER_NONCE_DIVERGENCE', 'RPC confirmed/pending nonce disagreement');
    return result;
  }

  async _freshNonce(expected) {
    const nonce = await this._nonces();
    if (nonce.pending !== nonce.latest) throw failure('GOVERNANCE_SIGNER_PENDING', 'Unsettled signer transaction; no new transaction signed');
    if (expected !== undefined && nonce.latest !== expected) {
      throw failure('GOVERNANCE_STATE_REFRESH_REQUIRED', 'Signer state changed; refresh public actions');
    }
    return nonce.latest;
  }

  async _receipt(journal) {
    const ethers = this.ethers;
    const receipt = await this._rpc('eth_getTransactionReceipt', [journal.txHash]);
    if (!receipt) return null;
    const tx = ethers.Transaction.from(journal.rawTx);
    if (String(receipt.transactionHash || '').toLowerCase() !== journal.txHash.toLowerCase()
      || String(receipt.from || '').toLowerCase() !== this.address
      || String(receipt.to || '').toLowerCase() !== String(tx.to || '').toLowerCase()
      || !ethers.isHexString(receipt.blockHash, 32)) {
      throw failure('GOVERNANCE_SIGNER_RECEIPT_INVALID', 'Transaction receipt identity mismatch');
    }
    const blockNumber = integer(receipt.blockNumber, 'receipt block');
    const status = integer(receipt.status, 'receipt status');
    if (status > 1) throw failure('GOVERNANCE_SIGNER_RECEIPT_INVALID', 'Invalid transaction receipt status');
    const block = await this._rpc('eth_getBlockByNumber', [ethers.toQuantity(blockNumber), false]);
    if (!block || String(block.hash).toLowerCase() !== receipt.blockHash.toLowerCase()
      || integer(block.number, 'canonical block') !== blockNumber) {
      throw failure('GOVERNANCE_SIGNER_RECEIPT_INVALID', 'Transaction receipt is not in the canonical block');
    }
    const latest = integer(await this._rpc('eth_getTransactionCount', [this.address, 'latest']), 'confirmed nonce');
    if (latest <= journal.nonce) throw failure('GOVERNANCE_SIGNER_RECEIPT_INVALID', 'Receipt has not consumed the confirmed nonce');
    return { transactionHash: journal.txHash, blockNumber, status };
  }

  async _settled(journal) {
    const receipt = await this._receipt(journal);
    if (receipt) {
      this._clearPending(journal.txHash);
      return { transactionHash: journal.txHash, status: receipt.status === 1 ? 'confirmed' : 'reverted', receipt };
    }
    const latest = integer(await this._rpc('eth_getTransactionCount', [this.address, 'latest']), 'confirmed nonce');
    if (latest > journal.nonce) {
      this._clearPending(journal.txHash);
      return { transactionHash: journal.txHash, status: 'replaced' };
    }
    return null;
  }

  async _broadcast(journal) {
    this._assertOwned();
    const settled = await this._settled(journal);
    if (settled) return settled;
    await this.authorizeSend();
    // No error text, including "nonce too low", is evidence of confirmation.
    try {
      const hash = await this._rpc('eth_sendRawTransaction', [journal.rawTx]);
      if (String(hash).toLowerCase() !== journal.txHash.toLowerCase()) {
        throw failure('GOVERNANCE_SIGNER_BROADCAST_MISMATCH', 'RPC broadcast hash differs from signed transaction');
      }
    } catch { /* It may already be propagated. Reconcile only on-chain facts. */ }
    const deadline = Date.now() + this.receiptTimeoutMs;
    do {
      this._assertOwned();
      const result = await this._settled(journal);
      if (result) return result;
      if (Date.now() >= deadline) break;
      await new Promise((resolve) => setTimeout(resolve, Math.min(this.receiptPollMs, deadline - Date.now())));
    } while (Date.now() < deadline);
    throw failure('GOVERNANCE_TRANSACTION_UNCERTAIN', 'Signed transaction remains unsettled; journal retained, no other action signed');
  }

  async _recover() {
    const journal = this._readPending();
    if (!journal) return null;
    // Pool/bridge keepers use a stronger multi-RPC recovery quorum. A governance
    // runner must not weaken that policy or delete their pending transactions.
    if (journal.poolName !== JOURNAL_OWNER) throw failure('GOVERNANCE_SIGNER_OTHER_PENDING', 'Another keeper owns the pending transaction; no governance transaction signed');
    return await this._broadcast(journal);
  }

  async reconcile() { return await this._locked(() => this._recover()); }

  async execute(command, prepare) {
    const ethers = this.ethers;
    return await this._locked(async () => {
      const recovered = await this._recover();
      if (recovered) {
        const error = failure('GOVERNANCE_STATE_REFRESH_REQUIRED', 'Recovered signer transaction; refresh public actions before signing');
        error.recoveredTransaction = recovered;
        throw error;
      }
      const nonce = await this._freshNonce();
      const request = await prepare(); // Re-simulate after acquiring the lock.
      if (!request) return { skipped: 'No useful transition after signer lock' };
      if (!ethers.isAddress(request.to) || request.to === ethers.ZeroAddress || !ethers.isHexString(request.data)) {
        throw failure('GOVERNANCE_SIGNER_CONFIGURATION', 'Public governance transaction target and calldata required');
      }
      const populated = await this.signer.populateTransaction({ to: request.to, data: request.data, value: 0n, chainId: BigInt(this.chainId), nonce });
      await this._freshNonce(nonce);
      this._assertOwned();
      await this.authorizeSend();
      const rawTx = await this.signer.signTransaction(populated);
      this._assertOwned();
      const tx = ethers.Transaction.from(rawTx);
      if (String(tx.chainId) !== this.chainId || tx.from?.toLowerCase() !== this.address || tx.nonce !== nonce || tx.value !== 0n
        || tx.to?.toLowerCase() !== request.to.toLowerCase() || tx.data.toLowerCase() !== request.data.toLowerCase()) {
        throw failure('GOVERNANCE_SIGNER_SIGNATURE_MISMATCH', 'Signed transaction differs from the authorized public action');
      }
      await this._freshNonce(nonce);
      this._assertOwned();
      if (this._readPending()) throw failure('GOVERNANCE_SIGNER_JOURNAL_INVALID', 'Pending journal appeared before signing commit');
      const journal = { schemaVersion: 2, rawTx, txHash: ethers.keccak256(rawTx), label: `governance:${String(command).slice(0, 100)}`,
        poolName: JOURNAL_OWNER, signer: this.address, chainId: this.chainId, nonce, createdAt: new Date().toISOString() };
      durableWriteFileSync(this.pendingFile, `${JSON.stringify(journal, null, 2)}\n`, { encoding: 'utf8', mode: 0o600 });
      const result = await this._broadcast(journal);
      if (result.status !== 'confirmed') {
        throw failure('GOVERNANCE_STATE_REFRESH_REQUIRED', 'Transaction reverted or was replaced; refresh public actions');
      }
      return result;
    });
  }
}

module.exports = { GovernanceTransactions, stateDirectory, JOURNAL_OWNER };

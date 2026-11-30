'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { createInterface } = require('node:readline');
const { ethers } = require('../contract_commands');
const { importFixtureState, localClient } = require('./installation-gas');
const { RemoteInstallationBook } = require('../../../governance/ARB/abi.json');
const { main: runOperator } = require('../../../governance/ARB/automation/multichain-runner');
const { REVIEW } = require('../../../governance/ARB/scripts/prepare-installation-dependencies.cjs');

const BASE_CHAIN_ID = 8453;
const STATE = 'tuple(uint256 chainId,bytes32 network,bytes32 blockHash,address account,bytes32 codeHash,bytes[] accountProof)';
const FIXTURE_TYPES = ['uint256', 'bytes32', REVIEW, STATE, 'bytes[][]', 'address[5]', 'bytes[]', 'bytes32[][]', 'bytes32[][]'];

function writeFixture(file, value) {
  const json = JSON.stringify(value, (_, item) => typeof item === 'bigint' ? String(item) : item);
  fs.writeFileSync(file, json, { mode: 0o600 });
}

async function localEndpoint(child) {
  const output = createInterface({ input: child.stdout });
  let timer;
  try {
    return await new Promise((resolve, reject) => {
      timer = setTimeout(() => reject(Error('Local Anvil did not start')), 10000);
      child.once('error', reject);
      child.once('exit', () => reject(Error('Local Anvil stopped')));
      output.on('line', line => {
        const address = line.match(/Listening on (127\.0\.0\.1:\d+)/);
        if (address) resolve('http://' + address[1]);
      });
    });
  } finally {
    clearTimeout(timer);
    output.close();
  }
}

async function replay(file) {
  const [timestamp, instance, review, state, proofs, addresses, codes, slots, values] =
    ethers.AbiCoder.defaultAbiCoder().decode(FIXTURE_TYPES, fs.readFileSync(file, 'utf8').trim());
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'liquidhub-remote-signer-'));
  // Use the fork's captured contracts and storage, with a fresh signer and no upstream RPC.
  const child = spawn('anvil', [
    '--host', '127.0.0.1', '--port', '0', '--accounts', '0',
    '--chain-id', String(BASE_CHAIN_ID), '--timestamp', String(timestamp),
  ], { cwd: dir, stdio: ['ignore', 'pipe', 'ignore'] });
  let provider;
  try {
    const url = await localEndpoint(child);
    const request = await localClient(url);
    const accounts = addresses.map((address, i) => ({
      address, code: codes[i], storage: slots[i].map((slot, j) => ({ slot, value: values[i][j] })),
    }));
    const overlay = path.join(dir, 'overlay.json');
    writeFixture(overlay, { schema: 'liquidhub.native-test-state.v1', accounts });
    await importFixtureState(request, overlay);

    const signer = ethers.Wallet.createRandom();
    await request('anvil_setBalance', [signer.address, ethers.toQuantity(ethers.parseEther('1'))]);
    provider = new ethers.JsonRpcProvider(url);
    const book = new ethers.Contract(addresses[0], RemoteInstallationBook, provider);
    const manifest = path.join(dir, 'manifest.json');
    const jobs = path.join(dir, 'jobs.json');
    writeFixture(manifest, {
      schemaVersion: 1, chainId: BASE_CHAIN_ID,
      contracts: { RemoteInstallationBook: { name: 'RemoteInstallationBook', address: addresses[0], codeHash: ethers.keccak256(codes[0]) } },
    });
    writeFixture(jobs, {
      schema: 'liquidhub.multichain.jobs.v1', chainId: BASE_CHAIN_ID,
      jobs: [{ command: 'installation/refresh-dependencies', args: [instance, [...review], [...state], proofs] }],
    });
    const env = {
      GOVERNANCE_RPC_URL: url, GOVERNANCE_MANIFEST: manifest, GOVERNANCE_MULTICHAIN_JOBS_FILE: jobs,
      GOVERNANCE_PRIVATE_KEY: signer.privateKey, GOVERNANCE_STATE_DIR: path.join(dir, 'signer'),
    };
    const reviewHash = await book.instanceDependencyReview(instance);
    assert.notEqual(reviewHash, ethers.ZeroHash);
    assert.notEqual(await book.dependencyProofBlock(reviewHash), state.blockHash, 'Expected a pending local proof');

    await runOperator(env, ['--once', '--send']);
    const events = await book.queryFilter(book.filters.DependencyProofReceived(reviewHash, state.blockHash));
    assert.equal(events.length, 1);
    assert.equal(events[0].args.clear, true);
    assert.equal(await book.dependencyProofBlock(reviewHash), state.blockHash);
    const receipt = await events[0].getTransactionReceipt();
    assert.equal(receipt.status, 1);
    assert.equal(receipt.to, addresses[0]);
    assert.equal(receipt.from, signer.address);

    await runOperator(env, ['--once', '--send']);
    const transactionCount = await request('eth_getTransactionCount', [signer.address, 'latest']);
    assert.equal(BigInt(transactionCount), 1n, 'An up-to-date proof must not consume another nonce');
    console.log(JSON.stringify({ chainId: BASE_CHAIN_ID, confirmed: 1, duplicate: 0, rpc: 'isolated-loopback', transactionHash: receipt.hash }));
  } finally {
    provider?.destroy();
    if (child.pid && child.exitCode === null && child.signalCode === null) {
      const stopped = once(child, 'exit');
      child.kill('SIGTERM');
      await stopped;
    }
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

if (require.main === module) {
  replay(process.argv[2]).catch(error => { console.error(error.message); process.exitCode = 1; });
}
module.exports = { replay };

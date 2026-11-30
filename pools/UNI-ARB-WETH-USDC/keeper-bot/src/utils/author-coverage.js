// SPDX-License-Identifier: MIT
'use strict';
const {Contract, ZeroAddress} = require('ethers');
const abi = ['function pool() view returns(address)', 'function authorKeeper() view returns(address)',
  'function lastKeeperProof() view returns(uint64)', 'function confirmKeeper()'];

function authorCoverageMonitor(makeContract = (address, methods, runner) => new Contract(address, methods, runner)) {
  let nextRead = 0;
  return async (rpc, wallet, vault) => {
    if (!wallet || Date.now() < nextRead) return;
    nextRead = Date.now() + 5 * 60_000;
    async function read(provider) {
      const block = await provider.getBlock('latest');
      const at = {blockTag:block.number};
      const pool = makeContract(vault.target, ['function feeRebate() view returns(address)'], provider);
      const address = await pool.feeRebate(at);
      if (address === ZeroAddress) return {due:false};
      const escrow = makeContract(address, abi, provider);
      const [source,keeper,proof] = await Promise.all([escrow.pool(at),escrow.authorKeeper(at),escrow.lastKeeperProof(at)]);
      if (source.toLowerCase() !== vault.target.toLowerCase()) throw Error('Pool author escrow mismatch');
      return {address, due:keeper.toLowerCase() === wallet.address.toLowerCase() && proof > 0n && BigInt(block.timestamp) >= proof + 86400n};
    }
    const observed = await rpc.executeConsensusRead(read, JSON.stringify, 'pool author keeper coverage');
    if (!observed.due) return;
    // A successful maintenance operation can refresh coverage between the consensus read and signing.
    await rpc.executeSignedTxWithRetry(async provider => {
      const current = await read(provider);
      if (!current.due || current.address !== observed.address) throw Error('Keeper confirmation is no longer due');
      const signer = wallet.connect(provider);
      const escrow = makeContract(current.address, abi, signer);
      await escrow.confirmKeeper.staticCall();
      return {wallet:signer, request:await escrow.confirmKeeper.populateTransaction()};
    }, 'confirmKeeper');
  };
}
module.exports = {authorCoverageMonitor};

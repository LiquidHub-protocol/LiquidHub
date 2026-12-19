# Public Delta Neutral pool keeper

Run permissionless Delta Neutral maintenance with your own wallet and RPCs. Governance membership, the company bot, AWS and the internal pool directory are not prerequisites. The first mint is public through the installed module and FIFO deposit processing. Contract guards enforce timing, fixed routes, recipient, price limits and keeper-priority windows; running this process never overrides them.

## Existing pool configuration

Configure three public RPCs for routine reads and three independent operational RPCs for critical checks. Free or self-hosted RPCs qualify when they pass the [pool capability checks](../../factory/ARB/README.md#pool-rpc-coverage).

Install the pinned dependencies with `npm ci`. Use the [pool’s operator template](../.env.example) to prepare `keeper-bot/.env` with your own RPCs and gas policy. The template sets `CHECK_INTERVAL_MIN=1`.

```sh
node src/keeper.js --check-only
node src/keeper.js
```

`--check-only` does not sign. A funded `KEEPER_PRIVATE_KEY` is needed only for actual public transactions. Configure your own RPC URLs, bounded gas policy and durable signer-state directory; do not use the same signer concurrently on hosts that do not share its lock/journal. Never put credentials in a public file.

## A new admitted factory instance

Obtain its canonical public JSON export (`liquidhub.public-pool.v1`) from `factory/ARB/scripts/export-pool.js`. Configure `KEEPER_TRUSTED_REGISTRY_ADDRESS` locally after checking the chain's published Registry address; the exported file may not choose a different trust anchor. Then:

```sh
node src/keeper.js --pool-manifest /absolute/path/public-pool.json --check-only
node src/keeper.js --pool-manifest /absolute/path/public-pool.json
```

The exported `BOT_ADDRESS` identifies the company fallback signer observed on-chain. The keeper keeps its own wallet and RPC configuration when that address changes.

The manifest supplies the received native component ABIs and public pool bindings. It cannot set your RPCs, keys, AWS settings, gas ceilings or trusted Registry. Before any action can be signed, independent RPC reads verify the Registry, Activated catalogue receipt, configuration hash, Vault/module/engine/escrow bindings, DEX pool, tokens, USD feeds, fee and decimals. A genuine Vault address is insufficient to authorize a substituted router or token. The public configuration contains no secrets and requires no new keeper source directory for each pool.

The keeper can maintain a retiring pool while its users withdraw. Treasury USDC conversion routes remain fixed on-chain, with commissions held locally on each blockchain. Remuneration is optional: the displayed rates/caps come from this source's current `sourceBounty` settings; missing reserves or a failed payment never gate maintenance. The chain's technical-governance keeper uses a separate public runner for membership and ballots.

## Validation

`npm test` runs liveness, nonce/journal safety, process locks, public first mint and manifest tampering tests. These tests do not deploy contracts or send network transactions. On restricted macOS sandboxes, process-lock tests need access to process start identity; keep that check enabled rather than weakening the lock.

Urgent health-factor repair uses the fixed on-chain HF 1.4 trigger, remains independent of ordinary voting/cooldowns, and preserves the bounded emergency gas bypass. An operating-target vote does not change that trigger. If flash or swap liquidity is insufficient to reach the operating target, the contract first tries the reserve target, then up to three smaller flash amounts. A successful flash repair must reduce debt and improve HF within the same oracle and slippage limits. A partial flash repair that leaves HF below 1.40 earns no repair bounty.


### Company-created pool descriptors

`--pool-manifest <public.json>` also accepts an explicit `origin: company` descriptor. It verifies the trusted Registry, the Governor’s frozen companyInstallationHash, component runtime hashes, profile, tokens, routes and Treasury bindings without a catalogue admission. The company exports this secret-free descriptor after its typed installation; it cannot set the keeper’s RPC, signing key or transaction policy. A nonmember keeper has the same guarded operational rights, including first mint. Factory descriptors keep their separate activated-catalogue proof.

## Operating the author’s keeper

This pool runner can serve an approved member proposal. The author earns **1% of the LP trading fees collected across the whole Liquid Hub pool** at the current rate while this registered signer maintains coverage. Before voting, the operator must fund its wallet on the pool’s chain and attest the exact dossier. The proof must be less than 72 hours old at ballot opening and again at activation. The seven-day vote outlasts the first proof, so renew before installation. [Prepare the keeper commitment](../../factory/ARB/README.md#prepare-and-inspect-the-keeper-commitment) · [See how the Safe can adjust the author rate](https://liquidhub.org/governance/charter#pool-author-coverage)

Once activated, load the confirmed descriptor with `--pool-manifest`, verify it with `--check-only`, then run continuously with signing enabled. When no completed eligible work has renewed coverage, the keeper submits `confirmKeeper()` at its own expense once 24 hours have elapsed. Monitor the gas balance, confirmed transactions and `lastKeeperProof()` on the escrow returned by the vault’s `feeRebate()`. The confirmation carries no bounty.

At **72 hours** without proof, the Treasury receives the author share on new collections. Restore the funded signer and confirm that the outstanding fees were settled for the Treasury and `authorCovered()` is true. Only subsequent collections accrue to the author again. Ordinary public bounties remain separate. [Runner setup, PM2, recovery and claims](../../factory/ARB/README.md#run-the-dedicated-pool-keeper)

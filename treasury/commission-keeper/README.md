# Liquid Hub Treasury conversion keeper

This permissionless keeper swaps commission assets for USDC on the **same blockchain**. It serves the chain's shared pool Treasury and its separate SwapTreasury. The resulting USDC remains in the local Treasury; company withdrawals are a separate operation. Governance membership is not required.

## Run

```sh
npm ci
cp config/.env.example config/.env
# Set your own unfunded-in-example wallet key, gas limit, RPC endpoints and Treasury entries.
npm test
node src/keeper.js
```

Configure each deployed Treasury once with its same-chain USDC and three distinct RPC endpoints for chain authentication and receipt/nonce consensus. Pool sources and commission tokens are discovered automatically from the Registry bound to that Treasury, including newly activated factory pools. No per-pool token-list edit or company permission is needed.

Discovery checks sealed installation, the Vault’s Treasury/Registry bindings, the Treasury’s sealed source and its installed assets. It reads at most 16 registered pools per cycle, rotating through larger registries; the cursor is only an in-memory optimization. Retired pools remain discoverable so their remaining commissions can settle. Routes, output minima, beneficiaries and rewards remain enforced by the contracts.

`tokens` and `conversions: [{"source":"<vault>","token":"<commission token>"}]` remain optional explicit additions. For a separate SwapTreasury, set `"discoverSources": false` and list its non-USDC commission tokens. Different blockchains keep separate Treasury entries. Never publish config/.env, signed transaction journals or your key.

## Rewards and costs

The initial reward is 0.50 USDC for a completed eligible conversion. Actual USDC output must be at least 100 times the reward (50 USDC initially), with at least six hours between payments. UTC-day and rolling-24-hour spending share an initial cap of 2 USDC per Treasury. The Safe can adjust amounts/caps within immutable bounds, without resetting windows. Available reserves and current settings are on-chain; payment is conditional, not a gas reimbursement guarantee.

`ENABLE_UNPAID_FEE_CONVERSIONS=true` also allows the operator to pay gas for valid conversions when rewards are unavailable. Set it to false to prefilter for reward eligibility; changing state or budget exhaustion can still leave a conversion unpaid. A public conversion never depends on a funded bounty. Wrapping native fees alone earns no reward.

## Execution safety

The caller cannot set routes, destinations, slippage or output minima. The keeper simulates bounded tranches before signing and enforces its gas-price ceiling. Transactions sharing a wallet use the same `KEEPER_STATE_DIR`, process-identity signer lock and write-before-broadcast recovery journal. Chain mismatch, ambiguous nonce or unconfirmed signed raw prevents a second signature until reconciliation. Legacy signer journals are detected for safe migration; never delete them to force a fresh transaction.

The internal company bot uses the same public conversion functions and limits. Its worker `app/scripts/treasury-maintenance.js` remains a fallback; critical pool/HF work and pool keeper priority windows stay independent.

The internal runner and public keeper simulate and submit conversions with a 1,600,000 gas limit. In the late-failover fork tests, a transaction limit of 1,254,809 was sufficient on Arbitrum and 1,248,597 on Base. The conversions used 993,251 and 987,569 execution gas respectively, including intrinsic gas. The return to the primary used 510,436 and 488,648. The operator gas-price ceiling and Treasury bounty caps still apply. The L1 data fee varies by chain and transaction.

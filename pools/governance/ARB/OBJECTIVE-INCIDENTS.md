# Objective pool incidents

A retirement vote must identify an incident verified by ObjectivePoolSafety. A narrative, arbitrary hash, RPC outage, external Panic or failed transaction cannot establish a fault. Verification runs both when the proposal is created and when it executes.

| Kind | Positive check |
| --- | --- |
| Principal security | Changed received Vault/manager/controller/hedge code, broken sealed custody binding, live LP NFT held outside its manager, or an unknown unlimited spending approval |
| Strategy | Broken engine/module binding, invalid canonical range, or inconsistent fixed DN HF configuration; three observations over 24 hours |
| Commission routing | Inconsistent received recipient, rate, collector or Treasury source, with positive trading fees due; three observations over 72 hours |
| Historical principal drain | Canonical successful normal withdrawal from zero parent-state shares, no earlier deposit in that block, and unambiguous real LP principal transfers from DEX to manager to Vault to wallet |

Normal guards, stale prices, depegs, low market HF, insufficient gas, an empty NFT, dust approval, missing data, zero fees, rounding, and an underfunded rebate/bounty budget are not incident proofs. Strategy/commission observations require a recent valid price cache, no accounting cycle and no exit-only state. They are spaced observations, not a claim of continuous state between transactions. A currently recovered state blocks execution. Recovery recorded by observe, stale observations or a voted configuration revision invalidate the old observation generation. Recovery between transactions that nobody recorded cannot be inferred from these samples.

The Safe's existing bounded emergency powers remain independent. A voted closure must leave five other started pools accepting deposits on the affected blockchain. The destination registry excludes outstanding closure reservations and pools under a timed or indefinite deposit block. The Safe can still close a pool in an emergency below that floor. After a Safe closure, governance can ratify a proven LP principal drain once per pool without decreasing the active count again. User claims, exits and maintenance survive; terminal delisting still requires no outstanding shares, deposits, LP NFT or DN debt.

## Separate incidents for collective model protection

A model can be suspended for ten days at most twice in any rolling 90 days across all its aliases. [Each suspension](../../../docs/GOVERNANCE-PUBLIC-GUIDE.md#who-can-start-collective-model-protection) needs a distinct incident, a fresh 24-hour majority and an installed alternative. Holds cannot overlap. Evidence consumed for a start stays spent even after the 90-day window.

For a repeat in the same category, the verifier checks the **same affected pool** and requires `previous start < verified recovery < first observation of the new fault`. Refreshing a proof, a configuration change, an expired observation or a missing RPC response cannot prove recovery. On another chain the authenticated receiver must establish the clearance and the later incident. An irrevocable source clearance is required on the finalized storage-proof path. A historical LP principal drain cannot establish a recovery. A different category still requires fresh evidence of its own.

## Public observation

The shared governance runner discovers Registry pools and checks fixed positive predicates at its normal cadence. It sends an observation only when due. It never votes. Observations earn no new bounty and cannot drain a daily bounty budget.

The typed commands include incident/check, incident/next, incident/observe, incident/count, incident/id, incident/read and incident/assert. Source, fault kind and any relevant actor/spender are explicit. Only the Governor can bind a source, once, during bootstrap, factory or company installation. The verifier itself is configured once before sealing. There is no mutable owner, arbitrary-call probe or public fault flag.

Public invalidation forwards a fixed eight-million-gas validation budget and accepts only explicit received-contract invalid-state errors. Empty failures, Panic, insufficient gas and checks consuming more than four million gas are unavailable evidence: no cancellation or bounty. This conservative margin keeps a computation failure from becoming an invalid-state claim. Fault verification also requires four million gas available before starting its bounded reads. These are validation budgets, not actual gas charged; wallet estimation must account for them. Future models/receivers must be tested within this budget and must not normalize insufficient computation into an invalid-state claim.

The governance proposal form selects a verified incident by its readable description; no hash or JSON entry is needed. Prose explains the incident but cannot replace proof. The remote retirement port requires an authenticated receiver implementing verifyObjectiveIncident; missing capabilities fail closed. No unimplemented remote proof is replaced with a company statement. The [Base incident emitter](src/GovernanceRemoteIncidentEmitter.sol) can relay only positive source-verifier evidence and positive recovery, paid by the public caller. The Arbitrum receiver pins that sender separately from the future Base command executor; incident messages from the command sender and command messages from the incident sender are rejected. Only a proven historical LP-principal drain is permanent; code/custody and other reversible principal-safety, strategy and commission faults expire after six hours unless refreshed. A historical drain cannot be cleared. The Base-specific historical LP witness and the separate source-chain installation/retirement executor are not yet available, so this is not a live Base pool integration. The two-fork test uses the real Base CCIP router for send and injects delivery at the Arbitrum router boundary; it does not establish network delivery.

The separate finalized-storage-proof path accepts reversible source incidents for at most ten days from the source observation. Anyone can prove a positive source clearance; a cleared incident cannot be replayed, while a new fault can be submitted. A historical LP-principal drain remains permanent. An unrelayed retirement reservation can be cancelled publicly after its evidence expires or clears. A dispatched command stays reserved until an authenticated source non-execution receipt is proved; the frozen command remains publishable after evidence expiry so the source can issue that receipt. This path has a different timing and proof boundary from the six-hour CCIP incident relay.

## Historical LP principal witness

LPPrincipalWitness verifies canonical Arbitrum headers, receipt inclusion, account/storage proofs, LP decrease and actual canonical token Transfer logs. Bounties, rebates, refunds, company fees, emergency exits, mixed collections, partial pass-throughs and ambiguous DN debt-repayment routing are excluded. This is a narrow positive proof, not a general trace interpreter or a promise to detect every hack.

With an exported manifest and an operator-selected GOVERNANCE_RPC_URL:

```sh
node scripts/prepare-principal-witness.js --manifest deployments/manifest.json --transaction 0xTRANSACTION_HASH --vault 0xVAULT --token-index 0 --output /tmp/lp-principal-proof.json
```

Preparation reads only public chain data, including eth_getProof. It reconstructs and checks the receipt root and canonical header hashes, handles Nitro system receipts, and exports ordered typed jobs. It never reads a signing key or broadcasts.

Select each job without editing JSON:

```sh
node contract_commands.js incident/anchor --manifest deployments/manifest.json --prepared /tmp/lp-principal-proof.json --job 0
```

Use the exact command and index recorded for later jobs: incident/anchor-ancestors, then incident/principal. Default output is unsigned calldata; --simulate is read-only. Each later job can be simulated after its predecessor confirms. Reconcile confirmed transactions before retrying.

The initial recent header uses ArbSys's 256 L2-block window; submit it promptly or prepare again. Older headers can be backfilled through authenticated parent links, at most 64 per transaction, rather than relying on a trusted historical root. The ordinary fifteen-minute keeper loop is not a header attestation. The default read budget is 4,096 parent headers, explicitly adjustable up to 100,000. The reporter pays these exceptional proof costs; there is no automatic heavy archive scan.

Bounds include at most 32 preceding receipts, complete authenticated prefix, bounded logs/bytes and exact received native layout (shares mapping slot 3, manager position slot 16). Unsupported or ambiguous histories are rejected. Future models must preserve the received V1 interfaces/layout or provide a separately validated compatible proof policy as part of their integration; unknown reads never authorize retirement.

## Installation and validation

The existing DeployTechnicalGovernance script also creates ObjectivePoolSafety and LPPrincipalWitness once and connects the verifier before sealing. Do not deploy them separately. They are shared contracts, not additional pool libraries. The manifest exporter derives their addresses and code hashes; frontend/admin Contracts inventories include both and link their sources.

The tests distinguish synthetic authenticated-trie fixtures with a mocked ArbSys trust seam from the three real native suites on an Arbitrum fork. Injected faults are labelled tests, not a discovered live exploit. Pinned MIT Optimism helpers and provenance are included in vendor/optimism/SOURCE.json.

Sources: [ObjectivePoolSafety](src/ObjectivePoolSafety.sol), [LPPrincipalWitness](src/LPPrincipalWitness.sol), [typed proof preparer](scripts/prepare-principal-witness.js), [ArbSys reference](https://github.com/OffchainLabs/nitro-precompile-interfaces/blob/main/ArbSys.sol).

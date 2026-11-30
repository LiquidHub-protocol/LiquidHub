# Prepare a pool before its governance vote

Any member can prepare a new instance of an **active company-approved model** with these public tools. Collect the market history, calibrate, test and freeze every setting before asking members to vote. You use your own computer and RPC access. No company environment file, database, AWS account, internal bot or company signature is needed for this preparation.

This toolkit prepares evidence and unsigned calls. It never signs, broadcasts, deploys to a network or approves its own results. Code families, supported feeds and constructor templates remain subject to the fixed constitution and exact catalogue checks. The founding company validates DEX contract families and publishes their factories, models and code versions through its Safe. Members propose exact pools on active models. A new EVM network using such a family needs its network prerequisites and registered company Safe. Existing approved external dependencies can be reused. New addresses require the Safe’s one-time approval for their chain and role before the ballot opens. See the [multichain workflow](../docs/GOVERNANCE-MULTICHAIN-OPERATIONS.md) for network packages and adapters. Copying an unknown contract into a dossier does not admit it.

## 1. Install and obtain the active officially admitted model

For a **short functional check with existing history and unchanged presets**, use `prepare-rehearsal` instead of running a new optimization. After the same input initialization, run:

```sh
node calibration/lib/public-calibration.js prepare-rehearsal --work campaign
node calibration/lib/public-calibration.js check-model --work campaign --rpc-file operator-rpc.json
node calibration/lib/public-calibration.js fork --work campaign --rpc-file operator-rpc.json
node calibration/lib/public-calibration.js native --work campaign --rpc-file operator-rpc.json
node calibration/lib/public-calibration.js execution --work campaign --rpc-file operator-rpc.json
node calibration/lib/public-calibration.js verify --work campaign
node calibration/lib/public-calibration.js export-rehearsal --work campaign
```

This keeps the exact preset, reuses existing datasets, checks **12 real historical points** and the candidate's native installation/first-mint/exit tests, and exports `rehearsal-dossier.json`. It performs no parameter search or full economic sensitivity matrix. The dossier is explicitly `admissionReady:false`, has no vote-publication call, and cannot pass through `evidence` or `bundle` as an economic admission. Use the full workflow below for an actual new-market admission. Local protocol fixtures can support rehearsals while the real protocol is undeployed; they must stay labelled as disposable fork fixtures.

From the public repository root, using Node 22 or later:

```sh
npm ci --prefix calibration --ignore-scripts
npm test --prefix calibration
node calibration/lib/public-calibration.js help
```

For Solidity tests, install the pinned Foundry/compiler and third-party dependencies described in the [repository guide](../README.md) and [factory guide](../pools/factory/ARB/README.md). Build the existing pool, governance and factory projects locally. `forge build` is compilation, not network deployment. Preserve the admitted compiler settings, linked library addresses and source fingerprints.

Create an operator-only `operator-rpc.json` from `examples/operator-rpc.example.json`. Put a free archive-capable endpoint first. Add a fallback only if you want to use it; premium endpoints are never discovered from company configuration. RPC secrets stay in this file, outside the shared campaign. The bounded `timeoutMs` setting defaults to 45 seconds (allowed range 1–60 seconds), so an archive fallback can finish before the caller times out. Use a distinct cache directory for each disposable local fork: chain ID 42161 alone does not identify its synthetic state. A public endpoint can reject archived state, large logs or rate limits: switch to your own capable endpoint when needed. Availability does not lower the evidence requirements.

Set the real Catalogue address and model ID in `model-target.json`, then read them directly from chain:

```sh
node calibration/lib/public-calibration.js model --input model-target.json --work received-model --rpc-file operator-rpc.json
```

This writes the active on-chain publication of the company-approved model, with its chain bindings, a confirmed observation block/hash and a manifest of relevant public addresses. It checks the factory and validator runtime hashes. Obtain the published model's exact component bundle, Merkle proofs, immutable USD-feed proofs and, for STABLE, stable-pair proof. Rebuilding component bytecodes with the admitted compiler and linked library addresses must reproduce `templateRoot`. The [template builder](../pools/factory/ARB/scripts/build-template.js) and [typed configuration tools](../pools/factory/ARB/contract_commands.js) are public. A company API is not an authority for these values.

## 2. Prepare all public settings

Copy `examples/inputs.json`, the appropriate `exposed-profile.json`, `dn-profile.json` or `stable-profile.json`, `base-config.json` and `operational-plan.json` into your working input directory. Edit **all placeholders** before running the campaign. Example dates and initial market constants are starting points, not approval of another market. DN's current reserve parameters must be read from Aave; its example liquidation threshold is not a current-state assertion.

For a **member-authored pool**, put the proposing member’s address, dedicated keeper and native gas budget in `authorTerms` in the file referenced by `inputs.json` → `configuration` before `init`. Use a zero `botOperator`. The automated operating-cost report checks the declared budget against the measured costs. These fields form part of the signed configuration. Company dossiers omit them. [Copy the member configuration and check the readiness proof](../pools/factory/ARB/README.md#prepare-and-inspect-the-keeper-commitment)

The input manifest refers to these files:

| File | What to supply before the vote |
| --- | --- |
| Profile | Chain ID, canonical V3 pool, ordered token addresses/decimals, real fee tier, both raw Chainlink USD feeds, starting strategy settings, commission and slippage assumptions. No URLs or secrets. |
| Received model and manifest | Chain-read publication, factory/validator and protocol bindings, exact admitted economic fingerprint and template root. |
| Base `PoolConfig` | Unique nonzero instance ID and correct model ID; wrapped feeds, ages and proofs; deposit minimum/maximum, cache age, cooldown, refund delay and bot limit; initial multiswap threshold; bot operator; commission; routes to USDC and conversion limits/cooldowns/slippage; STABLE voting bounds or DN reserve/hedge parameters. All fields use the units in the [typed schema](../pools/factory/ARB/src/FactoryTypes.sol). Deposit limits belong to this Liquid Hub pool. |
| Template | Exact linked creation prefixes, constructor schemas and proofs for the active officially admitted model. |
| Installer | Locally compiled `PoolSuiteInstaller` artifact using the received sources/settings. It is used to predict deterministic addresses; no deployment is performed. |
| Operational plan | A positive confirmed `forkBlock` and its nonzero `forkBlockHash` (for example the received model observation), capital sizes, action/stress procedures, cost-measurement method and known limitations. This is a commitment to the procedure, **not a passing test report**. |
| DN context | `examples/dn-context.json`, populated with the public Aave market/reserve assumptions and real token units. It must remain labelled a projection (`exact:false`). Historical variable borrowing rates come from the collected chain history. |

`strategyConfig`, `calibrationDigest` and `operationalEvidenceDigest` are generated by the workflow. Keep placeholder zero values in the input for these generated fields. The selected strategy is encoded as 19 constructor words for EXPOSED/STABLE and 21 for DN. No post-holdout tuning is hidden in this encoding.

For the existing DN family, the installed repair trigger remains 1.4, repair target 1.5 and initial operational cushion 0.5 (initial operational HF target 2). Public search locks the model's critical drift, ordinary hedge delay and installed cushion. It cannot calibrate a different economic fingerprint or a cushion that the installer would not install. Ordinary drift and supported strategy fields can be searched. Changing a protected setting requires the relevant new model procedure.

EXPOSED fee tiers are capped at 3,000 pips (0.30%); DN/STABLE at 1,000 pips (0.10%). Choose 1,000–2,000 bps of gross LP fees for the protocol commission, in one-basis-point increments. The starting rate is 1,000 bps (10%). To propose 15%, pass `--commission-bps 1500` to `init`. It sets the rate in both the campaign profile and the pool configuration before calibration. A rate change requires a new campaign, its evidence and a new keeper attestation for the resulting configuration. The ballot and the installed vault bind the exact rate. Oracle identity, routes, reserve constraints, capacity/depth and constructor bounds remain enforced by the model validator. Never replace a missing admitted USD or stable-pair proof with a locally invented root.

## 3. Collect and calibrate reproducibly

Select four chronological, nonoverlapping periods of at least 90 days each: three development windows and one untouched holdout. Use the same market, fee, USD feeds and units throughout. A young market with insufficient history does not receive a fabricated calibration.

```sh
node calibration/lib/public-calibration.js init --input inputs.json --work campaign
node calibration/lib/public-calibration.js collect --work campaign --window 1 --rpc-file operator-rpc.json
node calibration/lib/public-calibration.js collect --work campaign --window 2 --rpc-file operator-rpc.json
node calibration/lib/public-calibration.js collect --work campaign --window 3 --rpc-file operator-rpc.json
node calibration/lib/public-calibration.js collect --work campaign --window 4 --rpc-file operator-rpc.json
node calibration/lib/public-calibration.js optimize --work campaign
node calibration/lib/public-calibration.js validate --work campaign
node calibration/lib/public-calibration.js freeze --work campaign
```

Collection reads canonical historical blocks, USD prices, pool fee growth and interval events; DN also reads borrowing rates. It pins a confirmed upper head, caches fixed-block reads and caps requests. Each attempted upstream batch uses two RPC methods, including chain identity; both count toward `maxRequests`. Fallback attempts count too. Cache reuse avoids additional paid reads. The cache is operator-controlled research material; independent reruns may use a fresh cache and another provider. The final factory preflight retains its separate three-provider checks.

Optimization uses only the three development windows. The existing public model, fixed-passive benchmarks, constructor bounds, untouched-holdout checks and 27 execution-sensitivity scenarios are reused. The holdout cannot replace a failed selected candidate. EXPOSED/STABLE economics retain the exact accepted holdout metrics; DN retains separate LP fees, debt interest, hedge execution and flash-loan costs. Commission uses the actual configured `TAUX_PRELEV_BPS`. Bounty funding is not deducted again from LP principal or net fees.

The same inputs and tool version reproduce selected settings and numerical results. Timestamps, absolute report paths and runtime diagnostics can differ between independent runs; their raw file hashes can therefore differ. Keep each original campaign intact instead of rewriting its reports to pretend it is byte-identical to another run.

## 4. Validate the frozen candidate before voting

```sh
node calibration/lib/public-calibration.js check-model --work campaign --rpc-file operator-rpc.json
node calibration/lib/public-calibration.js fork --work campaign --rpc-file operator-rpc.json
node calibration/lib/public-calibration.js native --work campaign --rpc-file operator-rpc.json
node calibration/lib/public-calibration.js execution --work campaign --rpc-file operator-rpc.json
node calibration/lib/public-calibration.js verify --work campaign
```

`check-model` checks admission, runtime hashes, chain bindings and the frozen encoded configuration with `eth_call`. It also checks that each published wrapper's underlying feed is the one used for calibration. A wrong oracle proof, model, economic configuration, reserve or route is rejected before the proposal is exported.

`fork` runs the actual production strategy engine against at least 500 historical cases, using the frozen holdout fixture. Its range-manager/position inputs are explicitly labelled mocks; this proves decision parity, not full-position execution. `native` runs the public [candidate-specific integration harness](../pools/factory/ARB/calibration/PublicCalibrationCandidate.t.sol) for the candidate's actual market/configuration: native suite installation, public keeper first mint, partial exit and full exit. Protocol authorities/governance bootstrap and test-wallet funding are local fixtures, because the real instance vote has not happened. After advancing the local cooldown, the smoke test refreshes only oracle heartbeat timestamps while keeping the archived answers; this explicitly labelled zero-price-move scenario is not a forecast or proof of future feed availability. Production strategy, assets, pool, admitted USD/stable roots and routes are reused. These tests operate only on a local fork. Neither command can send a network transaction; the upstream RPC proxy accepts read methods only. The native fork is pinned to the block/hash frozen in the operational plan, rather than a moving latest head. The candidate suite is opt-in: the CLI selects the calibration test directory through a temporary Foundry configuration with absolute project paths and read-only campaign permissions. An ordinary protocol test run does not depend on an unproposed candidate or gain a missing-candidate skip.

### Automatic operating-cost and stress campaign

Run `execution` against the frozen candidate. It reads the installed model again and derives the scenarios from **the exact PoolConfig**, token order/decimals, feeds, conversion routes, deposit limits and hedge settings. No Solidity adaptation, company approval, private environment, AWS account or signing key is required for an instance of these received V3 families.

| Coverage | EXPOSED / STABLE | DN |
| --- | --- | --- |
| Measured operations | Deposit, keeper first mint, partial exit, full exit, canonical rebalance, fee-to-USDC conversion | The same operations, plus canonical hedge adjustment and HF repair with a real Aave flash loan |
| Stress assertions | Loss of current depth, market-wide capital saturation, depeg/oracle disagreement, stale oracle and recovery, withdrawal run | The same assertions, plus real debt-interest accrual, Aave flash-liquidity outage/atomicity and public HF repair |
| Native test count | 11 required successful tests | 15 required successful tests |

The stress suite asserts safe rejection and recovery where relevant; it does not disable a guard to force a successful investment. Rebalance moves the real V3 pool and consumes the engine's actual canonical decision. Debt and collateral remain on the real forked Aave market. Controlled funding, coherent price shocks, depth/oracle/liquidity faults and collateral-withdrawal impersonation are explicitly labelled **local fixtures**, not claims that these actions are available to a public caller. A small Treasury-only fee buffer exercises the conversion threshold without inventing historical LP revenue. Future oracle heartbeat fixtures preserve the archived answers.

For costs, the tool exports each operation's pre-state, replays a cold transaction on a fresh disposable Anvil node for that operation and checks its postconditions against the native test. It retains the actual receipt, gas used, gas price, exact calldata, state/runtime hashes and the chain-specific publication/operator quote. Local execution and extra data/operator fees are added **once**: Ethereum has no separate publication charge, Arbitrum uses NodeInterface, and Base uses the canonical OP upper-bound publication and operator-fee methods. Unknown fee adapters fail closed. RPC L2 block heights are kept distinct from the L1 block number used by Arbitrum's EVM. The replay clock is fixed before mining; Forge's separate global RPC cache is disabled for these checks, while the operator's verified immutable RPC cache remains active. These are fork measurements and archived native fee quotes, not fees paid on the live network or a guarantee of future prices. Installation funding remains the separate post-authorization factory preflight.

`capitalCasesUsd` in the operational plan accepts one to three amounts within this pool's deposit limits. The withdrawal run checks all supplied amounts; transaction costs use the first amount. If omitted, the tool selects one amount a quarter of the way between the minimum and maximum. Do not put unsupported amounts in the plan or change it after freezing. A missing or wrong-chain archive response, unavailable native data-fee quote, failed assertion, missing flash loan, differing replay state or skipped test prevents a passing automatic report.

`execution` generates `transactions.json` and `stress.json` with the existing candidate-scoped evidence formats, plus original Forge output, per-operation pre-states, cold receipts, `costs.json` and `stress-results.json` under `execution-NNN/`. There is no passing flag to fill in manually. Their checksums, exact subject and required scenario/measurement contents are verified again during `evidence`, `bundle` and packaging.

If execution is interrupted, rerun the **same command**. A successful native test attempt is retained and only missing cold measurements are repeated; changed saved inputs are rejected. A reverted cold transaction retains its original receipt and local trace, and those failures remain part of the delivered evidence after a successful retry. An action failure never becomes a passing report by setting a flag. A failed native suite remains archived and a new bounded attempt is created. RPC access remains read-only upstream. Use free RPCs first and an explicitly supplied archive fallback when necessary; immutable caches avoid repeat reads. No fallback is borrowed from company configuration.

## 5. Export and propose

```sh
node calibration/lib/public-calibration.js evidence --work campaign
node calibration/lib/public-calibration.js bundle --work campaign
node calibration/lib/public-calibration.js package --work campaign
```

The `package` command rechecks the full received evidence and writes `delivery-NNN/dossier.tar.gz`, its SHA-256 receipt and an `INDEX.json` of original file hashes. The archive includes frozen settings, original histories, economics, sensitivities, parity, stress and operating-cost evidence, and the unsigned proposal. Operator RPC files, secrets and caches are excluded. It uses the system `tar` available on macOS and Debian. A completed unchanged delivery can be requested again without rebuilding it; a changed artifact is rejected. Functional rehearsals cannot produce a vote-ready delivery.

Share the archive and its checksum along with the public test/tool source version, using durable public storage of your choice; include the archive link and checksum in the proposal dossier. `proposal.json` contains the compatible `prepare-instance` bundle, exact `InstanceRequest`, component proofs, unsigned configuration-publication call and typed `AuthorizeInstance` payload. It can be imported into the public governance creation form. Publish the configuration before requesting the instance vote. Fill the public dossier with the rationale, calibration findings, costs, limitations and immutable artifact links; sign that dossier with the proposing member's wallet through the existing public form. Other members can inspect and reproduce it before voting.

`artifactDigest` hashes the exported calibration dossier file. It is distinct from the portal's signed, author-bound governance dossier ID. The optional `bundle --dossier-hash 0x…` accepts an already published signed dossier hash and exports `propose` calldata; it neither signs nor publishes a dossier. A pool proposal can open without a second supporter. The proposing member is recused from both majorities on their own collective ballot.

For a member dossier, read the **unsigned** `keeperAttestation` in `proposal.json`. The funded operator signs it on the target chain before the vote opens, then renews it before the factory finishes installation. The same proof cannot span the seven-day ballot and the 48-hour execution notice. Use the [dedicated keeper instructions](../pools/factory/ARB/README.md#run-the-dedicated-pool-keeper) for activation, 24-hour service confirmations, Treasury attribution at 72 hours and recovery.

The commitments are acyclic: frozen inputs/settings/tool version → `calibrationDigest`; declared operational procedure → `operationalEvidenceDigest`; these produce the exact configuration hash; native reports bind that hash; the final public dossier binds those reports. `operationalEvidenceDigest` alone does not assert test success. Changing **any** frozen setting/input, commission, route, report or component invalidates the dossier; use a new campaign and the appropriate fresh vote rather than changing an authorized instance.

Only after the instance vote is adopted, its delay has elapsed and the on-chain authorization is executed, run the [factory RPC/gas preflight](../pools/factory/ARB/README.md). It checks actual remaining start/advance/finish calls on a local fork. Running it before authorization must fail; pre-vote calibration never bypasses that condition. After authorization, public keepers or any other executor can create the suite and perform the first mint under the contract's rules. App publication, metadata, logos, database tables, sitemap and internal bot discovery follow the existing confirmed-instance publication process; they are not inputs required from a private company service to calibrate or vote.

## Failure and resumption

Outputs refuse overwrites and campaign paths refuse traversal/symlinks. Completed collection windows can be retained after an interrupted collection of another window. Retain original evidence when a stage fails; rerun that failed stage into a clean campaign/output, or explicitly archive the incomplete output before rerunning it. Never overwrite an optimization after inspecting the holdout. Keep the Node/Foundry versions, received model/template and tool sources with the campaign. Verification is public; admission remains a collective decision.

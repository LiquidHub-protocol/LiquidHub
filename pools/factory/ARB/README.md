# Pool factory and approved DEX models

Start with an existing market on an approved DEX. You do not have to launch a new market or trading pair on the exchange. Check the Liquid Hub registry for the chain, DEX, unordered token pair and profile. If that combination is absent, prepare a dossier against its approved model. A different fee tier alone cannot qualify a duplicate. The factory installs the Liquid Hub pool on top of the market after authorization.

**Proposing a pool as a member?** An approved, activated pool can earn its author **1% of the LP trading fees collected across all its depositors** at the current rate while its dedicated keeper maintains coverage. Start with the [member proposal and keeper walkthrough](#pool-authors-and-keeper-coverage) for the dossier, vote, installation, service checks and payments.

Additional internally approved contract families can be received after bootstrap without replacing the Arbitrum Governor, its network module or the existing Source coordinator. The Source Safe approves the exact model and actual chain bindings; an independently finalized storage proof authenticates that approval before the Arbitrum Safe receives and publishes its mirror. Existing models, pool Treasury and protected rights remain unchanged. See the [future-family reception workflow](../../../docs/GOVERNANCE-MULTICHAIN-OPERATIONS.md#company-approved-future-contract-families).

The founding company internally validates and publishes each DEX contract family through its Safe. Member ballots cannot admit or replace DEX factories, validators, strategy programs or code versions. Members propose exact pools from active company-approved models, including on another supported EVM chain after its dependency, Safe, finality and transport checks. The company may add approved DEX families later without replacing governance.

After a pool-instance vote, public factory finalization registers the Vault and connects its local Registry, exposure journal, depositor voting, fee rebate and Treasury source without a second ballot or a new Safe signature at that step. The first installation on a new chain retains public creation of that chain’s approved Treasury, with the registered company Safe and protected bounty reserves. Later pools and DEX families reuse that chain Treasury. The independent company manual creation and registration lane remains available without a pool vote or catalogue admission.

When members seek to suspend a model, the catalogue verifies a completed installation of a compatible alternative. Its configuration must still pass the applicable validator and its dependencies must remain approved. Public callers can read the selected instance with `protection/witness`, verify another with `protection/check-witness`, and supply it with `protection/refresh-witness` if the selected instance no longer qualifies.

### Native V3 dossier checks

The founding seat and the collective ballot use the same dossier checks. The destination validator records a V2 receipt for the exact configuration. It reads the DEX factory and pool, both tokens and their decimals, the fee tier and the periphery factories. For DN it also checks the approved Aave provider, market and reserve token identities. The first deposit must fit within the proposed pool’s own TVL ceiling.

When a Treasury already uses a token, the proposed feed, maximum age, conversion path and applicable slippage must match the shared sealed policy. Each source retains its own conversion allowance. The receipt attests the destination state at a specific block. Installation checks the current policy again at start and completion. A newly registered installer for another layout of the same DEX preserves the original native family’s checks.

Public descriptors use exactly `POOL_TYPE=exposed`, `deltaneutral` or `stable`, consistently with their received strategy profile. **Every factory proposal and received model must belong to exactly one of EXPOSED, DN (delta neutral) or STABLE**, including future DEXs and EVM chains. A model, alias or adapter cannot silently create a fourth profile or bypass the profile-specific hedge/stable-pair checks. STABLE supports USDC/USDT0 with 6/6 token decimals and the official USDT0 logo. An executor does not need membership or company RPC/API credentials. Choose your own RPCs locally; never place operator credentials in a submitted configuration, descriptor or calibration dossier. The private app receiver separately completes its bot environment, checks every model variable and imports its own operator settings without changing the received contracts or strategy.

The catalogue records which DEX family, version, chain and profile each publication supports. The launch models cover EXPOSED, DN and STABLE on Arbitrum. The founding company internally validates and publishes each DEX contract family through its Safe. Member ballots cannot admit or replace DEX factories, validators, strategy programs or code versions. Members propose exact pools from active company-approved models, including on another supported EVM chain after its dependency, Safe, finality and transport checks. The company may add approved DEX families later without replacing governance. Every instance requires an exact governance authorization. Each new external dependency requires a one-time approval for its chain, role and bindings, through the Safe or an enabled sensitive address ballot. Pools that combine active approved dependencies can proceed without another Safe signature. Any public executor can install, resume and first-mint that approved pool without membership or company RPC/AWS secrets.

## Service replacement after installation

The native validator creates its own `PoolDependencyRotation`. Both manually registered and factory-installed pools using that validator support a public, per-vault **48-hour notice** for replacing an existing USD wrapper, primary router or supported auxiliary swap service. Only the pool chain’s Safe can announce, cancel and execute it. Registry suspension, emergency deposit blocking and Treasury fallback rotation remain separate operations. The underlying tokens, DEX market, Aave positions and economic rights stay fixed. See the [replacement procedure and command arguments](../../../docs/GOVERNANCE-PUBLIC-GUIDE.md#replacing-a-dependency-in-an-installed-pool).


## Contracts and provenance

`ApprovedPoolFactory` creates a deterministic `PoolSuiteInstaller` for one configuration. The installer uses sequential native CREATE operations so that Vault, RangeManager and their mutual bindings are known before constructors run. Each creation-code prefix is checked against the model's Merkle root; constructor arguments are rebuilt by the immutable admitted validator. A vote over an arbitrary initcode hash is never a deployment permission.

The six EXPOSED/STABLE components are PauseController, MultiUserVault, RangeManager, RangeStrategyEngine, SecureBotModule and GovernanceFeeRebate. DN adds AaveHedgeManager between RangeManager and engine. The installer is a per-instance workspace and retains no post-installation pool authority. The factory, V3 validator and shared market-risk policy are infrastructure contracts, not extra libraries linked into every pool. Existing native libraries, including the common VaultAccountingLib, must be linked at their exact received addresses before publication.

The installation transaction configures the native suite, local depositor voting, immutable market-risk guard, common Treasury revenue actors/routes and final Safe ownership. Treasury authenticates the preparing source through the Catalogue as well as the factory, including its rebate escrow. Public activation registers Registry discovery, exposure history and local voting before the first share mint. A separately observable first mint changes the active-pool counter; an empty deployment cannot satisfy the five-active-pool floor on that blockchain.

The native validator checks the strategy’s actual observation windows at the epoch boundary and rechecks startup conditions before final installation. The first-deposit interval must contain a transferable token amount that can mint a position for the selected profile, after decimals, the minimum initial shares and the required LP legs are accounted for. DN admission also requires the ordinary drift threshold to exceed the vault’s fixed 300 bps deposit tolerance.

The DN constructor configuration commits ordinary hedge adjustment, critical hedge drift and ordinary hedge delay separately. `hedgeParameters[0]` is the ordinary drift threshold; `hedgeCriticalBps` and `hedgeAdjustCooldown` are explicit typed fields in both the model economic fingerprint and the exact instance configuration. The current WETH/USDC calibration uses2000bps,2475bps and14400seconds, respectively. The initial validator accepts ordinary thresholds of 301–2,000 bps, critical thresholds250..3000bps with at least250bps hysteresis above the ordinary threshold, and ordinary delays0..86400seconds; founder Safe publication of the model locks one exact economic configuration. These are installation fields, not new post-seal setters or depositor-vote parameters. Final installation reads all three values back. Public configuration exports preserve the received values rather than assuming constructor defaults.

## Initial safety policy

- Every token needs a separately received, positive, fresh Chainlink USD feed. Arbitrum feeds use a sequencer-checked wrapper with its one-hour recovery grace. Unsupported/zero/stale quotes reject new capital; the guard does not wrap withdrawals or urgent HF repair.
- EXPOSED fees are at most3000 pips (0.3%); DN and STABLE at most1000 pips (0.1%). Availability of an actual Uniswap fee tier and pool is checked on-chain. This ceiling is a compatibility bound, not proof that a particular pool is profitable.
- Gross underlying-pool TVL is at least50000USD, and the conservative immediately usable depth must also cover the proposed capital. The capacity check uses current tick-interval liquidity, subtracts existing LiquidHub in-range liquidity, applies a50% margin and compares current/5/15/60-minute prices. The depth bound also takes the minimum of current and5/15/60-minute harmonic liquidity from native V3 observations, before subtracting current LiquidHub liquidity. A temporary addition cannot simply multiply capacity; entry can wait after material liquidity/position changes. It may reject a high-TVL pool with insufficient usable depth. The accounting index retains Active and Retiring instances until a terminal zero-LP/debt/user-position proof succeeds; an entirely retired source is removed from the bounded live index while its history remains public. An old empty source with an expired oracle cannot keep blocking entry. Capital is aggregated only across LiquidHub instances on the **same underlying dexPool**, never across different markets or a blockchain.
- Deposit minimum/maximum stay local to each Vault. The market-capacity guard runs again at queued-deposit processing; a report made before a vote cannot authorize an investment after liquidity disappears.
- This initial DN validator requires token1 to be the received native settlement USDC, because only token0 is shorted. Other collateral is outside this received DN family and cannot be enabled by a pool proposal or by relabelling a model. DN additionally requires the real Aave collateral/borrow reserves, the actual aToken and variable-debt identities, supply/borrow availability and native risk constraints. The reference HF remains1.50, initial operational target2.00, emergency repair1.40; any voted target must satisfy the unchanged stress/LTV constraints.
- STABLE is a separately received family using Standard contracts and four explicit voting grids. Every STABLE model, including a governed canonical model, needs the exact admitted dependency descriptor and a Merkle proof against its independently received `stablePairsRoot`, distinct from `usdFeedsRoot`. The local admission constitution pins that stable-pair root; a candidate cannot supply a different root. USD oracles alone never label a volatile pair STABLE. Root zero disables STABLE in the validator. A stable-pair admission does not guarantee a peg and never blocks an exit after a depeg. The native USDC/USDT0 STABLE suite has its own reception, distinct from WETH/USDC. A calibrated stable-pair model still requires its own received publication and activation; sharing Standard bytecode does not share its economic configuration or stable-pair root.
- Revenue conversion uses deterministic native-USDC routes, identity for USDC or one/two Uniswap V3 hops, with sealed asset routing and slippage, and source-specific input capacity, minimum output and cooldown. For an asset already sealed in the Treasury, an empty path and zero dossier slippage explicitly inherit the shared policy. The full source capacity and a small trade must qualify on the primary or the direct route approved by the local Safe. Every route pool selected for qualification must exist. There is no executor-supplied router calldata or hidden Velora fallback.
- Founder Safe factory/model publication and activation, individual instance authorization, start/install expiry, protection and terminal states are separate. Failed or cancelled instances cannot be revived by replay, renaming or a new receiver version. Neither this factory nor its CLI can amend company economics, bounties, sealed strategy code or an existing instance's constructor configuration.

`deployments/catalogue.initial.json` describes the initial catalogue policy. Verify model deployment separately. V2, V4, other DEXs/chains and live remote transports are not admitted by the initial catalogue. Future-chain Gateway ports exist from bootstrap, but require their own received and tested adapter; the local tests do not prove a production bridge.

## Later deployment order and commands

The following commands document a future explicitly authorized network operation; implementation/tests do not run a broadcast. First install the shared governance/Registry/local voting/Treasury according to [the governance runbook](../../governance/ARB/README.md). The common Treasury must have its wrapped-native feed and global configuration sealed before factory installation. In a standalone USDC/USDT0 STABLE installation, explicitly receive WETH, its separate ETH/USD feed and its USDC route before sealing: USDC token0 is not the native gas asset. No multisig signer-count inspection blocks deployment.

```sh
cd pools/factory/ARB
forge build
node export-abi.js
forge script script/DeployV3Validator.s.sol:DeployV3Validator --rpc-url "$GOVERNANCE_RPC_URL" --account "$DEPLOYER_ACCOUNT" --broadcast
forge script script/DeployPoolFactory.s.sol:DeployPoolFactory --rpc-url "$GOVERNANCE_RPC_URL" --account "$DEPLOYER_ACCOUNT" --broadcast
```

The V3 script creates/reuses `POOL_MARKET_RISK_ADDRESS` for the canonical Registry and creates the immutable validator. Its environment is CHAINID, FOUNDER_SAFE_ADDRESS, TECHNICAL_GOVERNANCE_ADDRESS, VAULT_REGISTRY_ADDRESS, DEPOSITOR_VOTING_ADDRESS, GOVERNANCE_EXPOSURE_JOURNAL_ADDRESS, TREASURY_ADDRESS, UNISWAP_FACTORY_ADDRESS, POSITION_MANAGER_ADDRESS, SWAP_ROUTER_ADDRESS, USDC_ADDRESS, NATIVE_ORACLE_ADDRESS, SEQUENCER_UPTIME_FEED_ADDRESS, FACTORY_USD_FEEDS_ROOT and optional FACTORY_STABLE_PAIRS_ROOT (default zero). For DN admission the validator also needs the constitution-received `FACTORY_AAVE_PROVIDER_ADDRESS` and `FACTORY_AAVE_POOL_ADDRESS`. Both are pinned immutably; a proposed DN pool must use that exact market, and its provider must still point to it. Set both to zero only for a validator that cannot admit DN. Optional `FACTORY_APPROVED_VENUE_LEAVES` is a comma-separated list of constitution-received external-route identities for each token pair; an empty list allows only canonical V3 routes of that validator’s received venue. The factory script needs CHAINID, TECHNICAL_GOVERNANCE_ADDRESS, FOUNDER_SAFE_ADDRESS and POOL_CATALOGUE_ADDRESS. Addresses and runtime hashes belong in the single canonical governance manifest under `contracts.factory`, `contracts.validator` and `contracts.marketRisk`.

Compile each native pool with the pinned compiler/settings, link every library from its actual receipt, then build the public prefix bundle:

```sh
node scripts/build-template.js --profile EXPOSED --libraries exact-library-addresses.json --output exposed-template.json
node scripts/build-template.js --profile DN --libraries exact-library-addresses.json --output dn-template.json
node scripts/build-template.js --profile STABLE --libraries exact-library-addresses.json --output stable-template.json
node contract_commands.js encode-config --file pool-config.json --output encoded-config.json
node contract_commands.js prepare-instance --file pool-config.json --model received-model.json --manifest canonical-manifest.json --output instance-request.json
```

`exact-library-addresses.json` maps each fully qualified source/library name (or unique library name) to its deployed address. Missing or unresolved link references fail. Bundle leaves commit `(componentIndex,keccak256(linkedCreationCode),argsSchemaHash)`. Model publication includes this root, validator/code hash, economic hash and immutable configuration domain. The bootstrap fixes the protected code families and independent code-identity constitution. Later asset dependencies and exact network packages use their typed sensitive votes; DEX code families and strategy implementations remain company-Safe publications. The separate founder manual lane remains available. The proposer selects 1,000–2,000 bps (10–20%) of gross LP fees collected, in increments of 1 bp. The default is 1,000 bps. The vote binds the individual rate in `configurationHash` and `installationHash`. The vault seals that rate. The catalogue’s `LIQUIDHUB_ECONOMICS_V4` commitment protects the protocol commission interval, the author-rate rules, the 200-bps personal rebate and the Treasury. Regenerate unsigned dossiers prepared against the previous economic commitment before opening a vote. The founder manual publication lane remains; the public pool lane is restricted to company-approved native templates and venues. Model publication is company-Safe only; each exact instance requires its sensitive authorization vote, followed by public registration without another ballot.

### Install an authorized instance

For operators creating a pool on an already published model, begin here. The deployment commands above install factory infrastructure.

For every new market, use the standalone [public calibration workflow](../../../calibration/README.md) before voting: own RPCs, three development windows, an untouched holdout, frozen constructor settings and candidate-specific fork evidence. It exports the complete `prepare-instance` bundle for the public governance portal, without a private company environment or API. The internal operational reference remains `docs/RANGE_STRATEGY_CALIBRATION_RUNBOOK.md`. Record the calibration and operational commitments in the exact typed PoolConfig; retain the original measured test reports in the public dossier. The public `execution` command now generates candidate-specific transaction/stress manifests automatically, using the admitted native families without editing test code. It replays cold local transactions, verifies their postconditions and adds the received chain-specific publication/operator charges once. `package` exports the received settings and original evidence as a complete unsigned archive. See the public workflow for exact commands, fixtures and resumption rules. After the instance authorization has been adopted, its delay elapsed and its on-chain authorization executed, the preflight checks current on-chain safety, native gas funding and at least two independent RPC providers. Running it before authorization correctly fails the actual start simulation:

```sh
node scripts/preflight.js \
 --config pool-config.json --profile 0 --manifest canonical-manifest.json \
 --deployer "$PUBLIC_EXECUTOR_ADDRESS" --prepared instance-request.json \
 --model model-publication.json --history-blocks history-blocks.json \
 --evidence evidence-files.json --output preflight-receipt.json
```

`evidence-files.json` contains `{"files":["development-report.json","holdout-report.json","fork-receipt.json"]}`. RPC credentials stay in the operator-only FACTORY_RPC_URLS JSON map (two to five independently operated endpoints), or the legacy FACTORY_DRPC_RPC_URL / FACTORY_ANKR_RPC_URL / FACTORY_ALCHEMY_RPC_URL fields. Free providers are supported when they serve all required archive methods; no vendor is mandatory. Different API paths on one host do not count as independent providers. The preflight hashes these reports; these hashes identify the inputs. Independent calibration and profitability need their own evidence. `history-blocks.json` is an explicit array of archived calibration block numbers. Profile is `0` for EXPOSED, `1` for DN, `2` for STABLE. Anvil must be available on PATH (or `FOUNDRY_ANVIL`). No signing key is required. All configured independent endpoints must agree on the same confirmed current and archived headers, calls, feed/token identities and log digests; latest heads must remain fresh. The exact remaining start/advance/finish calls are then executed sequentially on an ephemeral local fork, with final configured/activated state checked. The upstream proxy permits read methods only.

The native budget sums local execution gas and the received chain-specific publication/operator charges once, then adds a **30% reserve** and checks the actual executor EOA balance. Nitro's native `eth_estimateGas` already includes L1 publication; it must never be added twice. See the [official Arbitrum estimation guide](https://developer.arbitrum.io/arbitrum-essentials/how-to-estimate-gas). The local quote therefore combines Anvil L2 execution with NodeInterface L1-only fees. A test state overlay cannot produce a live preflight receipt. Re-run after a change of executor, market/gas state, configuration or remaining installation steps; a resumed installation quotes only the remaining calls. This replaces the former flat 30-million-gas twofold reserve.

Publish the full encoded configuration through Catalogue before instance adoption. A caller can retrieve it by hash without a company API. Use the governance commands for publication, proposal, vote, finalization and execution. Pool-instance proposals require no second supporter. `prepare-instance` predicts the workspace/components and exact installation hash; changing any configuration byte invalidates that authorization.

```sh
node contract_commands.js help
node contract_commands.js start --args '["INSTANCE_ID","EXACT_CONFIGURATION","RECEIVED_FIRST_PREFIX",["MERKLE_PROOF"]]' --manifest canonical-manifest.json
node contract_commands.js advance --args '["INSTANCE_ID","RECEIVED_NEXT_PREFIX",["MERKLE_PROOF"]]' --manifest canonical-manifest.json
node contract_commands.js finish --args '["INSTANCE_ID"]' --manifest canonical-manifest.json
```

These examples prepare calldata only. `--simulate --from <executor>` uses eth_call; only `--send` broadcasts with the executor's own GOVERNANCE_PRIVATE_KEY. Explicit sends use the same chain/signer process lock, latest/pending nonce checks and durable signed-transaction journal as the governance CLI/keeper. Processes sharing a key on one host must share `GOVERNANCE_STATE_DIR` or `KEEPER_STATE_DIR` (default `~/.liquidhub-keeper-state`); never use that executor key concurrently on separate hosts. The common governance keeper can run this same staged flow from a public models bundle; it never supplies model/proposal approval votes. Public first-mint and subsequent maintenance use the existing native keeper commands after activation.

## Public keeper export and publication

The public descriptor also records `installationContract`: the `PoolSuiteInstaller` address and runtime hash observed at the same block. Both the public Contracts directory and the admin dashboard list this helper alongside the pool's contracts and libraries. Its receipt must match the pool's chain, vault and instance; it grants no execution role or visibility-setting permission. A pending or temporarily unverifiable deployment keeps its inventory row without publishing an unchecked address.

```sh
node scripts/export-pool.js --instance "$INSTANCE_ID" --manifest canonical-manifest.json --output public-pool.json
```

The exporter verifies activated Catalogue/Factory/Registry provenance and writes `liquidhub.public-pool.v1`: schemaVersion, chain/profile/model/instance, exact configuration/hash, decoded public strategy settings, received chain bindings, all native ABIs/addresses/runtime hashes and public environment values. The operator keeps its own RPC/key. Existing Standard/DN keepers accept `--pool-manifest public-pool.json`; the manifest cannot replace their locally trusted Registry or supply a private signing key. No new keeper code or AWS secret is needed for each additional instance of a received family. Repository/site provisioning (folder, PostgreSQL metadata, logos, SEO/sitemap) is a separate idempotent projection of the on-chain activation, not an execution permission.

## Keeper readiness and bounty financing

Before a new factory pool is presented as ready for deposits, publish its compatible keeper manifest and execution-test receipt, and verify at least one keeper operator has working RPC access and native gas on the target chain. That operator can be any public participant, need not hold a governance seat and need not be the founding company. A keeper may perform the first mint and later public maintenance. The company does not undertake to run a bot for every new pool. Publish current coverage and the last verified action. Other operators can execute ordinary work, but only the committed keeper or its accepted successor can maintain the [pool author’s coverage](#check-coverage-recover-and-claim).

The shared pool Treasury on that chain funds useful rebalance, checkpoint, deposit and, for DN, hedge/repair bounties from protected source reserves. USDC conversion has one shared chain-wide bounty budget, not a fresh daily allowance per pool. The initial category amounts and caps are the received profile defaults; only the local Safe may adjust them within immutable bounds. A member's pool proposal, factory model or keeper manifest cannot set or reset them. A new source starts with no unearned reserve: if the budget is empty, a transfer fails or a cap is reached, a valid public action remains executable without a bounty or later payment claim. Neither user principal nor another pool's protected reserve pays that source's keeper.

The descriptor's `libraries` records include every linked deployment's name, source, address, ABI, runtime hash, owning contracts and exact link offsets. `pool-layout.json`, generated alongside `pool-abis.json` by `node export-abi.js`, contains the compiled native runtime layouts; **exporting a pool does not require an `out` directory**. The exporter checks normalized runtime code, immutable consistency, repeated link addresses and all recursive dependencies at the same observed block. A shared Treasury can retain different library deployments: an additional `Treasury/LibraryName` entry displays that address rather than forcing new pools to reuse it. The metadata does not grant a role or alter a deployment.

## Validation and scope of proof

The public [factory runtime layout workflow](../../../.github/workflows/factory-runtime-layout.yml) compiles Standard (Exposed), DN, the native Stable pool and the governance rebate contract from the checked-out sources. It requires all three compiled-runtime tests to pass against their versioned layouts. The runner keeps the generated Foundry artifacts for the duration of the job.

```sh
forge test
node --test contract_commands.test.js scripts/*.test.js
```

`NativeFactory.t.sol` uses real Standard/DN constructors, common Treasury, Governor/Registry/local voting/journal and genuine Uniswap/Aave addresses on an Arbitrum fork. Only the bootstrap qualification source is a labelled fixture, so governance can be formed before factory activation. Library linkage/provenance checks are actual CREATEs, not a mock receipt. `NativeFeeRebate.t.sol` adds real mutualized-share/revenue/withdrawal history validation. `NativeDepositorMatrix.t.sol` additionally votes through every received parameter grid on EXPOSED, DN and STABLE, rejects out-of-range choices and premature/replayed execution, verifies J19/J30, and completes new deposits, real trading fees and full exits after those decisions. These voters do not need governance membership; the DN repair trigger remains fixed at 1.40. A fork test requires AUDIT_FORK_RPC injected privately; LIQUIDHUB_FULL_TESTS=true makes missing RPC a failure instead of a skip. Keep RPC URLs out of reports and console output. This suite runs on a local fork. Arbitrum deployment, remote transport and economic calibration require separate checks.

## Isolated STABLE and sequential gas reception

The USDC/USDT0 Uniswap V3 Arbitrum market uses token0 USDC, token1 USDT0, six decimals each, fee 100 (0.01%). It is not the reversed 18/6 WETH layout. The STABLE voting domain is edge 200–500/50, cooldown 7200–28800/7200, learning 1000–2500/500 and skew 2000–4000/500; all four are separately received for that model.

`NativeStableFactory.t.sol` exercises public installation, keeper first mint, both deposit assets, partial/full exits, real LP fees/rebate/compound, token1-to-USDC conversion, depositor voting, canonical rebalance, depeg/stale-oracle recovery and bounded Safe closure. Its labelled Treasury-only conversion top-up is not historical LP revenue. `NativeFactoryGasQuote.t.sol` exports disposable test state for sequential quotes; the exporter gas is not deployment gas. Neither test broadcasts a transaction.

```sh
# Run from the private workspace; read-only archive RPCs are resolved locally.
node app/scripts/governance/test-stable-native.cjs --rpc-mode public --output /new/evidence/stable-native.json
# After freezing the actual historical candidate:
node app/scripts/governance/test-stable-native.cjs --rpc-mode public \
 --configuration /new/campaign/result.json --output /new/evidence/stable-selected-native.json
node app/pools/factory/ARB/scripts/validate-native-gas.js \
 --rpc-env app/pools/UNI-ARB-WETH-USDC/.env --output-dir /new/evidence/native-gas
```

The STABLE commands explicitly select the credential-free public reader: public dRPC for historical state and the official Arbitrum RPC for headers/logs, with caching and provider-specific batch/rate limits. They never fall back automatically to a paid account. The gas-validation command separately receives EXPOSED/DN/STABLE local-fork installation sequences (7/8/7 transactions) against the configured operational providers. A receipt with `stateOverlay` is explicitly test-only and cannot replace a live preflight. Factory tests and public keeper exports include the current catalogue `receiverAdmission` field before `state`, preventing a receipt from being decoded against an obsolete tuple layout.

## Pair-specific additional liquidity and admission ceiling

External Curve/Fluid pools, alternative V3 tiers, hedge bridges, Augustus and its allowed executors come from the reviewed `.env` of the chosen pair. The existing offline CLI accepts `--env /absolute/path/pool/.env` with both `encode-config` and `prepare-instance`; the latter also checks the chain against the received manifest. Only public routing fields and the initial `MAX_POOL_TVL_USD` are imported, never credentials. The complete configuration, including `liquidityRoutes` and `maxPoolTvlUsd`, is committed to the instance authorization. This tuple uses `LIQUIDHUB_NATIVE_V3_V3`; rebuild prepared dossiers made with the old tuple. Before publishing the validator, generate a leaf with `node contract_commands.js venue-leaf --file <configuration.json> --chain 42161` and review the printed pair and every Curve, Fluid, Augustus, executor and hedge-bridge address. In legacy founder-published models, a new external destination needs a new validator/model. A canonical governed validator also reads the exact append-only dependency descriptor admitted in GovernanceAdmissionRegistry. Changing an admitted feed, token, market or routing word needs a new descriptor vote and never rewrites an installed pool. The descriptor cannot widen its constitution-pinned custody venue, Aave provider/pool or external-spender policy: a new Curve/Fluid/Augustus/executor destination outside that received policy remains rejected even after a descriptor vote. An alternate canonical Uniswap V3 fee tier alone does not waive the primary-market capacity check. It does not require a different economic model for each pair.

The installer applies routes and the initial cap before sealing. The cap is enforced by the native Vault against oracle NAV plus pending deposits before transfer. The Safe can subsequently call `PauseController.setMaxPoolTvlUsd(uint64)` within 50,000–1,000,000,000 whole USD. This is an administrative bound, not a capacity claim: qualify each pair before choosing or raising its cap. Lowering it does not block existing pending refunds, exits or maintenance. Changing a `.env` after installation does not change the on-chain cap. The exporter records the cap observed at its pinned block; a later Safe change does not invalidate the receipt or keeper.

With additional routes and bounded external tranches explicitly configured, admission retains the primary market's external historical-liquidity, TVL, TWAP and oracle quality checks, without treating its single-tick amount as the total capacity of independent venues. With routes disabled the legacy primary-market amount limit remains. A route or quote alone never qualifies capacity for a new pair.

Velora builds dynamic paths for the actual pair and amount, only after direct routes have failed and under the existing on-chain guards. Each operator sets `POOL_VELORA_API_URL` as an explicit HTTPS API base in the local `.env` and controls `POOL_VELORA_REQUEST_INTERVAL_MS`. The public pool manifest cannot set this endpoint or any local RPC/key. HF repair remains independent of this service.

## Governance safeguards and permanent company integration

The founding company retains a permanent manual path for **new pools**, independent of catalogue admissions/votes. It authenticates the new source and connects Registry, exposure, depositor voting, Treasury and rebate before public mint, without rewriting existing pools, recipients or asset routes. New DEXs/chains require their technical integration and, for remote registration, an authenticated installation proof. The factory remains a separate public, voted route.

Public objective invalidation, collective scope cancellation without a company veto, security-only retirement, last-usable-path continuity, accepted and funded development, complete exposure aggregates, idempotent Treasury installation and exact signed-dossier binding are described in the [canonical governance guide](../../../docs/GOVERNANCE-PUBLIC-GUIDE.md#governance-safeguards-and-permanent-company-integration). The Safe’s quarantine is security-scoped; bounty/economic settings remain outside governance votes.

## Received DEX identity

`GovernanceTypes.ModelPublication` includes `protocolId` immediately after `chainId`. Read it from the deployed factory and validator; the initial native family returns `bytes32("UNISWAP_V3")` from both. This value is part of the publication fingerprint, and both getters must match it. Regenerate the publication file and use the current ABI; an earlier tuple or fingerprint cannot be reused. Preparation, calibration, discovery and exports verify the actual received family/version rather than trusting a cosmetic DEX label. Compatible V3 venues such as Sushi use their exact received factory/validator and resources. An unsupported interface is not interpreted as V3.

Catalogue retirement continuity is enforced separately for each chain/DEX/profile and configuration domain. The alternative must be admitted and usable. It must have a finalized installation when the retired model is governed, remote, or has itself served a pool. Before the first installation, only a locally founder-published model can use an uninstalled alternative with the same factory, validator and technical fingerprint. A replacement factory always needs a finalized alternative installation. This preserves a compatible model family, but does not prove liquidity or operational capacity for every individual token pair and fee tier. A replacement factory must preserve every affected profile on that DEX. Company manual installation is a separate permanent path and does not require a catalogue admission or governance vote.

## Protection of begun installations

CancelInstance accepts only an unstarted authorization that is already expired or objectively invalid; a later preference vote cannot cancel a usable approved instance. Model/factory retirement prevents new authorizations but preserves the exact previously approved installation until its original deadline. After the first verified local component, or the first successful remote dispatch before CREATE, that installation remains resumable despite political model/factory/receiver deprecation. The actual codehash, binding validators, emergency quarantine, collective protection and deadlines remain mandatory. A delayed remote receipt cannot restart the seven-day installation budget; its creation/activation proofs keep the approved receiver authority. Retirement reconciliation uses its existing separate transport rules.

[Collective protection](../../../docs/GOVERNANCE-PUBLIC-GUIDE.md#who-can-start-collective-model-protection) can start at most twice in any rolling 90 days per technical fingerprint across all aliases. Each ten-day hold requires a distinct verified incident, a fresh 24-hour majority with at least 100 eligible seats and a usable installed alternative. Holds cannot overlap or extend each other. Previously used evidence stays spent. The same category requires proven recovery of the same pool after the previous start, followed by different evidence observed after recovery.

The company’s permanent manual integration path, the last usable catalogue path per chain/DEX/profile, existing pool contracts and emergency Safe rights are unchanged. See [the governance interfaces](../../governance/ARB/README.md).

## Governed native publications and their limits

`CanonicalSuiteDeployer` permissionlessly creates the exact factory/validator constructor prefixes pinned at bootstrap, with visible constructor arguments. It creates its own fixed UniswapV3MarketRisk against the local registry, and binds each canonical validator to the admission registry once. The governed model check rejects substitute custody venues, risk contracts, Governor/Registry/Voting/Journal bindings, local company Safe or Treasury. These controls receive the existing native V3 family; they do not prove safe integration of an arbitrary future DEX. No new pool-linked library is introduced by this publication registry/deployer.

`dependencyDescriptor` exposes the complete canonical `LIQUIDHUB_ASSETS_V1` tuple: chain/profile, DEX factory, NFT manager/router/Treasury, both tokens, market, USD wrappers/ages/decimals, Aave receipt/debt identities, conversion paths and every external liquidity route. Governance admits the exact descriptor (action 16), not a candidate-provided boolean. Instance-time live oracle, market, Aave, economic and installation checks still apply. The Home importer independently decodes these fields instead of trusting file labels.

The local source integration test is `GovernedCatalogueNativeForkTest` in `test/GovernedCatalogueNative.t.sol`. With an operator-selected archive-capable read-only `AUDIT_FORK_RPC`, run `forge test --match-contract GovernedCatalogueNativeForkTest -vv`. It uses actual native constructors and ballots, an explicit pre-existing qualification-capital fixture, and time-travel oracle timestamps at frozen real prices. It does not broadcast on Arbitrum. `DeployCanonicalDeployer.s.sol` and `ConfigurePublicAdmissions.s.sol` are initial local constitution steps; the separately documented Source package and MPT collector implement the remote lane.

The same native governance test now completes actual LP deposits, collected fees, protected Treasury commission and full withdrawal after the adopted pool is installed. `GovernedSecondDexNativeForkTest` starts with the Uniswap venue, publishes the compatible Sushi V3 identities after sealing, and traverses the real review/ballot/installation/lifecycle path without another founder approval. It also withdraws and republishes draft pool versions before the final 48-hour discussion and ballot. External code identities, synthetic bootstrap qualification capital and refreshed historical oracle timestamps are explicit test fixtures, not evidence of future market conditions.

The company-approved native contract family fixes strategy code, custody, commissions and economic destinations. There is no external strategy program or program installation port. Asset and network votes cannot substitute a new DEX implementation. Internally approved additional DEX families are published only by the founding Safe.


## Public new-network and new-DEX preparation

Use the [multichain operations guide](../../../docs/GOVERNANCE-MULTICHAIN-OPERATIONS.md) with the exact initial genesis. The independent runtime/compiler references are in `scripts/fixtures/received-runtime-references.json`; `build-received-code-identity.cjs` accepts only compiler-derived immutable/link offsets that match the received runtime. `prepare-extension-genesis.cjs` binds constructor roles, the complete portable-library set and all three protected templates before governance is sealed. Candidate files cannot supply new masks or custody templates.

`prepare-remote-network.cjs --genesis genesis.json --network network-input.json --output source-package.json` emits ordered unsigned transactions, certificates and readable model dossiers. It installs no live contract. Existing-network/new-DEX preparation uses `--existing source-package.json --dex dex-input.json` instead of `--network`; it reuses the received coordinator, Safe, Treasury, Registry and journals.

The founding company internally validates and publishes each DEX contract family through its Safe. Member ballots cannot admit or replace DEX factories, validators, strategy programs or code versions. Members propose exact pools from active company-approved models, including on another supported EVM chain after its dependency, Safe, finality and transport checks. The company may add approved DEX families later without replacing governance.

Arbitrum mirrors are immutable metadata for actual Source factory/validator bindings. They are not local deployable factories. Public readers use the received `LIQUIDHUB_NATIVE_V3_FACTORY_V1` family version; an unknown family is read-only rather than executed using a V3 ABI. Source installation independently rechecks the protected templates, principal custody, exact voted commission (1,000–2,000 bps), local company Safe, rebate and funded bounty reserves. Safe quarantine is keyed by the actual DEX factory, profile and template, so a new protocol label cannot restart or bypass it.

The company retains its separate permanent manual integration lane, including new chains and DEXs, without these governance admissions or an instance vote. Both routes seal the individual rate within 1,000–2,000 bps. A covered member author receives 1% (100 bps) of gross LP fees collected at the current rate. See [the governance charter](https://liquidhub.org/governance/charter#pool-author-coverage) for how the Safe can adjust the author rate. The chain Treasury receives the remaining commission before funded, position-specific rebates. Company pools and collections during a coverage lapse allocate the author share to the Treasury. No additional pool-linked library is introduced for these extension ports.

### Treasury settlement on a new network

Specify `settlement.swapRouter` in the public network input. It belongs to this network's shared Treasury. Pools can use a different DEX for their liquidity. Older native-suite inputs with a single unambiguous router still work. When suites name different routers, an explicit Treasury router is required. To prepare a chain before adding a non-V3 LP family, set `dexes: []` and use `prepare-company-remote-family.cjs` to receive the company's approved family. Members then vote on individual pools.

When adding native-compatible suites to an existing network, `manifest.suites` retains the previously received DEX families and their profiles. Each package lists only the suite transactions and model candidates for its current operation. Repeating the same operation keeps a single inventory entry for each factory and validator pair.

The optional `settlement.conversionBackups` object contains the target `chainId`, the local `usdc` address and an `assets` array. Each entry gives a token address and either a USD feed address, a direct router with its fee in millionths, or both. The following is a template. Replace the identifiers with verified local addresses before preparing a package.

```json
{
  "chainId": 56,
  "usdc": "<local settlement USDC address>",
  "assets": [
    {"token": "<local wrapped native token>", "usdFeed": "<independent USD feed>", "router": "<qualified local backup router>", "fee": 500}
  ]
}
```

The tool checks chain and settlement identity and prepares only zero-value calls to the local Treasury. `treasuryBackupSafeTransactions` covers bootstrap assets once they are sealed. `treasuryBackupsAfterAssetSeal` lists other assets for later Safe review when their pools go live. Adding another DEX to an installed network does not replay bootstrap approvals. The initial [Arbitrum and Base presets](scripts/treasury-conversion-presets.json) apply only to their named assets. A new chain inherits none of their addresses. After sealing, the local Safe can replace a previously approved route or USD feed with 48 hours of public notice. Read the [Treasury rotation procedure](../../../docs/TREASURY.md#rotating-a-backup) for the target contract, arguments and rechecks.

The current Treasury executes a compatible swap interface. The read-only preflight verifies the native-token/USDC market identity and fee at one block. The fork initialization also checks liquidity, price and conversion capacity. A DEX with a different LP interface can use an independent qualified venue for settlement. If the chain has no such venue, qualify a local adapter implementing the execution and market-risk interfaces before admitting its first pool. The Governor and members stay on Arbitrum.

### Source package preflight and supported fee adapters

The first pool on a new chain needs three distinct, credential-free public HTTPS RPC endpoints. Set `GOVERNANCE_REMOTE_CONTEXTS_FILE` to the same chain-ID-indexed JSON file for preflight and indexing. Its entry includes `public: true`, `publicRpcUrls` and `explorerUrl`. The preflight checks the chain ID and block number on all three endpoints and records their count. The App reads the selected pool’s keeper bounties through this public tier. The separate fork and gas inspection endpoints are configured through `FACTORY_RPC_URLS`.

For a first pool on a new chain, set `GOVERNANCE_RPC_URL` to an Arbitrum read endpoint and `GOVERNANCE_MANIFEST` to the received governance manifest. The preflight checks the settlement USD wrapper against the policy registered by the Safe. During the existing handoff, the builder commits once to the complete initialization call. Any caller can then submit that exact call.

`prepare-remote-network.cjs --check-rpc` reports `ready-for-fork-preflight` after checking code and resumable jobs. A positive gas balance is not a funding quote. Run the full public check from this package before signing:

```sh
node scripts/preflight-remote-network.cjs public-network-package.json new-gas-preflight.json
```

Configure `FACTORY_RPC_URLS` privately with at least two independent endpoints. The command compares both at the same reference block, executes every remaining transaction in order on a disposable local fork, checks completion and budgets the real builder balance with a 30% margin. It has no signer and sends no upstream transaction. Ethereum uses execution fees, Arbitrum uses NodeInterface publication fees, and Base uses its canonical OP publication upper bound plus operator fee. Unsupported fee semantics fail explicitly and need a tested adapter; they never default to zero. Re-run after the package, executor or current gas conditions change.

Temporary Forge configurations use `--config-path` alone and retain absolute dependency remappings. The regression test compiles and runs a real remapped Solidity dependency with Forge.

## Persistent Safe protection against new deposits

Every launch pool (EXPOSED, DN and STABLE) and every official factory instance retains a chain-local, immutable Safe authority to call `PauseController.pauseInflows()` without a deadline or renewal requirement. It stops both incoming deposits and processing of queued deposits, including a first mint. `emergencyDepositsBlocked()` exposes this state; `EmergencyDepositBlockChanged` records each change. Only `unpauseInflows()` by that Safe lifts the block; a vote, activation or an installer cannot clear it. Repeating the block is harmless, and it remains callable regardless of other pause/lifecycle states.

This independent emergency path protects prospective depositors from an undetected bug, malicious intent or compromised governance. It adds no upgrade, principal-transfer or withdrawal-freeze authority. App investment listings and the sitemap omit a blocked pool using fresh contract reads independently of its database listing status. An unavailable configured controller also fails closed for investment discovery. Existing users retain direct position pages, pending-deposit refunds and withdrawal routes; contract/source/history transparency is preserved. An explicit read-only exit inventory is not a deposit permission.

Withdrawal pauses remain separate: at most **48 hours**, then at least **24 hours** of normal withdrawal availability before reuse; an early withdrawal resumption starts that recovery window. Expiry or resumption of withdrawals never clears the persistent deposit block. Normal accounting, cooldown, oracle and debt-settlement checks still apply. Public checkpoints, eligible rebalances, compounding and guarded hedge maintenance remain available under their existing rules. This reversible protection does not activate permanent exit-only mode or close the LP strategy.

`pauseInflowsFor(duration)` remains an optional **one-hour to seven-day** timed stop. It cannot downgrade a persistent block. `unpauseInflows()` cannot bypass an active withdrawal pause or permanent exit-only. Public unsigned calldata can be prepared with `cast calldata "pauseInflows()"` or `cast calldata "unpauseInflows()"`, targeting the pool's published PauseController. Signing remains with the Safe.

## Pool discovery and display after activation

A vote alone is not a published pool. After confirmed activation, the receiving indexer reconstructs the exact instance from its Factory, Catalogue and Registry, writes its public/private configuration projections and provisions the existing PostgreSQL pool schema and metadata. These received configurations drive the App directories without adding a hardcoded pool to each page.

- **Branding:** existing local token, DEX and network images are preserved. Missing images can receive local PNG badges with initials; there is no automatic download of untrusted URLs or candidate SVGs. Reconciliation retries failed image creation and also handles reconstructed publications. Full pair, DEX and blockchain names remain readable independently of image availability. The company can replace these fallback assets in its normal frontend asset release.
- **Pool listing and detail:** the new pair/profile and its received blockchain appear through the normal public inventory; deposit/withdrawal configuration and sitemap use the same identity. Existing stop, visibility and on-chain emergency-deposit safeguards still apply.
- **Contracts:** App and admin inventories enumerate the received model's contracts, linked libraries, oracle wrappers and read-only installer slot, with source and blockchain-explorer links. Failed publication/runtime checks withhold unverified addresses. An invented source folder for each generated instance is never required.
- **Configured pool commission rates:** App Commissions reads the received normal protocol commission and pair/profile/DEX/network configuration. A new instance needs no separate frontend commission entry.
- **Strategy simulator:** Choose your pool discovers published instances and loads their received configuration/current confirmed settings, with the existing explicitly labelled manual fallback. It does not require a governance seat.
- **Governance and pool votes:** Home/App pool choices come from the live received Registry and catalogue pages, not only the initial deployment presets. New EXPOSED, DN and STABLE instances acquire readable options; the canonical pool ID distinguishes instances with the same pair/profile. Unknown/unavailable token symbols fall back to shortened addresses without granting authority or hiding a valid voting target.

Discovery is a read-only projection, not a contract permission. Normal page reload/refresh and the existing read caches apply; no operator must manually add each new pool to these tables or selectors. The Safe's persistent deposit block removes an investment offer while preserving existing holders' exit paths and contract transparency.

## Initial founder factory authorization

Below 100 live mandates, the founder’s voting wallet can authorize an exact factory pool and its bound chain prerequisites without sponsorship or a challenge ballot. Public discussion, the voting period, the execution delay, objective invalidation and all Safe dependency checks remain available. Subsequent factory pools can reuse approved dependencies. Each execution checks current oracle data again.

Both electorates use the same public pre-project, prerequisite validation and installation. Use `prepare-network-pool-plan --file network-pool-plan.json` for the first pool on a new chain. Supply the source model ID, chain ID, registered network identifier, economic hash, destination template root (`targetTemplateRoot`), destination factory, validator and settlement token, and the receiver, verifier and network-policy candidate IDs. The V2 first-pool plan commits to the destination, the configuration-derived economics and the predicted installation. For a receiver or network policy, publish its verified destination family before submitting the prerequisite. The destination checks the template for the received DEX family and pool profile. Native and portable genesis templates can link to different library addresses. Use a zero hash for either optional candidate when it is unnecessary. The resulting model ID commits to the plan. Publish its configuration and the pool settings, then submit the exact pool request with each prerequisite. An existing approved model uses its own dependency descriptor. The Safe can register the wrapped native asset and its exact USD oracle once per chain using `catalogue/register-chain-native-oracle`; a member can reuse approved resources without a Safe signature on the pool dossier.

For a new chain Treasury, export the wrapped-native conversion tranche in smallest token units (`settlement.nativeConversionMaxInput`) and the settlement USD oracle (`settlement.settlementUsdFeed`). The chain package exposes the resulting wrappers, route and thresholds. Bootstrap tests the small conversion and the full tranche against available market liquidity before sealing the policy. Later pools reuse the installed route and oracle protections. Each source qualifies its own conversion tranche.

Installation rechecks local and Arbitrum model holds before remote activation. Treasury conversion policies are written as part of successful installation. Each eligible fee source must have an executable conversion route. When several vaults share a market, capacity checks value their exposure with the same fresh prices, including the debt of a DN position.

With fewer than 100 live mandates, the permanent founder voting wallet alone may approve an exact factory instance and its pool-bound new-chain prerequisites. This is explicitly labelled a founder authorization, not a collective vote. It lets the protocol exercise the entire factory route on the real network because the company already has an independent manual installation lane. It does not prove the later 100-member double-majority ballot. The public 48-hour to seven-day discussion, seven-day ballot, 48-hour execution delay, published dossier and all model, Safe, external-address, Treasury, 10% commission and bounty checks still apply. On this route the founder may also move between different pools without waiting 30 days. There is no pool-count ceiling. The mandate closes at 100 and reopens after confirmed departures bring the live count below 100. A previously expired ballot never revives. Unexecuted founder decisions return to the collective route; executed authorizations and installed pools remain permanent. The company manual lane and Safe emergency powers remain unchanged.

The exact pool request is supplied with each founder chain-prerequisite proposal. The on-chain candidate must target the same chain, and the committed instance request cannot be changed under the same instance ID. Use `proposeFounderFactoryPrerequisite(action, candidateId, dossierHash, request)` for the bounded chain actions; `propose(AuthorizeInstance, request, dossierHash)` recognizes the founder phase automatically. After the phase closes, use the ordinary collective path. A public keeper may advance and execute eligible decisions but cannot cast the founder vote.

### Timing for an exact collective pool dossier

One active proposal per seat. Once that seat’s last decision is executed, a different required step can follow immediately for the same model and published configuration. This covers delegated dependency approval when enabled, the four chain prerequisites and final pool authorisation. The complete request remains fixed from the first step that supplies it, including across address approval. A changed request, repeated action, tie or unexecuted vote cannot unlock a shortcut. Final authorisation ends the sequence. Different projects and tied repeats keep 30 days between openings. Discussion, evidence, voting, notice periods and Safe requirements still apply to each step.

## Permanent external dependency approvals


### Optional collective approval of external addresses

The Arbitrum founding Safe alone enables delegation. In **Governance → Safe actions**, use **Enable or disable collective external address approvals** if seats 1 through 100 are all eligible. Otherwise choose **Enable collective address approvals with 100 eligible seats** and supply any 100 distinct, currently eligible seat IDs in ascending order. Both methods enable the same switch. The contract checks those 100 seats at execution. Calling `setDependencyVoting(false)` disables delegation immediately, regardless of membership. Delegation starts off, covers all chains and roles together, and preserves direct Safe approvals.

1. Publish the exact settings for a pool on an active company-approved model. In **New proposal**, choose **Approve external addresses in a pool dossier**, import the dossier and read its external addresses.
2. Review the blockchain, roles, subjects, related addresses and binding contexts. The ballot commits to the model, configuration, complete ordered list and delegation period. The normal sensitive ballot requires 100 eligible members, seven days of voting, a 60% seat quorum and the sensitive financial quorum recorded for that snapshot (initially 40%), a majority in both counts and a 48-hour execution delay. The founder-only factory ballot cannot register addresses.

For a member pool, **New proposal → Let another member present this address proposal** authorizes one presenter for the exact text, model, configuration, external address list and delegation period. Direct submission by the beneficiary counts as consent. The beneficiary can withdraw unused consent. After a voting wallet rotation, both the named beneficiary and the current seat wallet must agree. If the original key is lost, a new dossier can name the recovered wallet as beneficiary. An unchanged tied ballot carries the original recusal into its next round.

3. Execute the adopted address vote, then follow the separate pool authorization process. Previously registered, available entries can be reused. The Safe alone can suspend or restore a dependency.
4. Switching delegation off permanently invalidates all unexecuted address decisions from that period. Re-enabling starts a fresh period. Executed approvals and installed pools keep their existing status. Company-approved DEX code, chain trust anchors, Treasury permissions and emergency powers keep their existing controls.


At launch the founding Safe approves each new external dependency once, for its exact blockchain and role. `PoolExternalAddressReview.approveDependencies(modelId, configurationHash)` derives entries from a company-published validator and a publicly stored configuration. It adds only missing entries. There is no revocation or reassignment. The historical `approveExternalAddresses` selector performs the same reusable approval; its instance ID is not the approval scope. The historical revocation selector always reverts.

Known tokens and their approved USD oracle relationships can be combined into a new pair without another Safe signature per instance. A token approval does not authorize it as an oracle, router or executor. Oracle entries bind the token, wrapper, maximum age and decimals. Aave entries bind their market, underlying token and collateral/debt role. STABLE classification requires its own pair entry. Canonical V3 markets and conversion hops are derived from the model's pinned DEX factory; every intermediate token must also be approved. Curve/Fluid market approvals bind the pair. Augustus and its executors have separate roles; reusing an executor with another Augustus requires a new approval. Unknown future venue data retains an exact, protocol-scoped approval rather than being decoded as V3.

The Safe can also populate this registry before any member request or pool configuration exists. Governance → Safe actions → External dependency registry in the admin dashboard shows the registry address, function, ABI and argument explanations. All four transactions target `PoolExternalAddressReview` on Arbitrum; their `chainId` argument identifies the blockchain where the external service exists.

| Unsigned CLI command | Safe function | Arguments |
| --- | --- | --- |
| `catalogue/approve-token` | `approveToken(uint256,address)` | chain ID, ERC-20 token |
| `catalogue/approve-usd-oracle` | `approveUsdOracle(uint256,address,address,uint32,uint8)` | chain ID, registered token, USD wrapper, maximum age in seconds, token decimals |
| `catalogue/approve-velora` | `approveVelora(uint256,address)` | chain ID, Augustus |
| `catalogue/approve-velora-executor` | `approveVeloraExecutor(uint256,address,address)` | chain ID, registered Augustus, executor |

Register the token before its oracle relationship and Augustus before its executor. Oracle age is bounded to 3,600–172,800 seconds; token decimals to 0–18. An executor approval is specific to its Augustus. Verify external identities on their own chain before signing: the registry records the Safe's validation, not an automatic guarantee of official authenticity. Calls are idempotent and do not grant model publication, pool installation or governance rights. Additional roles such as a STABLE pair, Aave receipts or a Curve/Fluid market retain their exact dossier-based approval when new. The App and admin Contracts directories list this registry, its public source, and its explorer address once deployed.

Run `catalogue/dependency-status --args '["<MODEL_ID>","<CONFIGURATION_HASH>"]'` to inspect the list. The admin proposal detail displays approved and missing entries, with a button to prepare the one-time Safe transaction through `catalogue/approve-dependencies`. If every entry is known, public ballot opening and the exact governance authorization need no Safe signature. New dependencies wait for approval before ballot opening and authorization. Repeat the first approval for initial familiar assets once when the factory catalogue is prepared; a prior manual pool alone does not silently populate this registry.

For native governed V3 instances, these role-bound entries replace the fixed oracle, stable-pair and optional-venue roots as the extensible approval source. Historical Merkle proofs remain ABI metadata and still apply to validators used without a governance dependency registry. A preparation-only `validateProposalConfiguration` read allows the public dossier to be prepared before new entries are approved; `validateConfiguration` remains mandatory at real installation. Each changed exact asset descriptor still follows its separate public governance admission when required.

On an admitted remote chain, the finalized Arbitrum installation command carries the exact already-approved dependency descriptor. The immutable Source coordinator/book accepts it only through its authenticated state-proof path; it cannot approve arbitrary tokens or services from an unauthenticated command. No extra pool-by-pool Safe signature is introduced on the Source chain. Network, DEX-family and finality setup keep their separate company responsibilities.

Permanent approval never waives live prices, sequencer, token identities, Aave reserves and debt, liquidity, route execution checks, protected commissions, rebates, bounties or Treasury bindings. The Safe can still block all pool inflows indefinitely and hide its investment offer if a dependency becomes unsafe; withdrawals retain their distinct time-limited rules. Approval is an address/role decision, not a guarantee that an external service cannot fail. New DEX code publication remains company-only, and the independent manual pool integration lane remains available.

Build preparation: apply the [pinned compiler compatibility overlay](../../../docs/LIBRARY-DEPLOYMENT.md#warning-free-pinned-dependency-preparation) to the installed dependencies before compiling. Compiler warnings are fatal, including in vendored sources.

## Checking a factory dossier and its destination

The validator exposes `dossierConfigurationValid(bytes,uint8)` and `configurationSummary(bytes)`. The catalogue checks the immutable pool, strategy and voting settings. For a local pool it calls the installation validator again before consuming the instance authorization. A later attempt can retry an adopted decision after a temporary market or oracle read failure. The factory exposes `previewInstallationHash(bytes32,address,bytes32,uint8,bytes)` for the instance, validator, template root, profile and exact configuration. The preview uses the destination chain and factory and the component addresses expected at installation. Check both views before submitting an instance or its asset prerequisite. Both electorates use the same checks.

On a remote chain the installation book tracks the shared external dependencies and each model’s status separately. Refresh the proofs for the model in the dossier. Before registry activation the local coordinator also verifies the vault’s 1,000 bps commission, 200 bps rebate, local Safe, sealed Treasury and revenue sources independently of the DEX validator.

For a family with a custom installer, the published port returns the installer and the named pause controller, vault, range manager, hedge, engine, bot module and rebate addresses through `predictInstallation`. The hedge applies to DN. Include `installerPort` and its pinned `installerPortCodeHash` in the received model. Specify a zero port for a native layout on a non-Uniswap remote family. Use a fixed Arbitrum block to capture the layout before preparing the instance offline.

```sh
node contract_commands.js capture-installation-layout \
  --file pool-config.json --model model.json --manifest destination-manifest.json \
  --catalogue "$ARBITRUM_CATALOGUE" --block "$ARBITRUM_BLOCK" --output layout.json
node contract_commands.js prepare-instance \
  --file pool-config.json --model model.json --manifest destination-manifest.json \
  --template received-template.json --layout layout.json --output instance-request.json
```

Set `GOVERNANCE_RPC_URL` to an Arbitrum read endpoint for the capture. The destination manifest identifies the chain, factory and validator of the proposed pool. Keep the capture with the dossier so other members can verify the block, roles and commitment.

For the first pool on a new chain, capture the network plan at an identified Arbitrum block and retain it as `layout-initial.json`. The preparer checks the source model, the registered chain Safe and the company-published port. Once the mirror has been admitted, run the capture again at a later block with `--prior-layout layout-initial.json` and a new output file. Verify that the installer, component addresses and installation commitment match the dossier before submitting the final instance authorization.

### Native V3 dossier receipts

For the first finality vote, the dossier identifies the intended network and the components derived from their construction data. Anyone can submit the genesis proof of the three ordered template roots from `templateReception`. The roots correspond to EXPOSED, DN and STABLE. After the remote state is finalized, the collector checks the actual component identities. It associates the original certificate reference with the verified network.

1. Prepare the destination package. Submit `modelCandidates[].nativeDossier.transaction` on the destination chain. Its validator records a V2 receipt for the exact configuration and profile. It checks the DEX factory and pool, pair, fee tier, tick spacing, token decimals and the factories used by the position manager and router. DN also verifies the Aave market and the underlying assets of its collateral and debt tokens. This call is open to any wallet.
2. After that transaction is covered by an irrevocable destination root, run the Arbitrum collector again. Submit the ready proof from `models[].nativeDossier`. The receiver and resource prerequisites, followed by the instance authorization, can use the same receipt. Current market conditions are checked again during installation.
3. For another instance under an existing model, include its `prepare-instance` output in the `dossiers` array of an options file. Run `prepare-network-admission.cjs` with `--options options.json` and use the matching entry in `models[].additionalDossiers[]`. The new configuration receives its own check. Changing the pool configuration or profile requires a matching receipt.

The preparers return target addresses and transaction data. The proposer or a public keeper can submit them in either electoral mode.

## Pool RPC coverage

The founding company supplies the RPCs for pools it creates, manually or through the factory. For a member pool, the member arranges the six endpoints for its specific instance on both existing and new networks. This enables members to operate a network and serve their depositors without waiting for the founding company to open provider accounts.

| Pool configuration | Used for | Qualification |
| --- | --- | --- |
| `RPC_URL_PUBLIC`, `RPC_BACKUP_1_PUBLIC`, `RPC_BACKUP_2_PUBLIC` | Routine position, fee and hedge displays on the User and Admin dashboards | Three credential-free HTTPS endpoints on distinct hosts must agree on chain ID, a common block and a token balance. |
| `RPC_URL`, `RPC_BACKUP_1`, `RPC_BACKUP_2` | Critical checks and exact withdrawal simulations for this pool | Three independent providers must agree with the public reference and serve contract code, logs, native balances, nonces, gas estimates and gas prices. At least two must return the expected `callTracer` output. |

“Premium” designates the operational capabilities in the second row. Free and self-hosted nodes qualify if they pass the same checks. A paid endpoint with a required method disabled can fail qualification.

1. Prepare `public-rpcs.json` as a JSON array with the three public HTTPS URLs in preferred order. Keep the three operational URLs private, even if they work without an API key.
2. On each host serving positions, mount a protected JSON profile in the absolute directory `LIQUIDHUB_POOL_RPC_DIR` (default `/etc/liquidhub/pool-rpc`). Use an operator-owned directory and file mode `0600` or `0640`. Store the numeric `chainId`, the full lowercase `instanceId` and the six configuration keys above. Name it `<chainId>-<instanceId>.json` for one member pool, and require its public URLs in the order signed by the member. A missing, unreadable or mismatched profile disables critical reads for that pool. Its three voted public endpoints continue to serve routine reads. Use `<chainId>.json` with JSON `instanceId: null` for company coverage. Founder-created factory pools use the company chain profile. Manually deployed pools use their configured pool environment. Keep these profiles outside the repo.
3. For an additional service or self-hosted node, the host operator can set `LIQUIDHUB_RPC_PROVIDER_HOSTS` to a JSON map of exact public DNS hostnames to operator identifiers. Give every hostname run by the same operator the same identifier. A public dossier cannot change this trust configuration.
4. After calibration, run the command below from `pools/factory/ARB`. Each frontend operator can repeat it using its own secret mount. The public report binds the configuration, factory, blockchain, reference block, three public URLs and the number of successful private checks. The funded member keeper signs the prepared call on the target chain. Rerun qualification when endpoints change. Installation preflight repeats the checks using `--public-rpcs` at its own reference block.

```sh
node scripts/qualify-pool-rpcs.cjs campaign/proposal.json public-rpcs.json rpc-report.json qualified-proposal.json
```

Upload `qualified-proposal.json` for the member proposal. Give the profile privately to each operator serving positions. Publishing the dossier does not distribute credentials. The keeper publishes the credential-free report bytes with the attestation. The destination factory hashes those bytes and records the first publication block. The indexer reads the report from that block and verifies its hash and pool identity against the vote. The browser receives the three public URLs only. Sensitive queries and transaction confirmation use the selected pool’s private endpoints on the server. Two private sources must agree. Each operator can independently verify capabilities off-chain. The qualified request carries the report fingerprint in `request.rpcReportDigest`. Use that file for the proposal, its exact chain prerequisites, remote proofs and installation preflight. The keeper can renew coverage after the ballot by running the same command with `qualified-proposal.json` as input and a new output filename. Sign the resulting keeper call after the six live checks pass. The original signed report remains identifiable across renewals. A fresh attestation for a different report cannot open the ballot or activate the pool.

## Pool authors and keeper coverage

An external governance member whose pool passes its ballot and is activated can earn **1% of the gross LP trading fees actually collected across the entire Liquid Hub position in that pool** at the current rate while maintaining dedicated keeper coverage. The volume of fees generated by all its depositors determines the amount. The pool vote fixes the protocol commission at installation (10–20%). This commission funds the author share. Read `AUTHOR_BPS()` on the pool’s GovernanceFeeRebate contract to verify its configured rate. Rebuild any model or unsigned dossier prepared with economics V3 before opening its ballot. The author share grants no withdrawal access to the vault or Treasury.

**Illustrative annual example.** Assume the Liquid Hub pool averages $1,000,000 in TVL over one year, collects gross LP trading fees equal to 20% of that average, and its dedicated keeper maintains coverage at every collection.

| Annual calculation | Amount |
| --- | ---: |
| Gross trading fees collected across the pool, $1,000,000 × 20% | $200,000 |
| Total protocol commission, $200,000 × 10% | $20,000 |
| Author credit within that commission, $200,000 × 1% | **$2,000** |
| Chain Treasury before individual rebates, $20,000 − $2,000 | $18,000 |
| Fees retained for LPs before individual rebates, $200,000 − $20,000 | $180,000 |

The 20% is an example assumption. Actual credits depend on the fees collected in each pool token and on coverage at each collection. The following examples show how a member’s personal rebate or a keeper outage changes the distribution.

| When the pool collects $10,000 in LP trading fees | Author credit | Treasury after personal rebates | LP fees after protocol commission, before personal rebates |
| --- | ---: | ---: | ---: |
| Keeper covered, no eligible personal rebates | $100 | $900 | $9,000 |
| Keeper covered, $2,500 of the fees qualify for the two-point personal rebate | $100 | $850 ($50 reserved for those members) | $9,000 |
| Keeper overdue, no eligible personal rebates | $0 | $1,000 | $9,000 |

These are dollar equivalents for illustration. The contract calculates each token separately and rounds down to that token’s smallest unit. Principal, fees earned by other positions in the underlying DEX market, Aave interest and keeper bounties are outside the calculation. A company pool, including one proposed by the founder through the factory, pays the full protocol commission to its chain Treasury after eligible personal rebates. [Governance charter, Safe adjustment and keeper coverage](https://liquidhub.org/governance/charter#pool-author-coverage) · [Fee accounting and claims](../../governance/ARB/src/GovernanceFeeRebate.sol)

### From a member proposal to an active pool

1. **Select the received model on the target chain.** Record the chain ID, approved DEX family and model ID, EXPOSED/DN/STABLE profile, unordered token pair, market and fee tier. The same chain, DEX, unordered pair and profile cannot be copied by changing the fee tier, reversing the pair or hiding the existing listing. Check the published registry first. A new DEX family needs company implementation and Safe publication. The network, Safe, finality and dependency checks for a new chain are described in the [multichain guide](../../../docs/GOVERNANCE-MULTICHAIN-OPERATIONS.md).
2. **Prepare the exact dossier and the operator together.** Name the proposing wallet as beneficiary, designate a funded keeper on that network and set its native gas budget before freezing the configuration. Use the [full calibration workflow](../../../calibration/README.md) for the market history, held-out validation, forks, stress and measured costs. Include the settings, external addresses and evidence. The output is a portal-ready `proposal.json` and a separate evidence archive `delivery-NNN/dossier.tar.gz`. Publish the archive and checksum at a durable public URL. Keep the operator’s credentials private.
3. **Publish and open discussion.** In [Public actions](https://liquidhub.org/governance/actions), import the prepared pool in Pool installations and publish its settings. In [New proposal](https://liquidhub.org/governance/propose), select **New pool authorization**, import `qualified-proposal.json`, add the rationale and evidence link and sign with the member’s wallet. Other members can inspect every address, setting and reply. Already approved dependencies are reusable. Register each new address for its exact chain and role before opening, through the Safe or an enabled sensitive address ballot. Obtain the keeper proof below in time for the opening checks.
4. **Observe the ballot schedule.** Allow at least 48 hours for discussion. The opening checks must finish strictly before day seven. A proposal checked in time can wait for a ballot slot, with a fresh check when it opens. To change frozen terms before opening, withdraw and publish a linked new version with a fresh review window. No second supporter is required. The ballot lasts seven days. On a member’s own collective pool ballot, their seat and capital are excluded and they incur no missed vote. Collective adoption requires the 60% seat quorum and the sensitive financial quorum frozen for that ballot (40% initially, adjustable from 33% to 50% by the Arbitrum Safe with seven days of public notice for new snapshots) and a majority in each count. A tied pool authorization allows one repeat vote on the exact dossier. It must open from day 30 and before day 37 after the first opening. A second tie, withdrawal of the queued repeat or failure to reopen in time releases the market. The separate [initial founder authorization](#initial-founder-factory-authorization) creates company pools.
5. **Execute and install.** After adoption, wait for the 48-hour execution notice and execute the exact authorization. Renewal of the keeper’s attestation for the unchanged configuration needs only the keeper’s signature. The opening proof will have expired by activation. Refresh it close to installation and keep sufficient native gas in the keeper wallet. Run the [installation preflight and staged commands](#install-an-authorized-instance) for the actual executor. The [binding decision deadlines](../../../docs/GOVERNANCE-PUBLIC-GUIDE.md#binding-decision-deadlines) apply equally to the founder and the collective. Each prerequisite has its own clock. Address approval expires after 14 days from its ETA. Execute the pool authorization and start within the same 30 days from its ETA. Use `PoolCatalogue.instanceDeadline(instanceId)` for the exact cutoff. The first local creation starts a seven-day completion budget. Holds pause only the time they overlap an open start or local completion budget, at most 20 days in total without double counting. Expired budgets stay closed. For an independently proved remote pool, finish strictly before both the first destination reservation plus seven days and the original ETA plus 57 days. Holds never extend those seven days. Use the [remote receipt rules](../../../docs/GOVERNANCE-MULTICHAIN-OPERATIONS.md) on another chain.
6. **Activate, export and run.** Finalization checks the keeper’s proof and balance and connects the registry, exposure journal, local voting, rebate contract and Treasury. Coverage starts at activation. Export the confirmed public pool descriptor, authenticate it and start the dedicated keeper as described below. It may process the first eligible deposit and first mint through the normal public guards.

### Prepare and inspect the keeper commitment

In the file named by the calibration input’s `configuration` field, set the three `authorTerms` fields and a zero `botOperator` before `init` and freezing. The following example creates a member copy of an existing prepared base configuration. Set the three shell variables to the real public addresses and a positive decimal amount in **native base units**. Point `inputs.json` at the resulting file.

```sh
jq --arg beneficiary "$AUTHOR_ADDRESS" --arg keeper "$KEEPER_ADDRESS" \
   --arg budget "$KEEPER_BUDGET_WEI" \
   '.botOperator = "0x0000000000000000000000000000000000000000"
    | .authorTerms = {beneficiary: $beneficiary, keeper: $keeper, nativeGasBudget: $budget}' \
   base-config.json > member-config.json
```

The beneficiary must be the proposing member. The keeper may be a separate operator and needs no governance seat. The full calibration checks a budget of at least 130% of the largest measured total native cost of first mint or rebalance, including rollup charges where applicable. DN also includes ordinary hedge adjustment and urgent HF repair. If the evidence shows the budget is too low, update the input and freeze a new campaign. At attestation the factory also requires a budget of at least `1,000,000 × block.basefee` and a keeper balance covering the declared amount. Fund the keeper for its own transaction fees as well. Company proposals omit `authorTerms`.

After qualifying the RPCs, inspect the prepared unsigned call with the following command. Match the chain ID and factory address against the published target-chain manifest and the `from` address against the funded keeper. The keeper signs that call on the **target chain**. The data encode `attestKeeper(configuration, publicReport, traceSources)` where `publicReport` is the UTF-8 JSON from qualification. Its Keccak-256 hash must equal the signed `rpcReportDigest`. An unsigned preview or simulation does not record the observation.

```sh
jq -e '.keeperAttestation | select(.chainId and .from and .to and .data) | {chainId, from, to, data, value}' rpc-report.json
```

To verify the observation using the factory CLI, set `PROPOSAL` to the qualified proposal and `TARGET_MANIFEST` to the target manifest, both using absolute paths, set `TARGET_RPC_URL` to the pool chain, then run from `pools/factory/ARB`:

```sh
node contract_commands.js keeper/observation --manifest "$TARGET_MANIFEST" \
  --rpc "$TARGET_RPC_URL" --args "$(jq -c '[.request.configurationHash, .authorTerms.keeper, .request.rpcReportDigest]' "$PROPOSAL")"
```

The returned Unix timestamp must be positive and **less than 72 hours old** at opening and at final installation. At exactly 72 hours the proof is stale. A remote opening also requires the [finalized proof relay](#relay-a-member-keeper-proof-from-another-chain). Renew by running the six checks on the qualified proposal and signing the resulting call. Changing the keeper or beneficiary in a pre-vote dossier changes the configuration and requires a new version. The [factory](src/ApprovedPoolFactory.sol) and [opening checks](../../governance/ARB/src/PoolExternalAddressReview.sol) enforce these conditions.

### Run the dedicated pool keeper

Choose the operator matching the installed suite: [EXPOSED](../../UNI-ARB-WETH-USDC/keeper-bot/README.md), [DN](../../UNI-ARB-WETH-USDC-DN/keeper-bot/README.md) or [STABLE](../../UNI-ARB-USDC-USDT0/keeper-bot/README.md). The folder names identify reference implementations. The confirmed manifest selects the actual pool on its chain. The governance keeper advances ballots and installation jobs. The **pool keeper** signs maintenance and service confirmations for the author.

For the received native V3 family, generate `public-pool.json` after activation with the [public keeper export](#public-keeper-export-and-publication), on the chain holding the confirmed catalogue and pool. A different installed family uses its published compatible exporter and runner. Retain the immutable manifest and verify the active instance, vault, chain and registry against the deployment receipts.

From the chosen profile’s `keeper-bot` directory in the operator’s private checkout:

```sh
node runtime-security.cjs
npm ci
(umask 077; test -e .env || cp ../.env.example .env)
```

Set `CHAINID` for the target chain and configure all six endpoints as described under [Pool RPC coverage](#pool-rpc-coverage). Set `KEEPER_TRUSTED_REGISTRY_ADDRESS` independently from the verified chain registry. Use a funded signer matching `authorKeeper()`, a private `KEEPER_PRIVATE_KEY`, a suitable `KEEPER_MAX_GAS_PRICE_GWEI` and a persistent `KEEPER_STATE_DIR`. Keep the private operator configuration out of the dossier and repository. Use one signer journal and lock per signer/chain across all processes using that key. The installed module’s `BOT_ADDRESS` identifies the company fallback signer.

```sh
node src/keeper.js --pool-manifest "$POOL_MANIFEST" --check-only
node src/keeper.js --pool-manifest "$POOL_MANIFEST"
```

Set `POOL_MANIFEST` to the absolute path to the confirmed descriptor first. The first command verifies the installation without signing. Run the second as a long-lived service. To supervise it with PM2, use the following **instead of** launching that second command in another terminal. Give each instance its own service name.

```sh
pm2 start src/keeper.js --name "$KEEPER_SERVICE" -- --pool-manifest "$POOL_MANIFEST"
pm2 logs "$KEEPER_SERVICE" --lines 50
```

### Check coverage, recover and claim

| Time since the last accepted proof | Recipient of the author share on each actual collection | Operator action |
| --- | --- | --- |
| Activation to under 24 hours | Author | Confirm that the vault’s `feeRebate()` returns the expected escrow. Read `poolAuthor()`, `authorKeeper()`, `lastKeeperProof()` and `authorCovered()` there. |
| 24 hours to under 72 hours | Author, including at the second daily check | While covered, completed eligible work by the registered keeper renews the proof. When no work has renewed it, the running keeper submits `confirmKeeper()` at its own expense. Check gas, RPC health and the confirmed receipt if the proof is overdue. |
| Exactly 72 hours or later | Chain Treasury, including if no company bot has taken over | No boundary transaction is needed. Restore the registered signer, funding and RPCs. During an outage, other keepers can perform maintenance and earn ordinary action bounties. |
| Successful recovery | Author on subsequent collections | The returning keeper calls `confirmKeeper()`. The escrow first collects outstanding LP fees under Treasury coverage. A failed collection leaves the previous proof and Treasury attribution in place. |

The shipped keeper defaults to a one-minute work cycle and checks the need for a coverage transaction at most once every five minutes. A proof is due at 24 hours from the last accepted one. Only the registered keeper can send its confirmation. Confirmations earn no bounty. A company runner, where available, leaves the ordinary 60-second window to public keepers and cannot renew the author’s clock. For the first approved pool on a new network the company targets about a week on average to commission a compatible runner. The attribution rule applies independently.

Read the deployed escrow from the pool vault. These Foundry commands read the current proof and both credit balances. The last command only encodes a claim. To release the credit, submit that calldata to the verified escrow on the pool’s chain, with one of the pool’s two fee token addresses.

```sh
ESCROW=$(cast call "$VAULT" 'feeRebate()(address)' --rpc-url "$TARGET_RPC_URL")
cast call "$ESCROW" 'authorKeeper()(address)' --rpc-url "$TARGET_RPC_URL"
cast call "$ESCROW" 'lastKeeperProof()(uint64)' --rpc-url "$TARGET_RPC_URL"
cast call "$ESCROW" 'authorCovered()(bool)' --rpc-url "$TARGET_RPC_URL"
cast call "$ESCROW" 'authorCredit0()(uint256)' --rpc-url "$TARGET_RPC_URL"
cast call "$ESCROW" 'authorCredit1()(uint256)' --rpc-url "$TARGET_RPC_URL"
cast calldata 'claimAuthor(address)' "$FEE_TOKEN"
```

The author can nominate a replacement signer with `nominateAuthorKeeper(address)`. The nominee accepts with `acceptAuthorKeeper()`. An overdue pool settles the same outstanding fees before that acceptance restores coverage. The beneficiary stays fixed. Read `authorCredit0()` and `authorCredit1()` for claimable balances and `authorPaid0()` and `authorPaid1()` for cumulative payouts. Anyone may call `claimAuthor(token)` for one fee token at a time. It always pays the recorded author. In the App dashboard, **Read my author credits** includes retired pools on the selected chain. Leaving governance or an outage does not forfeit earned credits. [Keeper confirmation code](../../UNI-ARB-WETH-USDC/keeper-bot/src/utils/author-coverage.js) · [Fee accounting contract](../../governance/ARB/src/GovernanceFeeRebate.sol)

### Relay a member keeper proof from another chain

After the keeper has attested on the destination chain, use a finalized target block that the Arbitrum verifier recognizes. In `governance/keeper-bot`, set `GOVERNANCE_RPC_URL` to an Arbitrum read endpoint and `TARGET_RPC_URL` to a target-chain endpoint with historical `eth_getProof`. Prepare the public job with:

```sh
node scripts/prepare-author-keeper-proof.cjs arbitrum-manifest.json qualified-proposal.json "$FINALIZED_TARGET_BLOCK_HASH" > keeper-proof.json
node contract_commands.js pool/prove-remote-keeper --manifest arbitrum-manifest.json --prepared keeper-proof.json --simulate
```

The evidence binds the funded keeper to the exact configuration and proves that the target registry had no installed pool with the same chain, DEX, token pair and profile at that block. The Arbitrum contract verifies both accounts and storage proofs. A public keeper can process the prepared job and skips an observation it already relayed. Registration checks the identity again at installation, including when a company pool was added manually after the observation.

### Commissioning the company fallback

A local company Safe can nominate an existing runner once per compatible validator. In the factory CLI, prepare `nominate-company-runner` with the company operator address. The nominated wallet calls `accept-company-runner` on the same validator. Read `companyRunner()` to confirm. The operator then becomes the initial internal signer on future member installations. A member dossier always supplies a zero `botOperator` and its own funded public keeper. If the validator has no accepted company runner, its local Safe occupies the initial signer slot and the member keeper can run the pool immediately.

A nomination of the zero address clears the validator default for future installations. For an installed pool the local Safe nominates the signer on its own SecureBotModule and the signer accepts there. Verify `vault.botModule()` and the module's `botAddress()` before commissioning the private runner. Company signer changes do not transfer earned author credits or reset the public keeper’s 72-hour clock. Once the company runtime is configured, the indexer refreshes the operating export when the module reports a different accepted signer at a confirmed block.

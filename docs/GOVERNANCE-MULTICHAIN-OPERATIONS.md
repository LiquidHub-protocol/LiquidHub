# Multichain governance: public operations and recovery

The founding company internally validates and publishes each DEX contract family through its Safe. Member ballots cannot admit or replace DEX factories, validators, strategy programs or code versions. Members propose exact pools from active company-approved models, including on another supported EVM chain after its dependency, Safe, finality and transport checks. The company may add approved DEX families later without replacing governance.

After a pool-instance vote, public factory finalization registers the Vault and connects its local Registry, exposure journal, depositor voting, fee rebate and Treasury source without a second ballot or a new Safe signature at that step. The first installation on a new chain retains public creation of that chain’s approved Treasury, with the registered company Safe and protected bounty reserves. Later pools and DEX families reuse that chain Treasury. The independent company manual creation and registration lane remains available without a pool vote or catalogue admission.

The destination registry enforces the five-pool deposit floor for retirement and for a reduction of the voted capacity. A contract family must expose `minDepositUSD()` (USD with eight decimals) and `minimumDepositQuote()` on the registered vault. The configured minimum must be positive and at most $100. The payable amount valued at the conservative price must be below $100.01. Native delta-neutral pools check live Aave reserve status, collateral eligibility, available borrowing liquidity and supply/borrow limits for five minimum entries. Native manual and factory installations bind the capacity check to the deployed registry, DEX market, ordered assets, fee tier, decimals, feeds, heartbeats and configured routes before the vault seals. It returns five uint256 values in order: an admissible token amount normalized to 18 decimals, the token index (0 or 1), the two conservative USD prices with 8 decimals, and the remaining shared market capacity in USD with 8 decimals. The quote must reflect the same admission checks as an actual deposit, including pending capital. For each market the registry values all its selected minimums with the higher quoted price for each token, rounds each contribution up and checks the tightest reported capacity. An unavailable or invalid quote excludes the vault from the floor. The individual `acceptsMinimumDeposit()` view remains available to clients. The destination validates live peers when the decision executes, even if the source received a capacity observation earlier. A capacity controller must also publish a versioned tier mask. It identifies permitted tier changes and separately marks a reduction that must wait for five investable peers. An unversioned capacity observation cannot authorize a new ballot. A temporary loss of capacity cannot justify invalidating an adopted decision. If discovery cannot find five usable peers within its bounded scan, anyone can submit five distinct witnesses with `provide-closure-peers`. Explicit witnesses have a higher per-pool gas allowance. When five live deposit checks cannot fit within the transaction gas budget, the reduction or closure waits. The Safe can still stop deposits immediately.

This guide covers financial checkpoints, independent finality, public execution and recovery. Governance votes take place on Arbitrum. Pool maintenance, depositor votes, bounties, USDC conversion and withdrawals run on each pool's own blockchain. There is one pool Treasury per blockchain; pool commissions are not bridged to Arbitrum.

The same public contract functions are available to the company's bot and independent keepers. Neither operator decides a balance, eligibility, an incident or a governance result. A database, frontend response, RPC JSON or operator signature does not replace the on-chain proof checks.

## Execution and remote receipts

Each adopted network prerequisite has its own 30-day execution clock after the 48-hour notice. A remote retirement must be initiated on Arbitrum within seven days of its ETA. Its destination cutoff remains ETA + 30 days even with a delayed relay. `GovernanceChainGateway.retirementProgress(decisionId)` returns the digest, exclusive deadline, dispatch flag and receipt stage. Stage 0 is pending, 1 records retirement, 2 confirms final removal and 3 closes an unused or proven unexecuted order. A dispatched reservation cannot be cleared by local timeout alone. A timely effect can be confirmed after the cutoff without restoring voting penalties.

A factory authorization uses the original Arbitrum ETA. [Collective protection](GOVERNANCE-PUBLIC-GUIDE.md#who-can-start-collective-model-protection) can pause the 30-day start budget only while it is open, for up to two ten-day holds on distinct incidents. The same fingerprint and its aliases share the limit of two starts in any rolling 90 days.

On the destination, installation must finish strictly before the earlier of **the first reservation plus seven days** and **the Arbitrum ETA plus 57 days**. The envelope encodes the last valid second as `expiresAt = ETA + 57 days - 1 second`. Neither another hold nor a repeated import extends these cutoffs. A verified receipt can arrive later if it proves timely work. It never renews the reservation. See [binding decision deadlines](GOVERNANCE-PUBLIC-GUIDE.md#binding-decision-deadlines).

## 1. Installed contracts and trust boundaries

See the [live Safe network table in the governance charter](https://liquidhub.org/governance/charter#governance-safe-networks) for networks offered by Safe and separately verified Liquid Hub Safes. The six-hour cache updates automatically; no fixed list is maintained here. Members may propose and discuss a network pre-project before a Liquid Hub Safe exists on that chain. The founding company creates and registers a local Safe before the network-admission ballot if the project advances. A listed network does not guarantee admission or pool creation; the remaining network, Treasury, code, finality and model checks still apply.

| Component | Purpose | Authority it does not receive |
| --- | --- | --- |
| `GovernanceExposureJournal` | Records native shares, credited principal, generations, bounded USD quotes and intrinsic zero-share time. | It does not consult remote contracts from deposit or withdrawal hooks. |
| `GovernanceTimeHistory` | Indexes membership periods, revisions and observation timestamps. | It cannot admit a member or control funds. |
| `GovernanceCheckpointJournal` | Commits native exposure and complete Unix eligibility periods to contract storage. | Its caller cannot supply a fabricated balance or membership result. |
| `MultichainExposureHub` | Aggregates finalized exposure at a common fifteen-minute reference and freezes financial weights. | Missing chains cannot be assigned zero or silently removed. |
| `GovernanceChainActivationGate` | Holds a voted network pending until finalized exposure is proven for every active external EOA member on the pending and existing chains at a common reference within each receiver’s lag limit. | Neither the company nor an arbitrary caller can bypass the paged proof check. |
| `CanonicalFinalityStore` | Caches independently authenticated state roots and terminal revocations. | Pool candidates and arbitrary callers cannot install roots. |
| `FinalizedStateProofVerifier` | Verifies account, storage and EOA absence proofs against those roots. | A provider's claimed `storageHash` is insufficient. |
| `GovernanceMultichainFactory` | Publicly creates exact checkpoint and command-proof receivers with its fixed verifier. | Construction alone does not admit a receiver or network. |
| `FinalizedCheckpointReceiver` | Checks the exact source exporter, domain, account and commitment. | The same contract address on two chains is not assumed to have the same owner. |
| `GovernanceEligibilityMirror` | Receives complete Arbitrum membership periods for remote fee rebates. | Unknown periods cannot release their rebate reserve to the company. |
| `GovernanceCommandJournal` / `GovernanceProofChainReceiver` | Export adopted typed decisions and authenticate remote receipts. | They do not expose an arbitrary target/calldata execution path. |
| `GovernanceNetworkAdmissions` / `CanonicalComponentProof` | Receive constructor-proven network packages and model bindings; the proof helper records received component/code/Safe/handoff evidence. | A candidate's own getters do not prove construction provenance. |
| `GovernanceNetworkPolicyBook` | Stores received transport/consensus bindings and additional future-model resource policies. | It cannot replace an already-bound transport or consensus anchor. |

The founding company internally validates and publishes each DEX contract family through its Safe. Member ballots cannot admit or replace DEX factories, validators, strategy programs or code versions. Members propose exact pools from active company-approved models, including on another supported EVM chain after its dependency, Safe, finality and transport checks. The company may add approved DEX families later without replacing governance.

Public V3 inventory readers use the received factory's `LIQUIDHUB_NATIVE_V3_FACTORY_V1` family version after runtime/authentication checks. They identify compatible venues by the verified interface and runtime. An unknown future non-V3 interface needs its own typed reader; it is skipped by the V3 selector rather than being misinterpreted as a V3 factory. Received remote family mirrors appear as actual Arbitrum metadata contracts and never as local deployable factories.

Initial Arbitrum manifests list the contracts actually installed there, including contracts created by constructors. Remote receivers, mirrors and source-chain components appear only after their actual deployment and authenticated installation. A future Base receiver is not required at an Arbitrum-only launch; each later chain receives its own package when needed.

### Initial Arbitrum extension installation

Complete the existing three-pool installation, its wrappers, linked libraries and Treasury rules; do not replace those steps with the extension scripts. Before the first final seal, retain the received code-identity/genesis bundle and native template roots. `DeployTechnicalGovernance` creates the stateless Treasury installation guard and Catalogue's internal admission registry in addition to the existing components. The Membership/ Electorate constructors create their time-history/capital-snapshot helpers.

The shared ports are installed in this order. Run each script from its own package directory, reload its confirmed output addresses before the next script, and retain the same genesis and network identity throughout. These examples **simulate**; an explicitly authorized wallet operation is separate:

```sh
cd pools/governance/ARB
forge script script/DeployGovernanceCommandJournal.s.sol:DeployGovernanceCommandJournal --rpc-url "$GOVERNANCE_RPC_URL" --account "$BOOTSTRAP_ACCOUNT"
cd ../../factory/ARB
forge script script/DeployCanonicalDeployer.s.sol:DeployCanonicalDeployer --rpc-url "$GOVERNANCE_RPC_URL" --account "$BOOTSTRAP_ACCOUNT"
forge script script/DeployReceivedCodeIdentity.s.sol:DeployReceivedCodeIdentity --rpc-url "$GOVERNANCE_RPC_URL" --account "$BOOTSTRAP_ACCOUNT"
forge script script/DeployGovernanceExtensions.s.sol:DeployGovernanceExtensions --rpc-url "$GOVERNANCE_RPC_URL" --account "$BOOTSTRAP_ACCOUNT"
cd ../../governance/ARB
forge script script/DeployMultichainGovernancePorts.s.sol:DeployMultichainGovernancePorts --rpc-url "$GOVERNANCE_RPC_URL" --account "$BOOTSTRAP_ACCOUNT"
cd ../../factory/ARB
forge script script/DeployNetworkAdmissions.s.sol:DeployNetworkAdmissions --rpc-url "$GOVERNANCE_RPC_URL" --account "$BOOTSTRAP_ACCOUNT"
forge script script/ConfigurePublicAdmissions.s.sol:ConfigurePublicAdmissions --rpc-url "$GOVERNANCE_RPC_URL" --account "$BOOTSTRAP_ACCOUNT"
```

The shared environment includes a nonzero `FACTORY_STABLE_PAIRS_ROOT` that matches the received validator before admission sealing. It also includes `CHAINID`, `BOOTSTRAP_INSTALLER`, the received Governor/Membership/Catalogue/Registry/Treasury/local-voting/validator bindings, `GOVERNANCE_ADMISSION_REGISTRY`, `GOVERNANCE_EXPOSURE_JOURNAL_ADDRESS`, `GOVERNANCE_COMMAND_JOURNAL_ADDRESS`, `CANONICAL_SUITE_DEPLOYER_ADDRESS`, `GOVERNANCE_CODE_IDENTITY_ADDRESS`, `GOVERNANCE_EXTENSION_GENESIS_FILE`, `GOVERNANCE_PROTECTED_TEMPLATE_FILES` and `GOVERNANCE_NETWORK_ID`. Multichain ports additionally pin `GOVERNANCE_ETHEREUM_STATE_ORACLE` from the deterministic finality bundle and the received Arbitrum `GOVERNANCE_FINALITY_CCIP_ROUTER`. Their output supplies the Hub, activation Gate, factory and checkpoint journal addresses required by the network admission script. These are public addresses/file paths, not a request to export signer keys or private RPC credentials.

After the initial pool/Treasury batches, the founding Safe registers native chain 42161, its sealed Treasury and the exact network identity using `catalogue/register-chain-safe`; its remote verifier is zero for this native binding only. Then the bootstrap wallet runs `script/SealPublicAdmissions.s.sol:SealPublicAdmissions` from the factory package before the existing `SealGovernanceInstallation` and `DeployPoolFactory`. Final sealing refuses missing permanent ports. Export actual constructor-created components and the exact public genesis as described in section 9. Ethereum finality and Source-chain contracts are deployed only when the first remote chain needs them, not at the Arbitrum-only launch.

## 2. Add a network without replacing governance

1. Prepare the full EVM network and DEX dossier: explicit network identity, source code, compiled hashes, interfaces, Safe, Treasury, oracle USD feeds, conversions, risks, resources, calibration, stress and cost evidence. A bare `chainId` does not distinguish a canonical network from a fork.
2. The company creates and registers its Safe for that chain if it does not yet exist. The address may match another chain, but its deployed code and authority are checked on the target chain. A separate address is supported. This initial company act is not repeated for each pool.
3. Establish the independently verified finality policy, supported transport and exact source/destination endpoints. After registering the local Safe, the founding Safe binds an exact Nitro/Ethereum nonrevocable consensus anchor through `catalogue/register-chain-consensus`, or pins a separately reviewed V2 nonrevocable proof client through `catalogue/register-chain-finality-client` on the Arbitrum Finality Store. A revocable OP anchor cannot be registered for the canonical receipt path. This one-time trust-root choice requires independent review of the actual anchor or client; code hashes and getters alone do not prove finality. The founding Safe registers either the exact target-chain CCIP router with `catalogue/register-chain-transport`, or a future transport adapter and its runtime hash with `catalogue/register-chain-transport-adapter`, before any `AdmitNetworkPolicy` vote. These one-time bindings are mutually exclusive; the vote cannot nominate or replace the first transport. For an adapter, `prepareNetwork` additionally requires proof of that exact runtime at a finalized source root. Before any remote model is prepared, the founding Safe independently approves its USD-feed root with `catalogue/register-chain-usd-feeds-root`. For DN it also approves the exact Aave provider/pool custody pair with `catalogue/register-chain-aave-pair`; the route still requires a sensitive vote. For STABLE it pins the stable-pair root once with `catalogue/register-chain-stable-pairs-root`. Public `AdmitNetworkPolicy` or `AdmitFinalityVerifier` review and a sensitive vote can then admit only those bound values. Further roots or Aave custody pairs require the existing Safe trust-root controls. Separately, every governed pool instance requires the founding Safe to approve its exact published external-address configuration before its ballot opens, even when all roots and custody pairs were previously approved. An existing transport/consensus binding is not replaced.
4. Publicly deploy the package through `CanonicalComponentDeployer` using the received constructor-code root. Prove components, exact arguments, runtime identities (including a pinned transport adapter, when used), Safe singleton and suite handoff through `CanonicalComponentProof`. `GovernanceNetworkAdmissions` then prepares the network certificate from those proofs.
5. Complete the public review and sensitive vote. The adopted exact package installs the checkpoint receiver and command-proof adapter through the canonical factory. The receiver is staged, not yet included in the financial electorate. Public callers submit finalized exposure proofs for every active external EOA member on all existing and pending chains at a new common fifteen-minute boundary within every receiver's `maxLag` (at most ten days), then call `GovernanceChainActivationGate.prepare(chainId, at, maximum)` in pages of at most 16 until activation. Finish one paged preparation within four hours; an expired preparation starts again. Missing or revoked proofs leave the network pending without freezing existing ballots. A deployment receipt or vote alone is not financial activation.
6. Receive models and publish individual pool configurations for public discussion. The admin proposal detail lists the tokens, feeds and wrappers, DEX and swap routers, Aave route, Treasury conversion path and optional Curve/Fluid/Velora endpoints. Register new dependencies once for their blockchain and role before the pool ballot opens. The Safe can approve directly or enable collective address voting. Known dependencies require no new Safe signature per instance. Remote validator and Treasury dependencies also require direct target-chain inspection; the Arbitrum mirror cannot prove their live state. A changed configuration needs fresh approvals for dependencies outside the permanent approved set. The member vote then authorizes the exact instance. A model is not permission to substitute another contract or commission route.

The founder's manual pool integration route remains separate from public factory admission and voting. It preserves registration and connection checks, company remuneration, Treasury bounty reserves and the existing Safe emergency limits. It does not grant the public factory an equivalent bypass.

Future consensus mechanisms can use the typed `AdmitFinalityVerifier` action after public review and a sensitive vote. For a chain requiring irreversible lifecycle receipts, the founding Safe first pins one **new** chain/network, exact client address, runtime hash and `LIQUIDHUB_FINALITY_PROOF_CLIENT_IRREVOCABLE_V2` interface in the Finality Store; the ballot can only admit that pinned client. The client autonomously verifies its proofs and calls `acceptVerifiedRoot`; only that received code/domain can do so. An admitted V1 client does not authorize irreversible lifecycle receipts or canonical network activation. Existing chain policies, clients, roots and pool permissions cannot be replaced through this action. Interface getters alone do not demonstrate consensus security: the governance dossier must make the actual verifier and its trust assumptions reviewable. The Store caches results rather than calling untrusted client code during ballot reads.

A future chain with a different state-proof format can use `catalogue/pin-chain-state-proof-adapter` **after** Safe registration and **before** its finality policy is installed. The adapter is bound to that chain and network, the received root Store and an exact runtime hash; the global verifier and Governor addresses do not change. Its account, storage and EOA proofs must still be checked against an independently finalized root. A failed adapter proof cannot fall back to the MPT verifier. The existing MPT proof preparer must be extended off-chain for the new format, and the adapter's proof logic and immutability require a documented technical review. The CLI arguments are `[chainId, network, adapter, codeHash]`; the alternative transport arguments are `[chainId, transportAdapter, codeHash, homePolicy]`. Neither action broadcasts by default. No finite list of future EVM chain IDs is embedded in governance; actual finality, transport, Safe and local contract compatibility remain prerequisites for each later admission.

### Discuss a network or DEX before its Safe exists

An active member can use **Home → New proposal → Explore a new blockchain or DEX** to publish a signed pre-project before a Safe or received model exists. The form accepts a public prepared archive of at most 16 MiB and computes its commitment automatically; no hash or JSON entry is required. Members can read the dossier, reply and discuss individual revisions in Pool discussions. These signed discussions are public evidence, not an admission, deployment permission or a bypass of contract checks.

The first version must remain available for at least 48 hours before it can be linked to a received admission. Replies close after seven days; the archive remains readable and can still be referenced later. The seven-day code review and sensitive on-chain ballot keep their own deadlines. A missing Safe is shown as an action for the founding company; the on-chain admission still requires the deployed Safe, published code and independently authenticated package. A discussion never creates a network authority.

## 3. Financial history and identity

### Exposure qualification

- Exposure sums the same EOA's eligible positions across admitted chains. No second seat is created. It includes net DN exposure rather than ignoring its debt.
- Admission uses three valid observations, J0/J7/J14, meeting the 500 USD qualification threshold. These are sampled observations; this model does not claim a continuously proven USD market value for every second.
- The member maintenance tolerance uses the 450 USD floor, seven days of accounted insufficiency and the established recharge rule. Unknown quotes or missing remote proofs are not recorded as zero balances.
- For an ordinary six-hour gap, two finalized totals below 450 USD can establish the time between them. The maximum separation is seven hours. Both references must have valid evidence for the same chain set. Beyond 30 minutes, the withdrawal generations and credited principal must also be stable. A larger gap never extrapolates a low price. Only independently established zero-share time can still count. This rule does not extend the validity of any quote, proof or voting snapshot.
- The local journal independently records periods with **no shares**. The Hub uses the conservative intersection of those intervals across chains. Small deposit/withdrawal cycles cannot erase previously proved zero-share time.
- Withdrawal generations prevent withdrawing and redepositing fresh capital to reuse old qualification. A different chain's newly moved capital cannot conceal the cycle; unchanged-generation principal must independently support the preserved age.
- Already consumed native tolerance is carried into the first multichain aggregate. A common reference older than activation does not charge that pre-activation time twice and does not offer a new grace budget.

### Contract accounts

An identical address is sufficient only for the supported same-EOA proof path, with source and destination EOA checks. Identical Safe addresses or EIP-7702 code do not establish cross-chain control.

A native smart-wallet member keeps a native-only financial scope. Once code is observed by a public refresh, this scope remains native even if the code is later removed. Debt and generation offsets preserve the previously accounted global amounts when an EOA becomes a contract account. Code changes cannot reset qualification or tolerance. Its native voting weight is frozen at the common reference without requiring a remote same-address balance proof.

The founding seat's exemption belongs to the Arbitrum membership contract. It is not an implicit proof that a same-address contract on another chain controls that seat or is entitled to a remote rebate.

## 4. Independent finality and expected latency

The built-in observer runs on Ethereum:

- `EthereumFinalityOracle` checks supported beacon/execution branches against the canonical EIP-4788 system contract.
- `RollupStateOracle.observeOpStack` verifies the actual finalized anchor game and exact OP output commitment, rather than accepting an RPC's "finalized" label.
- `observeNitro` checks the confirmed Nitro assertion and finished execution preimage. `observeEthereum` uses the verified Ethereum header directly.
- The observer's own stored observation must subsequently appear in independently finalized Ethereum state. `relay` verifies its MPT inclusion before sending the fixed typed message to the destination Store.
- CCIP delivery accepts only the fixed router, Ethereum selector, observer, destination and installed policy. Repeated observations preserve the first timestamp and proof preimage. Relay dispatch is unique per root/destination/selector/receiver.

These steps have real latency. Rollup challenge/finality can put the usable reference several days behind current wall-clock time. Complete qualification is therefore not promised at the exact wall-clock instant J14, and global weights are not described as real-time balances. Each activated chain has an explicit maximum lag; the common reference must also satisfy the Hub's ten-day limit. A staged chain is excluded from that active financial checkpoint until its separate activation proofs pass.

One finalized root can prove many wallets and contracts. Publish and relay roots **when needed**, shared across those proofs. A maintenance check every 30 minutes does not require an Ethereum transaction or a CCIP message on each cycle.

## 5. Generate public proof packets

Run these commands from the governance package directory, `pools/governance/ARB` in the public repository. Use the package's supported Node version and installed dependencies. The public RPC URLs below are examples; an operator can choose another compatible provider. Keep credentials out of public dossiers and receipts.

### Ethereum finality and OP Stack observation

```sh
node scripts/prepare-ethereum-finality.cjs \
  https://lodestar-mainnet.chainsafe.io \
  https://ethereum-rpc.publicnode.com \
  /absolute/path/ethereum-finality.json
```

The beacon endpoint must provide the proof API used by the tool. An unavailable or changed proof endpoint produces an error, never a synthetic proof. The output includes a typed `jobPacket` for `finality/prove-ethereum` and a pinned fork block for reproducible validation.

```sh
node scripts/prepare-op-stack-finality.cjs \
  https://ethereum-rpc.publicnode.com \
  https://base-rpc.publicnode.com \
  0x49048044D57e1C92A77f79988d21Fa8fAF74E97e \
  8453 '<received-network-id>' /absolute/path/op-observation.json
```

The tool reads the portal, valid anchor game and exact L2 header from the same finalized Ethereum block. It uses the post-Isthmus header's MessagePasser root only if that root reproduces the exact anchor output; otherwise it requires `eth_getProof`. It emits an Ethereum `finality/observe-op` packet. Another OP Stack network requires its own received portal/policy, not the Base example reused blindly.

### Confirmed Nitro assertion packet

From `pools/governance/ARB`, use the operator's own read-only endpoints:

```sh
node scripts/prepare-nitro-finality.cjs \
  "$ETHEREUM_RPC" "$ARBITRUM_RPC" \
  0x4DCeB440657f21083db8aDd07665f8ddBe1DCfc0 \
  42161 '<received-network-id>' /absolute/path/nitro-observation.json
```

This Arbitrum One example uses the rollup in the [official SDK network registry](https://github.com/OffchainLabs/arbitrum-sdk/blob/master/packages/sdk/src/lib/dataEntities/networks.ts). A different Nitro chain needs its own admitted anchor and network policy. The collector reads `latestConfirmed` at a pinned finalized Ethereum block, locates the unique canonical creation event in exactly one block, reconstructs the Finished assertion preimage and verifies the L2 header by hash. It emits `finality/observe-nitro`; duplicate, removed, forged or reorganized events fail. The real observer is tested against Ethereum state, not a candidate's self-declared root. Observation inclusion, Ethereum finality and authenticated transport still follow the normal relay steps.

### Source funding before signing

For a new chain, the builder commits once to the exact initialization call in the same transaction that hands the finality store to the coordinator. This binds the components, certificates and consensus policy before the first local state change by `initialize`. The coordinator configuration also pins the settlement USD wrapper. Supply `GOVERNANCE_RPC_URL` and `GOVERNANCE_MANIFEST` for the preflight to check the Treasury oracle approvals on Arbitrum.

After preparing the exact network package, run `pools/factory/ARB/scripts/preflight-remote-network.cjs` with the package and a new receipt path. Privately configure `FACTORY_RPC_URLS` with at least two independent operators. The initial `--check-rpc` preparation result only means `ready-for-fork-preflight`; the complete check compares providers, simulates remaining calls sequentially on a local fork, checks postconditions and requires the builder's actual native funds plus 30% margin. No company RPC, signing key or upstream transaction is required. See the [factory workflow](../pools/factory/ARB/README.md#source-package-preflight-and-supported-fee-adapters).

### Source exposure or membership period

The request file contains only public data. Exposure example:

```json
{"mode":"exposure","sourceChain":8453,"wallet":"<EOA>","at":"<common-15-minute-Unix-boundary>","blockHash":"<independently-finalized-source-block>"}
```

For a remote funded rebate, pass the keeper’s `proofRequest` with `mode: "eligibility"`, `wallet`, `escrow` and `lot` to the preparer. It reads the lot’s exact closing block on the pool chain and the corresponding historical boundary on Arbitrum. An explicit request can supply `from`, `until` and the pool’s `endBlock`. Follow the unsigned packet on the chain it names. If the required header is old, submit the bounded ancestry packet and resume from its confirmed anchor hash. Historical account proofs on both chains establish whether the same externally owned wallet can receive the rebate. A verified contract-wallet identity at the relevant boundary releases that lot’s ineligible share to the Treasury. Incomplete or revoked proofs keep the funding reserved. The keeper can settle after the proofs are received.

```sh
node scripts/prepare-checkpoint-proof.cjs \
  /absolute/path/request.json /absolute/path/destination-manifest.json \
  /absolute/path/checkpoint-jobs.json
```

Select source/destination RPCs through `GOVERNANCE_SOURCE_RPC_URL` and `GOVERNANCE_RPC_URL`. The tool verifies destination runtime, independent root, exact source header/exporter code, storage commitment and real destination verifier call. If the source commitment is not yet published, it emits a **source-chain** publish job and reports that finality must be awaited. It does not pretend the destination proof is ready.

### Relay a finalized observer record

After the observer transaction is itself finalized on Ethereum, prepare a **new** Ethereum finality proof covering it, then:

```sh
node scripts/prepare-finality-relay.cjs \
  /absolute/path/op-observation.json /absolute/path/ethereum-finality-after-observation.json \
  /absolute/path/ethereum-manifest.json /absolute/path/destination-manifest.json \
  /absolute/path/relay-jobs.json
```

This checks the observer's actual storage proof and quotes the exact caller-paid fee. If already dispatched, it emits no new paid job: a failed DON delivery is recovered using manual execution of the **same** CCIP message, not by paying for a duplicate dispatch.

## 6. Prepare, simulate and execute

The CLI defaults to preparing transaction data. Use a verified, chain-specific manifest. Never repurpose the sample manifest's zero addresses as real bindings.

```sh
node contract_commands.js multichain/exposure \
  --manifest /absolute/path/arbitrum-manifest.json \
  --prepared /absolute/path/checkpoint-jobs.json --job 0

node contract_commands.js multichain/exposure \
  --manifest /absolute/path/arbitrum-manifest.json \
  --prepared /absolute/path/checkpoint-jobs.json --job 0 --simulate
```

Each packet declares its chain and exact command; a source publish job cannot be accidentally replayed as a destination receipt. Outputs are bounded and credential-free. `--send` is a separate explicit operator choice using a dedicated operator signer; it is not a requirement to expose the company Safe or deployment key. Wallet/Safe users can sign the prepared calldata through their usual signing flow.

The native value of a finality relay is paid by its caller. By default the CLI and keeper allow at most **0.001 ETH** (`1000000000000000` wei) of relay fee per transaction; the keeper applies the same cap to the entire cycle. A larger fee requires an explicit operator cap. This cap covers the relay's `msg.value`, not ordinary transaction gas. No new Ethereum/root-relay bounty or automatic pool-Treasury debit is introduced.

Public command groups also cover publication of adopted commands, proof receipts/incidents, fixed component construction, network proofs and model preparation. Their recipient contracts repeat authorization/provenance checks. The automated keeper allowlist is intentionally narrower than the manual CLI: it never votes or deploys arbitrary code, but can process an objectively qualified candidate through the public FIFO admission path.

## 7. Internal bot and independent keepers

`automation/runner.js` performs normal Arbitrum governance maintenance. It uses the same `automation/multichain-maintenance.js` engine as the independent source operator:

```sh
node automation/multichain-runner.js --once
```

This is simulation by default. `automation/.env.sample` describes the explicit RPC, authenticated manifest, optional proof packet and optional wallet-list files. A wallet-list file has the form `{"wallets":["<address>"]}`; it grants no membership or execution authority. A source-only manifest may set `multichain.sourceOnly` to publish its own local checkpoints before the first remote aggregate is active.

The internal PM2 deployment uses the ordinary governance runner at a 30-minute cadence. Do not create a second competing process for the same signer. A future-chain operator can run the standalone process with its own chain manifest and operator signer; independent keepers choose their cadence.

Per cycle, the engine inspects bounded work, scans wallets in round-robin batches of at most sixteen and prepares at most thirty-two actions. It advances aggregation in pages of at most sixteen chain operations per transaction. It resumes a pinned incomplete round before starting a newer reference. Read-only preflight skips already-published checkpoints, already-received proofs, completed pages and previously dispatched relays. Transaction locks and reconciliation cover interruption, pending nonces and competing operators.

On a source chain without a company bot, the same keeper first calls the public native journal refresh when its quote is unknown/expired or its source-page round is incomplete, then publishes a usable boundary checkpoint on a subsequent cycle. A valid quote is not repeatedly refreshed. Source refresh is best effort: an unavailable oracle remains unknown and may require a later retry; it never becomes invented capital. These are bounded operator-paid source calls, without a new Treasury bounty.

Root relay is disabled by default (`GOVERNANCE_MULTICHAIN_RELAY=false`) and remains demand-driven even if explicitly enabled. The allowed proof packet is rechecked before each transaction. A file containing a new vote, free target/calldata, membership opinion or unauthorized construction is not an automated job.

Existing governance bounties continue to follow their contract's amount, daily budget, cooldown and idempotence limits. Repeated checking or unchanged proof pages do not earn a new bounty. An empty bounty budget does not remove the right to perform a useful permissionless action. Operators remain responsible for gas and any explicitly accepted message fee.

## 8. Unknown data, alerts and the 4A recovery rule

Treat these as separate public states:

| State | Required response |
| --- | --- |
| Source checkpoint absent | Publish the exact source commitment; await independent finality; retry its proof. |
| Finality/root not yet available | Wait for the received proof path. Reuse one root across wallets; do not flood Ethereum. |
| One chain missing or older than its permitted lag | Report which dependency is missing and the reference age. Do not invent a zero value. |
| Aggregation incomplete | Continue its bounded pages, preserving the pinned time and chain revision. |
| Message dispatched but delivery failed | Inspect its receipt and execute CCIP manual delivery for that same message where appropriate. |
| Root objectively revoked | Submit the authenticated revocation. Replace affected proofs only after this objective invalidation. |
| RPC/frontends/database unavailable | Retry with a compatible independent RPC/CLI or explorer; this is not proof of fraud. |

**4A:** once a remote chain is financially active, without a complete valid common checkpoint for every active chain, new globally binding ballots wait indefinitely. A merely staged chain does not hold back those ballots. Their voting clock does not start and no member receives a missed-vote penalty for the unopened ballot. The company and Safe cannot omit a chain, replace missing capital with zero, reuse an old snapshot or lower the required majority.

An already-opened ballot keeps its frozen electorate, financial weights and deadlines. Admission of another chain/client or publication of a newer valid root does not rewrite it. A partially prepared ballot from an older chain revision must be prepared again before opening. Objective revocation invalidates the affected snapshot before execution and requires a new snapshot without missed-vote penalties; a transient provider failure remains unknown. Invalidation ancestry is tied to the policies present at the epoch: a newly received proof client cannot revoke a snapshot from before its policy existed.

Publish dependency/recovery information through the existing public status and governance notifications. Keepers can log reference age, missing chain, proof stage, pending message, resume cursor and operator fee cap without publishing RPC credentials or private keys. Existing ballot announcements/reminders remain separate from these operational alerts. No email collection is required and an alert does not itself authorize a state transition.

During an extended remote outage, proposals and discussions, local depositor votes on available chains, local maintenance and local withdrawals continue under their contracts. Existing remote rebate reserves remain reserved until a complete authentic positive or negative period proof is available. An unknown period is not an opportunity to sweep that reserve.

## 9. Manifest and operational checks

Use `scripts/export-manifest.js` with real deployment receipts and the earliest deployment block. It derives authority bindings from the installed governance, journal, factory, extension registry and network admission module. It validates constructor-created helpers, fixed roots/verifier, command journal and company-approved family hashes. It requires the canonical component-deployer receipt and checks its runtime hash and creation root against the proof helper.

Prepare the initial constructor package from **fresh unlinked** artifacts in each component's actual project. Keep wallet-linked artifacts separate. From the public repository root, compile Registry, depositor voting, governance, factory and the native Standard/DN projects with `forge build --out out/verification --skip test`, then run `pools/factory/ARB/scripts/prepare-extension-genesis.cjs --artifacts-directory out/verification --code-identity /absolute/path/code-identity.json --output /absolute/path/new-genesis.json`. The preparer reads the Registry from `registry/contracts`, not an incidental Registry artifact imported by a factory test. The pinned compiler/settings and received runtime references remain required.

At the initial export, supply both `--extension-genesis /absolute/path/genesis.json` and `--genesis-output /absolute/path/public-extension-genesis.json`. The exporter verifies the received creation root, code-identity constitution and three portable template roots. Publish the exact generated JSON at the manifest's `extensionGenesis.file` path and retain its `contentHash`. Later public proposers use this received, secret-free constructor/proof package; they need neither a private company folder nor an assumption that a later compiler invocation reproduces the original initcodes. Preserve the initial counterfactual Ethereum finality deployment bundle as well.

Publish only checked contract addresses, source links and public RPC URLs. Keep the source contracts, compiled ABI, test keepers, public keepers and manifest in sync. A remote receiver or family mirror needs its actual authenticated binding; do not fabricate a Base/Ethereum address merely to fill an inventory row. Constructor-created contracts have their own addresses and should be visible in the public and admin Contracts pages.

Before enabling an operator, simulate the exact prepared packet on the correct chain. Check the caller's gas balance, real fee quote, message destination, received policy, proof age and idempotence keys. Never use a membership or finality failure as permission to replace the founder, Safe, Treasury, commission, rebate rate or emergency limits.

The Safe can rotate its owners/threshold through Safe's native process at the same address. Governance does not replace a lost or compromised company Safe. If its quorum is unavailable, public pool operations keep their rights; that fact does not prove the Safe will later be able to sign. New chains lacking the registered company Safe remain candidates until the company creates it.

### 9.1 Receive a deployed Source network publicly

From the public `pools/governance/ARB` package:

```sh
GOVERNANCE_RPC_URL=https://arbitrum-one-rpc.publicnode.com \
  node scripts/receive-network-context.cjs \
  --manifest /absolute/path/arbitrum-manifest.json \
  --output /absolute/path/received-networks \
  --offset 0 --max-networks 16
```

This command is read-only on-chain. It enumerates installed networks from `networkCount`, `installedChains` and `installedNetwork`; it does not need a company signature or a database. Follow `nextOffset` until `complete` is true. The optional event-history mode reports `nextBlock` for bounded resumption. No network is admitted by writing a manifest.

The tool verifies the pinned Arbitrum module, installed certificate, independent finalized Source root, reconstructed Source header, account proofs, exact component runtimes, sealed coordinator and package commitment. Source constructor-created children, the membership checkpoint receiver and the canonical deployer reference are included. Admitted V3 model mirrors provide the actual Source factories. Compatible Sushi V3 families use the same fixed execution-family interface; a later incompatible family is not silently converted into a supported adapter.

Base, Ethereum and Optimism have initial public read contexts. Another received EVM network requires a trusted operator context supplied with `--contexts /absolute/path/public-contexts.json`, for example:

```json
{"12345":{"public":true,"publicRpcUrls":["https://public-rpc.example.org"],"explorerUrl":"https://explorer.example.org","confirmations":12,"networkMetadata":{"name":"EXAMPLE","short":"EXAMPLE","safePrefix":"example","slug":"example"}}}
```

These are display/transport settings, never consensus authority. Context URLs are not read from candidates, must be credential-free HTTPS and cannot target private hosts. Missing compatible RPC, archive proofs or a typed adapter keeps the chain read-only. If public archive methods are insufficient, an operator can explicitly set `GOVERNANCE_SOURCE_RPC_URL_<chainId>` for the reception command; this private RPC is not written into the received manifest or printed. Public providers remain the default.

### 9.2 Installation, indexing and private bots are separate states

| State | What is available |
| --- | --- |
| Proposed/deployed package | Public dossier and source review; no admission rights are inferred. |
| Received on Arbitrum | The installed network certificate is authoritative. Missing read context is shown as unavailable. |
| Source independently verified | A public manifest names its actual coordinator, local Registry, DepositorVoting, Treasury, proof contracts and helpers. |
| Indexed by a public observer | Activated factory instances enter the existing per-pool SQL schema, pool directory, public environment cache, logos, historical data and statistics. |
| Operator bot configured | A willing operator supplies its own runtime and starts its bot explicitly. This is not a company obligation or an admission condition for a particular operator. |

The frontend observer indexes Source coordinator/Registry/local depositor-voting events and admitted Source factories on their actual chain. It never treats the coordinator's ABI-compatible read aliases as a second Governor or catalogue. Public/admin Contracts inventories show only authenticated Source bindings, with that chain's explorer and actual source files. They do not insert future-chain zero-address rows. Per-pool settings and local depositors come from the Source Registry and DepositorVoting contract; the wallet does not need an Arbitrum governance seat to vote locally.

Source `InstallationCompleted` reception reconstructs the full native suite before the SQL transaction, then uses the existing `pools` row and per-pool schema provisioning. Caches/logos are retryable after a successful commit. Depositor announcements and 24-hour/6-hour reminders use the local contract, chain and wallet vote status. The app collects at most four received Source networks per pass, separately from its Root membership request, and resumes the next page. Notification IDs and removals bind the chain and local voting contract: refreshing one network cannot erase another network’s reminders. A vote or abstention stops its pending reminders. Source links select the correct blockchain in the dashboard. Source read acknowledgements also bind chain/contract and check EIP-1271 on that Source chain, without requiring a Root seat. Analytics/archive outages do not block local vote indexing or public pool execution.

An observer can index a received Source without the company's AWS, Telegram, bot key or private RPC configuration. Such newly materialized public caches remain `botReady: false` and cannot activate a private bot automatically. An explicitly configured private per-chain operator runtime is preserved. A keeper or independent operator can run the public pool and governance actions with its own RPC and gas.

The internal observer accepts `GOVERNANCE_REMOTE_CONTEXTS_FILE`, `GOVERNANCE_REMOTE_CONTEXT_DIRECTORY` and optional per-chain `GOVERNANCE_REMOTE_RUNTIME_FILES` (a map from chain ID to an absolute operator-runtime file). These operator settings never come from a proposed pool. No new service is started by receiving or indexing a manifest.

### 9.3 Local depositor continuity during an Arbitrum outage

The server seals each successfully received context with an automatically generated 32-byte local HMAC key (`.receipt-auth.key`, mode `0600`). The received JSON contains public bindings and the authentication tag; the key remains private to that observer. Copying JSON to another server does not grant trust: that server must receive it independently, or transfer its own trusted cache/key through its operator's protected backup process. A missing key or a modified record fails closed. Web and worker hosts maintain separate writable cache directories, normally `/var/lib/liquidhub/<role>/governance-networks`; the public website never receives a private per-chain bot runtime. When Root is available, a frontend server can independently verify and seal its first Source context without waiting for the private indexer. Once a previous receipt exists, its Root probe is limited to one RPC with a three-second timeout before local Source revalidation.

If Arbitrum RPC/finality reads become unavailable, an already received Source context can still support **local depositor display, signatures and observer indexing** after checking the exact pinned Root domain, current Source chain/runtimes, sealed coordinator, package commitment and confirmed read branch. The original cryptographic `network` remains unchanged; a separate `networkLabel` provides a readable name. A confirmed rejection/removal read from Root is not replaced by an old receipt.

This HMAC is a UI/read-cache integrity measure, **not an on-chain finality proof**. Neither membership admission, aggregate capital, global voting weights, fee rebates nor a new network admission can use it in place of the contract's independent proofs. No member supplies a new secret, signature or company approval. If no valid receipt exists during the outage, users can still call the already deployed local voting contract directly through a compatible explorer; the UI does not guess a trusted contract.

## 10. Reproducible validation and its limits

Run local contract tests separately from real finality forks:

```sh
forge test --match-path 'test/multichain/*'
ETHEREUM_FORK_RPC_URL=https://ethereum-rpc.publicnode.com \
  forge test --match-contract 'EthereumFinalityOracleForkTest|RollupFinalityForkTest'
node --test automation/*.test.js contract_commands.test.js scripts/*.test.js scripts/test/*.test.cjs
```

The module tests exercise real checkpoint publication, MPT account/storage/absence proofs, receivers, Journal, Membership, paging, threshold/grace/recharge rules, contract-account migration, fixed snapshots, revocation and client ancestry. Their synthetic consensus/transport boundaries are identified in the tests. Live-fork fixtures additionally check actual Ethereum EIP-4788 finality and the actual Base finalized anchor/header; they create no live pools or receiver.

A fork test or router boundary simulation does not demonstrate delivery by the live CCIP DON. Likewise, a fixture consensus client demonstrates the Store interface and isolation, not the security of every future consensus verifier. Receive and test each target's real policy, supported route and exact package before using it. These are technical proof boundaries, not a request to grant an operator an administrative bypass.


Source-discovery and reader tests additionally cover incompatible/unreceived families, independent-root mismatch, code/domain/proof refusal, HMAC tampering, wrong-chain/reorg reads, Root outage continuity, Source local bounds/ballots, Source factory provisioning and secret-free public caches. Their Node RPC/contract responses are explicit fixture boundaries; account-proof validity is established by the Solidity MPT tests, not by a JavaScript mock's acceptance. The optional Base/Arbitrum router fork exercises an actual Base CCIP send and an injected Arbitrum router delivery boundary; it is not a live DON delivery test.

### Portable library runtime commitments

The genesis generator derives each portable library runtime from the received compiler artifact and injects the library's deterministic address into the compiler's `library_deploy_address` immutable references (viaIR) or the legacy PUSH20 guard. The committed hash must match the actual deployed runtime, not the compiler's zero-address placeholder. Unknown or invalid immutable references fail generation. Regression tests compile/deploy a real viaIR library and check its guard; the complete received Source package is also exercised on a local Base fork.

Generate a fresh genesis using the current scripts and unlinked verification artifacts before the initial governance seal. Preserve earlier simulation receipts, but do not reuse an older simulation genesis. This changes the metadata commitment, not existing native library code or addresses, and adds no Solidity library to a pool.

## Local emergency deposit authority

On each admitted chain, every official pool retains its own immutable company Safe's persistent deposit block. `PauseController.pauseInflows()` and `unpauseInflows()` are local Safe actions; no Arbitrum vote, cross-chain message, receiver rotation or remote acknowledgement is required. Governance cannot lift this protection. A blocked pool is hidden from App investment offers without removing existing holders' tracking/refund/exit access. It contains an undetected fault or malicious/corrupted-governance exposure while preserving local maintenance. Withdrawal pauses remain separately limited to 48 hours with at least 24 hours open before reuse. See [the operating specification](AUTONOMOUS-PROTOCOL.md#persistent-safe-protection-against-new-deposits).


## Company-approved future contract families

The initial genesis authenticates the canonical bootstrap constructors; its V3 roles and template metadata serve the first received family and are not a universal DEX constraint. It is not an exhaustive permanent list of future DEX implementations. A new code family can introduce different factory/validator runtimes, configuration domain and pool component template after the network is sealed. Its code must implement the protocol's public suite, custody, discovery and configuration interfaces and be internally validated by the founding company. Members cannot admit DEX code through an asset or network ballot. The current core still has two assets and three pool profiles; a new venue must satisfy the same protected economics, Treasury rights, bounties, public exit and Safe controls.

1. Deploy the compatible new family on the Source chain. Retain its complete sources, linked libraries, constructor arguments, runtime hashes, template proofs and public configuration. The company prepares the exact `ModelPublication` and actual `ChainBindings`; no private key or RPC credential belongs in that dossier. For a non-V3 venue, encode a versioned `FamilyVenueEnvelope` in `PoolConfig.liquidityRoutes`, and publish the corresponding dependency verifier through the founding Safe's `GovernanceAdmissionRegistry.publishFamilySchema`. The common two-token, USD-feed, Treasury and DN Aave checks stay in the registry. If native V3 incident proofs cannot validate the new pool layout, publish its positive-evidence module with `ObjectivePoolSafety.publishFamilySafety`. If the Source installer has another constructor layout, or the venue has no NFT position manager, publish a code-pinned predictor through `CompanyRemoteFamilyPolicy.publishInstallerPort` before mirror reception. The historical `positionManager` binding may then be zero; the approved family still supplies a nonzero venue identity and swap adapter and must validate its own exact venue bindings. These publications are append-only, not member votes.
2. The Source company Safe calls `RemotePoolCoordinator.approveCompanyModel(model)`. The received coordinator checks actual factory/validator runtimes, configuration domain, publication authority, Registry, Treasury, exposure, voting, risk and local Safe bindings. Its append-only slot-zero commitment binds both the complete model and the bindings read from that validator. A model label alone grants no rights.
3. After that Source block is independently finalized on Arbitrum, prepare its EIP-1186 proof with `prepare-company-remote-family.cjs`, which reads the selected family’s validator through the common `IRemoteValidator` ABI. The Arbitrum founding Safe calls `RemoteMirrorDeployer.createCompany(certificate,model,bindings,source,proof)`. The shared `CompanyRemoteFamilyPolicy` checks the installed network, previously authenticated coordinator/code, exact chain and economic bindings, proof value and a maximum age of ten days. The read-only preparation tool verifies a published DEX installer port and includes its address and codehash in the mirror key, so a rerun after Safe reception advances to model publication. Missing, stale, foreign or altered approval proofs fail.
4. Rerun the tool after confirmation to obtain the actual received mirror address and the founding-Safe `factory/publish` and `model/publish` transactions. `GovernanceNetworkAdmissions.mirrors` recognizes both canonical bootstrap mirrors and these received company-approved mirrors, so the public Source discovery and keeper context can use the new family. No Governor, catalogue, network module or existing coordinator is redeployed.
5. Members may then prepare an exact pool instance using the active model. New external dependencies require a one-time Safe approval or an enabled sensitive address vote for their exact chain and role. A pool combining already approved dependencies needs no per-instance Safe signature. For a member pool, the dedicated keeper attests on the target chain. Relay the finalized evidence to Arbitrum before the ballot opens and refresh the local proof before activation. [Remote keeper proof and operator guide](../pools/factory/ARB/README.md#relay-a-member-keeper-proof-from-another-chain) Following adoption, public callers install and register it without another pool-listing vote or discretionary registration signature. First mint and normal operation remain public.

The shared `CompanyRemoteFamilyPolicy` and fixed-code `RemoteFamilyMirrorConstructor` are constructed automatically by `RemoteMirrorDeployer` during the initial Arbitrum setup, not linked into every pool. The manifest exporter derives and verifies their deployer/admission bindings and publishes their runtime identities in the contract directory. Both App and admin Contracts directories list these verified components and later admitted family contracts with their deployed addresses and explorer links; known sources link to the public repository, while a future family with no registered source path links to its explorer code. An admitted non-V3 family is visible there without being offered to V3-only execution selectors. The admin Governance Safe actions directory presents the target, exact function ABI and unsigned command for `registerChainSequencerFeed` and `publishInstallerPort`; signing remains in the Safe. The independent installation guard rereads the installed vault’s exact voted commission (1,000–2,000 bps), 100-bps author policy, 200-bps rebate, sealed Treasury revenue source and Safe bindings before registration. Getter checks alone do not prove that a new DEX actually collects and allocates fees; its fork validation must cover deposits, generated fees, collection, rebate, bounties and complete withdrawals. Existing immutable models and pools are never rewritten by this additive lane.

### Venue-specific work before any model can go live

| Venue | Required adaptation |
| --- | --- |
| PancakeSwap V3 | Verify its exact NFT manager, pool identity, fee collection and swaps against the two-asset LiquidHub interface. |
| PancakeSwap Infinity | Use a separate Vault/Pool Manager/hook adapter and prove hook permissions and fee allocation; it is not a V3 address substitution. |
| Aerodrome and Velodrome Slipstream | Build and test their position, fee and routing adapters, including the family’s fee accounting and any gauge effects. |
| Aerodrome and Velodrome classic | ERC-20 LP shares and fee distribution need different accounting and economic proof before admission. |
| Curve StableSwap | A two-coin pool may use a new ERC-20 LP accounting adapter after tests. Pools with more than two coins are outside the current two-token core and are **not** covered by the present no-redeployment guarantee. |
| HyperSwap on HyperEVM | HyperEVM is the chain; HyperSwap is the DEX. The future-chain ports permit later connection without replacing the Arbitrum Governor, but a real HyperEVM finality client, proof transport, historical-proof source, pool adapter and fee-accounting tests are still required before admission. |

Protocol references: [PancakeSwap V3](https://developer.pancakeswap.finance/contracts/v3/addresses), [PancakeSwap Infinity](https://developer.pancakeswap.finance/contracts/infinity/overview), [Velodrome Slipstream](https://github.com/velodrome-finance/slipstream), [Curve StableSwap-NG](https://docs.curve.finance/developer/integration/stableswap-ng/) and [Curve LP tokens](https://docs.curve.finance/developer/stableswap/lp-tokens/overview/). Recheck versions and chain addresses when developing each adapter. A listing here does not mean the adapter or model is deployed.

Before enabling any such family, test it on a fork of its real venue and target chain after the Governor already has members. Check that the Governor address and seats remain unchanged; then exercise Safe address review, exact instance ballot, installation, Registry listing, deposit, mint, real fee generation and collection, protocol commission, rebate, bounded bounties, full withdrawal, persistent Safe deposit protection and emergency recovery. Reject substituted markets, routers, hooks, oracles and economic recipients. Public keepers must refuse a new execution family until its own adapter is published and tested. Check gas and runtime-size margins. The current extension-port tests are not a substitute for this venue-specific campaign.

### Preparing the company transactions

`company-family.json` contains `{ "model": ModelPublication, "bindings": ChainBindings }` with the current published ABI fields. Read-only RPCs are supplied through `GOVERNANCE_SOURCE_RPC_URL` and `GOVERNANCE_RPC_URL`.

```sh
node pools/factory/ARB/scripts/prepare-company-remote-family.cjs \
  --manifest received-arbitrum-manifest.json \
  --family company-family.json \
  --certificate SOURCE_NETWORK_CERTIFICATE \
  --block-hash FINALIZED_SOURCE_BLOCK_HASH \
  --output new-company-family-reception.json
```

| Result | Next action |
| --- | --- |
| `awaiting-source-safe-approval` | Confirm the exact Source Safe approval and finalize a later Source block; rerun with its hash |
| `awaiting-arbitrum-safe-reception` | Confirm the prepared Arbitrum Safe `createCompany` transaction, then rerun |
| `awaiting-arbitrum-safe-publication` | Confirm the exact factory/model publications with the Arbitrum founding Safe |
| `model-already-published` | Prepare the new pool instance for its separate ballot |
| `model-retired` | No implicit readmission is attempted |

The tool verifies received manifest runtimes and authority bindings, exact Source header/hash, actual code/domain/bindings at that same block and the approval proof through the real Arbitrum verifier and policy. It prepares unsigned calldata and never broadcasts. Use a new output filename for each pass; the tool never overwrites an earlier receipt or guesses a mirror address before confirmed construction. Typed commands `company/approve-remote-model` and `company/receive-remote-family` remain available in the governance command helper.

### Future chains and economics

No future chain ID must be enumerated when the Governor is first deployed. A new EVM chain still requires its own economic Safe, approved local components, independently pinned finality authority, verifier and supported transport integration. The Source network package may be prepared with `dexes: []` when `settlement.swapRouter` is supplied explicitly; network reception is independent of the DEX family. The founding Safe must first call `GovernanceNetworkPolicyBook.registerChainSequencerFeed(chainId, feed)` through the `catalogue/register-chain-sequencer-feed` command. Zero is an explicit assertion that the chain has no sequencer; the received native/USD wrapper constructor and any admitted V3 validator must match the pinned value. The initial Source package and network reception use the existing public preparation and sensitive network procedures. A new consensus verifier may be admitted for a new chain through the existing protected procedure; it cannot replace the proof authority of an installed chain.

The public factory retains creation of the first pool Treasury on a new chain from the approved template. There is one pool Treasury per blockchain; all later pools and DEX families on that chain reuse it. Its company Safe retains economic withdrawal and emergency rights. Governed pools seal the exact 1,000–2,000 bps commission rate in the adopted dossier (default 1,000 bps), the 200-bps funded member rebate, protected reserves and Safe-only bounded bounty controls. The current share for a member author with active keeper coverage is 1% (100 bps) of gross LP fees collected. See [the governance charter](https://liquidhub.org/governance/charter#pool-author-coverage) for how the Safe can adjust the author rate. The company's permanent manual creation/integration route remains independent of catalogue and pool votes.

A new DEX requires implementation and tests for its actual integration. The extension interfaces make reception possible without replacing governance; they do not imply arbitrary third-party contracts are already compatible. The test-only future family has different compiled factory/validator bytecodes, a different domain and template, and an additional engine constructor rule. Root tests verify MPT reception, refusal cases and public discovery; Arbitrum/Base source-fork tests exercise real votes, installation, deposits, fee collection and exits with labelled bootstrap and consensus delivery boundaries. None of these tests claims live CCIP DON delivery or publishes a production DEX family.

See [Permanent external dependency approvals](GOVERNANCE-PUBLIC-GUIDE.md#recorded-external-dependency-approvals-and-emergency-suspension): approvals are permanent per chain and role, reused across pool instances; live safety checks and Safe emergency powers remain.

## Installation dependency suspension

The canonical command identifies the Arbitrum dependency registry and the exact keys of the approved dossier. The destination keeper uses `scripts/prepare-installation-dependencies.cjs` and the public `installation/refresh-dependencies` command to submit a storage proof covering all of them at the latest finalised Arbitrum root received on that chain. Refresh the proof when the root advances. The maximum age of the authenticated Arbitrum root is ten days. A stale root or incomplete proof cannot authorise activation.

For an immediate stop while a canonical update is in transit, the destination Safe calls `RemoteInstallationBook.setDependencySuspended(key, true, evidenceDigest)`. The book address is the verified destination coordinator’s `installationBook()`. The admin Governance page provides the chain, address and ABI under Safe actions. A local stop applies even before the proposal arrives. Clearing it still requires canonical availability for installation to resume. Existing user exits remain available.

To verify the keeper signer locally, export `BASE_FORK_RPC_URL` for archived Base reads and run the following commands from `pools/factory/ARB`. The first test captures the contracts and storage from the fork. The second runs the production keeper with a temporary wallet on a separate local Anvil node and checks that the next cycle submits zero additional transactions.

```sh
mkdir -p cache/ci-gas-fixtures
FOUNDRY_PROFILE=ci-factory REMOTE_KEEPER_SIGNER_FIXTURE=cache/ci-gas-fixtures/remote-keeper.hex forge test --match-test testDependencyProofMustMatchTheExactReviewAndExpireAfterTenDays
node scripts/test-remote-keeper-signer.cjs cache/ci-gas-fixtures/remote-keeper.hex
```

## Receiver recovery before and after canonical admission

For a company or CCIP connection established before canonical network admission, the founder Safe on Arbitrum registers the recovery proof reader once, before the first connection. In the admin dashboard select Governance → Safe actions and prepare `catalogue/register-recovery-authority` with the destination chain ID, independent reader address and expected runtime code hash. Verify that the reader points to the correct gateway and destination. Canonical admission records its reader automatically when no anchor exists.

Before recovering a pool or a dispatched installation, obtain the proof from the previously registered reader. It commits to the replacement receiver address, its runtime code hash and the current recovery state. The Base coordinator records the attestation in finalized source storage. A CCIP-only integration needs a source endpoint that sends the appropriate recovery attestation to that reader. The incident emitter handles incident messages. Use `gateway/recover` or `gateway/recover-installation` for the corresponding Safe action.

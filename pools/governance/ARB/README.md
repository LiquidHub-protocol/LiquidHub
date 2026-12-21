# Technical governance on Arbitrum

Additional internally approved contract families can be received after bootstrap without replacing the Arbitrum Governor, its network module or the existing Source coordinator. The Source Safe approves the exact model and actual chain bindings; an independently finalized storage proof authenticates that approval before the Arbitrum Safe receives and publishes its mirror. Existing models, pool Treasury and protected rights remain unchanged. See the [future-family reception workflow](../../../docs/GOVERNANCE-MULTICHAIN-OPERATIONS.md#company-approved-future-contract-families).

The founding company internally validates and publishes each DEX contract family through its Safe. Member ballots cannot admit or replace DEX factories, validators, strategy programs or code versions. Members propose exact pools from active company-approved models, including on another supported EVM chain after its dependency, Safe, finality and transport checks. The company may add approved DEX families later without replacing governance.

After a pool-instance vote, public factory finalization registers the Vault and connects its local Registry, exposure journal, depositor voting, fee rebate and Treasury source without a second ballot or a new Safe signature at that step. The first installation on a new chain retains public creation of that chain’s approved Treasury, with the registered company Safe and protected bounty reserves. Later pools and DEX families reuse that chain Treasury. The independent company manual creation and registration lane remains available without a pool vote or catalogue admission.

The contracts implement public technical ballots, individual non-transferable seats and a separate public membership/exposure history. They do not manage pool principal, change company economics or replace the emergency Safe. No protocol token, arbitrary execution target, proxy, administrator override or vote-payment contract is present.

## Public contract directory

Member governance is separate from [depositor votes](../../depositor-voting/README.md#public-contract-directory), which do not require membership. Read access to the [App Contracts directory](https://liquidhub.app/docs#contracts-addresses) requires no wallet connection.

| Contract | Purpose | Source |
| --- | --- | --- |
| `TechnicalGovernance` | Technical proposals, member ballots and execution of adopted decisions | [Solidity](src/TechnicalGovernance.sol) |
| `GovernanceCapitalSnapshots` | Frozen matured-capital weights and vote totals | [Solidity](src/GovernanceCapitalSnapshots.sol) |
| `GovernanceMembership` | Seats, admissions and eligibility rules | [Solidity](src/GovernanceMembership.sol) |
| `GovernanceExposureJournal` | Position history used for membership eligibility | [Solidity](src/GovernanceExposureJournal.sol) |
| `ElectorateSnapshots` | Eligible membership at each ballot's snapshot | [Solidity](src/ElectorateSnapshots.sol) |
| `GovernanceExecutionLib` | Linked library for the permitted governance actions | [Solidity](src/GovernanceExecutionLib.sol) |
| `GovernanceCatalogueSafetyLib` | Objective incident and matching-route checks for temporary model protection | [Solidity](src/GovernanceCatalogueSafetyLib.sol) |
| `GovernanceBallotLib` | Fixed ballot preparation, voting and attendance state machine | [Solidity](src/GovernanceBallotLib.sol) |
| `ObjectivePoolSafety` | On-chain objective conditions for security retirement | [Solidity](src/ObjectivePoolSafety.sol) |
| `LPPrincipalWitness` | Authenticated evidence restricted to LP principal | [Solidity](src/LPPrincipalWitness.sol) |
| `PoolCatalogue` | Approved models, factories and instance authorizations | [Solidity](src/PoolCatalogue.sol) |
| `GovernanceAdmissionRegistry` | Fixed local publication constitution and read-only Treasury installation checks | [Solidity](src/GovernanceAdmissionRegistry.sol) |
| `CanonicalSuiteDeployer` | Public creation from pinned constructor prefixes, with its fixed market-risk guard | [Solidity](../../factory/ARB/src/CanonicalSuiteDeployer.sol) |
| `GovernanceChainGateway` | Typed extension point for future supported chains | [Solidity](src/GovernanceChainGateway.sol) |
| `GovernanceChainReceiver` | Future Arbitrum CCIP adapter, deployed per remote chain only when needed | [Solidity](src/GovernanceChainReceiver.sol) |
| `GovernanceRemoteIncidentEmitter` | Future Base incident and positive-recovery relay; no pool installation powers | [Solidity](src/GovernanceRemoteIncidentEmitter.sol) |

The directory displays the chain ID and each verified deployment address, with direct links to the address and its code on [Arbiscan](https://arbiscan.io). The public source links remain available before deployment or while address verification is unavailable. The [sample manifest](deployments/manifest.sample.json) contains zero addresses and is not a deployment receipt. After deployment, export the real confirmed bindings as described below and use those bindings for explorer lookup; never substitute a local-fork address.

The [ABI bundle](abi.json) provides the public interfaces. Each pool also has its own [GovernanceFeeRebate](src/GovernanceFeeRebate.sol), listed with that pool's contracts. The [canonical registry](../../../registry/contracts/src/LiquidHubVaultRegistry.sol) and [factory contracts](../../factory/ARB/README.md) have separate directory entries; they are not depositor ballots.

## Contracts and deployment order

1. Deploy **GovernanceExecutionLib** and **GovernanceCatalogueSafetyLib**, then **GovernanceBallotLib** linked to GovernanceExecutionLib, once for the shared governance. The existing DeployTechnicalGovernance script also creates ObjectivePoolSafety and LPPrincipalWitness once; the manifest derives their addresses. No additional pool library. Link GovernanceExecutionLib and GovernanceBallotLib to TechnicalGovernance; link GovernanceExecutionLib and GovernanceCatalogueSafetyLib to PoolCatalogue. It dispatches the closed action vocabulary and installation calls; it is not a new library in every pool.
2. Deploy GovernanceExposureJournal(bootstrap), the stateless GovernanceTreasuryInstallationGuard, PoolCatalogue(founderSafe,bootstrap,treasuryGuard), and GovernanceMembership(founderGovernanceWallet,founderSafe,bootstrap,journal). The deployment environment must provide `FOUNDER_GOVERNANCE_WALLET` as a browser voting wallet distinct from `FOUNDER_SAFE_ADDRESS` and from the external bootstrap nominees. On Arbitrum, `FOUNDER_SAFE_ADDRESS` must equal the pools’ `SAFE_ADDRESS`; the script checks this before broadcast. Membership and Catalogue must each bind back to the same Governor before installation is accepted. DeployTechnicalGovernance creates these in order. PoolCatalogue creates GovernanceAdmissionRegistry internally with the same guard; do not deploy a second registry or guard. Membership creates GovernanceTimeHistory internally.
3. Deploy TechnicalGovernance(founderSafe,bootstrap,journal,catalogue,membership,initialNominees). Its constructor creates ElectorateSnapshots, which creates GovernanceCapitalSnapshots with immutable electorate/journal bindings; neither child needs an additional deployment command.
4. Bind Membership to Governor, Catalogue to Governor and Journal to Catalogue. The deployment script performs those three calls. The broadcast signer must be the configured bootstrap address.
5. Deploy LiquidHubVaultRegistry with the Governor as initial owner, then the local DepositorVoting and the common Treasury. Configure the Treasury policy before sealing its global configuration. No Safe signer/threshold inspection blocks initial construction.
6. Run ConfigureGovernanceRegistry. Deploy GovernanceChainGateway and bind it through DeployGovernanceChainGateway **before sealing Catalogue or Governor**. No other-chain adapter is admitted by this installation.
7. Install each initial pool, its GovernanceFeeRebate, market-risk guard, bounded depositor-voting policy and immutable Safe bindings using its pool scripts. Register it with RegisterBootstrapPool through the Governor before any share mint. This atomically registers Registry discovery, exposure source and local voting.
8. Before any final seal, install all permanent extension ports described in the multichain guide: command journal, received code identity, canonical deployer, company-approved DEX identity registry, financial Hub/exporter/finality factory and network admission module/proof ledger/policy book/mirror deployer. Receive the native Safe identity, configure and seal the publication constitution. The two external bootstrap nominees must independently qualify at J0/J7/J14 with real elapsed days and sufficient net positions, then claim their seats. The permanent founder voting wallet is already one seat; the company Safe has no governance vote. With more than 32 seats, publicly prepare the bootstrap electorate in pages before sealing the Governor. No script fabricates historical time. SealGovernanceInstallation refuses missing permanent ports.

The founding Safe publishes approved DEX factories and models. The local constitution still receives asset and network dossiers through their typed sensitive decisions; member ballots cannot publish code families. Pool creation requires its separate exact instance authorization. Existing pools retain their sealed implementations.

Commands below are deployment instructions for a later authorized network operation. Local implementation/tests do not execute them:

```sh
cd pools/governance/ARB
forge build
node export-abi.js
forge create src/GovernanceExecutionLib.sol:GovernanceExecutionLib --rpc-url "$GOVERNANCE_RPC_URL" --account "$DEPLOYER_ACCOUNT" --broadcast
forge create src/GovernanceBallotLib.sol:GovernanceBallotLib --libraries "src/GovernanceExecutionLib.sol:GovernanceExecutionLib:$GOVERNANCE_EXECUTION_LIB_ADDRESS" --rpc-url "$GOVERNANCE_RPC_URL" --account "$DEPLOYER_ACCOUNT" --broadcast
forge script script/DeployTechnicalGovernance.s.sol:DeployTechnicalGovernance --libraries "src/GovernanceExecutionLib.sol:GovernanceExecutionLib:$GOVERNANCE_EXECUTION_LIB_ADDRESS" --libraries "src/GovernanceBallotLib.sol:GovernanceBallotLib:$GOVERNANCE_BALLOT_LIB_ADDRESS" --rpc-url "$GOVERNANCE_RPC_URL" --account "$DEPLOYER_ACCOUNT" --broadcast
forge script script/ConfigureGovernanceRegistry.s.sol:ConfigureGovernanceRegistry --rpc-url "$GOVERNANCE_RPC_URL" --account "$BOOTSTRAP_ACCOUNT" --broadcast
forge script script/DeployGovernanceChainGateway.s.sol:DeployGovernanceChainGateway --rpc-url "$GOVERNANCE_RPC_URL" --account "$BOOTSTRAP_ACCOUNT" --broadcast
```

Initial environment: CHAINID, SAFE_ADDRESS, FOUNDER_SAFE_ADDRESS, FOUNDER_GOVERNANCE_WALLET, BOOTSTRAP_INSTALLER, GOVERNANCE_INITIAL_NOMINEES (comma-separated), TECHNICAL_GOVERNANCE_ADDRESS, VAULT_REGISTRY_ADDRESS, DEPOSITOR_VOTING_ADDRESS, TREASURY_ADDRESS. Bootstrap-pool registration additionally takes VAULT_ADDRESS, RANGE_STRATEGY_ENGINE_ADDRESS, BOOTSTRAP_MODEL_ID, FACTORY_PROFILE (0 EXPOSED / 1 DN / 2 STABLE), and AAVE_HEDGE_MANAGER_ADDRESS for DN; HEDGE_MANAGER_ADDRESS remains an alias. Preserve each pool's existing scripts and Safe receipt verification.

Export a canonical secret-free manifest after the typed bindings exist:

```sh
node scripts/export-manifest.js --manifest deployments/configured.json --deployment-block "$EARLIEST_DEPLOYMENT_RECEIPT_BLOCK" --output deployments/verified.json --extension-genesis "$GOVERNANCE_EXTENSION_GENESIS_FILE" --genesis-output /absolute/path/public-extension-genesis.json
```

It derives contract addresses from the Governor and verifies runtime code, includes linked libraries, confirmations12, the earliest deployment block, explorer/public RPC discovery, pools and factory metadata. The sample contains zero addresses and is intentionally unusable as a live deployment receipt. Keep operator RPC credentials and wallet keys in the operator's environment.

## Fixed rules and histories

- At least three eligible members open governance and advisory Orientation consultations; binding technical decisions require at least 100 eligible seats. Growth has no fixed upper bound. The separate founder voting wallet has exactly one permanent seat and is exempt from financial qualification and attendance exclusion. The company Safe cannot cast its ballot; its only seat-related action is a one-for-one rotation to an unused voting wallet via `members/rotate-founder` and a Safe transaction.
- Admissions/readmissions: a standard signed public application requires a current valid net pool value of at least 500 USD and acceptance of the charter. Objective admission requires J0/J7/J14 observations and a fresh valuation, with no additional company review, vote or waiting period. Any caller can queue and process a qualified application. Public FIFO examines up to 32 entries and admits at most one eligible wallet per transaction. There is no periodic quota. Unknown valuations defer; interrupted qualification loses priority. The same fixed financial and attendance protections apply, with the permanent founder seat exempt. The private admin membership screen reads pending applications, admitted seats, current net pool value and matured capital directly from the chain; it has no applicant-approval control. The displayed live capital is not a replacement for each ballot’s frozen financial weight.
- Technical ballots: seven days, two supporters for ordinary proposals, three slots for ordinary decisions plus a fourth reserved for new-pool authorisation, and one active proposal per author. Exact factory-pool proposals need no second supporter: they enter a signed public pre-vote discussion for at least 48 hours. A proposal without a complete eligible electorate and a second successful opening check by seven days expires; one fully checked in time may wait for a free slot. The exact dossier and Safe approval are rechecked at actual opening. A tied factory-pool ballot continues with its original signed dossier and opinions; the seven-day pre-vote expiry does not restart. Openings attributed to the same seat, including tied continuations, are at least thirty days apart. Rotation does not reset the clock; a cooling author does not block others. Ordinary quorum is 40%, sensitive quorum 60%, rounded up with at least two yes/no votes. Conditions are rechecked at opening, quorum-valid technical finalization and execution. Unknown failures defer the transition without inventing invalidity or absences.
- Adopted actions wait48h. Existing pools can be closed to new deposits only while preserving at least five active pools on the affected blockchain. The Registry revalidates/reserves closures; Safe safety closures can go below that floor. Withdrawals and maintenance do not require a live electorate. Retirement also requires a source-bound objective incident, rechecked at proposal and execution; narrative hashes, RPC outages and failed calls are insufficient. See [Objective incidents and LP principal proofs](OBJECTIVE-INCIDENTS.md).
- Five cumulative missed executed binding technical decisions exclude an external member. Orientation and Development votes, rejected or tied ballots, NoQuorum, Cancelled, Invalidated and unexecuted decisions, admissions and protective agreements do not create attendance debt. Yes/no/abstention records presence on an executed decision. A retry after rejection or a tied continuation opens a fresh attendance order; only its successful execution can count once. Rotation and personal recovery preserve the seat, epoch, missed votes and live consumed financial tolerance. A fifth-miss exclusion still imposes the thirty-day readmission wait. The founder remains exempt.
- Qualification is **three observed valuations** at J0/J7/J14, each net>=500USD. It is not a claim that market value stayed above500 at every instant. Withdrawal hooks invalidate staged qualification when credited exposure falls below the qualifying amount. Aggregate net value covers real EXPOSED, DN and STABLE shares, including registered factory pools; pending deposits/wallet balances are not counted.
- Maintaining membership tolerates450–500USD and a cumulative7-day budget below450, including zero. Redeposit alone never resets it. Recharge requires three new valid500USD observations spaced7days. Quotes expire after30minutes; unknown nonempty oracle gaps do not become invented low-price history. Certain empty shares remain provable without an oracle.
- If every investable pool closes, historical Registry availability intervals suspend this financial criterion for existing members, with21days after reopening to requalify. Closed/reopened intervals remain effective even if no keeper observed them. History lookups skip old intervals by binary search. No company action, DB row or API grants/expires a seat.
- Economic settlement can query eligibleThroughoutPeriod with authentic block/time endpoints recorded by the escrow. Eligibility already exhausted before a keeper transaction is denied; legitimately earned earlier periods remain historical.

Electorate and financial preparation are public in pages of at most 32 seats (legacy requests of 64 are capped at 32). Votes cannot start until preparation completes. Binding decisions require at least 100 eligible seats and valid historical net capital. Membership or closed-attendance changes during preparation restart the count. Opening requires 100 currently eligible seats from the financial reference electorate. Admission after the reference counts once a later reference includes the member. The contract checks seats whose remaining tolerance may fall to zero before opening. The quorum and capital weights stay fixed after opening. Public readers use the actual-opening index and exclusive history cursors. Scale tests cover 100 and 1000 seats, including gas limits for every page.

## Public commands and keeper

```sh
node contract_commands.js help
node contract_commands.js members/observe --args '["0xYourPublicWallet"]' --manifest deployments/verified.json
node contract_commands.js electorate/process --args '[1,64]' --manifest deployments/verified.json
node contract_commands.js application/queue --args '[1]' --manifest deployments/verified.json
node contract_commands.js application/process --args '[32]' --manifest deployments/verified.json
```

Writes prepare calldata by default. `--simulate --from <executor>` uses read-only eth_call. Only explicit `--send` broadcasts through the operator's GOVERNANCE_PRIVATE_KEY. There is no company approval gate for public execution; founder-only catalogue publications still need their authorized signer.

The internal governance-runner and the published governance keeper use the **same** automation/engine.js and public functions. Default cadence 900 seconds. Every cycle scans the full population in RPC pages and bounded parallel batches, pinned to one block; it does not need 20 cycles to reach the last of 1000 seats. Useful transactions operate on at most 16 wallets, repeated across the entire population. Failed simulations cannot starve later batches. The optional factory bundle enables received-prefix creation; unavailable bundles do not stop governance maintenance. Neither runner votes, proposes or supplies protection approvals automatically.

Signed runner operations hold a filesystem lock for the chain and signer, re-simulate the action under that lock and refresh both confirmed and pending nonces before signing. The exact signed transaction is made durable before broadcast. A restart reconciles that transaction before taking a new governance snapshot; an uncertain broadcast stops the sending cycle and is retried with the same signed bytes. RPC error text never proves confirmation. Receipts must match the signed sender/target/hash and a canonical block, with the nonce consumed. There is no automatic fee replacement.

The governance and factory CLIs use this same signing path for explicit `--send`; preparing calldata and read-only simulation are unchanged.

The default state directory is `~/.liquidhub-keeper-state`, with the same canonical filenames as the EXPOSED, DN, STABLE and governance keepers. Operators can use `GOVERNANCE_STATE_DIR` or `KEEPER_STATE_DIR`; **all processes using the same wallet on the same chain must share that directory on one host**. This is a process lock, not a distributed multi-host lease: do not operate the same executor key concurrently on separate hosts, even with a shared filesystem. Prefer a dedicated governance executor wallet. The governance runner leaves a pool/Treasury keeper's pending journal to that keeper's stronger multi-RPC reconciliation. Retain the state directory across PM2 restarts; stop the old host before migrating its key and state. Simulation needs neither a signing key nor a state directory.

```sh
GOVERNANCE_MANIFEST=/absolute/public-manifest.json node automation/runner.js --once
GOVERNANCE_MANIFEST=/absolute/public-manifest.json node automation/runner.js --once --send
```

Public factory bundles are a secret-free `{models:{modelId:templateBundle}}` file created from the exact published native library links. Available instances retrieve their exact configuration from Catalogue.configuration(hash), not a company DB/AWS secret. The runner can start, advance and finish their received native suites. This does not authorize new code families or cast approval votes. The optional local DepositorVoting maintenance processes due maturities<=256, finalizes/executes received votes and clears stale/expired proposals without a separate bounty.

## Bounties

The Governor requests the common Arbitrum Treasury's dedicated governance bounty only for a useful regular15–30min control (global15min work key), an actual external-seat exclusion, or the first canonical technical finalization/execution. Candidate openings/admissions, signatures, opinions, support, deployment, risk reports and no-ops do not earn it. Rejected under-minimum-electorate ballots earn no transition bounty. Same work is deduplicated across executors; reward transfer failure/empty budget never blocks the state transition. Treasury owns the bounded Safe barème, daily/rolling/address limits, rate bucket and reserve protection; votes cannot alter them. See its published policy/tests rather than inferring a guaranteed keeper income.

## Future-chain ports

No remote receiver is deployed for the three-pool Arbitrum launch. When a first pool needs another chain, install that chain's actual Source suite and its authenticated Arbitrum adapters through the permanent ports. A new chain ID or DEX does not require redeploying the Governor. The initial company act is creation/registration of a missing chain-specific Safe; public proofs, sensitive policy/network votes, founding-Safe model publication and exact instance authorization govern the separate public route thereafter. A discussion can start before that Safe exists; it cannot activate deposits.

`GovernanceChainReceiver` and `GovernanceRemoteIncidentEmitter` remain available for the separate typed CCIP company/incident lane. Its manually configured permissions do not describe the governed package path. The operational Source executor is `RemotePoolCoordinator`, with `RemoteInstallationBook`, network/installation validation and its own Registry, Treasury, voting, journals, safety witness and membership mirror. Its exact components, initcodes, dependencies, Safe and finality evidence are proved before admission. Neither the incident emitter nor an arbitrary contract supplied by an author can substitute for that suite.

Routine authority rotation does not erase authority over existing installations. Recovery requires an authenticated per-pool/per-installation handoff and revocation of the old executor before the bounded Safe recovery action. The Source and Root code check that transition. The multichain guide documents proof packets, missing-data handling and resumed commands. Two-fork CCIP tests exercise the actual sending router and authenticated delivery boundary; they do not claim live DON delivery.

## Validation

```sh
forge test
npm test
```

Governance.t.sol/Catalogue.t.sol test real governance state machines with explicit valuation/lifecycle/factory fixtures. ElectorateScale.t.sol exercises100/1000 real seat histories. Gateway.t.sol uses real local Catalogue/Gateway/Registry with a simulated transport authority. Native Standard/DN CREATE and integration with real Uni/Aave are tested separately in the factory fork suite. Use native forks, market calibration and deployment receipts to verify those aspects separately from the mock suite.


## Bounded rebate settlement

After its normal governance work, the same public runner discovers historical pool holders from the authenticated ExposureJournal's confirmed ExposureRecorded events. It scans at most four log pages of 5,000 blocks per cycle and checks at most sixteen holder/source pairs round-robin. GOVERNANCE_REBATE_LOG_BLOCKS can select 1–50,000 blocks/page to fit an operator's RPC; oversized event pages fail closed. The projection stays in memory and rebuilds from manifest.deploymentBlock after a restart or reorg. It grants no membership, balance or payment right.

The optional maintenance sends at most **two settlements per cycle**, each processing at most **32 lots**, only after simulation proves progress. The shared signer lock revalidates the source/escrow/collector/Treasury bindings and the exact operation before sending. Already settled cursors and unavailable histories send no transaction. Burned shares are included so their unused provision can return to the Treasury. It never calls claimFor, casts a vote or requests a bounty. Users retain their own public claim path and funded entitlements.

This bounds operator gas; it does not promise instantaneous settlement of an old backlog. Capture actual transaction gas from the receipts before sizing an enlarged population. On Arbitrum a 15-minute cycle can include up to two extra settlement transactions; operators can disable this optional work with GOVERNANCE_REBATE_SETTLEMENT=false. Normal governance and pool maintenance continue if event discovery, an individual history or the reward budget is unavailable.

## Governance safeguards and permanent company integration

The founding company retains a permanent manual path for **new pools**, independent of catalogue admissions/votes. It authenticates the new source and connects Registry, exposure, depositor voting, Treasury and rebate before public mint, without rewriting existing pools, recipients or asset routes. New DEXs/chains require their technical integration and, for remote registration, an authenticated installation proof. The factory remains a separate public, voted route.

Public objective invalidation, collective scope cancellation without a company veto, security-only retirement, last-usable-path continuity, accepted and funded development, complete exposure aggregates, idempotent Treasury installation and exact signed-dossier binding are described in the [canonical governance guide](../../../docs/GOVERNANCE-PUBLIC-GUIDE.md#governance-safeguards-and-permanent-company-integration). The Safe’s quarantine is security-scoped; bounty/economic settings remain outside governance votes.

The two linked libraries are shared governance dependencies, not new pool libraries. Include their verified addresses/code hashes in the manifest's `libraries` section and both Contracts directories. Initial bootstrap registration remains unchanged. For a later manual company addition, use `script/RegisterCompanyPool.s.sol` or `contract_commands.js company/register` from the founding Safe after preparing the new source; the CLI exports unsigned calldata by default. Company remote commands are `company/chain-receiver`, `company/register-remote` and `company/remote-started` (the latter requires the authenticated received adapter).

## Snapshot quorum and catalogue continuity

Ballot finalization reads the completed electorate snapshot and initializes the quorum even when a public caller completed pagination directly on ElectorateSnapshots. Processing remains permissionless and bounded. Once initialized, the ballot electorate and quorum are not rewritten.

A model publication includes a nonzero `protocolId`, bound to the fixed identity getters of both the factory and validator and included in `publicationFingerprint`. The initial native family uses `bytes32("UNISWAP_V3")`. The declared `configurationDomain` must equal the validator’s getter. There is no 32-model admission cap: a model is a reusable contract definition, not a pool instance. The continuity group is the exact **chain, DEX and profile** tuple; each model can install multiple pools. Retirement must preserve a usable admitted alternative in that group and in the same immutable configuration domain; another DEX or domain cannot replace its last path. Before the first installation, only a locally founder-published model can be retired in favor of another founder-published model with the same factory, validator and technical fingerprint, which also binds the economic hash and template. Replacing a governed model, a remote model, a model with a finalized installation, or a factory always requires an alternative with a finalized installation. This prevents a model ID without its received code or remote mirror binding from standing in for an operational route. Once a group exceeds 32 active models, the founding Safe supplies an explicit alternative model ID to `retireModel`; the contract verifies it instead of scanning every model. Member action `RetireModel` is reserved and rejected. Collective protection likewise accepts an explicit alternative for large groups, but starts only on current objective evidence from an active pool bound to the affected model. Each seat supports one exact dossier per protection round. Supports count together only for the same affected pool, reason, evidence and alternative choice. Activation verifies these details and the current incident again. The other installed route must share its chain, DEX, profile and configuration domain; an arbitrary risk report is insufficient. A factory with more than 32 active models must first retire its models individually. These bounded checks do not limit new model or pool admission. The company’s separate manual installation path remains available independently of catalogue admission and governance votes.

## Personal wallet recovery

A governance vote cannot replace or revoke an external seat at its discretion: the historical RecoverWallet/RevokeAndReplace enum values are disabled in validation and execution. Normal rotation needs consent from the qualified new wallet and confirmation by the current holder. Consent is chain/contract/owner/seat/epoch/nonce-bound and expires after fourteen days.

A member may pre-register a personal recovery address. That mandate matures after seven days; a request by that address starts a further seven-day notice. The replacement must qualify and consent. The current seat wallet can cancel or disable recovery; any caller can complete a matured valid request. Recovery never transfers LP funds or revives an excluded seat. Without a valid pre-authorization, use normal admission. Founder-seat exemptions and company/Safe/economic rights are unchanged.

The CLI exposes members/recovery-read, members/recovery-configure, members/recovery-request, members/recovery-cancel and members/recovery-execute, plus application/process, application/next and proposal/author-ready. It prepares calldata by default. The shared runner executes only matured pre-authorized recoveries; it never requests or chooses them. Admission cleanup has no new bounty and the public action remains possible with an empty reward budget.

## Objective admissions and seat/capital double majority

Governance opens with at least three eligible seats, including the permanent founder seat. Binding technical ballots require **100 eligible seats**. Admissions and advisory Orientation consultations remain available below that threshold. No KYC or proof of human uniqueness is required; one admitted address has one seat, and different addresses can belong to one person.

Binding decisions need two majorities: more For than Against in the seat count **and** in matured net invested capital. Ordinary quorums are **40% of eligible seats and 25% of external capital**; sensitive quorums are **60% and 40%**, rounded up. Abstentions record attendance but meet neither quorum. A contrary majority in either count rejects; a tie without a contrary majority authorizes nothing and follows reconduction. The founder has exactly one seat vote and **zero financial weight**, even if its separate voting wallet has positions.

With fewer than **100 live mandates**, the founder voting wallet alone may authorize only an exact factory pool instance and its pool-bound chain prerequisites (actions 13, 16, 19 and 20). This is labelled an initial founder authorization, not a collective vote. The ordinary public discussion, seven-day ballot, 48-hour execution delay, model and Treasury checks, and independent Safe address approvals still apply. The founder’s 30-day author interval is waived only for this route; one active proposal remains the limit. The mandate closes at 100 and reopens after confirmed departures take membership below 100. A previously expired ballot never revives. Pending or adopted but unexecuted founder decisions must return to the collective route; installed pools remain permanent. All other binding actions continue to need 100 active eligible seats and both majorities. The company manual lane and Safe emergency controls are unchanged.

Financial weight is the lower of matured credited principal and current net position value at a common immutable reference boundary; DN debt is deducted. Capital increases need their own sampled J0/J7/J14 sequence. A fixed target matures at a time: later increases may wait for the next cycle and never inherit earlier age. Withdrawals reduce the available matured amount immediately; profits alone create no new matured principal. The journal records revisions at every position movement and complete quote, so same-block changes cannot rewrite an earlier snapshot. Invalid or stale valuations defer a new binding ballot; they never become invented zero values.

ElectorateSnapshots creates **GovernanceCapitalSnapshots automatically** during DeployTechnicalGovernance. No separate creation command or pool library is needed. The deployment manifest exports its authenticated address from `ElectorateSnapshots.capitalSnapshots()`, along with its source, ABI and runtime hash. Public preparation processes at most 32 seats per transaction; the full seven-day voting period begins afterward. A binding cancellation review reuses the original weights, 60% seat quorum and 40% capital quorum.

Resignation or financial exclusion preserves the known seat’s cumulative missed votes for thirty days; rotation and readmission cannot immediately reset them. Five misses impose the existing thirty-day wait. New, unrelated wallets cannot be identified as the same person.

The two-count design limits an isolated large depositor and unfunded wallet multiplication. A sufficiently financed participant can still control several seats, and a large opposing capital position can block adoption. The system makes no guarantee of one human per seat. Protected company economics, founder seat, Safe emergency powers, bounty settings and the separate depositor-vote rules are unchanged.

### Public ballot preparation

Public electorate pagination resumes a preparation already initialized by the normal ballot-opening action. Call `proposal/open-next` first when the proposal is ready; `electorate/process` cannot initialize an unsupported proposal or bypass the pool discussion and author cooldown.

## Constitution-bound local publications

The founding company internally validates and publishes each DEX contract family through its Safe. Member ballots cannot admit or replace DEX factories, validators, strategy programs or code versions. Members propose exact pools from active company-approved models, including on another supported EVM chain after its dependency, Safe, finality and transport checks. The company may add approved DEX families later without replacing governance.


## Permanent extension ports and remote operations

The [multichain operations guide](../../../docs/GOVERNANCE-MULTICHAIN-OPERATIONS.md) is the full reference for initial ports, independent finality, network policies, account proofs, source installation, exposure/eligibility periods, reorgs, recovery and local voting. It covers actual Source executors, not just interfaces or incident emitters. A new network is installed when preparing its first pool; no Base receiver is required at an Arbitrum-only launch.

Before the first seal, prepare the received code-family/genesis bundle, deploy the shared Treasury installation guard, command journal, company-approved DEX identity registry, finality Store, financial Hub, exporter, canonical verifier/receiver factory, component proof Ledger, network policy book and mirror deployer. Constructor-created components are listed from actual bindings, not separately redeployed. Preserve the exact counterfactual Ethereum observer bundle; deploy its L1 contracts only when needed for the first remote chain.

`AdmitFinalityVerifier` (19) can receive only the exact client pinned once by the founding Safe in `CanonicalFinalityStore.pinVerifierPolicy` for a new chain, after code review and a sensitive vote. Nitro/Ethereum nonrevocable consensus anchors are registered once by that Safe before `AdmitNetworkPolicy` (20) admits network resources. A revocable OP anchor cannot authorize irreversible receipts; an OP chain instead requires an independently reviewed V2 nonrevocable finality client pinned before admission. The vote cannot nominate its own root authority or replace the authority of an admitted chain. `AdmitChainReceiver` (13) consumes the independently proved network certificate. Clients never supply a balance or an arbitrary Root during a ballot read.

Remote depositor votes run on their Source contract and are not membership ballots. App selects a received chain, verifies local voting contracts and serves its notifications/reminders at 24h/6h until a vote. Missing global financial checkpoints defer new binding governance ballots; they do not pause local voting, maintenance or withdrawals.

## Persistent Safe protection against new deposits

Every launch pool (EXPOSED, DN and STABLE) and every official factory instance retains a chain-local, immutable Safe authority to call `PauseController.pauseInflows()` without a deadline or renewal requirement. It stops both incoming deposits and processing of queued deposits, including a first mint. `emergencyDepositsBlocked()` exposes this state; `EmergencyDepositBlockChanged` records each change. Only `unpauseInflows()` by that Safe lifts the block; a vote, activation or an installer cannot clear it. Repeating the block is harmless, and it remains callable regardless of other pause/lifecycle states.

This independent emergency path protects prospective depositors from an undetected bug, malicious intent or compromised governance. It adds no upgrade, principal-transfer or withdrawal-freeze authority. App investment listings and the sitemap omit a blocked pool using fresh contract reads independently of its database listing status. An unavailable configured controller also fails closed for investment discovery. Existing users retain direct position pages, pending-deposit refunds and withdrawal routes; contract/source/history transparency is preserved. An explicit read-only exit inventory is not a deposit permission.

Withdrawal pauses remain separate: at most **48 hours**, then at least **24 hours** of normal withdrawal availability before reuse; an early withdrawal resumption starts that recovery window. Expiry or resumption of withdrawals never clears the persistent deposit block. Normal accounting, cooldown, oracle and debt-settlement checks still apply. Public checkpoints, eligible rebalances, compounding and guarded hedge maintenance remain available under their existing rules. This reversible protection does not activate permanent exit-only mode or close the LP strategy.

`pauseInflowsFor(duration)` remains an optional **one-hour to seven-day** timed stop. It cannot downgrade a persistent block. `unpauseInflows()` cannot bypass an active withdrawal pause or permanent exit-only. Public unsigned calldata can be prepared with `cast calldata "pauseInflows()"` or `cast calldata "unpauseInflows()"`, targeting the pool's published PauseController. Signing remains with the Safe.

## Permanent external dependency approvals


### Optional collective approval of external addresses

The Arbitrum founding Safe alone enables delegation. In **Governance → Safe actions**, use **Enable or disable collective external address approvals** if seats 1 through 100 are all eligible. Otherwise choose **Enable collective address approvals with 100 eligible seats** and supply any 100 distinct, currently eligible seat IDs in ascending order. Both methods enable the same switch. The contract checks those 100 seats at execution. Calling `setDependencyVoting(false)` disables delegation immediately, regardless of membership. Delegation starts off, covers all chains and roles together, and preserves direct Safe approvals.

1. Publish the exact settings for a pool on an active company-approved model. In **New proposal**, choose **Approve external addresses in a pool dossier**, import the dossier and read its external addresses.
2. Review the blockchain, roles, subjects, related addresses and binding contexts. The ballot commits to the model, configuration, complete ordered list and delegation period. The normal sensitive ballot requires 100 eligible members, seven days of voting, seat and capital quorums of 60% and 40%, a majority in both counts and a 48-hour execution delay. The founder-only factory ballot cannot register addresses.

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

The public [Governance Solidity tests check](../../../.github/workflows/factory-runtime-layout.yml) runs the founder threshold, membership tolerance and multichain exposure regressions when a pull request changes contract sources or vendored Solidity dependencies. For other changes it reports that the tests do not apply. The tests run offline and the runner keeps its compiler outputs for the duration of the job.

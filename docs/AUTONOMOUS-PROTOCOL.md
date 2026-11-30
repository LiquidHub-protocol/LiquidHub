# Liquid Hub — autonomous execution, technical governance and bounded safety

Additional internally approved contract families can be received after bootstrap without replacing the Arbitrum Governor, its network module or the existing Source coordinator. The Source Safe approves the exact model and actual chain bindings; an independently finalized storage proof authenticates that approval before the Arbitrum Safe receives and publishes its mirror. Existing models, pool Treasury and protected rights remain unchanged. See the [future-family reception workflow](GOVERNANCE-MULTICHAIN-OPERATIONS.md#company-approved-future-contract-families).

This specification describes the implemented native Standard/EXPOSED, DN and STABLE pool architecture, its shared technical governance, chain-local depositor voting and factory installation from company-published DEX models. It describes source behavior and installation requirements; actual network addresses and activation come from verified deployment receipts.

## Authorities and sealed instances

Each pool seals its code, asset bindings, accounting destinations, commission basis and execution graph before opening. A new version can introduce a different strategy without rewriting an existing instance. Only the installed typed parameter interface remains adjustable through depositor votes. Emergency/protection controls, the admission ceiling and bounded bounty policy remain separate Safe powers.

Technical governance has a closed action vocabulary: technical orientation, feasible accepted and funded development, reviewed catalogue/network publications, exact instance authorization and security-motivated pool retirement. Membership admissions and exclusions instead follow objective contract rules without admission ballots. It cannot issue arbitrary calls, change company economic rights, change bounty amounts/caps or seize user principal. A separate founder voting wallet holds one permanent seat and one vote, without a casting vote or mandatory Safe signature for collective execution. The Safe retains its reserved security and publication powers and cannot cast that vote.

The company retains its independent manual publication/installation lane. The founding Safe alone publishes internally validated DEX contract families, factories and models. Members authorize exact pools from active approved models and may admit assets and supported EVM network packages through their remaining typed ballots. There is no member vote to add DEX implementation code or an external strategy program. The company creates/registers a missing local Safe once. The Safe can approve external dependencies in advance. Each pool proposal is checked against the registered dependencies for its exact model and configuration. A new dependency needs a one-time approval by the Safe or, when explicitly enabled, a sensitive collective vote. Suspended dependencies are refused. When every required dependency is already approved and active, the founder or the collective can use the same factory process without another Safe signature for those addresses. For the launch models, capacity beyond measured primary-market depth requires a separate qualification by the Safe on the pool’s blockchain. Company-Safe factory/model retirement and collective protection preserve usable routes; its Safe quarantine expires after ten days and cannot be renewed for the same canonical version. Remote admission additionally requires constructor provenance, an independently verified finality policy and authenticated messaging, as specified in the [multichain workflow](GOVERNANCE-MULTICHAIN-OPERATIONS.md). An incompatible custody family or arbitrary call cannot bypass the received protected templates. Any public executor may install, resume and complete an authorised compatible suite. Initial bootstrap has its own one-time authority and ends when the Governor is sealed.

A governance retirement or a lower voted deposit ceiling requires five other active pools on the same blockchain. Each must be able to accept its minimum deposit, including the effect of queued deposits and current market capacity. A paused pool or one reserved for retirement cannot count. The destination registry checks this at execution. Governance may raise a ceiling within its approved bounds even when fewer than five pools are available. The Safe may close a dangerous pool below that floor for an attributed safety reason. Retirement blocks new investment, preserves refundable queued deposits, maintenance and exits, and completes when the pool is empty. Removing a UI listing does not disable an on-chain deposit function by itself.

## Public execution and dependencies

The first mint is public, not reserved to the company or principal bot. Both native families expose deterministic price/strategy checkpoints, queued-deposit processing, canonical rebalances, progressive swap chunks/completion, collection and compounding. DN also exposes ordinary hedge adjustment and urgent HF repair. Low-level transfers, borrowing and swaps stay inside the authenticated internal graph; public callers cannot choose arbitrary asset receivers or strategy calldata.

Keeper priority windows remain in the bot policy for eligible strategy/rebalance/ordinary hedge work; the principal bot waits and takes over if no keeper acts. Urgent HF repair does not wait. Deposit processing and compounding are not given an additional priority delay. Operators supply their own RPC and gas. Third-party liquidity, fresh oracles and chain execution remain necessary; a public function is permissionless to call, not a guarantee that every market condition permits it.

DepositorVoting, the technical electorate and the frontend are not availability gates for routine pool maintenance or urgent repair. Eligible users can interact through verified explorer/CLI interfaces if the frontend is unavailable. Membership and share histories are authoritative on-chain; PostgreSQL projects content, notifications, tools and discovery, not pool authority.

## Depositor parameters

One local voting contract serves compatible pools on each chain. Each wallet receives one voice in a pool after seven continuous days of positive invested shares, independent of its amount and technical membership. Every share mutation synchronously journals the new balance; reaching zero resets maturity. Public bounded maturity processing prepares the immutable electorate.

A ballot changes one setting in one pool: 24-hour notice, seven-day vote, quorum `ceil(30% × electorate)` with minimum two expressed votes for at least two eligible wallets, majority of For over Against, then 72-hour notice and a fixed fourteen-day execution window. Execution is public without a Safe signature. Target revisions, pending-slot restrictions and rejection/reproposal rules prevent stale or conflicting changes.

| Parameter | Standard WETH/USDC | DN WETH/USDC |
| --- | --- | --- |
| Minimum edge | 200–500 bps, step 50; initial 300 | Same |
| Rebalance cooldown | 2–8 hours, step 2; initial 4 | 4–12 hours, step 2; initial 8 |
| Learning influence | 1,000–2,500 bps, step 500; initial 2,000 | Same |
| Maximum skew | 2,000–4,000 bps, step 500; initial 4,000 | 1,500–2,500 bps, step 500; initial 2,500 |
| Operational HF target | Not applicable | 1.80–2.40, step 0.10; initial 2.00 |

DN uses a fixed 1.50 reference and a voted cushion of 3,000–9,000 bps. **Repair remains fixed at HF 1.40**, outside both votes and Safe setters. Coupled stress and actual Aave limits still apply; changing a target does not instantly transfer assets. `tailRiskBps` and ordinary hedge-adjustment timing are not voted. Stable requires its own calibrated four-setting domain and separate admitted stable-pair proof; the tooling does not constitute admission of a stable model.

## Bounded Safe controls

The company establishes the multisig; deployment does not block on signer-count/threshold inspection. Possession of the Safe does not grant a general override after sealing. Calls and effects are visible on-chain.

| Power | Envelope |
| --- | --- |
| Emergency deposit block | Safe-only, no expiry, until explicit Safe resumption; hidden from investment listings while position tracking, refunds and exits remain available. |
| Optional timed inflow pause | 1 hour–7 days; expiry or Safe early resume; cannot replace a persistent block. |
| Withdrawal incident pause | 1 hour–48 hours; at least 24 hours of normal withdrawals after expiry/early resume before reuse. |
| Installed relay/borrowing/revenue incident controls | Time-bounded, safety-checked paths; repayment and urgent HF recovery retain their dedicated routes. |
| LP/oracle protections | LP slippage 50–500 bps, deviation 1–1,000 bps, freshness 3,600–172,800 seconds; no oracle-address replacement. |
| Optional TWAP/MEV overrides | Installed bounded controls, at most 48 hours and a 24-hour reuse gap; mandatory oracle, sequencer and accounting checks remain enforced. |
| DN protections | Bounded hedge slippage/deviation; no concurrent Safe setter for the depositor-voted HF cushion or immutable repair/reference HF. |
| Foreign-asset rescue | Active incident and fixed destination only; pool assets, accounted fees and protected reserves are excluded. |
| Safety closure / exit-only | Irreversible block on new investment; canonical LP/DN closing paths and users' own withdrawals remain. |
| Bounty policy | Safe may adjust source rewards and daily caps, and governance-maintenance rewards, within immutable envelopes. Governance votes cannot change them. |

A withdrawal pause provides a response window; it does not repair immutable code. Repeated extensions cannot become a permanent freeze. A compromised multisig can still exercise its defined powers, which is why those powers and limits are disclosed.

## Commissions, shared Treasury and rewards

There is one pool-commission Treasury per blockchain, shared by multiple pools/assets. SwapTreasury is a separate swap-service contract. Commission amounts derive from generated fees, not discretionary withdrawals of user principal. The company's `adminWithdraw(amount,to)` can take distributable USDC without a monthly/lifetime ceiling; protected bounty budgets, unsettled accounting and users' rebate entitlements are excluded. Events, conversion receipts and withdrawal history provide the public trace without a company-authored history prerequisite.

Five percent of actual USDC receipts funds protected maintenance/conversion reserves: 4% for the originating source and 1% for shared local USDC conversion work. Sources cannot spend each other's maintenance reserve. Governance maintenance additionally reserves at most 0.5% of new USDC revenue until its reserve reaches 20 USDC. This is an allocation on receipts, not a promise to retain the same percentage of a balance after valid rewards have been paid. Voluntary bounty funding is reserved separately; it is not counted again as fresh commission revenue.

A due, valid eligibility check on an active external member starts at **0.04 USDC**, payable once per six-hour UTC window across all Arbitrum pools. An actual external-seat exclusion, ballot finalization, execution of an adopted decision, resolution of a collective challenge, objective invalidation of an opened proposal, or completion of outstanding attendance accounting starts at **0.05 USDC**. These six transitions share one category. Each of the two categories has **50% of the global limit** per UTC day (1 USDC initially). The global and per-keeper limits start at 2 and 0.50 USDC respectively and apply over both UTC days and rolling 24 hours. Gradual refill, 30-second payout spacing and globally deduplicated work keys limit repeat claims. Proposals, admissions, voting and deployment carry no separate governance bounty. Unavailable rewards create no debt and execution remains open. See the [seven eligible keeper actions and adjustment bounds](KEEPER-GUIDE.md#governance-keeper-work).

Public fee conversion uses the sealed asset route, fixed USDC destination, oracle floor and input/cooldown limits. Native wrapping checks the actual receipt. USDC remains in its own chain Treasury; no commission bridge or forwarding is installed. Eligible actual conversions receive a reserve-funded bounty, initially 0.50 USDC, at most 2 USDC per UTC day and rolling 24 hours, with at least six hours between rewards and output of at least 100 times the reward. Reward unavailability never blocks conversion. Failure of one route does not permit a caller to redirect assets.

After Treasury sealing, general installation setters are closed (`installer()` is zero). The founding Safe can call `installCompanySource` for a new complete source under actor, asset and sealing checks; its economic beneficiary has no generic configuration authority. Approved factory installation authenticates the Catalogue's staged instance, source actors, rebate and asset policies before sealing the new source. Existing sources/routes cannot be remapped. Shared Treasury library addresses may differ from new pool library addresses; their actual links are exported independently.

## Member benefit and public information

Technical members can use saved scenarios, comparisons, custom dashboards and quota-limited reports. Their fee rebate is computed from **that pool's installed `TAUX_PRELEV_BPS` minus 200 bps, floored at zero**. Mutualized LP positions remain unchanged. The escrow settles eligible complete collection periods through historical on-chain membership, so a current membership flag does not retrospectively discount unrelated fees. Premium eligibility does not restrict ordinary risk information, deposits, withdrawals or maintenance.

Home `/governance` hosts proposals, technical ballots, applications, discussions and public actions; its `/governance/charter` explains the rules and benefits. App governance links lead to Home; `/dashboard/member-tools` hosts member tools and `/dashboard/votes` hosts the separate depositor ballots. A connected member sees cumulative missed technical votes and remaining allowance. Notifications are in-app/home and through X/Twitter, Instagram, Discord and Farcaster, with 24-hour/6-hour reminders for members who have not voted. No email collection is required. Public yield statistics are historical observations, not personalized investment recommendations.

## Installation, licensing and validation

Use the [deployment runbook](../pools/governance/ARB/README.md), [library inventory](LIBRARY-DEPLOYMENT.md), [public governance guide](GOVERNANCE-PUBLIC-GUIDE.md) and [operations guide](../governance/keeper-bot/README.md). Bootstrap Treasury sealing precedes individual pool seals and typed Governor registration; factory installation follows the separately adopted model/instance decisions.

BUSL-1.1 core licensing, its 2028-08-21 change date and GPL-2.0-or-later successor remain governed by the public repository's [LICENSING.md](https://github.com/LiquidHub-protocol/LiquidHub/blob/main/LICENSING.md). The bounded official-governance factory grant permits public/nonmember executors to instantiate admitted official templates; it does not authorize arbitrary forks outside that grant. MIT integration interfaces and automation have their own stated licence.

Production interaction with official deployments is permitted under the Additional Use Grant, including public keepers that are not governance members. The grant also covers exact official instances authorized and created through the admitted factory, without an individual company licence or loss of operating rights when an executor leaves governance.

Unit, fuzz/invariant, native fork, calibration, measured gas, source parity and deployment receipts are distinct evidence. Compile both native projects with at least 2,048 bytes of EIP-170 headroom per deployed contract/library. A successful source test or structural preflight does not establish market profitability. The initial USDC/USDT0 STABLE suite has its own received calibration and joins EXPOSED/DN in the direct bootstrap. All three sources and rebate escrows are installed before the shared Arbitrum Treasury seal, and all three first mints are public before governance opens. Further STABLE factory instances need founder Safe model publication and an exact instance vote; bootstrap does not authorize arbitrary stable pairs.

## Admission capacity and external liquidity

The existing PauseController carries an admission ceiling, initially USD 5 million unless the installation selects another qualified value. After sealing, only the Safe may change it, within USD 50,000 to USD 1 billion. This administrative envelope does not qualify liquidity at its upper bound. The Vault checks oracle NAV plus all pending capital in constant time before accepting a new deposit. Appreciation may exceed the nominal ceiling; lowering it never cancels accepted deposits or blocks refunds, exits or position maintenance.

The principal bot and public keepers share the same guarded progressive routes. Configured direct venues precede last-resort Velora. External tranches retain canonical direction/cycle/reversal budgets, fixed receivers and executors, deadlines, exact input consumption, oracle minima and measured net output. Executable quotes are simulated in the complete module context, then the final calldata are simulated again. DN can use its installation-pinned WETH/USDT0/USDC bridge for ordinary hedge adjustment. HF repair has no Velora dependency or gas-price ceiling and keeps the critical RPC cascade.

A capacity claim needs complete mint/rebalance/hedge/withdrawal evidence at stated blocks and sizes, with idle RM/LP assets at most 1%, cycle NAV loss at most 1% after the modeled shock and DN HF at least 1.25. An isolated quote or a successful timeout withdrawal does not qualify a TVL. External market configuration can independently prevent new loans; it must be rechecked before opening a DN pool.

The client attempts an ordinary-sized direct tranche after larger direct tranches are rejected. Residual API routing may briefly prefer a size/profile that actually executed; it still re-simulates every quote with the current oracle floor and retries greater depth after eight successes. A rejected finalization price post-check is deferred for one minute instead of submitting a transaction known to revert. Each retry re-enters HF safety, keeps the existing active-cycle bounds and preserves timeout recovery. Waiting does not bypass a persistent oracle deviation. Ordinary native hedge corrections may use at most sixteen pieces; their rounded-up oracle floors cover the unchanged whole-order floor. Emergency HF repair does not use these optional API routes.

## Persistent Safe protection against new deposits

Every launch pool (EXPOSED, DN and STABLE) and every official factory instance retains a chain-local, immutable Safe authority to call `PauseController.pauseInflows()` without a deadline or renewal requirement. It stops both incoming deposits and processing of queued deposits, including a first mint. `emergencyDepositsBlocked()` exposes this state; `EmergencyDepositBlockChanged` records each change. Only `unpauseInflows()` by that Safe lifts the block; a vote, activation or an installer cannot clear it. Repeating the block is harmless, and it remains callable regardless of other pause/lifecycle states.

This independent emergency path protects prospective depositors from an undetected bug, malicious intent or compromised governance. It adds no upgrade, principal-transfer or withdrawal-freeze authority. App investment listings and the sitemap omit a blocked pool using fresh contract reads independently of its database listing status. An unavailable configured controller also fails closed for investment discovery. Existing users retain direct position pages, pending-deposit refunds and withdrawal routes; contract/source/history transparency is preserved. An explicit read-only exit inventory is not a deposit permission.

Withdrawal pauses remain separate: at most **48 hours**, then at least **24 hours** of normal withdrawal availability before reuse; an early withdrawal resumption starts that recovery window. Expiry or resumption of withdrawals never clears the persistent deposit block. Normal accounting, cooldown, oracle and debt-settlement checks still apply. Public checkpoints, eligible rebalances, compounding and guarded hedge maintenance remain available under their existing rules. This reversible protection does not activate permanent exit-only mode or close the LP strategy.

`pauseInflowsFor(duration)` remains an optional **one-hour to seven-day** timed stop. It cannot downgrade a persistent block. `unpauseInflows()` cannot bypass an active withdrawal pause or permanent exit-only. Public unsigned calldata can be prepared with `cast calldata "pauseInflows()"` or `cast calldata "unpauseInflows()"`, targeting the pool's published PauseController. Signing remains with the Safe.

See [Permanent external dependency approvals](GOVERNANCE-PUBLIC-GUIDE.md#permanent-external-dependency-approvals): approvals are permanent per chain and role, reused across pool instances; live safety checks and Safe emergency powers remain.

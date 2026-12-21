# Public technical-governance keeper

This Node package executes the same guarded public maintenance functions as the internal runner. It does not require governance membership, a company database, private APIs, AWS access or a Solidity build. Each operator supplies their own RPC and wallet. Technical votes are never cast automatically.

## Setup and simulation

Use a supported Node.js LTS release on macOS or Debian. Install this package's declared dependencies locally:

```sh
npm install --ignore-scripts
node contract_commands.js help
```

Obtain and independently verify the official public manifest, including chain, contract addresses and runtime hashes. `deployments/manifest.sample.json` contains zero addresses and is not a usable deployment. Keep a configured manifest outside the checkout if it also contains operator settings.

Set `GOVERNANCE_RPC_URL` and `GOVERNANCE_MANIFEST` in the operator environment, then simulate one cycle:

```sh
node automation/runner.js --once
```

No signing key is needed for simulation. With `GOVERNANCE_PRIVATE_KEY` set, explicit `--send` authorizes transactions:

```sh
node automation/runner.js --once --send
```

Without `--once`, the default interval is 1800 seconds. `GOVERNANCE_INTERVAL_SECONDS` can change the cadence; the minimum runner interval is 60 seconds. Each cycle scans the full on-chain population in bounded pages at one block and sends only simulated useful transitions. Local depositor-vote maintenance is optional through the manifest and does not receive a separate bounty.

Bounty eligibility, repeated-work deduplication, global/day/address limits and available reserves are enforced by the contracts. A faster polling interval does not authorize more paid work. Empty reward budgets never disable the underlying public action.

## Signing state

All processes using the same signer on the same chain must share `GOVERNANCE_STATE_DIR` or `KEEPER_STATE_DIR` on **one host**. The default is `~/.liquidhub-keeper-state`. Retain it across restarts. The runner locks that signer, re-simulates under the lock, durably records signed bytes and reconciles uncertain transactions before signing more work. This is a local process lock, not a distributed multi-host lease. Prefer a dedicated executor key and stop the old host before moving its key and state.

Keep private keys, credentialed RPC URLs, `.env` files, signed journals and state out of source control. The package does not bundle or solicit a company signing key.

## Factory support

`GOVERNANCE_FACTORY_MODELS_FILE` may point to a secret-free `{ "models": { "modelId": templateBundle } }` file containing the received native creation prefixes and proofs. Exact configuration is obtained from the on-chain Catalogue. The runner can start, resume and finish authorized instances; it cannot admit new models, change templates or substitute arbitrary contracts. Missing factory bundles do not stop governance maintenance.

The complete factory build/template/calibration tools live in the public repository's `pools/factory/ARB` project. The `test-fixtures/factory` directory in this package contains an unchanged CLI/ABI copy solely for the cross-CLI signing regression test. It is not a second deployment toolchain.

## Remote-chain proof jobs

For a received remote chain, `GOVERNANCE_MULTICHAIN_JOBS_FILE` can point to a validated proof-job packet. The runner accepts only its fixed proof and checkpoint commands; it does not vote, approve external addresses or publish a new DEX family. Native-fee relays remain disabled unless the operator explicitly sets `GOVERNANCE_MULTICHAIN_RELAY=true`, and `GOVERNANCE_MAX_RELAY_FEE_WEI` caps their combined native value per cycle. Without a job file, local governance maintenance continues; remote proof delivery requires a separately configured operator or keeper.

## Tests and license

```sh
npm test
```

The tests include state transitions, complete pagination, signer locking, crash reconciliation and concurrent manual-CLI/runner nonce allocation. They run without private checkout paths. On macOS the signer identity check needs permission to read process metadata; an execution sandbox denying `ps` can prevent lock tests from running.

Keeper JavaScript, automation, commands and tests use the MIT license. Production contract creation remains within the official factory/model Additional Use Grant described in the repository's `LICENSING.md`; any public executor can use that grant without becoming a governance member.


## Funded fee-rebate settlement

After ordinary governance maintenance, the runner can settle funded commission periods without claiming on behalf of their users. Discovery uses confirmed ExposureRecorded events from the authenticated journal, including historical holders and the permanently burned shares. Its in-memory projection rebuilds after restart/reorg; it never determines membership or claim amounts.

Each cycle scans at most four pages of 5,000 blocks, checks sixteen holder/source pairs round-robin and sends at most **two useful settlements of 32 periods each**. Source, escrow, collector and Treasury bindings are rechecked under the shared signer lock. No-op/unknown history sends nothing. There is no new bounty and no automatic claimFor call. Use GOVERNANCE_REBATE_LOG_BLOCKS=1..50000 to fit RPC log limits, or GOVERNANCE_REBATE_SETTLEMENT=false to disable this optional gas expenditure.

For a remote funded lot awaiting identity evidence, the runner reports a `proofRequest` containing the wallet, escrow and lot. Run the [public proof preparer](../../docs/GOVERNANCE-MULTICHAIN-OPERATIONS.md#source-exposure-or-membership-period) and follow each packet on its specified chain. The keeper resumes settlement when both historical identities and the period decision are established.

A long backlog can need several cycles; restarting rebuilds discovery from the verified deployment block. Retain the normal public user settlement/claim path. Measure actual receipt gas before expanding coverage: these bounds limit work, rather than promising free or immediate settlement for every holder.


## Public validity and attendance maintenance

The runner also checks objective validity, resolves completed collective scope challenges, and settles cancellation attendance in pages of 32. It finishes all required exposure pages before membership observation. It never votes, supports a challenge or funds development on a member’s behalf. Expired unused project commitments can be refunded only to their original sponsor, with no bounty. Rewards use the existing transition keys, reserves and Safe-controlled caps; repeated/no-op calls cannot reset them, and an empty bounty budget never blocks the contract action. Company manual installation is a separate founding-Safe permission, not a keeper right.

## Objective pool observations

The runner checks received Registry pools for fixed positive safety predicates, observing only when the on-chain interval is due. It does not vote or earn a new bounty for observation. Historical LP principal proof preparation is read-only and remains a separate explicit action; see [the public incident guide](../../pools/governance/ARB/OBJECTIVE-INCIDENTS.md). No company declaration or failed RPC call replaces proof.

## Admission FIFO and personal recovery

The internal bot targets a 30-minute cycle and gives public keepers one minute of priority. Operators choose their own cadence. At startup, after a membership revision or every six hours, the runner reads the full membership inventory. On intervening cycles it calls `GovernanceMembership.pendingExclusions(offset)` (read-only CLI command `members/pending-exclusions`) at a single pinned block, starting at offset 0 and advancing by 16 until the returned external-seat count is covered. It returns addresses due for exclusion, the count and addresses due for a regular refresh. An unavailable read never proves ineligibility.

The runner submits expired tolerance and five-miss records first with `members/observe-batch` (up to 16 wallets). Each submission is simulated and checked again on-chain. No fee is paid for polling. Regular valuation remains due every six hours. Two complete low observations six hours apart can confirm all six hours of tolerance. Keep them within seven hours of each other and use finalized evidence for every attached chain. See the [membership and founder rules](../../docs/GOVERNANCE-PUBLIC-GUIDE.md). No keeper casts votes or chooses which seat to exclude.

The runner advances the canonical admission FIFO in bounded pages of 32, admitting at most one qualified wallet per transaction without an admission vote or periodic quota. It refreshes deferred candidates without inventing a zero balance. For ballots it prepares seat and financial snapshots before voting starts; no admission, snapshot page or no-op earns a governance bounty. Governance control rewards share one key per six-hour UTC bucket and have global, per-keeper and per-category caps; see the [complete bounty limits](../../docs/KEEPER-GUIDE.md#initial-bounty-amounts-and-shared-limits).

An external member can pre-register personal recovery (seven-day maturity), then the recovery address can request a qualified consenting replacement (seven-day notice). The runner only completes a matured request whose owner, epoch and qualification remain valid; it never registers a recovery address, chooses a replacement or requests recovery. Use members/recovery-read, members/recovery-configure, members/recovery-request, members/recovery-cancel and members/recovery-execute for explicit personal operations. The founder seat is outside this procedure.

A proposal must retain its objective conditions at opening, quorum-valid technical finalization and attendance closure. Advisory polls and ballots without quorum create no sanctionable absence; the immutable five-miss rule remains for valid technical decisions. The interval between openings by a seat is thirty days and survives rotation. All economic and emergency Safe controls remain outside governance votes.

## Objective admissions and seat/capital double majority

Governance opens with at least three eligible seats, including the permanent founder seat. Binding technical ballots require **100 eligible seats**. Admissions and advisory Orientation consultations remain available below that threshold. No KYC or proof of human uniqueness is required; one admitted address has one seat, and different addresses can belong to one person.

Binding decisions need two majorities: more For than Against in the seat count **and** in matured net invested capital. Ordinary quorums are **40% of eligible seats and 25% of external capital**; sensitive quorums are **60% and 40%**, rounded up. Abstentions record attendance but meet neither quorum. A contrary majority in either count rejects; a tie without a contrary majority authorizes nothing and follows reconduction. The founder has exactly one seat vote and **zero financial weight**, even if its separate voting wallet has positions.

Financial weight is the lower of matured credited principal and current net position value at a common immutable reference boundary; DN debt is deducted. Capital increases need their own sampled J0/J7/J14 sequence. A fixed target matures at a time: later increases may wait for the next cycle and never inherit earlier age. Withdrawals reduce the available matured amount immediately; profits alone create no new matured principal. The journal records revisions at every position movement and complete quote, so same-block changes cannot rewrite an earlier snapshot. Invalid or stale valuations defer a new binding ballot; they never become invented zero values.

ElectorateSnapshots creates **GovernanceCapitalSnapshots automatically** during DeployTechnicalGovernance. No separate creation command or pool library is needed. The deployment manifest exports its authenticated address from `ElectorateSnapshots.capitalSnapshots()`, along with its source, ABI and runtime hash. Public preparation processes at most 32 seats per transaction; the full seven-day voting period begins afterward. A binding cancellation review reuses the original weights, 60% seat quorum and 40% capital quorum.

Resignation or financial exclusion preserves the known seat’s cumulative missed votes for thirty days; rotation and readmission cannot immediately reset them. Five misses impose the existing thirty-day wait. New, unrelated wallets cannot be identified as the same person.

The two-count design limits an isolated large depositor and unfunded wallet multiplication. A sufficiently financed participant can still control several seats, and a large opposing capital position can block adoption. The system makes no guarantee of one human per seat. Protected company economics, founder seat, Safe emergency powers, bounty settings and the separate depositor-vote rules are unchanged.

### Public ballot preparation

Public electorate pagination resumes a preparation already initialized by the normal ballot-opening action. Call `proposal/open-next` first when the proposal is ready; `electorate/process` cannot initialize an unsupported proposal or bypass the pool discussion and author cooldown. The internal bot and public keeper finish the remaining 32-seat pages in the same cycle, reading the on-chain cursor after each confirmation. They stop when the ballot opens, preparation stops advancing or the contract is waiting for a slot or quorum. If an earlier native preparation also lost its 30-minute financial quotes, the scheduled full member scan identifies the eligible seats needing fresh capital data. Confirmed updates are used in the same cycle before a new electorate is counted. Remote ballots still require their authenticated financial reference.

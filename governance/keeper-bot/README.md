# Public technical-governance keeper

This Node package executes the same guarded public maintenance functions as the internal runner. It does not require governance membership, a company database, private APIs, AWS access or a Solidity build. Each operator supplies their own RPC and wallet. Technical votes are never cast automatically.

## Execution deadlines and recovery

Read `proposal/deadline` with the proposal ID and `proposal/read` at the same block. Solidity enforces the [execution windows](../../docs/GOVERNANCE-PUBLIC-GUIDE.md#binding-decision-deadlines). A binding result normally needs finalization within 14 days of the effective voting close. After the 48-hour notice, the execution budget is 7, 14 or 30 days depending on the action. The runner reports `deadlineAlerts` with 72-hour and 24-hour urgency, the stage, remaining seconds and the absolute cutoff. These are current cycle observations. They grant no authority.

For a tied pool authorization, check the current ballot ID before calling `restart-tied`. One repeat vote may open from day 30 and strictly before day 37 after the first opening. The queued proposal inherits this deadline until it opens. The runner reports this stage as `pool reopening`. A second tie immediately ends the reservation. Record expiry only on the current proposal and leave the earlier tie in history.

At or after the cutoff the runner requests `proposal/invalidate` to record expiry, including during an unresolved review. Anyone can do this. Use `instance/deadline` for the separate start or completion clock. A relay cannot reset a deadline. Use `gateway/retirement-progress` with the decision ID to distinguish an unsent order from a pending receipt. The keeper simulates cancellation of unused reservations. A dispatched order requires authenticated destination evidence, even after expiry.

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

A proposal must retain its objective conditions at opening, quorum-valid technical finalization and attendance closure. Advisory polls and ballots without quorum create no sanctionable absence; the immutable five-miss rule remains for valid technical decisions. Read `nextTechnicalOpening(seat)` at the snapshot block for each queued proposal. Seat 1 retains the ordinary interval outside the factory. A return below 100 live mandates restores the founder route for new factory proposals only. An earlier founder ballot invalidated at 100 cannot resume. The 30-day interval survives rotation and applies to different collective projects and tied repeats. The contract can return zero for a different required step in the same verified pool dossier after execution, or on the founder-only factory route. Never add a local 30-day timer. Continue checking discussion times, proposal validity and electorate readiness. All economic and emergency Safe controls remain outside governance votes.

## Objective admissions and seat/capital double majority

For collective model protection, the keeper checks `GovernanceMembership.hasBindingElectorate()` on the same block as the pending request. It can process the count only with at least 100 eligible members. It never gives support. The completed electorate also needs at least 100 eligible seats and a strict majority of matching approvals within 24 hours. Active protections keep their ten-day expiry after a drop below 100. Emergency Safe controls remain available independently.

Each technical fingerprint, including its aliases, allows at most two non-overlapping starts in any rolling 90 days. A new round needs a distinct incident and fresh approvals. The keeper cannot renew a hold or replay evidence. A recurrence in the same category requires verified recovery of the same pool after the prior start, then newer, different evidence. See [collective model protection](../../docs/GOVERNANCE-PUBLIC-GUIDE.md#who-can-start-collective-model-protection) and [installation deadlines](../../docs/GOVERNANCE-PUBLIC-GUIDE.md#binding-decision-deadlines).

Governance opens with at least three eligible seats, including the permanent founder seat. Binding technical ballots require **100 eligible seats**. Admissions and advisory Orientation consultations remain available below that threshold. No KYC or proof of human uniqueness is required; one admitted address has one seat, and different addresses can belong to one person.

Binding decisions need two majorities: more For than Against in the seat count **and** in capped financial weight. Prepared development requires **40% of eligible seats and 25% of capped external capital**. Sensitive collective decisions require **60% of eligible seats** and the **financial rate recorded for the ballot** (initially 40%). Both thresholds round up. Abstentions record attendance but meet neither quorum. A contrary majority in either count rejects; a tie without a contrary majority authorizes nothing and follows reconduction. The founder has exactly one seat vote and **zero financial weight**, even if its separate voting wallet has positions.

**Sensitive financial quorum.** Only the company Safe on Arbitrum can schedule a rate from **33% to 50%** inclusive (3,300–5,000 basis points). The initial rate is **40%**. The founder’s voting wallet has no authority to change it. The governance overview displays the current rate and any pending notice. The new rate takes effect automatically seven days after the announcement transaction. No keeper or second signature is required at the deadline. The Safe may cancel a specific notice before it takes effect. An outstanding notice cannot be overwritten. Any replacement starts a fresh seven days.

The contract freezes the sensitive rate at the start of electorate preparation, before processing the first page. Extensions and cancellation challenges keep that value. A challenge concerning a development proposal uses the original snapshot’s sensitive rate even though the development ballot itself requires 25% financial participation. Direction polls and separate depositor votes have no financial quorum. The seat counts, $5,000 cap, majority rules and 72-hour extension criteria remain unchanged.

Read the verified Arbitrum journal with `quorum/read`. The output is `[currentBps, pendingBps, effectiveAt, changeId]`. The last three fields are zero when no change is pending. The following examples prepare unsigned Safe calls. Replace the sample change ID with the exact ID returned by the journal. Only the Safe may execute them. The keeper never signs these calls.

```sh
node contract_commands.js quorum/read --manifest deployments/verified.json --rpc "$GOVERNANCE_RPC_URL"
node contract_commands.js quorum/schedule --manifest deployments/verified.json --args '[3500]'
node contract_commands.js quorum/cancel --manifest deployments/verified.json --args '["1"]'
```

**Financial voting weight is capped at $5,000 per external seat.** The contract sums eligible holdings across pools and chains, deducts DN debt and takes the lowest of matured credited principal, net position value at the common reference boundary and $5,000. It applies the cap once before summing the electorate, calculating quorum and counting votes, including a cancellation challenge. Deposits, eligibility, actual balances and rebates are unchanged. A person qualifying multiple wallets may accumulate more financial weight than a single capped seat.

For example, with 98 external members at $600, one at $100,600 and the founder, total voting weight is $63,800. If the largest investor is absent, the other 99 seats can represent $58,800. At the initial 40% rate, the sensitive ballot requires $25,520 of represented voting weight.

With 90 external members at $600 and nine at $10,000, the nine together count for $45,000. The founder adds one seat and no capital. If the 90 members and the founder vote in favor and the other nine do not vote, 91 votes represent $54,000 of $99,000 (54.55%). Both participation thresholds are met, so the ballot needs no 72-hour quorum extension.

**Counting absences.** Five counted absences end an external mandate. Only missed collective decisions subject to attendance and actually executed can count. A vote for, against or abstaining records participation. A ballot without quorum never adds an absence, even after an extension. The founder is exempt.

Count at most one absence per seat in any rolling 30 days. The interval starts when the last attendance page settles on-chain and the count increases. A ballot can add another absence only if its final deadline, including any extension, is at least 30 full days after that settlement. Earlier closes are permanently exempt, even if processed later. An exempt ballot never restarts the interval. This rule spans authors, pools and chains. Wallet rotation and readmission with carried absences preserve the window.

At three and four counted absences, the dashboard shows the last recorded absence and the earliest qualifying ballot deadline in UTC. If the third absence is recorded on 10 March at 12:00 UTC, the fourth requires a ballot closing on or after 9 April at 12:00 UTC. At least 60 full days must separate the third and fifth records. Delayed processing can extend this period. The 90-day activity deadline and financial eligibility remain independent. A voluntary confirmation never substitutes for voting or resets the counter.

For a consistent read, call `GovernanceMembership.membershipEpoch(seat)` and `GovernanceCapitalSnapshots.attendanceStatus(seat, epoch)` at the same confirmed block. The latter returns the count, `lastCountedAt` and `nextEligibleClose` in Unix seconds. Zero timestamps mean no applicable date. The contract uses `technicalClosedAt` for the whole order. Processing an individual seat in an unfinished batch does not change the displayed count or dates.

**External seat activity.** Before 90 days elapse after admission, the current voting wallet must either vote on a governance ballot (an abstention or a cancellation vote counts) or call `GovernanceMembership.confirmActivity()`. The Home pages Join governance and Public actions show the deadline and provide the button. Read `activityUntil(seat)` in Unix seconds. A successful confirmation starts a fresh 90 days even if the ballot later fails. It never resets missed votes, restores financial tolerance or changes the electorate of an open ballot. A wallet change carries the deadline forward. A deposit, observation, keeper, company or Safe cannot confirm for a member. The founder is exempt.

At the deadline the seat is ineligible. A public observation records removal (reason 4 for inactivity). A returning member must apply and qualify again. When at least 100 mandates drop below that threshold after confirmed departures, only the existing founder factory exception can resume. Collective binding decisions still need 100 eligible seats. The $5,000 weight cap is per external seat across all pools and chains. Active holders can still choose to confirm and abstain, so quorum is never guaranteed.

**Late quorum on sensitive collective ballots.** If the first vote satisfying both quorums lands in the last 24 hours of the original seven days, the deadline becomes exactly 24 hours after that vote. This applies when the last threshold reached is either seats or capital. Later votes cannot reset it. This window and the 72-hour near-quorum extension are mutually exclusive. Neither changes the electorate, recorded votes, weights or thresholds. Founder-only factory ballots and cancellation votes keep their own deadlines.

Use `TechnicalGovernance.proposal(id).end` for the effective deadline. An extended advisory direction ballot can remain open while an independent binding result is finalised. Conflicting effects and review checks stay in force. Attendance still closes in opening order. The 48-hour execution notice starts at finalisation.

**One automatic 72-hour extension.** At the seven-day deadline the contract extends a collective ballot if every required quorum reaches at least 80% of its target, rounded up, and at least one target is still missing. Orientation uses seats only. Development and sensitive ballots use both counts. With 60 seat votes required, 48 expressed votes and at least 80% of the financial quorum qualify. Abstentions do not help meet these thresholds. The electorate, recorded votes, weights and quorums stay frozen through day ten even if quorum is met earlier. A missing quorum at day ten prevents adoption. A tied result with both quorums met follows the existing tie procedure. Each new round is a separate ballot.

Read `TechnicalGovernance.proposal(id).end` at the current block before voting or finalizing. The opening event gives the initial deadline. The extension requires no transaction. Home and App notify eligible non-voters when the extension begins and issue new reminders 24 and 6 hours before the revised deadline. The founder-only factory ballot, cancellation challenge, collective protection window and depositor ballots keep their separate deadlines.

The reference boundary is immutable. Capital increases need their own sampled J0/J7/J14 sequence. A fixed target matures at a time: later increases may wait for the next cycle and never inherit earlier age. Withdrawals reduce the available matured amount immediately; profits alone create no new matured principal. The journal records revisions at every position movement and complete quote, so same-block changes cannot rewrite an earlier snapshot. Invalid or stale valuations defer a new binding ballot; they never become invented zero values.

ElectorateSnapshots creates **GovernanceCapitalSnapshots automatically** during DeployTechnicalGovernance. No separate creation command or pool library is needed. The deployment manifest exports its authenticated address from `ElectorateSnapshots.capitalSnapshots()`, along with its source, ABI and runtime hash. Public preparation processes at most 32 seats per transaction; the full seven-day voting period begins afterward. A binding cancellation review reuses the original weights, a 60% seat quorum and the sensitive financial quorum fixed at the original snapshot.

Resignation or financial exclusion preserves the known seat’s cumulative missed votes for thirty days; rotation and readmission cannot immediately reset them. Five misses impose the existing thirty-day wait. New, unrelated wallets cannot be identified as the same person.

The two-count design limits an isolated large depositor and unfunded wallet multiplication. A sufficiently financed participant can still control several seats, and a large opposing capital position can block adoption. The system makes no guarantee of one human per seat. Protected company economics, founder seat, Safe emergency powers, bounty settings and the separate depositor-vote rules are unchanged.

### Public ballot preparation

Public electorate pagination resumes a preparation already initialized by the normal ballot-opening action. Call `proposal/open-next` first when the proposal is ready; `electorate/process` cannot initialize an unsupported proposal or bypass the pool discussion and author cooldown. The internal bot and public keeper finish the remaining 32-seat pages in the same cycle, reading the on-chain cursor after each confirmation. They stop when the ballot opens, preparation stops advancing or the contract is waiting for a slot or quorum. If an earlier native preparation also lost its 30-minute financial quotes, the scheduled full member scan identifies the eligible seats needing fresh capital data. Confirmed updates are used in the same cycle before a new electorate is counted. Remote ballots still require their authenticated financial reference.

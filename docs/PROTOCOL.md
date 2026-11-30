# Protocol architecture

Liquid Hub uses autonomous execution for EXPOSED, delta-neutral (DN) and STABLE liquidity pools. Contracts determine eligible strategy actions, and public keepers or the principal bot execute them under the same on-chain protections. The first mint is also public once installation and sealing are complete.

## Pool operation

Each pool seals its code, asset bindings, commission basis, accounting destinations and execution graph. The four-layer `RangeStrategyEngine` computes canonical decisions; pool contracts validate the live oracle/TWAP limits, exact ticks, spending and postconditions. Public execution does not grant arbitrary borrowing, swap calldata or recipient selection.

Queued-deposit processing, checkpoints, eligible rebalances, progressive continuations, fee collection and compounding are public. DN also exposes ordinary hedge adjustment and urgent health-factor repair. The principal bot respects the installed keeper-priority windows for ordinary work, then supplies the fallback. Urgent repair does not wait for those windows.

Users control their own withdrawals and refunds under the contract's accounting and safety checks. A caller cannot redirect another user's entitlement. Explorers and public command-line tooling provide access independently of the frontend. Operators use their own RPCs and gas; fresh oracles, external liquidity and chain availability remain execution prerequisites.

## Technical governance and depositor votes

Technical governance decides within a fixed action vocabulary: advisory direction, feasible accepted and funded technical work, reviewed catalogue/network publications, exact pool configurations and security-motivated retirement. Admissions and exclusions follow objective contract criteria, without admission votes. Governance opens from three eligible seats; binding technical decisions need 100 eligible seats and both the seat and matured-capital majorities and quorums. The founder has one permanent seat and one vote, without a casting vote or a required signature for collective execution. Governance cannot change company economic rights, withdraw user principal or set bounty amounts and daily limits. A governed pool proposal remains discussable before review, but its ballot cannot open until the founding Safe approves the exact published external-address configuration for that instance and model. This review is a real company-controlled dependency, not a certification of third-party services.

Approved factories deploy only received templates and exact configurations authorized by a valid decision. Any public executor can install, resume and complete that suite; governance membership is not required to execute it. New code families and integrations require their own validation and admission.

Depositor voting is separate. One local voting contract per blockchain gives each eligible wallet one voice in the relevant pool, independent of its invested amount. Votes can change only the installed parameter domains; execution is public after the required notices. DN's repair threshold remains fixed at HF 1.40, outside votes and Safe setters.

A governance retirement or reduction in a voted deposit ceiling requires five other pools on that blockchain that are active, unreserved and able to take their minimum deposit. The Safe can close a dangerous pool below that floor for a documented safety reason. Retirement prevents new investment, preserves maintenance and exits, and completes after users have withdrawn. It does not rewrite pool contracts.

## Bounded Safe protection

The Safe has explicit emergency, protection and bounty-policy permissions, constrained by on-chain bounds. It cannot arbitrarily change a sealed strategy, seize user principal, redirect asset destinations or override depositor voting.

The local Safe can block all new deposits and deposit processing without an expiry until it explicitly resumes them. The App hides the investment offer while retaining position tracking, refunds and exits for existing users. This independent safeguard covers missed bugs, malicious activity and compromised governance; it applies to launch pools and all official factory instances. An optional timed inflow pause remains separate. Withdrawal pauses last at most 48 hours and require at least 24 hours of normal withdrawals before reuse; withdrawal resumption never lifts the persistent deposit block. Terminal exit-only mode permanently prevents new investment while preserving beneficiary recovery and the required maintenance. Emergency DN controls retain the fixed repayment and HF protections.

## Commissions and local Treasury settlement

The protocol commission applies to earned LP fees, never deposited principal. Commissions settle into one shared pool Treasury per blockchain; swap partner fees use a separate SwapTreasury on that blockchain. Public conversions use sealed direct/two-hop V3 routes, oracle-derived output floors and actual balance checks. USDC remains in the Treasury on its own blockchain.

Useful conversions and eligible maintenance can receive best-effort bounties. Reserves, per-action checks, cooldowns and spending windows limit payment; an empty budget or failed reward transfer does not block useful execution. Only the bounded Safe policy can adjust bounty amounts and daily limits.

The company can withdraw available USDC surplus without a monthly or lifetime cap, after protected bounty reserves and accrued rebate obligations. Pool principal is outside these commission Treasuries. Receipts, conversions, bounties and withdrawals emit events displayed in the public Treasury histories.

See the [operating specification](AUTONOMOUS-PROTOCOL.md), [Treasury accounting](TREASURY.md), [security controls](SECURITY.md), [governance guide](GOVERNANCE-PUBLIC-GUIDE.md) and [source validation](AUTONOMOUS-TRANSITION-VALIDATION.md).

See [Permanent external dependency approvals](GOVERNANCE-PUBLIC-GUIDE.md#permanent-external-dependency-approvals): approvals are permanent per chain and role, reused across pool instances; live safety checks and Safe emergency powers remain.

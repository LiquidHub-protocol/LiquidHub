# Security Model

## Repository security checks

GitHub secret scanning and push protection are enabled for this public repository,
including generic-pattern and AI-detected secret alerts. Dependabot security updates
are grouped by ecosystem/directory in `.github/dependabot.yml`; development-dependency
alerts are retained for review instead of automatically dismissed.

`Public code security` runs CodeQL on JavaScript/TypeScript and GitHub Actions after
relevant changes reach `main`. It does not run on pull requests or a schedule, avoiding
duplicate scans. Documentation, HTML, CSS and Solidity-only changes do not trigger it.
The single Ubuntu job has a ten-minute timeout and does not install dependencies,
compile TypeScript/Solidity, run Foundry, or contact an RPC. Results are published to
the repository's **Security and quality → Code scanning** page. This is post-merge
monitoring for JavaScript, TypeScript and GitHub Actions. It does not add a required pull-request check.

Before a major release, maintainers should also run **Actions → Public code security →
Run workflow** on the release candidate, review its alerts, and confirm the run succeeded.
Use this manual run to refresh the analysis after a long period without code changes.
Existing keeper tests and the Gitleaks check remain required before merging.

## Sealed execution and bounded emergency authority

Existing pools seal strategy, commissions, bindings, oracle feeds, executor topology and asset destinations before admitting public capital. Linked libraries are part of the implementation and must be verified with the calling contract. The company integrates and initially deploys new code families; instances of an admitted family use the public approved factory after a valid vote. It cannot mutate a sealed pool. A chain Treasury separately closes actor permissions for every installed revenue source and seals each asset policy.

The emergency Safe has three distinct signing addresses and a threshold of two or three. Deployment scripts do not gate installation on a Safe signer/threshold query. Signer addresses alone do not establish human independence. The test suite exercises a real Safe 2/3; deployment checks do not turn the signer count into a condition for public maintenance.

Incident powers are bounded and publicly defined. A separate Safe permission adjusts bounty amounts and daily limits within fixed ranges; neither technical governance nor depositor votes can change them. Incident controls include:

- Persistent deposit protection: the immutable local Safe can block all new deposits and deposit processing without an expiry through `PauseController.pauseInflows()`. Only Safe `unpauseInflows()` can lift it; governance, installers and public executors cannot. The optional timed `pauseInflowsFor` remains 1 hour–7 days and cannot shorten a persistent block.
- Normal withdrawal pauses: 1 to 48 hours, followed by at least 24 hours open before reuse. Early resume does not remove the reuse gap.
- Module, hedge opening and revenue pauses: 1 to 48 hours with a 24-hour reuse gap. Debt settlement and urgent HF repair remain available.
- LP execution slippage: 50–500 bps; oracle deviation: 1–1,000 bps; freshness: 1–48 hours. Installed oracle addresses cannot change.
- Optional TWAP/MEV override: at most 48 hours with a 24-hour gap. Mandatory oracle/sequencer/NAV checks remain enforced.
- DN slippage: 10–500 bps and deviation 1–1,000 bps. The received DN operational HF target is depositor-voted within 1.8–2.4, initially 2.0, with reference 1.5 and repair strictly below 1.4. The Safe cannot change these depositor-voted settings or the fixed repair threshold. Other hedge thresholds, cooldown and minimum useful repayment remain sealed.

Emergency LP burn, DN close/repay/sweep and unrelated-token rescue require their incident predicates and fixed receivers. A terminal shutdown enters irreversible exit-only mode. The Safe cannot migrate assets, choose a principal recipient, reopen the pool or rewrite the strategy. Users retain their own recovery/refund paths under the accounting rules. A short withdrawal pause buys containment time; it cannot repair an immutable contract and is not a repeated indefinite administrative freeze.

## Guarded public execution

The immutable `SecureBotModule` is a direct executor. It does not require Safe module enablement for the operational path. It restricts targets and selectors; direct raw transfer/approval, arbitrary borrowing, user-selected range ticks, routers or destinations are excluded. Public canonical deposits, checkpoints, eligible rebalances, compound, progressive continuation, ordinary hedge correction and HF repair remain guarded by the installed contracts. First mint is public after completed and sealed installation, through guarded processing of a real queued deposit. User withdrawal/recovery always fixes the beneficiary.

The one-minute keeper priority windows and principal-bot fallback remain; urgent HF repair bypasses ordinary timing. Progressive operations preserve cumulative swap budgets and the vault lock. Failure preserves the intact cycle for a retry; cancellation is a guarded recovery operation, never an arbitrary unlock or principal transfer.

## Accounting and market safety

Oracle round validity, age, sequencer recovery and NAV checks reject invalid states. Rebalance eligibility uses the shared on-chain TWAP and fee-growth gate; it never postpones critical hedge/HF repair. Swaps enforce actual spending/output and live oracle floors. Reentrancy guards cover fee receipt and public revenue synchronisation. Source accounting isolates maintenance reserves, carries USDC allocation rounding and protects previously unaccounted receipts from company withdrawal.

Public conversion fixes the installed route and source-volume budget; small tranches avoid unnecessary all-or-nothing conversion blockage. Native fees cannot be extracted by a rescue path. Commission assets are converted to USDC in the shared Treasury of their own blockchain; no commission bridge or bridge bounty is installed. Eligible conversions use the shared chain-wide bounty budget and preserve protected reserves. Cross-chain governance messages authenticate state and decisions, rather than moving pool commissions.

After global governance-policy sealing the standalone company installer is closed. New sources use an authenticated approved-factory installation; already sealed source roles and asset policies cannot be remapped, extended or revoked. Company remuneration is uncapped outside the protected reserves and is visible in on-chain histories; that revenue authority does not grant access to pool principal.

## Verification boundaries

Review source, linked libraries, unsigned installation batches and live settings together. The public repository supports source review and integration. Verify deployment against the live contracts. Private validation covers both pool implementations, SwapTreasury, invariant/security tests, operational archive forks, CLI authority and keeper fallback. Public publication runs keeper JavaScript and secret checks without Solidity/TypeScript builds.

See the [complete operating specification](AUTONOMOUS-PROTOCOL.md), [Treasury accounting](TREASURY.md), [technical governance](../pools/governance/ARB/README.md) and [depositor voting](../pools/depositor-voting/README.md).

## Persistent Safe protection against new deposits

Every launch pool (EXPOSED, DN and STABLE) and every official factory instance retains a chain-local, immutable Safe authority to call `PauseController.pauseInflows()` without a deadline or renewal requirement. It stops both incoming deposits and processing of queued deposits, including a first mint. `emergencyDepositsBlocked()` exposes this state; `EmergencyDepositBlockChanged` records each change. Only `unpauseInflows()` by that Safe lifts the block; a vote, activation or an installer cannot clear it. Repeating the block is harmless, and it remains callable regardless of other pause/lifecycle states.

This independent emergency path protects prospective depositors from an undetected bug, malicious intent or compromised governance. It adds no upgrade, principal-transfer or withdrawal-freeze authority. App investment listings and the sitemap omit a blocked pool using fresh contract reads independently of its database listing status. An unavailable configured controller also fails closed for investment discovery. Existing users retain direct position pages, pending-deposit refunds and withdrawal routes; contract/source/history transparency is preserved. An explicit read-only exit inventory is not a deposit permission.

Withdrawal pauses remain separate: at most **48 hours**, then at least **24 hours** of normal withdrawal availability before reuse; an early withdrawal resumption starts that recovery window. Expiry or resumption of withdrawals never clears the persistent deposit block. Normal accounting, cooldown, oracle and debt-settlement checks still apply. Public checkpoints, eligible rebalances, compounding and guarded hedge maintenance remain available under their existing rules. This reversible protection does not activate permanent exit-only mode or close the LP strategy.

`pauseInflowsFor(duration)` remains an optional **one-hour to seven-day** timed stop. It cannot downgrade a persistent block. `unpauseInflows()` cannot bypass an active withdrawal pause or permanent exit-only. Public unsigned calldata can be prepared with `cast calldata "pauseInflows()"` or `cast calldata "unpauseInflows()"`, targeting the pool's published PauseController. Signing remains with the Safe.

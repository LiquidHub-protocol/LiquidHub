# Treasury fees, reserves and public execution

Each blockchain has one pool-commission Treasury shared by its pools and supported assets. The swap service has a separate SwapTreasury on that blockchain. Commission assets are swapped into USDC on the same blockchain, and the resulting USDC remains in the receiving Treasury.

## Protected reserves and company withdrawals

Five percent of actual USDC receipts funds protected keeper budgets, with carried integer rounding. For a registered pool source, 4% goes to that source's maintenance reserve and 1% to the Treasury's shared USDC conversion reserve. Direct receipts allocate 5% to the local Treasury reserve. SwapTreasury allocates 5% to its own conversion reserve. Voluntary bounty funding is fully reserved and is not counted again as commission revenue.

Governance maintenance separately reserves up to 0.5% of new pool-Treasury USDC revenue until its dedicated reserve reaches 20 USDC. It cannot spend pool maintenance or conversion reserves. Users' funded rebate entitlements remain outside company income.

Bounties consume reserves and later receipts replenish them. The percentages allocate receipts; they do not require an eternal percentage of the remaining balance after valid payments. Sources cannot spend another pool's maintenance budget.

The company may call `adminWithdraw(amount,to)` for available USDC surplus without a monthly or lifetime ceiling. The contract excludes protected reserves. Principal is held by pool contracts, not these commission Treasuries. Receipts, conversions, funding, bounty payments and withdrawals emit events used by the public Treasury histories; a manual annotation is optional context, not the transaction evidence.

## Public local conversions

The local company Safe can preapprove one independent USD feed and one alternative direct route to USDC for each sealed token after the Treasury has been sealed under the local Safe. The two approvals can be made separately. Primary prices and routes recover priority on the next conversion. Keepers use the ordinary conversion entry point and cannot select the oracle or the router.

A missing round, a nonpositive answer or a stale primary price allows the independent feed to be used under the original age and sequencer rules. A missing router, factory or market, or no balance of the output token on a required hop, allows the approved backup route. An off-chain quote or failed RPC estimate cannot change the route. If the on-chain primary swap fails to meet the protected output, the Treasury rolls back the attempt before trying the approved backup with the same minimum. An unavailable structural call can trigger the backup. An underfunded gas probe stops conversion. An empty current tick alone leaves the primary in place. The source's hourly allowance, the Treasury recipient, the oracle floor and the bounty budget apply on either route.

At approval or replacement, the policy records the identity of the backup price source and any required corroborating source in `approvedFallbackOrigins(token)`. Each time a conversion needs the ordinary backup, the policy resolves those sources again. If an oracle proxy now points to a different underlying aggregator, the conversion stops. A healthy primary keeps priority. The Safe can schedule a replacement through the public process below.

On Arbitrum the initial Safe batch prepares Sushi V3 routes for WETH and USD₮0. RedStone supplies backup ETH/USD and USDC/USD observations. For USD₮0 the conversion-only reserve price uses the higher of the one-hour Camelot USD₮0/USDC price and the Curve StableSwap NG moving average, valued through the Treasury’s USDC/USD price (Chainlink, or its active Safe-approved USDC backup during a primary outage, initially RedStone). Each market must hold at least 5,000 units of each asset and the observations must be fresh. A deviation above 15 basis points between venues or 50 basis points from parity closes this price path. Each sale under this price is limited to 100 USD₮0. On Base the native WETH route can use PancakeSwap V3 and the local RedStone feeds after Safe approval. Oracle reads require no subscription or paid update. Swaps and transactions still incur their normal fees. If the backup observation is older than the sealed limit, conversion pauses until a valid observation is available.

The initial Sushi V3 routes on Arbitrum and PancakeSwap V3 route on Base are unsigned local Safe proposals for specific assets. A pool may earn fees on a different DEX. Each new network chooses its own settlement venue and backups. The local Safe can rotate the active backup through the delayed procedure below. Keepers use the route selected by the contract. See the [initial route and feed addresses](../pools/factory/ARB/scripts/treasury-conversion-presets.json) and the [factory preparation guide](../pools/factory/ARB/README.md#treasury-settlement-on-a-new-network).

Read the policy at `Treasury.conversionFallback()`, and call `backups(token)` on that address to inspect the approved components. In Safe Transaction Builder target the local Treasury with `approveConversionFallback(token,usdFeed,router,fee)`. Omit a component with the zero address and use zero fee when omitting the route. A preset fixes the permitted first feed address. Its current USD price and the primary must still be fresh and within the asset limit when the Safe approves it. A failed first approval leaves its slot empty. A route can be approved on its own. Simulate a batch containing several oracle approvals just before signing because all pairs must qualify in the same transaction. A new pool reuses the recorded policy for its tokens.

The Treasury records the direct primary market when sealing or installing the asset. If that lookup was unavailable, first route approval retries it. The recorded identity stays fixed. Once recorded, the local Safe can approve or replace an independent backup route while the primary market lookup is offline. Ordinary oracle approval and rotation use fresh reference prices. The outage recovery procedure below applies if the primary disappears.

Use `primaryDirectMarket(token)` and `routeForSource(source, token)` on the fallback policy to inspect the market and the route selected before execution. If that primary attempt cannot settle the full input at the protected price, its effects are rolled back. A successful retry emits `BackupRouteUsed(token, router, fee)` in the Treasury transaction. For a conversion, the contract takes the minimum USDC output for that source from the Treasury. A primary market whose entire output reserve falls below this minimum cannot serve the source. On a two-hop route the first market must also hold enough intermediate tokens at the best available spot price of the last hop. The keeper still simulates the actual trade and the contract enforces the oracle minimum and full input consumption. The Treasury attempts the primary first on each subsequent conversion when its capacity check passes.

If a funded primary swap cannot complete within the oracle price limit, its attempt is reverted before the Treasury tries the approved direct backup. A keeper cannot supply another router. Source capacity, minimum output, and the single bounty are settled only against actual balances. A shortage of gas to evaluate the primary does not authorize a switch.

### Rotating a backup

The local Safe can replace an existing backup USD oracle, direct token-to-USDC route, or both. Send rotation calls to the policy returned by the local `Treasury.conversionFallback()`. The same procedure applies on existing and newly registered chains, including before a first pool is listed, once the Treasury and the token are sealed.

1. The Safe schedules `scheduleConversionFallbackRotation(token,usdFeed,router,fee,corroboratingFeed)`. Use the zero address for an unchanged component and zero fee for an unchanged route. Read the exact ID, addresses and activation timestamp from `pendingRotations(token)` or the `RotationScheduled` event. One request per token can be pending.
2. The active backup remains available during the **48-hour public notice**. The Safe can cancel a pending ID with `cancelConversionFallbackRotation(token,rotationId)`. Scheduling a replacement after cancellation starts a fresh delay.
3. Once the delay has elapsed, anyone can call `executeConversionFallbackRotation(token,rotationId)`. The contract repeats the checks. If they fail, the previous backup and the pending request stay in place. The primary retains priority after activation.

The first oracle approval and an ordinary 48-hour rotation require fresh primary and backup USD prices. The policy compares them at announcement and again at activation. The maximum absolute difference relative to the primary is **0.25% for settlement USDC and Arbitrum USD₮0**, and **0.50% for all other assets, including WETH**, on every chain. Equality is accepted. Read `rotationDeviationBps(token)` on the Treasury’s local conversion policy to verify the limit. The price source must be independent. On Arbitrum, replacing the USD₮0 composite with a new provider also requires a second independent USD feed as `corroboratingFeed`. Both replacement sources must individually meet the 0.25% primary-price limit at scheduling and activation. At use, both must be within 0.5% of the local USDC reference and within 15 basis points of each other. The 100 USD₮0 limit per sale still applies during a primary price outage. Use a zero corroborating feed for other tokens. A replacement route must identify a distinct eligible local token/USDC market with the stated fee and a positive USDC balance. The same execution price floor, source limits and bounty rules apply.


### Recovering a missing primary USD feed

From the chain Treasury selector in the admin Governance page, the local Safe can call `scheduleOracleRecovery(token,usdFeed,corroboratingFeed)` on `Treasury.conversionFallback()`. Verify that both sources independently price the same asset in USD. The contract fixes the two origins at announcement and requires fresh corroboration, the original sequencer safeguards and a seven-day public notice. The deviation limits are 0.25% for settlement USDC and Arbitrum USD₮0 and 0.50% for other assets. The Safe may cancel by ID. Anyone can cancel a recovery after the primary resumes with `cancelRecoveredOracle(token,rotationId)`, or activate the exact recovery after the deadline with `executeConversionFallbackRotation(token,rotationId)` if the outage and checks persist. The live Treasury continues to prioritize a healthy primary.

### Inheriting an existing asset policy

A subsequent source can request the existing sealed policy for a non-settlement asset with an empty conversion path and zero dossier slippage. The actual price limit and effective feed come from the Treasury. A new token needs a complete policy. Factory admission qualifies the primary or the approved backup at both the small amount and the full source tranche. Each pool retains its independently approved valuation oracle for USDC. When installing a governed source, the Treasury uses its existing settlement reference. A manual batch may still reference the sealed primary after its wrapper disappears once the Treasury has a valid replacement. A pool-specific oracle cannot change the USDC price used by the Treasury.

Each pool source has its own maximum input, minimum USDC output and conversion window for each fee token. Read them with `sourceConversionLimits(vault, token)`. A new source can reuse a token’s approved feed, router, path and slippage while selecting a different input capacity. Installation checks that source’s oracle floor at its full tranche. Factory pools also qualify their small and full conversions against the route, including when another pool already uses the token. Each governed source uses a one-hour window, a one-USDC minimum and a full tranche capable of returning at least 25 USDC under the admission checks.

A successful conversion uses only that source’s available revenue and remaining capacity. An exact installation retry preserves the spent amount and window. The Treasury’s unattributed revenue uses separate defaults. For a newly introduced governed token, its hourly input is the token amount equivalent to 100 USDC at the installation oracle prices, rounded up in token units, with a one-USDC minimum output. Assets configured at bootstrap or introduced manually by the Safe retain their configured defaults.

`convertFeesToUSDC`, `convertFeeChunk` and their source-specific equivalents use the sealed route, oracle floor and actual received balance. Direct and two-hop routes are supported. Wrapping native fees uses the installed wrapped asset and earns no bounty.

After sealing, `installer()` is the zero address and generic installation setters are closed in all three pool families. `installApprovedSource` installs the exact catalogue-authenticated source publicly. The parallel `installCompanySource(address[6], CompanyAsset[2])` lane is restricted to the founding installation Safe (`rescueSafe`), validates the fresh Vault and its actors, atomically seals the new source and its conversion limits. A shared asset keeps its existing feed, maximum oracle age, router, path and slippage. The economic `company` role retains excess withdrawals; it cannot reopen the generic setters. Treasury pause and bounty powers remain separately bounded.

## Conversion bounty

| Action | Initial reward | UTC-day and rolling-24-hour cap | Reward bounds | Cap bounds |
| --- | ---: | ---: | ---: | ---: |
| Actual USDC conversion, shared pool Treasury | 0.50 USDC | 2 USDC | 0.10–2 USDC | 0.50–8 USDC |
| Actual USDC conversion, separate SwapTreasury | 0.50 USDC | 2 USDC | 0.10–2 USDC | 0.50–8 USDC |

At least six hours must separate payments. Actual output must be at least 100 times the reward: 50 USDC initially. A Safe adjustment never resets prior spending or cooldowns. The conversion must succeed and USDC must reach the Treasury before any payment. Payment failure, insufficient reserve or a reward limit never blocks a useful conversion; the caller still pays gas.

Pool Treasury uses `setSourceBounty(treasury,4,amount,cap)`; SwapTreasury uses `setConversionBountyLimits(amount,cap)`. Only the bounded rescue Safe can adjust these settings, not technical-governance votes.

Pool rebalance, checkpoint, deposit and DN hedge/repair rewards have **separate per-source UTC-day caps shared by all
keepers**. Governance starts at 0.04 USDC for a due member check and 0.05 USDC for each of the six qualifying transitions. Each category has 50% of the global limit per UTC day. The six transitions share that allowance. Global and per-keeper limits also apply over rolling 24 hours.
The amounts, cap scopes, cooldowns and initial figures for every reward are listed in the
[public keeper bounty table](KEEPER-GUIDE.md#initial-bounty-amounts-and-shared-limits).

Any public operator may run the [Treasury conversion keeper](../treasury/commission-keeper/README.md) using their own wallet/RPCs. Governance membership is not required. Shared signer locks and recovery journals must be preserved across maintenance processes.

The bound Catalogue creates its immutable GovernanceAdmissionRegistry internally. Treasury installation uses that registry's read-only actor and asset-policy checks even when public code admissions are inactive. Ordinary maintenance, conversions, bounty payments and withdrawals do not depend on those installation-only calls. No additional library is linked into the native pools for this guard.

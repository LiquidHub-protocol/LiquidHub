# Depositor voting

One `DepositorVoting` contract is shared by compatible pools on each blockchain. This is separate from technical-governance membership. A wallet has one vote in a pool after seven continuous days of invested shares, regardless of its balance. Voting is optional and grants no bounty, financial qualification, premium status or attendance obligation.

## Public contract directory

| Contract | Purpose | Source |
| --- | --- | --- |
| `DepositorVoting` | Proposals, depositor ballots and public execution of bounded pool-setting changes | [Solidity](src/DepositorVoting.sol) |

There is one voting contract per supported blockchain, shared by its compatible pools. The [App Contracts directory](https://liquidhub.app/docs#contracts-addresses) places it in **Depositor votes**, separately from member governance. It shows the chain ID, source link and verified deployment address, with direct address and code links on the chain explorer ([Arbiscan on Arbitrum](https://arbiscan.io)). Viewing this information requires no wallet connection; governance membership is not required to use eligible depositor votes.

Use confirmed deployment bindings for address lookup. The [deployment example](deployment.example.json) and zero addresses are not live deployments; local-fork receipts are not mainnet addresses. The [shared public ABI bundle](../governance/ARB/abi.json) includes `DepositorVoting`. For member seats and technical proposals, see the separate [governance contract directory](../governance/ARB/README.md#public-contract-directory).

## Contract boundaries

The chain-local registry is immutable. `registerPool(vault, engine, hedge, modelId)` is public but succeeds only for the exact canonical installation authenticated by `isDepositorVotingPool`. Registration occurs before the first invested share. The registry may authenticate an installation before activation; this does not make the instance active or grant it any bounty budget. Existing bindings cannot be replaced. An admitted future instance uses the same voting contract without changing previous pools.

Every mint, partial/full burn and emergency recovery must synchronously call `recordShares(wallet, newBalance)` from its registered Vault. The call is part of the share mutation transaction; ignoring a failed hook would invalidate the journal. Pending deposits, permanently burned shares and technical addresses are excluded. Positive-to-positive changes preserve age; a zero balance changes the generation and resets maturity even if redeposited in the same block. No API, database, market-price oracle or company signature supplies voting power.

`processMaturities(vault, limit)` is permissionless, with `1 <= limit <= 256`. Its cursor is monotonic. It ignores canceled generations and counts mature wallets once. A proposal refuses to snapshot while any due queue item is unprocessed. Each share checkpoint uses a strictly increasing local clock, including multiple transactions at the same timestamp. Historical eligibility and the electorate are fixed when the ballot opens, including for a request that has waited in the queue. A wallet must hold positive shares when it votes. Voting never locks shares. A withdrawal leaves an already cast vote on record. If the pool still has other investors, a wallet eligible at the snapshot can exit, re-enter and cast its one vote in that ballot. Its new holding period determines eligibility at future snapshots. If the last investor exits, the active ballot ends.

**Minimum participation for all settings.** Each pool needs at least three eligible wallets at submission and when a queued request is taken up. A request that falls below three is invalidated when its turn arrives. The four common settings and the DN-only operational health factor all use the same rule. At least three different wallets must vote For or Against and their combined count must reach 30% of the recorded electorate, rounded up. With three to ten eligible wallets, two For and one Against pass, while two For and one abstention fail. With eleven wallets, four votes are required. The emergency repair trigger stays fixed.

Pool vote reminders in the App show eligible wallets the current number of expressed votes and the required quorum. They appear at opening, 24 hours before closing and six hours before closing. Voting or abstaining stops the reminders for that ballot.

Each pool runs one ballot at a time. A mature depositor may reserve one waiting place for a setting while a ballot is active. Each wallet may have one active or waiting request per pool. The proposal ID orders ready requests, oldest first. A queued request fixes the setting, value and content hash. Opening its ballot fixes the electorate, target revisions and dates. The author can withdraw a queued request. A full exit by its author clears it automatically. Voting starts after 24 hours and lasts seven days. Quorum is `max(3, ceil(30% × N))` for the electorate of that pool. Adoption requires more For than Against; abstentions do not fill quorum. Contract wallets can call directly.

Execution is public, without a Safe signature. Notice lasts 72 hours after the scheduled end; the execution window lasts fourteen days and excludes its final timestamp. Late finalization cannot extend these dates. A tie or a missed quorum imposes a seven-day retry delay on that setting only; rejection prevents the same pool/parameter/value from being relabeled and reproposed for seven days, while a different value remains possible. Public `release` and proposal creation advance the oldest ready request after the previous slot clears. The last invested wallet’s full exit immediately invalidates the active or accepted ballot. A later deposit cannot revive it. An objectively stale target revision can be invalidated publicly. No caller can cancel an otherwise valid vote.

During the execution window, a DN hedge can confirm that the adopted HF target no longer meets its live stress or Aave collateral constraints. Anyone can then call execute or release to close the ballot as Invalidated. The current hedge settings and the repair threshold stay in force. Calling release also opens the next ready request. A missing or unreadable response cannot invalidate the ballot. Its original expiry still applies.

The targets store their values and bounds locally. Routine deposits, exits, rebalances and hedge repair do not read this contract or wait for its availability. Retiring pools retain depositor voting while invested wallets remain. A closed empty pool cannot be reconfigured through a stale ballot.

## Waiting period between changes

Each pool and setting has an immutable 30-day minimum between successful applications. The clock starts at the actual execution transaction, including a delayed execution, and is independent of other settings and pools. The first change has no additional waiting period.

The next proposal for the same setting can be created from day 19. With the existing 24-hour opening delay, seven-day ballot and three-day notice, it can be applied no earlier than day 30. Rejected, tied, expired, invalidated or quorum-less proposals do not reset the last successful execution. The separate seven-day retry guards and the single-active-ballot rule still apply. Other settings can wait in the queue during this ballot.

`parameterCooldown(vault, parameter)` returns `lastExecutedAt`, `nextProposalAt` and `nextExecutionAt`. A zero last execution means the setting has never been applied. A tie or a missed quorum can still produce a nonzero next proposal time. These are public reads, also exposed in the App's **Pool setting availability** table. HF is available only for DN pools; ordinary maintenance and emergency repairs do not wait for this cooldown.

## Parameter IDs

| ID | Parameter | Current Standard WETH/USDC | Current DN WETH/USDC |
| --- | --- | --- | --- |
| 0 | `minEdgeBps` | 200–500, step 50; initial 300 | Same |
| 1 | `rebalanceCooldownSeconds` | 7,200–28,800, step 7,200; initial 14,400 | 14,400–43,200, step 7,200; initial 28,800 |
| 2 | `learningInfluenceBps` | 1,000–2,500, step 500; initial 2,000 | Same |
| 3 | `maxSkewBps` | 2,000–4,000, step 500; initial 4,000 | 1,500–2,500, step 500; initial 2,500 |
| 4 | `operationalHfBufferBps` | Unsupported | 3,000–9,000, step 1,000; initial 5,000 |

DN's fixed reference HF is 1.50; the resulting operational target is 1.80–2.40, initially 2.00. The public repair trigger remains 1.40 and is outside the vote and Safe setters. Applying the HF parameter atomically changes the HedgeManager and invalidates the engine decision. It does not move assets or require the position to instantly reach the new target. The application checks the coupled stress condition and live Aave reserve limits. In the same transaction, the local registry reads the minimum deposit quote with the voted HF in effect. An active DN pool must still meet the protected entry conditions or five other pools on that blockchain must jointly admit their minimum deposits. If the evidence is insufficient, the hedge and engine revisions, cooldown and ballot state roll back together. Anyone may retry during the original execution window. The Safe retains its emergency controls. The Safe cannot substitute a concurrent setter. `tailRiskBps` and `hedgeAdjustCooldown` remain outside these votes.

These WETH domains are not universal market settings. A Stable engine requires the explicit overload `installDepositorVoting(voting, uint32[12] bounds)` with four `(minimum, maximum, step)` triples, each offering at least two distinct reachable values, respecting constructor safety ceilings and including the current value. Its exact domain is part of the admitted model/configuration. The basic installation overload refuses a Stable profile, preventing an implicit WETH calibration. Future models expose their own received subset/domain through the versioned interface; their bounds never modify an existing instance.

## Deployment and installation order

Use [the complete ordered governance and pool deployment runbook](../governance/ARB/README.md) for the shared Treasury, Governor and catalogue bindings. The following commands describe the voting deployment process; no command is automatically executed by this repository. Use the selected chain's verified RPC and signing account.

1. Deploy the canonical registry and chain-local authority dependencies.
2. Build and simulate `DeployDepositorVoting` with `CHAINID`, `REGISTRY_ADDRESS`, `PRIVATE_KEY` and no existing `DEPOSITOR_VOTING_ADDRESS`. Broadcasting is an explicit deployment step:

   ```sh
   cd pools/depositor-voting
   forge build --sizes
   forge script script/DeployDepositorVoting.s.sol:DeployDepositorVoting --rpc-url "$RPC_URL"
   forge script script/DeployDepositorVoting.s.sol:DeployDepositorVoting --rpc-url "$RPC_URL" --broadcast
   ```

3. Save the real voting address, chain ID, registry and deployment transaction in the chain's public manifest. `deployment.example.json` is intentionally unusable until populated with real addresses. Never publish RPC credentials or private keys.
   The pool dependency graph also includes the common `StrategyStateLib`: deploy its `script/01e_DeployStrategyStateLib.s.sol:DeployStrategyStateLib` after linking `RangeOperations`, record `STRATEGY_STATE_LIB`, then link the engines and DN HedgeManager to that exact received runtime. Its source is identical in both pool projects; it holds no assets or independent storage. It moves deterministic forecast/checkpoint and configuration-policy code out of the size-constrained engines, without adding a contract per wallet or vote.
4. Assemble each pool before opening it: configure its engine, bind the Vault hook, install the engine's voting authority once through its Vault owner and, for DN, install the same authority in the HedgeManager through its installation Safe. Engine installation precedes HedgeManager installation. Verify exact initial values, domain, target bindings and revisions.
5. For initial pools, complete the individual safety batch and seal Hedge/Vault, then let Governor's typed bootstrap call install Registry, Journal and Voting before the first shares. An approved factory uses its authenticated staged installation and finalizes every binding atomically. Verify links in both directions and refusal of a second installation. Registration alone is not activation.
6. After the corresponding installation is complete and verified, allow the public keeper first mint. The hook now records every invested-share change. An EOA/bot is not a voting authority; any account may maintain the queue or execute an adopted setting.

## Public CLI

Run `node contract_commands.js --help`. The default mutation mode prints unsigned transaction data, with no signer and no network call. `--simulate --from ADDRESS` performs an `eth_call`; `--send --from ADDRESS --account LOCAL_KEYSTORE_NAME` explicitly signs with a local Foundry keystore. The CLI accepts no private-key option. Reads, simulations and sends verify the RPC chain ID and voting/registry binding against the manifest.

```sh
node contract_commands.js --manifest deployments/arbitrum.json --action status --pool "$VAULT_ADDRESS"
node contract_commands.js --manifest deployments/arbitrum.json --action parameters --pool "$VAULT_ADDRESS" --parameter minEdgeBps
node contract_commands.js --manifest deployments/arbitrum.json --action cooldown --pool "$VAULT_ADDRESS" --parameter minEdgeBps
node contract_commands.js --manifest deployments/arbitrum.json --action queue --pool "$VAULT_ADDRESS"
node contract_commands.js --manifest deployments/arbitrum.json --action process-maturities --pool "$VAULT_ADDRESS" --batch 64
node contract_commands.js --manifest deployments/arbitrum.json --action propose --pool "$VAULT_ADDRESS" --parameter minEdgeBps --value 350 --content-hash "$DOSSIER_HASH"
node contract_commands.js --manifest deployments/arbitrum.json --action proposal --id 1
node contract_commands.js --manifest deployments/arbitrum.json --action eligible --id 1 --wallet "$MEMBER_WALLET"
node contract_commands.js --manifest deployments/arbitrum.json --action vote --id 1 --choice for
node contract_commands.js --manifest deployments/arbitrum.json --action finalize --id 1
node contract_commands.js --manifest deployments/arbitrum.json --action execute --id 1 --simulate --from "$KEEPER_ADDRESS"
node contract_commands.js --manifest deployments/arbitrum.json --action waiting --pool "$VAULT_ADDRESS"
node contract_commands.js --manifest deployments/arbitrum.json --action withdraw-queued --id 1
node contract_commands.js --manifest deployments/arbitrum.json --action release --pool "$VAULT_ADDRESS"
```

The execution schedule, result and exact configuration must always be read before signing. A CLI command does not bypass eligibility, schedule, range, revision or safety checks.

## Local validation

```sh
forge test --root app/pools/depositor-voting -vv
node --test app/pools/depositor-voting/contract_commands.test.js
forge test --root app/pools/UNI-ARB-WETH-USDC --match-path test/DepositorParameters.t.sol -vv
forge test --root app/pools/UNI-ARB-WETH-USDC-DN --match-path test/DepositorParametersDn.t.sol -vv
```

The parameter grids cover 560 Standard and 2,940 DN combinations under their received test fixtures. These tests cover parameter domains and permissions. Historical profitability, adversarial market simulations, live forks and full pool integration are evaluated separately. None of these commands deploys a network contract.

Build preparation: apply the [pinned compiler compatibility overlay](../../docs/LIBRARY-DEPLOYMENT.md#warning-free-pinned-dependency-preparation) to the installed dependencies before compiling. Compiler warnings are fatal, including in vendored sources.

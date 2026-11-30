# Native libraries and pool installation

Additional internally approved contract families can be received after bootstrap without replacing the Arbitrum Governor, its network module or the existing Source coordinator. The Source Safe approves the exact model and actual chain bindings; an independently finalized storage proof authenticates that approval before the Arbitrum Safe receives and publishes its mirror. Existing models, pool Treasury and protected rights remain unchanged. See the [future-family reception workflow](GOVERNANCE-MULTICHAIN-OPERATIONS.md#company-approved-future-contract-families).

The native suites contain **eight linked libraries in each Standard/STABLE suite and ten in DN, including the shared Treasury's dependencies**. A linked library executes in its caller's context; it is not another Treasury or administrative authority. TechnicalGovernance separately links GovernanceExecutionLib and GovernanceBallotLib once for shared governance. The ballot library and PoolCatalogue also link GovernanceExecutionLib; none is added to every pool.

Use the [governance installation guide](../pools/governance/ARB/README.md), [native factory guide](../pools/factory/ARB/README.md) and [depositor-voting guide](../pools/depositor-voting/README.md) for the public installation interfaces. A single Forge deployment command does not implicitly deploy every other library.

## Responsibilities and order

| Library | Responsibility | Family |
| --- | --- | --- |
| TreasurySettlementLib | Executes a protected sale and rolls back an unsuccessful route before a retry | All |
| TreasuryPolicyLib | Treasury fees, distributions and bounty policy | All |
| AutonomousRevenueLib | Revenue settlement and Aave settlement primitives | All |
| RangeOperations | Liquidity math, mint, burn and bounded swaps | All |
| StrategyStateLib | Strategy state, progressive execution and validated routes | All |
| ProtocolAccountingLib | Position accounting and protected prices | All |
| DnDepositLib | DN admission, oracle minima and hedge post-checks | DN |
| RangeStrategyDnLib | DN projections, normalization and native hedge venue selection | DN |
| ProtocolSafetyLib | Permissions, protections and HF repairs | All |
| VaultAccountingLib | Shares, queues, exits, compound and accounting orchestration | All |

Standard order: **TreasurySettlementLib → TreasuryPolicyLib → AutonomousRevenueLib → RangeOperations → StrategyStateLib → ProtocolAccountingLib → ProtocolSafetyLib → VaultAccountingLib**. For DN, insert **DnDepositLib, then RangeStrategyDnLib after ProtocolAccountingLib and before ProtocolSafetyLib**. The order is not a claim that every library links every preceding library.

Link TreasuryPolicyLib to the received TreasurySettlementLib. Link AutonomousRevenueLib to both libraries. For a reused chain Treasury, verify and retain the library addresses in its existing bytecode.

Use the actual compiled linkReferences and the received [public runtime layout](../pools/factory/ARB/pool-layout.json) as the link inventory. A template commits exact linked creation code and constructor schemas. Standard/DN libraries are not interchangeable merely because their names match. A new suite may use a different deployment of a shared library while its common Treasury keeps its own previously received links.

## Measured native bytecode

The following measurements come from the native source compilation inventory dated **30 October 2026**. Runtime bytes are measured from deployedBytecode.object; margin is 24,576 minus that length. Link placeholders have the same width as their final addresses. This is compilation evidence, not a network deployment receipt.

| Contract / library | EXPOSED: bytes / margin | STABLE: bytes / margin | DN: bytes / margin |
| --- | --- | --- | --- |
| MultiUserVault | 21 523 / 3 053 | 21 523 / 3 053 | 22 508 / 2 068 |
| RangeManager | 21 739 / 2 837 | 21 824 / 2 752 | 22 265 / 2 311 |
| RangeStrategyEngine | 21 026 / 3 550 | 21 026 / 3 550 | 20 638 / 3 938 |
| SecureBotModule | 20 793 / 3 783 | 20 904 / 3 672 | 22 217 / 2 359 |
| PauseController | 8 775 / 15 801 | 8 775 / 15 801 | 8 775 / 15 801 |
| Treasury | 20 108 / 4 468 | 20 108 / 4 468 | 20 108 / 4 468 |
| TreasuryPolicyLib | 21 943 / 2 633 | 21 943 / 2 633 | 21 943 / 2 633 |
| AutonomousRevenueLib | 22 147 / 2 429 | 22 147 / 2 429 | 22 147 / 2 429 |
| RangeOperations | 21 735 / 2 841 | 22 399 / 2 177 | 22 392 / 2 184 |
| StrategyStateLib | 22 295 / 2 281 | 22 295 / 2 281 | 22 302 / 2 274 |
| ProtocolAccountingLib | 17 940 / 6 636 | 18 047 / 6 529 | 22 401 / 2 175 |
| ProtocolSafetyLib | 16 624 / 7 952 | 16 624 / 7 952 | 22 106 / 2 470 |
| VaultAccountingLib | 20 010 / 4 566 | 20 220 / 4 356 | 22 182 / 2 394 |
| AaveHedgeManager | — | — | 22 256 / 2 320 |
| DnDepositLib | — | — | 21 614 / 2 962 |
| RangeStrategyDnLib | — | — | 21 345 / 3 231 |

Native compiler profile: Solidity 0.8.38, via-IR, optimizer one run, Paris, no CBOR/metadata hash. These measurements used a 2,048-byte EIP-170 margin. Current builds enforce the project’s component-specific size checks, including a 1,024-byte minimum runtime margin for the native Treasury. Recompute after any source or compiler change. Margin is for future versions, not an ability to rewrite sealed instances.

## Warning-free pinned dependency preparation

Solidity 0.8.38 builds reject compiler warnings in protocol sources **and dependencies**. No dependency directory is exempt. Keep the pinned versions: forge-std v1.16.1 for the Registry/governance/factory dependency tree, v1.9.7 for the native pool and swap test trees, and OpenZeppelin v4.8.3. After checking the upstream commit, apply the included idempotent compatibility overlay to each installed dependency copy, before checksum verification or compilation. From the public repository root:

```sh
node registry/contracts/ci-overrides/patch-solidity-compatibility.cjs registry/contracts/lib/forge-std/src forge-std
node registry/contracts/ci-overrides/patch-solidity-compatibility.cjs registry/contracts/lib/openzeppelin-contracts/contracts openzeppelin
```

Apply these two commands to the swap dependency root when it is installed independently. A shared dependency tree only needs one application. The native pools also require the four compatibility files listed below. The overlay modernizes the existing memory-safe assembly assertion without changing its body; forge-std also loses its redundant ABIEncoderV2 pragma and reserved `error` argument name. It does not upgrade a library, insert a new safety assertion, or deploy a contract. `foundry-dependencies.sha256` records the prepared dependency bytes. Oversized test/script harness diagnostics alone are exempted; production runtime and initcode limits remain independently enforced by the size gates.

### Native pool dependencies for a clean checkout

EXPOSED, DN and STABLE use the same five upstream revisions. Use Foundry 1.9.0 and the pool's pinned Solidity 0.8.38 configuration. The following commands run from the public repository root in Bash. Set `project` to the pool to prepare and start with an empty dependency directory.

```bash
(
  set -eu
  project=pools/UNI-ARB-WETH-USDC
  lib="$project/lib"
  fixes=registry/contracts/ci-overrides
  mkdir "$lib"
  fetch() {
    git clone --quiet --depth 1 --branch "$3" "https://github.com/$2.git" "$lib/$1"
    test "$(git -C "$lib/$1" rev-parse HEAD)" = "$4"
  }
  fetch forge-std foundry-rs/forge-std v1.9.7 77041d2ce690e692d6e03cc812b57d1ddaa4d505
  fetch openzeppelin-contracts OpenZeppelin/openzeppelin-contracts v4.8.3 0a25c1940ca220686588c4af3ec526f725fe2582
  fetch chainlink-brownie-contracts smartcontractkit/chainlink-brownie-contracts 1.3.0 5cb41fbc9b525338b6098da5ea7dd0b7e92f89e4
  fetch v3-core Uniswap/v3-core v1.0.0 e3589b192d0be27e100cd0daaf6c97204fdb1899
  fetch v3-periphery Uniswap/v3-periphery v1.0.0 464a8a49611272f7349c970e0fadb7ec1d3c1086

  node "$fixes/patch-solidity-compatibility.cjs" "$lib/forge-std/src" forge-std
  node "$fixes/patch-solidity-compatibility.cjs" "$lib/openzeppelin-contracts/contracts" openzeppelin
  cp "$fixes/PoolAddress.sol" "$lib/v3-periphery/contracts/libraries/PoolAddress.sol"
  for file in IERC721.sol IERC721Metadata.sol IERC721Enumerable.sol; do
    cp "$fixes/$file" "$lib/openzeppelin-contracts/contracts/token/ERC721/$file"
  done
  cd "$project"
  if command -v sha256sum >/dev/null; then
    sha256sum --check foundry-dependencies.sha256
  else
    shasum -a 256 --check foundry-dependencies.sha256
  fi
  forge build
)
```

Repeat with `pools/UNI-ARB-WETH-USDC-DN` and `pools/UNI-ARB-USDC-USDT0`, or copy the prepared `lib` into those fresh projects and verify their manifests before building. The four replacement files are included under [ci-overrides](../registry/contracts/ci-overrides). The manifest covers the expected pool address calculation and the ERC-721 interfaces used by the Uniswap imports.

After obtaining and preparing these separately licensed dependencies, compile from the public repository root:

```sh
forge build --root pools/UNI-ARB-WETH-USDC
forge build --root pools/UNI-ARB-WETH-USDC-DN
forge build --root pools/UNI-ARB-USDC-USDT0
forge build --root pools/governance/ARB
forge build --root pools/factory/ARB
node pools/factory/ARB/export-abi.js
```

The exporter produces abi.json, pool-abis.json and pool-layout.json. Runtime discovery uses those received public artifacts without needing compiler output. Native link references, code hashes, ABIs and normalized runtime checks identify every actually linked library, including qualified Treasury-only addresses when they differ from a new suite.

## Shared Treasury and sealed installation

The shared governance components are Governor, Membership, ExposureJournal, Catalogue, snapshots, Registry and chain-local DepositorVoting. Each pool additionally has a GovernanceFeeRebate escrow for commission accounting. That escrow is a contract, not another library or company Treasury, and it cannot consume user principal.

The three initial pool suites share one Arbitrum Treasury. Configure their sources, authentic actors, routes and protected reserves before sealing the shared Treasury once. Each pool then installs its typed authorities, voting, exposure and rebate bindings and seals its own suite. The Governor registers Registry, ExposureJournal and DepositorVoting before the first user share. Separate Safe and bootstrap receipts, when required, remain independently verified. The first mint is public, including for non-member keepers.

After governance policy sealing, unrestricted Treasury administration is closed. A factory-created source requires an adopted authorisation of the exact Catalogue instance and an active received factory through installApprovedSource. The founding Safe can publish through its independent manual lane. Only the founding Safe publishes internally approved DEX factories and models. Member ballots authorize exact pool instances from those active models, and may admit dependency configurations and supported EVM network packages under their fixed checks. Public factory finalization registers and connects each approved pool without a second registration ballot. The founding Safe also retains its separate authenticated, addition-only manual installation path for new pools. Existing sources, actors and routes cannot be rewritten. The Safe's bounded safety/bounty controls remain distinct from depositor settings and the immutable emergency HF threshold.

For an authorized factory instance, any public executor can start, resume and finish the staged native deployment without an additional company signature. Use the [factory guide](../pools/factory/ARB/README.md) for exact commands and received-prefix checks. Use the [standalone keeper guide](../governance/keeper-bot/README.md) for operator maintenance. No private AWS, database, hosting or PM2 runbook is needed by that public executor.

Use the inventory alongside testing, economic calibration and verification of actual on-chain installation.

The initial EXPOSED, DN and STABLE suites each install their own source and rebate escrow into one Arbitrum Treasury before its one-time configuration seal. The STABLE suite is a received Standard source copy with a different engine profile and calibration; it introduces no extra library implementation.

## Shared governance and Treasury update — 2 November 2026

The fixed ballot/challenge/attendance state machine is separated into GovernanceBallotLib to keep deployment-size headroom. At that revision, pool library counts were seven/seven/nine. The contemporary compiler artifacts (Solidity0.8.38, optimizer1, viaIR, Paris, no metadata hash) give:

| Component | Runtime bytes | EIP-170 headroom |
| --- | ---: | ---: |
| TechnicalGovernance | 17,752 | 6,824 |
| GovernanceBallotLib | 19,278 | 5,298 |
| GovernanceExecutionLib | 16,676 | 7,900 |
| PoolCatalogue | 22,156 | 2,420 |
| GovernanceChainGateway | 12,280 | 12,296 |
| Treasury | 21,963 | 2,613 |
| TreasuryPolicyLib | 22,183 | 2,393 |

All retain at least2,048 bytes below24,576. The older dated table above records its own source revision. These are compilation measurements, not network receipts.

See [Permanent external dependency approvals](GOVERNANCE-PUBLIC-GUIDE.md#permanent-external-dependency-approvals): approvals are permanent per chain and role, reused across pool instances; live safety checks and Safe emergency powers remain.

# Liquid Hub Protocol

Additional internally approved contract families can be received after bootstrap without replacing the Arbitrum Governor, its network module or the existing Source coordinator. The Source Safe approves the exact model and actual chain bindings; an independently finalized storage proof authenticates that approval before the Arbitrum Safe receives and publishes its mirror. Existing models, pool Treasury and protected rights remain unchanged. See the [future-family reception workflow](docs/GOVERNANCE-MULTICHAIN-OPERATIONS.md#company-approved-future-contract-families).

The founding company internally validates and publishes each DEX contract family through its Safe. Member ballots cannot admit or replace DEX factories, validators, strategy programs or code versions. Members propose exact pools from active company-approved models, including on another supported EVM chain after its dependency, Safe, finality and transport checks. The company may add approved DEX families later without replacing governance.

After a pool-instance vote, public factory finalization registers the Vault and connects its local Registry, exposure journal, depositor voting, fee rebate and Treasury source without a second ballot or a new Safe signature at that step. The first installation on a new chain retains public creation of that chain’s approved Treasury, with the registered company Safe and protected bounty reserves. Later pools and DEX families reuse that chain Treasury. The independent company manual creation and registration lane remains available without a pool vote or catalogue admission.

Liquid Hub provides multi-user liquidity pools with public execution, on-chain strategy decisions and published, bounded Safe emergency controls. Pool funds remain in the contracts. Pool fees fund protected keeper reserves and earned protocol revenue; administrator withdrawals cannot consume user principal or reserved bounties.

## Earn fees by proposing a pool

An existing DEX market can qualify. Check whether Liquid Hub already has the same blockchain, DEX, token pair and strategy profile. If that combination is missing, you can propose a Liquid Hub pool that manages deposits in the market, subject to the model’s liquidity and safety checks.

If governance approves your pool and the factory activates it, your wallet can earn **1% of the LP trading fees collected across all depositors in that pool** at the current rate while your dedicated keeper maintains coverage. For an illustrative year with $1,000,000 in average pool TVL and gross trading fees equal to 20% of that average, the pool collects $200,000. At the current rate, continuous keeper coverage earns the author $2,000 from the existing protocol commission. Your keeper provides daily proof of service. At 72 hours without proof the author share goes to the chain Treasury until the keeper returns and settles the outstanding fees. [Prepare a member proposal and run its keeper](pools/factory/ARB/README.md#pool-authors-and-keeper-coverage) · [See how the Safe can adjust the author rate in the governance charter](https://liquidhub.org/governance/charter#pool-author-coverage)

## Components

- **Pool contracts** — Vault, RangeManager, strategy engine, public executor, PauseController and shared accounting/safety libraries. The Delta Neutral model also includes the Aave hedge manager and its linked strategy/deposit libraries.
- **Technical governance** — Non-transferable membership, public technical decisions, admission and exposure histories, and a catalogue of received models and factories. The founder has one permanent vote. Technical votes cannot change the company's protected economic rights or bounty amounts and daily limits.
- **Depositor voting** — A separate contract on each supported chain lets eligible depositors vote on the pool's bounded operating settings. It never controls user funds, arbitrary calls or the fixed emergency repair threshold. Execution is public after the applicable delay.
- **Approved factory** — Permissionless, staged creation from exact constitution-received bytecode, constructors and configuration. Each instance needs its own authorization. A vote cannot substitute arbitrary code for the received model. Installed bindings and economic rules are sealed.
- **Revenue and keepers** — The chain Treasury authenticates sources and protects reserves. Local USDC conversion and maintenance use guarded public functions. Executors supply their own wallet and RPC; governance membership is not required.

The catalogue identifies each pool model by DEX, version, blockchain and strategy profile. The launch models on Arbitrum use the Standard suite for EXPOSED and STABLE, and a separate Delta Neutral suite. EXPOSED permits a DEX fee of at most 0.3%; DN and STABLE profiles permit at most 0.1%. A STABLE model additionally needs an admitted stable-pair classification and its own calibration; selecting that label does not make a volatile pair eligible. Additional DEX families and versions require company publication before members can propose pools on them.

New investment is checked against oracle freshness, historical price and historical liquidity depth. Liquid Hub exposure is aggregated only on the exact same underlying DEX pool, including closing instances that still hold funds. Deposit minimums and maximums remain specific to each Liquid Hub Vault. These checks do not prevent user exits, position maintenance or critical hedge repair.

## Initial pools

Members can prepare a new admitted-model instance before its vote with the [public calibration toolkit](calibration/README.md): their own RPCs, three development windows, untouched holdout, native tests and a frozen proposal bundle. The toolkit needs no company environment or database and never deploys or signs transactions.

EXPOSED WETH/USDC, DN WETH/USDC and [STABLE USDC/USDT0](pools/UNI-ARB-USDC-USDT0/contracts/README.md) share the Arbitrum bootstrap and Treasury. All three are installed before governance opens, with public first mints. The J0/J7/J14 membership checks do not delay pool opening. Later factory instances use active received models and a governance vote on each exact pool instance. The founding Safe retains its manual publication lane; the founding Safe alone publishes DEX factories and models; the separate governed lane admits dependencies and supported EVM network packages through reviewed sensitive votes. A new chain first needs its registered company Safe, created by the company if missing. Safe registration is not repeated for each pool. Each new dependency requires a reusable, chain- and role-specific approval before the pool ballot opens. The founding Safe approves directly. At 100 eligible members it may explicitly enable a separate sensitive address vote across all chains and roles. Reusing an available entry requires no per-pool Safe signature. The founding company also retains a permanent manual path for new pools, independent of catalogue votes, with authenticated Registry, voting, eligibility, Treasury and rebate connections. Existing sealed pool rules cannot be rewritten through this path. The launch STABLE market charges a 0.01% swap fee, with USDC and USDT0 in 6/6 decimals; ETH remains the gas asset. Initial suite addresses come from verified deployment receipts and the Contracts page, not guessed values.

## Repository map

| Directory | Contents |
| --- | --- |
| `pools/UNI-ARB-WETH-USDC/contracts/src` | Standard EXPOSED/STABLE native contracts and linked libraries |
| `pools/UNI-ARB-USDC-USDT0/contracts/src` | Initial USDC/USDT0 STABLE suite, same Standard code and received market calibration |
| `pools/UNI-ARB-WETH-USDC-DN/contracts/src` | DN native contracts and linked libraries |
| `pools/*/keeper-bot` | Public pool executors and regression tests |
| `pools/governance/ARB` | Technical governance, histories, catalogue, typed commands and tests |
| `pools/depositor-voting` | Chain-local depositor voting, commands and tests |
| `pools/factory/ARB` | Native factory, validator, risk guard, template/export tools and tests |
| `governance/keeper-bot` | Standalone Node governance keeper with public ABIs and commands |
| `registry/contracts` | Canonical discovery and pool lifecycle registry |
| `treasury/commission-keeper` | Public local USDC conversion keeper |
| `swap/treasury/src` | Swap Treasury contracts |

## Running a keeper

Start with the selected [pool keeper](pools/UNI-ARB-WETH-USDC/keeper-bot/README.md), [DN keeper](pools/UNI-ARB-WETH-USDC-DN/keeper-bot/README.md), [STABLE keeper](pools/UNI-ARB-USDC-USDT0/keeper-bot/README.md), [Treasury conversion keeper](treasury/commission-keeper/README.md) or [standalone governance keeper](governance/keeper-bot/README.md).

The governance keeper is a standalone npm package. Install its declared dependencies locally, supply a verified public deployment manifest and your own RPC, then run a simulation:

```sh
cd governance/keeper-bot
npm install --ignore-scripts
GOVERNANCE_MANIFEST=/absolute/verified-manifest.json node automation/runner.js --once
```

Set `GOVERNANCE_RPC_URL` in the operator environment. Only an explicit `--send` and an operator-selected signing key enable transactions. Never commit credentials, private environment files, signed transaction journals or keeper state. Processes sharing a signer on the same chain must share the same local state directory and host; the filesystem lock is not a multi-host signing service.

Addresses, chain identifiers, runtime hashes and exact catalogue authorizations must be verified against the [public Contracts page](https://liquidhub.app/docs#contracts-addresses) and on-chain state. Sample manifests contain zero addresses and cannot serve as deployment receipts.

## Governance and depositor-voting contracts

These are two separate systems in the [App Contracts directory](https://liquidhub.app/docs#contracts-addresses):

- **[Governance contracts and sources](pools/governance/ARB/README.md#public-contract-directory)**: member seats, admissions, proposals and execution of collective decisions.
- **[Depositor-voting contract and source](pools/depositor-voting/README.md#public-contract-directory)**: chain-local votes on bounded pool settings. Governance membership is not required.

The directory provides each contract's purpose, blockchain, public source and, once its deployed address is verified, direct address and code links on the chain's explorer ([Arbiscan for Arbitrum](https://arbiscan.io)). Registry and factory contracts remain listed separately. Sample manifests are configuration examples, not deployed addresses; do not use zero addresses or local-fork receipts as live contracts.

## Source and validation guides

- [Technical governance and execution](pools/governance/ARB/README.md)
- [Depositor voting](pools/depositor-voting/README.md)
- [Native factory and validation boundaries](pools/factory/ARB/README.md)
- [Prepare and calibrate a pool before voting](calibration/README.md): automatic native stress tests, cold operating-cost measurements and a complete unsigned evidence archive, using the member's own RPC access.
- [Public governance guide](docs/GOVERNANCE-PUBLIC-GUIDE.md)
- [Operating specification](docs/AUTONOMOUS-PROTOCOL.md)
- [Contract library deployment order](docs/LIBRARY-DEPLOYMENT.md)

Solidity sources, tests and Foundry configurations are published for review and reproducibility. The pool projects use `contracts/src`; governance and factory remappings point to those public paths and `registry/contracts`. Third-party Foundry libraries are separately licensed dependencies and are not private application services. Obtain the pinned dependencies and apply the [Solidity compatibility preparation](docs/LIBRARY-DEPLOYMENT.md#warning-free-pinned-dependency-preparation) before checking each project's `foundry-dependencies.sha256` and compiling. Compiler warnings are fatal, including in dependencies; the synchronization process itself does not install dependencies or build this repository. Node keeper operation needs no Solidity build, private frontend, company database or AWS account.

Local unit tests, local fork tests and actual network deployment provide different kinds of evidence. Future-chain Gateway ports are typed extension points; their presence does not establish an active cross-chain transport or an admitted remote model.

## License

BUSL-marked core contracts are covered by [LICENSE](LICENSE), including the Additional Use Grant for **any public executor** of an authorized official factory instance. Public keeper code and explicitly MIT-marked files remain available under [LICENSE-MIT](LICENSE-MIT). GPL-marked utility files retain their own license. See [LICENSING.md](LICENSING.md) for the scopes and production-use conditions. No software license grants use of the Liquid Hub brand.

## Runtime security

Use a patched Node.js runtime: Node 22.23.4 or later on the 22.x line, 24.22.1 or later on 24.x, or 26.15.1 or later on 26.x. The keeper entry points reject older, prerelease and unvalidated Bun runtimes before loading configuration or making RPC requests (CVE-2026-111497 and CVE-2026-143945). Node backports the Brotli fix; a Brotli version string alone does not prove patch status. Upgrade the actual executable used by your service manager and restart only the services you already operate; replacing a file does not patch an existing process.


The [multichain governance operations guide](docs/GOVERNANCE-MULTICHAIN-OPERATIONS.md) documents network admission, canonical Source installation, finality proofs, exposure and fee-rebate history, local votes and recovery. Pools on other chains are received when needed; their existence is never inferred from a future manifest entry.

<!-- Temporary check of the main branch protection rules. -->

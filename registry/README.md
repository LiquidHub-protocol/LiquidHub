# Liquid Hub Vault Registry — Arbitrum

One chain-local Registry v2 records authentic pool suites, their voting bindings and lifecycle. It holds no assets.
Its owner is TechnicalGovernance from construction. The Registry preserves indexes and historical records; retirement
closes deposits through the pool lifecycle and preserves withdrawals and maintenance. A mere discovery label is not
an authorization to move funds or a substitute for closing deposits.

The public source project is `registry/contracts`. Its source, script, test and dependency paths are relative to
that directory and work on case-sensitive Linux filesystems.

## Components

- `contracts/src/LiquidHubVaultRegistry.sol`: registry, catalogue/factory authentication and lifecycle.
- `contracts/script/DeployRegistry.s.sol`: one initial registry with owner `TECHNICAL_GOVERNANCE_ADDRESS`.
- `contracts/script/RegisterVault.s.sol`: typed Governor bootstrap registration; never a direct owner bypass.
- `adapters/core/reference-adapter.js`: provider-neutral public position reader.

## Dependencies

Install the pinned Foundry dependencies locally:

```bash
cd registry/contracts
mkdir -p lib
git clone --depth 1 --branch v1.16.1 \
  https://github.com/foundry-rs/forge-std.git lib/forge-std
git clone --depth 1 --branch v4.8.3 \
  https://github.com/OpenZeppelin/openzeppelin-contracts.git lib/openzeppelin-contracts
test "$(git -C lib/forge-std rev-parse HEAD)" = \
  620536fa5277db4e3fd46772d5cbc1ea0696fb43
test "$(git -C lib/openzeppelin-contracts rev-parse HEAD)" = \
  0a25c1940ca220686588c4af3ec526f725fe2582
node ci-overrides/patch-solidity-compatibility.cjs lib/forge-std/src forge-std
node ci-overrides/patch-solidity-compatibility.cjs lib/openzeppelin-contracts/contracts openzeppelin
sha256sum -c foundry-dependencies.sha256
# macOS alternative: shasum -a 256 -c foundry-dependencies.sha256
```

The registry is compiled with Solidity `0.8.38` and `evm_version = "paris"`. It communicates with existing vaults
through their public ABI, so pool contracts do not need to use the same compiler version.

## Deployment and registration

Follow [the governance installation guide](../pools/governance/ARB/README.md). Deploy Governance first, then this
Registry, chain DepositorVoting, shared Treasury and Gateway. Set `REGISTRY_OWNER` equal to
`TECHNICAL_GOVERNANCE_ADDRESS` if it is supplied; the deployment script rejects any different owner. The Governor must
exist, but no Safe signer-count or signature-threshold check blocks construction.

```bash
cd registry/contracts
set -a
source .env
set +a
forge build
forge script script/DeployRegistry.s.sol:DeployRegistry --rpc-url "$RPC_URL" --chain "$CHAINID"
# Add --broadcast and verifier options only during an explicitly authorized deployment.
```

Share the resulting `REGISTRY_ADDRESS` across all Arbitrum pools. Configure Governor's Registry and voting address,
then configure its chain Gateway. The post-installation verifier pins the current registry runtime, version **2**,
chain, owner and completed ownership state.

Both initial sources, including their fee-rebate escrows, must be installed before the shared Treasury is sealed.
Each pool's `GenerateSafeBatch.js` subsequently configures and seals its own contracts, and prepares
`TechnicalGovernance.registerBootstrapVault` as the final operation. If Governor's bootstrap operator is a different
address from the pool Safe, this call is emitted separately in `governance-bootstrap-registration.json` and must be
executed after the Safe batch. Its receipt is verified using `--governance-tx-hash`. Registration installs the Registry,
Journal and DepositorVoting before any user shares exist.

Use the public typed bootstrap script from the repository root once the pool's Safe configuration is verified:

```bash
forge script --root pools/governance/ARB script/RegisterBootstrapPool.s.sol:RegisterBootstrapPool --rpc-url "$RPC_URL" --chain "$CHAINID"
# Add --broadcast only for an explicitly authorized network installation.
```

The public registry can also be inspected without a signer:

```bash
cast call "$REGISTRY_ADDRESS" 'REGISTRY_VERSION()(uint256)' --rpc-url "$RPC_URL"
cast call "$REGISTRY_ADDRESS" 'owner()(address)' --rpc-url "$RPC_URL"
cast call "$REGISTRY_ADDRESS" 'vaultCount()(uint256)' --rpc-url "$RPC_URL"
cast call "$REGISTRY_ADDRESS" 'isRegistered(address)(bool)' "$VAULT_ADDRESS" --rpc-url "$RPC_URL"
```

Later pools require a voted catalogue authorization and an admitted factory. Use the [native factory guide](../pools/factory/ARB/README.md). Direct Safe registration or activation is not an installation bypass. For a governance retirement, the registry rechecks five distinct other pools on its own chain at execution. Each must have started, accept deposits and have no reserved closure. Its strategy decision must be fresh. For an existing LP position, the live market tick must lie strictly inside the current position bounds. A price refresh alone cannot restore a stale decision. A pool with a configured minimum above $100 cannot count. The quoted entry must cost less than $100.01 after token rounding. Delta-neutral entries must also fit the available Aave collateral and borrowing capacity. If several use the same market, the available depth must cover one minimum deposit per pool together. This check also applies when a vote lowers a deposit ceiling. When automatic discovery finds too few, anyone may supply five peers with `provideClosureFloorPeers(address,address[5])`. The registry reads their live status again before any closure. The Safe may immediately block deposits or close a dangerous pool even below this floor.

The contract retains historical entries even after retirement. A future incompatible vault interface needs an admitted
model and explicit interface-version support.

## Wallet adapter behavior

`adapters/core/reference-adapter.js` performs only public RPC reads and has no signer. For every active record it
calculates:

```text
user value = vault NAV * user shares / total shares
```

The adapter reads `userInfo(user)` first and requests the more expensive NAV only for vaults where the address owns
shares. This keeps discovery practical as the registry grows to dozens of pools.

The NAV is the same on-chain accounting value used by the vault, including the net Aave position for Delta Neutral
vaults. A provider-specific adapter must convert the reference result into its own portfolio schema. Display and USD
inclusion begin only after that provider accepts and deploys the adapter.

These reads are non-critical and follow the normal public-first RPC policy, with premium RPC fallback only when the
public providers are unavailable. Registry deployment and governance installation remain explicit on-chain operations using an operator-selected RPC.

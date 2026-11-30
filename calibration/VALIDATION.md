# Public calibration implementation checks

Initial validation recorded on 24 October 2026; the real-fork functional reception of 25 October is recorded below. The [public workflow](README.md) prepares a pool instance before its vote using an admitted model and member-owned RPC access.

| Check | Result |
| --- | --- |
| Local source regression selection: model, research tools, public workflow, RPC controls, evidence receiver and typed factory preparation | 172 tests passed; no failures or skips. |
| Source publication and isolated packages, including the public calibration package and standalone governance keeper | 15 packaging tests passed. The calibration package runs its own complete test selection in a temporary public layout with copied, version-checked local dependencies and no private app, environment, AWS, database or deployment-tooling module. |
| EXPOSED, DN and STABLE proposal preparation | Synthetic document integration tests cover freeze, constructor encoding, evidence reception, compatible portal bundle and unsigned instance payload. These are labelled fixtures, not economic approval of real markets. |
| Configuration/evidence protection | Changed settings, changed optimization, retuned holdout, altered reports, missing original evidence, unsupported methods, wrong-chain RPC, exhausted budget and invalid model/oracle/runtime/protocol linkages are rejected. |
| Candidate native integration harness | Compiles with Solidity 0.8.38; both opt-in candidate tests are discovered. Compilation is not execution of a new market's fork campaign. |
| Public UI links | App governance portal and corporate governance page link to the public workflow; ESLint passes for both changed components. |

No new market history was downloaded and no premium RPC was consumed by these delivery tests. No production Solidity contract, network deployment, live governance action, signer session or service activation was changed. Private/public source parity is checked separately after synchronization; copying a local checkout is not a remote Git publication.

For an actual proposed market, run the documented campaign with its own immutable settings and admitted-model proofs. Receive the original historical parity, transaction/gas/data-fee and stress results before requesting its vote. Document integrity checks never substitute for the underlying measured results. The native smoke test's protocol authorities/funding and simulated future oracle heartbeat are explicitly labelled fixtures; full safety/economic conclusions do not follow from that smoke test alone.

Reproduce the standalone checks from the public repository root:

```sh
npm ci --prefix calibration --ignore-scripts
npm test --prefix calibration
FOUNDRY_TEST=calibration forge test --root pools/factory/ARB --match-contract '^PublicCalibrationCandidateTest$' --list
```

Use the workflow's `fork` and `native` commands for candidate-specific execution; they supply the frozen inputs and a read-only upstream RPC proxy. `--list` above only compiles/discovers the harness and never claims a native campaign passed.

## Real-fork functional reception — 25 October 2026

The public package was executed from an isolated public layout on all three existing markets, with their current fixed presets and existing historical datasets. No parameter search or full recalibration was performed.

| Profile | Model, bindings and configuration | Historical JS/Solidity parity | Native installation and keeper first mint / partial and full exit | Diagnostic dossier |
| --- | --- | --- | --- | --- |
| EXPOSED — WETH/USDC | Passed | 12 observations passed | Both tests passed | Exported |
| DN — WETH/USDC | Passed | 12 observations passed | Both tests passed | Exported |
| STABLE — USDC/USDT0 | Passed | 12 observations passed | Both tests passed | Exported |

The base Arbitrum fork is block **517269005**; the native candidate tests use disposable fixture block **517269018**, with its own frozen local hash. Historical decision tests use the original observation blocks. Real DEX, token, Chainlink and Aave state is read from Arbitrum. The undeployed protocol's Catalogue, admitted models, authorities and funding are explicitly local fixtures. After the withdrawal cooldown, only oracle heartbeat timestamps are refreshed while preserving the archived answers.

**229 targeted Node tests and 15 isolated packaging tests passed**, with no failures or skips in the final runs. The live run exposed and corrected CLI module initialization, Forge test-signature selection, temporary Foundry path/permission configuration, and obsolete WETH/native-USDC example market addresses. Runtime-layout metadata was regenerated from the existing Solidity 0.8.38 artifacts. Nested disposable fork reads were serialized in the test operator adapter to avoid stalled concurrent cold-account reads. No production Solidity logic was changed.

Free RPCs were tried first and immutable cache entries reused. The successful final passes used **145 free HTTP requests, 611 Ankr fallback HTTP requests and 2525 cache hits**. These counts cover the successful passes, not earlier failed diagnostics or initial cache acquisition. Free archive limitations are retained as diagnostic results; paid archive entries are kept separately from the free-provider cache. Neither paid dRPC nor Alchemy was used in this reception.

The exported `rehearsal-dossier.json` files are deliberately **`admissionReady:false`**. They contain the exact instance, frozen configuration, raw test-report hashes and successful technical checks, with no vote/publication calldata. `evidence` and `bundle` reject these functional rehearsals. Existing histories are not recast as new untouched holdouts. Actual admission retains the full economic, transaction, stress and at-least-500-observation requirements. No network contract, signer session, service, live governance action or remote Git publication was executed.

## Automatic stress, operating costs and dossier delivery — 25 October 2026

The public toolkit now generates the original transaction and stress evidence through `execution`, without member-written Solidity tests or company services. `package` receives the complete campaign again and creates a checksum-indexed archive containing the unsigned proposal and original evidence. The workflow, factory guide, governance guide and repository introduction document both commands and resumption.

| Profile | Required automatic native tests | Cold measured transactions | Stress categories | Existing historical parity / candidate smoke tests |
| --- | --- | --- | --- | --- |
| EXPOSED — WETH/USDC | 11 passed | 6 passed | 5 passed | 12 observations / 2 tests passed |
| DN — WETH/USDC | 15 passed | 8 passed | 8 passed | 12 observations / 2 tests passed |
| STABLE — USDC/USDT0 | 11 passed | 6 passed | 5 passed | 12 observations / 2 tests passed |

These use the same real archived Arbitrum markets and fixed presets as the functional reception above, with disposable protocol authorities and test funding. No new parameter search or economic holdout is claimed. The automatic suite exercises canonical rebalances through real V3 swaps, native fee-to-USDC conversion, full and partial exits, guards against depth/capacity/oracle faults and withdrawal runs. DN also exercises variable-debt interest, ordinary hedge adjustment, flash-liquidity failure/atomicity and real Aave flash-loan repair. Injected shocks and refreshed future heartbeat timestamps are explicitly labelled test conditions.

Every measured operation runs in a fresh local Anvil node. The retained evidence includes its pre-state, runtime/configuration/calldata hashes, actual local receipt and postcondition comparison. Arbitrum L2 receipt costs are added to the native L1-only quote once. RPC L2 heights and the EVM's L1 block number are tracked separately. The immutable fee anchor is archived base block 517269005; protocol execution is a local overlay at fixture block 517269018 and subsequent controlled blocks. These are simulated transaction costs at an archived fee anchor, not live payments or future prices.

**243 targeted Node tests and 15 isolated packaging tests pass**, without failures or skips. They cover exact mandatory scenarios, delayed local receipts, interruption/resumption, changed input/report rejection and complete archive delivery for all three families. The full evidence-to-proposal/archive integration tests use **synthetic economic fixtures**; operator files are excluded and changed original evidence is rejected. The real short diagnostic campaigns remain `admissionReady:false`; full historical/economic reception and at least 500 parity observations are still required for a new vote-ready candidate. The tool cannot turn a functional rehearsal into an admission by packaging it.

Free RPCs and immutable cache entries are tried first, with explicitly authorized Ankr fallback for unavailable archived state. No paid dRPC or Alchemy endpoint is used in this reception. No production Solidity logic, protection bound, network contract, signer session, service or remote Git publication is changed. Local public source/documentation parity is verified after synchronization.

The successful final passes used **151 free HTTP requests, 495 Ankr fallback HTTP requests and 3627 cache hits**. These counters exclude earlier diagnostics and cache acquisition. The final local public readback verifies **327 mapped files and 80 Markdown links**, with **22 matching governance-test-keeper files**. All three profiles bind the same final tooling digest.

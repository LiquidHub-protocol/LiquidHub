# Autonomous execution validation

Revision: 26 October 2026. This is the current validation overview for EXPOSED, DN and STABLE pools, technical governance, chain-local depositor voting, approved factories and local Treasury conversions. See the [operating specification](AUTONOMOUS-PROTOCOL.md).

## Recorded local checks

The local commission-settlement campaign recorded the following results on 26 October. These are separate campaigns, not additive counts of unique tests.

| Scope | Recorded result |
| --- | --- |
| EXPOSED complete Solidity suite | 294 passed |
| Source conversion boundaries | 13 passed separately on each of the three pool suites |
| DN targeted Solidity checks | 115 passed |
| SwapTreasury | 22 passed |
| Technical governance | 132 passed |
| Factory | 100 passed; 13 network-fork cases skipped in this local campaign |
| Public keeper packages: EXPOSED / DN / STABLE / Treasury / governance | 120 / 128 / 120 / 39 / 76 passed |

The broader Node integration campaign passed 351 tests and skipped one conditional SQL test. Network forks were not rerun for that commission-settlement campaign. Historical fork receipts remain separate from these local results. No network contract was deployed, wallet/Safe transaction signed, service restarted or Git publication performed for these checks.

## Production layout and permissions

Standard/EXPOSED and STABLE each use seven deployed libraries; DN uses nine. The production toolchain is Foundry 1.8.5, Solidity 0.8.38, via-IR, one optimizer run and Paris EVM. Production artifacts must preserve at least 2,048 bytes of runtime headroom below EIP-170. The recorded shared Treasury runtime is 20,108 bytes and SwapTreasury is 16,107 bytes; fresh artifacts are checked before deployment. See the [library deployment catalogue](LIBRARY-DEPLOYMENT.md).

Public first mint, sealed installation, bounded Safe controls, protected source reserves, local conversion, uncapped surplus withdrawal and best-effort bounty payments form one operating model. Technical governance cannot adjust company economic rights or bounty amounts/caps. Depositor votes operate only through the received typed parameter interface; urgent DN HF repair remains independent.

## Reproducible source alignment

From the private source checkout, run `node app/scripts/governance/sync-public.cjs --check` to compare all managed contracts, keepers and documents by SHA-256, including the protocol overview and this validation page. Readback detects missing, different and stale owned source files. This is a local source-parity check; remote publication and live deployment receipts are separate evidence.

Current guides: [protocol architecture](PROTOCOL.md), [security controls](SECURITY.md), [Treasury accounting](TREASURY.md), [technical governance](GOVERNANCE-PUBLIC-GUIDE.md) and [library deployment](LIBRARY-DEPLOYMENT.md). Installation order and initial funding remain explicit requirements; enabled reward policies do not create an initial USDC budget.

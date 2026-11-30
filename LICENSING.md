# Liquid Hub licensing policy

The license declared in each file and the applicable license text control its use. This repository contains separately scoped BUSL, MIT and GPL material; third-party dependencies retain their original licenses.

## Core contracts and authorized factory instances

Files marked `SPDX-License-Identifier: BUSL-1.1`, including the protected pool, governance, catalogue, factory and rebate implementations, are covered by the [Business Source License 1.1](LICENSE).

The Additional Use Grant permits production interaction and integration with official Liquid Hub deployments. It also permits **any person**, including a keeper who is not a technical-governance member, to create, install, resume and operate an exact instance through an official factory using an active official model, its on-chain instance authorization and sealed configuration. No additional company signature or commercial permission is needed for these public execution functions.

The full grant also covers exact candidate factory, validator and constructor-bound network components created through the official canonical paths for public review and governance admission. A candidate deployment does not open user deposits or bypass catalogue and instance authorizations.

This permission continues after the executor leaves governance and while the authorized instance is being retired, maintained, withdrawn from or recovered. A governance membership benefit and permission to execute public maintenance are different rights.

The grant does not authorize unrelated production forks, changed economic bindings, unapproved templates/models or use of the Liquid Hub name and branding. The official deployment directory and authenticated on-chain catalogue identify the permitted deployments and models. Auditing, redistribution, modification and non-production testing remain subject to the full BUSL terms.

The stated Change Date is **2028-08-21**, when the applicable version changes to `GPL-2.0-or-later` under the license's terms. The Change Date and full Additional Use Grant are recorded in [LICENSE](LICENSE); this summary does not replace them.

## Public execution and integration code

Community pool keepers, the Treasury conversion keeper, the standalone governance keeper and their Node command, automation, script and test files are provided under the [MIT License](LICENSE-MIT). MIT-marked Solidity interfaces, registry/adapters, deployment scripts and tests retain their MIT license. They may be inspected, modified, redistributed and operated in production under that license.

This MIT permission for executor software does not relicense the BUSL contracts with which it interacts. Conversely, the core contract license does not make governance membership a prerequisite to running an authorized public keeper.

## GPL files and dependencies

Files marked `GPL-2.0-or-later`, including the native V3 tick-math and market-risk utilities, retain that license. Do not replace their SPDX notices with BUSL or MIT. Uniswap, OpenZeppelin, Chainlink, Aave and other dependencies retain the terms stated by their respective authors; copied or linked dependency code must preserve those notices.

## Trademarks

No software license grants rights to the Liquid Hub name, logos or branding. An independent fork must not represent itself as an official Liquid Hub deployment or product.

# Safe network availability

The automatically updated directory is maintained in the [Liquid Hub governance charter — Safe network availability](https://liquidhub.org/governance/charter#governance-safe-networks).

Use that table for the current production networks offered by Safe and the separately verified Liquid Hub Safes. The official Safe configuration is refreshed with a **six-hour server cache**. The last successful retrieval date is displayed; an unavailable upstream source is identified without presenting an older list as freshly checked. No fixed copy of the network list is maintained in this repository.

Liquid Hub Safe discovery does not require a pool. The existing governance indexer records `ChainSafeRegistered` events from the Arbitrum admission registry. The public reader uses those events only to discover chain IDs, then reads the Safe address back from the authenticated registry. A new registration refreshes discovery before the six-hour cache expires. The normal registration/indexer setup is required; a Safe created without a Liquid Hub registration cannot be attributed to the protocol by address similarity alone. No empty pool folder, `pools` row, pool deployment or website-list edit is required.

The local chain check uses the existing public network contexts and, when present, pool configurations. Code and multisig observations require two agreeing public RPC endpoints at the same chain/block. Successful checks are cached for six hours. If the registration is confirmed but local verification is not possible, the table shows **Registered · local verification pending**, with the registered address; it does not claim a verified local deployment. A previously received network context may supply its RPCs before any pool exists. Missing RPC/explorer metadata does not hide the registered Safe. Registered chains are also shown when absent from the currently cached Safe availability list, or when that list is unavailable; their availability column remains separate. A SQL event is not authoritative for the address, conflicting pool configuration cannot replace the registered Safe, and source failures do not authorize new registrations.

Matching addresses on different chains are not deployment evidence. Safe existence and registration do not establish catalogue admission or pool readiness.

See the [public governance guide](GOVERNANCE-PUBLIC-GUIDE.md) and [multichain operations guide](GOVERNANCE-MULTICHAIN-OPERATIONS.md) for the proposal, registration, admission and recovery rules.

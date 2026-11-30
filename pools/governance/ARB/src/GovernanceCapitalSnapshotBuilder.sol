// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {GovernanceCapitalSnapshots} from "./GovernanceCapitalSnapshots.sol";

interface ICapitalSnapshotBuilderSource {
    function capitalSnapshotBuilder() external view returns (GovernanceCapitalSnapshotBuilder);
}

/// @notice Stateless constructor bytecode supplied by the installed exposure journal.
/// The electorate deploys the recorder itself and retains its exclusive write authority.
contract GovernanceCapitalSnapshotBuilder {
    function initCode(address journal, address governor) external pure returns (bytes memory) {
        return abi.encodePacked(type(GovernanceCapitalSnapshots).creationCode, abi.encode(journal, governor));
    }
}

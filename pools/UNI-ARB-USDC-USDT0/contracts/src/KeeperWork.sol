// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

interface IKeeperWorkPool { function feeRecipient() external view returns (address); }
interface IKeeperWorkEscrow { function recordKeeperWork(address operator) external; }

library KeeperWork {
    /// Optional accounting must never delay the completed maintenance operation.
    function record(address vault, address operator) internal {
        bytes4 recipientSelector = IKeeperWorkPool.feeRecipient.selector;
        bytes4 recordSelector = IKeeperWorkEscrow.recordKeeperWork.selector;
        // A typed return can revert during ABI decoding even inside try/catch.
        // Copy at most one word from the optional getter and no data from the notification.
        assembly ("memory-safe") {
            let data := mload(0x40)
            mstore(data, recipientSelector)
            let ok := staticcall(18000, vault, data, 4, data, 32)
            if and(ok, eq(returndatasize(), 32)) {
                let recipient := mload(data)
                if and(gt(recipient, 0), iszero(shr(160, recipient))) {
                    mstore(data, recordSelector)
                    mstore(add(data, 4), shr(96, shl(96, operator)))
                    pop(call(45000, recipient, 0, data, 36, 0, 0))
                }
            }
        }
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
interface IObjectivePoolSafety {
    function governance() external view returns(address);
    function interfaceVersion() external view returns(uint16);
    function registerPool(address vault,address engine,address hedge,uint8 profile) external;
    function registerPoolForFamily(address vault,address engine,address hedge,uint8 profile,bytes32 protocolId) external;
    function assertEvidence(address vault,uint8 category,bytes32 incident) external view;
    function assertCleared(address vault,uint8 category,bytes32 incident) external view;
    function isPrincipalDrain(address vault,bytes32 incident) external view returns(bool);
    function ratifyPrincipalDrain(address vault,bytes32 incident) external;
}

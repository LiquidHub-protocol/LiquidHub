// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
/// @dev Legacy ballot/registry unit fixture ONLY. Objective predicates and
/// cryptographic principal witnesses are exercised with the real verifier.
contract ObjectiveSafetyMock {
    uint16 public constant interfaceVersion=1;
    address public immutable governance;
    bool public allowed=true;
    bool public principalDrain;
    bool public ratified;
    uint256 public minimumEvidenceGas;
    uint8 public failure;
    error InvalidEvidence();
    error InsufficientObservationGas();
    error UnexpectedVerifierFailure();
    constructor(address governor){governance=governor;}
    function setAllowed(bool value) external {allowed=value;}
    function setPrincipalDrain(bool value) external {principalDrain=value;}
    function setMinimumEvidenceGas(uint256 value) external {minimumEvidenceGas=value;}
    function setFailure(uint8 value) external {failure=value;}
    function registerPool(address,address,address,uint8) external view {require(msg.sender==governance);}
    function registerPoolForFamily(address,address,address,uint8,bytes32) external view {require(msg.sender==governance);}
    function assertEvidence(address,uint8,bytes32) external view {
        if(failure==1)assembly("memory-safe"){revert(0,0)}
        if(failure==2)assert(false);
        if(failure==3)revert InsufficientObservationGas();
        if(failure==4){uint256 before=gasleft();while(before-gasleft()<4_500_000){}revert InvalidEvidence();}
        if(failure==5)revert UnexpectedVerifierFailure();
        if(!allowed||(principalDrain&&ratified)||gasleft()<minimumEvidenceGas)revert InvalidEvidence();
    }
    function isPrincipalDrain(address,bytes32) external view returns(bool){return principalDrain;}
    function ratifyPrincipalDrain(address,bytes32) external {require(msg.sender==governance&&principalDrain&&!ratified);ratified=true;}
}

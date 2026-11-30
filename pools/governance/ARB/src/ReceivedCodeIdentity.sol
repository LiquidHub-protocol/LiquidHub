// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

/// @notice Genesis code families, independent of a proposed DEX's getters.
/// Only compiler-reported immutable/link ranges may be supplied at genesis.
/// Neither a proposal nor a vote can add masks or change a received family.
contract ReceivedCodeIdentity {
    struct Rule {bytes32 normalizedHash;uint32 size;uint32[] offsets;uint8[] lengths;uint8 role;}
    mapping(bytes32=>Rule) private _rules;
    bytes32 public immutable constitution;
    error InvalidIdentity();
    constructor(bytes32[] memory ids,Rule[] memory rules){
        if(ids.length==0||ids.length!=rules.length||ids.length>32)revert InvalidIdentity();
        for(uint256 i;i<ids.length;++i){
            Rule memory r=rules[i];
            if(ids[i]==0||_rules[ids[i]].normalizedHash!=0||r.normalizedHash==0||r.size==0||r.size>24576
                ||r.offsets.length!=r.lengths.length||r.offsets.length>256||r.role==0||r.role>5)revert InvalidIdentity();
            uint256 previousEnd;
            for(uint256 j;j<r.offsets.length;++j){
                if(r.lengths[j]==0||r.offsets[j]<previousEnd||uint256(r.offsets[j])+r.lengths[j]>r.size)revert InvalidIdentity();
                previousEnd=uint256(r.offsets[j])+r.lengths[j];
            }
            _rules[ids[i]]=r;
        }
        constitution=keccak256(abi.encode(ids,rules));
    }
    function rule(bytes32 id)external view returns(Rule memory){return _rules[id];}
    function assertIdentity(address target,bytes32 id)external view returns(uint8){return _assert(target.code,id);}
    function assertRawIdentity(bytes calldata code,bytes32 id)external view returns(uint8){return _assert(code,id);}
    function _assert(bytes memory code,bytes32 id)private view returns(uint8){
        Rule storage r=_rules[id];
        if(r.normalizedHash==0||code.length!=r.size)revert InvalidIdentity();
        for(uint256 i;i<r.offsets.length;++i)for(uint256 j;j<r.lengths[i];++j)code[uint256(r.offsets[i])+j]=0;
        if(keccak256(code)!=r.normalizedHash)revert InvalidIdentity();
        return r.role;
    }
}

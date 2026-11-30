// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {F, StandardVault} from "./NativeFactoryFixture.sol";
import {NativeMemberInstallationFixture} from "./NativeFeeRebate.t.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {TechnicalGovernance} from "liquidhub-governance/TechnicalGovernance.sol";

contract SameMarketProfilesForkTest is NativeMemberInstallationFixture {
    uint256 private constant EXPOSED_BLOCK = 490_037_035;
    uint256 private constant FINAL_DUPLICATE_BLOCK = 522_481_448;

    struct Installed {
        G.InstanceRequest request;
        bytes32 identity;
        F.Suite components;
    }

    function _proposalAuthor() internal view override returns (address) {
        return installationAuthor;
    }

    function _installByVote() private returns (Installed memory installed) {
        uint256 id = _configurationReadyForExecution(nativeProfile, true);
        TechnicalGovernance.Proposal memory ballot = gov.proposal(id);
        assertFalse(ballot.founderFactory);
        assertEq(gov.proposalAuthor(id), alice);
        assertEq(ballot.recusedSeat, gov.memberSeat(alice));
        assertGe(ballot.yes, ballot.quorum);
        assertEq(ballot.yes, 99);
        gov.execute(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Executed));
        assertEq(vm.getBlockTimestamp(), _archiveTimestamp);
        _deploySuite();
        G.InstanceAuthorization memory authorization = catalogue.authorization(config.instanceId);
        assertNotEq(authorization.decisionId, bytes32(0));
        assertTrue(gov.installationFinalized(suite.vault));
        installed.request = authorization.request;
        installed.identity = catalogue.externalAddressReview().identityOf(installed.request);
        installed.components = suite;
        assertEq(registry.poolForIdentity(installed.identity), suite.vault);
        assertEq(registry.getVault(suite.vault).dexPool, config.dexPool);
        assertEq(registry.getVault(suite.vault).protocolId, bytes32("UNISWAP_V3"));
        assertEq(registry.getVault(suite.vault).token0, WETH);
        assertEq(registry.getVault(suite.vault).token1, USDC);
        emit log_named_uint("Votes in favour", ballot.yes);
        emit log_named_uint("Headcount quorum", ballot.quorum);
    }

    function _fundUser(Installed memory installed, address depositor) private returns (uint256 shares) {
        suite = installed.components;
        _invest(depositor);
        (shares,,,,,,,,) = StandardVault(payable(suite.vault)).userInfo(depositor);
        assertGt(shares, 0);
    }

    function testOneGovernorInstallsExposedThenDnAndRejectsBothDuplicates() public {
        string memory rpc = vm.envOr("AUDIT_FORK_RPC", string(""));
        if (bytes(rpc).length == 0) {
            require(!vm.envOr("LIQUIDHUB_FULL_TESTS", false), "Arbitrum archive required");
            vm.skip(true);
            return;
        }
        uint256 forkId = vm.createSelectFork(rpc, EXPOSED_BLOCK);
        assertEq(block.chainid, 42161);
        _prepareOnSelectedNativeFork(G.Profile.EXPOSED);
        _selectInstallationAuthor(alice);
        _publishModelForPool(nativeProfile);
        Installed memory exposed = _installByVote();
        assertEq(exposed.components.hedge, address(0));
        assertEq(catalogue.instanceCount(), 1);
        emit log_named_uint("EXPOSED shares for 50 USDC (raw)", _fundUser(exposed, address(0xD390)));
        F.PoolConfig memory exposedConfig = config;
        bytes32 exposedRoot = templateRoot;

        // Preserve the governor, catalogue, factory, validator, oracle addresses and market.
        uint256 firstExecution = vm.getBlockTimestamp();
        vm.rollFork(_nativeForkBlock());
        _archiveTimestamp = vm.getBlockTimestamp();
        nativeProfile = G.Profile.DN;
        config.instanceId = keccak256(abi.encode("NATIVE", nativeProfile));
        config.modelId = keccak256(abi.encode("NATIVE_MODEL", nativeProfile));
        _configureNativeHedge();
        delete creationCodes;
        delete componentProofs;
        _templates(nativeProfile);
        _publishNativeModel(nativeProfile);
        assertGt(_archiveTimestamp - 11 days, firstExecution);
        vm.warp(_archiveTimestamp - 11 days);
        assertGe(vm.getBlockTimestamp(), gov.nextTechnicalOpening(gov.memberSeat(alice)));
        Installed memory dn = _installByVote();
        assertGt(dn.components.hedge.code.length, 0);
        assertNotEq(exposed.components.vault, dn.components.vault);
        assertNotEq(exposed.identity, dn.identity);
        assertEq(registry.getVault(dn.components.vault).dexPool, exposedConfig.dexPool);
        assertEq(registry.getVault(exposed.components.vault).strategyId, bytes32("EXPOSED"));
        assertEq(registry.getVault(dn.components.vault).strategyId, bytes32("DELTA_NEUTRAL"));
        emit log_named_uint("DN shares for 50 USDC (raw)", _fundUser(dn, address(0xD391)));

        // Both vaults exist before either duplicate application. Each application has a fresh
        // instance, another member as author and a funded keeper attestation.
        _assertOccupiedNativeIdentity(dn.request, dn.identity);
        uint256 dnRejectedAt = vm.getBlockTimestamp();
        vm.clearMockedCalls();
        vm.rollFork(FINAL_DUPLICATE_BLOCK);
        assertGt(vm.getBlockTimestamp(), dnRejectedAt);
        nativeProfile = G.Profile.EXPOSED;
        config = exposedConfig;
        templateRoot = exposedRoot;
        suite = exposed.components;
        _assertOccupiedNativeIdentity(exposed.request, exposed.identity);

        assertEq(vm.activeFork(), forkId);
        assertEq(catalogue.instanceCount(), 2);
        assertEq(registry.marketVaultCount(config.dexPool), 2);
        assertEq(registry.poolForIdentity(exposed.identity), exposed.components.vault);
        assertEq(registry.poolForIdentity(dn.identity), dn.components.vault);
        assertTrue(registry.isCanonicalActive(exposed.components.vault));
        assertTrue(registry.isCanonicalActive(dn.components.vault));
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {RemotePoolCoordinatorBaseFixture} from "./RemotePoolCoordinatorFork.t.sol";
import {CommissionForkProofs as P} from "./CommissionForkProofs.sol";
import {Vm} from "forge-std/Vm.sol";
import {FactoryTypes as F} from "../src/FactoryTypes.sol";
import {NativeV3Dossier} from "../src/NativeV3Dossier.sol";
import {PoolSuiteInstaller} from "../src/PoolSuiteInstaller.sol";
import {GovernanceTypes as G} from "liquidhub-governance/GovernanceTypes.sol";
import {PoolAuthorTerms} from "liquidhub-governance/PoolAuthorTerms.sol";
import {RemoteNetworkTypes as N} from "liquidhub-governance/multichain/RemoteNetworkTypes.sol";
import {FinalizedStateProofVerifier as V} from "liquidhub-governance/FinalizedStateProofVerifier.sol";
import {GovernanceCrossChainTypes as C} from "liquidhub-governance/multichain/GovernanceCrossChainTypes.sol";
import {
    FinalizedCheckpointReceiver as Checkpoints
} from "liquidhub-governance/multichain/FinalizedCheckpointReceiver.sol";
import {
    GovernanceEligibilityMirror as Eligibility
} from "liquidhub-governance/multichain/GovernanceEligibilityMirror.sol";
import {LiquidHubVaultRegistry as Registry} from "registry/LiquidHubVaultRegistry.sol";
import {GovernanceFeeRebate as Revenue} from "liquidhub-governance/GovernanceFeeRebate.sol";
import {MultiUserVault as Vault} from "standard/MultiUserVault.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {ISwapRouter} from "v3-periphery/contracts/interfaces/ISwapRouter.sol";

contract VotedCommissionBaseFixture is RemotePoolCoordinatorBaseFixture {
    struct Source {
        address founder;
        address governor;
        address catalogue;
        address gateway;
        address commands;
        bytes32 commandsRuntime;
        address membership;
        bytes32 membershipRuntime;
    }

    struct Dossier {
        G.ModelPublication model;
        G.InstanceRequest request;
        F.ChainBindings bindings;
        bytes configuration;
        bytes descriptor;
        bytes32 destinationRuntime;
        bytes32 network;
        P.Account validation;
    }
    Source private source;
    G.ModelPublication private destinationModel;
    F.Suite private installed;
    address private workspace;
    address private author;
    uint16 private proposedRate;
    uint256 private openingBlock;
    uint256[2] private treasuryBefore;
    uint256[2] private commission;
    uint256[2] private authorShare;

    function initialize(Source calldata s, address beneficiary, uint16 rate, uint256 height) external {
        source = s;
        author = beneficiary;
        proposedRate = rate;
        openingBlock = height;
        super.setUp();
        assertEq(block.chainid, 8453);
    }

    function _forkBlock() internal view override returns (uint256) {
        return openingBlock;
    }

    function _sourceBindings() internal override {
        cfg.sourceGovernance = source.governor;
        cfg.sourceCatalogue = source.catalogue;
        cfg.sourceGateway = source.gateway;
        cfg.sourceCommandJournal = source.commands;
        cfg.sourceCommandJournalCodeHash = source.commandsRuntime;
        cfg.sourceMembershipJournal = source.membership;
        cfg.sourceMembershipJournalCodeHash = source.membershipRuntime;
        cfg.founder = source.founder;
    }

    function _prepareCommand(G.ModelPublication memory model) internal override {
        // Retain only the Base model. An installation must arrive from an executed Arbitrum ballot.
        destinationModel = model;
        poolConfig.commissionBps = proposedRate;
        poolConfig.botOperator = address(0);
    }

    function _poolConfiguration() internal view override returns (bytes memory) {
        return
            bytes.concat(abi.encode(poolConfig), abi.encode(author, keeper, uint256(0.1 ether), PoolAuthorTerms.MARKER));
    }

    function dossier() external returns (Dossier memory d) {
        d.model = destinationModel;
        d.configuration = _poolConfiguration();
        d.bindings = validator.chainBindings();
        d.destinationRuntime = address(coordinator).codehash;
        d.network = cfg.network;
        bytes32 hash = keccak256(d.configuration);
        validator.recordDossier(d.configuration, d.model.profile);
        bytes32 slot = NativeV3Dossier.receiptSlot(hash, d.model.profile);
        d.validation =
            P.Account(address(validator), address(validator).codehash, slot, vm.load(address(validator), slot));
        assertEq(d.validation.value, bytes32(uint256(1)));
        d.descriptor = validator.dependencyDescriptor(poolConfig, d.model.profile);
        bytes32 installation = factory.previewInstallationHash(
            poolConfig.instanceId, validator, d.model.templateRoot, d.model.profile, d.configuration
        );
        d.request = G.InstanceRequest(
            poolConfig.instanceId,
            d.model.modelId,
            hash,
            validator.economicHash(poolConfig),
            installation,
            poolConfig.calibrationDigest,
            8453,
            poolConfig.fee, keccak256("tested RPC capabilities")
        );
    }

    function keeperEvidence(bytes32 identity, uint64 timestamp)
        external
        returns (P.Account memory attestation, P.Account memory absence)
    {
        vm.warp(timestamp);
        vm.deal(keeper, 1 ether);
        bytes memory raw = _poolConfiguration();
        vm.prank(keeper);
        factory.attestKeeper(raw, "tested RPC capabilities", 2);
        bytes32 key = PoolAuthorTerms.proofSlot(keccak256(raw), keeper, keccak256("tested RPC capabilities"));
        attestation = P.Account(address(factory), address(factory).codehash, key, vm.load(address(factory), key));
        assertEq(uint256(attestation.value), timestamp);
        bytes32 slot = Registry(components.registry).poolIdentitySlot(identity);
        absence = P.Account(components.registry, components.registry.codehash, slot, vm.load(components.registry, slot));
        assertEq(absence.value, 0);
    }

    function receiveVote(bytes calldata encoded, N.DependencyReview calldata review, bytes32 commitment) external {
        command = abi.decode(encoded, (N.Installation));
        assertEq(keccak256(encoded), commitment);
        assertEq(command.envelope.configurationHash, keccak256(_poolConfiguration()));
        bytes32 digest = keccak256(abi.encode(cfg.sourceGateway, command.envelope));
        (V.State memory s, bytes[] memory p) = _state(N.installationKey(digest), commitment);
        // A different fee configuration cannot consume the very same proven vote.
        N.Installation memory changedReport = command;
        changedReport.authorization.request.rpcReportDigest = keccak256("substituted in transit");
        vm.expectRevert();
        coordinator.importInstallation(changedReport, s, p, factoryCertificate, validatorCertificate, riskCertificate);
        N.Installation memory altered = command;
        F.PoolConfig memory other = poolConfig;
        other.commissionBps = 1000;
        altered.configuration =
            bytes.concat(abi.encode(other), abi.encode(author, keeper, uint256(0.1 ether), PoolAuthorTerms.MARKER));
        vm.expectRevert();
        coordinator.importInstallation(altered, s, p, factoryCertificate, validatorCertificate, riskCertificate);
        assertTrue(
            coordinator.importInstallation(command, s, p, factoryCertificate, validatorCertificate, riskCertificate)
        );
        assertFalse(
            coordinator.importInstallation(command, s, p, factoryCertificate, validatorCertificate, riskCertificate)
        );
        (V.State memory state, bytes[][] memory paths) = _dependencyState(review, 0);
        assertTrue(coordinator.installationBook().refreshDependencyProofs(poolConfig.instanceId, review, state, paths));
    }

    function startInstallation() external {
        // Rolling to the execution block restores the archive balance of this
        // synthetic operator. Fund its gas wallet again before its real attestation.
        vm.deal(keeper, 1 ether);
        vm.startPrank(keeper);
        factory.attestKeeper(command.configuration, "different report after the vote", 2);
        workspace = factory.start(poolConfig.instanceId, command.configuration, poolPrefixes[0], poolProofs[0]);
        vm.stopPrank();
    }

    function advanceInstallation(uint256 component) external {
        vm.prank(keeper);
        factory.advance(poolConfig.instanceId, poolPrefixes[component], poolProofs[component]);
    }

    function finishInstallation() external {
        vm.expectRevert(PoolAuthorTerms.KeeperNotReady.selector);
        factory.finish(poolConfig.instanceId);
        vm.prank(keeper);
        factory.attestKeeper(command.configuration, "tested RPC capabilities", 2);
        vm.prank(keeper);
        factory.finish(poolConfig.instanceId);
        installed = PoolSuiteInstaller(workspace).suite();
        assertEq(Vault(payable(installed.vault)).commissionRate(), proposedRate);
        Revenue escrow = Revenue(installed.rebate);
        assertEq(escrow.NORMAL_BPS(), proposedRate);
        assertEq(escrow.AUTHOR_BPS(), 100);
        assertEq(escrow.poolAuthor(), author);
        assertEq(escrow.authorKeeper(), keeper);
        assertTrue(escrow.authorCovered());
    }

    function deposit() external {
        _invest(installed);
    }

    function depositorShares() external view returns (uint256 shares) {
        (shares,,,,,,,,) = Vault(payable(installed.vault)).userInfo(user);
    }

    function setAuthorRateAsChainSafe(uint16 bps) external {
        Revenue escrow = Revenue(installed.rebate);
        assertEq(escrow.authorRateSafe(),cfg.companySafe);
        assertNotEq(cfg.companySafe,cfg.founder);
        vm.expectRevert(Revenue.AuthorRateSafeOnly.selector);
        vm.prank(cfg.founder); escrow.setAuthorRateBps(bps);
        vm.expectRevert(Revenue.AuthorRateSafeOnly.selector);
        vm.prank(address(coordinator)); escrow.setAuthorRateBps(bps);
        vm.prank(cfg.companySafe); escrow.setAuthorRateBps(bps);
        assertEq(escrow.AUTHOR_BPS(),bps);
        assertEq(escrow.NORMAL_BPS(),proposedRate);
    }

    function generateFees() external {
        address trader = address(0xBAC7);
        uint256 amount = 250e6;
        deal(USDC, trader, amount);
        vm.startPrank(trader);
        IERC20(USDC).approve(ROUTER, type(uint256).max);
        IERC20(WETH).approve(ROUTER, type(uint256).max);
        // Reuse the trader's proceeds to produce measurable fees even on the
        // six-decimal leg of this five-dollar LP position.
        for (uint256 i; i < 16; ++i) {
            uint256 bought = ISwapRouter(ROUTER)
                .exactInputSingle(
                    ISwapRouter.ExactInputSingleParams(USDC, WETH, 500, trader, block.timestamp, amount, 0, 0)
                );
            amount = ISwapRouter(ROUTER)
                .exactInputSingle(
                    ISwapRouter.ExactInputSingleParams(WETH, USDC, 500, trader, block.timestamp, bought, 0, 0)
                );
        }
        vm.stopPrank();
    }

    function collect() external returns (address depositor, uint64 from, uint64 until) {
        Revenue escrow = Revenue(installed.rebate);
        from = escrow.boundaryTimestamp();
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 2);
        until = uint64(vm.getBlockTimestamp());
        treasuryBefore = [IERC20(WETH).balanceOf(components.treasury), IERC20(USDC).balanceOf(components.treasury)];
        uint256[2] memory oldCredits = [escrow.authorCredit0(), escrow.authorCredit1()];
        uint256[2] memory oldReserves = [escrow.reserved0(), escrow.reserved1()];
        vm.recordLogs();
        Vault(payable(installed.vault)).syncFeesForDeposits();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter != installed.rangeManager
                    || logs[i].topics[0] != keccak256("FeesCollectedForVault(uint256,uint256)")
            ) continue;
            uint256[2] memory gross = abi.decode(logs[i].data, (uint256[2]));
            for (uint256 j; j < 2; ++j) {
                IERC20 token = IERC20(j == 0 ? WETH : USDC);
                commission[j] = gross[j] * proposedRate / 10000;
                authorShare[j] = gross[j] * escrow.AUTHOR_BPS() / 10000;
                assertGt(authorShare[j], 0, "both token legs must pay a measurable author share");
                uint256 reserve = commission[j] - gross[j] * (proposedRate - 200) / 10000;
                uint256 credit = j == 0 ? escrow.authorCredit0() : escrow.authorCredit1();
                assertEq(credit - oldCredits[j], authorShare[j]);
                assertEq((j == 0 ? escrow.reserved0() : escrow.reserved1()) - oldReserves[j], reserve);
                assertEq(
                    token.balanceOf(components.treasury) - treasuryBefore[j], commission[j] - authorShare[j] - reserve
                );
                uint256 beforeWallet = token.balanceOf(author);
                escrow.claimAuthor(address(token));
                assertEq(token.balanceOf(author) - beforeWallet, credit);
                emit log_named_uint(j == 0 ? "gross WETH (wei)" : "gross USDC (micro-USDC)", gross[j]);
                emit log_named_uint("protocol commission", commission[j]);
                emit log_named_uint("author share paid", authorShare[j]);
            }
            return (user, from, until);
        }
        revert("no LP fee collection");
    }

    function settle(C.Eligibility calldata x, bytes32 commitment) external {
        bytes32 key = C.eligibilityKey(x.wallet, x.from, x.until);
        assertFalse(x.eligible);
        assertEq(x.wallet, user);
        assertEq(commitment, C.eligibilityHash(42161, cfg.sourceNetwork, source.membership, x));
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(x.until + 2);
        (V.State memory s, bytes[] memory p) =
            _journalState(source.membership, source.membershipRuntime, key, commitment);
        Eligibility mirror = Eligibility(components.eligibilityMirror);
        mirror.submit(
            x, Checkpoints.Proof(s, p), Eligibility.SourceIdentity(Eligibility.Identity.Unknown, new bytes[](0))
        );
        Revenue escrow = Revenue(installed.rebate);
        assertGt(escrow.settle(user, 32), 0);
        escrow.settle(escrow.BURNED_SHARES(), 32);
        assertEq(escrow.reserved0(), 0);
        assertEq(escrow.reserved1(), 0);
        for (uint256 i; i < 2; ++i) {
            uint256 paid = IERC20(i == 0 ? WETH : USDC).balanceOf(components.treasury) - treasuryBefore[i];
            assertEq(paid, commission[i] - authorShare[i]);
            emit log_named_uint(i == 0 ? "final Treasury WETH (wei)" : "final Treasury USDC (micro-USDC)", paid);
        }
    }
}

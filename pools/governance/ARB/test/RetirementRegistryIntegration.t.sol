// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {GovernanceExecutionLib} from "../src/GovernanceExecutionLib.sol";
import {GovernanceCapitalSnapshots} from "../src/GovernanceCapitalSnapshots.sol";
import {ElectorateSnapshots} from "../src/ElectorateSnapshots.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";
import {IGovernanceLifecycleRegistry} from "../src/interfaces/IGovernanceIntegration.sol";
import {IObjectivePoolSafety} from "../src/interfaces/IObjectivePoolSafety.sol";
import {ObjectiveSafetyMock} from "./ObjectiveSafetyMock.sol";
import {LiquidHubVaultRegistry} from "registry/LiquidHubVaultRegistry.sol";
import {RegistryMockToken, RegistryMockPool} from "registry/../test/LiquidHubVaultRegistry.t.sol";
import {LifecycleManager, LifecycleEngine, LifecycleVault} from "registry/../test/GovernanceLifecycle.t.sol";

contract RetirementCapitalFixture {
    function snapshot(uint256) external pure returns (GovernanceCapitalSnapshots.Snapshot memory s) {
        s.total = 100;
        s.yes = 100;
        s.valid = true;
        s.complete = true;
    }

    function quorum(uint256, bool) external pure returns (uint256) { return 25; }
}

contract RetirementSnapshotsFixture {
    GovernanceCapitalSnapshots public immutable capitalSnapshots;
    constructor(address capital) { capitalSnapshots = GovernanceCapitalSnapshots(capital); }
}

contract RetirementGovernorFixture {
    TechnicalGovernance.Proposal private proposal;
    mapping(uint256 => mapping(address => bool)) private rotationConsent;

    function configure(LiquidHubVaultRegistry registry, address voting, address catalogue, address journal) external {
        registry.configureProtocol(voting, catalogue, journal);
    }

    function register(LiquidHubVaultRegistry registry, address vault, address engine) external {
        registry.registerBootstrapVault(vault, engine, address(0), bytes32("model"), 0, bytes32("UNISWAP_V3"), 1);
    }

    function finalize(
        LiquidHubVaultRegistry registry,
        ElectorateSnapshots snapshots,
        address vault,
        uint256 snapshotId,
        uint256 proposalId
    ) external {
        proposal.action = T.Action.RetirePool;
        proposal.payload = abi.encode(vault, uint8(1), bytes32("evidence"));
        proposal.root = bytes32("root");
        proposal.yes = 2;
        proposal.quorum = 2;
        GovernanceExecutionLib.Dependencies memory d;
        d.registry = IGovernanceLifecycleRegistry(address(registry));
        d.snapshots = snapshots;
        GovernanceExecutionLib.finalizeResult(proposal, d, false, snapshotId, proposalId);
    }

    function execute(LiquidHubVaultRegistry registry, IObjectivePoolSafety safety, uint256 proposalId) external {
        require(proposal.result == TechnicalGovernance.Result.Adopted);
        GovernanceExecutionLib.Dependencies memory d;
        d.registry = IGovernanceLifecycleRegistry(address(registry));
        d.safety = safety;
        bytes32 decision = keccak256(abi.encode(address(this), proposalId, proposal.root));
        GovernanceExecutionLib.executeAction(
            d, proposal.action, proposal.payload, decision, proposal.eta, rotationConsent
        );
    }

    function root() external view returns (bytes32) { return proposal.root; }
}

contract RetirementRegistryIntegrationTest is Test {
    RetirementGovernorFixture private governor;
    LiquidHubVaultRegistry private registry;
    LifecycleVault[] private vaults;

    function setUp() public {
        governor = new RetirementGovernorFixture();
        registry = new LiquidHubVaultRegistry(address(governor));
        address voting = address(new RegistryMockToken());
        address journal = address(new RegistryMockToken());
        address catalogue = address(new RegistryMockToken());
        governor.configure(registry, voting, catalogue, journal);
        for (uint256 i; i < 11; ++i) {
            address a = address(new RegistryMockToken());
            address b = address(new RegistryMockToken());
            LifecycleManager manager = new LifecycleManager(address(new RegistryMockPool(a, b)), a, b);
            LifecycleEngine engine = new LifecycleEngine(address(manager), voting);
            manager.setEngine(address(engine));
            LifecycleVault vault = new LifecycleVault(
                address(manager), a, b, address(governor), address(registry), voting, journal
            );
            manager.setVault(address(vault));
            governor.register(registry, address(vault), address(engine));
            vault.start();
            registry.markPoolStarted(address(vault));
            vaults.push(vault);
        }
    }

    function testDifferentSnapshotAndProposalIdsReserveAndExecuteOnRealRegistry() public {
        uint256 snapshotId = 7;
        uint256 proposalId = 13;
        RetirementCapitalFixture capital = new RetirementCapitalFixture();
        RetirementSnapshotsFixture snapshots = new RetirementSnapshotsFixture(address(capital));
        LifecycleVault vault = vaults[0];

        governor.finalize(registry, ElectorateSnapshots(address(snapshots)), address(vault), snapshotId, proposalId);
        bytes32 decision = keccak256(abi.encode(address(governor), proposalId, governor.root()));
        (bytes32 reserved, uint64 revision) = registry.closureReservations(address(vault));
        assertEq(reserved, decision);
        assertEq(revision, registry.closureRevision());
        assertEq(registry.reservedClosures(), 1);

        governor.execute(registry, IObjectivePoolSafety(address(new ObjectiveSafetyMock(address(governor)))), proposalId);
        assertEq(registry.activeVaultCount(), 10);
        assertEq(registry.reservedClosures(), 0);
        assertEq(vault.lifecycle(), 1);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
import {GovernanceCommandJournal, ICommandCatalogue} from "../src/multichain/GovernanceCommandJournal.sol";
import {GovernanceChainGateway} from "../src/GovernanceChainGateway.sol";
import {GovernanceExtensionRegistry} from "../src/GovernanceExtensionRegistry.sol";
import {GovernanceTreasuryInstallationGuard}from "../src/GovernanceTreasuryInstallationGuard.sol";
import {RemoteNetworkTypes} from "../src/multichain/RemoteNetworkTypes.sol";
import {ObjectiveSafetyMock} from "./ObjectiveSafetyMock.sol";
import {IObjectivePoolSafety} from "../src/interfaces/IObjectivePoolSafety.sol";
import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {Test} from "forge-std/Test.sol";
import {TechnicalGovernance} from "../src/TechnicalGovernance.sol";
import {GovernanceCapitalSnapshotBuilder} from "../src/GovernanceCapitalSnapshotBuilder.sol";
import {ElectorateSnapshots} from "../src/ElectorateSnapshots.sol";
import {GovernanceMembership} from "../src/GovernanceMembership.sol";
import {GovernanceBallotLib} from "../src/GovernanceBallotLib.sol";
import {GovernanceExecutionLib} from "../src/GovernanceExecutionLib.sol";
import {GovernanceExposureJournal} from "../src/GovernanceExposureJournal.sol";
import {PoolCatalogue} from "../src/PoolCatalogue.sol";
import {PoolExternalAddressReview} from "../src/PoolExternalAddressReview.sol";
import {ExternalDependencyLib} from "../src/ExternalDependencyLib.sol";
import {GovernanceTypes as T} from "../src/GovernanceTypes.sol";
import {
    IGovernanceExposureJournal,
    IGovernanceLifecycleRegistry,
    IPoolCatalogue,
    IGovernanceBountyRecipient
} from "../src/interfaces/IGovernanceIntegration.sol";

contract CapacityVoteTarget {
    uint64 public maxPoolTvlUsd = 5_000_000;
    uint8 public capacityChangeMask = 0x43;
    uint64 public lastCapacityOrder;
    bool public reject;

    function pauseController() external view returns (address) { return address(this); }
    function rejectChanges(bool state) external { reject = state; }
    function applyCapacityTier(uint8 tier, uint64 order) external {
        require(!reject, "controller unavailable");
        maxPoolTvlUsd = tier == 2 ? 5_000_000 : (uint64(tier) + 1) * 1_000_000;
        capacityChangeMask = 0x40 | uint8(7 ^ (1 << tier));
        lastCapacityOrder = order;
    }
}

contract PositionSourceMock {
    GovernanceExposureJournal public journal;
    mapping(address => uint256) public balance;
    mapping(address => uint256) public credited;
    uint256 public totalShares;
    uint256 public nav;
    bool public broken;
    bool public busy;

    constructor(GovernanceExposureJournal j) {
        journal = j;
    }

    function governanceExposureJournal() external view returns (address) {
        return address(journal);
    }

    function checkpointAccountingBusy() external view returns (bool) {
        return busy;
    }

    function rangeManager() external view returns (address) {
        return address(this);
    }

    function refreshPriceCache() external view {
        require(!broken);
    }

    function getCurrentPortfolioValue() external view returns (uint256) {
        require(!broken);
        return nav;
    }

    function setNav(uint256 v) external {
        nav = v;
    }

    function setBroken(bool b) external {
        broken = b;
    }

    function setBusy(bool b) external {
        busy = b;
    }

    function invest(address wallet, uint256 value) external {
        balance[wallet] += value * 1e10;
        credited[wallet] += value;
        totalShares += value * 1e10;
        nav += value;
        journal.recordExposure(wallet, balance[wallet], credited[wallet], false);
    }

    function withdraw(address wallet, uint256 value) external {
        balance[wallet] -= value * 1e10;
        credited[wallet] -= value;
        totalShares -= value * 1e10;
        nav -= value;
        journal.recordExposure(wallet, balance[wallet], credited[wallet], true);
    }
}

contract GovernanceRegistryMock {
    address public owner;
    uint256 public activeVaultCount = 11;
    function activePoolsOnChain(uint256) external view returns(uint256) { return activeVaultCount; }
    bool public failReservations;
    mapping(address=>bool) public safetyClosed;
    mapping(address=>bytes32) public protectionModel;
    function setProtectionModel(address vault,bytes32 modelId) external {protectionModel[vault]=modelId;isCanonicalActive[vault]=true;}
    function closeBySafe(address vault) external {if(!safetyClosed[vault])--activeVaultCount;safetyClosed[vault]=true;isCanonicalActive[vault]=false;}
    function governancePools(address vault) external view returns(address,address,bytes32,uint8,uint8,bool,bool){return(address(0),address(0),protectionModel[vault],0,safetyClosed[vault]?1:0,isCanonicalActive[vault],safetyClosed[vault]);}

    function setReservationsFail(bool fail) external {
        failReservations = fail;
    }
    bool public noInvestableSources;

    mapping(bytes32 => address) public poolForIdentity;
    struct Availability {
        uint64 closedAt;
        uint64 reopenedAt;
    }
    Availability[] public sourceAvailabilityPeriods;

    function sourceAvailabilityCount() external view returns (uint256) {
        return sourceAvailabilityPeriods.length;
    }

    function historicalAvailability(uint64 from, uint64 until) external {
        sourceAvailabilityPeriods.push(Availability(from, until));
    }
    mapping(address => bool) public isCanonicalActive;
    mapping(address => uint64) public nextCapacityChangeAt;
    bool public insufficientDepositPeers;
    function setDepositFloorUnavailable(bool flag) external { insufficientDepositPeers = flag; }
    function requireDepositFloor(address) external view { require(!insufficientDepositPeers, "deposit floor"); }

    function recordCapacityChange(address vault) external onlyOwner {
        require(isCanonicalActive[vault] && block.timestamp >= nextCapacityChangeAt[vault], "capacity cooldown");
        nextCapacityChangeAt[vault] = uint64(block.timestamp + 30 days);
    }
    mapping(bytes32 => address) public reservations;
    mapping(address => bytes32) public reservationOfVault;

    constructor(address o) {
        owner = o;
    }
    modifier onlyOwner() {
        require(msg.sender == owner);
        _;
    }
    function configureProtocol(address, address, address) external onlyOwner {}
    function sealProtocolBootstrap() external onlyOwner {}

    function registerBootstrapVault(address vault, address, address, bytes32, uint8, bytes32, uint32)
        external
        onlyOwner
    {
        isCanonicalActive[vault] = true;
    }

    function installApprovedVault(address vault, address, address, bytes32, uint8, bytes32, uint32) external onlyOwner {
        isCanonicalActive[vault] = true;
    }

    function setCount(uint256 c) external {
        activeVaultCount = c;
    }

    function setNoSources(bool b) external {
        if (b && !noInvestableSources) sourceAvailabilityPeriods.push(Availability(uint64(block.timestamp), 0));
        if (!b && noInvestableSources) {
            sourceAvailabilityPeriods[sourceAvailabilityPeriods.length - 1].reopenedAt = uint64(block.timestamp);
        }
        noInvestableSources = b;
    }

    function reserveClosure(address vault, bytes32 id) external onlyOwner {
        require(!failReservations && activeVaultCount > 5 && isCanonicalActive[vault] && id != bytes32(0));
        require(reservationOfVault[vault] == bytes32(0) || reservationOfVault[vault] == id);
        reservationOfVault[vault] = id;
        reservations[id] = vault;
    }

    function releaseClosure(address vault, bytes32 id) external onlyOwner {
        require(reservationOfVault[vault] == id && reservations[id] == vault);
        delete reservationOfVault[vault];
        delete reservations[id];
    }

    function governanceRetire(address vault, bytes32 id) external onlyOwner {
        require(activeVaultCount > 5 && isCanonicalActive[vault]
            && reservations[id] == vault && reservationOfVault[vault] == id);
        delete reservationOfVault[vault];
        delete reservations[id];
        --activeVaultCount;
        isCanonicalActive[vault] = false;
    }
    function governanceFinalizeRetired(address) external {}
}

contract LocalVotingMock {
    function registerPool(address, address, address, bytes32) external {}
}

contract BudgetDollarMock is ERC20 {
    constructor() ERC20("Project budget dollar", "PBD") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract BountyMock {
    address public usdc = address(new BudgetDollarMock());
    bool public fail;
    uint256 public paid;
    mapping(bytes32 => bool) public used;

    function setFail(bool value) external {
        fail = value;
    }

    function payGovernanceBounty(uint8, bytes32 key, address) external returns (uint256) {
        require(!fail);
        if (used[key]) return 0;
        used[key] = true;
        ++paid;
        return 1;
    }
}

contract UntrustedGovernanceExecutor {
    mapping(uint256 => mapping(address => bool)) private consent;

    function attemptRotation(GovernanceMembership members, uint256 seat, address replacement) external {
        consent[seat][replacement] = true;
        GovernanceExecutionLib.Dependencies memory d;
        d.membership = members;
        GovernanceExecutionLib.executeAction(
            d, T.Action.RecoverWallet, abi.encode(seat, replacement), bytes32(0), 0, 0
        );
    }
}

abstract contract GovernanceFixture is Test {
    address internal founder = address(0xF001);
    address internal founderVoter = address(0xF002);
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    address internal carol = address(0xCA901);
    GovernanceExposureJournal internal journal;
    PoolCatalogue internal catalogue;
    PoolExternalAddressReview internal addressReview;
    TechnicalGovernance internal gov;
    GovernanceMembership internal members;
    GovernanceRegistryMock internal registry;
    PositionSourceMock internal source;
    PositionSourceMock internal fixtureSource;
    BountyMock internal bounty;
    LocalVotingMock internal voting;

    function _observeFixtureKeeper(bytes32 modelId, bytes32 config) internal {
        (T.ModelPublication memory model,,) = catalogue.model(modelId);
        if (model.factory.code.length == 0) return;
        // Only the unit-test factory implements this fixture operation.
        vm.deal(alice, 2 ether);
        vm.prank(alice);
        (bool observed,) = model.factory.call(abi.encodeWithSignature("observeFixtureKeeper(bytes32)", config));
        if (!observed) return;
    }
    function _approveExternalAddresses(address signer, bytes32 instanceId, bytes32 modelId, bytes32 configurationHash) internal {
        vm.prank(signer);
        addressReview.approveExternalAddresses(instanceId, modelId, configurationHash);
        _observeFixtureKeeper(modelId, configurationHash);
    }

    function _revokeExternalAddresses(address signer, bytes32 instanceId) internal {
        vm.prank(signer);
        addressReview.revokeExternalAddresses(instanceId);
    }



    function setUp() public virtual {
        vm.warp(100 days);
        // Keep the selected fork height. Rewinding to genesis would request unrelated archive headers.
        if (vm.getBlockNumber() < 100) vm.roll(100);
        journal = new GovernanceExposureJournal(address(this));
        catalogue = new PoolCatalogue(founder, address(this),new GovernanceTreasuryInstallationGuard());
        addressReview = catalogue.externalAddressReview();
        catalogue.admissionRegistry().configureExtensions(new GovernanceExtensionRegistry(address(catalogue.admissionRegistry())));
        address[] memory nominees = new address[](2);
        nominees[0] = alice;
        nominees[1] = bob;
        GovernanceMembership preparedMembers =
            new GovernanceMembership(founderVoter, founder, address(this), IGovernanceExposureJournal(address(journal)));
        gov = new TechnicalGovernance(
            founder,
            address(this),
            IGovernanceExposureJournal(address(journal)),
            IPoolCatalogue(address(catalogue)),
            preparedMembers,
            nominees
        );
        preparedMembers.configureGovernance(address(gov));
        catalogue.configureGovernance(address(gov));
        journal.configureCatalogue(IPoolCatalogue(address(catalogue)));
        members = gov.membership();
        registry = new GovernanceRegistryMock(address(gov));
        voting = new LocalVotingMock();
        bounty = new BountyMock();
        gov.configureSafetyVerifier(IObjectivePoolSafety(address(new ObjectiveSafetyMock(address(gov)))));
        gov.configureProtocol(
            IGovernanceLifecycleRegistry(address(registry)),
            address(voting),
            IGovernanceBountyRecipient(address(bounty))
        );
        source = new PositionSourceMock(journal);
        gov.registerBootstrapVault(
            address(source), address(source), address(0), bytes32("standard"), 0, bytes32("UNISWAP_V3"), 1
        );
        fixtureSource=new PositionSourceMock(journal);
        gov.registerBootstrapVault(address(fixtureSource),address(fixtureSource),address(0),bytes32("fixture"),0,bytes32("UNISWAP_V3"),1);
        _configureCatalogueExtensions();
        journal.sealInstallation();
        catalogue.sealInstallation();
        source.invest(alice, 600e8);
        source.invest(bob, 600e8);
        for(uint256 i;i<97;++i) fixtureSource.invest(_fixtureWallet(i),600e8);
        _qualifyPair();
        vm.prank(alice);
        gov.claimBootstrapSeat();
        vm.prank(bob);
        gov.claimBootstrapSeat();
        _sealFixtureGovernance();
        vm.roll(block.number + 1);
    }

    function _sealFixtureGovernance() internal virtual { gov.sealInstallation(); }

    function _configureCatalogueExtensions() internal virtual {}

    function _advance(uint256 seconds_) internal {
        vm.warp(vm.getBlockTimestamp() + seconds_);
        vm.roll(vm.getBlockNumber() + 1);
    }

    // Long-running fixtures explicitly renew their test mandates without
    // casting a vote. This must not clear attendance debt or fund tolerance.
    function _confirmFixtureActivity() internal {
        vm.prank(alice); members.confirmActivity();
        vm.prank(bob); members.confirmActivity();
        for (uint256 i; i < 97; ++i) {
            address wallet = _fixtureWallet(i);
            if (members.memberSeat(wallet) == 0) continue;
            vm.prank(wallet); members.confirmActivity();
        }
    }

    function _qualifyPair() internal {
        members.observe(alice);
        members.observe(bob);
        for(uint256 i;i<97;++i)members.observe(_fixtureWallet(i));
        _advance(7 days);
        members.observe(alice);
        members.observe(bob);
        for(uint256 i;i<97;++i)members.observe(_fixtureWallet(i));
        _advance(7 days);
        members.observe(alice);
        members.observe(bob);
        for(uint256 i;i<97;++i)members.observe(_fixtureWallet(i));
    }

    function _qualify(address wallet) internal {
        source.invest(wallet, 600e8);
        members.observe(wallet);
        _advance(7 days);
        members.observe(wallet);
        _advance(7 days);
        members.observe(wallet);
    }

    function _fixtureWallet(uint256 i) internal pure returns(address) {return address(uint160(0x90000+i));}
    // Legacy lifecycle tests seed the new 100-seat electorate separately from
    // the objective-admission integration tests in DoubleMajority.t.sol.
    function _ensureBindingPopulation() internal virtual {
        for(uint256 i;i<97;++i){address w=_fixtureWallet(i);members.observe(w);if(gov.memberSeat(w)==0){vm.prank(address(gov));uint256 seat=members.admit(w);vm.prank(address(members));gov.onMembershipAdmitted(seat);}}
        members.observe(alice);members.observe(bob);
    }
    function _openReady() internal returns(uint256 id) {
        if(gov.memberSeat(_fixtureWallet(0))!=0){for(uint256 i;i<97;++i)members.observe(_fixtureWallet(i));}
        members.observe(alice);members.observe(bob);
        id=gov.openNextTechnical();
        for(uint256 i;id!=0&&gov.proposal(id).start==0&&i<40;++i){if(gov.electorateSnapshots().snapshot(gov.proposalSnapshots(id)).complete)break;gov.processElectorate(id,32);}
    }
    function _fixturePrerequisite(address author,T.Action action,bytes memory payload,bytes32 dossier) internal returns(uint256) {
        T.InstanceRequest memory request=T.InstanceRequest(dossier,bytes32("fixture model"),bytes32("fixture config"),
            bytes32("fixture economics"),bytes32("fixture installation"),dossier,block.chainid,100, bytes32(0));
        address guard=address(catalogue.admissionRegistry().treasuryInstallationGuard());
        vm.mockCall(guard,abi.encodeWithSignature(
            "assertPoolPrerequisite(address,uint8,bytes,(bytes32,bytes32,bytes32,bytes32,bytes32,bytes32,uint256,uint24,bytes32))",
            address(catalogue),action,payload,request),abi.encode());
        vm.prank(author);return gov.proposeFactoryPrerequisite(action,payload,dossier,request);
    }
    function _technical(T.Action action, bytes memory payload) internal returns (uint256 id) {
        _authorReady(alice);
        if(action!=T.Action.Orientation)_ensureBindingPopulation();
        _authorReady(alice);
        if(T.poolPrerequisite(action)){
            id=_fixturePrerequisite(alice,action,payload,keccak256(abi.encode(action,payload)));
        }else{
            vm.prank(alice);
            id=gov.propose(action,payload,keccak256(abi.encode(action,payload)));
        }
        if (action == T.Action.AuthorizeInstance) {
            T.InstanceRequest memory request = abi.decode(payload, (T.InstanceRequest));
            _approveExternalAddresses(founder, request.instanceId, request.modelId, request.configurationHash);
            _advance(48 hours);
        }
        else if(T.poolPrerequisite(action)){ _advance(48 hours); }
        else {
            if (gov.proposal(id).supportCount == 0) { vm.prank(founderVoter); gov.support(id); }
            vm.prank(bob); gov.support(id);
        }
        assertEq(_openReady(), id);
        for(uint256 i;gov.proposal(id).start==0&&i<40;++i){if(gov.electorateSnapshots().snapshot(gov.proposalSnapshots(id)).complete)break;gov.processElectorate(id,32);}
    }

    function _orientation(uint256 nonce) internal returns (uint256) {
        return _technical(T.Action.Orientation, abi.encode(bytes32(nonce + 1)));
    }

    function _authorReady(address author) internal {
        uint64 ready = gov.nextTechnicalOpening(gov.memberSeat(author));
        if (block.timestamp < ready) { vm.warp(ready); vm.roll(block.number + 1); }
    }

    function _fundedPayload(uint256 nonce) internal returns (bytes memory) {
        bytes32 terms = keccak256(abi.encode("bounded funded work", nonce));
        BudgetDollarMock token = BudgetDollarMock(bounty.usdc());
        token.mint(alice, 1e6);
        vm.startPrank(alice);
        token.approve(address(gov), 1e6);
        bytes32 project = gov.fundDevelopment(terms, bob, 1e6, uint64(block.timestamp + 365 days), 4);
        vm.stopPrank();
        vm.prank(bob); gov.acceptDevelopment(project);
        return abi.encode(project, terms);
    }

    function _attendanceBallot(uint256 nonce) internal returns (uint256) {
        _authorReady(alice);
        return _technical(T.Action.Development, _fundedPayload(nonce));
    }

    function _retirementBallot(uint256 nonce) internal returns (uint256) {
        address vault = address(uint160(0xB0000 + nonce));
        // The fixture adds a distinct active pool between retirement ballots.
        registry.setProtectionModel(vault, bytes32("fixture-model"));
        registry.setCount(11);
        return _technical(T.Action.RetirePool,
            abi.encode(vault, uint8(1), keccak256(abi.encode("incident", nonce))));
    }

    function _yes(uint256 id) internal {
        address voter = gov.proposal(id).recusedSeat == gov.memberSeat(alice) ? founderVoter : alice;
        vm.prank(voter);
        gov.castVote(id, 1);
        vm.prank(bob);
        gov.castVote(id, 1);
    }

    function _fixtureVotes(uint256 id) internal {
        TechnicalGovernance.Proposal memory beforeVote=gov.proposal(id);
        // Fill the explicit fixture population for old small-electorate cases.
        // Dedicated double-majority tests override this helper and cast every vote themselves.
        if(beforeVote.action!=T.Action.Orientation && beforeVote.yes+beforeVote.no>0 && beforeVote.yes+beforeVote.no<beforeVote.quorum){
            for(uint256 i;i<97;++i){uint8 choice=beforeVote.yes==beforeVote.no?(i<31?1:2):(beforeVote.yes>beforeVote.no?1:2);if(beforeVote.yes==beforeVote.no&&i>=61)break;uint256 seat=gov.memberSeat(_fixtureWallet(i));if(seat>0&&seat!=beforeVote.recusedSeat&&gov.voteOfSeat(id,seat)==0){vm.prank(_fixtureWallet(i));gov.castVote(id,choice);}}
        }
    }
    function _finalize(uint256 id) internal virtual {
        _fixtureVotes(id);
        TechnicalGovernance.Proposal memory p = gov.proposal(id);
        vm.warp(p.end);
        vm.roll(block.number + 1);
        gov.finalize(id);
    }



























    function _sameRootAttendance(bool noQuorum) internal {
        _authorReady(alice);
        bytes memory payload = _fundedPayload(600);
        uint256 first = _technical(T.Action.Development, payload);
        if (!noQuorum) {
            vm.prank(founderVoter);
            gov.castVote(first, 2);
            vm.prank(bob);
            gov.castVote(first, 2);
        }
        _finalize(first);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        uint256 repeated = _technical(T.Action.Development, payload);
        assertNotEq(gov.proposal(repeated).root, gov.proposal(first).root);
        assertGt(gov.proposal(repeated).order, gov.proposal(first).order);
        _finalize(repeated);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        _confirmFixtureActivity();
        uint256 changed = _attendanceBallot(601);
        assertNotEq(gov.proposal(changed).root, gov.proposal(first).root);
        vm.prank(founderVoter); gov.castVote(changed, 2);
        vm.prank(bob); gov.castVote(changed, 2);
        _finalize(changed);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
    }
































































































}

/// @dev The gateway receipt port is exercised against the real gateway separately in Gateway.t.sol.
contract RemoteRetirementAttendanceTest is GovernanceFixture {
    GovernanceCommandJournal public capacityJournal;
    bytes32 private decision;
    uint8 private receiptStatus;

    function _configureCatalogueExtensions() internal override {
        vm.mockCall(address(registry), abi.encodeWithSignature("configureChainGateway(address)", address(this)), bytes(""));
        gov.configureChainGateway(address(this));
        vm.chainId(42161);
        vm.mockCall(address(this), abi.encodeWithSignature("catalogue()"), abi.encode(address(catalogue)));
        vm.mockCall(address(this), abi.encodeWithSignature("registry()"), abi.encode(address(registry)));
        capacityJournal = new GovernanceCommandJournal(GovernanceChainGateway(address(this)), ICommandCatalogue(address(catalogue)));
    }

    function assertRetirementEvidence(bytes32, uint8, bytes32) external pure {}
    function requestRetirement(bytes32, bytes32 decisionId, uint8, bytes32, uint64) external {
        require(msg.sender == address(gov));
        decision = decisionId;
    }

    function retirementAttendance(bytes32 decisionId, uint64) external view returns (uint8) {
        require(decision != 0 && decisionId == decision);
        return receiptStatus;
    }

    function _retire() private returns (uint256 id) {
        bytes32 pool = keccak256("remote pool");
        vm.mockCall(address(registry), abi.encodeWithSignature("remotePoolChain(bytes32)", pool), abi.encode(uint256(8453)));
        vm.mockCall(address(registry), abi.encodeWithSignature("isRemoteCanonicalActive(bytes32)", pool), abi.encode(true));
        registry.setCount(11);
        id = _technical(T.Action.RetireRemotePool, abi.encode(pool, uint8(1), bytes32("security evidence")));
        vm.prank(bob);
        gov.castVote(id, 1);
        _finalize(id);
        _advance(48 hours);
        gov.execute(id);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        assertFalse(gov.settleAttendance(id, 32));
        assertEq(gov.closedTechnicalCount(), 0);
    }

    // Model only the transport boundary. The real MPT verifier and destination coordinator
    // have separate exact-receipt tests, including reversible and wrong-domain roots.
    bytes32 private acceptedReceipt;
    bytes32 private acceptedValue;
    function capacityReceiptAdapter(bytes32) external view returns (address) { return address(this); }
    function verifyReceipt(bytes32 digest, bytes32 value, bytes calldata proof) external view returns (bool) {
        return digest == acceptedReceipt && value == acceptedValue && keccak256(proof) == keccak256(hex"01");
    }
    function _capacityProof(bytes32 pool, uint64 order, uint8 tier, uint64 eta, T.CapacityState memory state) private {
        acceptedReceipt = T.capacityReceiptId(8453, pool, order, tier, eta);
        acceptedValue = keccak256(abi.encode(state));
        capacityJournal.confirmCapacity(pool, order, tier, eta, state, hex"01");
    }
    function _capacityBallot(bytes32 pool) private returns (uint256 id) {
        vm.mockCall(address(registry), abi.encodeWithSignature("remotePoolChain(bytes32)", pool), abi.encode(uint256(8453)));
        vm.mockCall(address(registry), abi.encodeWithSignature("isRemoteCanonicalActive(bytes32)", pool), abi.encode(true));
        _capacityProof(pool, 0, 0, 0, T.CapacityState(1,0,0x43));
        vm.expectRevert(); vm.prank(alice);
        gov.propose(T.Action.SetPoolCapacity, abi.encode(uint256(8453),pool,uint8(2)), bytes32("unchanged upper tier"));
        id = _technical(T.Action.SetPoolCapacity, abi.encode(uint256(8453),pool,uint8(1)));
        vm.prank(bob); gov.castVote(id, 1);
        _finalize(id); _advance(48 hours); gov.execute(id);
        assertEq(gov.closedTechnicalCount(), 0);
        assertFalse(gov.settleAttendance(id, 32));
    }
    function testRemoteCapacityTemporaryFloorOrLegacyReceiptNeverCancelsAdoptedVote() public {
        bytes32 pool = bytes32("remote floor recovery");
        vm.mockCall(address(registry), abi.encodeWithSignature("remotePoolChain(bytes32)", pool), abi.encode(uint256(8453)));
        vm.mockCall(address(registry), abi.encodeWithSignature("isRemoteCanonicalActive(bytes32)", pool), abi.encode(true));
        bytes memory payload = abi.encode(uint256(8453), pool, uint8(1));
        _capacityProof(pool, 0, 0, 0, T.CapacityState(1,0,3)); // legacy observation
        ElectorateSnapshots snapshots = gov.electorateSnapshots();
        vm.expectRevert(ElectorateSnapshots.CapacityEvidenceUnavailable.selector);
        snapshots.validateCapacity(payload, 0);
        _capacityProof(pool, 0, 0, 0, T.CapacityState(2,0,0x43));
        uint256 id = _technical(T.Action.SetPoolCapacity, payload);
        vm.prank(bob); gov.castVote(id,1); _finalize(id); _advance(48 hours);
        vm.expectRevert(GovernanceCommandJournal.InvalidCommand.selector);
        _capacityProof(pool, 0, 0, 0, T.CapacityState(3,0,0x60)); // absent tier cannot be temporarily blocked
        _capacityProof(pool, 0, 0, 0, T.CapacityState(3,0,0x53));
        vm.expectRevert(ElectorateSnapshots.CapacityEvidenceUnavailable.selector); gov.execute(id);
        vm.expectRevert(GovernanceBallotLib.ValidationUnavailable.selector); gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Adopted));
        _capacityProof(pool, 0, 0, 0, T.CapacityState(4,0,0x43));
        gov.execute(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Executed));
    }
    function testExecutedRemoteCapacityVotePublishesOnlyItsExactModelTier() public {
        bytes32 pool = bytes32("capacity journal");
        vm.mockCall(address(this),abi.encodeWithSignature("governance()"),abi.encode(address(gov)));
        vm.expectRevert(); capacityJournal.publishCapacity(0);
        uint256 id = _capacityBallot(pool);
        TechnicalGovernance.Proposal memory p = gov.proposal(id);
        capacityJournal.publishCapacity(id);
        assertEq(capacityJournal.commitments(RemoteNetworkTypes.capacityKey(8453,pool,p.order)),keccak256(abi.encode(uint8(1),p.eta)));
        assertEq(capacityJournal.commitments(RemoteNetworkTypes.capacityKey(42161,pool,p.order)),bytes32(0));
    }
    function testRemoteCapacityCountsOnlyAfterAuthenticatedEffectiveChange() public {
        bytes32 pool = bytes32("remote capacity");
        uint256 id = _capacityBallot(pool);
        TechnicalGovernance.Proposal memory p = gov.proposal(id);
        T.CapacityState memory state = T.CapacityState(2,p.order,0x45);
        vm.expectRevert(); capacityJournal.confirmCapacity(pool,p.order,1,p.eta,state,hex"01");
        _capacityProof(pool,p.order,1,p.eta,state);
        uint64 confirmedAt = uint64(block.timestamp);
        assertEq(gov.electorateSnapshots().capacityAttendance(p.payload,p.order,p.eta,confirmedAt),2);
        assertEq(gov.electorateSnapshots().capacityAttendance(p.payload,p.order,p.eta,confirmedAt + 1),1);
        _capacityProof(pool,0,0,0,T.CapacityState(1,0,0x43));
        (uint64 revision,,uint8 mask) = capacityJournal.remoteCapacity(pool);
        assertEq(revision,2); assertEq(mask,0x45);
        assertTrue(gov.settleAttendance(id,32));
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)),1);
        _capacityProof(pool,p.order,1,p.eta,state);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)),1);
    }

    function testRemoteCapacityCanRenewTheSameTierOnlyAfterItsPriorMandateExpires() public {
        bytes32 pool = bytes32("renewable capacity");
        uint256 first = _capacityBallot(pool);
        TechnicalGovernance.Proposal memory old = gov.proposal(first);
        vm.warp(T.capacityDeadline(old.eta) - 1);
        _ensureBindingPopulation();
        vm.prank(bob);
        vm.expectRevert();
        gov.propose(T.Action.SetPoolCapacity, old.payload, bytes32("renew"));
        vm.warp(T.capacityDeadline(old.eta));
        vm.prank(bob);
        uint256 second = gov.propose(T.Action.SetPoolCapacity, old.payload, bytes32("renew"));
        assertNotEq(gov.proposal(second).root, old.root);
        vm.prank(alice); gov.support(second);
        assertEq(_openReady(), second);
        _yes(second); _finalize(second); _advance(48 hours);
        gov.execute(second);
        assertGt(gov.proposal(second).order, old.order);
    }
    function testExpiredUnconfirmedCapacityWaivesMissesEvenIfReceiptArrivesLater() public {
        bytes32 pool = bytes32("remote capacity");
        uint256 id = _capacityBallot(pool);
        TechnicalGovernance.Proposal memory p = gov.proposal(id);
        vm.warp(uint256(p.eta)+30 days);
        assertEq(gov.electorateSnapshots().capacityAttendance(p.payload,p.order,p.eta,0),2);
        _capacityProof(pool,p.order,1,p.eta,T.CapacityState(2,p.order,0x45));
        assertTrue(gov.settleAttendance(id,32));
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)),0);
    }

    function testRemoteRetirementAttendanceWaitsForConfirmedClosure() public {
        uint256 id = _retire();
        receiptStatus = 1;
        assertTrue(gov.settleAttendance(id, 32));
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 1);
        assertEq(gov.closedTechnicalCount(), 1);
    }

    function testRemoteRetirementAttendanceWaivedForNonexecution() public {
        uint256 id = _retire();
        receiptStatus = 2;
        assertTrue(gov.settleAttendance(id, 32));
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        assertEq(gov.closedTechnicalCount(), 1);
    }
}

contract GovernanceTest is GovernanceFixture {
    function testBackloggedContinuationCannotCreditAnOldOrderTwice() public {
        ElectorateSnapshots snapshots = gov.electorateSnapshots();
        uint256 seat = gov.memberSeat(alice);
        uint64 epoch = members.membershipEpoch(seat);
        vm.startPrank(address(gov));
        // An earlier tied ballot is resumed after five later orders voted.
        for (uint64 order = 2; order <= 7; ++order) snapshots.recordParticipation(seat, epoch, order);
        snapshots.recordParticipation(seat, epoch, 2);
        uint256 snapshot = snapshots.create(0, 0);
        snapshots.process(snapshot, 32);
        _advance(7 days);
        for (uint64 order = 1; order <= 7; ++order) {
            snapshots.recordMisses(snapshot, order, uint64(vm.getBlockTimestamp()), 0, 32);
            snapshots.closeOrder(order);
        }
        vm.stopPrank();
        assertEq(snapshots.missedVotes(seat, epoch, 7), 1);
    }

    function testMemberAdmittedDuringBallotPreparationHasNoAttendanceDebt() public {
        _qualify(carol);
        ElectorateSnapshots snapshots = gov.electorateSnapshots();
        vm.prank(address(gov));
        uint256 snapshot = snapshots.create(0, 0);
        snapshots.process(snapshot, 1);
        assertTrue(snapshots.eligibleSeat(snapshot, gov.memberSeat(bob)));
        vm.prank(address(gov));
        uint256 freshSeat = members.admit(carol);
        vm.prank(address(members));
        gov.onMembershipAdmitted(freshSeat);
        snapshots.process(snapshot, 32);
        assertFalse(snapshots.eligibleSeat(snapshot, freshSeat));
        vm.startPrank(address(gov));
        _advance(7 days);
        snapshots.recordMisses(snapshot, 1, uint64(vm.getBlockTimestamp()), 0, 32);
        snapshots.closeOrder(1);
        vm.stopPrank();
        assertEq(snapshots.missedVotes(freshSeat, members.membershipEpoch(freshSeat), 1), 0);
        uint256 existingSeat = gov.memberSeat(bob);
        assertEq(snapshots.missedVotes(existingSeat, members.membershipEpoch(existingSeat), 1), 1);
        assertEq(snapshots.missedVotes(1, members.membershipEpoch(1), 1), 0);
    }

    function testReadmittedMandateDoesNotReceiveAnEarlierBallotsAbsence() public {
        ElectorateSnapshots snapshots = gov.electorateSnapshots();
        uint256 seat = gov.memberSeat(alice);
        uint64 oldEpoch = members.membershipEpoch(seat);
        vm.prank(address(gov));
        uint256 snapshot = snapshots.create(0, 0);
        snapshots.process(snapshot, 32);
        assertTrue(snapshots.eligibleSeat(snapshot, seat));
        vm.prank(alice);
        members.resign();
        vm.prank(alice);
        uint256 application = members.submitApplication(bytes32("return"));
        for (uint256 i; i < 3; ++i) {
            _advance(i == 0 ? 15 minutes : 7 days);
            members.observe(alice);
        }
        members.queueAdmission(application);
        members.processAdmissions(32);
        assertEq(members.membershipEpoch(seat), oldEpoch + 1);
        assertFalse(snapshots.eligibleSeat(snapshot, seat));
        vm.startPrank(address(gov));
        snapshots.recordMisses(snapshot, 1, uint64(vm.getBlockTimestamp()), 0, 32);
        snapshots.closeOrder(1);
        vm.stopPrank();
        assertEq(snapshots.missedVotes(seat, oldEpoch, 1), 0);
        assertEq(snapshots.missedVotes(seat, oldEpoch + 1, 1), 0);
    }

    function testRejectedDecisionFinalizesWhileExecutionValidatorIsUnavailable() public {
        uint256 id = _retirementBallot(1803);
        vm.prank(bob);
        gov.castVote(id, 2);
        _fixtureVotes(id);
        vm.mockCallRevert(address(gov), abi.encodeCall(gov.assertDecisionValid, (id)), bytes("unavailable"));
        vm.warp(gov.proposal(id).end);
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Rejected));
        assertEq(gov.proposal(id).order, 1);
        while (gov.closedTechnicalCount() == 0) gov.settleAttendance(id, 32);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
    }

    function testAdoptedBallotClosesQueueDuringVerifierOutageAndRechecksOnExecution() public {
        uint256 id = _retirementBallot(1804);
        (address vault,,) = abi.decode(gov.proposal(id).payload, (address, uint8, bytes32));
        _yes(id);
        _fixtureVotes(id);
        vm.prank(bob);
        uint256 next = gov.propose(T.Action.Orientation, abi.encode(bytes32("next")), bytes32("public dossier"));
        vm.prank(founderVoter); gov.support(next);
        assertEq(_openReady(), next);
        while (gov.proposal(next).start == 0) gov.processElectorate(next, 32);
        ObjectiveSafetyMock verifier = ObjectiveSafetyMock(address(gov.safetyVerifier()));
        verifier.setFailure(5);
        vm.warp(gov.proposal(id).end);
        vm.expectRevert(); gov.finalize{gas: 700_000}(id);
        uint256 paid = bounty.paid();
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Adopted));
        assertEq(bounty.paid(), paid);
        assertEq(registry.reservationOfVault(vault), bytes32(0));
        vm.warp(gov.proposal(next).end > block.timestamp ? gov.proposal(next).end : block.timestamp);
        gov.finalize(next);
        assertEq(gov.finalizedTechnicalCount(), 2);
        vm.warp(gov.proposal(id).eta);
        vm.expectRevert(); gov.execute(id);
        vm.expectRevert(); gov.invalidateProposal(id);
        assertEq(registry.activeVaultCount(), 11);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(founderVoter)), 0);
        verifier.setFailure(0);
        gov.execute(id);
        assertEq(registry.activeVaultCount(), 10);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Executed));
    }

    function testTiedBallotDuringOutageRequiresValidDossierForRestartOrObjectiveEvidenceToInvalidate() public {
        uint256 id = _retirementBallot(1805);
        vm.prank(founderVoter); gov.castVote(id,1);
        vm.prank(bob); gov.castVote(id,2);
        _fixtureVotes(id);
        ObjectiveSafetyMock verifier = ObjectiveSafetyMock(address(gov.safetyVerifier()));
        verifier.setFailure(5);
        vm.warp(gov.proposal(id).end);
        gov.finalize(id);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Tie));
        vm.expectRevert(); gov.restartTied(id);
        vm.expectRevert(); gov.invalidateProposal(id);
        verifier.setFailure(0);
        verifier.setAllowed(false);
        gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result),uint8(TechnicalGovernance.Result.Invalidated));
        assertEq(gov.activeTechnicalProposal(gov.memberSeat(alice)),0);
    }

    function testFounderPermanentAndExactlyOneSeat() public {
        assertTrue(gov.isEligibleMember(founderVoter));
        assertEq(gov.memberSeat(founderVoter), 1);
        assertEq(gov.activeMemberCount(), 3);
        assertFalse(members.observe(founderVoter));
        vm.prank(founderVoter);
        vm.expectRevert();
        members.resign();
        _advance(50 days);
        _confirmFixtureActivity();
        _advance(50 days);
        assertTrue(gov.isEligibleMember(founderVoter));
        uint256 id = _orientation(1);
        vm.prank(founderVoter);
        gov.castVote(id, 1);
        vm.prank(founderVoter);
        vm.expectRevert();
        gov.castVote(id, 1);
    }

    function testFounderRotationDuringOpenBallotPreservesOneVoteForSeatOne() public {
        uint256 ballot = _orientation(17);
        address replacement = makeAddr("new founder voter");
        vm.prank(founder); members.rotateFounderWallet(replacement);
        vm.prank(founderVoter); vm.expectRevert(); gov.castVote(ballot, 1);
        vm.prank(replacement); gov.castVote(ballot, 1);
        address next = makeAddr("subsequent founder voter");
        vm.prank(founder); members.rotateFounderWallet(next);
        vm.prank(next); vm.expectRevert(); gov.castVote(ballot, 2);
        assertEq(gov.proposal(ballot).yes, 1);
        assertEq(gov.proposal(ballot).no, 0);
    }

    function testFounderVotingWalletIsDistinctFromCompanySafe() public {
        address votingWallet = address(0xF002);
        GovernanceMembership separateMembers =
            new GovernanceMembership(votingWallet, founder, address(this), IGovernanceExposureJournal(address(journal)));
        address[] memory nominees = new address[](2);
        nominees[0] = alice;
        nominees[1] = bob;
        TechnicalGovernance separateGovernance = new TechnicalGovernance(
            founder,
            address(this),
            IGovernanceExposureJournal(address(journal)),
            IPoolCatalogue(address(catalogue)),
            separateMembers,
            nominees
        );
        separateMembers.configureGovernance(address(separateGovernance));
        assertEq(separateGovernance.founder(), founder, "Safe keeps its reserved authority");
        assertEq(separateGovernance.memberSeat(votingWallet), 1, "EOA holds the permanent vote");
        assertEq(separateGovernance.memberSeat(founder), 0, "Safe cannot cast a seat vote");
        assertTrue(separateGovernance.isEligibleMember(votingWallet));
        assertFalse(separateGovernance.isEligibleMember(founder));
        assertFalse(separateMembers.observe(votingWallet));
        vm.prank(votingWallet);
        vm.expectRevert(GovernanceMembership.InvalidSeat.selector);
        separateMembers.resign();
        address replacement = address(0xF003);
        vm.prank(votingWallet);
        vm.expectRevert(GovernanceMembership.FounderSafeOnly.selector);
        separateMembers.rotateFounderWallet(replacement);
        vm.prank(founder);
        separateMembers.rotateFounderWallet(replacement);
        assertEq(separateGovernance.memberSeat(votingWallet), 0);
        assertEq(separateGovernance.memberSeat(replacement), 1);
        assertEq(separateGovernance.memberSeat(founder), 0);
        assertTrue(separateGovernance.isEligibleMember(replacement));
        assertFalse(separateGovernance.isEligibleMember(votingWallet));
        assertEq(separateGovernance.activeMemberCount(), 1);
        assertEq(separateMembers.walletAtSnapshot(1, 1), votingWallet);
        assertEq(separateMembers.walletAtSnapshot(1, separateMembers.revision()), replacement);
        assertTrue(separateMembers.eligibleAtSnapshot(1, 1, uint64(block.timestamp), 0));
        assertFalse(separateMembers.eligibleAtSnapshot(1, 2, uint64(block.timestamp), 0));
        assertTrue(separateMembers.eligibleAtSnapshot(1, separateMembers.revision(), uint64(block.timestamp), 0));
    }

    function testConstructorRejectsSafeAsFounderVoterOrMismatchedMembershipSafe() public {
        address[] memory nominees = new address[](2);
        nominees[0] = alice;
        nominees[1] = bob;
        vm.expectRevert();
        new GovernanceMembership(founder, founder, address(this), IGovernanceExposureJournal(address(journal)));
        GovernanceMembership wrongSafe =
            new GovernanceMembership(founderVoter, address(0xBAD), address(this), IGovernanceExposureJournal(address(journal)));
        vm.expectRevert();
        new TechnicalGovernance(
            founder, address(this), IGovernanceExposureJournal(address(journal)),
            IPoolCatalogue(address(catalogue)), wrongSafe, nominees
        );
    }

    function testFundedSafeCannotAcquireAnExternalSeat() public {
        source.invest(founder, 600e8);
        members.observe(founder);
        _advance(7 days);
        members.observe(founder);
        _advance(7 days);
        members.observe(founder);
        assertFalse(members.qualified(founder));
        assertEq(members.memberSeat(founder), 0);
        vm.prank(founder);
        uint256 application = members.submitApplication(bytes32("safe application"));
        vm.expectRevert(GovernanceMembership.NotQualified.selector);
        members.queueAdmission(application);
        assertEq(members.memberSeat(founder), 0);
    }

    function testCatalogueCannotBindGovernorWithDifferentCompanySafe() public {
        PoolCatalogue wrong = new PoolCatalogue(address(0xBAD), address(this), new GovernanceTreasuryInstallationGuard());
        vm.expectRevert();
        wrong.configureGovernance(address(gov));
    }

    function testCatalogueCannotBindGovernorForAnotherCatalogue() public {
        PoolCatalogue wrong = new PoolCatalogue(founder, address(this), new GovernanceTreasuryInstallationGuard());
        vm.expectRevert();
        wrong.configureGovernance(address(gov));
    }

    function testTwoExternalMembersDecideWithoutFounder() public {
        uint256 id = _orientation(2);
        _yes(id);
        _finalize(id);
        assertEq(uint256(gov.proposal(id).result), uint256(TechnicalGovernance.Result.Adopted));
        vm.expectRevert();
        gov.execute(id);
        _advance(48 hours);
        gov.execute(id);
        assertEq(uint256(gov.proposal(id).result), uint256(TechnicalGovernance.Result.Executed));
        vm.expectRevert();
        gov.execute(id);
    }

    function testAbstentionCountsPresenceButNotQuorum() public {
        uint256 id = _orientation(3);
        vm.prank(alice);
        gov.castVote(id, 3);
        vm.prank(bob);
        gov.castVote(id, 3);
        _finalize(id);
        assertEq(uint256(gov.proposal(id).result), uint256(TechnicalGovernance.Result.NoQuorum));
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
    }

    function testAuthorWithdrawsUnsupportedProposalAndReusesSlot() public {
        vm.prank(alice);
        uint256 id = gov.propose(T.Action.Orientation, abi.encode(bytes32("withdraw")), bytes32("dossier"));
        uint256 seat = gov.memberSeat(alice);
        assertEq(gov.activeTechnicalProposal(seat), id);
        vm.prank(alice);
        gov.withdrawProposal(id);
        assertEq(uint256(gov.proposal(id).result), uint256(TechnicalGovernance.Result.Withdrawn));
        assertEq(gov.activeTechnicalProposal(seat), 0);
        assertEq(gov.technicalOpenedCount(), 0);
        assertEq(bounty.paid(), 0);
        assertEq(gov.missedVotesForSeat(seat), 0);
        vm.prank(bob);
        vm.expectRevert(TechnicalGovernance.InvalidProposal.selector);
        gov.support(id);
        vm.prank(alice);
        uint256 next = gov.propose(T.Action.Orientation, abi.encode(bytes32("withdraw")), bytes32("revised"));
        assertGt(next, id);
    }

    function testAuthorWithdrawsSupportedProposalWithoutBlockingPublicFifo() public {
        vm.prank(alice);
        uint256 id = gov.propose(T.Action.Orientation, abi.encode(bytes32("old")), bytes32("old"));
        vm.prank(bob);
        gov.support(id);
        vm.prank(alice);
        gov.withdrawProposal(id);
        assertFalse(gov.proposal(id).queued);
        vm.prank(alice);
        uint256 next = gov.propose(T.Action.Orientation, abi.encode(bytes32("next")), bytes32("next"));
        vm.prank(bob);
        gov.support(next);
        assertEq(gov.openNextTechnical(), next);
        assertEq(gov.readyCount(), 0);
        assertEq(gov.proposal(id).start, 0);
        assertEq(bounty.paid(), 0);
        assertEq(gov.technicalOpenedCount(), 1);
    }

    function testWithdrawalRequiresCurrentAuthorBeforeOpening() public {
        vm.prank(alice);
        uint256 id = gov.propose(T.Action.Orientation, abi.encode(bytes32("author")), bytes32("author"));
        vm.prank(bob);
        vm.expectRevert(TechnicalGovernance.InvalidProposal.selector);
        gov.withdrawProposal(id);
        vm.prank(founderVoter);
        vm.expectRevert(TechnicalGovernance.InvalidProposal.selector);
        gov.withdrawProposal(id);
        vm.prank(bob);
        gov.support(id);
        gov.openNextTechnical();
        vm.prank(alice);
        vm.expectRevert(TechnicalGovernance.InvalidProposal.selector);
        gov.withdrawProposal(id);
        _yes(id);
        _finalize(id);
        vm.prank(alice);
        vm.expectRevert(TechnicalGovernance.InvalidProposal.selector);
        gov.withdrawProposal(id);
    }

    function testWithdrawalRightFollowsRotatedSeatAndDoesNotDuplicateIt() public {
        _qualify(carol);
        vm.prank(alice);
        uint256 id = gov.propose(T.Action.Orientation, abi.encode(bytes32("rotate-author")), bytes32("rotate"));
        uint256 seat = gov.memberSeat(alice);
        vm.prank(carol);
        gov.consentRotation(seat);
        vm.prank(alice);
        gov.rotateWallet(carol);
        vm.prank(alice);
        vm.expectRevert(TechnicalGovernance.NotEligible.selector);
        gov.withdrawProposal(id);
        vm.prank(carol);
        gov.withdrawProposal(id);
        assertEq(gov.activeTechnicalProposal(seat), 0);
        assertEq(uint256(gov.proposal(id).result), uint256(TechnicalGovernance.Result.Withdrawn));
        vm.prank(carol);
        vm.expectRevert(TechnicalGovernance.InvalidProposal.selector);
        gov.withdrawProposal(id);
    }

    function testFounderCannotWithdrawAnotherAuthorsProposal() public {
        vm.prank(alice);
        uint256 id = gov.propose(T.Action.Orientation, abi.encode(bytes32("external")), bytes32("external"));
        vm.prank(founderVoter);
        vm.expectRevert(TechnicalGovernance.InvalidProposal.selector);
        gov.withdrawProposal(id);
        assertEq(uint256(gov.proposal(id).result), uint256(TechnicalGovernance.Result.Pending));
        vm.prank(founderVoter);
        uint256 own = gov.propose(T.Action.Orientation, abi.encode(bytes32("founder")), bytes32("founder"));
        vm.prank(founderVoter);
        gov.withdrawProposal(own);
        assertEq(gov.activeTechnicalProposal(1), 0);
    }

    function testTieRestartsWithoutAttendanceDebt() public {
        uint256 id = _attendanceBallot(4);
        vm.prank(founderVoter);
        gov.castVote(id, 1);
        vm.prank(bob);
        gov.castVote(id, 2);
        _finalize(id);
        uint256 seat = gov.memberSeat(alice);
        assertEq(gov.missedVotesForSeat(seat), 0);
        assertEq(gov.activeTechnicalProposal(seat), id);
        vm.prank(alice);
        vm.expectRevert(TechnicalGovernance.InvalidProposal.selector);
        gov.propose(T.Action.Orientation, abi.encode(bytes32("parallel-before-restart")), bytes32("parallel"));
        uint256 next = gov.restartTied(id);
        assertNotEq(gov.proposal(next).root, gov.proposal(id).root);
        assertEq(gov.activeTechnicalProposal(seat), next);
        vm.prank(alice);
        vm.expectRevert(TechnicalGovernance.InvalidProposal.selector);
        gov.propose(T.Action.Orientation, abi.encode(bytes32("parallel-after-restart")), bytes32("parallel"));
        _authorReady(alice);
        _openReady();
        _yes(next);
        _finalize(next);
        assertEq(gov.activeTechnicalProposal(seat), 0);
        assertEq(gov.missedVotesForSeat(seat), 0);
        vm.expectRevert();
        gov.restartTied(id);
    }

    function testAnotherSeatCannotReplaceTiedFounderBallot() public {
        _authorReady(founderVoter);
        bytes memory payload = abi.encode(bytes32("founder-tie"));
        vm.prank(founderVoter);
        uint256 id = gov.propose(T.Action.Orientation, payload, bytes32("founder-tie-dossier"));
        vm.prank(alice);
        gov.support(id);
        assertEq(_openReady(), id);
        vm.prank(founderVoter);
        gov.castVote(id, 1);
        vm.prank(alice);
        gov.castVote(id, 2);
        TechnicalGovernance.Proposal memory p = gov.proposal(id);
        vm.warp(p.end);
        vm.roll(block.number + 1);
        gov.finalize(id);
        assertEq(uint256(gov.proposal(id).result), uint256(TechnicalGovernance.Result.Tie));
        assertEq(gov.activeTechnicalProposal(1), id);

        vm.prank(bob);
        vm.expectRevert(TechnicalGovernance.InvalidProposal.selector);
        gov.propose(T.Action.Orientation, payload, bytes32("copy-from-bob"));
        assertEq(gov.activeTechnicalProposal(1), id);

        uint256 continuation = gov.restartTied(id);
        assertEq(gov.activeTechnicalProposal(1), continuation);
        (, uint256 currentBallot,) = gov.roots(gov.proposal(continuation).root);
        assertEq(currentBallot, continuation);
    }

    function testTiedContinuationCanBeWithdrawnOnlyBeforeItsOpening() public {
        uint256 id = _attendanceBallot(5);
        vm.prank(founderVoter);
        gov.castVote(id, 1);
        vm.prank(bob);
        gov.castVote(id, 2);
        _finalize(id);
        uint256 next = gov.restartTied(id);
        uint256 paidBefore = bounty.paid();
        vm.prank(alice);
        gov.withdrawProposal(next);
        assertEq(gov.activeTechnicalProposal(gov.memberSeat(alice)), 0);
        assertEq(gov.readyCount(), 0);
        vm.expectRevert(TechnicalGovernance.QuorumUnavailable.selector);
        gov.openNextTechnical();
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
        assertEq(bounty.paid(), paidBefore);
    }

    function testIdenticalRejectedDevelopmentRootCannotCreateAttendanceDebt() public {
        _sameRootAttendance(false);
    }

    function testIdenticalNoQuorumRootDoesNotCreateRepeatedAttendanceDebt() public {
        _sameRootAttendance(true);
    }

    function testFiveExecutedTechnicalDecisionsExcludeWithoutAdministrator() public {
        for (uint256 i; i < 5; ++i) {
            if (i != 0) _advance(23 days); // Seven days of voting complete the post-settlement interval.
            _confirmFixtureActivity();
            uint256 id = _retirementBallot(100 + i);
            if (i == 2) {
                vm.prank(alice);
                gov.castVote(id, 3);
            }
            vm.prank(bob); gov.castVote(id, 1);
            vm.prank(founderVoter); gov.castVote(id, 1);
            _finalize(id);
            assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), i < 3 ? i : i - 1);
            _advance(48 hours);
            gov.execute(id);
        }
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 4);
        assertTrue(gov.isEligibleMember(alice));
        _advance(23 days);
        _confirmFixtureActivity();
        uint256 sixth = _retirementBallot(105);
        vm.prank(bob); gov.castVote(sixth, 1);
        vm.prank(founderVoter); gov.castVote(sixth, 1);
        _finalize(sixth);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 4);
        _advance(48 hours);
        gov.execute(sixth);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 5);
        assertFalse(gov.isEligibleMember(alice));
        assertTrue(members.observe(alice));
        assertTrue(gov.isEligibleMember(founderVoter));
    }

    function testFinalizationChronologicalAndNoQuorumDoesNotCount() public {
        uint256 a = _orientation(11);
        vm.prank(bob);
        uint256 b = gov.propose(T.Action.Orientation, abi.encode(bytes32(uint256(999))), bytes32("other"));
        vm.prank(alice);
        gov.support(b);
        gov.openNextTechnical();
        _advance(7 days);
        vm.expectRevert();
        gov.finalize(b);
        gov.finalize(a);
        gov.finalize(b);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
    }

    function _secondBallot(address author, T.Action action, bytes memory payload) private returns (uint256 id) {
        vm.prank(author);
        id = gov.propose(action, payload, keccak256(payload));
        vm.prank(alice);
        gov.support(id);
        assertEq(_openReady(), id);
        _yes(id);
        _fixtureVotes(id);
    }

    function _openReviewAt(uint256 id, uint64 lastEnd) private {
        vm.warp(lastEnd);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(alice); gov.supportChallenge(id, bytes32("review"));
        vm.prank(bob); gov.supportChallenge(id, bytes32("review"));
        assertEq(gov.challenge(id).result, 1);
    }

    function _openCapacityDecisions() private returns (
        CapacityVoteTarget firstVault, CapacityVoteTarget otherVault, uint256 first, uint256 dependent, uint256 independent
    ) {
        firstVault = new CapacityVoteTarget();
        otherVault = new CapacityVoteTarget();
        registry.setProtectionModel(address(firstVault), bytes32("approved"));
        registry.setProtectionModel(address(otherVault), bytes32("approved"));
        bytes32 firstPool = bytes32(uint256(uint160(address(firstVault))));
        bytes32 otherPool = bytes32(uint256(uint160(address(otherVault))));
        first = _technical(T.Action.SetPoolCapacity, abi.encode(block.chainid, firstPool, uint8(0)));
        _yes(first);
        _fixtureVotes(first);
        dependent = _secondBallot(bob, T.Action.SetPoolCapacity, abi.encode(block.chainid, firstPool, uint8(1)));
        independent = _secondBallot(founderVoter, T.Action.SetPoolCapacity, abi.encode(block.chainid, otherPool, uint8(1)));
    }

    function testPendingReviewKeepsSamePoolCapacityOrderedAndIndependentPoolMoving() public {
        (CapacityVoteTarget firstVault, CapacityVoteTarget otherVault, uint256 first, uint256 dependent, uint256 independent)
            = _openCapacityDecisions();
        _openReviewAt(first, gov.proposal(independent).end);

        vm.expectRevert();
        gov.finalize(first);
        vm.expectRevert();
        gov.finalize(dependent);
        gov.finalize(independent);
        assertEq(uint8(gov.proposal(independent).result), uint8(TechnicalGovernance.Result.Adopted));
        _advance(48 hours);
        gov.execute(independent);
        assertEq(otherVault.lastCapacityOrder(), gov.proposal(independent).order);
        assertEq(firstVault.lastCapacityOrder(), 0);
        assertEq(gov.closedTechnicalCount(), 0);
        assertEq(gov.finalizedTechnicalCount(), 0);

        vm.warp(gov.challenge(first).end);
        gov.resolveChallenge(first);
        gov.finalize(first);
        gov.finalize(dependent);
        assertEq(gov.finalizedTechnicalCount(), gov.proposal(independent).order);
        assertEq(gov.closedTechnicalCount(), 0);
        _advance(48 hours);
        gov.execute(first);
        for (uint256 page; page < 4 && gov.closedTechnicalCount() == 0; ++page) {
            assertTrue(gov.settleAttendance(first, 32));
        }
        assertEq(gov.closedTechnicalCount(), gov.proposal(first).order);
        assertFalse(gov.settleAttendance(independent, 32));
        vm.warp(T.capacityDeadline(gov.proposal(dependent).eta));
        gov.invalidateProposal(dependent);
        assertEq(gov.closedTechnicalCount(), gov.proposal(dependent).order);
        for (uint256 page; page < 4 && gov.closedTechnicalCount() < gov.proposal(independent).order; ++page) {
            assertTrue(gov.settleAttendance(independent, 32));
        }
        assertEq(gov.closedTechnicalCount(), gov.proposal(independent).order);
    }

    function _adoptCapacityDecisions(uint256 first, uint256 dependent, uint256 independent) private {
        vm.warp(gov.proposal(independent).end);
        vm.roll(vm.getBlockNumber() + 1);
        gov.finalize(first);
        gov.finalize(dependent);
        gov.finalize(independent);
        assertEq(gov.finalizedTechnicalCount(), gov.proposal(independent).order);
    }

    function testAdoptedReviewPausesOnlyLaterConflictingExecutionAndPreservesSafeEmergency() public {
        (CapacityVoteTarget firstVault, CapacityVoteTarget otherVault, uint256 first, uint256 dependent, uint256 independent)
            = _openCapacityDecisions();
        _adoptCapacityDecisions(first, dependent, independent);
        _openReviewAt(first, gov.proposal(first).finalizedAt);

        // The company's independent dependency suspension remains available throughout the vote.
        address token = address(source);
        bytes32 key = ExternalDependencyLib.dependencyKey(block.chainid, 0, token, address(0), bytes32(0));
        vm.prank(founder); addressReview.approveToken(block.chainid, token);
        vm.prank(founderVoter); vm.expectRevert(PoolExternalAddressReview.Unauthorized.selector);
        addressReview.setDependencySuspended(key, true, bytes32("incident"));
        vm.prank(founder); addressReview.setDependencySuspended(key, true, bytes32("incident"));
        assertTrue(addressReview.suspendedDependencies(key));

        vm.warp(gov.proposal(dependent).eta);
        vm.expectRevert();
        gov.execute(dependent);
        assertEq(firstVault.lastCapacityOrder(), 0);
        gov.execute(independent);
        assertEq(otherVault.lastCapacityOrder(), gov.proposal(independent).order);
        vm.warp(gov.challenge(first).end);
        gov.resolveChallenge(first);
        gov.execute(dependent);
        assertEq(firstVault.lastCapacityOrder(), gov.proposal(dependent).order);
        assertTrue(addressReview.suspendedDependencies(key));
    }

    function testAdoptedReviewOfLaterSamePoolDecisionLeavesEarlierExecutionAvailable() public {
        (CapacityVoteTarget firstVault,, uint256 first, uint256 dependent, uint256 independent) = _openCapacityDecisions();
        _adoptCapacityDecisions(first, dependent, independent);
        _openReviewAt(dependent, gov.proposal(dependent).finalizedAt);
        vm.warp(gov.proposal(first).eta);
        gov.execute(first);
        assertEq(firstVault.lastCapacityOrder(), gov.proposal(first).order);
        assertEq(gov.challenge(dependent).result, 1);
    }

    function testAdoptedReviewBehindCursorKeepsIndependentPendingBallotMoving() public {
        (, CapacityVoteTarget otherVault, uint256 first, uint256 dependent, uint256 independent) = _openCapacityDecisions();
        vm.warp(gov.proposal(independent).end);
        vm.roll(vm.getBlockNumber() + 1);
        gov.finalize(first);
        _openReviewAt(first, gov.proposal(first).finalizedAt);

        vm.expectRevert();
        gov.finalize(dependent);
        gov.finalize(independent);
        assertEq(gov.finalizedTechnicalCount(), gov.proposal(first).order);
        vm.warp(gov.proposal(independent).eta);
        gov.execute(independent);
        assertEq(otherVault.lastCapacityOrder(), gov.proposal(independent).order);
        vm.warp(gov.challenge(first).end);
        gov.resolveChallenge(first);
        gov.finalize(dependent);
        assertEq(gov.finalizedTechnicalCount(), gov.proposal(independent).order);
    }

    function testPendingReviewPreservesSharedClosureFloorPriority() public {
        address firstVault = address(source);
        address secondVault = address(fixtureSource);
        registry.setProtectionModel(firstVault, bytes32("approved"));
        registry.setProtectionModel(secondVault, bytes32("approved"));
        registry.setCount(6);
        uint256 first = _technical(T.Action.RetirePool, abi.encode(firstVault, uint8(1), bytes32("first incident")));
        _yes(first);
        _fixtureVotes(first);
        uint256 second = _secondBallot(bob, T.Action.RetirePool, abi.encode(secondVault, uint8(1), bytes32("second incident")));
        _openReviewAt(first, gov.proposal(second).end);

        vm.expectRevert();
        gov.finalize(second);
        assertEq(registry.reservationOfVault(secondVault), bytes32(0));
        vm.warp(gov.challenge(first).end);
        gov.resolveChallenge(first);
        gov.finalize(first);
        _advance(48 hours);
        gov.execute(first);
        assertEq(registry.activeVaultCount(), 5);
        gov.invalidateProposal(second);
        assertTrue(registry.isCanonicalActive(secondVault));
        assertEq(uint8(gov.proposal(second).result), uint8(TechnicalGovernance.Result.Invalidated));
    }

    function testFinancialGraceFullSevenDaysAndNoRedepositReset() public {
        source.withdraw(alice, 600e8);
        _advance(6 days);
        assertTrue(gov.isEligibleMember(alice));
        source.invest(alice, 600e8);
        members.observe(alice);
        _advance(1 hours);
        source.withdraw(alice, 600e8);
        _advance(1 days - 1);
        assertTrue(gov.isEligibleMember(alice));
        _advance(1);
        assertFalse(gov.isEligibleMember(alice));
        source.invest(alice, 600e8);
        assertFalse(gov.isEligibleMember(alice));
        members.observe(alice);
    }

    function testNetThresholdAnd450To500Zone() public {
        source.withdraw(alice, 130e8);
        members.observe(alice);
        _advance(8 days);
        assertTrue(gov.isEligibleMember(alice));
        members.observe(alice);
        GovernanceMembership.Qualification memory q = members.account(alice);
        assertEq(q.used, 0);
        assertEq(q.stage, 0);
    }

    function testUnknownNonemptyOracleDoesNotInventLowDays() public {
        source.setBroken(true);
        members.observe(alice);
        _advance(30 days);
        assertTrue(gov.isEligibleMember(alice));
        members.observe(alice);
        assertEq(members.account(alice).used, 0);
    }

    function testThresholdLowNonzeroUsesSevenDaysAtSixHourCadence() public {
        source.withdraw(alice, 151e8);
        uint64 start = uint64(vm.getBlockTimestamp());
        for (uint256 i = 1; i <= 28; i++) {
            _advance(6 hours);
            (,bool valid,,) = journal.snapshot(alice);
            assertFalse(valid); // Financial evidence must not lengthen price validity.
            assertTrue(gov.isEligibleMember(alice));
            gov.observe(alice);
            assertEq(members.toleranceUsed(alice), i * 6 hours);
            assertEq(gov.isEligibleMember(alice), i < 28);
        }
        assertEq(journal.insufficiencyReachedAt(alice, journal.insufficientAtTime(alice, start) + 7 days), start + 7 days);
        assertEq(gov.liveMandates(), 2);
        assertTrue(gov.isEligibleMember(founderVoter));
    }

    function testThresholdPartialRecoveryAndLongOrUnknownGaps() public {
        source.withdraw(alice, 200e8);
        _advance(6 hours + 31 minutes);
        gov.observe(alice);
        assertEq(members.toleranceUsed(alice), 6 hours + 31 minutes);
        source.setBroken(true);
        _advance(2 hours);
        gov.observe(alice);
        source.setBroken(false);
        _advance(2 hours);
        gov.observe(alice);
        assertEq(members.toleranceUsed(alice), 7 hours + 1 minutes);
        _advance(7 hours + 1);
        gov.observe(alice);
        assertEq(members.toleranceUsed(alice), 7 hours + 31 minutes);
        source.invest(alice, 50e8); // exactly 450, no consumption or recharge
        _advance(6 hours);
        gov.observe(alice);
        assertEq(members.toleranceUsed(alice), 7 hours + 31 minutes);
        _advance(6 hours);
        gov.observe(alice);
        assertEq(members.toleranceUsed(alice), 7 hours + 31 minutes);
    }

    function testThresholdInterruptedPositionDoesNotBridgeUnobservedInterval() public {
        source.withdraw(alice, 200e8);
        _advance(2 hours);
        source.invest(alice, 200e8);
        _advance(2 hours);
        source.withdraw(alice, 200e8);
        _advance(2 hours);
        gov.observe(alice);
        assertEq(members.toleranceUsed(alice), 30 minutes);
        _advance(6 hours);
        gov.observe(alice);
        assertEq(members.toleranceUsed(alice), 6 hours + 30 minutes);
    }

    function testSub450QuoteExpiresAfterThirtyMinutes() public {
        source.setNav(600e8);
        _advance(15 minutes);
        members.observe(alice);
        _advance(8 days);
        members.observe(alice);
        assertEq(members.account(alice).used, 30 minutes);
        assertTrue(gov.isEligibleMember(alice));
    }

    function testSampledQualificationNotConstantPriceClaim() public {
        source.invest(carol, 600e8);
        members.observe(carol);
        _advance(1 days);
        source.setNav(900e8);
        members.observe(carol);
        source.setNav(1800e8);
        _advance(6 days);
        members.observe(carol);
        _advance(7 days);
        members.observe(carol);
        assertTrue(members.qualified(carol));
    }

    function testWithdrawalGenerationResetsMilestones() public {
        source.invest(carol, 600e8);
        members.observe(carol);
        _advance(7 days);
        members.observe(carol);
        source.withdraw(carol, 600e8);
        source.invest(carol, 600e8);
        _advance(15 minutes);
        members.observe(carol);
        assertEq(members.account(carol).stage, 1);
        assertFalse(members.qualified(carol));
    }

    function testQualifiedApplicationCanBeAdmittedImmediatelyWithoutCompanyReview() public {
        _qualify(carol);vm.prank(carol);uint256 app=members.submitApplication(bytes32("motivation"));
        members.queueAdmission(app);
        uint256 seat=members.processAdmissions(32);
        assertEq(seat,gov.memberSeat(carol));assertTrue(gov.isEligibleMember(carol));
        assertEq(gov.activeMemberCount(),4);assertEq(gov.proposalCount(),0);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)),0);
    }

    function testMembershipEntryThresholdAndMilestoneSpacing() public {
        source.invest(carol, 500e8 - 1);
        members.observe(carol);
        assertEq(members.account(carol).stage, 0);
        source.invest(carol, 1);
        _advance(15 minutes);
        members.observe(carol);
        uint256 firstObservation = vm.getBlockTimestamp();
        assertEq(members.account(carol).stage, 1);
        _advance(6 days);
        members.observe(carol);
        assertEq(members.account(carol).stage, 1);
        _advance(1 days);
        members.observe(carol);
        assertEq(members.account(carol).stage, 2);
        assertFalse(members.qualified(carol));
        _advance(7 days);
        members.observe(carol);
        assertEq(vm.getBlockTimestamp() - firstObservation, 14 days);
        assertEq(members.account(carol).stage, 3);
        assertTrue(members.qualified(carol));
        assertEq(gov.memberSeat(carol), 0, "financial qualification is not admission");
    }

    function testMembershipLateObservationCannotBackdateQualification() public {
        source.invest(carol, 500e8);
        members.observe(carol);
        _advance(14 days);
        members.observe(carol);
        assertEq(members.account(carol).stage, 2);
        assertFalse(members.qualified(carol));
        _advance(7 days);
        members.observe(carol);
        assertTrue(members.qualified(carol));
    }

    function testMembershipApplicationCanPrecedeQualificationButAdmissionCannot() public {
        source.invest(carol, 500e8);
        members.observe(carol);
        assertEq(members.account(carol).stage, 1);
        assertFalse(members.qualified(carol));
        vm.prank(carol);
        uint256 applicationId = members.submitApplication(bytes32("early application"));
        assertEq(members.activeApplication(carol), applicationId);
        _advance(72 hours);
        vm.expectRevert(GovernanceMembership.NotQualified.selector);
        members.queueAdmission(applicationId);
        _advance(4 days);
        members.observe(carol);
        _advance(7 days);
        members.observe(carol);
        members.queueAdmission(applicationId);
        assertEq(gov.memberSeat(carol), 0);
        assertFalse(gov.isEligibleMember(carol));
    }

    function testMembershipApplicationRequiresFreshFiveHundredDollarPosition() public {
        vm.expectRevert(GovernanceMembership.InvalidSeat.selector);
        vm.prank(carol);
        members.submitApplication(bytes32("empty"));
        source.invest(carol, 450e8);
        journal.refresh(carol);
        vm.expectRevert(GovernanceMembership.InvalidSeat.selector);
        vm.prank(carol);
        members.submitApplication(bytes32("below threshold"));
        source.invest(carol, 50e8);
        source.setBroken(true);
        journal.refresh(carol);
        vm.expectRevert(GovernanceMembership.InvalidSeat.selector);
        vm.prank(carol);
        members.submitApplication(bytes32("unknown valuation"));
        source.setBroken(false);
        journal.refresh(carol);
        assertEq(members.account(carol).stage, 0, "application does not require J0 yet");
        _advance(30 minutes + 1);
        vm.expectRevert(GovernanceMembership.InvalidSeat.selector);
        vm.prank(carol);
        members.submitApplication(bytes32("expired valuation"));
        journal.refresh(carol);
        vm.prank(carol);
        uint256 id=members.submitApplication(bytes32("exact threshold"));
        assertEq(id,1);
        assertEq(members.applicationCount(),1);
    }

    function testMembership450IsInclusiveForMaintenanceButNotQualification() public {
        source.withdraw(alice, 150e8);
        members.observe(alice);
        _advance(8 days);
        members.observe(alice);
        (uint256 value, bool valid,,) = journal.snapshot(alice);
        assertTrue(valid);
        assertEq(value, 450e8);
        assertEq(members.toleranceUsed(alice), 0);
        assertTrue(gov.isEligibleMember(alice));
        source.invest(carol, 450e8);
        members.observe(carol);
        _advance(7 days);
        members.observe(carol);
        assertEq(members.account(carol).stage, 0);
        assertFalse(members.qualified(carol));
    }

    function testMembershipGraceIsCumulativeAfterShortReturn() public {
        source.withdraw(alice, 600e8);
        _advance(3 days);
        source.invest(alice, 600e8);
        members.observe(alice);
        assertEq(members.toleranceUsed(alice), 3 days);
        _advance(15 minutes);
        source.withdraw(alice, 600e8);
        _advance(4 days - 1);
        assertTrue(gov.isEligibleMember(alice));
        _advance(1);
        assertFalse(gov.isEligibleMember(alice));
        assertEq(members.toleranceUsed(alice), 7 days);
    }

    function testMembershipWithdrawalUsesCreditedCapitalDespiteMarketGains() public {
        _qualify(carol);
        source.setNav(3600e8);
        journal.refresh(carol);
        (,, uint64 generationBefore,) = journal.snapshot(carol);
        source.withdraw(carol, 101e8);
        journal.refresh(carol);
        (uint256 value, bool valid, uint64 generationAfter,) = journal.snapshot(carol);
        assertTrue(valid);
        assertGe(value, 500e8);
        assertEq(generationAfter, generationBefore + 1);
        _advance(15 minutes);
        members.observe(carol);
        assertEq(members.account(carol).stage, 1);
        assertFalse(members.qualified(carol));
    }

    function testMembershipAdmissionNeedsFreshObservationAndValidQuote() public {
        _qualify(carol);
        assertTrue(members.qualified(carol));
        _advance(30 minutes + 1);
        assertFalse(members.qualified(carol));
        members.observe(carol);
        assertTrue(members.qualified(carol));
        source.setBroken(true);
        _advance(15 minutes);
        members.observe(carol);
        assertFalse(members.qualified(carol));
    }

    function testFinancialExpiryHistoryBeforeMaterialization() public {
        uint64 from = uint64(block.number + 1);
        _advance(1);
        uint64 started = uint64(vm.getBlockTimestamp());
        source.withdraw(alice, 600e8);
        _advance(8 days);
        uint64 until = uint64(block.number);
        uint64 ended = uint64(vm.getBlockTimestamp());
        _advance(1);
        assertFalse(gov.eligibleThroughoutPeriod(alice, from, until, started, ended));
        members.observe(alice);
        assertFalse(gov.eligibleThroughoutPeriod(alice, from, until, started, ended));
    }

    function testHistoricEarnedPeriodSurvivesLaterExclusion() public {
        uint64 from = uint64(block.number + 1);
        _advance(1);
        uint64 started = uint64(vm.getBlockTimestamp());
        _advance(1);
        uint64 until = uint64(block.number);
        uint64 ended = uint64(vm.getBlockTimestamp());
        _advance(1);
        source.withdraw(alice, 600e8);
        _advance(8 days);
        assertTrue(gov.eligibleThroughoutPeriod(alice, from, until, started, ended));
        members.observe(alice);
        assertTrue(gov.eligibleThroughoutPeriod(alice, from, until, started, ended));
    }

    function testPoolRetirementFloorAtProposalAndExecution() public {
        registry.setCount(5);
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(
            T.Action.RetirePool,
            abi.encode(address(source), uint8(1), keccak256("security evidence")),
            bytes32("retire")
        );
        registry.setCount(6);
        uint256 id =
            _technical(T.Action.RetirePool, abi.encode(address(source), uint8(1), keccak256("security evidence")));
        _yes(id);
        _finalize(id);
        _advance(48 hours);
        registry.setCount(5);
        vm.expectRevert();
        gov.execute(id);
        registry.setCount(6);
        gov.execute(id);
        assertEq(registry.activeVaultCount(), 5);
    }

    function testRetirementReservationUsesProposalIdWhenSnapshotIdsDiverge() public {
        for (uint256 i; i < 2; ++i) {
            vm.prank(alice);
            uint256 abandoned = gov.propose(T.Action.Orientation, abi.encode(bytes32(i + 1)), bytes32(i + 1));
            vm.prank(alice);
            gov.withdrawProposal(abandoned);
        }

        uint256 id = _technical(T.Action.RetirePool,
            abi.encode(address(source), uint8(1), keccak256("security evidence")));
        assertNotEq(id, gov.proposalSnapshots(id));
        _yes(id);
        _finalize(id);
        bytes32 decision = keccak256(abi.encode(address(gov), id, gov.proposal(id).root));
        assertEq(registry.reservationOfVault(address(source)), decision);
        assertEq(registry.reservations(decision), address(source));

        _advance(48 hours);
        gov.execute(id);
        assertEq(registry.activeVaultCount(), 10);
        assertEq(registry.reservationOfVault(address(source)), bytes32(0));
    }

    function testInvalidatedRetirementReleasesExactReservation() public {
        for (uint256 i; i < 2; ++i) {
            vm.prank(alice);
            uint256 abandoned = gov.propose(T.Action.Orientation, abi.encode(bytes32(i + 1)), bytes32(i + 1));
            vm.prank(alice);
            gov.withdrawProposal(abandoned);
        }

        uint256 id = _technical(T.Action.RetirePool,
            abi.encode(address(source), uint8(1), keccak256("security evidence")));
        assertNotEq(id, gov.proposalSnapshots(id));
        _yes(id);
        _finalize(id);
        bytes32 decision = keccak256(abi.encode(address(gov), id, gov.proposal(id).root));
        assertEq(registry.reservationOfVault(address(source)), decision);

        ObjectiveSafetyMock(address(gov.safetyVerifier())).setAllowed(false);
        gov.invalidateProposal(id);
        assertEq(registry.reservationOfVault(address(source)), bytes32(0));
        assertEq(registry.reservations(decision), address(0));
    }

    function testRetirementRequiresEvidenceAtProposalAndAgainAtExecution() public {
        ObjectiveSafetyMock verifier=ObjectiveSafetyMock(address(gov.safetyVerifier()));
        verifier.setAllowed(false);
        vm.prank(alice);vm.expectRevert();gov.propose(T.Action.RetirePool,abi.encode(address(source),uint8(1),keccak256("invented")),bytes32("retire"));
        verifier.setAllowed(true);
        uint256 id=_technical(T.Action.RetirePool,abi.encode(address(source),uint8(1),keccak256("fixture evidence")));
        _yes(id);_finalize(id);_advance(48 hours);verifier.setAllowed(false);
        vm.expectRevert();gov.execute(id);assertEq(registry.activeVaultCount(),11);
        verifier.setAllowed(true);gov.execute(id);assertEq(registry.activeVaultCount(),10);
    }

    function testSealedGovernanceCannotReplaceObjectiveVerifier() public {
        IObjectivePoolSafety replacement=IObjectivePoolSafety(address(new ObjectiveSafetyMock(address(gov))));
        vm.expectRevert();gov.configureSafetyVerifier(replacement);
        vm.prank(founder);vm.expectRevert();gov.configureSafetyVerifier(IObjectivePoolSafety(address(0)));
    }

    function testPublicInvalidationCannotUseLowGasAsProof() public {
        uint256 id=_technical(T.Action.RetirePool,abi.encode(address(source),uint8(1),keccak256("fixture evidence")));
        ObjectiveSafetyMock(address(gov.safetyVerifier())).setMinimumEvidenceGas(500_000);
        gov.assertDecisionValid(id);
        (bool success,)=address(gov).call{gas:400_000}(abi.encodeCall(gov.invalidateProposal,(id)));
        assertFalse(success,"underfunded callback must not cancel a valid proposal");
        assertEq(uint8(gov.proposal(id).result),0);
    }

    function testSafeClosureInvalidatesStrategyRetirementAndReleasesFollowingBallot() public {
        uint256 retirement = _technical(T.Action.RetirePool, abi.encode(address(source), uint8(2), bytes32("strategy")));
        _yes(retirement);
        _fixtureVotes(retirement);
        vm.prank(bob);
        uint256 next = gov.propose(T.Action.Orientation, abi.encode(bytes32("next")), bytes32("discussion"));
        vm.prank(alice);
        gov.support(next);
        assertEq(_openReady(), next);
        assertEq(gov.proposal(next).order, gov.proposal(retirement).order + 1);

        ObjectiveSafetyMock(address(gov.safetyVerifier())).setFailure(5);
        vm.expectRevert(GovernanceBallotLib.ValidationUnavailable.selector);
        gov.invalidateProposal(retirement);
        registry.closeBySafe(address(source));
        gov.invalidateProposal(retirement);
        assertEq(uint8(gov.proposal(retirement).result), uint8(TechnicalGovernance.Result.Invalidated));
        assertEq(gov.closedTechnicalCount(), gov.proposal(retirement).order);
        _finalize(next);
        assertEq(gov.finalizedTechnicalCount(), gov.proposal(next).order);
        assertEq(registry.activeVaultCount(), 10);
    }

    function testSafeClosureInvalidatesAdoptedCommissionRetirementAndReleasesReservation() public {
        uint256 id = _technical(T.Action.RetirePool, abi.encode(address(source), uint8(3), bytes32("commission")));
        _yes(id);
        _finalize(id);
        assertNotEq(registry.reservationOfVault(address(source)), bytes32(0));
        registry.closeBySafe(address(source));
        ObjectiveSafetyMock(address(gov.safetyVerifier())).setFailure(5);
        _advance(48 hours);
        vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
        gov.execute(id);
        gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Invalidated));
        assertEq(registry.reservationOfVault(address(source)), bytes32(0));
        assertEq(registry.activeVaultCount(), 10);
    }

    function testUnchangedCapacityRejectedAtEntryAndInvalidatedWithoutAbsencesAfterAdoption() public {
        address vault = makeAddr("competing capacity vault");
        address pause = makeAddr("competing capacity controller");
        vm.etch(vault, hex"00"); vm.etch(pause, hex"00");
        vm.mockCall(vault, abi.encodeWithSignature("pauseController()"), abi.encode(pause));
        vm.mockCall(pause, abi.encodeWithSignature("lastCapacityOrder()"), abi.encode(uint64(0)));
        vm.mockCall(pause, abi.encodeWithSignature("capacityChangeMask()"), abi.encode(uint8(0x43)));
        registry.setProtectionModel(vault, bytes32("approved model"));
        bytes32 pool = bytes32(uint256(uint160(vault)));
        vm.prank(alice); vm.expectRevert();
        gov.propose(T.Action.SetPoolCapacity, abi.encode(block.chainid,pool,uint8(2)), bytes32("same"));
        uint256 id = _technical(T.Action.SetPoolCapacity,abi.encode(block.chainid,pool,uint8(1)));
        vm.prank(bob); gov.castVote(id,1); _finalize(id); _advance(48 hours);
        vm.mockCall(pause, abi.encodeWithSignature("capacityChangeMask()"), abi.encode(uint8(0x45)));
        vm.expectRevert(); gov.execute(id);
        gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Invalidated));
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)),0);
    }

    function testCollectiveCapacityVoteExecutesOnlyTheApprovedTierOnItsPool() public {
        address vault = makeAddr("capacity vault");
        address pause = makeAddr("capacity controller");
        vm.etch(vault, hex"00");
        vm.etch(pause, hex"00");
        vm.mockCall(vault, abi.encodeWithSignature("pauseController()"), abi.encode(pause));
        vm.mockCall(pause, abi.encodeWithSignature("capacityChangeMask()"), abi.encode(uint8(0x43)));
        vm.mockCall(pause, abi.encodeWithSignature("lastCapacityOrder()"), abi.encode(uint64(0)));
        registry.setProtectionModel(vault, bytes32("approved model"));
        bytes32 target = bytes32(uint256(uint160(vault)));
        uint256 id = _technical(T.Action.SetPoolCapacity, abi.encode(block.chainid, target, uint8(1)));
        assertFalse(gov.proposal(id).founderFactory);
        _yes(id); _finalize(id); _advance(48 hours);
        vm.mockCall(pause, abi.encodeWithSignature("maxPoolTvlUsd()"), abi.encode(uint64(2_000_000)));
        vm.expectCall(pause, abi.encodeWithSignature("applyCapacityTier(uint8,uint64)", uint8(1), gov.proposal(id).order));
        gov.execute(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Executed));
        assertEq(registry.nextCapacityChangeAt(vault), vm.getBlockTimestamp()+30 days);
        vm.prank(alice); vm.expectRevert();
        gov.propose(T.Action.SetPoolCapacity, abi.encode(block.chainid, target, uint8(3)), bytes32("invalid tier"));
    }
    function _adoptCapacityMandate() internal returns (uint256 id, CapacityVoteTarget vault) {
        vault = new CapacityVoteTarget();
        registry.setProtectionModel(address(vault), bytes32("approved model"));
        id = _technical(T.Action.SetPoolCapacity, abi.encode(block.chainid, bytes32(uint256(uint160(address(vault)))), uint8(0)));
        vm.prank(bob);
        gov.castVote(id, 1);
        _finalize(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Adopted));
    }

    function testCapacityVoteCannotLowerOneOfLastFiveOrConsumeItsCooldown() public {
        (uint256 id, CapacityVoteTarget vault) = _adoptCapacityMandate();
        vm.warp(gov.proposal(id).eta);
        bytes memory selector = abi.encodeWithSignature("capacityChangeMask()");
        vm.mockCall(address(vault), selector, abi.encode(uint8(0x4b)));
        vm.expectRevert(ElectorateSnapshots.CapacityEvidenceUnavailable.selector); gov.execute(id);
        vm.expectRevert(GovernanceBallotLib.ValidationUnavailable.selector); gov.invalidateProposal(id);
        vm.mockCall(address(vault), selector, abi.encode(uint8(0x43)));
        registry.setDepositFloorUnavailable(true);
        vm.expectRevert(bytes("deposit floor"));
        gov.execute(id);
        assertEq(vault.maxPoolTvlUsd(), 5_000_000);
        assertEq(vault.lastCapacityOrder(), 0);
        assertEq(registry.nextCapacityChangeAt(address(vault)), 0);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Adopted));
        registry.setDepositFloorUnavailable(false);
        gov.execute(id);
        assertEq(vault.maxPoolTvlUsd(), 1_000_000);
    }
    function testCapacityMandateExecutesAtLastValidSecond() public {
        (uint256 id, CapacityVoteTarget vault) = _adoptCapacityMandate();
        vm.warp(uint256(gov.proposal(id).eta) + 30 days - 1);
        gov.execute(id);
        assertEq(vault.lastCapacityOrder(), gov.proposal(id).order);
        assertEq(registry.nextCapacityChangeAt(address(vault)), vm.getBlockTimestamp() + 30 days);
    }

    function testCapacityMandateExpiryIsExclusiveAndWaivesAttendance() public {
        (uint256 id, CapacityVoteTarget vault) = _adoptCapacityMandate();
        vm.warp(uint256(gov.proposal(id).eta) + 30 days);
        vm.expectRevert(GovernanceBallotLib.InvalidProposal.selector);
        gov.execute(id);
        gov.invalidateProposal(id);
        while (gov.closedTechnicalCount() < gov.proposal(id).order) gov.settleAttendance(id, 32);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Expired));
        assertEq(vault.lastCapacityOrder(), 0);
        assertEq(registry.nextCapacityChangeAt(address(vault)), 0);
        assertEq(gov.missedVotesForSeat(gov.memberSeat(alice)), 0);
    }

    function testCapacityMandateDelayedChallengeResolutionCannotReviveExpiry() public {
        (uint256 id, CapacityVoteTarget vault) = _adoptCapacityMandate();
        vm.prank(bob);
        gov.supportChallenge(id, bytes32("review"));
        vm.prank(alice);
        gov.supportChallenge(id, bytes32("review"));
        uint64 notice = gov.challenge(id).end + 48 hours;
        assertEq(gov.proposal(id).eta, notice);
        vm.warp(uint256(notice) + 30 days);
        gov.resolveChallenge(id);
        assertEq(gov.proposal(id).eta, notice);
        vm.expectRevert(GovernanceBallotLib.InvalidProposal.selector);
        gov.execute(id);
        gov.invalidateProposal(id);
        assertEq(vault.lastCapacityOrder(), 0);
    }

    function testCapacityCooldownFollowsPoolAcrossProposersAndOnlySuccessfulExecution() public {
        CapacityVoteTarget vault = new CapacityVoteTarget();
        registry.setProtectionModel(address(vault), bytes32("approved model"));
        bytes32 pool = bytes32(uint256(uint160(address(vault))));
        uint256 first = _technical(T.Action.SetPoolCapacity, abi.encode(block.chainid,pool,uint8(0)));
        _yes(first); _finalize(first); _advance(48 hours);
        vault.rejectChanges(true);
        vm.expectRevert(bytes("controller unavailable")); gov.execute(first);
        assertEq(registry.nextCapacityChangeAt(address(vault)),0);
        vault.rejectChanges(false);
        gov.execute(first);
        uint64 next = registry.nextCapacityChangeAt(address(vault));

        _ensureBindingPopulation();
        vm.prank(bob);
        uint256 second = gov.propose(T.Action.SetPoolCapacity, abi.encode(block.chainid,pool,uint8(1)), bytes32("new tier"));
        vm.prank(alice); gov.support(second);
        assertEq(_openReady(),second);
        _yes(second); _finalize(second); _advance(48 hours);
        assertLt(vm.getBlockTimestamp(),next);
        vm.warp(next - 1);
        vm.expectRevert(bytes("capacity cooldown")); gov.execute(second);
        assertEq(uint8(gov.proposal(second).result),uint8(TechnicalGovernance.Result.Adopted));
        assertEq(registry.nextCapacityChangeAt(address(vault)),next);
        vm.warp(next);
        gov.execute(second);
        assertEq(vault.lastCapacityOrder(),gov.proposal(second).order);
        assertEq(registry.nextCapacityChangeAt(address(vault)),uint256(next) + 30 days);

        uint256 back = _technical(T.Action.SetPoolCapacity, gov.proposal(first).payload);
        _yes(back); _finalize(back); _advance(48 hours);
        uint64 ready = registry.nextCapacityChangeAt(address(vault));
        if (vm.getBlockTimestamp() < ready) vm.warp(ready);
        gov.execute(back);
        assertNotEq(gov.proposal(back).root, gov.proposal(first).root);
        assertEq(vault.lastCapacityOrder(), gov.proposal(back).order);
        assertEq(vault.capacityChangeMask(), 0x46);
    }

    function testSupersededCapacityVoteIsObjectivelyInvalid() public {
        address vault = makeAddr("superseded capacity vault");
        address pause = makeAddr("superseded controller");
        vm.etch(vault, hex"00"); vm.etch(pause, hex"00");
        vm.mockCall(vault,abi.encodeWithSignature("pauseController()"),abi.encode(pause));
        vm.mockCall(pause,abi.encodeWithSignature("capacityChangeMask()"),abi.encode(uint8(0x43)));
        vm.mockCall(pause,abi.encodeWithSignature("lastCapacityOrder()"),abi.encode(uint64(0)));
        registry.setProtectionModel(vault,bytes32("approved model"));
        uint256 id = _technical(T.Action.SetPoolCapacity,abi.encode(block.chainid,bytes32(uint256(uint160(vault))),uint8(0)));
        _yes(id); _finalize(id); _advance(48 hours);
        vm.mockCall(pause,abi.encodeWithSignature("lastCapacityOrder()"),abi.encode(gov.proposal(id).order + 1));
        vm.expectRevert(); gov.execute(id);
        gov.invalidateProposal(id);
        assertEq(uint8(gov.proposal(id).result), uint8(TechnicalGovernance.Result.Invalidated));
    }
    function testHistoricalPrincipalDrainCanRatifySafeClosureWithoutBypassingActivePoolFloor() public {
        ObjectiveSafetyMock verifier=ObjectiveSafetyMock(address(gov.safetyVerifier()));
        registry.closeBySafe(address(source));registry.setCount(3);
        vm.prank(alice);vm.expectRevert();gov.propose(T.Action.RetirePool,abi.encode(address(source),uint8(1),keccak256("fixture")),bytes32("retire"));
        verifier.setPrincipalDrain(true);
        uint256 id=_technical(T.Action.RetirePool,abi.encode(address(source),uint8(1),keccak256("fixture")));
        _yes(id);_finalize(id);_advance(48 hours);
        verifier.setFailure(5);
        vm.expectRevert(GovernanceBallotLib.ValidationUnavailable.selector);
        gov.invalidateProposal(id);
        vm.expectRevert(ObjectiveSafetyMock.UnexpectedVerifierFailure.selector);
        gov.execute(id);
        verifier.setFailure(0);
        gov.execute(id);assertEq(registry.activeVaultCount(),3);
        assertTrue(registry.safetyClosed(address(source)));
        assertTrue(verifier.ratified());
        vm.prank(alice);vm.expectRevert();gov.propose(T.Action.RetirePool,abi.encode(address(source),uint8(1),keccak256("another receipt")),bytes32("repeat"));
    }

    function testBountyFailureDoesNotBlockFinalizeOrExecute() public {
        bounty.setFail(true);
        uint256 id = _orientation(91);
        _yes(id);
        _finalize(id);
        _advance(48 hours);
        gov.execute(id);
        assertEq(uint256(gov.proposal(id).result), uint256(TechnicalGovernance.Result.Executed));
    }

    function testNoEconomicOrArbitraryAction() public {
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(T.Action.Orientation, abi.encode(founder, uint256(123), hex"a9059cbb"), bytes32("bad"));
        vm.prank(alice);
        vm.expectRevert();
        gov.propose(T.Action.RecoverWallet, abi.encode(uint256(1), carol), bytes32("founder"));
    }

    function testHistoricAvailabilityLookupSkipsThousandClosedPeriods() public {
        // These registry fixtures ended before the latest native checkpoint.
        for (uint64 i; i < 1000; ++i) {
            registry.historicalAvailability(10 days + i * 60, 10 days + i * 60 + 1);
        }
        source.withdraw(alice, 600e8);
        uint64 from = uint64(vm.getBlockTimestamp());
        uint64 fromBlock = uint64(vm.getBlockNumber());
        _advance(6 days);
        members.observe(alice);
        _advance(1 hours);
        uint256 startGas = gasleft();
        assertTrue(gov.isEligibleMember(alice));
        uint256 lookupGas = startGas - gasleft();
        assertLt(lookupGas, 150000);
        startGas = gasleft();
        assertTrue(gov.eligibleThroughoutPeriod(alice, fromBlock, uint64(vm.getBlockNumber() - 1), from, from + 6 days));
        assertLt(startGas - gasleft(), 200000);
        vm.cool(address(gov));
        vm.cool(address(members));
        vm.cool(address(journal));
        vm.cool(address(registry));
        (bool known, bytes memory result) = address(gov).staticcall{gas: 250000}(
            abi.encodeCall(
                gov.eligibleThroughoutPeriod, (alice, fromBlock, uint64(vm.getBlockNumber() - 1), from, from + 6 days)
            )
        );
        assertTrue(known, "cold long history must fit the rebate stipend");
        assertTrue(abi.decode(result, (bool)));
        emit log_named_uint("thousandOldAvailabilityPeriodsLookupGas", lookupGas);
        _advance(1 days);
        assertFalse(gov.isEligibleMember(alice));
    }

    function testOldCreationIdRemainsDiscoverableWhenOpenedAfterNewerProposals() public {
        vm.prank(alice);
        uint256 old = gov.propose(T.Action.Orientation, abi.encode(bytes32("old-but-not-open")), bytes32("old-dossier"));
        for (uint256 i; i < 21; ++i) {
            _authorReady(bob);
            vm.prank(bob);
            uint256 id = gov.propose(T.Action.Orientation, abi.encode(bytes32(i + 1000)), bytes32("newer"));
            vm.prank(alice);
            gov.support(id);
            gov.openNextTechnical();
            _yes(id);
            _finalize(id);
            _advance(48 hours);
            gov.execute(id);
        }
        vm.prank(bob);
        gov.support(old);
        gov.openNextTechnical();
        assertEq(gov.proposalCount(), 22);
        assertEq(gov.electorateSnapshots().openedBallotCount(), 22);
        (uint256 lastId, uint64 opened) = gov.electorateSnapshots().openedBallots(21);
        assertEq(lastId, old);
        assertEq(opened, vm.getBlockTimestamp());
        assertEq(uint256(gov.proposal(old).result), uint256(TechnicalGovernance.Result.Pending));
        assertGt(gov.proposal(old).end, vm.getBlockTimestamp());
        ElectorateSnapshots index = gov.electorateSnapshots();
        vm.expectRevert();
        index.create(0, 999);
    }

    function testAdoptedRetirementWithoutInitialSlotRetriesAtExecution() public {
        uint256 id =
            _technical(T.Action.RetirePool, abi.encode(address(source), uint8(1), keccak256("security evidence")));
        _yes(id);
        registry.setReservationsFail(true);
        _finalize(id);
        assertEq(uint256(gov.proposal(id).result), uint256(TechnicalGovernance.Result.Adopted));
        _advance(48 hours);
        vm.expectRevert();
        gov.execute(id);
        registry.setReservationsFail(false);
        gov.execute(id);
        assertFalse(registry.isCanonicalActive(address(source)));
        assertEq(registry.activeVaultCount(), 10);
        vm.expectRevert();
        gov.execute(id);
    }

    function testGovernorCreationFitsWithBootstrapArgumentsAndCanonicalRecorder() public view {
        address[] memory nominees = new address[](2);
        nominees[0] = alice;
        nominees[1] = bob;
        assertLe(type(TechnicalGovernance).creationCode.length
            + abi.encode(founder, address(this), journal, catalogue, members, nominees).length, 49_152);
        assertLe(type(GovernanceMembership).creationCode.length
            + abi.encode(founderVoter, founder, address(this), journal).length, 49_152);
        ElectorateSnapshots electorate = gov.electorateSnapshots();
        assertEq(electorate.BUILDER_CODEHASH(), keccak256(type(GovernanceCapitalSnapshotBuilder).runtimeCode));
        assertEq(electorate.capitalSnapshots().electorate(), address(electorate));
        assertEq(address(electorate.capitalSnapshots().journal()), address(journal));
        assertEq(address(electorate.capitalSnapshots()), vm.computeCreateAddress(address(electorate), 1));
    }

    function testRuntimesFitEvmLimit() public view {
        assertLe(address(gov).code.length, 24_576);
        assertLe(address(members).code.length, 24_576);
        assertLe(address(catalogue).code.length, 24_576);
        assertLe(address(catalogue.admissionRegistry()).code.length,24_576);
        assertLe(address(journal).code.length, 24_576);
        assertLe(address(GovernanceBallotLib).code.length,24_576);
        assertLe(address(GovernanceExecutionLib).code.length,24_576);
        assertLe(address(gov.electorateSnapshots()).code.length,24_576);
        assertLe(address(gov.electorateSnapshots().capitalSnapshots()).code.length,24_576);
    }

    function testArbitraryCandidatesAndNoOpBatchCannotEarnBounties() public {
        address[] memory list = new address[](1);
        list[0] = carol;
        _advance(6 hours);
        gov.observeBatch(list);
        assertEq(bounty.paid(), 0);
        gov.observeBatch(list);
        assertEq(bounty.paid(), 0);
        list[0] = alice;
        gov.observeBatch(list);
        assertEq(bounty.paid(), 1);
        gov.observeBatch(list);
        assertEq(bounty.paid(), 1);
    }

    function testBatchDoesNotRewardStaleMultichainReference() public {
        address[] memory list = new address[](1);
        list[0] = alice;
        _advance(6 hours);
        uint64 observedAt = uint64(block.timestamp);
        vm.mockCall(
            address(journal),
            abi.encodeWithSignature("observationTimestamp(address)", alice),
            abi.encode(observedAt)
        );
        gov.observeBatch(list);
        assertEq(bounty.paid(), 1);

        _advance(6 hours);
        gov.observeBatch(list);
        assertEq(bounty.paid(), 1, "stale observation must not earn a second bounty");
    }

    function testEarlyControlAndUnknownQuoteCannotEarnControlBounty() public {
        _advance(31 minutes);
        gov.observe(alice);
        assertEq(bounty.paid(), 0);
        _advance(15 minutes);
        source.setBroken(true);
        gov.observe(alice);
        assertEq(bounty.paid(), 0);
    }

    function testExclusionBountyOncePerSeatEpoch() public {
        source.withdraw(alice, 600e8);
        _advance(7 days);
        gov.observe(alice);
        assertEq(bounty.paid(), 1);
        gov.observe(alice);
        assertEq(bounty.paid(), 1);
    }

    function testFullQualifiedRechargeRestoresSevenDays() public {
        source.withdraw(alice, 600e8);
        _advance(6 days);
        source.invest(alice, 600e8);
        members.observe(alice);
        assertEq(members.account(alice).used, 6 days);
        _advance(7 days);
        members.observe(alice);
        assertEq(members.account(alice).used, 6 days);
        _advance(7 days);
        members.observe(alice);
        assertEq(members.account(alice).used, 0);
        source.withdraw(alice, 600e8);
        _advance(7 days - 1);
        assertTrue(gov.isEligibleMember(alice));
        _advance(1);
        assertFalse(gov.isEligibleMember(alice));
    }

    function testRotationKeepsHistoricalAuthorBoundToOneSeat() public {
        uint256 seat = gov.memberSeat(alice);
        uint256 other = gov.memberSeat(bob);
        _qualify(carol);
        vm.prank(carol); gov.consentRotation(seat);
        vm.prank(alice); gov.rotateWallet(carol);
        _qualify(alice);
        vm.prank(alice); vm.expectRevert(TechnicalGovernance.NotEligible.selector); gov.consentRotation(other);
        vm.prank(address(gov)); vm.expectRevert(GovernanceMembership.InvalidSeat.selector); members.rotate(other,alice);
        vm.prank(alice); gov.consentRotation(seat);
        vm.prank(carol); gov.rotateWallet(alice);
        assertEq(gov.memberSeat(alice),seat);
    }

    function testRotationKeepsSeatCounterAndOneBallotVote() public {
        _qualify(carol);
        uint256 id = _orientation(808);
        vm.prank(alice);
        gov.castVote(id, 1);
        uint256 seat = gov.memberSeat(alice);
        vm.prank(carol);
        gov.consentRotation(seat);
        vm.prank(alice);
        gov.rotateWallet(carol);
        assertEq(gov.memberSeat(carol), seat);
        assertFalse(gov.isEligibleMember(alice));
        vm.prank(carol);
        vm.expectRevert();
        gov.castVote(id, 1);
        vm.prank(bob);
        gov.castVote(id, 1);
        _finalize(id);
        assertEq(gov.missedVotesForSeat(seat), 0);
    }

    function testRotationCarriesUnmaterializedToleranceDebt() public {
        _qualify(carol);
        source.withdraw(alice, 600e8);
        _advance(6 days);
        assertEq(members.account(alice).used, 0);
        assertEq(members.toleranceUsed(alice), 6 days);
        assertTrue(gov.isEligibleMember(alice));
        members.observe(carol);
        uint256 seat = gov.memberSeat(alice);
        vm.prank(carol);
        gov.consentRotation(seat);
        vm.prank(alice);
        gov.rotateWallet(carol);
        GovernanceMembership.Qualification memory q = members.account(carol);
        assertEq(q.used, 6 days);
        assertEq(members.toleranceUsed(carol), 6 days);
        assertEq(q.stage, 0);
        assertEq(q.milestoneAt, 0);
        assertEq(q.checkedAt, block.timestamp);
        assertFalse(gov.isEligibleMember(alice));
        source.withdraw(carol, 600e8);
        _advance(1 days - 1);
        assertTrue(gov.isEligibleMember(carol));
        _advance(1);
        assertFalse(gov.isEligibleMember(carol));
        assertEq(members.toleranceUsed(carol), 7 days);
        members.observe(carol);
        (,,,,,,, bool active) = members.seats(seat);
        assertFalse(active);
        assertTrue(gov.isEligibleMember(founderVoter));
        assertEq(members.toleranceUsed(founderVoter), 0);
    }

    function testRotationCannotReuseReceivingWalletQualificationForRecharge() public {
        _qualify(carol);
        source.withdraw(alice, 600e8);
        _advance(6 days);
        members.observe(alice);
        members.observe(carol);
        assertEq(members.account(alice).used, 6 days);
        assertEq(members.account(carol).stage, 3);
        uint256 seat = gov.memberSeat(alice);
        vm.prank(carol);
        gov.consentRotation(seat);
        vm.prank(alice);
        gov.rotateWallet(carol);
        assertEq(members.account(carol).used, 6 days);
        assertEq(members.account(carol).stage, 0);
        members.observe(carol); // The transfer itself does not start a recharge.
        assertEq(members.account(carol).used, 6 days);
        _advance(15 minutes);
        members.observe(carol);
        assertEq(members.account(carol).stage, 1);
        assertEq(members.account(carol).used, 6 days);
        _advance(7 days);
        members.observe(carol);
        assertEq(members.account(carol).stage, 2);
        assertEq(members.account(carol).used, 6 days);
        _advance(7 days);
        members.observe(carol);
        assertEq(members.account(carol).stage, 0);
        assertEq(members.account(carol).used, 0);
        assertEq(gov.memberSeat(carol), seat);
    }

    function testRotationPreservesMissesAlongsideLiveFinancialDebt() public {
        _qualify(carol);
        for (uint256 i; i < 2; ++i) {
            if (i != 0) _advance(23 days);
            uint256 id = _retirementBallot(900 + i);
            vm.prank(founderVoter);
            gov.castVote(id, 1);
            vm.prank(bob);
            gov.castVote(id, 1);
            _finalize(id);
            _advance(48 hours);
            gov.execute(id);
        }
        uint256 seat = gov.memberSeat(alice);
        uint64 epoch = members.membershipEpoch(seat);
        assertEq(gov.missedVotesForSeat(seat), 2);
        source.withdraw(alice, 600e8);
        _advance(2 days);
        members.observe(carol);
        vm.prank(carol);
        gov.consentRotation(seat);
        vm.prank(alice);
        gov.rotateWallet(carol);
        assertEq(gov.missedVotesForSeat(seat), 2);
        assertEq(members.membershipEpoch(seat), epoch);
        assertEq(members.account(carol).used, 2 days);
        assertEq(gov.memberSeat(carol), seat);
    }

    function testFounderRotationRemainsForbiddenAndSeatExempt() public {
        _qualify(carol);
        vm.prank(carol);
        vm.expectRevert(TechnicalGovernance.NotEligible.selector);
        gov.consentRotation(1);
        vm.prank(founderVoter);
        vm.expectRevert(TechnicalGovernance.Unauthorized.selector);
        gov.rotateWallet(carol);
        vm.prank(address(gov));
        vm.expectRevert(GovernanceMembership.InvalidSeat.selector);
        members.rotate(1, carol);
        assertEq(gov.memberSeat(founderVoter), 1);
        assertTrue(gov.isEligibleMember(founderVoter));
        assertEq(gov.missedVotesForSeat(1), 0);
    }

    function testCollectiveRecoveryCannotReplaceHolderEvenWithConsent() public {
        _qualify(carol);
        uint256 seat = gov.memberSeat(alice);
        vm.prank(carol); gov.consentRotation(seat);
        vm.prank(bob); vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
        gov.propose(T.Action.RecoverWallet, abi.encode(seat, carol), bytes32("replacement"));
        assertEq(gov.memberSeat(alice), seat);
        assertTrue(gov.rotationConsent(seat, carol));
        vm.prank(alice); gov.rotateWallet(carol);
        assertEq(gov.memberSeat(carol), seat);
        assertFalse(gov.rotationConsent(seat, carol));
    }

    function testCollectiveReplacementCannotResetMemberEpoch() public {
        _qualify(carol);
        uint256 seat = gov.memberSeat(alice);
        uint64 epoch = members.membershipEpoch(seat);
        uint256 count = members.seatCount();
        vm.prank(carol); gov.consentRotation(seat);
        vm.prank(founderVoter); vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
        gov.propose(T.Action.RevokeAndReplace, abi.encode(seat, carol), bytes32("replacement"));
        assertEq(members.membershipEpoch(seat), epoch);
        assertEq(members.seatCount(), count);
        assertTrue(gov.isEligibleMember(alice));
        assertTrue(gov.isEligibleMember(founderVoter));
    }

    function testExternalLibraryCallerCannotUseItsOwnConsentToRotateRealMembers() public {
        _qualify(carol);
        UntrustedGovernanceExecutor other = new UntrustedGovernanceExecutor();
        uint256 seat = gov.memberSeat(alice);
        vm.expectRevert(GovernanceExecutionLib.InvalidDecision.selector);
        other.attemptRotation(members, seat, carol);
        assertEq(gov.memberSeat(carol), 0);
        assertTrue(gov.isEligibleMember(alice));
        assertFalse(gov.rotationConsent(seat, carol));
    }

    function testToleranceViewCapsLiveDebtAndIgnoresFoundingPosition() public {
        assertEq(members.toleranceUsed(founderVoter), 0);
        assertEq(members.toleranceUsed(alice), 0);
        source.withdraw(alice, 600e8);
        _advance(6 days);
        assertEq(members.toleranceUsed(alice), 6 days);
        _advance(8 days);
        assertEq(members.toleranceUsed(alice), 7 days);
        assertEq(members.toleranceUsed(founderVoter), 0);
    }

    function testFinancialPauseAndTwentyOneDaysDoNotConsumeBudget() public {
        registry.setNoSources(true);
        members.syncFinancialAvailability();
        source.withdraw(alice, 600e8);
        _advance(40 days);
        vm.prank(alice); members.confirmActivity();
        assertTrue(gov.isEligibleMember(alice));
        assertEq(members.toleranceUsed(alice), 0);
        registry.setNoSources(false);
        members.syncFinancialAvailability();
        _advance(21 days);
        assertTrue(gov.isEligibleMember(alice));
        assertEq(members.toleranceUsed(alice), 0);
        _advance(7 days);
        assertFalse(gov.isEligibleMember(alice));
        assertEq(members.toleranceUsed(alice), 7 days);
        assertTrue(gov.isEligibleMember(founderVoter));
    }

    function testFinancialPauseCannotReviveAcquiredExclusion() public {
        source.withdraw(alice, 600e8);
        _advance(8 days);
        assertFalse(gov.isEligibleMember(alice));
        registry.setNoSources(true);
        members.syncFinancialAvailability();
        assertFalse(gov.isEligibleMember(alice));
    }

    function testBootstrapAndSourcePermissionsPermanentlyClosed() public {
        vm.expectRevert();
        gov.registerBootstrapVault(
            address(source), address(source), address(0), bytes32("x"), 0, bytes32("UNISWAP_V3"), 1
        );
        PositionSourceMock other = new PositionSourceMock(journal);
        vm.expectRevert();
        journal.addSource(address(other), bytes32(0));
        vm.expectRevert();
        journal.recordExposure(alice, 1, 500e8, false);
    }

    function testFuzzSevenDaysZeroPosition(uint32 elapsed) public {
        elapsed = uint32(bound(elapsed, 0, 30 days));
        source.withdraw(alice, 600e8);
        _advance(elapsed);
        assertEq(gov.isEligibleMember(alice), elapsed < 7 days);
    }

    function testRegistryHistoryProtectsClosureAndReopeningWithoutKeeper() public {
        source.withdraw(alice, 600e8);
        registry.setNoSources(true);
        _advance(40 days);
        vm.prank(alice); members.confirmActivity();
        registry.setNoSources(false);
        _advance(20 days);
        assertTrue(gov.isEligibleMember(alice));
        members.observe(alice);
        assertTrue(gov.isEligibleMember(alice));
        _advance(8 days);
        assertFalse(gov.isEligibleMember(alice));
    }

    function testObjectiveAdmissionClearsApplicationAndPreventsDuplicate() public {
        _qualify(carol);vm.prank(carol);uint256 app=members.submitApplication(bytes32("first"));
        members.queueAdmission(app);members.processAdmissions(32);
        assertEq(members.activeApplication(carol),0);
        vm.prank(carol);vm.expectRevert();members.submitApplication(bytes32("duplicate"));
    }
}

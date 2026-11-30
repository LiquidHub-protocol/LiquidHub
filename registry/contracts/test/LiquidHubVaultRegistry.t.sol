// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import "../src/LiquidHubVaultRegistry.sol";

contract RegistryMockToken {}

contract RegistryMockPool {
    address public token0;
    address public token1;

    constructor(address token0_, address token1_) {
        token0 = token0_;
        token1 = token1_;
    }

    function setTokens(address token0_, address token1_) external {
        token0 = token0_;
        token1 = token1_;
    }
}

contract RegistryMockManager {
    address public vault;
    address public pool;
    address public token0;
    address public token1;

    constructor(address pool_, address token0_, address token1_) {
        pool = pool_;
        token0 = token0_;
        token1 = token1_;
    }

    function setVault(address vault_) external {
        vault = vault_;
    }
}

contract RegistryMockVault {
    address public rangeManager;
    address public token0;
    address public token1;
    uint256 public totalShares;

    constructor(address rangeManager_, address token0_, address token1_) {
        rangeManager = rangeManager_;
        token0 = token0_;
        token1 = token1_;
    }

    function setRangeManager(address rangeManager_) external {
        rangeManager = rangeManager_;
    }

    function setTotalShares(uint256 totalShares_) external {
        totalShares = totalShares_;
    }

    function getCurrentPortfolioValue() external pure returns (uint256) {
        return 1_000_000e8;
    }
}

contract LiquidHubVaultRegistryTest is Test {
    event VaultRegistered(
        address indexed vault,
        uint256 indexed index,
        address indexed rangeManager,
        address dexPool,
        address token0,
        address token1,
        bytes32 protocolId,
        bytes32 strategyId,
        uint32 interfaceVersion
    );
    event VaultMetadataUpdated(address indexed vault, bytes32 protocolId, bytes32 strategyId, uint32 interfaceVersion);
    event VaultStatusChanged(address indexed vault, bool active);

    address private constant OWNER = address(0xA11CE);
    address private constant NEXT_OWNER = address(0xB0B);
    bytes32 private constant PROTOCOL_UNISWAP_V3 = bytes32("UNISWAP_V3");
    bytes32 private constant STRATEGY_EXPOSED = bytes32("EXPOSED");
    bytes32 private constant STRATEGY_DELTA_NEUTRAL = bytes32("DELTA_NEUTRAL");
    bytes32 private constant STRATEGY_STABLE = bytes32("STABLE");

    LiquidHubVaultRegistry private registry;

    function setUp() external {
        registry = new LiquidHubVaultRegistry(OWNER);
    }

    function testConstructorPinsOwnerAndChain() external view {
        assertEq(registry.owner(), OWNER);
        assertEq(registry.pendingOwner(), address(0));
        assertEq(registry.deploymentChainId(), block.chainid);
        assertEq(registry.REGISTRY_VERSION(), 2);
    }

    function testRegisterVaultStoresValidatedBindings() external {
        (RegistryMockVault vault, RegistryMockManager manager, RegistryMockPool pool, address token0, address token1) =
            _deployVault();
        vault.setTotalShares(42e18);
        vm.roll(1234);

        vm.expectEmit(true, true, true, true, address(registry));
        emit VaultRegistered(
            address(vault), 0, address(manager), address(pool), token0, token1, PROTOCOL_UNISWAP_V3, STRATEGY_EXPOSED, 1
        );
        _register(vault, STRATEGY_EXPOSED);

        LiquidHubVaultRegistry.VaultRecord memory record = registry.getVault(address(vault));
        assertEq(record.vault, address(vault));
        assertEq(record.rangeManager, address(manager));
        assertEq(record.dexPool, address(pool));
        assertEq(record.token0, token0);
        assertEq(record.token1, token1);
        assertEq(record.protocolId, PROTOCOL_UNISWAP_V3);
        assertEq(record.strategyId, STRATEGY_EXPOSED);
        assertEq(record.interfaceVersion, 1);
        assertEq(record.registeredAtBlock, 1234);
        assertEq(record.updatedAtBlock, 1234);
        assertTrue(record.active);
        assertTrue(registry.isRegistered(address(vault)));
        assertEq(registry.vaultCount(), 1);
        assertEq(registry.activeVaultCount(), 1);
        assertEq(registry.vaultAt(0), address(vault));
    }

    function testOnlyOwnerCanRegister() external {
        (RegistryMockVault vault,,,,) = _deployVault();
        vm.expectRevert("Ownable: caller is not the owner");
        registry.registerVault(address(vault), PROTOCOL_UNISWAP_V3, STRATEGY_EXPOSED, 1);
    }

    function testRejectsDuplicateVault() external {
        (RegistryMockVault vault,,,,) = _deployVault();
        _register(vault, STRATEGY_EXPOSED);

        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(LiquidHubVaultRegistry.VaultAlreadyRegistered.selector, address(vault)));
        registry.registerVault(address(vault), PROTOCOL_UNISWAP_V3, STRATEGY_EXPOSED, 1);
    }

    function testRejectsNonContractAndIncompleteVault() external {
        vm.startPrank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(LiquidHubVaultRegistry.InvalidContract.selector, address(0x1234)));
        registry.registerVault(address(0x1234), PROTOCOL_UNISWAP_V3, STRATEGY_EXPOSED, 1);

        RegistryMockToken incomplete = new RegistryMockToken();
        vm.expectRevert(
            abi.encodeWithSelector(
                LiquidHubVaultRegistry.VaultInterfaceReadFailed.selector,
                address(incomplete),
                ILiquidHubVaultRegistryTarget.rangeManager.selector
            )
        );
        registry.registerVault(address(incomplete), PROTOCOL_UNISWAP_V3, STRATEGY_EXPOSED, 1);
        vm.stopPrank();
    }

    function testRejectsManagerOrPoolTokenMismatch() external {
        RegistryMockToken token0 = new RegistryMockToken();
        RegistryMockToken token1 = new RegistryMockToken();
        RegistryMockToken wrongToken = new RegistryMockToken();
        RegistryMockPool pool = new RegistryMockPool(address(token0), address(token1));
        RegistryMockManager manager = new RegistryMockManager(address(pool), address(token0), address(wrongToken));
        RegistryMockVault vault = new RegistryMockVault(address(manager), address(token0), address(token1));
        manager.setVault(address(vault));

        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(LiquidHubVaultRegistry.VaultBindingMismatch.selector, address(vault)));
        registry.registerVault(address(vault), PROTOCOL_UNISWAP_V3, STRATEGY_EXPOSED, 1);

        manager = new RegistryMockManager(address(pool), address(token0), address(token1));
        vault = new RegistryMockVault(address(manager), address(token0), address(wrongToken));
        manager.setVault(address(vault));
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(LiquidHubVaultRegistry.VaultBindingMismatch.selector, address(vault)));
        registry.registerVault(address(vault), PROTOCOL_UNISWAP_V3, STRATEGY_EXPOSED, 1);

        manager = new RegistryMockManager(address(pool), address(token0), address(token1));
        vault = new RegistryMockVault(address(manager), address(token0), address(token1));
        manager.setVault(address(0xCAFE));
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(LiquidHubVaultRegistry.VaultBindingMismatch.selector, address(vault)));
        registry.registerVault(address(vault), PROTOCOL_UNISWAP_V3, STRATEGY_EXPOSED, 1);
    }

    function testRejectsInvalidMetadata() external {
        (RegistryMockVault vault,,,,) = _deployVault();
        vm.startPrank(OWNER);
        vm.expectRevert(LiquidHubVaultRegistry.InvalidMetadata.selector);
        registry.registerVault(address(vault), bytes32(0), STRATEGY_EXPOSED, 1);

        vm.expectRevert(LiquidHubVaultRegistry.InvalidMetadata.selector);
        registry.registerVault(address(vault), PROTOCOL_UNISWAP_V3, bytes32(0), 1);

        vm.expectRevert(LiquidHubVaultRegistry.InvalidInterfaceVersion.selector);
        registry.registerVault(address(vault), PROTOCOL_UNISWAP_V3, STRATEGY_EXPOSED, 0);
        vm.stopPrank();
    }

    function testDeactivateAndReactivateVault() external {
        (RegistryMockVault vault,,,,) = _deployVault();
        _register(vault, STRATEGY_DELTA_NEUTRAL);

        vm.expectEmit(true, false, false, true, address(registry));
        emit VaultStatusChanged(address(vault), false);
        vm.prank(OWNER);
        registry.setVaultActive(address(vault), false);
        assertFalse(registry.getVault(address(vault)).active);
        assertEq(registry.activeVaultCount(), 0);

        vm.expectEmit(true, false, false, true, address(registry));
        emit VaultStatusChanged(address(vault), true);
        vm.prank(OWNER);
        registry.setVaultActive(address(vault), true);
        assertTrue(registry.getVault(address(vault)).active);
        assertEq(registry.activeVaultCount(), 1);

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(LiquidHubVaultRegistry.VaultStatusUnchanged.selector, address(vault), true)
        );
        registry.setVaultActive(address(vault), true);
    }

    function testReactivationRejectsChangedBindings() external {
        (RegistryMockVault vault,,,,) = _deployVault();
        _register(vault, STRATEGY_EXPOSED);
        vm.prank(OWNER);
        registry.setVaultActive(address(vault), false);

        (, RegistryMockManager replacementManager,,,) = _deployVault();
        vault.setRangeManager(address(replacementManager));

        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(LiquidHubVaultRegistry.VaultBindingMismatch.selector, address(vault)));
        registry.setVaultActive(address(vault), true);
    }

    function testUpdateMetadata() external {
        (RegistryMockVault vault,,,,) = _deployVault();
        _register(vault, STRATEGY_EXPOSED);
        bytes32 aerodrome = bytes32("AERODROME");
        vm.roll(9876);

        vm.expectEmit(true, false, false, true, address(registry));
        emit VaultMetadataUpdated(address(vault), aerodrome, STRATEGY_STABLE, 2);
        vm.prank(OWNER);
        registry.updateVaultMetadata(address(vault), aerodrome, STRATEGY_STABLE, 2);

        LiquidHubVaultRegistry.VaultRecord memory record = registry.getVault(address(vault));
        assertEq(record.protocolId, aerodrome);
        assertEq(record.strategyId, STRATEGY_STABLE);
        assertEq(record.interfaceVersion, 2);
        assertEq(record.updatedAtBlock, 9876);
    }

    function testStablePaginationIncludesStatusWithoutUnboundedGetter() external {
        RegistryMockVault[] memory vaults = new RegistryMockVault[](3);
        for (uint256 i; i < vaults.length; ++i) {
            (RegistryMockVault vault,,,,) = _deployVault();
            vaults[i] = vault;
            _register(vault, i == 2 ? STRATEGY_STABLE : STRATEGY_EXPOSED);
        }
        vm.prank(OWNER);
        registry.setVaultActive(address(vaults[1]), false);

        LiquidHubVaultRegistry.VaultRecord[] memory firstPage = registry.getVaults(0, 2);
        assertEq(firstPage.length, 2);
        assertEq(firstPage[0].vault, address(vaults[0]));
        assertEq(firstPage[1].vault, address(vaults[1]));
        assertFalse(firstPage[1].active);

        LiquidHubVaultRegistry.VaultRecord[] memory secondPage = registry.getVaults(2, 2);
        assertEq(secondPage.length, 1);
        assertEq(secondPage[0].vault, address(vaults[2]));
        assertEq(registry.getVaults(3, 10).length, 0);
        assertEq(registry.getVaults(0, 0).length, 0);

        vm.expectRevert(
            abi.encodeWithSelector(LiquidHubVaultRegistry.PageSizeTooLarge.selector, 101, registry.MAX_PAGE_SIZE())
        );
        registry.getVaults(0, 101);
    }

    function testOwnershipIsTwoStepAndCannotBeRenounced() external {
        vm.prank(OWNER);
        registry.transferOwnership(NEXT_OWNER);
        assertEq(registry.owner(), OWNER);
        assertEq(registry.pendingOwner(), NEXT_OWNER);

        vm.prank(NEXT_OWNER);
        registry.acceptOwnership();
        assertEq(registry.owner(), NEXT_OWNER);
        assertEq(registry.pendingOwner(), address(0));

        vm.prank(NEXT_OWNER);
        vm.expectRevert(LiquidHubVaultRegistry.OwnershipRenunciationDisabled.selector);
        registry.renounceOwnership();

        vm.prank(NEXT_OWNER);
        vm.expectRevert(LiquidHubVaultRegistry.ZeroAddress.selector);
        registry.transferOwnership(address(0));
    }

    function testUnknownVaultReadsRevert() external {
        vm.expectRevert(abi.encodeWithSelector(LiquidHubVaultRegistry.VaultNotRegistered.selector, address(0xCAFE)));
        registry.getVault(address(0xCAFE));

        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(LiquidHubVaultRegistry.VaultNotRegistered.selector, address(0xCAFE)));
        registry.updateVaultMetadata(address(0xCAFE), PROTOCOL_UNISWAP_V3, STRATEGY_EXPOSED, 1);
    }

    function testDuplicateIdentitySurvivesHidingAndIgnoresTokenOrder() external {
        (RegistryMockVault first,,, address token0, address token1) = _deployVault();
        _register(first, STRATEGY_EXPOSED);
        bytes32 identity=keccak256(abi.encode(block.chainid,PROTOCOL_UNISWAP_V3,STRATEGY_EXPOSED,
            token0<token1?token0:token1,token0<token1?token1:token0));
        assertEq(address(uint160(uint256(vm.load(address(registry),registry.poolIdentitySlot(identity))))),address(first));
        vm.prank(OWNER); registry.setVaultActive(address(first), false);
        RegistryMockPool dex = new RegistryMockPool(token1, token0);
        RegistryMockManager manager = new RegistryMockManager(address(dex), token1, token0);
        RegistryMockVault second = new RegistryMockVault(address(manager), token1, token0);
        manager.setVault(address(second));
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(LiquidHubVaultRegistry.DuplicatePool.selector, address(first)));
        registry.registerVault(address(second), PROTOCOL_UNISWAP_V3, STRATEGY_EXPOSED, 1);
        _register(second, bytes32("STABLE"));
    }

    function _register(RegistryMockVault vault, bytes32 strategyId) private {
        vm.prank(OWNER);
        registry.registerVault(address(vault), PROTOCOL_UNISWAP_V3, strategyId, 1);
    }

    function _deployVault()
        private
        returns (
            RegistryMockVault vault,
            RegistryMockManager manager,
            RegistryMockPool pool,
            address token0,
            address token1
        )
    {
        token0 = address(new RegistryMockToken());
        token1 = address(new RegistryMockToken());
        pool = new RegistryMockPool(token0, token1);
        manager = new RegistryMockManager(address(pool), token0, token1);
        vault = new RegistryMockVault(address(manager), token0, token1);
        manager.setVault(address(vault));
    }
}

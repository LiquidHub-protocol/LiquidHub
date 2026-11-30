// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import "../contracts/src/AaveHedgeManager.sol";
import "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import "v3-periphery/contracts/interfaces/ISwapRouter.sol";

contract IdleToken is ERC20 {
    uint8 private immutable _dec;

    constructor(string memory n, string memory s, uint8 d) ERC20(n, s) {
        _dec = d;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amt) external {
        _mint(to, amt);
    }

    function burn(address from, uint256 amt) external {
        _burn(from, amt);
    }
}

interface IFlashReceiver {
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata params)
        external
        returns (bool);
}

contract IdleAavePool {
    IdleToken public immutable usdc;
    IdleToken public immutable weth;
    IdleToken public immutable debtWeth;
    uint256 public collateralBase;
    uint256 public premium;

    constructor(IdleToken _usdc, IdleToken _weth, IdleToken _debtWeth) {
        usdc = _usdc;
        weth = _weth;
        debtWeth = _debtWeth;
    }

    function setCollateralBase(uint256 value) external {
        collateralBase = value;
    }

    function setPremium(uint256 value) external {
        premium = value;
    }

    function balanceOf(address) external view returns (uint256) {
        return collateralBase / 100;
    }

    function supply(address asset, uint256 amount, address, uint16) external {
        IdleToken(asset).transferFrom(msg.sender, address(this), amount);
        collateralBase += amount * 100; // USDC 6 dec -> AAVE base 8 dec.
    }

    function borrow(address asset, uint256 amount, uint256, uint16, address onBehalfOf) external {
        debtWeth.mint(onBehalfOf, amount);
        IdleToken(asset).transfer(onBehalfOf, amount);
    }

    function repay(address asset, uint256 amount, uint256, address onBehalfOf) external returns (uint256) {
        require(amount != 0, "repay zero");
        uint256 debt = debtWeth.balanceOf(onBehalfOf);
        uint256 repaid = amount > debt ? debt : amount;
        if (repaid > 0) {
            IdleToken(asset).transferFrom(msg.sender, address(this), repaid);
            debtWeth.burn(onBehalfOf, repaid);
        }
        return repaid;
    }

    function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
        uint256 stableAvailable = collateralBase / 100;
        uint256 stableAmount = amount == type(uint256).max ? stableAvailable : amount;
        require(stableAmount <= stableAvailable, "insufficient collateral");
        collateralBase -= stableAmount * 100;
        IdleToken(asset).transfer(to, stableAmount);
        return stableAmount;
    }

    function getUserAccountData(address) external view returns (uint256, uint256, uint256, uint256, uint256, uint256) {
        return (collateralBase, debtWeth.totalSupply() * 2000, 0, 8500, 8000, 2e18);
    }

    function flashLoanSimple(address receiver, address asset, uint256 amount, bytes calldata params, uint16) external {
        IdleToken(asset).transfer(receiver, amount);
        require(IFlashReceiver(receiver).executeOperation(asset, amount, premium, receiver, params), "callback failed");
        IdleToken(asset).transferFrom(receiver, address(this), amount + premium);
    }

    function FLASHLOAN_PREMIUM_TOTAL() external pure returns (uint128) {
        return 5;
    }
}

contract IdleSwapRouter {
    uint256 public outputBps = 10_000;
    uint256 public spendBps = 10_000;
    uint256 public lastAmountInMaximum;
    uint256 public lastAmountOut;
    uint256 public maxExactOutput = type(uint256).max;

    function setMaxExactOutput(uint256 amount) external {
        maxExactOutput = amount;
    }

    function setOutputBps(uint256 bps) external {
        outputBps = bps;
    }

    function setSpendBps(uint256 bps) external {
        spendBps = bps;
    }

    function exactOutputSingle(ISwapRouter.ExactOutputSingleParams calldata params)
        external
        returns (uint256 amountIn)
    {
        require(params.amountOut <= maxExactOutput, "insufficient DEX depth");
        lastAmountInMaximum = params.amountInMaximum;
        lastAmountOut = params.amountOut;
        amountIn = params.amountInMaximum * spendBps / 10_000;
        IdleToken(params.tokenIn).transferFrom(msg.sender, address(this), amountIn);
        IdleToken(params.tokenOut).mint(params.recipient, (params.amountOut * outputBps) / 10_000);
    }
}

contract IdleOracle {
    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 2000e8, block.timestamp, block.timestamp, 1);
    }
}

contract AaveHedgeIdleSettlementTest is Test {
    IdleToken weth;
    IdleToken usdc;
    IdleToken debtWeth;
    IdleAavePool aave;
    IdleSwapRouter router;
    IdleOracle oracle;
    AaveHedgeManager manager;

    address recipient = address(0xBEEF);

    function setUp() public {
        weth = new IdleToken("Wrapped Token0", "WT0", 18);
        usdc = new IdleToken("Stable Token1", "ST1", 6);
        debtWeth = new IdleToken("Variable Debt Token0", "VDT0", 18);
        aave = new IdleAavePool(usdc, weth, debtWeth);
        router = new IdleSwapRouter();
        oracle = new IdleOracle();

        manager = new AaveHedgeManager(
            address(this),
            address(this),
            address(aave),
            address(usdc),
            address(weth),
            address(aave),
            address(debtWeth),
            address(router),
            500
        );

        address[4] memory addrs = [address(this), address(0), address(this), address(this)];
        uint16[4] memory params = [uint16(300), uint16(100), uint16(15000), uint16(8500)];
        manager.setAdjustHedgeConfig(addrs, params);
    }

    function refreshPriceCache() external {}

    function priceCache() external view returns (uint128, uint128, uint160, int24, uint64, bool) {
        return (uint128(2000e8), uint128(1e8), uint160(1 << 96), 0, uint64(block.timestamp), true);
    }

    function testPartialFlashSettlementDistributesIdleProRataWithoutSubsidy() public {
        uint256 idleWeth = 1e18;
        uint256 idleUsdc = 200e6;
        uint256 wethReceived = 0.05e18;
        uint256 totalDebt = 1e18;
        uint256 proportion = 0.1e18; // 10%

        weth.mint(address(manager), idleWeth);
        usdc.mint(address(manager), idleUsdc);
        weth.mint(address(this), wethReceived);
        weth.transfer(address(manager), wethReceived);

        debtWeth.mint(address(manager), totalDebt);
        aave.setCollateralBase(1000e8);
        usdc.mint(address(aave), 1000e6);
        weth.mint(address(aave), 1e18);

        manager.settleProportional(wethReceived, proportion, false, recipient);

        // The withdrawing account's idle share first funds its proportional debt. The LP burn
        // contribution is the only token0 remainder; the other users' reserve stays untouched.
        assertEq(weth.balanceOf(recipient), wethReceived, "recipient pays its own proportional debt");
        assertEq(
            usdc.balanceOf(recipient),
            100e6 + (idleUsdc / 10),
            "recipient gets proportional Aave collateral and idle USDC"
        );
        assertEq(weth.balanceOf(address(manager)), idleWeth - (idleWeth / 10), "remaining idle WETH preserved");
        assertEq(usdc.balanceOf(address(manager)), idleUsdc - (idleUsdc / 10), "remaining idle USDC preserved");
        assertEq(debtWeth.balanceOf(address(manager)), totalDebt - (totalDebt / 10), "debt repaid pro-rata");
    }

    function testPartialExactOutputCannotConsumeProtectedIdleWeth() public {
        uint256 idleWeth = 0.2e18;
        uint256 wethReceived = 0.05e18;
        uint256 totalDebt = 1e18;

        weth.mint(address(manager), idleWeth);
        usdc.mint(address(manager), 200e6);
        weth.mint(address(this), wethReceived);
        weth.transfer(address(manager), wethReceived);
        debtWeth.mint(address(manager), totalDebt);
        aave.setCollateralBase(1000e8);
        usdc.mint(address(aave), 1000e6);
        weth.mint(address(aave), 1e18);
        router.setOutputBps(5_000);

        vm.expectRevert(abi.encodeWithSelector(AaveHedgeManager.HedgeCheck.selector, uint8(59)));
        manager.settleProportional(wethReceived, 0.1e18, false, recipient);

        assertEq(weth.balanceOf(address(manager)), idleWeth + wethReceived, "protected WETH unchanged after revert");
    }

    function testTinyPartialSettlementSkipsZeroRepay() public {
        debtWeth.mint(address(manager), 1);
        aave.setCollateralBase(1000e8);
        usdc.mint(address(aave), 1000e6);

        manager.settleProportional(0, 1, false, recipient);

        assertEq(debtWeth.balanceOf(address(manager)), 1, "rounded zero share leaves debt for remaining users");
    }

    function testAaveOpeningPauseDoesNotBlockSettlement() public {
        uint256 debtAmount = 1e18;
        debtWeth.mint(address(manager), debtAmount);
        weth.mint(address(manager), debtAmount);
        aave.setCollateralBase(1000e8);
        usdc.mint(address(aave), 1000e6);
        manager.setPaused(true);

        manager.settleProportional(0, 1e18, true, recipient);

        assertEq(debtWeth.balanceOf(address(manager)), 0, "settlement remains open while openings are paused");
        assertGt(usdc.balanceOf(recipient), 0, "collateral remains withdrawable while openings are paused");
    }

    function testEmergencySettlementRemainsAvailableWhilePausedAndRejectsNonVault() public {
        manager.setPaused(true);

        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(AaveHedgeManager.HedgeCheck.selector, uint8(4)));
        manager.emergencySettleForVault(0, 1e18, true, recipient);

        manager.emergencySettleForVault(0, 1e18, true, recipient);
    }
}

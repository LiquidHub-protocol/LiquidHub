// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;
import "./AutonomousErrors.sol";

import "./AutonomousRevenueLib.sol";


import "openzeppelin-contracts/contracts/access/Ownable2Step.sol";
import "openzeppelin-contracts/contracts/security/ReentrancyGuard.sol";
import "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import "openzeppelin-contracts/contracts/utils/math/Math.sol";
import "chainlink-brownie-contracts/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";

interface IWrappedFeeNative { function deposit() external payable; }
interface IFeeConversionRouter {
    struct ExactInputSingleParams {
        address tokenIn; address tokenOut; uint24 fee; address recipient;
        uint256 deadline; uint256 amountIn; uint256 amountOutMinimum; uint160 sqrtPriceLimitX96;
    }
    function factory() external view returns (address);
    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256);
}
interface IFeeConversionFactory { function getPool(address, address, uint24) external view returns (address); }



/// @notice Dedicated treasury for frontend Velora swap commissions.
/// @dev It intentionally contains no pool bounty logic. Its only permissionless

contract SwapTreasury is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    error ConversionBountyCooldownZero();
    error ConversionBountyMinRatioZero();


    /// @dev Canonical native-token placeholder used by the Velora API.
    address public constant NATIVE_TOKEN = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    IERC20 public immutable usdc;
    uint8 public immutable usdcDecimals;
    address public immutable veloraRouter;


    AutonomousRevenueLib.State private _revenue;
    uint16 public constant BOUNTY_RESERVE_BPS = 500;
    bool public configurationSealed;
    mapping(address => bool) public assetSealed;

    address public company;
    uint64 public nextDistributionPauseAt;
    event ConfigurationSealed();
    event AssetSealed(address indexed token);
    bool private _distributionsPaused;
    uint64 public guardianDistributionPauseUntil;
    address public rescueSafe;

    mapping(address => uint256) public conversionMaxInput;
    mapping(address => uint256) public conversionMinUsdc;
    mapping(address => uint64) public conversionCooldown;
    function lastConversionAt(address token) external view returns (uint64) { return _revenue.conversions[address(this)][token].started; }
    event PublicConversionConfigured(address indexed token, uint256 maxInput, uint256 minUsdc, uint64 cooldown);
    address public conversionWrappedNative;
    mapping(address => address) public conversionRouters;
    mapping(address => uint24) public conversionPoolFees;
    event PublicConversionRouteConfigured(address indexed token, address router, uint24 fee);

    mapping(address => AggregatorV3Interface) public swapFeeds;
    mapping(address => uint32) public swapFeedMaxAges;
    mapping(address => uint16) public swapSlippageBps;






    bool public conversionBountyEnabled;
    uint256 public conversionBountyAmount;
    uint256 public conversionBountyDailyCap;
    uint64 private conversionRewardDay;
    uint256 private conversionRewardSpent;
    uint64[4] private conversionRewardTimes;
    uint256[4] private conversionRewardAmounts;
    uint8 private conversionRewardIndex;
    event ConversionBountySkipped(address indexed keeper, string reason);
    uint64 public conversionBountyCooldown;
    uint64 public lastConversionBountyAt;
    uint16 public conversionBountyMinRatio;

    event AdminWithdrawal(uint256 amount, address indexed to);
    event DistributionsPauseUpdated(bool paused, address indexed caller);
    event RescueSafeUpdated(address indexed oldSafe, address indexed newSafe);

    event SwapFeedConfigured(address indexed token, address feed, uint16 swapSlippageBps, uint32 maxAge);
    event SwappedToUSDC(address indexed tokenIn, uint256 amountIn, uint256 usdcOut);


    event ConversionBountyConfigured(bool enabled, uint256 amount);
    event ConversionBountyCooldownConfigured(uint64 cooldown, uint16 minRatio);
    event ConversionBountyPaid(address indexed keeper, uint256 amount);

    event TokenRescued(address indexed token, address indexed to, uint256 amount);
    event ETHRescued(address indexed to, uint256 amount);

    constructor(address _usdc, address _veloraRouter, uint256 _initialBountyDailyCap) {
        require(_usdc != address(0) && _veloraRouter.code.length > 0, AutonomousCheck(0x4c9bb549));
        usdc = IERC20(_usdc);
        usdcDecimals = IERC20Metadata(_usdc).decimals();
        require(usdcDecimals <= 18, AutonomousCheck(0x8a0ba966));
        require(_initialBountyDailyCap >= (10 ** usdcDecimals) / 2 && _initialBountyDailyCap <= 8 * (10 ** usdcDecimals), AutonomousCheck(0xdc524c4e));
        veloraRouter = _veloraRouter;

        conversionBountyDailyCap = _initialBountyDailyCap;
        rescueSafe = msg.sender;
        company = msg.sender;
    }

    receive() external payable {}
    function transferOwnership(address newOwner) public override onlyOwner {
        require(!configurationSealed, AutonomousCheck(0x9a247fa1)); super.transferOwnership(newOwner);
    }
    /// @notice Fresh-source/asset installation belongs to the company after global sealing.
    /// @dev Existing assets, actors, economics and settlement routes remain immutable.
    function installer() public view returns(address){return configurationSealed?company:owner();}
    modifier onlyInstaller(){require(msg.sender==installer(),AutonomousCheck(0x2027c175));_;}
    function setCompany(address admin) external onlyOwner {
        require(!configurationSealed && admin != address(0), AutonomousCheck(0x2c7e43eb)); company = admin;
    }
    function sealConfiguration() external onlyOwner {
        require(!configurationSealed && pendingOwner() == address(0), AutonomousCheck(0x9a247fa1)); configurationSealed = true;
        emit ConfigurationSealed();
    }
    function sealAsset(address token) external onlyInstaller {
        require(!assetSealed[token] && address(swapFeeds[token]) != address(0), AutonomousCheck(0x4bb6522b));
        if (token != address(usdc)) require(conversionMaxInput[token] > 0 && conversionRouters[token] != address(0), AutonomousCheck(0xadb5731e));
        assetSealed[token] = true; emit AssetSealed(token);
    }
    function syncRevenue() external nonReentrant { _syncUsdc(); }
    function _syncUsdc() private { AutonomousRevenueLib.sync(_revenue, address(usdc), address(usdc)); }
    function bountyReserveUsdc() external view returns (uint256) { return _bountyReserveUsdc(); }
    function sourceBountyReserve(address source) external view returns (uint256) { return _revenue.reserve[source]; }
    function cumulativeUsdcRevenue() external view returns (uint256) { return _revenue.revenue[address(this)]; }
    function fundBounties(uint256 amount) external nonReentrant {
        AutonomousRevenueLib.fund(_revenue, address(usdc), address(this), amount);
    }

    /// @dev Protocol commissions must never become inaccessible through an accidental governance renunciation.
    function renounceOwnership() public pure override {
        revert();
    }

    modifier onlyRescueSafe() {
        require(msg.sender == rescueSafe, AutonomousCheck(0x99b0721c));
        _;
    }

    /// @dev No caller-selected amount, route, recipient or minimum is accepted.
    function setPublicConversion(address token, uint256 maxInput, uint256 minUsdc, uint64 cooldown) external onlyInstaller {
        require(!assetSealed[token], AutonomousCheck(0xd3f8500a));
        require(token != address(usdc) && (token == NATIVE_TOKEN || token.code.length > 0), AutonomousCheck(0x799c831e));
        if (maxInput != 0) {
            require(minUsdc >= 10 ** uint256(usdcDecimals), AutonomousCheck(0xd34f8e6b));
            require(cooldown >= 1 hours && cooldown <= 30 days, AutonomousCheck(0x2af0853b));
        }
        conversionMaxInput[token] = maxInput;
        conversionMinUsdc[token] = minUsdc;
        conversionCooldown[token] = cooldown;
        emit PublicConversionConfigured(token, maxInput, minUsdc, cooldown);
    }

    function previewFeeConversion(address token) public view returns (uint256 amountIn, uint256 minOut, uint64 nextAt) {
        uint256 remaining;
        (remaining, nextAt) = AutonomousRevenueLib.conversionRemaining(_revenue, address(this), token, conversionMaxInput[token], conversionCooldown[token]);
        if (!assetSealed[token] || distributionsPaused() || remaining == 0) return (0, 0, nextAt);
        amountIn = token == NATIVE_TOKEN ? address(this).balance : IERC20(token).balanceOf(address(this));
        if (amountIn > remaining) amountIn = remaining;
        if (amountIn == 0) return (0, 0, nextAt);
        minOut = _oracleMinimumOut(token, amountIn);
        if (minOut == 0 || minOut < conversionMinUsdc[token]) return (0, 0, nextAt);
    }

    function convertFeesToUSDC(address token) external nonReentrant returns (uint256 amountOut) {
        (uint256 amountIn, uint256 minOut,) = previewFeeConversion(token);
        require(amountIn > 0, AutonomousCheck(0xb9913616)); _syncUsdc();
        AutonomousRevenueLib.consumeConversion(_revenue, address(this), token, amountIn, conversionMaxInput[token], conversionCooldown[token]);
        amountOut = _convertFixedRoute(token, amountIn, minOut);
        // Fixed routes send all outputs here. Credit only actual received USDC.
        _syncUsdc();
        _payConversionBounty(msg.sender, amountOut);
    }

    function convertFeeChunk(address token, uint256 amountIn) external nonReentrant returns (uint256 amountOut) {
        (uint256 available,,) = previewFeeConversion(token);
        require(amountIn > 0 && amountIn <= available, AutonomousCheck(0xd6a70ccf));
        uint256 minOut = _oracleMinimumOut(token, amountIn);
        require(minOut >= conversionMinUsdc[token], AutonomousCheck(0xd34f8e6b));
        _syncUsdc(); AutonomousRevenueLib.consumeConversion(_revenue, address(this), token, amountIn, conversionMaxInput[token], conversionCooldown[token]);
        amountOut = _convertFixedRoute(token, amountIn, minOut); _syncUsdc();
        _payConversionBounty(msg.sender, amountOut);
    }
    /// @notice Public execution uses a fixed V3 route, never arbitrary Augustus calldata.
    function setPublicConversionRoute(address token, address router, uint24 fee) external onlyInstaller {
        require(!assetSealed[token], AutonomousCheck(0xd3f8500a));
        require(token != address(usdc) && token.code.length > 0 && router.code.length > 0 && fee > 0, AutonomousCheck(0x2e21a5da));
        address factory = IFeeConversionRouter(router).factory();
        require(IFeeConversionFactory(factory).getPool(token, address(usdc), fee).code.length > 0, AutonomousCheck(0x7462fa0c));
        conversionRouters[token] = router;
        conversionPoolFees[token] = fee;
        emit PublicConversionRouteConfigured(token, router, fee);
    }

    function setNativeConversionRoute(address wrappedNative, address router, uint24 fee) external onlyInstaller {
        require(!assetSealed[NATIVE_TOKEN], AutonomousCheck(0xd3f8500a));
        require(wrappedNative.code.length > 0 && router.code.length > 0 && fee > 0, AutonomousCheck(0xe910ea0e));
        require(IFeeConversionFactory(IFeeConversionRouter(router).factory()).getPool(wrappedNative, address(usdc), fee).code.length > 0, AutonomousCheck(0x7462fa0c));
        conversionWrappedNative = wrappedNative;
        conversionRouters[NATIVE_TOKEN] = router;
        conversionPoolFees[NATIVE_TOKEN] = fee;
        emit PublicConversionRouteConfigured(NATIVE_TOKEN, router, fee);
    }

    function _convertFixedRoute(address tokenIn, uint256 amountIn, uint256 minOut) private returns (uint256 amountOut) {
        address router = conversionRouters[tokenIn];
        require(router != address(0), AutonomousCheck(0xf805cecb));
        address input = tokenIn;
        if (tokenIn == NATIVE_TOKEN) {
            input = conversionWrappedNative;
            require(input != address(0) && IERC20Metadata(input).decimals() == 18, AutonomousCheck(0x18b28bdc));
            uint256 beforeWrapped = IERC20(input).balanceOf(address(this));
            uint256 beforeNative = address(this).balance;
            IWrappedFeeNative(input).deposit{value: amountIn}();
            require(beforeNative - address(this).balance == amountIn
                && IERC20(input).balanceOf(address(this)) - beforeWrapped == amountIn, AutonomousCheck(0x45f80872));
        }
        (, uint160 limit) = AutonomousRevenueLib.bounds(input, address(usdc), amountIn, address(swapFeeds[tokenIn]),
            address(swapFeeds[address(usdc)]), swapFeedMaxAges[tokenIn], swapFeedMaxAges[address(usdc)], swapSlippageBps[tokenIn]);
        amountOut = AutonomousRevenueLib.swap(input, address(usdc), router, conversionPoolFees[tokenIn], amountIn, minOut, limit);
        emit SwappedToUSDC(tokenIn, amountIn, amountOut);
    }

    function distributableUsdc() public view returns (uint256) {
        uint256 balance = usdc.balanceOf(address(this));
        uint256 reserve = _bountyReserveUsdc();
        return balance > reserve ? balance - reserve : 0;
    }

    /// @notice Convert one configured Velora commission token to canonical USDC.

    ///      built for this Treasury as payer and beneficiary. Configuration stays owner-only.
    ///      Exact input spending and the oracle-bounded USDC balance delta are enforced on-chain.






    function adminWithdraw(uint256 amount, address to) external nonReentrant {
        require(msg.sender == company, AutonomousCheck(0x2027c175));
        AutonomousRevenueLib.withdraw(_revenue, address(usdc), to, amount); emit AdminWithdrawal(amount, to);
    }



    function setRescueSafe(address newSafe) external onlyOwner {
        require(!configurationSealed, AutonomousCheck(0x9a247fa1));
        require(newSafe != address(0), AutonomousCheck(0x24d6423c));
        emit RescueSafeUpdated(rescueSafe, newSafe);
        rescueSafe = newSafe;
    }

    /// @dev The fixed rescue Safe manages bounded incident pauses and early resumption.
    function distributionsPaused() public view returns (bool) {
        return _distributionsPaused && block.timestamp < guardianDistributionPauseUntil;
    }



    function setDistributionsPaused(bool value) external onlyRescueSafe { _setDistributionPause(value, 48 hours); }
    function pauseRevenueFor(uint64 duration) external onlyRescueSafe { _setDistributionPause(true, duration); }
    function _setDistributionPause(bool value, uint64 duration) private {
        if (value) {
            require(duration >= 1 hours && duration <= 48 hours, AutonomousCheck(0x2e861dfb));
            require(!distributionsPaused() && block.timestamp >= nextDistributionPauseAt, AutonomousCheck(0xaa8f7a50));
            guardianDistributionPauseUntil = uint64(block.timestamp) + duration;
            nextDistributionPauseAt = guardianDistributionPauseUntil + 24 hours;
        } else {
            require(distributionsPaused(), AutonomousCheck(0xaecd4fd1));
            guardianDistributionPauseUntil = 0; nextDistributionPauseAt = uint64(block.timestamp + 24 hours);
        }
        _distributionsPaused = value; emit DistributionsPauseUpdated(value, msg.sender);
    }

    function rescueToken(address tokenAddr, address to, uint256 amount) external onlyRescueSafe nonReentrant {
        require(!configurationSealed || distributionsPaused(), AutonomousCheck(0x1d45e305));
        require(!assetSealed[tokenAddr] && _revenue.accounted[tokenAddr] == 0, AutonomousCheck(0x3ad6b46e));
        require(to == company && to != address(0), AutonomousCheck(0x160fe00b));
        require(tokenAddr != address(usdc), AutonomousCheck(0xb6c29bb8));
        require(address(swapFeeds[tokenAddr]) == address(0), AutonomousCheck(0xc8f25ab5));
        IERC20(tokenAddr).safeTransfer(to, amount);
        emit TokenRescued(tokenAddr, to, amount);
    }

    function rescueETH(address payable, uint256) external pure { revert AutonomousCheck(0x04d6d5a4); }





    function setSwapFeed(address token, address feed, uint16 slippageBps, uint32 maxAge) external onlyInstaller {
        require(!assetSealed[token] || (feed != address(0) && address(swapFeeds[token]) == feed), AutonomousCheck(0x61ac430d));
        require(token != address(0), AutonomousCheck(0x086efea7));
        if (feed == address(0)) {
            delete swapFeeds[token];
            delete swapFeedMaxAges[token];
            delete swapSlippageBps[token];
            emit SwapFeedConfigured(token, address(0), 0, 0);
            return;
        }
        require(slippageBps >= 10 && slippageBps <= 1000, AutonomousCheck(0x3d18e4c6));
        require(maxAge >= 3600 && maxAge <= 172800, AutonomousCheck(0x47c6ab9a));
        uint8 tokenDecimals = token == NATIVE_TOKEN ? 18 : IERC20Metadata(token).decimals();
        require(tokenDecimals <= 18 && AggregatorV3Interface(feed).decimals() <= 18, AutonomousCheck(0xea6042f8));
        swapFeeds[token] = AggregatorV3Interface(feed);
        swapFeedMaxAges[token] = maxAge;
        swapSlippageBps[token] = slippageBps;
        emit SwapFeedConfigured(token, feed, slippageBps, maxAge);
    }





    function setConversionBounty(bool _enabled, uint256 _amount) external onlyOwner {
        require(!configurationSealed, AutonomousCheck(0x9a247fa1));
        if (_enabled) {
            require(_amount >= (10 ** usdcDecimals) / 10 && _amount <= 2 * (10 ** usdcDecimals) && _amount <= conversionBountyDailyCap, AutonomousCheck(0x5b636e99));
            if (conversionBountyCooldown == 0) revert ConversionBountyCooldownZero();
            if (conversionBountyMinRatio == 0) revert ConversionBountyMinRatioZero();
        }
        conversionBountyEnabled = _enabled;
        conversionBountyAmount = _amount;
        emit ConversionBountyConfigured(_enabled, _amount);
    }

    function setConversionBountyCooldown(uint64 _cooldown, uint16 _minRatio) external onlyOwner {
        require(!configurationSealed, AutonomousCheck(0x9a247fa1));
        require(_cooldown == 0 || (_cooldown >= 6 hours && _cooldown <= 30 days), AutonomousCheck(0x434192e9));
        require(_minRatio >= 100 && _minRatio <= 10000, AutonomousCheck(0x5e8a51e0));
        if (conversionBountyEnabled && conversionBountyAmount > 0 && _cooldown == 0) revert ConversionBountyCooldownZero();
        if (conversionBountyEnabled && conversionBountyAmount > 0 && _minRatio == 0) revert ConversionBountyMinRatioZero();
        conversionBountyCooldown = _cooldown;
        conversionBountyMinRatio = _minRatio;
        emit ConversionBountyCooldownConfigured(_cooldown, _minRatio);
    }



    function _oracleMinimumOut(address tokenIn, uint256 amountIn) internal view returns (uint256 minUsdcOut) {
        AggregatorV3Interface feed = swapFeeds[tokenIn];
        AggregatorV3Interface usdcFeed = swapFeeds[address(usdc)];
        require(address(feed) != address(0) && address(usdcFeed) != address(0), AutonomousCheck(0xb5118791));
        (uint80 roundId, int256 answer,, uint256 updatedAt, uint80 answeredInRound) = feed.latestRoundData();
        (uint80 usdcRoundId, int256 usdcAnswer,, uint256 usdcUpdatedAt, uint80 usdcAnsweredInRound) =
            usdcFeed.latestRoundData();
        require(
            answer > 0 && updatedAt != 0 && answeredInRound >= roundId
                && block.timestamp - updatedAt <= swapFeedMaxAges[tokenIn], AutonomousCheck(0x52745c9d));
        require(
            usdcAnswer > 0 && usdcUpdatedAt != 0 && usdcAnsweredInRound >= usdcRoundId
                && block.timestamp - usdcUpdatedAt <= swapFeedMaxAges[address(usdc)], AutonomousCheck(0x4a4484c5));

        uint8 feedDecimals = feed.decimals();
        uint8 tokenDecimals = tokenIn == NATIVE_TOKEN ? 18 : IERC20Metadata(tokenIn).decimals();
        uint8 usdcFeedDecimals = usdcFeed.decimals();
        require(feedDecimals <= 18 && tokenDecimals <= 18 && usdcFeedDecimals <= 18, AutonomousCheck(0xea6042f8));

        uint256 normalizedUsdcPrice = uint256(usdcAnswer);
        if (usdcFeedDecimals < feedDecimals) normalizedUsdcPrice *= 10 ** (feedDecimals - usdcFeedDecimals);
        else if (usdcFeedDecimals > feedDecimals) normalizedUsdcPrice /= 10 ** (usdcFeedDecimals - feedDecimals);
        require(normalizedUsdcPrice > 0, AutonomousCheck(0xd0847386));

        uint256 usdValue = Math.mulDiv(amountIn, uint256(answer), 10 ** tokenDecimals);
        uint256 out = Math.mulDiv(usdValue, 10 ** usdcDecimals, normalizedUsdcPrice);
        uint16 slippage = swapSlippageBps[tokenIn];
        require(slippage > 0, AutonomousCheck(0x40195876));
        minUsdcOut = out * (10_000 - slippage) / 10_000;
    }



    function _validBountyCap(uint256 cap) internal view returns (bool) {
        return cap > 0 && cap <= 1_000_000 * (10 ** uint256(usdcDecimals));
    }





    function _requireDistributableUsdc(uint256 amount) internal view {
        require(amount > 0 && amount <= distributableUsdc(), AutonomousCheck(0xbac20538));
    }

    function _bountyReserveUsdc() internal view returns (uint256) {
        return AutonomousRevenueLib.protectedBalance(_revenue, address(usdc));
    }



    function _payConversionBounty(address keeper, uint256 convertedAmount) internal {
        try this.performConversionBountyTransfer(keeper, convertedAmount) returns (uint256) {} catch {
            emit ConversionBountySkipped(keeper, "payment");
        }
    }

    function performConversionBountyTransfer(address keeper, uint256 convertedAmount) external returns(uint256 amount) {
        require(msg.sender == address(this));
        amount = conversionBountyAmount;
        if (!configurationSealed || !conversionBountyEnabled || amount == 0
            || conversionBountyCooldown < 6 hours || conversionBountyMinRatio < 100
            || block.timestamp < uint256(lastConversionBountyAt) + conversionBountyCooldown
            || convertedAmount < amount * conversionBountyMinRatio
            || _revenue.reserve[address(this)] < amount) return 0;
        uint64 day = uint64(block.timestamp / 1 days);
        uint256 spent = day == conversionRewardDay ? conversionRewardSpent : 0;
        if (spent + amount > conversionBountyDailyCap) return 0;
        uint256 rolling;
        for (uint256 i; i < 4; ++i) if (conversionRewardTimes[i] != 0 && block.timestamp < uint256(conversionRewardTimes[i]) + 1 days) rolling += conversionRewardAmounts[i];
        if (rolling + amount > conversionBountyDailyCap) return 0;
        conversionRewardDay = day; conversionRewardSpent = spent + amount;
        conversionRewardTimes[conversionRewardIndex] = uint64(block.timestamp);
        conversionRewardAmounts[conversionRewardIndex] = amount;
        conversionRewardIndex = (conversionRewardIndex + 1) % 4;
        lastConversionBountyAt = uint64(block.timestamp);
        AutonomousRevenueLib.spend(_revenue, address(this), amount);
        AutonomousRevenueLib.debit(_revenue, address(usdc), amount);
        usdc.safeTransfer(keeper, amount);
        emit ConversionBountyPaid(keeper, amount);
    }

    function setConversionBountyLimits(uint256 amount, uint256 cap) external {
        require(msg.sender == rescueSafe);
        uint256 u = 10 ** uint256(usdcDecimals);
        require(amount >= u / 10 && amount <= 2 * u && cap >= u / 2 && cap <= 8 * u && amount <= cap);
        conversionBountyAmount = amount; conversionBountyDailyCap = cap;
        // Existing spend and rolling windows survive every Safe change.
    }


}

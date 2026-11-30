#!/usr/bin/env node
'use strict';

const path = require('node:path');
const {
    ACTION,
    SAMPLE_LIQUIDITY,
    alignedRange,
    checkpointEngine,
    dnCapitalAllocationForEquity,
    dnCandidateCapitalAllocation,
    liquidityForValue1,
    makeEngineState,
    positionValue1,
    strategyAmountsAtTick,
} = require('./model');
const { buildDnContext } = require('./replay-history');
const {
    analyzeVariant,
    estimateSingleTickImpactBps,
} = require('./analyze-historical-economics');
const {
    DATA_ROOT,
    atomicWriteJson,
    parseArgs,
    readVerifiedDataset,
    requireString,
    sha256,
} = require('./io');

const BPS = 10_000n;
const RAY = 10n ** 27n;
const YEAR_SECONDS = 31_536_000n;

function ceilDiv(numerator, denominator) {
    if (denominator <= 0n) throw new Error('Dynamic DN replay division by zero');
    return numerator === 0n ? 0n : ((numerator - 1n) / denominator) + 1n;
}

function healthFactorBps(collateralBase, debtBase, liquidationThresholdBps) {
    if (debtBase === 0n) return Number.MAX_SAFE_INTEGER;
    return Number((collateralBase * BigInt(liquidationThresholdBps)) / debtBase);
}

function debtBaseAtPrice(effectiveShortToken0, observation, token0Decimals) {
    return (effectiveShortToken0 * BigInt(observation.price0)) / (10n ** BigInt(token0Decimals));
}

function makePosition(range, tick, value1 = null) {
    const liquidity = value1 === null
        ? SAMPLE_LIQUIDITY
        : liquidityForValue1(range.lower, range.upper, tick, value1);
    return { lower: range.lower, upper: range.upper, liquidity };
}

function referenceInitialPositionValue1(config, observation, liquidityShareBps = 0) {
    const reference = alignedRange(
        observation.spotTick,
        config.fallbackRangeDownTicks,
        config.fallbackRangeUpTicks,
        config.tickSpacing,
    );
    if (liquidityShareBps === 0) {
        return positionValue1(makePosition(reference, observation.spotTick), observation.spotTick);
    }
    if (!Number.isInteger(liquidityShareBps) || liquidityShareBps < 0 || liquidityShareBps > 5000) {
        throw new Error('liquidityShareBps must be between 0 and 5000');
    }
    const externalLiquidity = BigInt(observation.activeLiquidity || 0);
    if (externalLiquidity <= 0n) throw new Error('Cannot scale initial capital without active pool liquidity');
    const liquidity = (externalLiquidity * BigInt(liquidityShareBps)) / 10_000n;
    if (liquidity <= 0n) throw new Error('Scaled initial liquidity is zero');
    return positionValue1({ ...reference, liquidity }, observation.spotTick);
}

function makeDynamicDnState(source) {
    if (!source) throw new Error('Dynamic DN replay requires a declared DN context');
    for (const key of [
        'liquidationThresholdBps', 'reserveHfTargetBps', 'maximumLtvBps',
        'swapSlippageBps', 'swapExecutionFeeBps', 'flashLoanPremiumBps',
    ]) {
        if (!Number.isInteger(source[key]) || source[key] <= 0) {
            throw new Error(`Dynamic DN replay requires a positive integer ${key}`);
        }
    }
    if (source.maximumLtvBps >= source.liquidationThresholdBps) {
        throw new Error('Dynamic DN replay maximumLtvBps must stay below liquidationThresholdBps');
    }
    if (source.hfRepairTriggerBps >= source.reserveHfTargetBps) {
        throw new Error('Dynamic DN replay repair trigger must stay below its target');
    }
    if (
        !Number.isInteger(source.operationalHfBufferBps) || source.operationalHfBufferBps < 0
        || source.reserveHfTargetBps + source.operationalHfBufferBps > 30_000
    ) throw new Error('Dynamic DN replay requires a valid operationalHfBufferBps');
    return {
        collateralBase: BigInt(source.collateralBase),
        idleStableBase: BigInt(source.idleStableBase || 0),
        effectiveShortToken0: BigInt(source.effectiveShortToken0),
        lastAdjustmentAt: Number(source.lastAdjustmentAt),
        lastAccrualAt: null,
        initializedForPosition: false,
        cumulativeBorrowInterestBase: 0n,
        cumulativeHedgeSwapCostBase: 0n,
        cumulativeFlashLoanPremiumBase: 0n,
    };
}

function cloneDynamicDnState(state) {
    return { ...state };
}

function accrueDynamicDnDebt(state, source, observation) {
    if (!state.initializedForPosition) return;
    if (state.lastAccrualAt === null) {
        state.lastAccrualAt = observation.timestamp;
        return;
    }
    const elapsed = BigInt(Math.max(observation.timestamp - state.lastAccrualAt, 0));
    state.lastAccrualAt = observation.timestamp;
    if (elapsed === 0n || state.effectiveShortToken0 === 0n) return;
    const rateRay = BigInt(observation.aaveVariableBorrowRateRay || source.variableBorrowRateRay || 0);
    if (rateRay <= 0n) throw new Error('Dynamic DN replay requires an Aave variable borrow rate');
    const interest = ceilDiv(
        state.effectiveShortToken0 * rateRay * elapsed,
        RAY * YEAR_SECONDS,
    );
    state.effectiveShortToken0 += interest;
    state.cumulativeBorrowInterestBase += debtBaseAtPrice(
        interest,
        observation,
        source.token0Decimals,
    );
}

function dynamicDnSource(source, state, observation, token0Decimals) {
    if (!state.initializedForPosition) return source;
    const debtBase = debtBaseAtPrice(state.effectiveShortToken0, observation, token0Decimals);
    const maximumDebtCapacityBase = (state.collateralBase * BigInt(source.maximumLtvBps)) / BPS;
    const availableBorrowsBase = maximumDebtCapacityBase > debtBase
        ? maximumDebtCapacityBase - debtBase
        : 0n;
    return {
        ...source,
        collateralBase: state.collateralBase.toString(),
        idleStableBase: state.idleStableBase.toString(),
        debtBase: debtBase.toString(),
        healthFactorBps: healthFactorBps(
            state.collateralBase,
            debtBase,
            source.liquidationThresholdBps,
        ),
        availableBorrowsBase: availableBorrowsBase.toString(),
        effectiveShortToken0: state.effectiveShortToken0.toString(),
        lastAdjustmentAt: state.lastAdjustmentAt,
        cumulativeBorrowInterestBase: state.cumulativeBorrowInterestBase.toString(),
        cumulativeHedgeSwapCostBase: state.cumulativeHedgeSwapCostBase.toString(),
        cumulativeFlashLoanPremiumBase: state.cumulativeFlashLoanPremiumBase.toString(),
        operationalHfTargetBps: source.reserveHfTargetBps + source.operationalHfBufferBps,
    };
}

function allocationPosition(range, tick, allocation, observation, source) {
    const value1 = (
        allocation.targetLpBase * (10n ** BigInt(source.token1Decimals))
    ) / BigInt(observation.price1);
    return makePosition(range, tick, value1);
}

function token0BaseAtPriceUp(amount0, observation, token0Decimals) {
    return ceilDiv(
        amount0 * BigInt(observation.price0),
        10n ** BigInt(token0Decimals),
    );
}

function rangeCapitalRepayCost(source, observation, repaidDebtBase) {
    if (repaidDebtBase === 0n) {
        return {
            executable: true,
            repaidDebtBase: 0n,
            flashLoanPremiumBase: 0n,
            hedgeSwapCostBase: 0n,
            totalExecutionLossBase: 0n,
        };
    }
    const flashLoanOwedBase = ceilDiv(
        repaidDebtBase * BigInt(10_000 + source.flashLoanPremiumBps),
        BPS,
    );
    const execution = modeledDnSwapCostBps(source, observation, flashLoanOwedBase, 1);
    if (!execution.executable || execution.totalCostBps >= 10_000) {
        return { executable: false, reason: 'HEDGE_SWAP_SLIPPAGE_GUARD', ...execution };
    }
    const collateralSpentBase = ceilDiv(
        flashLoanOwedBase * BPS,
        BigInt(10_000 - execution.totalCostBps),
    );
    return {
        executable: true,
        repaidDebtBase,
        flashLoanPremiumBase: flashLoanOwedBase - repaidDebtBase,
        hedgeSwapCostBase: collateralSpentBase - flashLoanOwedBase,
        totalExecutionLossBase: collateralSpentBase - repaidDebtBase,
    };
}

function rangeCapitalDebtTransition(
    source,
    observation,
    currentDebtToken0,
    targetDebtToken0,
    currentAmount0,
) {
    if (targetDebtToken0 >= currentDebtToken0) {
        return {
            executable: true,
            borrowedToken0: targetDebtToken0 - currentDebtToken0,
            directRepaidToken0: 0n,
            residualRepaidToken0: 0n,
            repaidDebtBase: 0n,
            flashLoanPremiumBase: 0n,
            hedgeSwapCostBase: 0n,
            totalExecutionLossBase: 0n,
        };
    }

    const totalRepaidToken0 = currentDebtToken0 - targetDebtToken0;
    const directRepaidToken0 = currentAmount0 < totalRepaidToken0
        ? currentAmount0
        : totalRepaidToken0;
    const residualRepaidToken0 = totalRepaidToken0 - directRepaidToken0;
    const residualRepaidBase = token0BaseAtPriceUp(
        residualRepaidToken0,
        observation,
        source.token0Decimals,
    );
    const flashCost = rangeCapitalRepayCost(source, observation, residualRepaidBase);
    return {
        ...flashCost,
        borrowedToken0: 0n,
        directRepaidToken0,
        residualRepaidToken0,
    };
}

function rebalanceDynamicDnCapital(
    state,
    source,
    currentPosition,
    targetRange,
    observation,
    initialTotalEquityBase = null,
) {
    const contextual = buildDnContext(
        observation,
        dynamicDnSource(source, state, observation, source.token0Decimals),
        source.token0Decimals,
        source.token1Decimals,
    );
    const currentAmounts = currentPosition
        ? strategyAmountsAtTick(
            currentPosition.lower,
            currentPosition.upper,
            observation.spotTick,
            currentPosition.liquidity,
        )
        : { amount0: 0n, amount1: 0n };
    const initialAllocation = initialTotalEquityBase === null
        ? dnCandidateCapitalAllocation(
            currentPosition,
            targetRange,
            observation.spotTick,
            contextual,
        )
        : dnCapitalAllocationForEquity(
            targetRange,
            observation.spotTick,
            initialTotalEquityBase,
            contextual,
        );
    if (!initialAllocation.admissible) return { executed: false, reason: 'CAPITAL_ALLOCATION' };

    const grossTotalEquityBase = initialAllocation.totalEquityBase;
    const currentDebtToken0 = state.initializedForPosition ? state.effectiveShortToken0 : 0n;
    let allocation = initialAllocation;
    let debtTransition = rangeCapitalDebtTransition(
        source,
        observation,
        currentDebtToken0,
        allocation.targetShortToken0,
        currentAmounts.amount0,
    );
    if (!debtTransition.executable) return { executed: false, ...debtTransition };

    // A residual flash repayment destroys only its premium and swap loss. Re-size the LP/Aave
    // allocation on the remaining net equity until the conservative fixed point is stable.
    let executionLossBase = 0n;
    for (let iteration = 0; iteration < 8; iteration += 1) {
        const nextLoss = debtTransition.totalExecutionLossBase;
        if (nextLoss === executionLossBase) break;
        executionLossBase = nextLoss;
        if (executionLossBase >= grossTotalEquityBase) {
            return { executed: false, reason: 'CAPITAL_ALLOCATION_EXHAUSTED' };
        }
        allocation = dnCapitalAllocationForEquity(
            targetRange,
            observation.spotTick,
            grossTotalEquityBase - executionLossBase,
            contextual,
        );
        if (!allocation.admissible) return { executed: false, reason: 'CAPITAL_ALLOCATION' };
        debtTransition = rangeCapitalDebtTransition(
            source,
            observation,
            currentDebtToken0,
            allocation.targetShortToken0,
            currentAmounts.amount0,
        );
        if (!debtTransition.executable) return { executed: false, ...debtTransition };
    }

    let availableAmount0 = allocation.targetShortToken0;
    let availableStableBase = grossTotalEquityBase - allocation.targetCollateralBase;
    if (currentPosition) {
        availableAmount0 = currentAmounts.amount0 - debtTransition.directRepaidToken0
            + debtTransition.borrowedToken0;
        availableStableBase = (currentAmounts.amount1 * BigInt(observation.price1))
            / (10n ** BigInt(source.token1Decimals));
        const currentAaveAssetsBase = state.collateralBase + state.idleStableBase;
        const stableFlowBase = currentAaveAssetsBase - allocation.targetCollateralBase
            - debtTransition.repaidDebtBase - debtTransition.totalExecutionLossBase;
        availableStableBase += stableFlowBase;
        if (availableStableBase < 0n) {
            return {
                executed: false,
                reason: 'INSUFFICIENT_STABLE_FOR_CAPITAL_ALLOCATION',
                stableFundingDeficitBase: -availableStableBase,
                currentAmount0: currentAmounts.amount0,
                currentAmount1: currentAmounts.amount1,
                targetLpBase: allocation.targetLpBase,
                targetDebtBase: allocation.targetShortBase,
                targetCollateralBase: allocation.targetCollateralBase,
                totalEquityBase: allocation.totalEquityBase,
                ...debtTransition,
            };
        }
    }
    const availableAmount1 = (
        availableStableBase * (10n ** BigInt(source.token1Decimals))
    ) / BigInt(observation.price1);
    const position = allocationPosition(
        targetRange,
        observation.spotTick,
        allocation,
        observation,
        source,
    );
    if (position.liquidity <= 0n) return { executed: false, reason: 'ZERO_LP_LIQUIDITY' };

    state.collateralBase = allocation.targetCollateralBase;
    state.idleStableBase = 0n;
    state.effectiveShortToken0 = allocation.targetShortToken0;
    state.initializedForPosition = true;
    state.lastAdjustmentAt = observation.timestamp;
    state.lastAccrualAt = observation.timestamp;
    state.cumulativeFlashLoanPremiumBase += debtTransition.flashLoanPremiumBase;
    state.cumulativeHedgeSwapCostBase += debtTransition.hedgeSwapCostBase;
    return {
        executed: true,
        reason: currentPosition ? 'RANGE_CAPITAL_REALLOCATED' : 'INITIAL_CAPITAL_ALLOCATED',
        position,
        targetLpBase: allocation.targetLpBase,
        targetDebtBase: allocation.targetShortBase,
        targetDebtToken0: allocation.targetShortToken0,
        targetCollateralBase: allocation.targetCollateralBase,
        totalEquityBase: allocation.totalEquityBase,
        token0ShareBps: allocation.token0ShareBps,
        availableAmount0,
        availableAmount1,
        ...debtTransition,
    };
}

function modeledDnSwapCostBps(source, observation, inputBase, tokenIn) {
    const impactMultiplierBps = source.impactMultiplierBps ?? 10_000;
    const additionalAdverseExecutionBps = source.additionalAdverseExecutionBps ?? 0;
    if (
        !Number.isInteger(impactMultiplierBps) || impactMultiplierBps <= 0
        || !Number.isInteger(additionalAdverseExecutionBps)
        || additionalAdverseExecutionBps < 0
    ) throw new Error('Dynamic DN replay requires valid execution sensitivity inputs');
    const rawImpactBps = estimateSingleTickImpactBps(
        inputBase,
        tokenIn,
        observation,
        {
            token0Decimals: source.token0Decimals,
            token1Decimals: source.token1Decimals,
        },
        source.swapExecutionFeeBps,
    );
    const impactBps = Math.trunc(
        (rawImpactBps * impactMultiplierBps + 9_999) / 10_000,
    );
    const afterFeeBps = 10_000 - source.swapExecutionFeeBps;
    const totalCostBps = source.swapExecutionFeeBps
        + Math.trunc((afterFeeBps * impactBps + 9_999) / 10_000)
        + Math.trunc((afterFeeBps * additionalAdverseExecutionBps + 9_999) / 10_000);
    return {
        rawImpactBps,
        impactBps,
        additionalAdverseExecutionBps,
        totalCostBps,
        executable: totalCostBps <= source.swapSlippageBps,
    };
}

function synchronizeDynamicDnHedge(state, source, position, observation) {
    const amounts = strategyAmountsAtTick(
        position.lower,
        position.upper,
        observation.spotTick,
        position.liquidity,
    );
    const effectiveShortToken0 = (amounts.amount0 * BigInt(source.hedgeTargetBps)) / BPS;
    if (effectiveShortToken0 <= 0n) {
        return { executed: false, reason: 'ZERO_TARGET_SHORT' };
    }
    const targetDebtBase = debtBaseAtPrice(effectiveShortToken0, observation, source.token0Decimals);
    const operatingHfTargetBps = source.reserveHfTargetBps + source.operationalHfBufferBps;
    const bufferedTargetHfBps = BigInt(operatingHfTargetBps + 10);
    const liquidationThresholdBps = BigInt(source.liquidationThresholdBps);
    if (!state.initializedForPosition) {
        if (targetDebtBase <= 0n) throw new Error('Dynamic DN replay initial position debt is zero');
        state.collateralBase = ceilDiv(targetDebtBase * bufferedTargetHfBps, liquidationThresholdBps);
        state.idleStableBase = 0n;
        state.initializedForPosition = true;
        state.effectiveShortToken0 = effectiveShortToken0;
        state.lastAdjustmentAt = observation.timestamp;
        state.lastAccrualAt = observation.timestamp;
        return {
            executed: true,
            reason: 'INITIAL_HEDGE',
            debtBaseBefore: 0n,
            debtBaseAfter: targetDebtBase,
        };
    }

    const currentDebtBase = debtBaseAtPrice(state.effectiveShortToken0, observation, source.token0Decimals);
    let projectedStableBase = state.collateralBase + state.idleStableBase;
    if (targetDebtBase > currentDebtBase) {
        const additionalDebtBase = targetDebtBase - currentDebtBase;
        // _increaseEffectiveShort supplies the idle stable reserve before borrowing, so its Aave
        // borrowing power is available atomically even though it was outside Aave before this action.
        const currentCapacityBase = (
            (state.collateralBase + state.idleStableBase) * BigInt(source.maximumLtvBps)
        ) / BPS;
        const availableBorrowsBase = currentCapacityBase > currentDebtBase
            ? currentCapacityBase - currentDebtBase
            : 0n;
        if (additionalDebtBase > availableBorrowsBase) {
            return {
                executed: false,
                reason: 'AAVE_BORROW_CAPACITY',
                currentDebtBase,
                targetDebtBase,
                availableBorrowsBase,
                collateralBase: state.collateralBase,
                idleStableBase: state.idleStableBase,
            };
        }
        const execution = modeledDnSwapCostBps(source, observation, additionalDebtBase, 0);
        if (!execution.executable) {
            return { executed: false, reason: 'HEDGE_SWAP_SLIPPAGE_GUARD', ...execution };
        }
        const stableReceived = (
            additionalDebtBase * BigInt(10_000 - execution.totalCostBps)
        ) / BPS;
        projectedStableBase += stableReceived;
        state.cumulativeHedgeSwapCostBase += additionalDebtBase - stableReceived;
    } else if (targetDebtBase < currentDebtBase) {
        const repaidDebtBase = currentDebtBase - targetDebtBase;
        const flashLoanOwedBase = ceilDiv(
            repaidDebtBase * BigInt(10_000 + source.flashLoanPremiumBps),
            BPS,
        );
        const execution = modeledDnSwapCostBps(source, observation, flashLoanOwedBase, 1);
        if (!execution.executable || execution.totalCostBps >= 10_000) {
            return { executed: false, reason: 'HEDGE_SWAP_SLIPPAGE_GUARD', ...execution };
        }
        const collateralSpent = ceilDiv(
            flashLoanOwedBase * BPS,
            BigInt(10_000 - execution.totalCostBps),
        );
        if (collateralSpent >= projectedStableBase) {
            return { executed: false, reason: 'INSUFFICIENT_COLLATERAL_FOR_REPAY' };
        }
        projectedStableBase -= collateralSpent;
        state.cumulativeFlashLoanPremiumBase += flashLoanOwedBase - repaidDebtBase;
        state.cumulativeHedgeSwapCostBase += collateralSpent - flashLoanOwedBase;
    }

    const hardMinimumCollateralBase = ceilDiv(
        targetDebtBase * BigInt(source.reserveHfTargetBps),
        liquidationThresholdBps,
    );
    if (projectedStableBase < hardMinimumCollateralBase) {
        return {
            executed: false,
            reason: 'POST_ADJUST_HEALTH_FACTOR',
            currentDebtBase,
            targetDebtBase,
            projectedStableBase,
            minimumCollateralBase: hardMinimumCollateralBase,
            collateralBase: state.collateralBase,
            idleStableBase: state.idleStableBase,
        };
    }
    const operatingCollateralBase = ceilDiv(
        targetDebtBase * BigInt(operatingHfTargetBps),
        liquidationThresholdBps,
    );
    // _rebuildReserve() retains the operating buffer when enough collateral remains, while the hard
    // post-adjust minimum remains reserveHfTargetBps.
    state.collateralBase = projectedStableBase < operatingCollateralBase
        ? projectedStableBase
        : operatingCollateralBase;
    state.idleStableBase = projectedStableBase - state.collateralBase;
    state.effectiveShortToken0 = effectiveShortToken0;
    state.lastAdjustmentAt = observation.timestamp;
    state.lastAccrualAt = observation.timestamp;
    return {
        executed: true,
        reason: 'HEDGE_SYNCHRONIZED',
        debtBaseBefore: currentDebtBase,
        debtBaseAfter: targetDebtBase,
    };
}

function repairDynamicDnHealthFactor(state, source, observation) {
    if (!state.initializedForPosition) return { executed: false, reason: 'NO_HEDGE' };
    const debtBase = debtBaseAtPrice(state.effectiveShortToken0, observation, source.token0Decimals);
    const liveHealthFactorBps = healthFactorBps(
        state.collateralBase,
        debtBase,
        source.liquidationThresholdBps,
    );
    if (debtBase === 0n || liveHealthFactorBps >= source.hfRepairTriggerBps) {
        return { executed: false, reason: 'HF_REPAIR_NOT_REQUIRED' };
    }

    const bufferedTargetHfBps = BigInt(
        source.reserveHfTargetBps + source.operationalHfBufferBps + 10,
    );
    const liquidationThresholdBps = BigInt(source.liquidationThresholdBps);
    const flashLoanOwedBase = ceilDiv(
        debtBase * BigInt(10_000 + source.flashLoanPremiumBps),
        BPS,
    );
    const execution = modeledDnSwapCostBps(source, observation, flashLoanOwedBase, 1);
    if (!execution.executable || execution.totalCostBps >= 10_000) {
        return { executed: false, reason: 'HF_REPAIR_INVALID_SWAP_PLAN' };
    }
    const costBps = ceilDiv(
        BigInt(10_000 + source.flashLoanPremiumBps) * BPS,
        BigInt(10_000 - execution.totalCostBps),
    );
    const protectedCollateral = liquidationThresholdBps * state.collateralBase;
    const required = bufferedTargetHfBps * debtBase;
    if (required <= protectedCollateral) return { executed: false, reason: 'HF_REPAIR_NOT_REQUIRED' };
    const collateralCostBps = ceilDiv(liquidationThresholdBps * costBps, BPS);
    if (bufferedTargetHfBps <= collateralCostBps) {
        return { executed: false, reason: 'HF_REPAIR_INVALID_SWAP_PLAN' };
    }
    let repaidDebtBase = ceilDiv(
        required - protectedCollateral,
        bufferedTargetHfBps - collateralCostBps,
    );
    if (repaidDebtBase > debtBase) repaidDebtBase = debtBase;
    const collateralSpent = ceilDiv(repaidDebtBase * costBps, BPS);
    if (collateralSpent >= state.collateralBase + state.idleStableBase) {
        return { executed: false, reason: 'HF_REPAIR_INSUFFICIENT_COLLATERAL' };
    }
    const remainingDebtBase = debtBase - repaidDebtBase;
    const idleSpent = state.idleStableBase < collateralSpent ? state.idleStableBase : collateralSpent;
    const collateralSpentAfterReserve = collateralSpent - idleSpent;
    if (collateralSpentAfterReserve >= state.collateralBase) {
        return { executed: false, reason: 'HF_REPAIR_INSUFFICIENT_COLLATERAL' };
    }
    const remainingCollateralBase = state.collateralBase - collateralSpentAfterReserve;
    const remainingShort = debtBase === 0n
        ? 0n
        : (state.effectiveShortToken0 * remainingDebtBase) / debtBase;
    const repairedHealthFactorBps = healthFactorBps(
        remainingCollateralBase,
        remainingDebtBase,
        source.liquidationThresholdBps,
    );
    if (remainingDebtBase > 0n && repairedHealthFactorBps < source.reserveHfTargetBps) {
        return { executed: false, reason: 'HF_REPAIR_POST_CHECK' };
    }
    state.collateralBase = remainingCollateralBase;
    state.idleStableBase -= idleSpent;
    state.effectiveShortToken0 = remainingShort;
    state.lastAccrualAt = observation.timestamp;
    const flashPremiumBase = (repaidDebtBase * BigInt(source.flashLoanPremiumBps)) / BPS;
    state.cumulativeFlashLoanPremiumBase += flashPremiumBase;
    state.cumulativeHedgeSwapCostBase += collateralSpent - repaidDebtBase - flashPremiumBase;
    return {
        executed: true,
        reason: 'HF_REPAIRED',
        debtBaseBefore: debtBase,
        debtBaseAfter: remainingDebtBase,
        repaidDebtBase,
    };
}

function dynamicDnHedgeDriftBps(position, observation, source) {
    if (!position || !source || BigInt(source.effectiveShortToken0) < 0n) return null;
    const amounts = strategyAmountsAtTick(
        position.lower,
        position.upper,
        observation.spotTick,
        position.liquidity,
    );
    const targetShort = (amounts.amount0 * BigInt(source.hedgeTargetBps)) / BPS;
    const effectiveShort = BigInt(source.effectiveShortToken0);
    if (targetShort === 0n) {
        return effectiveShort > 0n ? Number.MAX_SAFE_INTEGER : 0;
    }
    const difference = targetShort > effectiveShort
        ? targetShort - effectiveShort
        : effectiveShort - targetShort;
    return Number((difference * BPS) / targetShort);
}

function dynamicDnHedgeExposureBps(position, observation, source, token0Decimals, token1Decimals) {
    if (!position || !source || BigInt(source.effectiveShortToken0) < 0n) return null;
    const amounts = strategyAmountsAtTick(
        position.lower,
        position.upper,
        observation.spotTick,
        position.liquidity,
    );
    const targetShort = (amounts.amount0 * BigInt(source.hedgeTargetBps)) / BPS;
    const effectiveShort = BigInt(source.effectiveShortToken0);
    const difference = targetShort > effectiveShort
        ? targetShort - effectiveShort
        : effectiveShort - targetShort;
    const portfolioBase = (amounts.amount0 * BigInt(observation.price0))
            / (10n ** BigInt(token0Decimals))
        + (amounts.amount1 * BigInt(observation.price1))
            / (10n ** BigInt(token1Decimals));
    if (portfolioBase === 0n) return Number.MAX_SAFE_INTEGER;
    const exposureBase = (difference * BigInt(observation.price0))
        / (10n ** BigInt(token0Decimals));
    return Number((exposureBase * BPS) / portfolioBase);
}

function dynamicDnTotalEquityHedgeExposureBps(
    position,
    observation,
    source,
    token0Decimals,
    token1Decimals,
) {
    if (!position || !source || BigInt(source.effectiveShortToken0) < 0n) return null;
    const amounts = strategyAmountsAtTick(
        position.lower,
        position.upper,
        observation.spotTick,
        position.liquidity,
    );
    const targetShort = (amounts.amount0 * BigInt(source.hedgeTargetBps)) / BPS;
    const effectiveShort = BigInt(source.effectiveShortToken0);
    const difference = targetShort > effectiveShort
        ? targetShort - effectiveShort
        : effectiveShort - targetShort;
    const lpBase = (amounts.amount0 * BigInt(observation.price0))
            / (10n ** BigInt(token0Decimals))
        + (amounts.amount1 * BigInt(observation.price1))
            / (10n ** BigInt(token1Decimals));
    const aaveAssetsBase = BigInt(source.collateralBase) + BigInt(source.idleStableBase || 0);
    const debtBase = BigInt(source.debtBase);
    const aaveNetEquityBase = aaveAssetsBase > debtBase ? aaveAssetsBase - debtBase : 0n;
    const totalEquityBase = lpBase + aaveNetEquityBase;
    if (totalEquityBase === 0n) return Number.MAX_SAFE_INTEGER;
    const exposureBase = (difference * BigInt(observation.price0))
        / (10n ** BigInt(token0Decimals));
    return Number((exposureBase * BPS) / totalEquityBase);
}

function simulateHybrid(config, observations, dnSource = null, options = {}) {
    const state = makeEngineState(config, 'HYBRID');
    const decisions = [];
    let position = null;
    let initialValue1 = options.initialPositionValue1 === undefined
        ? null
        : BigInt(options.initialPositionValue1);
    if (initialValue1 !== null && initialValue1 <= 0n) {
        throw new Error('initialPositionValue1 must be positive');
    }
    const dynamicDnState = config.profile === 'DELTA_NEUTRAL' && options.dynamicDnContext === true
        ? makeDynamicDnState({
            ...dnSource,
            token0Decimals: config.token0Decimals,
            token1Decimals: config.token1Decimals,
        })
        : null;
    const configuredDnSource = dnSource
        ? {
            ...dnSource,
            token0Decimals: config.token0Decimals,
            token1Decimals: config.token1Decimals,
        }
        : null;
    for (const source of observations) {
        if (dynamicDnState) accrueDynamicDnDebt(dynamicDnState, configuredDnSource, source);
        const contextualDnSource = dynamicDnState
            ? dynamicDnSource(configuredDnSource, dynamicDnState, source, config.token0Decimals)
            : configuredDnSource;
        const observation = {
            ...source,
            dn: config.profile === 'DELTA_NEUTRAL'
                ? buildDnContext(
                    source,
                    contextualDnSource,
                    config.token0Decimals,
                    config.token1Decimals,
                )
                : null,
        };
        if (typeof options.onBeforeCheckpoint === 'function') {
            options.onBeforeCheckpoint({
                index: decisions.length,
                state,
                position,
                observation,
                dnSource: contextualDnSource,
            });
        }
        if (initialValue1 === null) {
            initialValue1 = referenceInitialPositionValue1(config, observation);
        }
        const checkpoint = checkpointEngine(state, observation, position);
        const decision = checkpoint.decision;
        if (typeof options.onAfterCheckpoint === 'function') {
            options.onAfterCheckpoint({
                index: decisions.length,
                state,
                position,
                observation,
                dnSource: contextualDnSource,
                decision,
            });
        }
        let appliedAction = decision.action;
        let proposedPosition = position;
        let dnExecution = null;
        const targetRange = {
            lower: decision.targetTickLower,
            upper: decision.targetTickUpper,
        };
        // The deployed DN flow allocates total equity between LP and Aave at the initial mint.
        // Later RANGE_AND_HEDGE actions preserve the LP capital, mint the selected range, then
        // synchronize debt/collateral against the token0 actually minted.
        const capitalReallocation = dynamicDnState && !position;
        if (capitalReallocation) {
            const trialState = cloneDynamicDnState(dynamicDnState);
            const initialTotalEquityBase = !position
                ? (initialValue1 * BigInt(observation.price1))
                    / (10n ** BigInt(config.token1Decimals))
                : null;
            dnExecution = rebalanceDynamicDnCapital(
                trialState,
                configuredDnSource,
                position,
                targetRange,
                observation,
                initialTotalEquityBase,
            );
            if (dnExecution.executed) {
                proposedPosition = dnExecution.position;
                Object.assign(dynamicDnState, trialState);
            } else {
                appliedAction = ACTION.NO_ACTION;
                proposedPosition = position;
            }
        } else {
            if (!position) {
                proposedPosition = makePosition(targetRange, observation.spotTick, initialValue1);
            } else if (
                decision.action === ACTION.RANGE_REBALANCE
                || decision.action === ACTION.RANGE_AND_HEDGE
            ) {
                const value = positionValue1(position, observation.spotTick);
                proposedPosition = makePosition(targetRange, observation.spotTick, value);
            }
        }

        if (dynamicDnState && proposedPosition && !capitalReallocation) {
            const trialState = cloneDynamicDnState(dynamicDnState);
            if (
                decision.action === ACTION.HEDGE_ONLY
                || decision.action === ACTION.RANGE_AND_HEDGE
            ) {
                dnExecution = synchronizeDynamicDnHedge(
                    trialState,
                    configuredDnSource,
                    proposedPosition,
                    observation,
                );
            } else if (decision.action === ACTION.HF_REPAIR) {
                dnExecution = repairDynamicDnHealthFactor(
                    trialState,
                    configuredDnSource,
                    observation,
                );
            }
            if (dnExecution && dnExecution.executed) {
                Object.assign(dynamicDnState, trialState);
            } else if (dnExecution) {
                appliedAction = ACTION.NO_ACTION;
                proposedPosition = position;
            }
        }

        if (!position) {
            if (!proposedPosition) {
                throw new Error(`Initial DN capital allocation failed: ${dnExecution?.reason || 'unknown'}`);
            }
            position = proposedPosition;
        }
        else if (
            appliedAction === ACTION.RANGE_REBALANCE || appliedAction === ACTION.RANGE_AND_HEDGE
        ) {
            position = proposedPosition;
            state.lastRebalanceTime = observation.timestamp;
            state.outOfRangeSince = 0;
            state.hedgeRecoverySince = 0;
        }
        if (appliedAction === ACTION.HEDGE_ONLY || appliedAction === ACTION.HF_REPAIR) {
            state.hedgeRecoverySince = 0;
        }
        if (
            appliedAction === ACTION.HEDGE_ONLY || appliedAction === ACTION.RANGE_AND_HEDGE
            || appliedAction === ACTION.HF_REPAIR
        ) {
            state.hedgeSignalSince = 0;
            state.hedgeSignalDirection = 0;
        }
        const dnAfter = dynamicDnState
            ? dynamicDnSource(configuredDnSource, dynamicDnState, source, config.token0Decimals)
            : null;
        const dnNetEquityBaseAfter = dnAfter
            ? BigInt(dnAfter.collateralBase) + BigInt(dnAfter.idleStableBase || 0)
                - BigInt(dnAfter.debtBase)
            : null;
        decisions.push({
            timestamp: observation.timestamp,
            blockNumber: observation.blockNumber,
            action: appliedAction,
            proposedAction: decision.action,
            reason: decision.reason,
            targetTickLower: decision.targetTickLower,
            targetTickUpper: decision.targetTickUpper,
            currentScoreBps: decision.currentScoreBps,
            targetScoreBps: decision.targetScoreBps,
            edgeBps: decision.edgeBps,
            thresholdBps: decision.thresholdBps,
            candidateCount: decision.candidateCount,
            admissibleCandidateCount: decision.admissibleCandidateCount,
            transitionCostBps: decision.transitionCostBps || 0,
            forecastTrendTicks: checkpoint.market.forecastTrendTicks,
            forecastVolatilityTicks: checkpoint.market.forecastVolatilityTicks,
            forecastFeeRateBps: checkpoint.market.forecastFeeRateBps,
            uncertaintyBps: checkpoint.market.uncertaintyBps,
            appliedLower: position.lower,
            appliedUpper: position.upper,
            appliedLiquidity: position.liquidity.toString(),
            dnExecutionFeasible: dnExecution ? dnExecution.executed : true,
            dnExecutionReason: dnExecution?.reason || null,
            dnExecutionDetail: dnExecution
                ? Object.fromEntries(Object.entries(dnExecution).map(([key, value]) => [
                    key,
                    key === 'position'
                        ? {
                            ...value,
                            liquidity: value.liquidity.toString(),
                        }
                        : typeof value === 'bigint' ? value.toString() : value,
                ]))
                : null,
            dnHealthFactorBpsBefore: contextualDnSource?.healthFactorBps ?? null,
            dnHealthFactorBpsAfter: dnAfter?.healthFactorBps ?? null,
            dnCollateralBaseAfter: dnAfter?.collateralBase ?? null,
            dnIdleStableBaseAfter: dnAfter?.idleStableBase ?? null,
            dnDebtBaseAfter: dnAfter?.debtBase ?? null,
            dnNetEquityBaseAfter: dnNetEquityBaseAfter?.toString() ?? null,
            dnCumulativeBorrowInterestBase: dnAfter?.cumulativeBorrowInterestBase ?? null,
            dnCumulativeHedgeSwapCostBase: dnAfter?.cumulativeHedgeSwapCostBase ?? null,
            dnCumulativeFlashLoanPremiumBase: dnAfter?.cumulativeFlashLoanPremiumBase ?? null,
            dnHedgeDriftBpsAfter: dynamicDnHedgeDriftBps(position, observation, dnAfter),
            dnHedgeExposureBpsAfter: dynamicDnHedgeExposureBps(
                position,
                observation,
                dnAfter,
                config.token0Decimals,
                config.token1Decimals,
            ),
            dnTotalEquityHedgeExposureBpsAfter: dynamicDnTotalEquityHedgeExposureBps(
                position,
                observation,
                dnAfter,
                config.token0Decimals,
                config.token1Decimals,
            ),
            dnCriticalHedgeBps: dnAfter?.criticalHedgeBps ?? null,
            dnMinHedgeDeltaBps: config.dnMinHedgeDeltaBps || 0,
        });
    }
    return decisions;
}

function uniqueCandidates(base) {
    const rangeProfiles = [
        [100, 200, 1000],
        [100, 300, 1200],
        [150, 400, 1500],
        [200, 600, 1800],
        [300, 800, 2400],
        [400, 1000, 3000],
    ];
    const edgeValues = [75, 150, 300];
    const cooldownValues = [1800, 3600, 7200, 14_400];
    const persistenceValues = [3600, 7200, 14_400];
    const skewValues = [1500, 3000];
    const candidates = [];
    const seen = new Set();
    const add = (config) => {
        const key = [
            config.minHalfRangeTicks,
            config.fallbackRangeUpTicks,
            config.maxHalfRangeTicks,
            config.minEdgeBps,
            config.rebalanceCooldownSeconds,
            config.maxOutOfRangeSeconds,
            config.maxSkewBps,
        ].join(':');
        if (!seen.has(key)) {
            seen.add(key);
            candidates.push(config);
        }
    };
    add({ ...base });
    for (const [minimum, fallback, maximum] of rangeProfiles) {
        if (minimum < base.tickSpacing * 5) continue;
        for (const minEdgeBps of edgeValues) {
            for (const rebalanceCooldownSeconds of cooldownValues) {
                for (const maxOutOfRangeSeconds of persistenceValues) {
                    if (maxOutOfRangeSeconds < base.epochSeconds) continue;
                    for (const maxSkewBps of skewValues) {
                        add({
                            ...base,
                            minHalfRangeTicks: minimum,
                            fallbackRangeUpTicks: fallback,
                            fallbackRangeDownTicks: fallback,
                            maxHalfRangeTicks: maximum,
                            minEdgeBps,
                            rebalanceCooldownSeconds,
                            maxOutOfRangeSeconds,
                            maxSkewBps,
                        });
                    }
                }
            }
        }
    }
    return candidates;
}

function publicConfig(config) {
    const result = {
        minHalfRangeTicks: config.minHalfRangeTicks,
        fallbackRangeUpTicks: config.fallbackRangeUpTicks,
        fallbackRangeDownTicks: config.fallbackRangeDownTicks,
        maxHalfRangeTicks: config.maxHalfRangeTicks,
        minEdgeBps: config.minEdgeBps,
        rebalanceCooldownSeconds: config.rebalanceCooldownSeconds,
        maxOutOfRangeSeconds: config.maxOutOfRangeSeconds,
        maxSkewBps: config.maxSkewBps,
        transitionCostBps: config.transitionCostBps,
    };
    if (config.profile === 'DELTA_NEUTRAL') {
        result.dnHedgeOnlyMinEdgeBps = config.dnHedgeOnlyMinEdgeBps || 0;
        result.dnMinHedgeDeltaBps = config.dnMinHedgeDeltaBps || 0;
    }
    return result;
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    const { payload: dataset, resolved } = readVerifiedDataset(requireString(args, 'dataset'));
    if (dataset.strategyConfig.profile === 'DELTA_NEUTRAL') {
        throw new Error('DN calibration requires an explicit exact or declared synthetic context and is run separately');
    }
    const candidates = uniqueCandidates(dataset.strategyConfig);
    const results = [];
    const startedAt = Date.now();
    for (let index = 0; index < candidates.length; index += 1) {
        const config = candidates[index];
        const decisions = simulateHybrid(config, dataset.observations);
        const metrics = analyzeVariant('hybrid', decisions, { ...dataset, strategyConfig: config }, 0, 0);
        results.push({
            id: sha256(publicConfig(config)).slice(0, 16),
            currentConfiguration: index === 0,
            config: publicConfig(config),
            metrics,
        });
        if ((index + 1) % 25 === 0 || index + 1 === candidates.length) {
            process.stdout.write(`Calibrated ${index + 1}/${candidates.length} configurations\n`);
        }
    }
    results.sort((a, b) => (
        b.metrics.managementAlphaBps - a.metrics.managementAlphaBps
        || b.metrics.feeFrictionSurplusBps - a.metrics.feeFrictionSurplusBps
        || a.metrics.rebalances - b.metrics.rebalances
    ));
    const current = results.find((item) => item.currentConfiguration);
    const report = {
        schema: 'liquidhub.range-strategy-calibration-grid.v1',
        generatedAt: new Date().toISOString(),
        dataset: {
            path: resolved,
            observationsSha256: dataset.integrity.observationsSha256,
            role: 'calibration-only',
            observations: dataset.observations.length,
        },
        methodology: {
            candidates: candidates.length,
            elapsedMs: Date.now() - startedAt,
            validationDatasetRead: false,
            ranking: 'direction-neutral range-management alpha, then fee-versus-friction surplus, then fewer rebalances',
            economicMethod: 'liquidhub.range-strategy-historical-economics.v2',
            exactEconomicEvidence: false,
        },
        current,
        topCandidates: results.slice(0, 25),
    };
    report.integrity = { payloadSha256: sha256(report) };
    const output = typeof args.output === 'string'
        ? args.output
        : path.join(DATA_ROOT, `${dataset.source.poolName}-calibration-grid.json`);
    const written = atomicWriteJson(output, report, args.force === true);
    process.stdout.write(`Calibration grid written: ${written}\n`);
    process.stdout.write(`Best candidate: ${report.topCandidates[0].id}\n`);
}

if (require.main === module) {
    main().catch((error) => {
        process.stderr.write(`Range strategy calibration failed: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = {
    accrueDynamicDnDebt,
    ceilDiv,
    dynamicDnSource,
    dynamicDnHedgeDriftBps,
    dynamicDnHedgeExposureBps,
    dynamicDnTotalEquityHedgeExposureBps,
    healthFactorBps,
    makeDynamicDnState,
    modeledDnSwapCostBps,
    referenceInitialPositionValue1,
    publicConfig,
    rangeCapitalDebtTransition,
    rebalanceDynamicDnCapital,
    repairDynamicDnHealthFactor,
    simulateHybrid,
    synchronizeDynamicDnHedge,
    uniqueCandidates,
};

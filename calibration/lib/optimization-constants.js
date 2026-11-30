'use strict';

const FIXED_RANGE_BENCHMARKS = Object.freeze([
    300,
    400,
    500,
    600,
    800,
    1000,
    1200,
    1500,
    1800,
    2400,
    3000,
    4000,
    5000,
]);

const WIDE_FIXED_RANGE_BENCHMARKS = Object.freeze([3000, 4000, 5000]);
const DEFAULT_LIQUIDITY_SHARE_BPS = 100;
const LIQUIDITY_SHARE_SENSITIVITIES_BPS = Object.freeze([10, 100, 500]);
const STABLE_FIXED_RANGE_BENCHMARKS = Object.freeze([5, 10, 20, 30, 50, 75, 100, 200, 300, 500]);
const STABLE_WIDE_FIXED_RANGE_BENCHMARKS = Object.freeze([100, 200, 300]);
function benchmarksForProfile(profile) {
    if (!['EXPOSED', 'DELTA_NEUTRAL', 'STABLE'].includes(profile)) throw new Error('Unknown benchmark profile');
    return profile === 'STABLE'
        ? { fixed: STABLE_FIXED_RANGE_BENCHMARKS, wide: STABLE_WIDE_FIXED_RANGE_BENCHMARKS }
        : { fixed: FIXED_RANGE_BENCHMARKS, wide: WIDE_FIXED_RANGE_BENCHMARKS };
}

module.exports = {
    DEFAULT_LIQUIDITY_SHARE_BPS,
    FIXED_RANGE_BENCHMARKS,
    LIQUIDITY_SHARE_SENSITIVITIES_BPS,
    WIDE_FIXED_RANGE_BENCHMARKS,
    STABLE_FIXED_RANGE_BENCHMARKS,
    STABLE_WIDE_FIXED_RANGE_BENCHMARKS,
    benchmarksForProfile,
};

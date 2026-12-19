// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";

/// Review: the liquidity step's math, without a fork. Reproduces exactly what lockLiquidity computes
/// (getLiquidityForAmounts at slot0, full range) and what PositionManager charges (amounts rounded up).
contract ReviewLockMathTest is Test {
    uint256 constant Q96 = 1 << 96;
    int24 constant TS = 400; // SDM/USDC pool tick spacing

    function _sqrtFromRawPrice(uint256 num, uint256 den) internal pure returns (uint160) {
        // sqrt(num/den) * 2^96, token0 = SDM, price = USDC raw per SDM raw
        return uint160(Math.sqrt(Math.mulDiv(num, 1 << 192, den)));
    }

    function _used(uint160 sqrtP, uint256 a0, uint256 a1) internal pure returns (uint128 L, uint256 u0, uint256 u1) {
        uint160 lo = TickMath.getSqrtPriceAtTick(TickMath.minUsableTick(TS));
        uint160 hi = TickMath.getSqrtPriceAtTick(TickMath.maxUsableTick(TS));
        L = LiquidityAmounts.getLiquidityForAmounts(sqrtP, lo, hi, a0, a1);
        u0 = SqrtPriceMath.getAmount0Delta(sqrtP, hi, L, true);
        u1 = SqrtPriceMath.getAmount1Delta(lo, sqrtP, L, true);
    }

    /// The documented keeper call passes (minTokenUsed = 0, minQuoteUsed = 99%). A swap that pushes the pool to
    /// 1.39x the bond's last price (inside the 1.4x band) still passes that check: all the USDC is used, ~28% fewer
    /// tokens go in, and the position is worth less than what went in once the price is swapped back.
    function test_sandwich_upsideInsideBand_passesDocumentedMins() public pure {
        uint256 T = 500_000e18; // pool side SDM
        uint256 Qt = 1_872e6; // pool share of a $3,200 raise (60% of 97.5%)
        uint160 fair = _sqrtFromRawPrice(6961, 1e18); // $0.006961
        uint160 pushed = uint160(Math.mulDiv(fair, Math.sqrt(139e34), 1e18)); // x sqrt(1.39)

        (, uint256 t0, uint256 q0) = _used(fair, T, Qt);
        (uint128 L1, uint256 t1, uint256 q1) = _used(pushed, T, Qt);

        console2.log("fair:   SDM used", t0 / 1e18, "USDC used", q0);
        console2.log("pushed: SDM used", t1 / 1e18, "USDC used", q1);

        // the bond's slippage checks with the documented arguments
        assertGe(q1, (Qt * 99) / 100, "minQuoteUsed 99% passes");
        assertGe(t1, 0, "minTokenUsed 0 passes");
        assertLt(t1 * 100, t0 * 75, "over 25% fewer tokens went in");

        // value at the fair price: what went in vs what the position holds after the price is pushed back
        uint160 lo = TickMath.getSqrtPriceAtTick(TickMath.minUsableTick(TS));
        uint160 hi = TickMath.getSqrtPriceAtTick(TickMath.maxUsableTick(TS));
        uint256 inValue = q1 + Math.mulDiv(t1, 6961, 1e18); // USDC raw
        uint256 h0 = SqrtPriceMath.getAmount0Delta(fair, hi, L1, false);
        uint256 h1 = SqrtPriceMath.getAmount1Delta(lo, fair, L1, false);
        uint256 posValue = h1 + Math.mulDiv(h0, 6961, 1e18);
        uint256 lossBps = ((inValue - posValue) * 10_000) / inValue;
        console2.log("deposit value (USDC raw)", inValue);
        console2.log("position value after revert", posValue);
        console2.log("loss bps", lossBps);
        assertGt(lossBps, 100, "over 1% of the deposit is handed to the sandwicher (before pool fees)");
    }

    /// PositionManager reverts (MaximumAmountExceeded) if the rounded-up amounts exceed amount0Max/amount1Max.
    /// The bond passes its full balances as the maxes; check that never trips.
    function liq(uint160 sqrtP, uint160 lo, uint160 hi, uint256 a0, uint256 a1) external pure returns (uint128) {
        return LiquidityAmounts.getLiquidityForAmounts(sqrtP, lo, hi, a0, a1);
    }

    function testFuzz_mintAmountsNeverExceedMax(uint256 priceSeed, uint256 a0, uint256 a1) public view {
        uint160 lo = TickMath.getSqrtPriceAtTick(TickMath.minUsableTick(TS));
        uint160 hi = TickMath.getSqrtPriceAtTick(TickMath.maxUsableTick(TS));
        // prices from ~1e-29 to ~1e29 raw/raw
        uint160 sqrtP = uint160(bound(priceSeed, 1 << 48, 1 << 144));
        a0 = bound(a0, 1, type(uint128).max);
        a1 = bound(a1, 1, type(uint128).max);
        uint128 L;
        try this.liq(sqrtP, lo, hi, a0, a1) returns (uint128 l) {
            L = l;
        } catch {
            return; // liquidity > uint128 on one side: lockLiquidity reverts (only at absurd amount/price combos)
        }
        if (L == 0) return;
        assertLe(SqrtPriceMath.getAmount0Delta(sqrtP, hi, L, true), a0);
        assertLe(SqrtPriceMath.getAmount1Delta(lo, sqrtP, L, true), a1);
    }
}

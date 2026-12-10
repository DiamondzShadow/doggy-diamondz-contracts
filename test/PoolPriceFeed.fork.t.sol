// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {PoolPriceFeed} from "../src/oracle/PoolPriceFeed.sol";

interface IV3Slot0 {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
}

interface IFeed8 {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// Meme price feeds on a Robinhood Chain fork (set RH_RPC, otherwise every test is a no-op).
contract PoolPriceFeedForkTest is Test {
    address constant WETH_USD = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    // CASHCAT (real: 0x020bfc650a365f8bb26819deaabf3e21291018b4) / WETH 0.3% Uniswap v3
    address constant CASHCAT_V3 = 0xd42A491087a15E5afd51FEb3606066Cc152d2b09;
    // MOW / native ETH Uniswap v4
    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    bytes32 constant MOW_POOL = 0x5291cfd042d8a771a510534ee31090bc4f4dc72724871e8f321aecfd12332a9a;

    bool live;
    address admin = makeAddr("admin");
    address poker = makeAddr("poker");

    function setUp() public {
        string memory rpc = vm.envOr("RH_RPC", string(""));
        if (bytes(rpc).length == 0) {
            // No RPC configured: SKIP loudly. A bare `return` here let every test in
            // this suite report green while asserting nothing against a live chain.
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        live = true;
    }

    function _cashcat(uint128 minLiq) internal returns (PoolPriceFeed) {
        return new PoolPriceFeed(
            admin,
            address(0),
            PoolPriceFeed.Config({
                mode: PoolPriceFeed.Mode.V3, pool: CASHCAT_V3, poolId: bytes32(0), baseIsToken0: true,
                baseDecimals: 18, quoteDecimals: 18, quoteUsdFeed: WETH_USD, quoteStaleness: 86400,
                window: 1800, minLiquidity: minLiq, minPokeInterval: 0, minReadings: 0, description: "CASHCAT / USD"
            })
        );
    }

    function _mow() internal returns (PoolPriceFeed) {
        return new PoolPriceFeed(
            admin,
            poker,
            PoolPriceFeed.Config({
                mode: PoolPriceFeed.Mode.V4, pool: POOL_MANAGER, poolId: MOW_POOL, baseIsToken0: false,
                baseDecimals: 18, quoteDecimals: 18, quoteUsdFeed: WETH_USD, quoteStaleness: 86400,
                window: 3600, minLiquidity: 1, minPokeInterval: 300, minReadings: 5, description: "MOW / USD"
            })
        );
    }

    function _ethUsd8() internal view returns (uint256) {
        (, int256 a,,,) = IFeed8(WETH_USD).latestRoundData();
        return uint256(a);
    }

    function _pokeN(PoolPriceFeed f, uint256 n) internal {
        for (uint256 i; i < n; ++i) {
            if (i > 0 || f.readings() > 0) vm.warp(block.timestamp + 300);
            vm.prank(poker);
            f.poke();
        }
    }

    // ─── V3 (CASHCAT) ───

    function test_v3TwapTracksSpot() public {
        if (!live) return;
        PoolPriceFeed f = _cashcat(1);
        (, int256 twapUsd8,,,) = f.latestRoundData();
        assertGt(twapUsd8, 0);
        // spot from slot0 through the same conversion: 30-min average and spot agree within 15% on a live meme
        (, int24 spotTick,,,,,) = IV3Slot0(CASHCAT_V3).slot0();
        uint256 spot = _usd8FromTickToken0(spotTick);
        assertApproxEqRel(uint256(twapUsd8), spot, 0.15e18, "twap vs spot");
    }

    function test_v3RefusesThinPool() public {
        if (!live) return;
        PoolPriceFeed f = _cashcat(type(uint128).max);
        vm.expectRevert();
        f.latestRoundData();
    }

    // ─── V4 (MOW) ───

    function test_v4MatchesIndependentSpot() public {
        if (!live) return;
        PoolPriceFeed f = _mow();
        _pokeN(f, 5);
        (, int256 usd8,, uint256 upd,) = f.latestRoundData();
        assertEq(upd, block.timestamp, "newest reading");
        // independent: slot0 read off-chain on 2026-11-18 → 0.0001075 ETH per MOW; allow ±25% for block drift
        uint256 expected = (_ethUsd8() * 1075) / 10_000_000;
        assertApproxEqRel(uint256(usd8), expected, 0.25e18, "MOW ~0.0001075 ETH");
    }

    function test_v4NeedsMinReadingsAndFreshness() public {
        if (!live) return;
        PoolPriceFeed f = _mow();
        _pokeN(f, 4);
        vm.expectRevert(abi.encodeWithSelector(PoolPriceFeed.NotEnoughReadings.selector, 4, 5));
        f.latestRoundData();
        _pokeN(f, 1);
        f.latestRoundData();
        // readings age out of the window
        vm.warp(block.timestamp + 3601);
        vm.expectRevert();
        f.latestRoundData();
    }

    function test_v4PokeIsRateLimitedAndRoleGated() public {
        if (!live) return;
        PoolPriceFeed f = _mow();
        vm.prank(poker);
        f.poke();
        vm.prank(poker);
        vm.expectRevert(PoolPriceFeed.TooSoon.selector);
        f.poke();
        bytes32 role = f.POKER_ROLE();
        vm.warp(block.timestamp + 300);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, address(this), role));
        f.poke();
    }

    function test_v4MedianIgnoresOneManipulatedReading() public {
        if (!live) return;
        PoolPriceFeed f = _mow();
        _pokeN(f, 4);
        // one reading taken while the pool tick is pushed far away (as a flash swap would)
        bytes32 slot = keccak256(abi.encode(MOW_POOL, uint256(6)));
        bytes32 orig = vm.load(POOL_MANAGER, slot);
        int24 t = int24(int256(uint256(orig) >> 160));
        int24 fake = t - 50_000; // ~150x price move
        bytes32 forged = bytes32((uint256(orig) & ~(uint256(type(uint24).max) << 160)) | (uint256(uint24(fake)) << 160));
        vm.store(POOL_MANAGER, slot, forged);
        _pokeN(f, 1);
        // control: a feed that sees ONLY the forged reading is wildly off, so the forgery really landed
        PoolPriceFeed solo = new PoolPriceFeed(
            admin,
            poker,
            PoolPriceFeed.Config({
                mode: PoolPriceFeed.Mode.V4, pool: POOL_MANAGER, poolId: MOW_POOL, baseIsToken0: false,
                baseDecimals: 18, quoteDecimals: 18, quoteUsdFeed: WETH_USD, quoteStaleness: 86400,
                window: 3600, minLiquidity: 1, minPokeInterval: 300, minReadings: 1, description: "control"
            })
        );
        vm.prank(poker);
        solo.poke();
        (, int256 forgedPx,,,) = solo.latestRoundData();
        vm.store(POOL_MANAGER, slot, orig);
        (, int256 honest,,,) = f.latestRoundData();
        // 4 honest + 1 forged → median is an honest reading; price unaffected
        uint256 expected = (_ethUsd8() * 1075) / 10_000_000;
        assertApproxEqRel(uint256(honest), expected, 0.25e18, "median ignored the outlier");
        assertGt(uint256(forgedPx), uint256(honest) * 100, "forged reading alone is >100x off");
    }

    // tick → USD (8 dp) for a token0 base priced in WETH, independent re-derivation for the V3 check
    function _usd8FromTickToken0(int24 tick) internal view returns (uint256) {
        // price(token1 per token0) = 1.0001^tick; same 18/18 decimals
        uint256 p18 = _pow10001(tick);
        return (p18 * _ethUsd8()) / 1e18;
    }

    /// 1.0001^tick in 1e18 fixed point (tick < 0 here), by binary exponentiation
    function _pow10001(int24 tick) internal pure returns (uint256 r) {
        uint256 base = 1.0001e18;
        uint256 e = uint256(uint24(tick < 0 ? -tick : tick));
        r = 1e18;
        while (e > 0) {
            if (e & 1 == 1) r = (r * base) / 1e18;
            base = (base * base) / 1e18;
            e >>= 1;
        }
        if (tick < 0) r = 1e36 / r;
    }
}

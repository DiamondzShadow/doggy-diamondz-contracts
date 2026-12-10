// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

interface IUniV3PoolLike {
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);
    function liquidity() external view returns (uint128);
}

interface IChainlinkFeed {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @title PoolPriceFeed (V16)
/// @notice USD price of a token that has no Chainlink feed (memecoins), read from its main Uniswap pool and
///         exposed as a Chainlink-style aggregator, so `ChainlinkPriceOracle.setFeed` can use it unchanged.
///
///  - V3 mode: the pool's own time-weighted average tick over `WINDOW` (Uniswap V3 `observe`). Moving it means
///    holding a manipulated price for the whole window.
///  - V4 mode: V4 pools keep no price history, so POKER_ROLE records the spot tick at most every
///    `MIN_POKE_INTERVAL`; the answer is the MEDIAN of readings inside `WINDOW` (at least `MIN_READINGS`).
///    Recording is role-gated: an open poke could be flash-swapped (move price, poke, move back in one tx).
///
///  Pool price is converted to USD with the quote token's Chainlink feed. Reverts (never prices at 0) when
///  in-range liquidity is under `MIN_LIQUIDITY`, there are too few readings, or the quote feed is stale.
///
/// @custom:security-contact di0zchain@diamondzshadow.net
contract PoolPriceFeed is AccessControl {
    using StateLibrary for IPoolManager;

    bytes32 public constant POKER_ROLE = keccak256("POKER_ROLE");

    enum Mode {
        V3,
        V4
    }

    uint8 public constant decimals = 8;
    uint256 internal constant RING = 32;

    Mode public immutable MODE;
    /// @notice V3: the pool. V4: the PoolManager.
    address public immutable POOL;
    bytes32 public immutable POOL_ID; // V4 only
    bool public immutable BASE_IS_TOKEN0;
    uint8 public immutable BASE_DECIMALS;
    uint8 public immutable QUOTE_DECIMALS;
    IChainlinkFeed public immutable QUOTE_USD;
    uint32 public immutable QUOTE_STALENESS;
    uint32 public immutable WINDOW;
    uint128 public immutable MIN_LIQUIDITY;
    uint32 public immutable MIN_POKE_INTERVAL;
    uint8 public immutable MIN_READINGS;

    string public description;

    struct Reading {
        uint32 t;
        int24 tick;
    }

    Reading[RING] internal _ring;
    uint256 public readings; // total ever recorded

    event Poked(int24 tick, uint256 at);

    error ZeroAddress();
    error BadConfig();
    error TooSoon();
    error ThinPool(uint128 liquidity, uint128 min);
    error NotEnoughReadings(uint256 have, uint256 need);
    error QuoteStale();
    error QuoteInvalid();

    struct Config {
        Mode mode;
        address pool;
        bytes32 poolId;
        bool baseIsToken0;
        uint8 baseDecimals;
        uint8 quoteDecimals;
        address quoteUsdFeed;
        uint32 quoteStaleness;
        uint32 window;
        uint128 minLiquidity;
        uint32 minPokeInterval;
        uint8 minReadings;
        string description;
    }

    constructor(address admin, address poker, Config memory c) {
        if (admin == address(0) || c.pool == address(0) || c.quoteUsdFeed == address(0)) revert ZeroAddress();
        if (c.window == 0 || c.quoteStaleness == 0) revert BadConfig();
        if (c.mode == Mode.V4) {
            if (poker == address(0) || c.poolId == bytes32(0) || c.minReadings == 0 || c.minReadings > RING) {
                revert BadConfig();
            }
            if (uint256(c.minPokeInterval) * c.minReadings > c.window) revert BadConfig();
            _grantRole(POKER_ROLE, poker);
        }
        MODE = c.mode;
        POOL = c.pool;
        POOL_ID = c.poolId;
        BASE_IS_TOKEN0 = c.baseIsToken0;
        BASE_DECIMALS = c.baseDecimals;
        QUOTE_DECIMALS = c.quoteDecimals;
        QUOTE_USD = IChainlinkFeed(c.quoteUsdFeed);
        QUOTE_STALENESS = c.quoteStaleness;
        WINDOW = c.window;
        MIN_LIQUIDITY = c.minLiquidity;
        MIN_POKE_INTERVAL = c.minPokeInterval;
        MIN_READINGS = c.minReadings;
        description = c.description;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    // ═════════════════ V4 readings ═════════════════

    function poke() external onlyRole(POKER_ROLE) {
        if (MODE != Mode.V4) revert BadConfig();
        if (readings != 0) {
            Reading memory last = _ring[(readings - 1) % RING];
            if (block.timestamp < uint256(last.t) + MIN_POKE_INTERVAL) revert TooSoon();
        }
        (, int24 tick,,) = IPoolManager(POOL).getSlot0(PoolId.wrap(POOL_ID));
        _ring[readings % RING] = Reading(uint32(block.timestamp), tick);
        readings++;
        emit Poked(tick, block.timestamp);
    }

    // ═════════════════ Chainlink-style surface ═════════════════

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        (int24 tick, uint256 at) = _tick();
        uint256 basePerQuote18 = _quotePerBase18(tick); // whole quote per whole base, 1e18
        uint256 usd18 = Math.mulDiv(basePerQuote18, _quoteUsd18(), 1e18);
        answer = int256(usd18 / 1e10); // 18 → 8 decimals
        roundId = uint80(readings);
        startedAt = at;
        updatedAt = at;
        answeredInRound = roundId;
    }

    function latestAnswer() external view returns (int256 answer) {
        (, answer,,,) = this.latestRoundData();
    }

    /// @notice Current in-range liquidity of the pool.
    function poolLiquidity() public view returns (uint128) {
        if (MODE == Mode.V3) return IUniV3PoolLike(POOL).liquidity();
        return IPoolManager(POOL).getLiquidity(PoolId.wrap(POOL_ID));
    }

    // ═════════════════ internal ═════════════════

    function _tick() internal view returns (int24 tick, uint256 at) {
        uint128 liq = poolLiquidity();
        if (liq < MIN_LIQUIDITY) revert ThinPool(liq, MIN_LIQUIDITY);

        if (MODE == Mode.V3) {
            uint32[] memory ago = new uint32[](2);
            ago[0] = WINDOW;
            (int56[] memory cum,) = IUniV3PoolLike(POOL).observe(ago);
            int56 delta = cum[1] - cum[0];
            int56 w = int56(uint56(WINDOW));
            tick = int24(delta / w);
            if (delta < 0 && delta % w != 0) tick--; // round toward −∞ like Uniswap's OracleLibrary
            return (tick, block.timestamp);
        }

        // V4: median of readings inside the window
        uint256 n = readings < RING ? readings : RING;
        int24[] memory ticks = new int24[](n);
        uint256 k;
        uint256 newest;
        for (uint256 i; i < n; ++i) {
            Reading memory r = _ring[(readings - 1 - i) % RING];
            if (block.timestamp - r.t > WINDOW) break; // ring is newest-first from here
            ticks[k++] = r.tick;
            if (i == 0) newest = r.t;
        }
        if (k < MIN_READINGS) revert NotEnoughReadings(k, MIN_READINGS);
        tick = _median(ticks, k);
        at = newest;
    }

    function _median(int24[] memory a, uint256 len) internal pure returns (int24) {
        for (uint256 i = 1; i < len; ++i) {
            int24 v = a[i];
            uint256 j = i;
            while (j > 0 && a[j - 1] > v) {
                a[j] = a[j - 1];
                --j;
            }
            a[j] = v;
        }
        if (len % 2 == 1) return a[len / 2];
        return int24((int256(a[len / 2 - 1]) + int256(a[len / 2])) / 2);
    }

    /// @dev Whole quote tokens per whole base token, 1e18.
    function _quotePerBase18(int24 tick) internal view returns (uint256) {
        uint160 sqrtP = TickMath.getSqrtPriceAtTick(tick);
        uint256 pX128 = Math.mulDiv(sqrtP, sqrtP, 1 << 64); // token1 per token0 (raw units) × 2^128
        if (pX128 == 0) revert QuoteInvalid();
        uint256 raw18; // quote raw per base raw, 1e18
        if (BASE_IS_TOKEN0) raw18 = Math.mulDiv(pX128, 1e18, 1 << 128);
        else raw18 = Math.mulDiv(1 << 128, 1e18, pX128);
        return Math.mulDiv(raw18, 10 ** BASE_DECIMALS, 10 ** QUOTE_DECIMALS);
    }

    function _quoteUsd18() internal view returns (uint256) {
        (, int256 a,, uint256 upd,) = QUOTE_USD.latestRoundData();
        if (a <= 0) revert QuoteInvalid();
        if (upd == 0 || block.timestamp - upd > QUOTE_STALENESS) revert QuoteStale();
        uint8 d = QUOTE_USD.decimals();
        return d <= 18 ? uint256(a) * 10 ** (18 - d) : uint256(a) / 10 ** (d - 18);
    }
}

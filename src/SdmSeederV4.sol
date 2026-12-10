// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {DutchSales} from "./fees/DutchSales.sol";

interface IV4PositionManager {
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
    function nextTokenId() external view returns (uint256);
}

interface IPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

/// @title SdmSeederV4
/// @notice Every V16 fee → permanent SDM liquidity) on a **Uniswap v4**
///         SDM/quote pool with a custom **2% LP fee** (v3 tops out at 1%).
///
///  - Fee intake + Chainlink-floored Dutch auctions to the quote token: inherited `DutchSales`.
///  - Seeding: QUOTE single-sided BELOW the price (buy wall), SDM single-sided ABOVE (sell wall).
///    Liquidity is computed exactly from the amount (one-sided range ⇒ independent of the live price),
///    using MINT_POSITION — not the deprecated MINT_POSITION_FROM_DELTAS (sandwichable).
///  - v4 pools have no built-in oracle and the SDM pool is thin, so instead of a TWAP the admin sets a
///    **price band** [minTick, maxTick]; seeding refuses if the live tick is outside it. The band is
///    the explicit "what price are we willing to defend" decision, reviewed by a human.
///  - Locked: positions are minted to this contract and it has no function that decreases liquidity
///    (except a zero-liquidity decrease that only collects fees) or moves an NFT.
/// @custom:security-contact di0zchain@diamondzshadow.net
contract SdmSeederV4 is DutchSales {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    bytes32 public constant SEEDER_ROLE = keccak256("SEEDER_ROLE");

    // v4-periphery Actions
    uint8 internal constant DECREASE_LIQUIDITY = 0x01;
    uint8 internal constant MINT_POSITION = 0x02;
    uint8 internal constant SETTLE_PAIR = 0x0d;
    uint8 internal constant TAKE_PAIR = 0x11;

    IPoolManager public immutable POOL_MANAGER;
    IV4PositionManager public immutable POSM;
    IPermit2 public immutable PERMIT2;
    address public immutable SDM;
    bool internal immutable SDM_IS_TOKEN0;

    PoolKey internal _key;
    int24 public minTick;
    int24 public maxTick;
    uint256[] public positions;

    event PriceBandSet(int24 minTick, int24 maxTick);
    event PoolInitialized(uint160 sqrtPriceX96, int24 tick);
    event Seeded(uint256 indexed tokenId, bool quoteSide, int24 tickLower, int24 tickUpper, uint256 amount, uint128 liquidity);
    event Collected(uint256 indexed tokenId);

    error OutOfBand(int24 tick, int24 minTick, int24 maxTick);
    error RangeCrossesPrice();
    error UnexpectedNFT();
    error NotInitialized();

    constructor(
        address admin,
        address poolManager,
        address posm,
        address permit2,
        address sdm,
        address quote,
        uint24 lpFee,
        int24 tickSpacing,
        address oracle_
    ) DutchSales(admin, quote, oracle_) {
        if (poolManager == address(0) || posm == address(0) || permit2 == address(0) || sdm == address(0)) revert ZeroAddress();
        if (sdm == quote || lpFee > 1_000_000 || tickSpacing <= 0) revert BadParams();
        POOL_MANAGER = IPoolManager(poolManager);
        POSM = IV4PositionManager(posm);
        PERMIT2 = IPermit2(permit2);
        SDM = sdm;
        SDM_IS_TOKEN0 = sdm < quote;
        (address c0, address c1) = SDM_IS_TOKEN0 ? (sdm, quote) : (quote, sdm);
        _key = PoolKey(Currency.wrap(c0), Currency.wrap(c1), lpFee, tickSpacing, IHooks(address(0)));
        IERC20(c0).forceApprove(permit2, type(uint256).max);
        IERC20(c1).forceApprove(permit2, type(uint256).max);
        // no band until the admin sets one ⇒ seeding is impossible until a human picks a price range
        minTick = TickMath.MAX_TICK;
        maxTick = TickMath.MIN_TICK;
    }

    function _operatorRole() internal pure override returns (bytes32) {
        return SEEDER_ROLE;
    }

    function _sellable(address token) internal view override returns (bool) {
        return token != QUOTE && token != SDM;
    }

    function poolKey() external view returns (PoolKey memory) {
        return _key;
    }

    function poolId() public view returns (PoolId) {
        return _key.toId();
    }

    function spot() public view returns (uint160 sqrtPriceX96, int24 tick) {
        (sqrtPriceX96, tick,,) = POOL_MANAGER.getSlot0(poolId());
    }

    // ───────── admin ─────────

    /// @notice Create the 2% SDM pool at a starting price (admin decides the price).
    function initializePool(uint160 sqrtPriceX96) external onlyRole(DEFAULT_ADMIN_ROLE) {
        int24 tick = POOL_MANAGER.initialize(_key, sqrtPriceX96);
        emit PoolInitialized(sqrtPriceX96, tick);
    }

    function setPriceBand(int24 minTick_, int24 maxTick_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (minTick_ >= maxTick_ || minTick_ < TickMath.MIN_TICK || maxTick_ > TickMath.MAX_TICK) revert BadParams();
        minTick = minTick_;
        maxTick = maxTick_;
        emit PriceBandSet(minTick_, maxTick_);
    }

    // ───────── seed ─────────

    function seed(bool quoteSide, uint256 amount, uint24 offsetSpacings, uint24 widthSpacings)
        external
        onlyRole(SEEDER_ROLE)
        nonReentrant
        returns (uint256 tokenId, uint128 liquidity)
    {
        if (amount == 0) revert ZeroAmount();
        if (offsetSpacings == 0 || widthSpacings == 0 || widthSpacings > 1_000) revert BadParams();
        (uint160 sqrtP, int24 tick) = spot();
        if (sqrtP == 0) revert NotInitialized();
        if (tick < minTick || tick > maxTick) revert OutOfBand(tick, minTick, maxTick);

        int24 sp = _key.tickSpacing;
        // below spot ⇒ range holds only currency1; above ⇒ only currency0
        bool below = quoteSide ? SDM_IS_TOKEN0 : !SDM_IS_TOKEN0;
        int24 lower;
        int24 upper;
        if (below) {
            upper = _floor(tick, sp) - int24(offsetSpacings - 1) * sp;
            lower = upper - int24(widthSpacings) * sp;
            if (upper > tick) revert RangeCrossesPrice();
        } else {
            lower = _floor(tick, sp) + int24(offsetSpacings) * sp;
            upper = lower + int24(widthSpacings) * sp;
            if (lower <= tick) revert RangeCrossesPrice();
        }
        if (lower < TickMath.minUsableTick(sp) || upper > TickMath.maxUsableTick(sp)) revert BadParams();

        uint160 sa = TickMath.getSqrtPriceAtTick(lower);
        uint160 sb = TickMath.getSqrtPriceAtTick(upper);
        liquidity = below
            ? LiquidityAmounts.getLiquidityForAmount1(sa, sb, amount)
            : LiquidityAmounts.getLiquidityForAmount0(sa, sb, amount);
        if (liquidity == 0) revert ZeroAmount();

        address token = below ? Currency.unwrap(_key.currency1) : Currency.unwrap(_key.currency0);
        PERMIT2.approve(token, address(POSM), uint160(amount), uint48(block.timestamp));

        bytes memory actions = abi.encodePacked(MINT_POSITION, SETTLE_PAIR);
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(
            _key, lower, upper, uint256(liquidity), below ? uint128(0) : uint128(amount), below ? uint128(amount) : uint128(0), address(this), bytes("")
        );
        params[1] = abi.encode(_key.currency0, _key.currency1);
        tokenId = POSM.nextTokenId();
        POSM.modifyLiquidities(abi.encode(actions, params), block.timestamp);
        PERMIT2.approve(token, address(POSM), 0, 0);
        positions.push(tokenId);
        emit Seeded(tokenId, quoteSide, lower, upper, amount, liquidity);
    }

    /// @notice Permissionless: collect swap fees a locked position earned (zero-liquidity decrease
    ///         + take to this contract) for re-seeding.
    function collect(uint256 tokenId) external nonReentrant {
        bytes memory actions = abi.encodePacked(DECREASE_LIQUIDITY, TAKE_PAIR);
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(tokenId, uint256(0), uint128(0), uint128(0), bytes(""));
        params[1] = abi.encode(_key.currency0, _key.currency1, address(this));
        POSM.modifyLiquidities(abi.encode(actions, params), block.timestamp);
        emit Collected(tokenId);
    }

    function positionsLength() external view returns (uint256) {
        return positions.length;
    }

    function onERC721Received(address, address, uint256, bytes calldata) external view returns (bytes4) {
        if (msg.sender != address(POSM)) revert UnexpectedNFT();
        return this.onERC721Received.selector;
    }

    function _floor(int24 t, int24 sp) internal pure returns (int24) {
        int24 c = t / sp;
        if (t < 0 && t % sp != 0) c--;
        return c * sp;
    }
}

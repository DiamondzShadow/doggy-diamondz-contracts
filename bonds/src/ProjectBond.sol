// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC721Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC721/ERC721Upgradeable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {BondParams, BondConfig} from "./BondTypes.sol";
import {IV4PositionManager, IPermit2, IShadowBond, IProjectBondFactory} from "./interfaces/IBondDeps.sol";

/// @title Doggy Diamondz Bonds: one project bond
/// @notice A project sells some of its own token a little under market. Buyers pay the quote token (USDC) and get a
///         release NFT that pays the tokens out linearly over `release` seconds. The project's dollars go to its Safe,
///         into locked liquidity in its own Uniswap v4 pool (Lockz), and optionally into a ShadowBond.
///
///  Price = the higher of two:
///   - the curve (sequential Dutch auction): drifts down `decayBpsPerDay` per day while nobody buys, never under
///     `floorPrice`, and each buy of q tokens moves it up by `bump × q / C`;
///   - the market line: `maxDiscountBps` under the HIGHER of the keeper's reference price (a 30-minute median the
///     Doggy Diamondz keeper posts to the factory) and the token's live v4 pool price, then raised by
///     `bump × sold / C` so it too climbs as the bond sells.
///   A buy pays the midpoint `p × (1 + bump × q / 2C)` of that price.
///   - Pushing the pool down inside a transaction can't remove the market line: the reference price was posted in an
///     earlier transaction from minutes of samples. Buys from inside a v4 unlock (a swap callback) are refused.
///   - Pushing the pool up only costs that buyer, who sets a minimum out. The curve only moves with buys and time.
///   - No fresh reference price (older than `MAX_REF_AGE`) = no buys, until the keeper posts again.
///   If the market falls under the bond price, buying stops until the curve drifts back down.
///
///  Who can move the tokens held here: buyers (their releases), the project (unsold tokens and unused pool-side tokens,
///  after close), and the liquidity step at close. Nobody else, including Doggy Diamondz. Claims never pause.
///
///  One clone per bond (Lockz rule): a bug or a bad token in one bond can't reach another.
/// @custom:security-contact di0zchain@diamondzshadow.net
contract ProjectBond is ERC721Upgradeable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant Q96 = 1 << 96;
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant KEEPER_ROLE = keccak256("KEEPER_ROLE");
    /// @notice After close, the project can take the pool share itself if the liquidity step hasn't happened by then.
    uint256 public constant LP_GRACE = 30 days;
    /// @notice The caller's sqrt-price window for the liquidity step may be at most 2% wide (≈ 4% in price).
    uint256 public constant MAX_SQRT_WINDOW_BPS = 200;
    /// @notice The liquidity step only runs while the pool price is within [0.9×, 1.4×] of the average price buyers
    ///         paid (a last-second tiny buy can't move it).
    uint256 public constant BAND_LOW_BPS = 9_000;
    uint256 public constant BAND_HIGH_BPS = 14_000;
    /// @notice Buys pause when the keeper's last post is older than this (it posts every ~10 minutes).
    uint256 public constant MAX_REF_AGE = 45 minutes;
    /// @notice When a keeper (not the project) runs the liquidity step, the pool must sit within ±5% of the average
    ///         price buyers paid, so a keeper key can't lock the pool share at a price it moved itself.
    uint256 public constant KEEPER_LOCK_RANGE_BPS = 500;

    // v4-periphery Actions
    uint8 internal constant MINT_POSITION = 0x02;
    uint8 internal constant SETTLE_PAIR = 0x0d;

    struct Release {
        uint128 amount;
        uint128 claimed;
        uint64 start;
    }

    IProjectBondFactory public factory;
    BondParams internal _p;
    BondConfig internal _c;
    uint256 public one; // 10 ** token decimals

    uint64 public openedAt;
    uint64 public endTime;
    uint64 public closedAt;
    uint64 public lastTime;
    uint256 public lastPrice; // the curve after the last buy

    uint128 public sold;
    uint128 public claimedTotal;
    uint256 public raised; // gross quote paid by buyers
    uint256 public lpQuote; // held for the liquidity step
    uint256 public earnQuote; // held for the ShadowBond at close
    uint256 public nextId;
    uint256 public refundPool; // pool-share USDC returned to buyers, pro rata to tokens bought
    mapping(uint256 => bool) public refunded;
    uint256 public heldPositionId; // hooked pools: the bond holds the liquidity position itself until heldUntil
    uint64 public heldUntil;
    uint64 public hourBucket;
    uint128 public hourSold;
    bool public paused;
    bool public closed;
    bool public poolShareDone;

    mapping(address => uint128) public bought;
    mapping(uint256 => Release) public releases;

    event Bought(
        uint256 indexed id, address indexed buyer, address indexed to, uint256 quoteIn, uint256 tokensOut, uint256 priceBefore, uint256 priceAfter
    );
    event Claimed(uint256 indexed id, address indexed to, uint256 amount);
    event Closed(address indexed by, uint256 unsoldReturned, uint256 earnQuote, bool earnedInBond);
    event LiquidityLocked(uint256 indexed positionId, address lock, uint256 tokenUsed, uint256 quoteUsed, uint256 spotPrice);
    event PoolShareRefunded(uint256 tokensToProject, uint256 quoteToBuyers);
    event Refunded(uint256 indexed id, address indexed to, uint256 amount);
    event HeldPositionReleased(uint256 indexed positionId, address indexed to);
    event PausedSet(bool paused);

    error NotFactory();
    error NotProject();
    error NotAllowed();
    error ZeroAddress();
    error IsPaused();
    error NotOpen();
    error BelowMinimum(uint256 amount, uint256 min);
    error Slippage(uint256 got, uint256 min);
    error OverWalletCap(uint256 want, uint256 left);
    error NothingToClaim();
    error AlreadyClosed();
    error NotClosed();
    error NotEnded();
    error PoolShareAlreadyDone();
    error GraceNotOver();
    error AboveMarket(uint256 price, uint256 spot);
    error NothingToRefund();
    error StillLocked(uint64 until);
    error PoolNotInitialized();
    error OutOfBand(uint256 spot, uint256 low, uint256 high);
    error ZeroLiquidity();
    error StalePrice(uint64 updatedAt);
    error InsidePoolSwap();
    error PoolUnderReference(uint256 spot, uint256 ref);
    error KeeperOutOfRange(uint256 spot, uint256 averagePaid);
    error HourlyLimit(uint256 want, uint256 left);
    error BadWindow();
    error OutsideWindow(uint160 sqrtPrice, uint160 min, uint160 max);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @dev Called once by the factory, right after cloning. The factory moves the tokens in after this returns.
    function initialize(BondParams calldata p, BondConfig calldata c) external initializer {
        string memory sym = _symbolOf(p.token);
        __ERC721_init(string.concat(sym, " bond release"), string.concat("b", sym));
        factory = IProjectBondFactory(msg.sender);
        _p = p;
        _c = c;
        one = 10 ** uint256(IERC20Metadata(p.token).decimals());
        openedAt = uint64(block.timestamp);
        endTime = uint64(block.timestamp) + p.duration;
        lastTime = uint64(block.timestamp);
        lastPrice = p.startPrice;
    }

    // ═════════════════ views ═════════════════

    function params() external view returns (BondParams memory) {
        return _p;
    }

    function config() external view returns (BondConfig memory) {
        return _c;
    }

    function isOpen() public view returns (bool) {
        return !closed && block.timestamp < endTime && sold < _p.capacity;
    }

    /// @notice The curve alone: drifts down from the last buy, never under the floor.
    function curvePrice() public view returns (uint256 p) {
        uint256 drop = Math.mulDiv(lastPrice, uint256(_p.decayBpsPerDay) * (block.timestamp - lastTime), 1 days * BPS);
        p = drop >= lastPrice ? 0 : lastPrice - drop;
        if (p < _p.floorPrice) p = _p.floorPrice;
    }

    /// @notice The keeper's reference price for this bond's token, and whether it's fresh enough to buy against.
    function referencePrice() public view returns (uint256 price, uint64 updatedAt, bool fresh) {
        (price, updatedAt) = factory.referenceOf(_p.token);
        fresh = price != 0 && block.timestamp <= uint256(updatedAt) + MAX_REF_AGE;
    }

    /// @notice The market line: `maxDiscountBps` under the higher of the (fresh) reference price and the live pool
    ///         price, raised by `bump × sold / C` as the bond sells. A stale reference is left out of the views; buys
    ///         are refused while it's stale anyway.
    function marketMin() public view returns (uint256) {
        (uint256 m,,) = _market();
        return m;
    }

    function _market() internal view returns (uint256 m, uint256 spot, uint256 ref) {
        (uint160 sqrtP,,,) = IPoolManager(_c.poolManager).getSlot0(poolKey().toId());
        spot = sqrtP == 0 ? 0 : _spotFromSqrt(sqrtP);
        bool fresh;
        (ref,, fresh) = referencePrice();
        if (!fresh) ref = 0;
        m = Math.mulDiv(Math.max(spot, ref), BPS - _p.maxDiscountBps, BPS);
        uint256 cap = _p.capacity;
        m = Math.mulDiv(m, cap * BPS + uint256(_p.bumpBps) * sold, cap * BPS);
    }

    /// @notice Average price buyers have paid so far (quote raw per whole token × 1e18); the liquidity step's reference.
    function averagePaid() public view returns (uint256) {
        return sold == 0 ? 0 : Math.mulDiv(raised, one * WAD, sold);
    }

    /// @notice Price right now, quote raw units per whole token × 1e18: the higher of the curve and the market line.
    function currentPrice() public view returns (uint256) {
        return Math.max(curvePrice(), marketMin());
    }

    /// @notice What `quoteIn` buys right now. The fee comes out of the project's side, so the buyer gets all of this.
    function quote(uint256 quoteIn) public view returns (uint256 tokensOut, uint256 priceBefore, uint256 priceAfter) {
        (tokensOut, priceBefore,, priceAfter,) = _quote(quoteIn, curvePrice(), marketMin());
    }

    function _quote(uint256 quoteIn, uint256 curve, uint256 mkt)
        internal
        view
        returns (uint256 tokensOut, uint256 priceBefore, uint256 mid, uint256 priceAfter, uint256 curveAfter)
    {
        priceBefore = Math.max(curve, mkt);
        uint256 scale = one * WAD;
        uint256 cap = _p.capacity;
        uint256 out0 = Math.mulDiv(quoteIn, scale, priceBefore);
        mid = priceBefore + Math.mulDiv(priceBefore, uint256(_p.bumpBps) * out0, 2 * cap * BPS);
        tokensOut = Math.mulDiv(quoteIn, scale, mid);
        curveAfter = curve + Math.mulDiv(curve, uint256(_p.bumpBps) * tokensOut, cap * BPS);
        priceAfter = Math.max(curveAfter, mkt);
    }

    function claimable(uint256 id) public view returns (uint256) {
        Release memory r = releases[id];
        if (r.amount == 0) return 0;
        uint256 elapsed = Math.min(block.timestamp - r.start, _p.release);
        uint256 vested = Math.mulDiv(r.amount, elapsed, _p.release);
        return vested - r.claimed;
    }

    function poolKey() public view returns (PoolKey memory key) {
        (address c0, address c1) = _p.token < _c.quote ? (_p.token, _c.quote) : (_c.quote, _p.token);
        key = PoolKey(Currency.wrap(c0), Currency.wrap(c1), _p.poolFee, _p.tickSpacing, IHooks(_p.hooks));
    }

    /// @notice The pool's price, in the same units as the bond price.
    function spotPrice() public view returns (uint256) {
        (uint160 sqrtP,,,) = IPoolManager(_c.poolManager).getSlot0(poolKey().toId());
        if (sqrtP == 0) revert PoolNotInitialized();
        return _spotFromSqrt(sqrtP);
    }

    // ═════════════════ buyers ═════════════════

    /// @notice Buy at the current price. `to` gets the release NFT; the wallet cap counts per `to`.
    function buy(uint256 quoteIn, uint256 minTokensOut, address to) external nonReentrant returns (uint256 id, uint256 tokensOut) {
        if (to == address(0)) revert ZeroAddress();
        if (paused) revert IsPaused();
        if (!isOpen()) revert NotOpen();
        if (TransientStateLibrary.isUnlocked(IPoolManager(_c.poolManager))) revert InsidePoolSwap();
        (, uint64 refAt, bool fresh) = referencePrice();
        if (!fresh) revert StalePrice(refAt);
        if (quoteIn < _c.minBuy) revert BelowMinimum(quoteIn, _c.minBuy);

        uint256 curve = curvePrice();
        (uint256 mkt, uint256 spotNow, uint256 refNow) = _market();
        // a pool pushed far under the reference (inside this transaction or not) pauses buys instead of cheapening them
        if (spotNow < Math.mulDiv(refNow, BPS - _p.maxDiscountBps, BPS)) revert PoolUnderReference(spotNow, refNow);
        (uint256 out, uint256 priceBefore, uint256 mid, uint256 priceAfter, uint256 curveAfter) = _quote(quoteIn, curve, mkt);
        // never above market: when the bond's price is over the pool's, buying waits for the curve to drift down
        if (priceBefore > spotNow) revert AboveMarket(priceBefore, spotNow);
        tokensOut = out;
        uint256 left = _p.capacity - sold;
        if (tokensOut > left) {
            // the last buy fills what's left and pays only for that (at its own midpoint, rounded up)
            uint256 cap = _p.capacity;
            mid = priceBefore + Math.mulDiv(priceBefore, uint256(_p.bumpBps) * left, 2 * cap * BPS);
            quoteIn = Math.min(quoteIn, Math.mulDiv(left, mid, one * WAD, Math.Rounding.Ceil));
            curveAfter = curve + Math.mulDiv(curve, uint256(_p.bumpBps) * left, cap * BPS);
            priceAfter = Math.max(curveAfter, mkt);
            tokensOut = left;
        }
        if (tokensOut == 0 || tokensOut < minTokensOut) revert Slippage(tokensOut, minTokensOut);
        uint256 walletLeft = _p.walletCap - bought[to];
        if (tokensOut > walletLeft) revert OverWalletCap(tokensOut, walletLeft);
        {
            uint64 hb = uint64(block.timestamp / 1 hours);
            // at most `maxPerHourBps` of the bond sells in any clock hour: whatever an attacker squeezes out of a
            // lagging reference during a fast rally is capped at that share per hour
            uint256 hourCap = (uint256(_p.capacity) * _p.maxPerHourBps) / BPS;
            uint256 already = hb == hourBucket ? hourSold : 0;
            if (already + tokensOut > hourCap) revert HourlyLimit(tokensOut, hourCap - already);
            hourBucket = hb;
            hourSold = uint128(already + tokensOut);
        }

        // effects
        sold += uint128(tokensOut);
        bought[to] += uint128(tokensOut);
        lastPrice = curveAfter; // the curve only moves with buys and time, never with the pool
        lastTime = uint64(block.timestamp);
        raised += quoteIn;
        id = ++nextId;
        releases[id] = Release(uint128(tokensOut), 0, uint64(block.timestamp));

        uint256 feeSafe = (quoteIn * _c.feeSafeBps) / BPS;
        uint256 feeBuyback = (quoteIn * _c.feeBuybackBps) / BPS;
        uint256 net = quoteIn - feeSafe - feeBuyback;
        uint256 lp = (net * _p.lpBps) / BPS;
        uint256 earn = (net * _p.earnBps) / BPS;
        uint256 treasury = net - lp - earn;
        lpQuote += lp;
        earnQuote += earn;

        // interactions
        IERC20 q = IERC20(_c.quote);
        q.safeTransferFrom(msg.sender, address(this), quoteIn);
        if (feeSafe != 0) q.safeTransfer(_c.feeSafe, feeSafe);
        if (feeBuyback != 0) q.safeTransfer(_c.feeBuyback, feeBuyback);
        if (treasury != 0) q.safeTransfer(_p.project, treasury);
        _safeMint(to, id);
        emit Bought(id, msg.sender, to, quoteIn, tokensOut, priceBefore, priceAfter);
    }

    /// @notice Claim what's released so far to the NFT's holder. Never pausable, works before and after close.
    function claim(uint256 id) public nonReentrant returns (uint256 amount) {
        address holder = ownerOf(id);
        if (!_isAuthorized(holder, msg.sender, id)) revert NotAllowed();
        amount = claimable(id);
        if (amount == 0) revert NothingToClaim();
        Release storage r = releases[id];
        r.claimed += uint128(amount);
        claimedTotal += uint128(amount);
        IERC20(_p.token).safeTransfer(holder, amount);
        emit Claimed(id, holder, amount);
    }

    function claimMany(uint256[] calldata ids) external returns (uint256 total) {
        for (uint256 i; i < ids.length; ++i) {
            if (claimable(ids[i]) != 0) total += claim(ids[i]);
        }
    }

    // ═════════════════ close ═════════════════

    /// @notice Anyone, once the bond has ended or sold out; the project, any time. Stops buys, returns unsold tokens,
    ///         and puts the earning share into a ShadowBond (or sends it to the project if that isn't possible).
    ///         The liquidity step is separate: {lockLiquidity}.
    function close() external nonReentrant {
        if (closed) revert AlreadyClosed();
        bool ended = block.timestamp >= endTime || sold == _p.capacity;
        if (!ended && msg.sender != _p.project) revert NotEnded();
        closed = true;
        closedAt = uint64(block.timestamp);

        uint256 unsold = _p.capacity - sold;
        uint256 e = earnQuote;
        earnQuote = 0;
        bool noPoolShare = lpQuote == 0;
        if (noPoolShare) poolShareDone = true;

        factory.bondClosed(_p.token);

        IERC20 t = IERC20(_p.token);
        if (unsold != 0) t.safeTransfer(_p.project, unsold);
        if (noPoolShare && _p.poolSide != 0) t.safeTransfer(_p.project, _p.poolSide);
        bool inBond = e != 0 && _earn(e);
        emit Closed(msg.sender, unsold, e, inBond);
    }

    /// @notice The project or a Doggy Diamondz keeper adds the pool share as full-range liquidity in the token's v4
    ///         pool, at the pool's price, and locks the position in Lockz for the project. Refuses when the pool price
    ///         is outside [0.9×, 1.4×] of the bond's last price, outside the caller's sqrt-price window (at most 2% wide,
    ///         set from an off-chain fair price so a sandwich inside the band can't move it), or when the amounts used
    ///         are under the minimums.
    function lockLiquidity(
        uint160 minSqrtPriceX96,
        uint160 maxSqrtPriceX96,
        uint256 minTokenUsed,
        uint256 minQuoteUsed,
        uint256 deadline
    )
        external
        nonReentrant
        returns (uint256 positionId, address lock)
    {
        if (msg.sender != _p.project && !factory.hasRole(KEEPER_ROLE, msg.sender)) revert NotAllowed();
        if (!closed) revert NotClosed();
        if (poolShareDone) revert PoolShareAlreadyDone();
        poolShareDone = true;

        PoolKey memory key = poolKey();
        (uint160 sqrtP,,,) = IPoolManager(_c.poolManager).getSlot0(key.toId());
        if (sqrtP == 0) revert PoolNotInitialized();
        if (
            minSqrtPriceX96 == 0 || maxSqrtPriceX96 < minSqrtPriceX96
                || uint256(maxSqrtPriceX96) * BPS > uint256(minSqrtPriceX96) * (BPS + MAX_SQRT_WINDOW_BPS)
        ) revert BadWindow();
        if (sqrtP < minSqrtPriceX96 || sqrtP > maxSqrtPriceX96) revert OutsideWindow(sqrtP, minSqrtPriceX96, maxSqrtPriceX96);
        uint256 spot = _spotFromSqrt(sqrtP);
        uint256 avg = averagePaid();
        if (msg.sender != _p.project) {
            uint256 lo = Math.mulDiv(avg, BPS - KEEPER_LOCK_RANGE_BPS, BPS);
            uint256 hi = Math.mulDiv(avg, BPS + KEEPER_LOCK_RANGE_BPS, BPS);
            if (spot < lo || spot > hi) revert KeeperOutOfRange(spot, avg);
        }
        uint256 low = (avg * BAND_LOW_BPS) / BPS;
        uint256 high = (avg * BAND_HIGH_BPS) / BPS;
        if (spot < low || spot > high) revert OutOfBand(spot, low, high);

        bool tokenIs0 = _p.token < _c.quote;
        uint256 tokenAmt = _p.poolSide;
        uint256 quoteAmt = lpQuote;
        lpQuote = 0;
        (uint256 a0, uint256 a1) = tokenIs0 ? (tokenAmt, quoteAmt) : (quoteAmt, tokenAmt);

        int24 lower = TickMath.minUsableTick(key.tickSpacing);
        int24 upper = TickMath.maxUsableTick(key.tickSpacing);
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), a0, a1
        );
        if (liquidity == 0) revert ZeroLiquidity();

        IERC20 t = IERC20(_p.token);
        IERC20 q = IERC20(_c.quote);
        uint256 tBefore = t.balanceOf(address(this));
        uint256 qBefore = q.balanceOf(address(this));
        _approveForMint(t, tokenAmt);
        _approveForMint(q, quoteAmt);

        bytes memory actions = abi.encodePacked(MINT_POSITION, SETTLE_PAIR);
        bytes[] memory mp = new bytes[](2);
        address positionOwner = _p.hooks == address(0) ? address(factory) : address(this);
        mp[0] = abi.encode(key, lower, upper, uint256(liquidity), SafeCast.toUint128(a0), SafeCast.toUint128(a1), positionOwner, bytes(""));
        mp[1] = abi.encode(key.currency0, key.currency1);
        positionId = IV4PositionManager(_c.posm).nextTokenId();
        IV4PositionManager(_c.posm).modifyLiquidities(abi.encode(actions, mp), deadline);

        _clearMintApproval(t);
        _clearMintApproval(q);
        uint256 tokenUsed = tBefore - t.balanceOf(address(this));
        uint256 quoteUsed = qBefore - q.balanceOf(address(this));
        if (tokenUsed < minTokenUsed) revert Slippage(tokenUsed, minTokenUsed);
        if (quoteUsed < minQuoteUsed) revert Slippage(quoteUsed, minQuoteUsed);

        if (_p.hooks == address(0)) {
            lock = factory.lockPosition(positionId, _p.project, uint64(block.timestamp) + _p.lockDuration);
        } else {
            // Lockz takes no hooked positions: the bond itself holds it until the lock ends
            heldPositionId = positionId;
            heldUntil = uint64(block.timestamp) + _p.lockDuration;
            lock = address(this);
        }

        if (tokenAmt > tokenUsed) t.safeTransfer(_p.project, tokenAmt - tokenUsed);
        // any pool-share dollars the position didn't take go back to buyers, never to the project
        if (quoteAmt > quoteUsed) refundPool += quoteAmt - quoteUsed;
        emit LiquidityLocked(positionId, lock, tokenUsed, quoteUsed, spot);
    }

    /// @notice If the liquidity step hasn't happened 30 days after close, anyone can turn the pool share into refunds
    ///         for buyers (pro rata to tokens bought). The project gets back only its own pool-side tokens, so blocking
    ///         the liquidity step never pays the project.
    function refundPoolShare() external nonReentrant {
        if (!closed) revert NotClosed();
        if (poolShareDone) revert PoolShareAlreadyDone();
        if (block.timestamp < uint256(closedAt) + LP_GRACE) revert GraceNotOver();
        poolShareDone = true;
        uint256 qa = lpQuote;
        lpQuote = 0;
        refundPool += qa;
        if (_p.poolSide != 0) IERC20(_p.token).safeTransfer(_p.project, _p.poolSide);
        emit PoolShareRefunded(_p.poolSide, qa);
    }

    /// @notice What release `id`'s holder can take from the refund pool (once).
    function refundOf(uint256 id) public view returns (uint256) {
        if (refunded[id] || refundPool == 0 || sold == 0) return 0;
        return Math.mulDiv(refundPool, releases[id].amount, sold);
    }

    function claimRefund(uint256 id) external nonReentrant returns (uint256 amount) {
        address holder = ownerOf(id);
        if (!_isAuthorized(holder, msg.sender, id)) revert NotAllowed();
        amount = refundOf(id);
        if (amount == 0) revert NothingToRefund();
        refunded[id] = true;
        IERC20(_c.quote).safeTransfer(holder, amount);
        emit Refunded(id, holder, amount);
    }

    /// @notice Hooked pools: once the lock ends, the project takes the liquidity position the bond held.
    function releaseHeldPosition() external nonReentrant {
        if (msg.sender != _p.project) revert NotProject();
        if (heldPositionId == 0) revert NothingToRefund();
        if (block.timestamp < heldUntil) revert StillLocked(heldUntil);
        uint256 id = heldPositionId;
        heldPositionId = 0;
        IERC721(_c.posm).transferFrom(address(this), _p.project, id);
        emit HeldPositionReleased(id, _p.project);
    }

    /// @notice The project or a Doggy Diamondz pauser stops NEW buys. Claims, close and the pool share never pause.
    function setPaused(bool p) external {
        if (msg.sender != _p.project && !factory.hasRole(PAUSER_ROLE, msg.sender)) revert NotAllowed();
        paused = p;
        emit PausedSet(p);
    }

    // ═════════════════ internal ═════════════════

    function _earn(uint256 amount) internal returns (bool) {
        IERC20 q = IERC20(_c.quote);
        address b = _c.earnBond;
        if (b != address(0)) {
            try this.earnPreflight(b, amount) returns (bool ok) {
                if (ok) {
                    uint256 before = q.balanceOf(address(this));
                    q.forceApprove(b, amount);
                    try IShadowBond(b).issue(amount, _p.earnTerm, _p.project) {
                        q.forceApprove(b, 0);
                        uint256 pulled = before - q.balanceOf(address(this));
                        if (pulled < amount) q.safeTransfer(_p.project, amount - pulled);
                        return pulled != 0;
                    } catch {
                        q.forceApprove(b, 0);
                    }
                }
            } catch {}
        }
        q.safeTransfer(_p.project, amount);
        return false;
    }

    /// @dev External so a reverting or odd bond contract can't block close (called through try/catch above).
    function earnPreflight(address b, uint256 amount) external view returns (bool) {
        IShadowBond sb = IShadowBond(b);
        return sb.ASSET() == _c.quote && amount >= sb.minDeposit() && sb.isTerm(_p.earnTerm) && !sb.paused();
    }

    function _approveForMint(IERC20 token, uint256 amount) internal {
        token.forceApprove(_c.permit2, amount);
        IPermit2(_c.permit2).approve(address(token), _c.posm, SafeCast.toUint160(amount), uint48(block.timestamp));
    }

    function _clearMintApproval(IERC20 token) internal {
        IPermit2(_c.permit2).approve(address(token), _c.posm, 0, 0);
        token.forceApprove(_c.permit2, 0);
    }

    function _spotFromSqrt(uint160 sqrtP) internal view returns (uint256) {
        uint256 scale = one * WAD;
        if (_p.token < _c.quote) {
            // token is currency0: quote raw per token raw = sqrtP² / 2^192
            return Math.mulDiv(Math.mulDiv(sqrtP, sqrtP, Q96), scale, Q96);
        }
        // token is currency1: quote raw per token raw = 2^192 / sqrtP²
        return Math.mulDiv(Math.mulDiv(Q96, Q96, sqrtP), scale, sqrtP);
    }

    function _symbolOf(address token) internal view returns (string memory) {
        try IERC20Metadata(token).symbol() returns (string memory s) {
            return bytes(s).length == 0 || bytes(s).length > 16 ? "TOKEN" : s;
        } catch {
            return "TOKEN";
        }
    }
}

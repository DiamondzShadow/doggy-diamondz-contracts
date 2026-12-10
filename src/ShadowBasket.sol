// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";

/// @title ShadowBasket (V16)
/// @notice An index basket share token. One share = a pro-rata claim on every component held.
///
///  What changed vs V15 (why it can't break the same ways):
///   - **Mint and redeem are in-kind.** The basket never swaps on deposit or withdraw. Cash in/out
///     is a separate Zapper that swaps OUTSIDE this contract, so a failed swap can't strand funds.
///   - **Redeem is the hard floor (INV-1):** not pausable, no oracle, no keeper, no auction state.
///     A component whose transfer reverts can be forfeited via `skipMask` so the rest still exits.
///   - **Rebalancing is a Dutch auction (Reserve Index DTF / Symmetry pattern).** A launcher opens
///     "sell A, buy B" with a price that decays linearly from `startPrice` to `endPrice`. Anyone may
///     fill (UniswapX/CoW solvers, 0x RFQ makers, our own bot). No trusted swap target, no
///     keeper-supplied calldata. The price can never go below the Chainlink fair price minus
///     `maxDiscountBps` — checked at open AND again at every fill against the live oracle.
///   - **Only two outflow paths exist (INV-2):** `redeem` and `bid`. No rescue/sweep/execute.
///   - A component can be a yield-vault share (steakUSDG / Fluid fUSDC / Kamino-equivalent), so the
///     basket's stable sleeve earns with no adapter.
///
/// @custom:security-contact di0zchain@diamondzshadow.net
contract ShadowBasket is ERC20, AccessControl, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    // ───────── Roles ─────────
    bytes32 public constant REBALANCE_MANAGER_ROLE = keccak256("REBALANCE_MANAGER_ROLE");
    bytes32 public constant AUCTION_LAUNCHER_ROLE = keccak256("AUCTION_LAUNCHER_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    /// @notice May call allowlisted reward claims (`claimRewards`). Holds no funds, can't pick targets.
    bytes32 public constant REWARDS_ROLE = keccak256("REWARDS_ROLE");

    // ───────── Constants ─────────
    uint256 public constant BPS = 10_000;
    uint256 public constant PRICE_SCALE = 1e27; // auction prices: raw buy units per raw sell unit × 1e27
    uint256 public constant MAX_TOKENS = 20;
    uint256 public constant MAX_MINT_FEE_BPS = 500; // 5%
    uint256 public constant MAX_TVL_FEE_BPS = 1_000; // 10% / year
    uint256 public constant MAX_DISCOUNT_BPS = 1_000; // auctions never fill >10% under oracle
    uint256 public constant MIN_AUCTION_DURATION = 5 minutes;
    uint256 public constant MAX_AUCTION_DURATION = 7 days;
    uint256 public constant MAX_REBALANCE_TTL = 30 days;
    uint256 public constant DEAD_SHARES = 1_000;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 internal constant YEAR = 365 days;

    // ───────── Config ─────────
    IPriceOracle public oracle;
    address public feeRecipient;
    uint256 public mintFeeBps;
    uint256 public tvlFeeBps;
    uint256 public lastFeeAccrual;
    /// @notice Minimum USD value (1e18) per mint — keeps dust deposits from costing more in gas and
    ///         fees than they're worth. Default $4.50: the advertised minimum is $5, and this check
    ///         runs on the value of the component tokens that actually arrive, after a zap has paid
    ///         the mint fee and swap cost ($5 in landed as $4.75 in the 11-28 fork test). A floor of
    ///         exactly $5 would revert the $5 deposit. Mint only; redeem is never gated.
    uint256 public minMintUsd = 4.5e18;

    // ───────── Holdings ─────────
    address[] internal _tokens;
    mapping(address => bool) public isComponent;

    // ───────── Rebalance / auction ─────────
    struct Rebalance {
        uint64 nonce;
        uint64 deadline;
        uint16 maxDiscountBps;
        uint16 maxAuctionBps; // per-auction size cap as a share of NAV
    }

    struct Auction {
        address sell;
        address buy;
        uint256 sellRemaining;
        uint256 startPrice;
        uint256 endPrice;
        uint64 start;
        uint64 end;
        uint64 rebalanceNonce;
    }

    Rebalance public rebalance;
    mapping(address token => uint256) internal _targetBps;
    mapping(address token => uint64) internal _targetNonce;
    /// Several auctions can run at once (one per token being sold), so a rebalance that needs several sells does
    /// not queue them one after another. `auctionCount` is the id of the latest one opened.
    uint256 public constant MAX_LIVE_AUCTIONS = 8;
    mapping(uint256 id => Auction) internal _auctions;
    uint256[] internal _liveIds; // ids that may still be live; pruned when a new auction opens
    uint256 public auctionCount;

    // ───────── Incentive rewards ─────────
    /// @notice (reward contract, function selector) pairs the Safe allows `claimRewards` to call.
    mapping(address source => mapping(bytes4 selector => bool)) public isRewardCall;

    // ───────── Events ─────────
    event Seeded(address indexed receiver, uint256 shares);
    event RewardCallSet(address indexed source, bytes4 selector, bool ok);
    event RewardsClaimed(address indexed source, bytes4 selector, uint256 componentsAdded);
    event Minted(address indexed payer, address indexed receiver, uint256 shares, uint256 feeShares, uint256[] amounts);
    event Redeemed(address indexed owner, address indexed receiver, uint256 shares, uint256[] amounts, uint256 skipMask);
    event FeesAccrued(uint256 feeShares);
    event ComponentAdded(address indexed token);
    event ComponentRemoved(address indexed token);
    event RebalanceStarted(uint64 indexed nonce, address[] tokens, uint256[] weightsBps, uint64 deadline);
    event RebalanceEnded(uint64 indexed nonce);
    event AuctionOpened(
        uint256 indexed id, address indexed sell, address indexed buy, uint256 sellAmount, uint256 startPrice, uint256 endPrice, uint64 end
    );
    event AuctionClosed(uint256 indexed id);
    event Bid(uint256 indexed id, address indexed bidder, uint256 sellAmount, uint256 buyAmount, uint256 price);
    event OracleSet(address oracle);
    event FeesSet(uint256 mintFeeBps, uint256 tvlFeeBps);
    event FeeRecipientSet(address recipient);
    event MinMintSet(uint256 usd1e18);

    // ───────── Errors ─────────
    error ZeroAddress();
    error ZeroAmount();
    error AlreadySeeded();
    error NotSeeded();
    error LengthMismatch();
    error BasketChanged();
    error TooManyTokens();
    error DuplicateToken(address token);
    error SlippageExceeded(address token, uint256 amount, uint256 bound);
    error FeeOnTransfer(address token);
    error FeeTooHigh();
    error BadRewardCall(address source, bytes4 selector);
    error ComponentOutflow(address token);
    error BadWeights();
    error NoPrice(address token);
    error NoActiveRebalance();
    error AuctionLive();
    error TooManyAuctions();
    error NoLiveAuction();
    error BadAuction();
    error NotOverweight(address token);
    error NotUnderweight(address token);
    error AuctionTooBig(uint256 amount, uint256 cap);
    error PriceBelowFloor(uint256 price, uint256 floor);
    error BelowMinimumEntry(uint256 usd1e18, uint256 min);

    constructor(
        string memory name_,
        string memory symbol_,
        address admin,
        address oracle_,
        address feeRecipient_,
        uint256 mintFeeBps_,
        uint256 tvlFeeBps_
    ) ERC20(name_, symbol_) {
        if (admin == address(0) || oracle_ == address(0) || feeRecipient_ == address(0)) revert ZeroAddress();
        if (mintFeeBps_ > MAX_MINT_FEE_BPS || tvlFeeBps_ > MAX_TVL_FEE_BPS) revert FeeTooHigh();
        oracle = IPriceOracle(oracle_);
        feeRecipient = feeRecipient_;
        mintFeeBps = mintFeeBps_;
        tvlFeeBps = tvlFeeBps_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    // ═════════════════════════════════════════════════════════════════════
    //  Views
    // ═════════════════════════════════════════════════════════════════════

    function tokens() external view returns (address[] memory) {
        return _tokens;
    }

    function targetBps(address token) public view returns (uint256) {
        return _targetNonce[token] == rebalance.nonce && rebalance.nonce != 0 ? _targetBps[token] : 0;
    }

    /// @notice Shares supply including fees that would accrue if touched now.
    function totalSupplyWithFees() public view returns (uint256) {
        return totalSupply() + _pendingFeeShares();
    }

    /// @notice Component amounts required to mint `shares` (rounded UP — favours the basket).
    function previewMint(uint256 shares) public view returns (address[] memory toks, uint256[] memory amounts) {
        uint256 supply = totalSupplyWithFees();
        if (supply == 0) revert NotSeeded();
        toks = _tokens;
        amounts = new uint256[](toks.length);
        for (uint256 i; i < toks.length; ++i) {
            amounts[i] = Math.mulDiv(IERC20(toks[i]).balanceOf(address(this)), shares, supply, Math.Rounding.Ceil);
        }
    }

    /// @notice Component amounts returned for `shares` (rounded DOWN — favours the basket).
    function previewRedeem(uint256 shares) public view returns (address[] memory toks, uint256[] memory amounts) {
        uint256 supply = totalSupplyWithFees();
        toks = _tokens;
        amounts = new uint256[](toks.length);
        if (supply == 0) return (toks, amounts);
        for (uint256 i; i < toks.length; ++i) {
            amounts[i] = Math.mulDiv(IERC20(toks[i]).balanceOf(address(this)), shares, supply);
        }
    }

    /// @notice USD NAV (1e18) from the oracle. Informational + auction sizing only; mint/redeem
    ///         never depend on it.
    function totalValue() public view returns (uint256 nav) {
        for (uint256 i; i < _tokens.length; ++i) {
            nav += oracle.valueOf(_tokens[i], IERC20(_tokens[i]).balanceOf(address(this)));
        }
    }

    /// @notice The latest auction opened (the only one, for a caller that opens one at a time).
    function auction()
        external
        view
        returns (address sell, address buy, uint256 sellRemaining, uint256 startPrice, uint256 endPrice, uint64 start, uint64 end, uint64 rebalanceNonce)
    {
        Auction memory a = _auctions[auctionCount];
        return (a.sell, a.buy, a.sellRemaining, a.startPrice, a.endPrice, a.start, a.end, a.rebalanceNonce);
    }

    function auctionOf(uint256 id) external view returns (Auction memory) {
        return _auctions[id];
    }

    /// @notice Ids of the auctions that can be bid on right now.
    function liveAuctions() external view returns (uint256[] memory ids) {
        uint256 n = _liveIds.length;
        ids = new uint256[](n);
        uint256 k;
        for (uint256 i; i < n; ++i) {
            if (auctionLive(_liveIds[i])) ids[k++] = _liveIds[i];
        }
        assembly {
            mstore(ids, k)
        }
    }

    /// @notice Price of the latest auction opened (raw buy per raw sell × 1e27).
    function currentPrice() public view returns (uint256) {
        return currentPrice(auctionCount);
    }

    /// @notice Current price of auction `id` (raw buy per raw sell × 1e27), linear decay start → end.
    function currentPrice(uint256 id) public view returns (uint256) {
        Auction memory a = _auctions[id];
        if (block.timestamp <= a.start) return a.startPrice;
        if (block.timestamp >= a.end) return a.endPrice;
        uint256 elapsed = block.timestamp - a.start;
        return a.startPrice - Math.mulDiv(a.startPrice - a.endPrice, elapsed, a.end - a.start);
    }

    /// @notice Oracle fair price: raw `buy` units per raw `sell` unit × 1e27.
    function fairPrice(address sell, address buy) public view returns (uint256) {
        uint256 pSell = oracle.price(sell);
        uint256 pBuy = oracle.price(buy);
        uint8 dSell = IERC20Metadata(sell).decimals();
        uint8 dBuy = IERC20Metadata(buy).decimals();
        // (pSell / 10^dSell) / (pBuy / 10^dBuy) × 1e27
        return Math.mulDiv(pSell * 10 ** dBuy, PRICE_SCALE, pBuy * 10 ** dSell);
    }

    /// @notice Is any auction open for bids?
    function auctionLive() public view returns (bool) {
        uint256 n = _liveIds.length;
        for (uint256 i; i < n; ++i) {
            if (auctionLive(_liveIds[i])) return true;
        }
        return false;
    }

    function auctionLive(uint256 id) public view returns (bool) {
        Auction memory a = _auctions[id];
        return a.sellRemaining != 0 && a.rebalanceNonce == rebalance.nonce && block.timestamp >= a.start
            && block.timestamp <= a.end && block.timestamp <= rebalance.deadline;
    }

    /// Close every auction of the rebalance being replaced or ended.
    function _closeAll() internal {
        uint256 n = _liveIds.length;
        for (uint256 i; i < n; ++i) {
            uint256 id = _liveIds[i];
            if (_auctions[id].sellRemaining != 0) emit AuctionClosed(id);
            delete _auctions[id];
        }
        delete _liveIds;
    }

    /// Forget ids that can no longer be bid on (filled, expired, closed), so they stop counting.
    function _prune() internal {
        uint256 i = _liveIds.length;
        while (i != 0) {
            --i;
            if (!auctionLive(_liveIds[i])) {
                _liveIds[i] = _liveIds[_liveIds.length - 1];
                _liveIds.pop();
            }
        }
    }

    // ═════════════════════════════════════════════════════════════════════
    //  Seed / mint / redeem
    // ═════════════════════════════════════════════════════════════════════

    /// @notice One-time initial deposit. `DEAD_SHARES` go to 0xdead so supply can never return to a
    ///         tiny value (share-inflation guard).
    function seed(address[] calldata toks, uint256[] calldata amounts, uint256 shares, address receiver)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
        nonReentrant
    {
        if (totalSupply() != 0) revert AlreadySeeded();
        if (toks.length != amounts.length) revert LengthMismatch();
        if (toks.length == 0 || toks.length > MAX_TOKENS) revert TooManyTokens();
        if (receiver == address(0)) revert ZeroAddress();
        if (shares <= DEAD_SHARES) revert ZeroAmount();
        for (uint256 i; i < toks.length; ++i) {
            if (amounts[i] == 0) revert ZeroAmount();
            if (!oracle.hasPrice(toks[i])) revert NoPrice(toks[i]);
            if (isComponent[toks[i]]) revert DuplicateToken(toks[i]);
            _addComponent(toks[i]);
            _pull(toks[i], msg.sender, amounts[i]);
        }
        lastFeeAccrual = block.timestamp;
        _mint(DEAD, DEAD_SHARES);
        _mint(receiver, shares - DEAD_SHARES);
        emit Seeded(receiver, shares);
    }

    /// @notice Mint `shares` by depositing every component pro-rata.
    /// @param expectedTokens must equal `tokens()` — protects against the component list changing
    ///        between quote and execution (a rebalance can add/remove components).
    /// @param maxAmounts per-component ceiling, aligned with `expectedTokens`.
    function mint(uint256 shares, address receiver, address[] calldata expectedTokens, uint256[] calldata maxAmounts)
        external
        nonReentrant
        whenNotPaused
        returns (uint256[] memory amounts)
    {
        if (shares == 0) revert ZeroAmount();
        if (receiver == address(0)) revert ZeroAddress();
        _checkExpected(expectedTokens);
        if (maxAmounts.length != expectedTokens.length) revert LengthMismatch();
        _accrueFees();

        address[] memory toks;
        (toks, amounts) = previewMint(shares);
        uint256 usd;
        for (uint256 i; i < toks.length; ++i) {
            if (amounts[i] > maxAmounts[i]) revert SlippageExceeded(toks[i], amounts[i], maxAmounts[i]);
            if (minMintUsd != 0) usd += oracle.valueOf(toks[i], amounts[i]);
        }
        if (usd < minMintUsd) revert BelowMinimumEntry(usd, minMintUsd);
        for (uint256 i; i < toks.length; ++i) {
            if (amounts[i] != 0) _pull(toks[i], msg.sender, amounts[i]);
        }

        uint256 feeShares = Math.mulDiv(shares, mintFeeBps, BPS);
        if (feeShares != 0) _mint(feeRecipient, feeShares);
        _mint(receiver, shares - feeShares);
        emit Minted(msg.sender, receiver, shares, feeShares, amounts);
    }

    /// @notice Burn `shares` for a pro-rata slice of every component. NEVER pausable (INV-1).
    /// @param minAmounts empty = no check; otherwise aligned with `tokens()`.
    /// @param skipMask bit i set ⇒ forfeit component i (left for remaining holders). Escape hatch
    ///        for a component whose transfer reverts (blocklist, paused token).
    function redeem(uint256 shares, address receiver, uint256[] calldata minAmounts, uint256 skipMask)
        external
        nonReentrant
        returns (uint256[] memory amounts)
    {
        if (shares == 0) revert ZeroAmount();
        if (receiver == address(0)) revert ZeroAddress();
        _accrueFees();

        address[] memory toks;
        (toks, amounts) = previewRedeem(shares);
        if (minAmounts.length != 0 && minAmounts.length != toks.length) revert LengthMismatch();
        _burn(msg.sender, shares);

        for (uint256 i; i < toks.length; ++i) {
            if (skipMask & (1 << i) != 0) {
                amounts[i] = 0;
                continue;
            }
            if (minAmounts.length != 0 && amounts[i] < minAmounts[i]) {
                revert SlippageExceeded(toks[i], amounts[i], minAmounts[i]);
            }
            if (amounts[i] != 0) IERC20(toks[i]).safeTransfer(receiver, amounts[i]);
        }
        emit Redeemed(msg.sender, receiver, shares, amounts, skipMask);
    }

    function accrueFees() external {
        _accrueFees();
    }

    // ═════════════════════════════════════════════════════════════════════
    //  Rebalance (Dutch auctions)
    // ═════════════════════════════════════════════════════════════════════

    /// @notice Set new target weights (by USD value). Components not listed are targeted at 0 and
    ///         become sellable. Supersedes any previous rebalance and its auction.
    function startRebalance(
        address[] calldata toks,
        uint256[] calldata weightsBps,
        uint64 ttl,
        uint16 maxDiscountBps,
        uint16 maxAuctionBps
    ) external onlyRole(REBALANCE_MANAGER_ROLE) {
        if (toks.length != weightsBps.length) revert LengthMismatch();
        if (toks.length == 0 || toks.length > MAX_TOKENS) revert TooManyTokens();
        if (ttl == 0 || ttl > MAX_REBALANCE_TTL) revert BadAuction();
        if (maxDiscountBps == 0 || maxDiscountBps > MAX_DISCOUNT_BPS) revert BadAuction();
        if (maxAuctionBps == 0 || maxAuctionBps > BPS) revert BadAuction();

        uint64 nonce = rebalance.nonce + 1;
        uint256 sum;
        for (uint256 i; i < toks.length; ++i) {
            if (!oracle.hasPrice(toks[i])) revert NoPrice(toks[i]);
            if (_targetNonce[toks[i]] == nonce) revert DuplicateToken(toks[i]);
            _targetNonce[toks[i]] = nonce;
            _targetBps[toks[i]] = weightsBps[i];
            sum += weightsBps[i];
        }
        if (sum != BPS) revert BadWeights();

        rebalance = Rebalance(nonce, uint64(block.timestamp) + ttl, maxDiscountBps, maxAuctionBps);
        _closeAll();
        emit RebalanceStarted(nonce, toks, weightsBps, rebalance.deadline);
    }

    function endRebalance() external onlyRole(REBALANCE_MANAGER_ROLE) {
        rebalance.deadline = uint64(block.timestamp);
        _closeAll();
        emit RebalanceEnded(rebalance.nonce);
    }

    /// @notice Open a Dutch auction selling an overweight component for an underweight one.
    ///         Size is capped by: sell excess, buy deficit, and `maxAuctionBps` of NAV.
    ///         `endPrice` (the auction floor) must be ≥ oracle fair × (1 − maxDiscount).
    function openAuction(address sell, address buy, uint256 sellAmount, uint256 startPrice, uint256 endPrice, uint64 duration)
        external
        onlyRole(AUCTION_LAUNCHER_ROLE)
        whenNotPaused
        returns (uint256 id)
    {
        Rebalance memory r = rebalance;
        if (r.nonce == 0 || block.timestamp >= r.deadline) revert NoActiveRebalance();
        if (sell == buy || !isComponent[sell] || sellAmount == 0) revert BadAuction();
        // Auctions run side by side, one per token being sold. A token cannot be sold twice at once, nor be
        // sold in one auction and bought in another. What other live auctions will still deliver into `buy`
        // counts against its deficit, so together they cannot overfill it.
        _prune();
        if (_liveIds.length >= MAX_LIVE_AUCTIONS) revert TooManyAuctions();
        uint256 pendingBuyValue;
        for (uint256 i; i < _liveIds.length; ++i) {
            Auction storage l = _auctions[_liveIds[i]];
            if (l.sell == sell || l.buy == sell || l.sell == buy) revert AuctionLive();
            if (l.buy == buy) pendingBuyValue += oracle.valueOf(l.sell, l.sellRemaining);
        }
        if (duration < MIN_AUCTION_DURATION || duration > MAX_AUCTION_DURATION) revert BadAuction();
        if (endPrice == 0 || startPrice < endPrice) revert BadAuction();
        uint256 buyTarget = targetBps(buy);
        if (buyTarget == 0) revert NotUnderweight(buy);

        uint256 nav = totalValue();
        uint256 sellBal = IERC20(sell).balanceOf(address(this));
        uint256 sellValue = oracle.valueOf(sell, sellBal);
        uint256 buyValue = isComponent[buy] ? oracle.valueOf(buy, IERC20(buy).balanceOf(address(this))) : 0;
        uint256 sellTargetValue = Math.mulDiv(nav, targetBps(sell), BPS);
        uint256 buyTargetValue = Math.mulDiv(nav, buyTarget, BPS);
        if (sellValue <= sellTargetValue) revert NotOverweight(sell);
        if (buyValue + pendingBuyValue >= buyTargetValue) revert NotUnderweight(buy);

        // Exiting a component (target 0): sell it all, capped only by the per-auction size limit —
        // the buy-side deficit is computed from rounded NAV and would strand dust. Any small buy-side
        // overshoot is corrected by a later auction. Otherwise cap by excess AND deficit.
        uint256 capValue = targetBps(sell) == 0
            ? sellValue
            : Math.min(sellValue - sellTargetValue, buyTargetValue - buyValue - pendingBuyValue);
        capValue = Math.min(capValue, Math.mulDiv(nav, r.maxAuctionBps, BPS));
        // When the whole balance is sellable (target 0 and no tighter cap) allow exactly the balance —
        // value→amount rounding would otherwise strand 1 wei of dust and the component could never
        // be fully exited.
        uint256 capAmount = capValue == sellValue ? sellBal : Math.mulDiv(sellBal, capValue, sellValue);
        if (sellAmount > capAmount) revert AuctionTooBig(sellAmount, capAmount);

        uint256 floor = _floor(sell, buy, r.maxDiscountBps);
        if (endPrice < floor) revert PriceBelowFloor(endPrice, floor);

        id = ++auctionCount;
        uint64 end = uint64(block.timestamp) + duration;
        if (end > r.deadline) end = r.deadline;
        _auctions[id] = Auction(sell, buy, sellAmount, startPrice, endPrice, uint64(block.timestamp), end, r.nonce);
        _liveIds.push(id);
        emit AuctionOpened(id, sell, buy, sellAmount, startPrice, endPrice, end);
    }

    /// @notice Close the latest auction opened.
    function closeAuction() external {
        closeAuction(auctionCount);
    }

    function closeAuction(uint256 id) public {
        if (!hasRole(AUCTION_LAUNCHER_ROLE, msg.sender) && !hasRole(REBALANCE_MANAGER_ROLE, msg.sender)) {
            revert AccessControlUnauthorizedAccount(msg.sender, AUCTION_LAUNCHER_ROLE);
        }
        if (_auctions[id].sellRemaining == 0) revert NoLiveAuction();
        delete _auctions[id];
        _prune();
        emit AuctionClosed(id);
    }

    /// @notice Fill (part of) the latest auction opened.
    function bid(uint256 sellAmount, uint256 maxBuyAmount) external returns (uint256 buyAmount) {
        return bid(auctionCount, sellAmount, maxBuyAmount);
    }

    /// @notice Fill (part of) auction `id`: pay `buy` token at the current price, receive `sell`.
    ///         Re-checks the LIVE oracle floor, so a price move during the auction can't be exploited.
    function bid(uint256 id, uint256 sellAmount, uint256 maxBuyAmount) public nonReentrant whenNotPaused returns (uint256 buyAmount) {
        if (!auctionLive(id)) revert NoLiveAuction();
        Auction storage a = _auctions[id];
        if (sellAmount == 0 || sellAmount > a.sellRemaining) revert BadAuction();

        uint256 p = currentPrice(id);
        uint256 floor = _floor(a.sell, a.buy, rebalance.maxDiscountBps);
        if (p < floor) revert PriceBelowFloor(p, floor);

        buyAmount = Math.mulDiv(sellAmount, p, PRICE_SCALE, Math.Rounding.Ceil);
        if (buyAmount == 0) revert ZeroAmount();
        if (buyAmount > maxBuyAmount) revert SlippageExceeded(a.buy, buyAmount, maxBuyAmount);

        address sell = a.sell;
        address buy = a.buy;
        a.sellRemaining -= sellAmount;

        if (!isComponent[buy]) {
            if (_tokens.length >= MAX_TOKENS) revert TooManyTokens();
            _addComponent(buy);
        }
        _pull(buy, msg.sender, buyAmount);
        IERC20(sell).safeTransfer(msg.sender, sellAmount);
        if (IERC20(sell).balanceOf(address(this)) == 0 && targetBps(sell) == 0) _removeComponent(sell);

        emit Bid(id, msg.sender, sellAmount, buyAmount, p);
    }

    // ═════════════════════════════════════════════════════════════════════
    //  Incentive rewards (Merkl, Morpho URD, protocol incentives)
    // ═════════════════════════════════════════════════════════════════════
    //
    //  Vault yield (ERC-4626 share price), GMX fees and Robinhood stock dividends (ERC-8056 multiplier)
    //  already accrue inside the component's value. Incentive programs instead pay the *holder* —
    //  this basket — and require the holder itself to call `claim` (Merkl only lets `msg.sender == user`
    //  claim without an operator). `claimRewards` makes that call.
    //
    //  Safety: the Safe allowlists exact (contract, function) pairs; token approve/transfer selectors can
    //  never be allowlisted; the call carries no ETH; and every component balance is checked to be
    //  unchanged-or-higher afterwards. A claimed token is listed as a target-0 component, so it counts in
    //  NAV and in-kind redeem at once and the next rebalance auctions it into the target mix.

    function setRewardCall(address source, bytes4 selector, bool ok) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (ok) {
            if (source == address(0) || source.code.length == 0) revert BadRewardCall(source, selector);
            if (source == address(this) || source == address(oracle) || isComponent[source]) {
                revert BadRewardCall(source, selector);
            }
            if (_isTokenAuthSelector(selector)) revert BadRewardCall(source, selector);
        }
        isRewardCall[source][selector] = ok;
        emit RewardCallSet(source, selector, ok);
    }

    /// @param source        allowlisted reward contract (e.g. Merkl Distributor)
    /// @param data          full calldata; its selector must be allowlisted for `source`
    /// @param rewardTokens  tokens the claim may pay out; any with a balance that are not yet components
    ///                      are added as target-0 components (each needs an oracle price)
    function claimRewards(address source, bytes calldata data, address[] calldata rewardTokens)
        external
        onlyRole(REWARDS_ROLE)
        nonReentrant
        returns (uint256 added)
    {
        if (data.length < 4) revert BadRewardCall(source, bytes4(0));
        bytes4 selector = bytes4(data[:4]);
        if (!isRewardCall[source][selector] || isComponent[source]) revert BadRewardCall(source, selector);

        uint256 n = _tokens.length;
        address[] memory toks = _tokens;
        uint256[] memory before = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            before[i] = IERC20(toks[i]).balanceOf(address(this));
        }

        Address.functionCall(source, data);

        for (uint256 i; i < n; ++i) {
            if (IERC20(toks[i]).balanceOf(address(this)) < before[i]) revert ComponentOutflow(toks[i]);
        }

        for (uint256 i; i < rewardTokens.length; ++i) {
            address r = rewardTokens[i];
            if (isComponent[r] || IERC20(r).balanceOf(address(this)) == 0) continue;
            if (r == address(this)) revert BadRewardCall(source, selector);
            if (!oracle.hasPrice(r)) revert NoPrice(r);
            if (_tokens.length >= MAX_TOKENS) revert TooManyTokens();
            _addComponent(r);
            ++added;
        }
        emit RewardsClaimed(source, selector, added);
    }

    /// @dev ERC-20 / ERC-2612 / ERC-721 functions that grant or move funds. Never allowlistable.
    function _isTokenAuthSelector(bytes4 s) internal pure returns (bool) {
        return s == IERC20.approve.selector || s == IERC20.transfer.selector || s == IERC20.transferFrom.selector
            || s == bytes4(keccak256("increaseAllowance(address,uint256)"))
            || s == bytes4(keccak256("permit(address,address,uint256,uint256,uint8,bytes32,bytes32)"))
            || s == bytes4(keccak256("setApprovalForAll(address,bool)"))
            || s == bytes4(keccak256("safeTransferFrom(address,address,uint256)"))
            || s == bytes4(keccak256("safeTransferFrom(address,address,uint256,bytes)"));
    }

    // ═════════════════════════════════════════════════════════════════════
    //  Admin
    // ═════════════════════════════════════════════════════════════════════

    function setOracle(address oracle_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (oracle_ == address(0)) revert ZeroAddress();
        oracle = IPriceOracle(oracle_);
        emit OracleSet(oracle_);
    }

    function setFees(uint256 mintFeeBps_, uint256 tvlFeeBps_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (mintFeeBps_ > MAX_MINT_FEE_BPS || tvlFeeBps_ > MAX_TVL_FEE_BPS) revert FeeTooHigh();
        _accrueFees();
        mintFeeBps = mintFeeBps_;
        tvlFeeBps = tvlFeeBps_;
        emit FeesSet(mintFeeBps_, tvlFeeBps_);
    }

    function setFeeRecipient(address r) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (r == address(0)) revert ZeroAddress();
        _accrueFees();
        feeRecipient = r;
        emit FeeRecipientSet(r);
    }

    /// @notice 0 disables the minimum (and the mint-time oracle read).
    function setMinMintUsd(uint256 usd1e18) external onlyRole(DEFAULT_ADMIN_ROLE) {
        minMintUsd = usd1e18;
        emit MinMintSet(usd1e18);
    }

    /// @notice Pauses mint + auctions only. Redeem is unaffected by design.
    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    // ═════════════════════════════════════════════════════════════════════
    //  Internal
    // ═════════════════════════════════════════════════════════════════════

    function _floor(address sell, address buy, uint256 maxDiscountBps) internal view returns (uint256) {
        return Math.mulDiv(fairPrice(sell, buy), BPS - maxDiscountBps, BPS, Math.Rounding.Ceil);
    }

    function _pendingFeeShares() internal view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0 || tvlFeeBps == 0 || block.timestamp <= lastFeeAccrual) return 0;
        return Math.mulDiv(supply, tvlFeeBps * (block.timestamp - lastFeeAccrual), YEAR * BPS);
    }

    function _accrueFees() internal {
        uint256 fee = _pendingFeeShares();
        lastFeeAccrual = block.timestamp;
        if (fee != 0) {
            _mint(feeRecipient, fee);
            emit FeesAccrued(fee);
        }
    }

    function _pull(address token, address from, uint256 amount) internal {
        uint256 before = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(from, address(this), amount);
        if (IERC20(token).balanceOf(address(this)) - before != amount) revert FeeOnTransfer(token);
    }

    function _checkExpected(address[] calldata expected) internal view {
        uint256 n = _tokens.length;
        if (expected.length != n) revert BasketChanged();
        for (uint256 i; i < n; ++i) {
            if (expected[i] != _tokens[i]) revert BasketChanged();
        }
    }

    function _addComponent(address token) internal {
        if (token == address(0)) revert ZeroAddress();
        if (token == address(this)) revert BadAuction();
        isComponent[token] = true;
        _tokens.push(token);
        emit ComponentAdded(token);
    }

    /// @dev Order-preserving removal so `tokens()` indices shift predictably (skipMask/minAmounts
    ///      callers re-read `tokens()`; mint callers are protected by `expectedTokens`).
    function _removeComponent(address token) internal {
        uint256 n = _tokens.length;
        for (uint256 i; i < n; ++i) {
            if (_tokens[i] == token) {
                for (uint256 j = i; j + 1 < n; ++j) {
                    _tokens[j] = _tokens[j + 1];
                }
                _tokens.pop();
                isComponent[token] = false;
                emit ComponentRemoved(token);
                return;
            }
        }
    }
}

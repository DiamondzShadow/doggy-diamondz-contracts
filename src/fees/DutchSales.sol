// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPriceOracle} from "../interfaces/IPriceOracle.sol";

interface IShadowBasketRedeem {
    function redeem(uint256 shares, address receiver, uint256[] calldata minAmounts, uint256 skipMask)
        external
        returns (uint256[] memory);
}

interface IERC4626Redeem {
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256);
}

/// @title DutchSales
/// @notice Shared fee-normalisation logic for SdmSeederV4 and FeeForwarders:
///         - permissionless in-kind harvest of basket / ERC-4626 fee shares;
///         - Dutch auctions selling any fee token for QUOTE, priced from Chainlink and floored at
///           `fair × (1 − maxSaleDiscountBps)`, re-checked at every fill. No trusted swap calldata.
abstract contract DutchSales is AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint256 public constant PRICE_SCALE = 1e27;
    uint256 public constant MAX_DISCOUNT_BPS = 1_000;

    address public immutable QUOTE;
    IPriceOracle public oracle;
    uint16 public maxSaleDiscountBps = 200;

    struct Sale {
        uint256 remaining;
        uint256 startPrice; // raw QUOTE per raw token × 1e27
        uint256 endPrice;
        uint64 start;
        uint64 end;
    }

    mapping(address token => Sale) public sales;

    event Harvested(address indexed source, uint256 shares);
    event SaleOpened(address indexed token, uint256 amount, uint256 startPrice, uint256 endPrice, uint64 end);
    event SaleFilled(address indexed token, address indexed buyer, uint256 amount, uint256 quotePaid);
    event OracleSet(address oracle);
    event SaleDiscountSet(uint16 bps);

    error ZeroAddress();
    error ZeroAmount();
    error BadParams();
    error NotSellable(address token);
    error SaleLive(address token);
    error NoSale(address token);
    error PriceBelowFloor(uint256 price, uint256 floor);
    error Slippage(uint256 amount, uint256 bound);

    constructor(address admin, address quote, address oracle_) {
        if (admin == address(0) || quote == address(0) || oracle_ == address(0)) revert ZeroAddress();
        QUOTE = quote;
        oracle = IPriceOracle(oracle_);
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    /// @dev Role allowed to open sales (and run the contract's main operation).
    function _operatorRole() internal view virtual returns (bytes32);

    /// @dev Tokens that must never be auctioned (QUOTE always; SDM for the seeder).
    function _sellable(address token) internal view virtual returns (bool) {
        return token != QUOTE;
    }

    // ───────── intake (permissionless) ─────────

    function harvestBasket(address basket, uint256 shares) external nonReentrant {
        if (shares == 0) revert ZeroAmount();
        IShadowBasketRedeem(basket).redeem(shares, address(this), new uint256[](0), 0);
        emit Harvested(basket, shares);
    }

    function harvestVault(address vault, uint256 shares) external nonReentrant {
        if (shares == 0) revert ZeroAmount();
        IERC4626Redeem(vault).redeem(shares, address(this), address(this));
        emit Harvested(vault, shares);
    }

    // ───────── Dutch auction ─────────

    function openSale(address token, uint256 amount, uint256 startPrice, uint256 endPrice, uint64 duration)
        external
        onlyRole(_operatorRole())
    {
        if (!_sellable(token)) revert NotSellable(token);
        if (amount == 0 || amount > IERC20(token).balanceOf(address(this))) revert ZeroAmount();
        if (endPrice == 0 || startPrice < endPrice || duration < 5 minutes || duration > 7 days) revert BadParams();
        Sale memory s = sales[token];
        if (s.remaining != 0 && block.timestamp <= s.end) revert SaleLive(token);
        uint256 floor = saleFloor(token);
        if (endPrice < floor) revert PriceBelowFloor(endPrice, floor);
        uint64 end = uint64(block.timestamp) + duration;
        sales[token] = Sale(amount, startPrice, endPrice, uint64(block.timestamp), end);
        emit SaleOpened(token, amount, startPrice, endPrice, end);
    }

    function salePrice(address token) public view returns (uint256) {
        Sale memory s = sales[token];
        if (block.timestamp <= s.start) return s.startPrice;
        if (block.timestamp >= s.end) return s.endPrice;
        return s.startPrice - Math.mulDiv(s.startPrice - s.endPrice, block.timestamp - s.start, s.end - s.start);
    }

    /// @notice Oracle fair QUOTE-per-token (raw, ×1e27) less the max discount.
    function saleFloor(address token) public view returns (uint256) {
        uint256 fair = Math.mulDiv(
            oracle.price(token) * 10 ** IERC20Metadata(QUOTE).decimals(),
            PRICE_SCALE,
            oracle.price(QUOTE) * 10 ** IERC20Metadata(token).decimals()
        );
        return Math.mulDiv(fair, BPS - maxSaleDiscountBps, BPS, Math.Rounding.Ceil);
    }

    function buy(address token, uint256 amount, uint256 maxQuote) external nonReentrant returns (uint256 quoteIn) {
        Sale storage s = sales[token];
        if (s.remaining == 0 || block.timestamp > s.end || block.timestamp < s.start) revert NoSale(token);
        if (amount == 0 || amount > s.remaining) revert ZeroAmount();
        uint256 p = salePrice(token);
        uint256 floor = saleFloor(token);
        if (p < floor) revert PriceBelowFloor(p, floor);
        quoteIn = Math.mulDiv(amount, p, PRICE_SCALE, Math.Rounding.Ceil);
        if (quoteIn == 0) revert ZeroAmount();
        if (quoteIn > maxQuote) revert Slippage(quoteIn, maxQuote);
        s.remaining -= amount;
        uint256 before = IERC20(QUOTE).balanceOf(address(this));
        IERC20(QUOTE).safeTransferFrom(msg.sender, address(this), quoteIn);
        if (IERC20(QUOTE).balanceOf(address(this)) - before != quoteIn) revert Slippage(0, quoteIn);
        IERC20(token).safeTransfer(msg.sender, amount);
        emit SaleFilled(token, msg.sender, amount, quoteIn);
    }

    // ───────── admin ─────────

    function setOracle(address o) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (o == address(0)) revert ZeroAddress();
        oracle = IPriceOracle(o);
        emit OracleSet(o);
    }

    function setSaleDiscount(uint16 bps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (bps == 0 || bps > MAX_DISCOUNT_BPS) revert BadParams();
        maxSaleDiscountBps = bps;
        emit SaleDiscountSet(bps);
    }
}

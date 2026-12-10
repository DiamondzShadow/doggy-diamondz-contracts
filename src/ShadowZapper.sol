// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface IShadowBasketZap {
    function tokens() external view returns (address[] memory);
    function previewMint(uint256 shares) external view returns (address[] memory, uint256[] memory);
    function mint(uint256 shares, address receiver, address[] calldata expectedTokens, uint256[] calldata maxAmounts)
        external
        returns (uint256[] memory);
    function redeem(uint256 shares, address receiver, uint256[] calldata minAmounts, uint256 skipMask)
        external
        returns (uint256[] memory);
}

/// @title ShadowZapper
/// @notice Cash in / cash out of a ShadowBasket with one token (USDC/USDG).
///         The basket itself never swaps; this contract does the swaps OUTSIDE it, inside a single
///         transaction, using only the caller's own funds:
///           zapIn:  pull USDC → swap into components (allowlisted routers, caller-built calldata,
///                   e.g. 0x / Uniswap / LI.FI quotes) → mint `shares` to the receiver → refund ALL
///                   leftovers (USDC and components) to the caller.
///           zapOut: pull basket shares → redeem in-kind here → swap components to USDC →
///                   require ≥ minOut → send USDC → refund leftovers.
///         It holds nothing between transactions, so a bad route can only fail the caller's own tx
///         (slippage is bounded by `shares` on the way in and `minOut` on the way out).
///         Router approvals are exact per swap and reset to 0 afterwards.
/// @custom:security-contact di0zchain@diamondzshadow.net
contract ShadowZapper is AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct Swap {
        address target; // allowlisted router
        address tokenIn;
        uint256 amountIn;
        bytes data;
    }

    mapping(address => bool) public isRouter;
    mapping(address => bool) public isBasket;

    event RouterSet(address router, bool allowed);
    event BasketSet(address basket, bool allowed);
    event ZappedIn(address indexed basket, address indexed user, address receiver, uint256 quoteIn, uint256 shares);
    event ZappedOut(address indexed basket, address indexed user, address receiver, uint256 shares, uint256 quoteOut);

    error NotRouter(address);
    error NotBasket(address);
    error ZeroAddress();
    error SwapFailed(uint256 index, bytes reason);
    error InsufficientOut(uint256 got, uint256 min);
    error TokenNotInBasket(address);
    error ForbiddenCall(uint256 index, bytes4 selector);

    constructor(address admin) {
        if (admin == address(0)) revert ZeroAddress();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    function setRouter(address r, bool ok) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (r == address(0)) revert ZeroAddress();
        isRouter[r] = ok;
        emit RouterSet(r, ok);
    }

    function setBasket(address b, bool ok) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (b == address(0)) revert ZeroAddress();
        isBasket[b] = ok;
        emit BasketSet(b, ok);
    }

    function zapIn(address basket, address quote, uint256 quoteIn, uint256 shares, Swap[] calldata swaps, address receiver)
        external
        nonReentrant
    {
        if (!isBasket[basket]) revert NotBasket(basket);
        if (receiver == address(0)) revert ZeroAddress();
        address[] memory toks = IShadowBasketZap(basket).tokens();
        IERC20(quote).safeTransferFrom(msg.sender, address(this), quoteIn);
        _swaps(swaps, toks, quote);

        (, uint256[] memory need) = IShadowBasketZap(basket).previewMint(shares);
        for (uint256 i; i < toks.length; ++i) {
            if (need[i] != 0) IERC20(toks[i]).forceApprove(basket, need[i]);
        }
        IShadowBasketZap(basket).mint(shares, receiver, toks, need);
        for (uint256 i; i < toks.length; ++i) {
            IERC20(toks[i]).forceApprove(basket, 0);
        }
        _refund(toks, quote);
        emit ZappedIn(basket, msg.sender, receiver, quoteIn, shares);
    }

    function zapOut(address basket, address quote, uint256 shares, Swap[] calldata swaps, uint256 minOut, address receiver)
        external
        nonReentrant
        returns (uint256 out)
    {
        if (!isBasket[basket]) revert NotBasket(basket);
        if (receiver == address(0)) revert ZeroAddress();
        address[] memory toks = IShadowBasketZap(basket).tokens();
        IERC20(basket).safeTransferFrom(msg.sender, address(this), shares);
        uint256 q0 = IERC20(quote).balanceOf(address(this));
        IShadowBasketZap(basket).redeem(shares, address(this), new uint256[](0), 0);
        _swaps(swaps, toks, quote);
        out = IERC20(quote).balanceOf(address(this)) - q0;
        if (out < minOut) revert InsufficientOut(out, minOut);
        IERC20(quote).safeTransfer(receiver, out);
        _refund(toks, quote); // unswapped components go back to the caller in-kind
        emit ZappedOut(basket, msg.sender, receiver, shares, out);
    }

    function _swaps(Swap[] calldata swaps, address[] memory toks, address quote) internal {
        for (uint256 i; i < swaps.length; ++i) {
            Swap calldata s = swaps[i];
            if (!isRouter[s.target]) revert NotRouter(s.target);
            // Some allowlisted targets are tokens themselves (ERC-4626 vaults take deposits directly). A caller must
            // not be able to make the zapper approve or move ITS OWN balance of such a token: an approval would
            // outlive the transaction and could later pull vault shares the zapper holds for someone else.
            if (s.data.length >= 4 && _isTokenAuthSelector(bytes4(s.data[:4]))) revert ForbiddenCall(i, bytes4(s.data[:4]));
            if (s.tokenIn != quote && !_inList(toks, s.tokenIn)) revert TokenNotInBasket(s.tokenIn);
            IERC20(s.tokenIn).forceApprove(s.target, s.amountIn);
            (bool ok, bytes memory ret) = s.target.call(s.data);
            if (!ok) revert SwapFailed(i, ret);
            IERC20(s.tokenIn).forceApprove(s.target, 0);
        }
    }

    /// @dev Everything this tx left here goes back to the caller — the zapper never keeps funds.
    function _refund(address[] memory toks, address quote) internal {
        uint256 q = IERC20(quote).balanceOf(address(this));
        if (q != 0) IERC20(quote).safeTransfer(msg.sender, q);
        for (uint256 i; i < toks.length; ++i) {
            if (toks[i] == quote) continue;
            uint256 b = IERC20(toks[i]).balanceOf(address(this));
            if (b != 0) IERC20(toks[i]).safeTransfer(msg.sender, b);
        }
    }

    /// @dev ERC-20 / ERC-2612 / ERC-721 / ERC-1155 calls that grant or move funds (the same list as ShadowBasket's
    ///      reward-call guard). ERC-4626 redeem/withdraw stay allowed: through the zapper they can only spend what the
    ///      zapper holds inside this same transaction, which is the caller's own, and a zap-out of a vault leg needs them.
    function _isTokenAuthSelector(bytes4 s) internal pure returns (bool) {
        return s == IERC20.approve.selector || s == IERC20.transfer.selector || s == IERC20.transferFrom.selector
            || s == bytes4(keccak256("increaseAllowance(address,uint256)"))
            || s == bytes4(keccak256("permit(address,address,uint256,uint256,uint8,bytes32,bytes32)"))
            || s == bytes4(keccak256("setApprovalForAll(address,bool)"))
            || s == bytes4(keccak256("safeTransferFrom(address,address,uint256)"))
            || s == bytes4(keccak256("safeTransferFrom(address,address,uint256,bytes)"))
            || s == bytes4(keccak256("safeTransferFrom(address,address,uint256,uint256,bytes)"));
    }

    function _inList(address[] memory l, address t) internal pure returns (bool) {
        for (uint256 i; i < l.length; ++i) {
            if (l[i] == t) return true;
        }
        return false;
    }
}

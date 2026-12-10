// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title PartnerFeeCollector
/// @notice Pays an integration partner its fee, and tags the deposit or withdrawal with that partner, inside a
///         ShadowZapper transaction. The zapper's Safe allows this contract as a "router"; the transaction's swap list
///         then carries one extra step, `collect`, that the zapper calls with an exact approval for the fee.
///
///         `collect` moves `base × feeBps / 10 000` of `token` from the caller (the zapper) straight to `partner`, and
///         emits {PartnerFee}. With `base = ALL` the fee is taken on the caller's whole balance of `token` at that moment:
///         as the first step of a deposit that is exactly the deposit, and as the last step of a withdrawal it is exactly
///         the payout, so the fee matches the stated rate on what actually moved. A partner that charges nothing still
///         calls it with `feeBps = 0`, so every partner-built transaction carries an on-chain tag.
///
///         The tag alone is not proof of a partner's flow: anyone can call `collect`. The payout report counts a tag only
///         when the payer is a ShadowZapper, the same transaction holds that zapper's ZappedIn/ZappedOut, and the Vault
///         API recorded building that transaction for the partner's key.
///
///         Safety: no owner, no upgrades, no storage, no funds held between calls. The fee is capped at 1% of `base`,
///         and `base` can't exceed what the caller actually holds, so a wrong figure can't inflate the fee. The tokens
///         only ever leave the caller's own balance, through the caller's own approval.
/// @custom:security-contact di0zchain@diamondzshadow.net
contract PartnerFeeCollector {
    using SafeERC20 for IERC20;

    /// @notice The highest fee a partner can take: 1% (100 basis points).
    uint16 public constant MAX_FEE_BPS = 100;
    /// @notice Pass as `base` to take the fee on the caller's whole balance of `token` at the time of the call.
    uint256 public constant ALL = type(uint256).max;

    /// @param partner   who receives the fee and is credited with the flow
    /// @param token     the dollar token the fee is paid in
    /// @param payer     the contract that paid it (the zapper)
    /// @param base      the amount the fee was taken on: the deposit on the way in, the payout on the way out
    /// @param feeBps    the fee rate, in basis points
    /// @param fee       the amount sent to the partner
    /// @param ref       the partner's own reference for this transaction (an order id, or zero)
    event PartnerFee(
        address indexed partner, address indexed token, address indexed payer, uint256 base, uint16 feeBps, uint256 fee, bytes32 ref
    );

    error ZeroPartner();
    error FeeTooHigh(uint16 feeBps);
    error BaseExceedsBalance(uint256 base, uint256 balance);

    /// @notice Send `base × feeBps / 10 000` of `token` from the caller to `partner` (`base = ALL`: the caller's balance).
    function collect(address token, uint256 base, uint16 feeBps, address partner, bytes32 ref) external returns (uint256 fee) {
        if (partner == address(0)) revert ZeroPartner();
        if (feeBps > MAX_FEE_BPS) revert FeeTooHigh(feeBps);
        uint256 bal = IERC20(token).balanceOf(msg.sender);
        if (base == ALL) base = bal;
        else if (base > bal) revert BaseExceedsBalance(base, bal);
        fee = (base * feeBps) / 10_000;
        if (fee != 0) IERC20(token).safeTransferFrom(msg.sender, partner, fee);
        emit PartnerFee(partner, token, msg.sender, base, feeBps, fee, ref);
    }
}

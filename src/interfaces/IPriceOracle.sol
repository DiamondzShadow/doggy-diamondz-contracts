// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice USD pricing for basket components. All prices are USD per ONE WHOLE token, scaled 1e18.
///         Implementations MUST revert on stale/invalid data rather than return 0.
interface IPriceOracle {
    function price(address token) external view returns (uint256 usdPerToken1e18);

    /// @notice USD value (1e18) of `amount` raw units of `token`.
    function valueOf(address token, uint256 amount) external view returns (uint256 usd1e18);

    function hasPrice(address token) external view returns (bool);
}

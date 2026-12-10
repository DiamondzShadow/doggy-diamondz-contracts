// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// Spark PSM3 (L2) — fixed-rate USDC/USDS/sUSDS converter priced by the sUSDS rate provider.
interface IPSM3 {
    function previewSwapExactIn(address assetIn, address assetOut, uint256 amountIn) external view returns (uint256);
    function previewSwapExactOut(address assetIn, address assetOut, uint256 amountOut) external view returns (uint256);
    function swapExactIn(address assetIn, address assetOut, uint256 amountIn, uint256 minAmountOut, address receiver, uint256 referralCode)
        external
        returns (uint256);
    function swapExactOut(address assetIn, address assetOut, uint256 amountOut, uint256 maxAmountIn, address receiver, uint256 referralCode)
        external
        returns (uint256);
}

/// @title SparkPsmSusdsVault (V16, EVALUATION)
/// @notice USDC-denominated ERC-4626 that holds sUSDS (Sky Savings Rate) on an L2. USDC in and out
///         go through Spark PSM3 at the oracle rate (no AMM, no slippage). Lets ShadowBond / baskets
///         use sUSDS as a plain USDC yield vault.
///  Risks: exits depend on PSM3 holding enough USDC; sUSDS is only partly T-bill backed.
contract SparkPsmSusdsVault is ERC4626 {
    using SafeERC20 for IERC20;

    IPSM3 public immutable PSM;
    IERC20 public immutable SUSDS;

    constructor(IERC20 usdc, IERC20 susds, IPSM3 psm)
        ERC20("Shadow sUSDS (USDC)", "ssUSDS")
        ERC4626(usdc)
    {
        PSM = psm;
        SUSDS = susds;
        usdc.forceApprove(address(psm), type(uint256).max);
        susds.forceApprove(address(psm), type(uint256).max);
    }

    /// Inflation-attack guard: virtual shares.
    function _decimalsOffset() internal pure override returns (uint8) {
        return 6;
    }

    error InsufficientPsmLiquidity(uint256 wanted, uint256 available);

    function totalAssets() public view override returns (uint256) {
        uint256 bal = SUSDS.balanceOf(address(this));
        return bal == 0 ? 0 : PSM.previewSwapExactIn(address(SUSDS), asset(), bal);
    }

    /// @notice USDC the PSM can pay out right now — the most anyone can exit in one go.
    function exitLiquidity() public view returns (uint256) {
        return IERC20(asset()).balanceOf(address(PSM));
    }

    /// ERC-4626 max* reflect PSM liquidity, so integrators (and ShadowBond via redeem's max check)
    /// see a clean limit instead of a failed swap.
    /// @dev Not via super: OZ 5.6 defines maxWithdraw as previewRedeem(maxRedeem()), which would
    ///      round the liquidity cap down twice.
    function maxWithdraw(address owner) public view override returns (uint256) {
        uint256 m = _convertToAssets(balanceOf(owner), Math.Rounding.Floor);
        uint256 liq = exitLiquidity();
        return m < liq ? m : liq;
    }

    function maxRedeem(address owner) public view override returns (uint256) {
        uint256 m = balanceOf(owner);
        uint256 liqShares = _convertToShares(exitLiquidity(), Math.Rounding.Floor);
        return m < liqShares ? m : liqShares;
    }

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
        super._deposit(caller, receiver, assets, shares); // pulls USDC, mints shares
        PSM.swapExactIn(asset(), address(SUSDS), assets, 0, address(this), 0);
    }

    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares) internal override {
        if (assets != 0) {
            uint256 liq = exitLiquidity();
            if (assets > liq) revert InsufficientPsmLiquidity(assets, liq);
            PSM.swapExactOut(address(SUSDS), asset(), assets, SUSDS.balanceOf(address(this)), address(this), 0);
        }
        super._withdraw(caller, receiver, owner, assets, shares); // burns shares, sends USDC
    }
}

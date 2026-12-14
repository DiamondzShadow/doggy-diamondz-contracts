// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {CoreWriterLib} from "@hyper-evm-lib/src/CoreWriterLib.sol";
import {PrecompileLib} from "@hyper-evm-lib/src/PrecompileLib.sol";
import {HLConversions} from "@hyper-evm-lib/src/common/HLConversions.sol";
import {HLConstants} from "@hyper-evm-lib/src/common/HLConstants.sol";

/// @title HlpVault (V16)
/// @notice ERC-4626 wrapper that lets `ShadowBond` hold Hyperliquid HLP on HyperEVM.
///
///  ShadowBond needs a synchronous ERC-4626 vault. HLP lives on HyperCore and is reached through
///  CoreWriter actions that settle in a later block, with a 4-day lock after each HLP deposit. So:
///   - `deposit`/`mint` take USDC into an idle EVM float (sync). Only BOND_ROLE may call them.
///   - `withdraw`/`redeem` pay from the idle float only (sync). `maxWithdraw`/`maxRedeem` are capped
///     by idle USDC, so a redemption larger than the float reverts instead of under-paying.
///   - A keeper moves money between the float and HLP: `push` (EVM → HC spot → HC perp → HLP) and the
///     unwind legs `unwind` (HLP → perp), `perpToSpot` (perp → spot), `sweep` (spot → EVM). The keeper
///     keeps enough idle for bonds near maturity; it never takes custody.
///
///  Accounting reads real balances, no hand-confirmed counters:
///     totalAssets = idle EVM USDC + HC spot USDC + HC perp USDC + HLP equity
///  A CoreWriter action lands after this block, so for `SETTLE_BLOCKS` after a cross-domain move the
///  value is floored at what it was just before the move (`transitFloor`, adjusted for deposits and
///  withdrawals in that window). This covers the gap where bridged USDC is in neither place.
///  The floor is read from live balances once, when a window opens; a move inside an open window keeps
///  that floor and may extend the window only up to `MAX_TRANSIT_BLOCKS` after it opened. So the keeper
///  can't carry an old, higher value forward past a loss by moving money again and again.
///
///  HLP can lose money; share price follows HLP equity down as well as up. The vault never trades
///  perps, so HC perp USDC equals its withdrawable balance.
///
/// @custom:security-contact di0zchain@diamondzshadow.net
contract HlpVault is ERC4626, AccessControl {
    using SafeERC20 for IERC20;

    bytes32 public constant BOND_ROLE = keccak256("BOND_ROLE");
    bytes32 public constant KEEPER_ROLE = keccak256("KEEPER_ROLE");

    /// @notice Blocks during which a cross-domain move is still treated as in transit.
    uint256 public constant SETTLE_BLOCKS = 20;
    /// @notice HyperCore USD amounts are uint64; 1 USDC floor matches HL's practical minimum.
    uint256 public constant MIN_MOVE = 1e6;
    /// @notice Longest a transit window can stay open, counted from the move that opened it.
    uint256 public constant MAX_TRANSIT_BLOCKS = 2 * SETTLE_BLOCKS;

    /// @notice HyperCore HLP vault (mainnet 0xdfc24b077bc1425ad1dea75bcb6f8158e10df303).
    address public immutable HLP;

    uint256 public transitFloor;
    uint256 public transitUntilBlock;
    uint256 public transitStartBlock;

    event Pushed(uint256 amount, uint256 floor);
    event Unwound(uint64 usd);
    event PerpToSpot(uint64 usd);
    event Swept(uint256 amount, uint256 floor);
    event RouteVerified(uint256 amount);

    error ZeroAddress();
    error BadConfig();
    error TooSmall(uint256 amount);
    error TooLarge(uint256 amount);
    error InsufficientIdle(uint256 want, uint256 idle);
    error ProtectedToken();
    /// @dev A move now would need cover past MAX_TRANSIT_BLOCKS; wait for the open window to end.
    error TransitWindowFull(uint256 untilBlock);

    /// @param usdc HyperEVM USDC; must match hyper-evm-lib's chain constant or bridging would approve the wrong token.
    constructor(address admin, address keeper, address usdc, address hlp)
        ERC20("ShadowVault HLP", "svHLP")
        ERC4626(IERC20(usdc))
    {
        if (admin == address(0) || keeper == address(0) || usdc == address(0) || hlp == address(0)) revert ZeroAddress();
        if (usdc != HLConstants.usdc()) revert BadConfig();
        HLP = hlp;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(KEEPER_ROLE, keeper);
    }

    // ═════════════════ accounting ═════════════════

    /// @notice USDC value held on HyperCore: spot + perp + HLP equity (6 decimals).
    function coreAssets() public view returns (uint256) {
        uint64 spotWei = PrecompileLib.spotBalance(address(this), uint64(HLConstants.USDC_TOKEN_INDEX)).total;
        uint256 spot = HLConversions.weiToPerp(spotWei);
        uint256 perp = PrecompileLib.withdrawable(address(this));
        uint256 hlpEq = PrecompileLib.userVaultEquity(address(this), HLP).equity;
        return spot + perp + hlpEq;
    }

    function idle() public view returns (uint256) {
        return IERC20(asset()).balanceOf(address(this));
    }

    function inTransit() public view returns (bool) {
        return block.number <= transitUntilBlock;
    }

    function totalAssets() public view override returns (uint256) {
        uint256 live = idle() + coreAssets();
        return inTransit() ? Math.max(live, transitFloor) : live;
    }

    /// @dev Only the float can be paid out synchronously.
    function maxWithdraw(address owner) public view override returns (uint256) {
        return Math.min(super.maxWithdraw(owner), idle());
    }

    function maxRedeem(address owner) public view override returns (uint256) {
        return Math.min(super.maxRedeem(owner), _convertToShares(idle(), Math.Rounding.Floor));
    }

    /// @dev Virtual-share offset blunts first-depositor inflation (deposits are bond-only anyway).
    function _decimalsOffset() internal pure override returns (uint8) {
        return 6;
    }

    // ═════════════════ bond-only entry/exit ═════════════════

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares)
        internal
        override
        onlyRole(BOND_ROLE)
    {
        super._deposit(caller, receiver, assets, shares);
        if (inTransit()) transitFloor += assets;
    }

    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares)
        internal
        override
        onlyRole(BOND_ROLE)
    {
        if (inTransit()) transitFloor = transitFloor > assets ? transitFloor - assets : 0;
        super._withdraw(caller, receiver, owner, assets, shares);
    }

    // ═════════════════ keeper: float ⇄ HLP ═════════════════

    /// @notice Idle USDC → HC spot → HC perp → HLP, emitted in that order (CoreWriter keeps order).
    function push(uint256 amount) external onlyRole(KEEPER_ROLE) {
        if (amount < MIN_MOVE) revert TooSmall(amount);
        if (amount > type(uint64).max) revert TooLarge(amount);
        uint256 id = idle();
        if (amount > id) revert InsufficientIdle(amount, id);
        _openTransit();
        CoreWriterLib.bridgeToCore(asset(), amount);
        CoreWriterLib.transferUsdClass(uint64(amount), true);
        CoreWriterLib.vaultTransfer(HLP, true, uint64(amount));
        emit Pushed(amount, transitFloor);
    }

    /// @notice HLP → HC perp. Reverts while HLP's 4-day deposit lock is running.
    function unwind(uint64 usd) external onlyRole(KEEPER_ROLE) {
        if (usd < MIN_MOVE) revert TooSmall(usd);
        _openTransit();
        CoreWriterLib.vaultTransfer(HLP, false, usd);
        emit Unwound(usd);
    }

    /// @notice HC perp → HC spot (sendAsset to EVM draws from spot).
    function perpToSpot(uint64 usd) external onlyRole(KEEPER_ROLE) {
        if (usd < MIN_MOVE) revert TooSmall(usd);
        _openTransit();
        CoreWriterLib.transferUsdClass(usd, false);
        emit PerpToSpot(usd);
    }

    /// @notice HC spot → idle EVM float.
    function sweep(uint256 amount) external onlyRole(KEEPER_ROLE) {
        if (amount < MIN_MOVE) revert TooSmall(amount);
        _openTransit();
        CoreWriterLib.bridgeToEvm(asset(), amount);
        emit Swept(amount, transitFloor);
    }

    /// @dev Snapshot value before a move; floor applies for SETTLE_BLOCKS.
    ///      Opening a window reads the floor from live balances. Inside an open window the floor is kept
    ///      (never re-read from totalAssets(), which would return the floor itself), and the window grows
    ///      only while every move still gets a full SETTLE_BLOCKS of cover within MAX_TRANSIT_BLOCKS.
    function _openTransit() internal {
        uint256 until = block.number + SETTLE_BLOCKS;
        if (!inTransit()) {
            transitFloor = idle() + coreAssets();
            transitStartBlock = block.number;
        } else if (until > transitStartBlock + MAX_TRANSIT_BLOCKS) {
            revert TransitWindowFull(transitUntilBlock);
        }
        if (until > transitUntilBlock) transitUntilBlock = until;
    }

    // ═════════════════ admin ═════════════════

    /// @notice One-time deploy check: EVM → spot → perp → spot → EVM without touching HLP.
    ///         Funds come from the admin and return to this contract's float, so admin should
    ///         run it before any bond is wired in (no shares exist, nobody is diluted).
    function verifyRoute(uint256 amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (amount < MIN_MOVE) revert TooSmall(amount);
        if (totalSupply() != 0) revert BadConfig();
        IERC20(asset()).safeTransferFrom(msg.sender, address(this), amount);
        _openTransit();
        CoreWriterLib.bridgeToCore(asset(), amount);
        CoreWriterLib.transferUsdClass(uint64(amount), true);
        CoreWriterLib.transferUsdClass(uint64(amount), false);
        CoreWriterLib.bridgeToEvm(asset(), amount);
        emit RouteVerified(amount);
    }

    /// @notice Return USDC that `verifyRoute` brought back. Only before any shares exist.
    function returnRouteFunds(address to, uint256 amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (totalSupply() != 0) revert BadConfig();
        IERC20(asset()).safeTransfer(to, amount);
    }

    /// @notice Rescue stray tokens. USDC is the vault's asset and cannot be pulled.
    function rescueToken(address token, address to, uint256 amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (token == asset()) revert ProtectedToken();
        IERC20(token).safeTransfer(to, amount);
    }

    /// @notice Pays HyperCore gas for sendAsset; HYPE sent here can be bridged by the keeper flow.
    receive() external payable {}
}

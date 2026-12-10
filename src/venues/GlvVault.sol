// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

// GMX V2 GlvRouter structs — checked against @gmx-io/sdk 2.9.1 GlvRouter ABI (2026-11-18).
struct CreateGlvDepositParamsAddresses {
    address glv;
    address market;
    address receiver;
    address callbackContract;
    address uiFeeReceiver;
    address initialLongToken;
    address initialShortToken;
    address[] longTokenSwapPath;
    address[] shortTokenSwapPath;
}

struct CreateGlvDepositParams {
    CreateGlvDepositParamsAddresses addresses;
    uint256 minGlvTokens;
    uint256 executionFee;
    uint256 callbackGasLimit;
    bool shouldUnwrapNativeToken;
    bool isMarketTokenDeposit;
    bytes32[] dataList;
}

struct CreateGlvWithdrawalParamsAddresses {
    address receiver;
    address callbackContract;
    address uiFeeReceiver;
    address market;
    address glv;
    address[] longTokenSwapPath;
    address[] shortTokenSwapPath;
}

struct CreateGlvWithdrawalParams {
    CreateGlvWithdrawalParamsAddresses addresses;
    uint256 minLongTokenAmount;
    uint256 minShortTokenAmount;
    bool shouldUnwrapNativeToken;
    uint256 executionFee;
    uint256 callbackGasLimit;
    bytes32[] dataList;
}

interface IGlvRouter {
    function router() external view returns (address);
    function dataStore() external view returns (address);
    function multicall(bytes[] calldata data) external payable returns (bytes[] memory);
    function sendWnt(address receiver, uint256 amount) external payable;
    function sendTokens(address token, address receiver, uint256 amount) external payable;
    function createGlvDeposit(CreateGlvDepositParams calldata params) external payable returns (bytes32);
    function createGlvWithdrawal(CreateGlvWithdrawalParams calldata params) external payable returns (bytes32);
    function cancelGlvDeposit(bytes32 key) external;
    function cancelGlvWithdrawal(bytes32 key) external;
}

interface IGmxDataStore {
    function containsBytes32(bytes32 setKey, bytes32 value) external view returns (bool);
}

/// @title GlvVault (V16)
/// @notice ERC-4626 wrapper that lets `ShadowBond` hold a GMX V2 GLV on Arbitrum, with USDC in and USDC out.
///
///  No separate swap step (owner rule: no adapter that hands back non-USDC to sell). Every GMX order uses
///  GMX's own swap paths so what comes back is USDC:
///   - GLV [ETH-USDC]: deposit USDC as the short token; withdraw with the WETH leg swapped to USDC through the
///     ETH/USD [ETH-USDC] market.
///   - GLV [USDG]: deposit USDC swapped to USDG through SWAP-ONLY [USDC-USDG]; withdraw both legs back the same way.
///
///  GMX orders are async (GMX keepers execute them with signed prices), so:
///   - Bonds deposit into / redeem from an idle USDC float (bond-only; redeem capped by idle).
///   - A keeper sends orders: `push` (USDC → GLV) and `pull` (GLV → USDC). Each order's minimum out is floored
///     on-chain from `nav`, so a keeper cannot send a no-minimum order.
///   - An order counts toward value only while GMX still lists it as pending (checked live in DataStore); once
///     GMX executes or cancels it, its effect is already in our balances. No hand-confirmed counters.
///
///  GLV price (`nav`): a GLV holds dozens of GM markets, many without a Chainlink feed, so the price is posted
///  by NAV_ROLE from GMX's own GLV pricing, each post limited to `maxNavMoveBps` from the last; a larger move
///  needs DEFAULT_ADMIN_ROLE (Safe). A stale price blocks new deposits; redemptions from the float stay open.
///
/// @custom:security-contact di0zchain@diamondzshadow.net
contract GlvVault is ERC4626, AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    bytes32 public constant BOND_ROLE = keccak256("BOND_ROLE");
    bytes32 public constant KEEPER_ROLE = keccak256("KEEPER_ROLE");
    bytes32 public constant NAV_ROLE = keccak256("NAV_ROLE");

    bytes32 public constant GLV_DEPOSIT_LIST = keccak256(abi.encode("GLV_DEPOSIT_LIST"));
    bytes32 public constant GLV_WITHDRAWAL_LIST = keccak256(abi.encode("GLV_WITHDRAWAL_LIST"));

    uint256 public constant BPS = 10_000;
    uint256 public constant MAX_PENDING = 8;
    uint256 public constant MAX_SLIPPAGE_CAP_BPS = 500;
    uint256 public constant MAX_NAV_MOVE_CAP_BPS = 2_000;

    IERC20 public immutable GLV;

    IGlvRouter public glvRouter;
    address public gmxRouter; // ERC-20 spender for sendTokens
    address public glvVault; // GMX GlvVault: receives tokens + execution fee
    IGmxDataStore public dataStore;

    /// @notice GM market (inside the GLV) that deposits go into / withdrawals come out of.
    address public depositMarket;
    address public withdrawMarket;
    /// @notice Token the deposit market wants as its short leg; the USDC we send arrives as this via the path.
    address public depositShortToken;
    address public depositLongToken;
    address[] internal _depositSwapPath; // USDC → depositShortToken (empty when it is USDC)
    address[] internal _withdrawLongSwapPath; // withdrawMarket long token → USDC
    address[] internal _withdrawShortSwapPath; // withdrawMarket short token → USDC

    /// @notice USD per whole GLV token, 18 decimals.
    uint256 public nav;
    uint256 public navUpdatedAt;
    uint256 public maxNavAge = 6 hours;
    uint256 public maxNavMoveBps = 300;
    uint256 public maxSlippageBps = 100;

    struct Pending {
        bytes32 key;
        bool isDeposit;
        uint256 amount; // USDC (deposit) or GLV (withdrawal)
    }

    Pending[] internal _pending;

    event NavSet(uint256 nav, bool forced);
    event Pushed(bytes32 indexed key, uint256 usdc, uint256 minGlv);
    event Pulled(bytes32 indexed key, uint256 glv, uint256 minUsdcLong, uint256 minUsdcShort);
    event Settled(bytes32 indexed key, bool isDeposit);
    event RoutesSet(address depositMarket, address withdrawMarket);
    event GmxContractsSet(address glvRouter, address gmxRouter, address glvVault, address dataStore);

    error ZeroAddress();
    error ZeroAmount();
    error InsufficientIdle(uint256 want, uint256 idle);
    error TooManyPending();
    error MinTooLow(uint256 given, uint256 floor);
    error NavMoveTooLarge(uint256 oldNav, uint256 newNav);
    error NavStale();
    error NoExecFee();
    error StillPending(bytes32 key);
    error UnknownKey(bytes32 key);
    error BadConfig();
    error ProtectedToken();

    constructor(
        address admin,
        address keeper,
        address usdc,
        address glv,
        address glvRouter_,
        address glvVault_,
        string memory name_,
        string memory symbol_
    ) ERC20(name_, symbol_) ERC4626(IERC20(usdc)) {
        if (admin == address(0) || keeper == address(0) || usdc == address(0) || glv == address(0)) revert ZeroAddress();
        GLV = IERC20(glv);
        _setGmxContracts(glvRouter_, glvVault_);
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(KEEPER_ROLE, keeper);
        _grantRole(NAV_ROLE, keeper);
    }

    receive() external payable {} // GMX execution-fee refunds

    // ═════════════════ accounting ═════════════════

    function idle() public view returns (uint256) {
        return IERC20(asset()).balanceOf(address(this));
    }

    /// @notice USDC (6 dp) value of `glvAmount` GLV wei at `nav`.
    function glvToUsdc(uint256 glvAmount) public view returns (uint256) {
        return Math.mulDiv(glvAmount, nav, 1e30); // 1e18 (GLV) * 1e18 (nav) / 1e30 → 6 dp
    }

    function usdcToGlv(uint256 usdc) public view returns (uint256) {
        if (nav == 0) return 0;
        return Math.mulDiv(usdc, 1e30, nav);
    }

    /// @dev Pending orders count only while GMX still holds them.
    function pendingValue() public view returns (uint256 usdc) {
        for (uint256 i; i < _pending.length; ++i) {
            Pending memory p = _pending[i];
            if (!dataStore.containsBytes32(p.isDeposit ? GLV_DEPOSIT_LIST : GLV_WITHDRAWAL_LIST, p.key)) continue;
            usdc += p.isDeposit ? p.amount : glvToUsdc(p.amount);
        }
    }

    function totalAssets() public view override returns (uint256) {
        return idle() + glvToUsdc(GLV.balanceOf(address(this))) + pendingValue();
    }

    function navFresh() public view returns (bool) {
        return nav != 0 && block.timestamp <= navUpdatedAt + maxNavAge;
    }

    function maxDeposit(address r) public view override returns (uint256) {
        return navFresh() ? super.maxDeposit(r) : 0;
    }

    function maxMint(address r) public view override returns (uint256) {
        return navFresh() ? super.maxMint(r) : 0;
    }

    function maxWithdraw(address owner) public view override returns (uint256) {
        return Math.min(super.maxWithdraw(owner), idle());
    }

    function maxRedeem(address owner) public view override returns (uint256) {
        return Math.min(super.maxRedeem(owner), _convertToShares(idle(), Math.Rounding.Floor));
    }

    function _decimalsOffset() internal pure override returns (uint8) {
        return 6;
    }

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares)
        internal
        override
        onlyRole(BOND_ROLE)
    {
        super._deposit(caller, receiver, assets, shares);
    }

    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares)
        internal
        override
        onlyRole(BOND_ROLE)
    {
        super._withdraw(caller, receiver, owner, assets, shares);
    }

    // ═════════════════ GLV price ═════════════════

    function setNav(uint256 newNav) external onlyRole(NAV_ROLE) {
        if (newNav == 0) revert ZeroAmount();
        uint256 old = nav;
        if (old == 0) revert BadConfig(); // first price is set by the admin
        uint256 diff = newNav > old ? newNav - old : old - newNav;
        if (diff * BPS > old * maxNavMoveBps) revert NavMoveTooLarge(old, newNav);
        nav = newNav;
        navUpdatedAt = block.timestamp;
        emit NavSet(newNav, false);
    }

    /// @notice Safe-only: first price, or a move larger than `maxNavMoveBps`.
    function forceNav(uint256 newNav) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newNav == 0) revert ZeroAmount();
        nav = newNav;
        navUpdatedAt = block.timestamp;
        emit NavSet(newNav, true);
    }

    // ═════════════════ keeper: float ⇄ GLV ═════════════════

    /// @notice USDC from the float → GLV. `msg.value` is GMX's execution fee.
    function push(uint256 usdc, uint256 minGlv) external payable onlyRole(KEEPER_ROLE) nonReentrant returns (bytes32 key) {
        if (usdc == 0) revert ZeroAmount();
        if (msg.value == 0) revert NoExecFee();
        if (!navFresh()) revert NavStale();
        uint256 id = idle();
        if (usdc > id) revert InsufficientIdle(usdc, id);
        if (_pending.length >= MAX_PENDING) revert TooManyPending();
        uint256 floor = Math.mulDiv(usdcToGlv(usdc), BPS - maxSlippageBps, BPS);
        if (minGlv < floor) revert MinTooLow(minGlv, floor);

        IERC20(asset()).forceApprove(gmxRouter, usdc);
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(IGlvRouter.sendWnt, (glvVault, msg.value));
        calls[1] = abi.encodeCall(IGlvRouter.sendTokens, (asset(), glvVault, usdc));
        calls[2] = abi.encodeCall(
            IGlvRouter.createGlvDeposit,
            (
                CreateGlvDepositParams({
                    addresses: CreateGlvDepositParamsAddresses({
                        glv: address(GLV),
                        market: depositMarket,
                        receiver: address(this),
                        callbackContract: address(0),
                        uiFeeReceiver: address(0),
                        initialLongToken: depositLongToken,
                        initialShortToken: asset(),
                        longTokenSwapPath: new address[](0),
                        shortTokenSwapPath: _depositSwapPath
                    }),
                    minGlvTokens: minGlv,
                    executionFee: msg.value,
                    callbackGasLimit: 0,
                    shouldUnwrapNativeToken: false,
                    isMarketTokenDeposit: false,
                    dataList: new bytes32[](0)
                })
            )
        );
        bytes[] memory res = glvRouter.multicall{value: msg.value}(calls);
        IERC20(asset()).forceApprove(gmxRouter, 0);
        key = abi.decode(res[2], (bytes32));
        _pending.push(Pending(key, true, usdc));
        emit Pushed(key, usdc, minGlv);
    }

    /// @notice GLV → USDC (both legs swapped to USDC by GMX). Minimums are floored from `nav`.
    function pull(uint256 glvAmount, uint256 minUsdcLong, uint256 minUsdcShort)
        external
        payable
        onlyRole(KEEPER_ROLE)
        nonReentrant
        returns (bytes32 key)
    {
        if (glvAmount == 0) revert ZeroAmount();
        if (msg.value == 0) revert NoExecFee();
        if (!navFresh()) revert NavStale();
        if (_pending.length >= MAX_PENDING) revert TooManyPending();
        uint256 floor = Math.mulDiv(glvToUsdc(glvAmount), BPS - maxSlippageBps, BPS);
        if (minUsdcLong + minUsdcShort < floor) revert MinTooLow(minUsdcLong + minUsdcShort, floor);

        GLV.forceApprove(gmxRouter, glvAmount);
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(IGlvRouter.sendWnt, (glvVault, msg.value));
        calls[1] = abi.encodeCall(IGlvRouter.sendTokens, (address(GLV), glvVault, glvAmount));
        calls[2] = abi.encodeCall(
            IGlvRouter.createGlvWithdrawal,
            (
                CreateGlvWithdrawalParams({
                    addresses: CreateGlvWithdrawalParamsAddresses({
                        receiver: address(this),
                        callbackContract: address(0),
                        uiFeeReceiver: address(0),
                        market: withdrawMarket,
                        glv: address(GLV),
                        longTokenSwapPath: _withdrawLongSwapPath,
                        shortTokenSwapPath: _withdrawShortSwapPath
                    }),
                    minLongTokenAmount: minUsdcLong,
                    minShortTokenAmount: minUsdcShort,
                    shouldUnwrapNativeToken: false,
                    executionFee: msg.value,
                    callbackGasLimit: 0,
                    dataList: new bytes32[](0)
                })
            )
        );
        bytes[] memory res = glvRouter.multicall{value: msg.value}(calls);
        GLV.forceApprove(gmxRouter, 0);
        key = abi.decode(res[2], (bytes32));
        _pending.push(Pending(key, false, glvAmount));
        emit Pulled(key, glvAmount, minUsdcLong, minUsdcShort);
    }

    /// @notice Cancel a request GMX has not executed (GMX allows it after its request expiry).
    function cancel(bytes32 key) external onlyRole(KEEPER_ROLE) nonReentrant {
        (bool found, bool isDeposit) = _find(key);
        if (!found) revert UnknownKey(key);
        if (isDeposit) glvRouter.cancelGlvDeposit(key);
        else glvRouter.cancelGlvWithdrawal(key);
    }

    /// @notice Drop a finished request from the list. Permissionless; only works once GMX no longer holds it.
    function settle(bytes32 key) external nonReentrant {
        for (uint256 i; i < _pending.length; ++i) {
            Pending memory p = _pending[i];
            if (p.key != key) continue;
            if (dataStore.containsBytes32(p.isDeposit ? GLV_DEPOSIT_LIST : GLV_WITHDRAWAL_LIST, key)) {
                revert StillPending(key);
            }
            _pending[i] = _pending[_pending.length - 1];
            _pending.pop();
            emit Settled(key, p.isDeposit);
            return;
        }
        revert UnknownKey(key);
    }

    function pendingOrders() external view returns (Pending[] memory) {
        return _pending;
    }

    function _find(bytes32 key) internal view returns (bool, bool) {
        for (uint256 i; i < _pending.length; ++i) {
            if (_pending[i].key == key) return (true, _pending[i].isDeposit);
        }
        return (false, false);
    }

    // ═════════════════ admin ═════════════════

    /// @param depositShortSwapPath GMX markets that turn USDC into `depositMarket`'s short token (empty if USDC).
    function setRoutes(
        address depositMarket_,
        address depositLongToken_,
        address depositShortToken_,
        address[] calldata depositShortSwapPath,
        address withdrawMarket_,
        address[] calldata withdrawLongSwapPath,
        address[] calldata withdrawShortSwapPath
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (depositMarket_ == address(0) || withdrawMarket_ == address(0)) revert ZeroAddress();
        if (depositLongToken_ == address(0) || depositShortToken_ == address(0)) revert ZeroAddress();
        if ((depositShortToken_ == asset()) != (depositShortSwapPath.length == 0)) revert BadConfig();
        depositMarket = depositMarket_;
        depositLongToken = depositLongToken_;
        depositShortToken = depositShortToken_;
        _depositSwapPath = depositShortSwapPath;
        withdrawMarket = withdrawMarket_;
        _withdrawLongSwapPath = withdrawLongSwapPath;
        _withdrawShortSwapPath = withdrawShortSwapPath;
        emit RoutesSet(depositMarket_, withdrawMarket_);
    }

    function routes()
        external
        view
        returns (address[] memory depositPath, address[] memory withdrawLongPath, address[] memory withdrawShortPath)
    {
        return (_depositSwapPath, _withdrawLongSwapPath, _withdrawShortSwapPath);
    }

    /// @notice GMX redeploys its routers on upgrades.
    function setGmxContracts(address glvRouter_, address glvVault_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setGmxContracts(glvRouter_, glvVault_);
    }

    function _setGmxContracts(address glvRouter_, address glvVault_) internal {
        if (glvRouter_ == address(0) || glvVault_ == address(0)) revert ZeroAddress();
        glvRouter = IGlvRouter(glvRouter_);
        gmxRouter = IGlvRouter(glvRouter_).router();
        dataStore = IGmxDataStore(IGlvRouter(glvRouter_).dataStore());
        glvVault = glvVault_;
        emit GmxContractsSet(glvRouter_, gmxRouter, glvVault_, address(dataStore));
    }

    function setLimits(uint256 maxNavAge_, uint256 maxNavMoveBps_, uint256 maxSlippageBps_)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        if (maxNavAge_ == 0 || maxNavMoveBps_ > MAX_NAV_MOVE_CAP_BPS || maxSlippageBps_ > MAX_SLIPPAGE_CAP_BPS) {
            revert BadConfig();
        }
        maxNavAge = maxNavAge_;
        maxNavMoveBps = maxNavMoveBps_;
        maxSlippageBps = maxSlippageBps_;
    }

    /// @notice Leftover execution-fee refunds (ETH) go back to whoever pays them.
    function sweepEth(address payable to) external onlyRole(KEEPER_ROLE) {
        (bool ok,) = to.call{value: address(this).balance}("");
        if (!ok) revert BadConfig();
    }

    /// @notice Rescue stray tokens; USDC and GLV are the vault's money and cannot be pulled.
    function rescueToken(address token, address to, uint256 amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (token == asset() || token == address(GLV)) revert ProtectedToken();
        IERC20(token).safeTransfer(to, amount);
    }
}

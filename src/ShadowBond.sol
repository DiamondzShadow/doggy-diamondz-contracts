// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title ShadowBond (V16)
/// @notice Bond-like NFTs with NO basket attached. Each NFT is a fixed-term position:
///         deposit USDC (≥ $100) → principal goes into one curated ERC-4626 yield vault
///         (Morpho steakUSDG / Fluid fUSDC / dsUSDG) → at maturity the holder redeems principal +
///         yield. The NFT is a normal ERC-721, so bonds can be sold before maturity on any NFT
///         marketplace.
///
///  Fees (all go to `feeRecipient` = SdmSeederV4 / FeeForwarder → SDM liquidity):
///   - management fee: `mgmtFeeBps` per year on principal, pro-rata to time held, **capped at
///     the yield earned** — fees never eat principal on a held-to-maturity bond.
///   - early exit (before maturity): `earlyExitBps` of principal.
///
///  Rates are VARIABLE (whatever the vault earns). A fixed-rate series would be backed by a
///  zero-coupon instrument (e.g. a Pendle PT) instead of a lending vault — separate contract.
///
/// @custom:security-contact di0zchain@diamondzshadow.net
contract ShadowBond is ERC721, AccessControl, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");

    uint256 public constant BPS = 10_000;
    uint256 public constant YEAR = 365 days;
    uint256 public constant MAX_MGMT_FEE_BPS = 500;
    uint256 public constant MAX_EARLY_EXIT_BPS = 500;

    IERC20 public immutable ASSET;
    IERC4626 public immutable VAULT;

    address public feeRecipient;
    uint256 public mgmtFeeBps = 200; // 2% / yr (owner 2026-11-16)
    uint256 public earlyExitBps = 100; // 1% of principal
    uint256 public minDeposit; // asset units; $100 by default (set in constructor from decimals)
    uint256 public nextId = 1;

    struct Bond {
        uint128 principal;
        uint128 shares;
        uint64 start;
        uint64 maturity;
    }

    mapping(uint256 => Bond) public bonds;
    mapping(uint64 term => bool) public isTerm;

    event BondIssued(uint256 indexed id, address indexed to, uint256 principal, uint256 shares, uint64 maturity);
    event BondRedeemed(uint256 indexed id, address indexed to, uint256 payout, uint256 fee, bool early);
    event TermSet(uint64 term, bool enabled);
    event FeesSet(uint256 mgmtFeeBps, uint256 earlyExitBps);
    event FeeRecipientSet(address r);
    event MinDepositSet(uint256 amount);

    error ZeroAddress();
    error BadTerm(uint64 term);
    error BelowMinimum(uint256 amount, uint256 min);
    error NotOwner();
    error FeeTooHigh();
    error AssetMismatch();
    error Slippage(uint256 got, uint256 min);

    constructor(
        string memory name_,
        string memory symbol_,
        address admin,
        address vault,
        address feeRecipient_,
        uint256 minDeposit_
    ) ERC721(name_, symbol_) {
        if (admin == address(0) || vault == address(0) || feeRecipient_ == address(0)) revert ZeroAddress();
        VAULT = IERC4626(vault);
        ASSET = IERC20(VAULT.asset());
        feeRecipient = feeRecipient_;
        minDeposit = minDeposit_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        isTerm[30 days] = true;
        isTerm[90 days] = true;
        isTerm[180 days] = true;
        isTerm[365 days] = true;
        ASSET.forceApprove(vault, type(uint256).max);
    }

    // ═════════════════ user ═════════════════

    function issue(uint256 amount, uint64 term, address to) external nonReentrant whenNotPaused returns (uint256 id) {
        if (to == address(0)) revert ZeroAddress();
        if (!isTerm[term]) revert BadTerm(term);
        if (amount < minDeposit) revert BelowMinimum(amount, minDeposit);
        ASSET.safeTransferFrom(msg.sender, address(this), amount);
        uint256 shares = VAULT.deposit(amount, address(this));
        id = nextId++;
        uint64 maturity = uint64(block.timestamp) + term;
        bonds[id] = Bond(uint128(amount), uint128(shares), uint64(block.timestamp), maturity);
        _safeMint(to, id);
        emit BondIssued(id, to, amount, shares, maturity);
    }

    /// @notice Value the bond would pay out right now, and the fee taken.
    function preview(uint256 id) public view returns (uint256 payout, uint256 fee, bool early) {
        Bond memory b = bonds[id];
        uint256 gross = VAULT.previewRedeem(b.shares);
        early = block.timestamp < b.maturity;
        uint256 yield_ = gross > b.principal ? gross - b.principal : 0;
        uint256 elapsed = Math.min(block.timestamp, b.maturity) - b.start;
        uint256 mgmt = Math.mulDiv(b.principal, mgmtFeeBps * elapsed, YEAR * BPS);
        fee = Math.min(mgmt, yield_); // never eats principal
        if (early) fee += Math.mulDiv(b.principal, earlyExitBps, BPS);
        fee = Math.min(fee, gross);
        payout = gross - fee;
    }

    /// @notice Redeem (at or after maturity, or early with the exit fee). Burns the NFT.
    ///         NOT pausable — like basket redeem, exit is the hard floor.
    function redeem(uint256 id, address to, uint256 minPayout) external nonReentrant returns (uint256 payout) {
        if (ownerOf(id) != msg.sender) revert NotOwner();
        if (to == address(0)) revert ZeroAddress();
        Bond memory b = bonds[id];
        (, uint256 fee, bool early) = preview(id);
        delete bonds[id];
        _burn(id);
        uint256 gross = VAULT.redeem(b.shares, address(this), address(this));
        fee = Math.min(fee, gross);
        payout = gross - fee;
        if (payout < minPayout) revert Slippage(payout, minPayout);
        if (fee != 0) ASSET.safeTransfer(feeRecipient, fee);
        ASSET.safeTransfer(to, payout);
        emit BondRedeemed(id, to, payout, fee, early);
    }

    // ═════════════════ admin ═════════════════

    function setTerm(uint64 term, bool enabled) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (term < 1 days || term > 5 * 365 days) revert BadTerm(term);
        isTerm[term] = enabled;
        emit TermSet(term, enabled);
    }

    /// @dev Applies to existing bonds too (fees are computed at redemption). Bounded by caps.
    function setFees(uint256 mgmtFeeBps_, uint256 earlyExitBps_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (mgmtFeeBps_ > MAX_MGMT_FEE_BPS || earlyExitBps_ > MAX_EARLY_EXIT_BPS) revert FeeTooHigh();
        mgmtFeeBps = mgmtFeeBps_;
        earlyExitBps = earlyExitBps_;
        emit FeesSet(mgmtFeeBps_, earlyExitBps_);
    }

    function setFeeRecipient(address r) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (r == address(0)) revert ZeroAddress();
        feeRecipient = r;
        emit FeeRecipientSet(r);
    }

    function setMinDeposit(uint256 m) external onlyRole(DEFAULT_ADMIN_ROLE) {
        minDeposit = m;
        emit MinDepositSet(m);
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    function supportsInterface(bytes4 i) public view override(ERC721, AccessControl) returns (bool) {
        return super.supportsInterface(i);
    }
}

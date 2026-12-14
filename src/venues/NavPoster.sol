// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

interface INavTarget {
    function nav() external view returns (uint256);
    function setNav(uint256 newNav) external;
}

/// @title NavPoster — rate-limited NAV posting for GlvVault-style venues
/// @notice GlvVault.setNav limits each post to `maxNavMoveBps` from the LAST post, but not how often a post can be
///         made, so a NAV_ROLE key can chain small posts into any move without the Safe (reported 2026-12-12).
///         This contract takes NAV_ROLE in the keeper's place and adds what the vault lacks:
///           - a cap on the TOTAL move within a window (`maxWindowMoveBps` from the window's anchor price), and
///           - a minimum time between posts (`minInterval`).
///         The vault's own per-post check still applies to every post. A move beyond the window cap is the Safe's:
///         `forceNav` on the vault, then `resetAnchor` here. Worst case across one window boundary is twice the cap
///         (a full move at the end of one window and again at the start of the next).
contract NavPoster is AccessControl, Pausable {
    bytes32 public constant KEEPER_ROLE = keccak256("KEEPER_ROLE");
    uint256 public constant BPS = 10_000;
    uint256 public constant MAX_WINDOW_MOVE_CAP_BPS = 1_000; // the Safe can never allow more than 10% per window
    uint256 public constant MIN_WINDOW = 1 hours;
    uint256 public constant MIN_INTERVAL_FLOOR = 5 minutes; // posts are always spaced, whatever the Safe sets

    struct Track {
        bool allowed;
        uint64 anchorAt; // when the current window started
        uint64 lastPostAt;
        uint256 anchorNav; // the vault's price when the window started
    }

    mapping(address vault => Track) public tracks;
    uint256 public window = 1 days;
    uint256 public maxWindowMoveBps = 500;
    uint256 public minInterval = 15 minutes;

    event Posted(address indexed vault, uint256 oldNav, uint256 newNav, uint256 anchorNav);
    event VaultSet(address indexed vault, bool allowed);
    event AnchorReset(address indexed vault, uint256 anchorNav);
    event LimitsSet(uint256 window, uint256 maxWindowMoveBps, uint256 minInterval);

    error ZeroAddress();
    error BadConfig();
    error NotAllowed(address vault);
    error TooSoon(uint256 nextAt);
    error WindowMoveTooLarge(uint256 anchorNav, uint256 newNav);

    constructor(address admin, address keeper, address[] memory vaults) {
        if (admin == address(0) || keeper == address(0)) revert ZeroAddress();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(KEEPER_ROLE, keeper);
        for (uint256 i; i < vaults.length; ++i) _setVault(vaults[i], true);
    }

    // ─── keeper ──────────────────────────────────────────────────────────────────────────────────

    /// @notice Post a new price to `vault`, within the window cap and the minimum interval.
    function post(address vault, uint256 newNav) external onlyRole(KEEPER_ROLE) whenNotPaused {
        Track storage t = tracks[vault];
        if (!t.allowed) revert NotAllowed(vault);
        uint256 next = uint256(t.lastPostAt) + minInterval;
        if (t.lastPostAt != 0 && block.timestamp < next) revert TooSoon(next);
        uint256 current = INavTarget(vault).nav();
        if (t.anchorNav == 0 || block.timestamp >= uint256(t.anchorAt) + window) {
            t.anchorNav = current; // a new window starts from where the price is now
            t.anchorAt = uint64(block.timestamp);
        }
        uint256 a = t.anchorNav;
        uint256 diff = newNav > a ? newNav - a : a - newNav;
        if (diff * BPS > a * maxWindowMoveBps) revert WindowMoveTooLarge(a, newNav);
        t.lastPostAt = uint64(block.timestamp);
        INavTarget(vault).setNav(newNav); // the vault still enforces its own per-post limit
        emit Posted(vault, current, newNav, a);
    }

    // ─── admin (the Safe) ────────────────────────────────────────────────────────────────────────

    function setVault(address vault, bool allowed) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setVault(vault, allowed);
    }

    /// @notice After the Safe moves a vault's price itself (forceNav), start a fresh window from that price.
    function resetAnchor(address vault) external onlyRole(DEFAULT_ADMIN_ROLE) {
        Track storage t = tracks[vault];
        if (!t.allowed) revert NotAllowed(vault);
        t.anchorNav = INavTarget(vault).nav();
        t.anchorAt = uint64(block.timestamp);
        emit AnchorReset(vault, t.anchorNav);
    }

    function setLimits(uint256 window_, uint256 maxWindowMoveBps_, uint256 minInterval_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (window_ < MIN_WINDOW || maxWindowMoveBps_ == 0 || maxWindowMoveBps_ > MAX_WINDOW_MOVE_CAP_BPS || minInterval_ < MIN_INTERVAL_FLOOR || minInterval_ > window_) {
            revert BadConfig();
        }
        window = window_;
        maxWindowMoveBps = maxWindowMoveBps_;
        minInterval = minInterval_;
        emit LimitsSet(window_, maxWindowMoveBps_, minInterval_);
    }

    function pause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    function _setVault(address vault, bool allowed) internal {
        if (vault == address(0)) revert ZeroAddress();
        Track storage t = tracks[vault];
        t.allowed = allowed;
        if (allowed) {
            t.anchorNav = INavTarget(vault).nav();
            t.anchorAt = uint64(block.timestamp);
        }
        emit VaultSet(vault, allowed);
    }
}

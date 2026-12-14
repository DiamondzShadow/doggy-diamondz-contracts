// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {GlvVault} from "../src/venues/GlvVault.sol";
import {NavPoster} from "../src/venues/NavPoster.sol";
import {MockERC20} from "./mocks/Mocks.sol";

/// Offline: the GlvVault NAV can be walked past maxNavMoveBps by chaining posts (report 2026-12-12), and NavPoster,
/// holding NAV_ROLE instead of the keeper, caps the total move per window and the posting rate.
/// Just enough of GMX's GlvRouter for the vault's constructor (it reads the router and data store addresses).
contract StubGlvRouter {
    function router() external pure returns (address) {
        return address(0x2001);
    }

    function dataStore() external pure returns (address) {
        return address(0x2002);
    }
}

contract NavPosterTest is Test {
    address constant SAFE = address(0x5AFE);
    address constant KEEPER = address(0xBEEF);
    GlvVault vault;
    NavPoster poster;
    bytes32 NAV_ROLE;

    function setUp() public {
        vm.warp(1_800_000_000);
        MockERC20 usdc = new MockERC20("USDC", 6);
        MockERC20 glv = new MockERC20("GLV", 18);
        vault = new GlvVault(SAFE, KEEPER, address(usdc), address(glv), address(new StubGlvRouter()), address(0x1002), "Shadow GLV", "sGLV");
        NAV_ROLE = vault.NAV_ROLE();
        vm.prank(SAFE);
        vault.forceNav(1e18); // first price comes from the Safe
    }

    function _usePoster() internal {
        address[] memory vs = new address[](1);
        vs[0] = address(vault);
        poster = new NavPoster(SAFE, KEEPER, vs);
        vm.startPrank(SAFE);
        vault.grantRole(NAV_ROLE, address(poster));
        vault.revokeRole(NAV_ROLE, KEEPER);
        vm.stopPrank();
    }

    /// The reported issue, reproduced: chained posts, each under 3%, reach 10x in one block without the Safe.
    function test_withoutPoster_keeperChainsPostsTo10x() public {
        vm.startPrank(KEEPER);
        uint256 nav = 1e18;
        for (uint256 i; i < 80; ++i) {
            nav = (nav * 10_299) / 10_000;
            vault.setNav(nav);
        }
        vm.stopPrank();
        assertGt(vault.nav(), 10e18, "keeper walked the price past 10x");
        // a single over-limit post is still refused: the per-post check exists, it just doesn't bound the total
        uint256 doubled = vault.nav() * 2;
        vm.prank(KEEPER);
        vm.expectRevert();
        vault.setNav(doubled);
    }

    function test_keeperCannotPostDirectlyOnceThePosterHoldsTheRole() public {
        _usePoster();
        vm.prank(KEEPER);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, KEEPER, NAV_ROLE));
        vault.setNav(1.01e18);
    }

    function test_posterRefusesChainedPostsInOneBlock() public {
        _usePoster();
        vm.startPrank(KEEPER);
        poster.post(address(vault), 1.02e18);
        vm.expectRevert(abi.encodeWithSelector(NavPoster.TooSoon.selector, block.timestamp + 15 minutes));
        poster.post(address(vault), 1.04e18);
        vm.stopPrank();
    }

    function test_posterCapsTheTotalMovePerWindow() public {
        _usePoster();
        vm.startPrank(KEEPER);
        poster.post(address(vault), 1.03e18); // +3% (vault's per-post max)
        skip(15 minutes);
        vm.expectRevert(abi.encodeWithSelector(NavPoster.WindowMoveTooLarge.selector, 1e18, 1.0506e18));
        poster.post(address(vault), 1.0506e18); // +2% more = 5.06% from the anchor: over the 5% window cap
        poster.post(address(vault), 1.05e18); // exactly 5%: allowed
        vm.stopPrank();
        assertEq(vault.nav(), 1.05e18);
    }

    /// The best a keeper key can do in a day: post the maximum every 15 minutes, all day. It stays within 5%.
    function test_aFullDayOfMaxPostsStaysWithinTheCap() public {
        _usePoster();
        vm.startPrank(KEEPER);
        for (uint256 i; i < 95; ++i) {
            uint256 cap = 1.05e18;
            uint256 want = (vault.nav() * 10_299) / 10_000;
            try poster.post(address(vault), want > cap ? cap : want) {} catch {}
            skip(15 minutes);
        }
        vm.stopPrank();
        assertLe(vault.nav(), 1.05e18, "a whole day of posts stays within the window cap");
    }

    function test_newWindowStartsFromTheCurrentPrice() public {
        _usePoster();
        vm.startPrank(KEEPER);
        poster.post(address(vault), 1.03e18);
        skip(15 minutes);
        poster.post(address(vault), 1.05e18);
        skip(1 days);
        poster.post(address(vault), 1.08e18); // new window anchored at 1.05: +2.9%
        skip(15 minutes);
        vm.expectRevert(abi.encodeWithSelector(NavPoster.WindowMoveTooLarge.selector, 1.05e18, 1.11e18));
        poster.post(address(vault), 1.11e18); // 5.7% from 1.05
        vm.stopPrank();
    }

    function test_safeMovesThePriceThenResetsTheAnchor() public {
        _usePoster();
        vm.startPrank(SAFE);
        vault.forceNav(1.5e18); // a real move bigger than any window: the Safe's call
        poster.resetAnchor(address(vault));
        vm.stopPrank();
        vm.prank(KEEPER);
        poster.post(address(vault), 1.53e18); // +2% from the new anchor
        assertEq(vault.nav(), 1.53e18);
    }

    function test_onlyTheKeeperPosts_onlyAllowedVaults_pause() public {
        _usePoster();
        vm.prank(address(0xBAD));
        vm.expectRevert();
        poster.post(address(vault), 1.01e18);

        vm.prank(KEEPER);
        vm.expectRevert(abi.encodeWithSelector(NavPoster.NotAllowed.selector, address(0x1234)));
        poster.post(address(0x1234), 1e18);

        vm.prank(SAFE);
        poster.pause();
        vm.prank(KEEPER);
        vm.expectRevert();
        poster.post(address(vault), 1.01e18);
    }

    function test_limitsAreBounded() public {
        _usePoster();
        vm.startPrank(SAFE);
        vm.expectRevert(NavPoster.BadConfig.selector);
        poster.setLimits(1 days, 1_001, 15 minutes); // never above 10% per window
        vm.expectRevert(NavPoster.BadConfig.selector);
        poster.setLimits(30 minutes, 300, 15 minutes); // window at least 1 hour
        vm.expectRevert(NavPoster.BadConfig.selector);
        poster.setLimits(1 hours, 300, 2 hours); // interval no longer than the window
        vm.expectRevert(NavPoster.BadConfig.selector);
        poster.setLimits(1 days, 300, 4 minutes); // posts always at least 5 minutes apart
        poster.setLimits(12 hours, 300, 30 minutes);
        vm.stopPrank();
        vm.prank(KEEPER);
        vm.expectRevert();
        poster.setLimits(1 days, 1_000, 0);
    }

    /// Fixed windows: the most a keeper key can move the price across one window boundary is twice the cap
    /// (5% at the end of a window, 5% more from that price at the start of the next), never more.
    function test_acrossAWindowBoundaryTheMoveIsAtMostTwiceTheCap() public {
        _usePoster();
        vm.startPrank(KEEPER);
        poster.post(address(vault), 1.03e18);
        skip(1 days - 15 minutes);
        poster.post(address(vault), 1.05e18); // end of window 1: +5% from 1.00
        skip(15 minutes); // window 2 starts, anchored at 1.05
        poster.post(address(vault), 1.0815e18); // +3% (the vault's per-post max)
        skip(15 minutes);
        poster.post(address(vault), 1.1025e18); // +5% from 1.05
        skip(15 minutes);
        vm.expectRevert(abi.encodeWithSelector(NavPoster.WindowMoveTooLarge.selector, 1.05e18, 1.11e18));
        poster.post(address(vault), 1.11e18);
        vm.stopPrank();
        assertEq(vault.nav(), 1.1025e18); // 10.25% in 45 minutes across the boundary: 1.05 x 1.05, the documented worst case
    }
}

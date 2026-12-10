// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Base} from "./ShadowBasket.t.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";

/// Several auctions side by side: a cut that needs several sells does not queue them one after another.
/// Seed (Base): $10k = 50% WETH ($3000), 30% WBTC ($100000), 20% USDC.
contract ShadowBasketMultiAuctionTest is Base {
    /// 50/30/20 -> 20/10/70: WETH is $3000 over, WBTC $2000 over, USDC $5000 under.
    function _cut() internal {
        address[] memory t = new address[](3);
        t[0] = address(weth);
        t[1] = address(wbtc);
        t[2] = address(usdc);
        uint256[] memory w = new uint256[](3);
        w[0] = 2000;
        w[1] = 1000;
        w[2] = 7000;
        vm.prank(admin);
        basket.startRebalance(t, w, 3 days, 200, 2000);
    }

    function _open(address sell, uint256 amount) internal returns (uint256 id) {
        uint256 fair = basket.fairPrice(sell, address(usdc));
        vm.prank(admin);
        id = basket.openAuction(sell, address(usdc), amount, fair * 10_020 / 10_000, fair * 9_850 / 10_000, 10 minutes);
    }

    function _solver() internal {
        usdc.mint(solver, 100_000e6);
        vm.prank(solver);
        usdc.approve(address(basket), type(uint256).max);
    }

    function test_twoSellsRunAtOnceAndFillIndependently() public {
        _cut();
        uint256 a = _open(address(weth), 0.5e18); // $1500
        uint256 b = _open(address(wbtc), 0.015e8); // $1500
        assertEq(b, a + 1);
        assertTrue(basket.auctionLive(a));
        assertTrue(basket.auctionLive(b));
        uint256[] memory live = basket.liveAuctions();
        assertEq(live.length, 2);

        _solver();
        vm.warp(block.timestamp + 5 minutes);
        vm.startPrank(solver);
        basket.bid(b, 0.015e8, type(uint256).max); // the second one first: order does not matter
        assertFalse(basket.auctionLive(b));
        assertTrue(basket.auctionLive(a));
        basket.bid(a, 0.5e18, type(uint256).max);
        vm.stopPrank();

        assertFalse(basket.auctionLive());
        assertEq(basket.liveAuctions().length, 0);
        assertEq(weth.balanceOf(solver), 0.5e18);
        assertEq(wbtc.balanceOf(solver), 0.015e8);
    }

    function test_aTokenCannotBeSoldTwiceAtOnce() public {
        address[] memory t = new address[](3);
        t[0] = address(weth);
        t[1] = address(wbtc);
        t[2] = address(usdc);
        uint256[] memory w = new uint256[](3);
        w[0] = 3500;
        w[1] = 3000;
        w[2] = 3500;
        vm.prank(admin);
        basket.startRebalance(t, w, 3 days, 200, 2000); // WETH $1500 over, WBTC on target, USDC $1500 under
        _open(address(weth), 0.3e18); // $900 on its way into USDC

        // WETH is already being sold: not twice at once
        uint256 fair = basket.fairPrice(address(weth), address(usdc));
        vm.prank(admin);
        vm.expectRevert(ShadowBasket.AuctionLive.selector);
        basket.openAuction(address(weth), address(usdc), 0.1e18, fair * 10_020 / 10_000, fair * 9_850 / 10_000, 10 minutes);
    }

    function test_deficitIsSharedNotDoubleCounted() public {
        // 50/30/20/0 -> 20/10/35/35: WETH $3000 over, WBTC $2000 over, USDC $1500 under, yUSDC $3500 under
        address[] memory t = new address[](4);
        t[0] = address(weth);
        t[1] = address(wbtc);
        t[2] = address(usdc);
        t[3] = address(yUsdc);
        uint256[] memory w = new uint256[](4);
        w[0] = 2000;
        w[1] = 1000;
        w[2] = 3500;
        w[3] = 3500;
        vm.prank(admin);
        basket.startRebalance(t, w, 3 days, 200, 2000);

        _open(address(weth), 0.49e18); // $1470 on its way into USDC: $30 of its deficit is left

        // USDC's balance has not moved yet, so without counting what is on its way a second $100 lot into USDC
        // would be allowed and the two auctions together would overfill it. It is refused: only $30 is left.
        uint256 fair = basket.fairPrice(address(wbtc), address(usdc));
        vm.prank(admin);
        vm.expectPartialRevert(ShadowBasket.AuctionTooBig.selector);
        basket.openAuction(address(wbtc), address(usdc), 0.001e8, fair * 10_020 / 10_000, fair * 9_850 / 10_000, 10 minutes);

        // the same WBTC can go into the token that still has room
        uint256 fairY = basket.fairPrice(address(wbtc), address(yUsdc));
        vm.prank(admin);
        uint256 id = basket.openAuction(address(wbtc), address(yUsdc), 0.015e8, fairY * 10_020 / 10_000, fairY * 9_850 / 10_000, 10 minutes);
        assertTrue(basket.auctionLive(id));
        assertEq(basket.liveAuctions().length, 2);

        // once the first one fills, its share of the deficit is real balance and nothing is double counted
        uint256 first = id - 1;
        _solver();
        vm.warp(block.timestamp + 5 minutes);
        vm.prank(solver);
        basket.bid(first, 0.49e18, type(uint256).max);
        assertEq(basket.liveAuctions().length, 1);
    }

    function test_aTokenCannotBeBoughtAndSoldAtOnce() public {
        _cut();
        _open(address(weth), 0.5e18); // buys USDC
        // selling USDC for WBTC while USDC is being bought: refused
        uint256 fair = basket.fairPrice(address(usdc), address(wbtc));
        vm.prank(admin);
        vm.expectRevert(ShadowBasket.AuctionLive.selector);
        basket.openAuction(address(usdc), address(wbtc), 100e6, fair * 10_020 / 10_000, fair * 9_850 / 10_000, 10 minutes);
    }

    function test_newTargetsCloseEveryAuction() public {
        _cut();
        uint256 a = _open(address(weth), 0.5e18);
        uint256 b = _open(address(wbtc), 0.015e8);
        _cut(); // supersedes the rebalance
        assertFalse(basket.auctionLive(a));
        assertFalse(basket.auctionLive(b));
        assertEq(basket.liveAuctions().length, 0);
        _solver();
        vm.prank(solver);
        vm.expectRevert(ShadowBasket.NoLiveAuction.selector);
        basket.bid(a, 0.1e18, type(uint256).max);
    }

    function test_anExpiredAuctionFreesItsTokenAndItsShareOfTheDeficit() public {
        _cut();
        uint256 a = _open(address(weth), 0.5e18);
        vm.warp(block.timestamp + 11 minutes); // expired, unfilled
        fWeth.set(3000e8);
        fWbtc.set(100_000e8);
        fUsdc.set(1e8);
        assertFalse(basket.auctionLive(a));
        uint256 b = _open(address(weth), 0.5e18); // the same token can be sold again
        assertTrue(basket.auctionLive(b));
        assertEq(basket.liveAuctions().length, 1);
    }

    function test_closeOneLeavesTheOther() public {
        _cut();
        uint256 a = _open(address(weth), 0.5e18);
        uint256 b = _open(address(wbtc), 0.015e8);
        vm.prank(admin);
        basket.closeAuction(a);
        assertFalse(basket.auctionLive(a));
        assertTrue(basket.auctionLive(b));
        vm.prank(alice);
        vm.expectRevert();
        basket.closeAuction(b);
    }

    function test_theOneAtATimeCallsStillWorkOnTheLatestAuction() public {
        _cut();
        _open(address(weth), 0.5e18);
        (address sell, address buy, uint256 rem,,,,,) = basket.auction();
        assertEq(sell, address(weth));
        assertEq(buy, address(usdc));
        assertEq(rem, 0.5e18);
        _solver();
        vm.warp(block.timestamp + 5 minutes);
        uint256 p = basket.currentPrice();
        vm.prank(solver);
        uint256 paid = basket.bid(0.5e18, type(uint256).max);
        assertEq(paid, (uint256(0.5e18) * p + 1e27 - 1) / 1e27);
        assertFalse(basket.auctionLive());
    }
}

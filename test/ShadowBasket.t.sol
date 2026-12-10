// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {MockERC20, MockFeed, MockVault} from "./mocks/Mocks.sol";

contract Base is Test {
    ShadowBasket basket;
    ChainlinkPriceOracle oracle;
    MockERC20 usdc; // 6 dec, $1
    MockERC20 weth; // 18 dec, $3000
    MockERC20 wbtc; // 8 dec, $100000
    MockFeed fUsdc;
    MockFeed fWeth;
    MockFeed fWbtc;
    MockVault yUsdc;

    address admin = makeAddr("safe");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address solver = makeAddr("solver");

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        usdc = new MockERC20("USDC", 6);
        weth = new MockERC20("WETH", 18);
        wbtc = new MockERC20("WBTC", 8);
        fUsdc = new MockFeed(8, 1e8);
        fWeth = new MockFeed(8, 3000e8);
        fWbtc = new MockFeed(8, 100_000e8);
        yUsdc = new MockVault(usdc);

        oracle = new ChainlinkPriceOracle(admin, address(0));
        vm.startPrank(admin);
        oracle.setFeed(address(usdc), address(fUsdc), 1 days);
        oracle.setFeed(address(weth), address(fWeth), 1 days);
        oracle.setFeed(address(wbtc), address(fWbtc), 1 days);
        oracle.setERC4626(address(yUsdc));
        basket = new ShadowBasket("Shadow Majors", "sMAJ", admin, address(oracle), treasury, 50, 100);
        basket.grantRole(basket.REBALANCE_MANAGER_ROLE(), admin);
        basket.grantRole(basket.AUCTION_LAUNCHER_ROLE(), admin);
        basket.grantRole(basket.PAUSER_ROLE(), admin);
        vm.stopPrank();

        // Seed $10k: 50% WETH, 30% WBTC, 20% USDC → 10_000e18 shares ($1/share)
        _fund(admin, 1e30);
        address[] memory t = new address[](3);
        t[0] = address(weth);
        t[1] = address(wbtc);
        t[2] = address(usdc);
        uint256[] memory a = new uint256[](3);
        a[0] = uint256(5_000e18) / 3000; // 1.6666 WETH
        a[1] = 3_000e8 / 100_000; // 0.03 WBTC
        a[2] = 2_000e6;
        vm.startPrank(admin);
        _approveAll(address(basket));
        basket.seed(t, a, 10_000e18, admin);
        vm.stopPrank();
    }

    function _fund(address who, uint256 n) internal {
        usdc.mint(who, n / 1e12);
        weth.mint(who, n);
        wbtc.mint(who, n / 1e10);
    }

    function _approveAll(address spender) internal {
        usdc.approve(spender, type(uint256).max);
        weth.approve(spender, type(uint256).max);
        wbtc.approve(spender, type(uint256).max);
        yUsdc.approve(spender, type(uint256).max);
    }

    function _max(uint256 n) internal pure returns (uint256[] memory m) {
        m = new uint256[](n);
        for (uint256 i; i < n; ++i) m[i] = type(uint256).max;
    }

    function _mint(address who, uint256 shares) internal {
        address[] memory t = basket.tokens();
        vm.prank(who);
        basket.mint(shares, who, t, _max(t.length));
    }
}

contract ShadowBasketTest is Base {
    function test_seed_deadShares() public view {
        assertEq(basket.balanceOf(basket.DEAD()), basket.DEAD_SHARES());
        assertEq(basket.totalSupply(), 10_000e18);
        assertApproxEqRel(basket.totalValue(), 10_000e18, 1e15);
    }

    function test_mint_proRata_roundsUp() public {
        _fund(alice, 1e30);
        vm.startPrank(alice);
        _approveAll(address(basket));
        vm.stopPrank();
        (, uint256[] memory need) = basket.previewMint(1_000e18);
        uint256 w0 = weth.balanceOf(address(basket));
        _mint(alice, 1_000e18);
        assertEq(weth.balanceOf(address(basket)) - w0, need[0]);
        // 0.5% mint fee to treasury
        assertEq(basket.balanceOf(alice), 995e18);
        assertEq(basket.balanceOf(treasury), 5e18);
    }

    function test_mint_belowMinimumReverts() public {
        assertEq(basket.minMintUsd(), 4.5e18, "default entry floor is $4.50");
        // $1/share basket: 4 shares ≈ $4 < the $4.50 floor
        _fund(alice, 1e30);
        vm.startPrank(alice);
        _approveAll(address(basket));
        address[] memory t = basket.tokens();
        vm.expectPartialRevert(ShadowBasket.BelowMinimumEntry.selector);
        basket.mint(4e18, alice, t, _max(3));
        basket.mint(4.75e18, alice, t, _max(3)); // what a $5 zap lands as: clears
        vm.stopPrank();
    }

    function test_mint_revertsIfBasketChanged() public {
        address[] memory wrong = new address[](2);
        wrong[0] = address(weth);
        wrong[1] = address(wbtc);
        vm.prank(alice);
        vm.expectRevert(ShadowBasket.BasketChanged.selector);
        basket.mint(1e18, alice, wrong, _max(2));
    }

    function test_mint_slippage() public {
        address[] memory t = basket.tokens();
        uint256[] memory m = new uint256[](3);
        vm.prank(alice);
        vm.expectRevert();
        basket.mint(1e18, alice, t, m);
    }

    function test_redeem_worksWhilePaused() public {
        vm.prank(admin);
        basket.pause();
        uint256 w0 = weth.balanceOf(admin);
        vm.prank(admin);
        basket.redeem(1_000e18, admin, new uint256[](0), 0);
        assertGt(weth.balanceOf(admin), w0);
    }

    function test_mint_blockedWhilePaused() public {
        vm.prank(admin);
        basket.pause();
        address[] memory t = basket.tokens();
        vm.prank(admin);
        vm.expectRevert();
        basket.mint(1e18, admin, t, _max(3));
    }

    function test_redeem_skipMask_escapesBlockedToken() public {
        usdc.setBlocked(admin, true);
        vm.prank(admin);
        vm.expectRevert();
        basket.redeem(1_000e18, admin, new uint256[](0), 0);
        // skip USDC (index 2) — WETH + WBTC still come out
        uint256 w0 = weth.balanceOf(admin);
        vm.prank(admin);
        basket.redeem(1_000e18, admin, new uint256[](0), 1 << 2);
        assertGt(weth.balanceOf(admin), w0);
    }

    function test_redeem_noOracleDependency() public {
        fWeth.setUpdatedAt(1); // stale
        fWbtc.set(-1); // invalid
        vm.prank(admin);
        basket.redeem(1_000e18, admin, new uint256[](0), 0);
    }

    function test_mintRedeem_roundTripNeverProfits() public {
        _fund(alice, 1e30);
        vm.startPrank(alice);
        _approveAll(address(basket));
        uint256 w0 = weth.balanceOf(alice);
        uint256 b0 = wbtc.balanceOf(alice);
        uint256 u0 = usdc.balanceOf(alice);
        vm.stopPrank();
        _mint(alice, 777e18 + 13);
        uint256 s = basket.balanceOf(alice);
        vm.prank(alice);
        basket.redeem(s, alice, new uint256[](0), 0);
        assertLe(weth.balanceOf(alice), w0);
        assertLe(wbtc.balanceOf(alice), b0);
        assertLe(usdc.balanceOf(alice), u0);
    }

    function test_tvlFee_accrues() public {
        vm.warp(block.timestamp + 365 days);
        basket.accrueFees();
        // 1% / yr of 10_000e18
        assertApproxEqRel(basket.balanceOf(treasury), 100e18, 1e15);
    }

    // ───────── auctions ─────────

    function _startRebalance() internal {
        // target: 30% WETH, 30% WBTC, 40% yUSDC (stable sleeve moves into the yield vault)
        address[] memory t = new address[](3);
        t[0] = address(weth);
        t[1] = address(wbtc);
        t[2] = address(yUsdc);
        uint256[] memory w = new uint256[](3);
        w[0] = 3000;
        w[1] = 3000;
        w[2] = 4000;
        vm.prank(admin);
        basket.startRebalance(t, w, 1 days, 200, 5000);
    }

    function test_auction_floorEnforcedAtOpen() public {
        _startRebalance();
        uint256 fair = basket.fairPrice(address(weth), address(usdc));
        vm.prank(admin);
        vm.expectRevert(); // USDC isn't a target (weight 0) → not underweight
        basket.openAuction(address(weth), address(usdc), 1e17, fair, fair, 1 hours);

        uint256 fairY = basket.fairPrice(address(weth), address(yUsdc));
        vm.prank(admin);
        vm.expectRevert(); // 5% under oracle > 2% max discount
        basket.openAuction(address(weth), address(yUsdc), 1e17, fairY, fairY * 95 / 100, 1 hours);
    }

    function test_auction_sizeCapped() public {
        _startRebalance();
        uint256 fairY = basket.fairPrice(address(weth), address(yUsdc));
        vm.prank(admin);
        vm.expectRevert(); // excess WETH is $2000 ≈ 0.667 WETH; 1 WETH too big
        basket.openAuction(address(weth), address(yUsdc), 1e18, fairY * 102 / 100, fairY * 99 / 100, 1 hours);
    }

    function test_auction_fullFlow_addsYieldComponent() public {
        _startRebalance();
        uint256 fairY = basket.fairPrice(address(weth), address(yUsdc));
        vm.prank(admin);
        basket.openAuction(address(weth), address(yUsdc), 0.5e18, fairY * 102 / 100, fairY * 99 / 100, 1 hours);

        // solver gets yUSDC by depositing USDC into the vault
        usdc.mint(solver, 10_000e6);
        vm.startPrank(solver);
        usdc.approve(address(yUsdc), type(uint256).max);
        yUsdc.deposit(10_000e6, solver);
        yUsdc.approve(address(basket), type(uint256).max);
        vm.warp(block.timestamp + 30 minutes); // price ~ halfway: fair × 1.005
        uint256 p = basket.currentPrice();
        uint256 paid = basket.bid(0.5e18, type(uint256).max);
        vm.stopPrank();

        assertTrue(basket.isComponent(address(yUsdc)));
        assertEq(paid, (uint256(0.5e18) * p + 1e27 - 1) / 1e27);
        assertGe(paid, 1500e6 * 99 / 100); // 0.5 WETH ≈ $1500
        assertEq(weth.balanceOf(solver), 0.5e18);
    }

    function test_bid_revertsWhenOracleMovesUp() public {
        _startRebalance();
        uint256 fairY = basket.fairPrice(address(weth), address(yUsdc));
        vm.prank(admin);
        basket.openAuction(address(weth), address(yUsdc), 0.5e18, fairY * 102 / 100, fairY * 99 / 100, 1 hours);
        fWeth.set(3300e8); // ETH +10% mid-auction → old price now far under fair
        usdc.mint(solver, 10_000e6);
        vm.startPrank(solver);
        usdc.approve(address(yUsdc), type(uint256).max);
        yUsdc.deposit(10_000e6, solver);
        yUsdc.approve(address(basket), type(uint256).max);
        vm.expectRevert();
        basket.bid(0.1e18, type(uint256).max);
        vm.stopPrank();
    }

    function test_auction_expiresAndRequiresRole() public {
        _startRebalance();
        uint256 fairY = basket.fairPrice(address(weth), address(yUsdc));
        vm.prank(alice);
        vm.expectRevert();
        basket.openAuction(address(weth), address(yUsdc), 0.1e18, fairY, fairY, 1 hours);
        vm.prank(admin);
        basket.openAuction(address(weth), address(yUsdc), 0.1e18, fairY, fairY, 1 hours);
        vm.warp(block.timestamp + 2 hours);
        assertFalse(basket.auctionLive());
        vm.expectRevert(ShadowBasket.NoLiveAuction.selector);
        basket.bid(1, type(uint256).max);
    }

    function test_soldOutComponentRemoved() public {
        // target 0 for USDC → sell all USDC for WBTC
        address[] memory t = new address[](2);
        t[0] = address(weth);
        t[1] = address(wbtc);
        uint256[] memory w = new uint256[](2);
        w[0] = 5000;
        w[1] = 5000;
        vm.prank(admin);
        basket.startRebalance(t, w, 1 days, 200, 10_000);
        uint256 bal = usdc.balanceOf(address(basket));
        uint256 fair = basket.fairPrice(address(usdc), address(wbtc));
        vm.prank(admin);
        basket.openAuction(address(usdc), address(wbtc), bal, fair, fair, 1 hours);
        wbtc.mint(solver, 1e8);
        vm.startPrank(solver);
        wbtc.approve(address(basket), type(uint256).max);
        basket.bid(bal, type(uint256).max);
        vm.stopPrank();
        assertFalse(basket.isComponent(address(usdc)));
        assertEq(basket.tokens().length, 2);
    }

    function test_oracle_staleReverts() public {
        fWeth.setUpdatedAt(block.timestamp - 2 days);
        vm.expectRevert();
        oracle.price(address(weth));
    }

    function test_oracle_sequencerGrace() public {
        MockFeed seq = new MockFeed(0, 0);
        seq.setStartedAt(block.timestamp - 10 minutes);
        ChainlinkPriceOracle o2 = new ChainlinkPriceOracle(admin, address(seq));
        vm.prank(admin);
        o2.setFeed(address(weth), address(fWeth), 1 days);
        vm.expectRevert(ChainlinkPriceOracle.SequencerGrace.selector);
        o2.price(address(weth));
        seq.set(1); // down
        vm.expectRevert(ChainlinkPriceOracle.SequencerDown.selector);
        o2.price(address(weth));
    }

    function test_erc4626Price() public view {
        assertEq(oracle.price(address(yUsdc)), 1e18);
    }
}

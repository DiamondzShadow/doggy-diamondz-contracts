// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";

interface IRobinhoodStock {
    function uiMultiplier() external view returns (uint256);
}

/// Robinhood Stock Tokens (ERC-8056, Robinhood Chain) as V16 basket components. Fork; set RH_RPC to run.
///
/// ⚠️ LEGAL GATE (memory D.6): Stock Tokens are NOT available to US persons. A stock-bearing basket needs a
///    non-US operator, eligibility gating and counsel sign-off BEFORE mainnet. This test only proves mechanics.
///
/// Pricing: Chainlink tokenized-equity feeds publish price × the token's uiMultiplier (docs: "Token Price =
/// Underlying Equity Market Price × Multiplier"), i.e. per-TOKEN value — so the plain FEED kind is correct.
/// Feeds flatline on weekends/holidays and freeze during corporate-action pauses ⇒ 3-day staleness.
contract StockBasketForkTest is Test {
    // Robinhood Chain (4663) — tokens from the chain explorer, feeds from Chainlink's directory (2026-11-17)
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant FEED_USDG = 0x61B7e5650328764B076A108EFF5fa7282a1B9aD2;
    address constant NVDA = 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;
    address constant FEED_NVDA = 0x379EC4f7C378F34a1B47E4F3cbeBCbAC3E8E9F15;
    address constant SPY = 0x117cc2133c37B721F49dE2A7a74833232B3B4C0C;
    address constant FEED_SPY = 0x319724394D3A0e3669269846abE664Cd621f9f6A;
    address constant GLD = 0xC9a981FEE1F9DEc688bb123ccDeCc63D0deBFC4e;
    address constant FEED_GLD = 0x470A51258068043bd43dC0a56245625C9fE86eB0;
    address constant SGOV = 0x92FD66527192E3e61d4DDd13322Aa222DE86F9B5;
    address constant FEED_SGOV = 0xa0DF4ee0fFf975306345875E3548Fcc519577A11;

    ChainlinkPriceOracle oracle;
    ShadowBasket basket;
    address safe = makeAddr("safe");
    address user = makeAddr("user");
    bool forked;

    function setUp() public {
        string memory rpc = vm.envOr("RH_RPC", string(""));
        if (bytes(rpc).length == 0) {
            // No RPC configured: SKIP loudly. A bare `return` here let every test in
            // this suite report green while asserting nothing against a live chain.
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        forked = true;
        oracle = new ChainlinkPriceOracle(safe, address(0)); // no sequencer-uptime feed on RH
        vm.startPrank(safe);
        oracle.setFeed(USDG, FEED_USDG, 1 days);
        oracle.setFeed(NVDA, FEED_NVDA, 3 days);
        oracle.setFeed(SPY, FEED_SPY, 3 days);
        oracle.setFeed(GLD, FEED_GLD, 3 days);
        oracle.setFeed(SGOV, FEED_SGOV, 3 days);
        basket = new ShadowBasket("Shadow US Majors+Gold", "sUSMG", safe, address(oracle), safe, 200, 200);
        basket.grantRole(basket.REBALANCE_MANAGER_ROLE(), safe);
        basket.grantRole(basket.AUCTION_LAUNCHER_ROLE(), safe);
        vm.stopPrank();
    }

    function test_stockPricesArePerToken() public view {
        // multiplier > 1 on NVDA/SPY/SGOV; the feed already includes it — sanity: SGOV (T-bill ETF ~$100) per token
        assertGt(IRobinhoodStock(SGOV).uiMultiplier(), 1e18);
        uint256 sgov = oracle.price(SGOV);
        assertGt(sgov, 99e18);
        assertLt(sgov, 110e18);
        assertGt(oracle.price(NVDA), 1e18);
        assertGt(oracle.price(SPY), 100e18);
        assertGt(oracle.price(GLD), 100e18);
    }

    function _seed() internal returns (address[] memory t) {
        // $1000: NVDA 25 / SPY 30 / GLD 20 / SGOV 15 / USDG 10
        t = new address[](5);
        t[0] = NVDA; t[1] = SPY; t[2] = GLD; t[3] = SGOV; t[4] = USDG;
        uint256[5] memory usd = [uint256(250e18), 300e18, 200e18, 150e18, 100e18];
        uint256[] memory a = new uint256[](5);
        vm.startPrank(safe);
        for (uint256 i; i < 5; ++i) {
            uint256 dec = t[i] == USDG ? 6 : 18;
            a[i] = (usd[i] * 10 ** dec) / oracle.price(t[i]);
            deal(t[i], safe, a[i]);
            IERC20(t[i]).approve(address(basket), type(uint256).max);
        }
        basket.seed(t, a, 1000e18, safe);
        vm.stopPrank();
    }

    /// Proves ERC-8056 stock tokens can be held by, minted into and redeemed out of a basket contract.
    function test_stockBasket_seedMintRedeemInKind() public {
        _seed();
        assertApproxEqRel(basket.totalValue(), 1000e18, 0.01e18, "NAV ~ $1000");
        (address[] memory toks, uint256[] memory need) = basket.previewMint(200e18);
        for (uint256 i; i < toks.length; ++i) {
            deal(toks[i], user, need[i]);
            vm.prank(user);
            IERC20(toks[i]).approve(address(basket), type(uint256).max);
        }
        vm.prank(user);
        basket.mint(200e18, user, toks, need);
        uint256 shares = basket.balanceOf(user);
        uint256 nvdaBefore = IERC20(NVDA).balanceOf(user);
        vm.prank(user);
        basket.redeem(shares, user, new uint256[](0), 0);
        assertGt(IERC20(NVDA).balanceOf(user), nvdaBefore, "redeem pays NVDA in kind");
    }

    function test_stockBasket_auctionSellsSpyForGld() public {
        address[] memory t = _seed();
        uint256[] memory w = new uint256[](5);
        w[0] = 2500; w[1] = 2000; w[2] = 3000; w[3] = 1500; w[4] = 1000; // SPY 30 → 20, GLD 20 → 30
        vm.startPrank(safe);
        basket.startRebalance(t, w, 3 days, 200, 1000);
        uint256 fair = basket.fairPrice(SPY, GLD);
        uint256 sellSpy = (90e18 * 1e18) / oracle.price(SPY); // ~$90 of SPY
        basket.openAuction(SPY, GLD, sellSpy, fair * 10_200 / 10_000, fair * 9_850 / 10_000, 1 hours);
        vm.stopPrank();

        address solver = makeAddr("solver");
        deal(GLD, solver, 10e18);
        vm.startPrank(solver);
        IERC20(GLD).approve(address(basket), type(uint256).max);
        basket.bid(sellSpy, type(uint256).max);
        vm.stopPrank();
        assertEq(IERC20(SPY).balanceOf(solver), sellSpy, "solver received SPY");
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";

/// Gold on Arbitrum as V16 basket components (fork; set ARB_RPC, otherwise every test is a no-op).
/// XAUt0 (1 token = 1 troy oz, LayerZero OFT) priced by Chainlink XAU/USD; PAXG by Chainlink PAXG/USD.
/// Arbitrum gold DEX depth is thin (2026-11-17: $10k → ~$9.1k via USDT0/XAUt0 0.3%), so gold is held in kind and
/// rebalanced only through small Chainlink-floored Dutch auctions — solvers can bridge XAUt0 in from where it is deep.
/// XAU/PAXG feeds pause over weekends ⇒ 3-day staleness (the oracle maximum).
contract GoldBasketForkTest is Test {
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant WBTC = 0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f;
    address constant XAUT0 = 0x40461291347e1eCbb09499F3371D3f17f10d7159;
    address constant PAXG = 0xfEb4DfC8C4Cf7Ed305bb08065D08eC6ee6728429;
    address constant FEED_USDC = 0x50834F3163758fcC1Df9973b6e91f0F0F0434aD3;
    address constant FEED_ETH = 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612;
    address constant FEED_WBTC = 0xd0C7101eACbB49F3deCcCc166d238410D6D46d57;
    address constant FEED_XAU = 0x1F954Dc24a49708C26E0C1777f16750B5C6d5a2c;
    address constant FEED_PAXG = 0x2BA975D4D7922cD264267Af16F3bD177F206FE3c;
    address constant SEQ = 0xFdB631F5EE196F0ed6FAa767959853A9F217697D;

    ChainlinkPriceOracle oracle;
    ShadowBasket basket;
    address safe = makeAddr("safe");
    address user = makeAddr("user");
    bool forked;

    function setUp() public {
        string memory rpc = vm.envOr("ARB_RPC", string(""));
        if (bytes(rpc).length == 0) {
            // No RPC configured: SKIP loudly. A bare `return` here let every test in
            // this suite report green while asserting nothing against a live chain.
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        forked = true;
        oracle = new ChainlinkPriceOracle(safe, SEQ);
        vm.startPrank(safe);
        oracle.setFeed(USDC, FEED_USDC, 1 days);
        oracle.setFeed(WETH, FEED_ETH, 1 days);
        oracle.setFeed(WBTC, FEED_WBTC, 1 days);
        oracle.setFeed(XAUT0, FEED_XAU, 3 days); // 1 XAUt0 = 1 troy oz
        oracle.setFeed(PAXG, FEED_PAXG, 3 days);
        basket = new ShadowBasket("Shadow Hard Assets", "sHARD", safe, address(oracle), safe, 200, 200);
        basket.grantRole(basket.REBALANCE_MANAGER_ROLE(), safe);
        basket.grantRole(basket.AUCTION_LAUNCHER_ROLE(), safe);
        vm.stopPrank();
    }

    function test_goldPricesAgreeAndAreSane() public view {
        uint256 xau = oracle.price(XAUT0);
        uint256 paxg = oracle.price(PAXG);
        assertGt(xau, 1000e18);
        assertLt(xau, 20_000e18);
        assertApproxEqRel(paxg, xau, 0.03e18, "PAXG and XAUt0 both ~1 oz");
        assertEq(oracle.valueOf(XAUT0, 1e6), xau, "1 XAUt0 (6 dec) = 1 oz");
        assertEq(oracle.valueOf(PAXG, 1e18), paxg, "1 PAXG (18 dec) = 1 oz");
    }

    function _seed() internal returns (address[] memory t) {
        // $1000 basket: 30% WETH, 25% WBTC, 20% XAUt0, 10% PAXG, 15% USDC
        t = new address[](5);
        t[0] = WETH; t[1] = WBTC; t[2] = XAUT0; t[3] = PAXG; t[4] = USDC;
        uint256[5] memory usd = [uint256(300e18), 250e18, 200e18, 100e18, 150e18];
        uint256[] memory a = new uint256[](5);
        vm.startPrank(safe);
        for (uint256 i; i < 5; ++i) {
            uint256 dec = t[i] == USDC || t[i] == XAUT0 ? 6 : (t[i] == WBTC ? 8 : 18);
            a[i] = (usd[i] * 10 ** dec) / oracle.price(t[i]);
            deal(t[i], safe, a[i]);
            IERC20(t[i]).approve(address(basket), type(uint256).max);
        }
        basket.seed(t, a, 1000e18, safe);
        vm.stopPrank();
    }

    function test_goldBasket_seedMintRedeemInKind() public {
        _seed();
        assertApproxEqRel(basket.totalValue(), 1000e18, 0.01e18, "NAV ~ $1000");

        (address[] memory toks, uint256[] memory need) = basket.previewMint(250e18); // ~$250 in kind
        for (uint256 i; i < toks.length; ++i) {
            deal(toks[i], user, need[i]);
            vm.prank(user);
            IERC20(toks[i]).approve(address(basket), type(uint256).max);
        }
        vm.prank(user);
        basket.mint(250e18, user, toks, need);
        uint256 shares = basket.balanceOf(user);

        uint256 goldBefore = IERC20(XAUT0).balanceOf(user);
        vm.prank(user);
        basket.redeem(shares, user, new uint256[](0), 0);
        assertGt(IERC20(XAUT0).balanceOf(user), goldBefore, "redeem pays XAUt0 in kind");
    }

    function test_goldBasket_auctionBuysGoldWithUsdc() public {
        address[] memory t = _seed();
        // raise gold: XAUt0 20 → 30, USDC 15 → 5
        uint256[] memory w = new uint256[](5);
        w[0] = 3000; w[1] = 2500; w[2] = 3000; w[3] = 1000; w[4] = 500;
        vm.startPrank(safe);
        basket.startRebalance(t, w, 3 days, 200, 1000); // ≤10% of NAV per auction
        uint256 fair = basket.fairPrice(USDC, XAUT0); // XAUt0 raw per USDC raw ×1e27
        basket.openAuction(USDC, XAUT0, 80e6, fair * 10_200 / 10_000, fair * 9_850 / 10_000, 1 hours);
        vm.stopPrank();

        address solver = makeAddr("solver");
        deal(XAUT0, solver, 1e6); // 1 oz
        vm.startPrank(solver);
        IERC20(XAUT0).approve(address(basket), type(uint256).max);
        uint256 usdcBefore = IERC20(USDC).balanceOf(solver);
        basket.bid(80e6, type(uint256).max);
        vm.stopPrank();
        assertEq(IERC20(USDC).balanceOf(solver) - usdcBefore, 80e6, "solver sold gold for $80 USDC");
    }
}

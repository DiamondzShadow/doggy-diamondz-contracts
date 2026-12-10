// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {ChainlinkPriceOracle, IGmxReader} from "../src/oracle/ChainlinkPriceOracle.sol";

/// GMX V2 GM tokens as V16 basket components (Arbitrum fork; set ARB_RPC, otherwise every test is a no-op).
/// GM is priced fully on-chain: GMX's Reader.getMarketTokenPrice fed with Chainlink leg prices — no keeper.
contract GmxBasketForkTest is Test {
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant FEED_USDC = 0x50834F3163758fcC1Df9973b6e91f0F0F0434aD3;
    address constant FEED_ETH = 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612;
    address constant SEQ = 0xFdB631F5EE196F0ed6FAa767959853A9F217697D;
    // GMX V2 (Arbitrum) — @gmx-io/sdk 2.9.1 configs, checked live 2026-11-17
    address constant GMX_READER = 0xAda708aFf0f1D784D28cd8Ff4d6D977fF9599e5D;
    address constant GMX_DATASTORE = 0xFD70de6b91282D8017aA4E741e9Ae325CAb992d8;
    address constant GM_ETH_USDC = 0x70d95587d40A2caf56bd97485aB3Eec10Bee6336;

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
        oracle.setGmxMarket(GM_ETH_USDC, GMX_READER, GMX_DATASTORE);
        basket = new ShadowBasket("Shadow GM Majors", "sGM", safe, address(oracle), safe, 200, 200);
        basket.grantRole(basket.REBALANCE_MANAGER_ROLE(), safe);
        basket.grantRole(basket.AUCTION_LAUNCHER_ROLE(), safe);
        vm.stopPrank();
    }

    function test_gmPriceMatchesGmxReaderAndIsSane() public view {
        uint256 p = oracle.price(GM_ETH_USDC); // USD 1e18 per whole GM
        assertGt(p, 0.5e18, "GM price too low");
        assertLt(p, 10e18, "GM price too high");
        // independent recomputation straight from GMX with the same Chainlink legs
        uint256 eth = oracle.price(WETH);
        uint256 usd = oracle.price(USDC);
        IGmxReader.PriceProps memory pe = IGmxReader.PriceProps(eth / 1e6, eth / 1e6); // 1e18·1e12/1e18
        IGmxReader.PriceProps memory pu = IGmxReader.PriceProps(usd * 1e6, usd * 1e6); // 1e18·1e12/1e6
        (int256 raw,) = IGmxReader(GMX_READER).getMarketTokenPrice(
            GMX_DATASTORE, IGmxReader.MarketProps(GM_ETH_USDC, WETH, WETH, USDC), pe, pe, pu,
            keccak256(abi.encode("MAX_PNL_FACTOR_FOR_WITHDRAWALS")), false
        );
        assertEq(p, uint256(raw) / 1e12, "oracle != GMX reader");
        assertEq(oracle.valueOf(GM_ETH_USDC, 100e18), p * 100, "valueOf(100 GM)");
    }

    function test_setGmxMarketNeedsPricedLegs() public {
        ChainlinkPriceOracle bare = new ChainlinkPriceOracle(safe, SEQ);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkPriceOracle.GmxLegUnpriced.selector, WETH));
        bare.setGmxMarket(GM_ETH_USDC, GMX_READER, GMX_DATASTORE);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkPriceOracle.GmxMarketMismatch.selector, WETH));
        oracle.setGmxMarket(WETH, GMX_READER, GMX_DATASTORE); // not a GM market
    }

    function _seed() internal {
        // ~$600 WETH, ~$300 GM, ~$100 USDC (lopsided on purpose)
        uint256 wethAmt = (600e18 * 1e18) / oracle.price(WETH);
        uint256 gmAmt = (300e18 * 1e18) / oracle.price(GM_ETH_USDC);
        deal(WETH, safe, wethAmt);
        deal(GM_ETH_USDC, safe, gmAmt);
        deal(USDC, safe, 100e6);
        address[] memory t = new address[](3);
        t[0] = WETH; t[1] = GM_ETH_USDC; t[2] = USDC;
        uint256[] memory a = new uint256[](3);
        a[0] = wethAmt; a[1] = gmAmt; a[2] = 100e6;
        vm.startPrank(safe);
        IERC20(WETH).approve(address(basket), type(uint256).max);
        IERC20(GM_ETH_USDC).approve(address(basket), type(uint256).max);
        IERC20(USDC).approve(address(basket), type(uint256).max);
        basket.seed(t, a, 1000e18, safe);
        vm.stopPrank();
    }

    function test_basketWithGm_seedMintRedeem() public {
        _seed();
        uint256 nav = basket.totalValue();
        assertApproxEqRel(nav, 1000e18, 0.01e18, "NAV ~ $1000");

        // user mints $200 worth in kind, then redeems it all in kind
        (address[] memory toks, uint256[] memory need) = basket.previewMint(200e18);
        for (uint256 i; i < toks.length; ++i) {
            deal(toks[i], user, need[i]);
            vm.prank(user);
            IERC20(toks[i]).approve(address(basket), type(uint256).max);
        }
        uint256[] memory maxA = new uint256[](toks.length);
        for (uint256 i; i < toks.length; ++i) maxA[i] = need[i];
        vm.prank(user);
        basket.mint(200e18, user, toks, maxA);
        uint256 shares = basket.balanceOf(user);
        assertGt(shares, 0);

        uint256 gmBefore = IERC20(GM_ETH_USDC).balanceOf(user);
        vm.prank(user);
        basket.redeem(shares, user, new uint256[](0), 0);
        assertEq(basket.balanceOf(user), 0);
        assertGt(IERC20(GM_ETH_USDC).balanceOf(user), gmBefore, "redeem pays GM in kind");
    }

    function test_basketWithGm_rebalanceAuctionSellsGm() public {
        _seed();
        // target WETH 50 / GM 20 / USDC 30 → GM (30%) is overweight, USDC (10%) underweight
        address[] memory t = new address[](3);
        t[0] = WETH; t[1] = GM_ETH_USDC; t[2] = USDC;
        uint256[] memory w = new uint256[](3);
        w[0] = 5000; w[1] = 2000; w[2] = 3000;
        vm.startPrank(safe);
        basket.startRebalance(t, w, 3 days, 200, 2000);
        uint256 fair = basket.fairPrice(GM_ETH_USDC, USDC);
        uint256 sellGm = (50e18 * 1e18) / oracle.price(GM_ETH_USDC); // ~$50 of GM
        basket.openAuction(GM_ETH_USDC, USDC, sellGm, fair * 10_200 / 10_000, fair * 9_850 / 10_000, 1 hours);
        vm.stopPrank();
        assertTrue(basket.auctionLive());

        // a solver fills at the current (start) price
        address solver = makeAddr("solver");
        deal(USDC, solver, 1_000e6);
        vm.startPrank(solver);
        IERC20(USDC).approve(address(basket), type(uint256).max);
        uint256 gmBefore = IERC20(GM_ETH_USDC).balanceOf(solver);
        basket.bid(sellGm, type(uint256).max);
        vm.stopPrank();
        assertEq(IERC20(GM_ETH_USDC).balanceOf(solver) - gmBefore, sellGm, "solver got the GM");
    }
}

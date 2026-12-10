// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {ShadowZapper} from "../src/ShadowZapper.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";

interface ISwapRouter02Z {
    struct ExactOutputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountOut;
        uint256 amountInMaximum;
        uint160 sqrtPriceLimitX96;
    }

    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactOutputSingle(ExactOutputSingleParams calldata) external payable returns (uint256);
    function exactInputSingle(ExactInputSingleParams calldata) external payable returns (uint256);
}

/// USDC in / USDC out of a real basket via Uniswap v3 on an Arbitrum fork.
contract ShadowZapperForkTest is Test {
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;
    address constant FEED_USDC = 0x50834F3163758fcC1Df9973b6e91f0F0F0434aD3;
    address constant FEED_ETH = 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612;
    address constant SEQ = 0xFdB631F5EE196F0ed6FAa767959853A9F217697D;

    ShadowBasket basket;
    ShadowZapper zap;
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
        ChainlinkPriceOracle o = new ChainlinkPriceOracle(safe, SEQ);
        vm.startPrank(safe);
        o.setFeed(USDC, FEED_USDC, 1 days);
        o.setFeed(WETH, FEED_ETH, 1 days);
        basket = new ShadowBasket("Shadow ETH-USD", "sETHUSD", safe, address(o), safe, 200, 200);
        zap = new ShadowZapper(safe);
        zap.setRouter(ROUTER, true);
        zap.setBasket(address(basket), true);
        deal(WETH, safe, 1e18);
        deal(USDC, safe, 2_000e6);
        IERC20(WETH).approve(address(basket), type(uint256).max);
        IERC20(USDC).approve(address(basket), type(uint256).max);
        address[] memory t = new address[](2);
        t[0] = WETH;
        t[1] = USDC;
        uint256[] memory a = new uint256[](2);
        a[0] = 1e18;
        a[1] = 2_000e6;
        basket.seed(t, a, 1_000e18, safe);
        vm.stopPrank();
        deal(USDC, user, 10_000e6);
    }

    function _zapIn(uint256 shares, uint256 usdcIn) internal {
        (, uint256[] memory need) = basket.previewMint(shares);
        ShadowZapper.Swap[] memory s = new ShadowZapper.Swap[](1);
        s[0] = ShadowZapper.Swap({
            target: ROUTER,
            tokenIn: USDC,
            amountIn: usdcIn,
            data: abi.encodeCall(
                ISwapRouter02Z.exactOutputSingle,
                (ISwapRouter02Z.ExactOutputSingleParams(USDC, WETH, 500, address(zap), need[0], usdcIn, 0))
            )
        });
        vm.startPrank(user);
        IERC20(USDC).approve(address(zap), usdcIn);
        zap.zapIn(address(basket), USDC, usdcIn, shares, s, user);
        vm.stopPrank();
    }

    function test_zapIn_withUsdcOnly() public {
        uint256 usdc0 = IERC20(USDC).balanceOf(user);
        _zapIn(100e18, 2_000e6); // 10% of the basket
        assertEq(basket.balanceOf(user), 98e18, "2% mint fee");
        uint256 spent = usdc0 - IERC20(USDC).balanceOf(user);
        uint256 nav = basket.totalValue(); // 1e18 USD
        // spent ≈ 10% of pre-zap NAV (plus swap fee), leftover USDC refunded
        emit log_named_uint("USDC spent (6dec)", spent);
        assertGt(spent, 0);
        assertLt(spent, 1_000e6);
        assertEq(IERC20(USDC).balanceOf(address(zap)), 0, "zapper keeps nothing");
        assertEq(IERC20(WETH).balanceOf(address(zap)), 0, "zapper keeps nothing");
        assertGt(nav, 0);
    }

    function test_zapOut_toUsdc() public {
        _zapIn(100e18, 2_000e6);
        uint256 shares = basket.balanceOf(user);
        (, uint256[] memory outAmts) = basket.previewRedeem(shares);
        ShadowZapper.Swap[] memory s = new ShadowZapper.Swap[](1);
        s[0] = ShadowZapper.Swap({
            target: ROUTER,
            tokenIn: WETH,
            amountIn: outAmts[0],
            data: abi.encodeCall(
                ISwapRouter02Z.exactInputSingle,
                (ISwapRouter02Z.ExactInputSingleParams(WETH, USDC, 500, address(zap), outAmts[0], 0, 0))
            )
        });
        uint256 usdc0 = IERC20(USDC).balanceOf(user);
        vm.startPrank(user);
        basket.approve(address(zap), shares);
        uint256 out = zap.zapOut(address(basket), USDC, shares, s, outAmts[1] + 1, user);
        vm.stopPrank();
        assertEq(IERC20(USDC).balanceOf(user) - usdc0, out);
        assertEq(basket.balanceOf(user), 0);
        assertEq(IERC20(WETH).balanceOf(address(zap)), 0);
        emit log_named_uint("USDC out (6dec)", out);
    }

    function test_unknownRouterRejected() public {
        ShadowZapper.Swap[] memory s = new ShadowZapper.Swap[](1);
        s[0] = ShadowZapper.Swap({target: makeAddr("evil"), tokenIn: USDC, amountIn: 1, data: ""});
        vm.startPrank(user);
        IERC20(USDC).approve(address(zap), 1_000e6);
        vm.expectPartialRevert(ShadowZapper.NotRouter.selector);
        zap.zapIn(address(basket), USDC, 1_000e6, 50e18, s, user);
        vm.stopPrank();
    }

    function test_zapOut_minOutEnforced() public {
        _zapIn(100e18, 2_000e6);
        uint256 shares = basket.balanceOf(user);
        vm.startPrank(user);
        basket.approve(address(zap), shares);
        vm.expectPartialRevert(ShadowZapper.InsufficientOut.selector);
        zap.zapOut(address(basket), USDC, shares, new ShadowZapper.Swap[](0), 1_000_000e6, user);
        vm.stopPrank();
    }
}

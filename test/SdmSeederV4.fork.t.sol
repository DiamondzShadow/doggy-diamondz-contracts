// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SdmSeederV4} from "../src/SdmSeederV4.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {DutchSales} from "../src/fees/DutchSales.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

interface IV3PoolLite {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
}

interface IERC721Lite {
    function ownerOf(uint256) external view returns (address);
}

interface IPosmLite {
    function getPositionLiquidity(uint256 tokenId) external view returns (uint128);
}

/// Live Arbitrum fork: create the SDM/USDC v4 pool with a 2% LP fee and seed it.
contract SdmSeederV4ForkTest is Test {
    using StateLibrary for IPoolManager;

    address constant SDM = 0x602b869eEf1C9F0487F31776bad8Af3C4A173394;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant V3_POOL = 0x25a7f80d191086B77cEB5Bb368C3e71F875Bb4AE;
    address constant POOL_MANAGER = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address constant POSM = 0xd88F38F930b7952f2DB2432Cb002E7abbF3dD869;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant FEED_USDC = 0x50834F3163758fcC1Df9973b6e91f0F0F0434aD3;
    address constant FEED_ETH = 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612;
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant SEQ = 0xFdB631F5EE196F0ed6FAa767959853A9F217697D;

    SdmSeederV4 seeder;
    ChainlinkPriceOracle o;
    address safe = makeAddr("safe");
    address bot = makeAddr("cre-bot");
    bool forked;
    int24 startTick;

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
        o = new ChainlinkPriceOracle(safe, SEQ);
        vm.startPrank(safe);
        o.setFeed(USDC, FEED_USDC, 1 days);
        o.setFeed(WETH, FEED_ETH, 1 days);
        // 2% LP fee = 20000 pips; tick spacing 400 (wide, for a volatile thin pair)
        seeder = new SdmSeederV4(safe, POOL_MANAGER, POSM, PERMIT2, SDM, USDC, 20_000, 400, address(o));
        seeder.grantRole(seeder.SEEDER_ROLE(), bot);
        // start the v4 pool at the existing v3 pool's price (owner decision in production)
        (uint160 sqrtP, int24 tick,,,,,) = IV3PoolLite(V3_POOL).slot0();
        startTick = tick;
        seeder.initializePool(sqrtP);
        vm.stopPrank();
    }

    function test_poolCreatedWithTwoPercentFee() public {
        (uint160 sqrtP, int24 tick,, uint24 lpFee) = IPoolManager(POOL_MANAGER).getSlot0(seeder.poolId());
        assertGt(sqrtP, 0);
        assertEq(lpFee, 20_000, "2% LP fee");
        assertApproxEqAbs(int256(tick), int256(startTick), 1);
    }

    function test_noBandNoSeed() public {
        deal(USDC, address(seeder), 100e6);
        vm.prank(bot);
        vm.expectPartialRevert(SdmSeederV4.OutOfBand.selector);
        seeder.seed(true, 100e6, 1, 10);
    }

    function _band() internal {
        vm.prank(safe);
        seeder.setPriceBand(startTick - 4000, startTick + 4000);
    }

    function test_seedQuoteBuyWallBelowPrice_locked() public {
        _band();
        deal(USDC, address(seeder), 100e6);
        vm.prank(bot);
        (uint256 id, uint128 liq) = seeder.seed(true, 100e6, 1, 10);
        assertGt(liq, 0);
        assertEq(IERC721Lite(POSM).ownerOf(id), address(seeder), "position locked in seeder");
        assertEq(IPosmLite(POSM).getPositionLiquidity(id), liq);
        assertLe(_bal(USDC), 1, "USDC deployed");
    }

    function test_seedSdmSellWallAbovePrice() public {
        _band();
        deal(SDM, address(seeder), 10_000e18);
        vm.prank(bot);
        (uint256 id,) = seeder.seed(false, 10_000e18, 1, 10);
        assertEq(IERC721Lite(POSM).ownerOf(id), address(seeder));
        assertLe(_bal(SDM), 10_000e18 / 1e9, "SDM deployed (rounding dust < 1e-9 of amount, kept for the next seed)");
    }

    function test_outOfBandRefused() public {
        vm.prank(safe);
        seeder.setPriceBand(startTick + 1000, startTick + 5000); // live price below the band
        deal(USDC, address(seeder), 100e6);
        vm.prank(bot);
        vm.expectPartialRevert(SdmSeederV4.OutOfBand.selector);
        seeder.seed(true, 100e6, 1, 10);
    }

    function test_onlySeederRole() public {
        _band();
        deal(USDC, address(seeder), 100e6);
        vm.expectRevert();
        seeder.seed(true, 100e6, 1, 10);
    }

    function test_collectPermissionless() public {
        _band();
        deal(USDC, address(seeder), 100e6);
        vm.prank(bot);
        (uint256 id, uint128 liq) = seeder.seed(true, 100e6, 1, 10);
        vm.prank(makeAddr("anyone"));
        seeder.collect(id);
        assertEq(IPosmLite(POSM).getPositionLiquidity(id), liq, "collect never removes liquidity");
    }

    function _bal(address t) internal view returns (uint256) {
        (bool ok, bytes memory r) = t.staticcall(abi.encodeWithSignature("balanceOf(address)", address(seeder)));
        require(ok);
        return abi.decode(r, (uint256));
    }

    /// Full fee path (ported from the retired v3 seeder): basket mint fee → harvest in-kind →
    /// Chainlink-floored auction to USDC → seed the 2% v4 pool.
    function test_basketFees_harvest_sell_seed() public {
        _band();
        vm.prank(safe);
        ShadowBasket basket = new ShadowBasket("Shadow ETH-USD", "sETHUSD", safe, address(o), address(seeder), 200, 200);
        deal(WETH, safe, 1e18);
        deal(USDC, safe, 2_000e6);
        address[] memory t = new address[](2);
        t[0] = WETH;
        t[1] = USDC;
        uint256[] memory a = new uint256[](2);
        a[0] = 1e18;
        a[1] = 2_000e6;
        vm.startPrank(safe);
        IERC20(WETH).approve(address(basket), type(uint256).max);
        IERC20(USDC).approve(address(basket), type(uint256).max);
        basket.seed(t, a, 1_000e18, safe);
        vm.stopPrank();

        address user = makeAddr("user");
        deal(WETH, user, 10e18);
        deal(USDC, user, 100_000e6);
        uint256[] memory mx = new uint256[](2);
        mx[0] = type(uint256).max;
        mx[1] = type(uint256).max;
        vm.startPrank(user);
        IERC20(WETH).approve(address(basket), type(uint256).max);
        IERC20(USDC).approve(address(basket), type(uint256).max);
        basket.mint(500e18, user, t, mx);
        vm.stopPrank();
        uint256 feeShares = basket.balanceOf(address(seeder));
        assertEq(feeShares, 10e18, "2% mint fee to the seeder");

        seeder.harvestBasket(address(basket), feeShares);
        uint256 wethFee = IERC20(WETH).balanceOf(address(seeder));
        assertGt(wethFee, 0);

        uint256 floor = seeder.saleFloor(WETH);
        vm.prank(bot);
        vm.expectPartialRevert(DutchSales.PriceBelowFloor.selector);
        seeder.openSale(WETH, wethFee, floor, floor - 1, 1 hours);
        vm.prank(bot);
        seeder.openSale(WETH, wethFee, floor * 103 / 100, floor, 1 hours);
        address solver = makeAddr("solver");
        deal(USDC, solver, 100e6);
        vm.startPrank(solver);
        IERC20(USDC).approve(address(seeder), type(uint256).max);
        vm.warp(block.timestamp + 30 minutes);
        seeder.buy(WETH, wethFee, type(uint256).max);
        vm.stopPrank();

        uint256 usdcBal = IERC20(USDC).balanceOf(address(seeder));
        assertGt(usdcBal, 0);
        vm.prank(bot);
        (uint256 id,) = seeder.seed(true, usdcBal, 1, 10);
        assertEq(IERC721Lite(POSM).ownerOf(id), address(seeder), "fee USDC now locked SDM liquidity");
        emit log_named_uint("fee USDC seeded into the 2% v4 pool (6dec)", usdcBal);
    }
}

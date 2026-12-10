// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {GlvVault, IGmxDataStore} from "../src/venues/GlvVault.sol";
import {ShadowBond} from "../src/ShadowBond.sol";

/// GMX V2 GLV bond venues on an Arbitrum fork (set ARB_RPC, otherwise every test is a no-op).
/// GMX keepers execute orders with signed prices, which a fork cannot do, so orders are proven by
/// creating them on real GMX and cancelling after expiry; "executed" balances are dealt in.
contract GlvVaultForkTest is Test {
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant USDG = 0x004B506865409877C9fA29bfb1ebA929984B9bbC;
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    // @gmx-io/sdk 2.9.1 Arbitrum config, checked 2026-11-18
    address constant GLV_ROUTER = 0x321EB66dD95ad33715ee615AAb8dAC6394E7b3F9;
    address constant GLV_VAULT = 0x393053B58f9678C9c28c2cE941fF6cac49C3F8f9;
    address constant GLV_ETH = 0x528A5bac7E746C9A509A1f4F6dF58A03d44279F9;
    address constant GLV_USDG = 0x4Cd5A94a30876320ac65F2e192493EE476f13866;
    address constant GM_ETH_USDC = 0x70d95587d40A2caf56bd97485aB3Eec10Bee6336; // ETH/USD [ETH-USDC]
    address constant GM_ETH_USDG = 0x6f095F58e9Eb2c583A1828202712c03962491d7e; // ETH/USD [USDG-USDG]
    address constant SWAP_USDC_USDG = 0x408E8e83d4b8Ac4BDefFDF896B49268A5FE5Ef44; // SWAP-ONLY [USDC-USDG]
    // GLV prices from GMX's market values / on-chain supply, 2026-11-18
    uint256 constant NAV_ETH = 1.173216e18;
    uint256 constant NAV_USDG = 1.014347e18;
    uint256 constant EXEC_FEE = 0.002 ether;

    bool live;
    GlvVault ethVault;
    GlvVault usdgVault;
    ShadowBond ethBond;
    ShadowBond usdgBond;

    address admin = makeAddr("admin");
    address keeper = makeAddr("keeper");
    address feeTo = makeAddr("feeTo");
    // makeAddr("alice") has code on Arbitrum mainnet (7702 sweeper) and rejects NFTs; use a fresh address
    address alice = makeAddr("v16-glv-bond-holder");

    function setUp() public {
        string memory rpc = vm.envOr("ARB_RPC", string(""));
        if (bytes(rpc).length == 0) {
            // No RPC configured: SKIP loudly. A bare `return` here let every test in
            // this suite report green while asserting nothing against a live chain.
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        live = true;

        ethVault = new GlvVault(admin, keeper, USDC, GLV_ETH, GLV_ROUTER, GLV_VAULT, "ShadowVault GLV ETH", "svGLVe");
        usdgVault = new GlvVault(admin, keeper, USDC, GLV_USDG, GLV_ROUTER, GLV_VAULT, "ShadowVault GLV USDG", "svGLVg");
        ethBond = new ShadowBond("ShadowVault GMX ETH Bond", "svGLVeB", admin, address(ethVault), feeTo, 100e6);
        usdgBond = new ShadowBond("ShadowVault GMX USDG Bond", "svGLVgB", admin, address(usdgVault), feeTo, 100e6);

        address[] memory none = new address[](0);
        address[] memory viaEth = new address[](1);
        viaEth[0] = GM_ETH_USDC;
        address[] memory viaSwap = new address[](1);
        viaSwap[0] = SWAP_USDC_USDG;

        bytes32 bondRole = ethVault.BOND_ROLE();
        vm.startPrank(admin);
        // ETH-USDC: USDC is the short token; withdrawal swaps the WETH leg to USDC through the ETH market.
        ethVault.setRoutes(GM_ETH_USDC, WETH, USDC, none, GM_ETH_USDC, viaEth, none);
        // USDG: USDC ⇄ USDG through GMX's swap-only market on the way in and out.
        usdgVault.setRoutes(GM_ETH_USDG, USDG, USDG, viaSwap, GM_ETH_USDG, viaSwap, viaSwap);
        ethVault.grantRole(bondRole, address(ethBond));
        usdgVault.grantRole(bondRole, address(usdgBond));
        ethVault.forceNav(NAV_ETH);
        usdgVault.forceNav(NAV_USDG);
        vm.stopPrank();

        deal(USDC, alice, 10_000e6);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(ethBond), type(uint256).max);
        IERC20(USDC).approve(address(usdgBond), type(uint256).max);
        vm.stopPrank();
        vm.deal(keeper, 1 ether);
    }

    function _depositListed(GlvVault v, bytes32 key) internal view returns (bool) {
        return IGmxDataStore(address(v.dataStore())).containsBytes32(v.GLV_DEPOSIT_LIST(), key);
    }

    function _withdrawalListed(GlvVault v, bytes32 key) internal view returns (bool) {
        return IGmxDataStore(address(v.dataStore())).containsBytes32(v.GLV_WITHDRAWAL_LIST(), key);
    }

    function _push(GlvVault v, uint256 usdc) internal returns (bytes32 key) {
        uint256 minGlv = v.usdcToGlv(usdc) * 99 / 100;
        vm.prank(keeper);
        key = v.push{value: EXEC_FEE}(usdc, minGlv);
    }

    function test_ethPushCreatesRealGlvDepositAndKeepsValue() public {
        if (!live) return;
        vm.prank(alice);
        ethBond.issue(1_000e6, 90 days, alice);
        bytes32 key = _push(ethVault, 800e6);
        assertTrue(_depositListed(ethVault, key), "GMX holds the deposit");
        assertEq(ethVault.idle(), 200e6);
        assertEq(ethVault.totalAssets(), 1_000e6, "pending counted once");
    }

    function test_usdgPushWithSwapPathIsAcceptedByGmx() public {
        if (!live) return;
        vm.prank(alice);
        usdgBond.issue(1_000e6, 90 days, alice);
        bytes32 key = _push(usdgVault, 1_000e6);
        assertTrue(_depositListed(usdgVault, key), "GMX accepted USDC to USDG swap path");
        assertEq(usdgVault.totalAssets(), 1_000e6);
    }

    function test_cancelRefundsUsdcWithoutDoubleCount() public {
        if (!live) return;
        vm.prank(alice);
        ethBond.issue(1_000e6, 90 days, alice);
        bytes32 key = _push(ethVault, 800e6);

        vm.warp(block.timestamp + 1 days);
        vm.roll(block.number + 1);
        vm.prank(keeper);
        ethVault.cancel(key);
        assertFalse(_depositListed(ethVault, key));
        assertEq(ethVault.idle(), 1_000e6, "USDC refunded");
        assertEq(ethVault.totalAssets(), 1_000e6, "no double count before settle");

        ethVault.settle(key); // permissionless
        assertEq(ethVault.pendingOrders().length, 0);
    }

    function test_settleRefusesLiveOrder() public {
        if (!live) return;
        vm.prank(alice);
        ethBond.issue(1_000e6, 90 days, alice);
        bytes32 key = _push(ethVault, 800e6);
        vm.expectRevert(abi.encodeWithSelector(GlvVault.StillPending.selector, key));
        ethVault.settle(key);
    }

    function test_pushRejectsNoMinimum() public {
        if (!live) return;
        vm.prank(alice);
        ethBond.issue(1_000e6, 90 days, alice);
        vm.prank(keeper);
        vm.expectRevert(); // MinTooLow
        ethVault.push{value: EXEC_FEE}(800e6, 0);
    }

    function test_pullCreatesRealWithdrawalAndCancelReturnsGlv() public {
        if (!live) return;
        vm.prank(alice);
        ethBond.issue(1_000e6, 90 days, alice);
        // as if GMX executed a deposit: float → GLV
        uint256 glv = ethVault.usdcToGlv(800e6);
        deal(GLV_ETH, address(ethVault), glv);
        deal(USDC, address(ethVault), 200e6);
        assertApproxEqAbs(ethVault.totalAssets(), 1_000e6, 1);

        uint256 floorUsdc = ethVault.glvToUsdc(glv) * 99 / 100;
        vm.prank(keeper);
        bytes32 key = ethVault.pull{value: EXEC_FEE}(glv, floorUsdc / 2, floorUsdc - floorUsdc / 2);
        assertTrue(_withdrawalListed(ethVault, key), "GMX holds the withdrawal");
        assertEq(IERC20(GLV_ETH).balanceOf(address(ethVault)), 0);
        assertApproxEqAbs(ethVault.totalAssets(), 1_000e6, 1, "GLV in GMX still counted");

        vm.warp(block.timestamp + 1 days);
        vm.roll(block.number + 1);
        vm.prank(keeper);
        ethVault.cancel(key);
        assertEq(IERC20(GLV_ETH).balanceOf(address(ethVault)), glv, "GLV returned");
        assertApproxEqAbs(ethVault.totalAssets(), 1_000e6, 1);
    }

    function test_bondRedeemsFromFloatWithYield() public {
        if (!live) return;
        vm.prank(alice);
        uint256 id = usdgBond.issue(1_000e6, 30 days, alice);
        // GLV earned ~0.35% over 30 days (≈4.25%/yr), all back in the float
        deal(USDC, address(usdgVault), 1_003_500_000);
        vm.warp(block.timestamp + 30 days);
        vm.prank(admin);
        usdgVault.forceNav(NAV_USDG); // keep price fresh after the warp

        (uint256 payout, uint256 fee,) = usdgBond.preview(id);
        assertApproxEqAbs(fee, 1_643_835, 2, "2%/yr for 30 days, under the yield");
        vm.prank(alice);
        usdgBond.redeem(id, alice, payout);
        assertApproxEqAbs(payout, 1_003_500_000 - fee, 2);
    }

    function test_navMoveCapAndStaleBlocksDeposits() public {
        if (!live) return;
        vm.startPrank(keeper);
        ethVault.setNav(NAV_ETH * 102 / 100); // +2% ok
        vm.expectRevert(); // +5% > 3% cap
        ethVault.setNav(NAV_ETH * 107 / 100);
        vm.stopPrank();

        vm.warp(block.timestamp + 7 hours);
        assertEq(ethVault.maxDeposit(address(ethBond)), 0, "stale price blocks deposits");
        vm.prank(alice);
        vm.expectRevert();
        ethBond.issue(1_000e6, 90 days, alice);
    }

    function test_onlyBondAndKeeper() public {
        if (!live) return;
        deal(USDC, address(this), 500e6);
        IERC20(USDC).approve(address(ethVault), type(uint256).max);
        bytes32 bondRole = ethVault.BOND_ROLE();
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, address(this), bondRole));
        ethVault.deposit(500e6, address(this));

        bytes32 keeperRole = ethVault.KEEPER_ROLE();
        vm.deal(address(this), 1 ether);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, address(this), keeperRole));
        ethVault.push{value: EXEC_FEE}(1e6, 1);

        bytes32 navRole = ethVault.NAV_ROLE();
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, address(this), navRole));
        ethVault.setNav(NAV_ETH);
    }
}

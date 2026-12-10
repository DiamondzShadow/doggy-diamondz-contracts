// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ShadowBond} from "../src/ShadowBond.sol";
import {SparkPsmSusdsVault, IPSM3} from "../src/adapters/SparkPsmSusdsVault.sol";

/// Fork test: ShadowBond "Savings series" backed by sUSDS via Spark PSM3 on Arbitrum.
/// Run: ARB_RPC=https://arb1.arbitrum.io/rpc forge test --match-path test/SusdsBond.fork.t.sol -vv
contract SusdsBondForkTest is Test {
    IERC20 constant USDC = IERC20(0xaf88d065e77c8cC2239327C5EDb3A432268e5831);
    IERC20 constant SUSDS = IERC20(0xdDb46999F8891663a8F2828d25298f70416d7610);
    IPSM3 constant PSM = IPSM3(0x2B05F8e1cACC6974fD79A673a341Fe1f58d27266);

    SparkPsmSusdsVault vault;
    ShadowBond bond;
    address safe = makeAddr("safe");
    address seeder = makeAddr("seeder");
    address alice = makeAddr("v16-susds-holder-a-91c2");
    address bob = makeAddr("v16-susds-holder-b-4e7d");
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
        require(alice.code.length == 0 && bob.code.length == 0, "test EOA has code on fork");
        vault = new SparkPsmSusdsVault(USDC, SUSDS, PSM);
        bond = new ShadowBond("Shadow Savings Bond", "sSAVE", safe, address(vault), seeder, 100e6);
        vm.prank(safe);
        bond.setFees(50, 100); // sUSDS series: 0.5%/yr mgmt (owner 2026-11-18), 1% early exit
        deal(address(USDC), alice, 1_000_000e6);
        deal(address(USDC), bob, 1_000_000e6);
        vm.prank(alice);
        USDC.approve(address(bond), type(uint256).max);
        vm.prank(bob);
        USDC.approve(address(bond), type(uint256).max);
    }

    modifier onlyFork() {
        _;
    }

    function test_issueHoldsSusds() public onlyFork {
        vm.prank(alice);
        bond.issue(10_000e6, 365 days, alice);
        assertGt(SUSDS.balanceOf(address(vault)), 0, "vault holds sUSDS");
        assertEq(USDC.balanceOf(address(vault)), 0, "no idle USDC");
        assertApproxEqAbs(vault.totalAssets(), 10_000e6, 2, "valued at par on day 0");
        console2.log("sUSDS held per $10k:", SUSDS.balanceOf(address(vault)) / 1e15, "(milli-sUSDS)");
    }

    function test_holdOneYear_realSavingsRate() public onlyFork {
        vm.prank(alice);
        uint256 id = bond.issue(10_000e6, 365 days, alice);
        vm.warp(block.timestamp + 365 days); // sUSDS rate provider extrapolates the SSR forward
        (uint256 payout, uint256 fee, bool early) = bond.preview(id);
        assertFalse(early);
        uint256 gross = payout + fee;
        console2.log("gross after 1y (USDC 6dp):", gross);
        console2.log("mgmt fee to seeder       :", fee);
        console2.log("holder payout            :", payout);
        console2.log("gross APY bps            :", (gross - 10_000e6) * 10_000 / 10_000e6);
        console2.log("net APY bps              :", (payout - 10_000e6) * 10_000 / 10_000e6);
        vm.prank(alice);
        uint256 out = bond.redeem(id, alice, payout);
        assertEq(out, payout);
        assertGt(out, 10_000e6, "earned yield");
        assertEq(USDC.balanceOf(seeder), fee);
        assertApproxEqAbs(fee, 50e6, 1, "0.5% of $10k");
    }

    function test_earlyExitAfter30Days() public onlyFork {
        vm.prank(alice);
        uint256 id = bond.issue(5_000e6, 180 days, alice);
        vm.warp(block.timestamp + 30 days);
        uint256 before = USDC.balanceOf(alice);
        vm.prank(alice);
        uint256 out = bond.redeem(id, alice, 0);
        console2.log("early exit payout on $5k after 30d:", out);
        assertEq(USDC.balanceOf(alice) - before, out);
        assertGe(out, 5_000e6 * 99 / 100 - 1, "lost at most the 1% exit fee");
    }

    function test_twoHolders_lastOutGetsEverything() public onlyFork {
        vm.prank(alice);
        uint256 a = bond.issue(25_000e6, 90 days, alice);
        vm.warp(block.timestamp + 10 days);
        vm.prank(bob);
        uint256 b = bond.issue(40_000e6, 90 days, bob);
        vm.warp(block.timestamp + 100 days);
        vm.prank(alice);
        uint256 oa = bond.redeem(a, alice, 0);
        vm.prank(bob);
        uint256 ob = bond.redeem(b, bob, 0);
        assertGe(oa, 25_000e6);
        assertGe(ob, 40_000e6);
        assertEq(bond.balanceOf(alice) + bond.balanceOf(bob), 0);
        console2.log("dust sUSDS left in vault (wei):", SUSDS.balanceOf(address(vault)));
        assertLt(SUSDS.balanceOf(address(vault)), 1e13, "no meaningful stranding");
    }

    function test_bigExitLimitedByPsmUsdc() public onlyFork {
        uint256 psmUsdc = USDC.balanceOf(address(PSM));
        console2.log("PSM3 USDC liquidity (USD):", psmUsdc / 1e6);
        // A bond larger than the PSM's USDC can't exit in full until USDC refills.
        deal(address(USDC), alice, psmUsdc * 2);
        vm.prank(alice);
        uint256 id = bond.issue(psmUsdc, 30 days, alice); // deposit adds psmUsdc to the PSM...
        // ...simulate others draining the PSM's USDC first
        deal(address(USDC), address(PSM), psmUsdc / 2);
        vm.warp(block.timestamp + 30 days);
        assertEq(vault.exitLiquidity(), psmUsdc / 2);
        assertEq(vault.maxWithdraw(address(bond)), psmUsdc / 2, "max exit = PSM USDC");
        vm.prank(alice);
        vm.expectPartialRevert(ERC4626.ERC4626ExceededMaxRedeem.selector);
        bond.redeem(id, alice, 0);
        // bond survives; once the PSM refills, the same NFT exits in full
        assertEq(bond.ownerOf(id), alice);
        deal(address(USDC), address(PSM), psmUsdc * 3);
        vm.prank(alice);
        uint256 out = bond.redeem(id, alice, 0);
        assertGe(out, psmUsdc, "full exit after refill");
    }

    function test_smallExitUnaffectedAndMaxReported() public onlyFork {
        vm.prank(alice);
        bond.issue(10_000e6, 30 days, alice);
        assertEq(vault.maxWithdraw(address(bond)), vault.convertToAssets(vault.balanceOf(address(bond))), "owner-limited, not PSM-limited");
        assertGt(vault.exitLiquidity(), 1_000_000e6);
    }

    function test_directWithdrawOverLiquidityHasClearError() public onlyFork {
        // a direct (non-bond) depositor hitting the wrapper's internal guard
        deal(address(USDC), bob, 3_000_000e6);
        vm.startPrank(bob);
        USDC.approve(address(vault), type(uint256).max);
        vault.deposit(3_000_000e6, bob);
        vm.stopPrank();
        deal(address(USDC), address(PSM), 1_000_000e6);
        assertEq(vault.maxWithdraw(bob), 1_000_000e6);
        vm.prank(bob);
        vm.expectPartialRevert(ERC4626.ERC4626ExceededMaxWithdraw.selector);
        vault.withdraw(2_000_000e6, bob, bob);
        vm.prank(bob);
        vault.withdraw(1_000_000e6, bob, bob); // up to the limit works
    }
}

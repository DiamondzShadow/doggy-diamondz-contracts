// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShadowBond} from "../src/ShadowBond.sol";
import {MockERC20, MockVault} from "./mocks/Mocks.sol";

contract ShadowBondTest is Test {
    ShadowBond bond;
    MockERC20 usdc;
    MockVault vault;
    address safe = makeAddr("safe");
    address seeder = makeAddr("seeder");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.warp(1_800_000_000);
        usdc = new MockERC20("USDC", 6);
        vault = new MockVault(usdc);
        bond = new ShadowBond("Shadow Bond", "sBOND", safe, address(vault), seeder, 100e6);
        usdc.mint(alice, 1_000_000e6);
        vm.prank(alice);
        usdc.approve(address(bond), type(uint256).max);
    }

    /// simulate vault yield: donate assets → share price rises
    function _yield(uint256 amount) internal {
        usdc.mint(address(vault), amount);
    }

    function test_minimumHundredDollars() public {
        vm.prank(alice);
        vm.expectPartialRevert(ShadowBond.BelowMinimum.selector);
        bond.issue(99e6, 90 days, alice);
        vm.prank(alice);
        bond.issue(100e6, 90 days, alice);
    }

    function test_onlyListedTerms() public {
        vm.prank(alice);
        vm.expectPartialRevert(ShadowBond.BadTerm.selector);
        bond.issue(1_000e6, 45 days, alice);
    }

    function test_holdToMaturity_feeCappedAtYield() public {
        vm.prank(alice);
        uint256 id = bond.issue(10_000e6, 365 days, alice);
        _yield(400e6); // 4% vault yield
        vm.warp(block.timestamp + 365 days);
        vm.prank(alice);
        uint256 out = bond.redeem(id, alice, 0);
        // mgmt fee 2% of principal = $200, yield $400 → payout ≈ 10_200
        assertApproxEqAbs(out, 10_200e6, 2);
        assertApproxEqAbs(usdc.balanceOf(seeder), 200e6, 2);
    }

    function test_feeNeverEatsPrincipalAtMaturity() public {
        vm.prank(alice);
        uint256 id = bond.issue(10_000e6, 365 days, alice);
        _yield(50e6); // only 0.5% yield, less than the 2% fee
        vm.warp(block.timestamp + 365 days);
        vm.prank(alice);
        uint256 out = bond.redeem(id, alice, 0);
        assertGe(out, 10_000e6 - 1, "principal intact");
    }

    function test_earlyExitPaysPenalty() public {
        vm.prank(alice);
        uint256 id = bond.issue(10_000e6, 365 days, alice);
        vm.warp(block.timestamp + 30 days);
        (uint256 payout, uint256 fee, bool early) = bond.preview(id);
        assertTrue(early);
        assertEq(fee, 100e6); // 1% of principal, no yield to take mgmt from
        vm.prank(alice);
        assertEq(bond.redeem(id, alice, 0), payout);
    }

    function test_transferableBondPaysNewOwner() public {
        vm.prank(alice);
        uint256 id = bond.issue(1_000e6, 30 days, alice);
        vm.prank(alice);
        bond.transferFrom(alice, bob, id);
        vm.warp(block.timestamp + 30 days);
        vm.prank(alice);
        vm.expectRevert(ShadowBond.NotOwner.selector);
        bond.redeem(id, alice, 0);
        vm.prank(bob);
        bond.redeem(id, bob, 0);
        assertGt(usdc.balanceOf(bob), 0);
    }

    function test_redeemWorksWhilePaused() public {
        vm.prank(alice);
        uint256 id = bond.issue(1_000e6, 30 days, alice);
        vm.startPrank(safe);
        bond.grantRole(bond.PAUSER_ROLE(), safe);
        bond.pause();
        vm.stopPrank();
        vm.warp(block.timestamp + 30 days);
        vm.prank(alice);
        bond.redeem(id, alice, 0);
    }

    function test_bondsAreIsolated() public {
        vm.prank(alice);
        uint256 a = bond.issue(1_000e6, 90 days, alice);
        _yield(100e6);
        vm.prank(alice);
        uint256 b = bond.issue(1_000e6, 90 days, alice); // buys in at the higher share price
        vm.warp(block.timestamp + 90 days);
        (uint256 pa,,) = bond.preview(a);
        (uint256 pb,,) = bond.preview(b);
        assertGt(pa, pb, "earlier bond earned the yield; later one didn't steal it");
    }

    function testFuzz_payoutPlusFeeEqualsGross(uint96 amt, uint32 dt, uint64 donation) public {
        uint256 amount = bound(amt, 100e6, 100_000e6);
        vm.prank(alice);
        uint256 id = bond.issue(amount, 90 days, alice);
        _yield(bound(donation, 0, amount));
        vm.warp(block.timestamp + bound(dt, 0, 200 days));
        uint256 gross = vault.previewRedeem(uint256(uint128(_shares(id))));
        (uint256 payout, uint256 fee,) = bond.preview(id);
        assertEq(payout + fee, gross);
        vm.prank(alice);
        assertEq(bond.redeem(id, alice, 0), payout);
    }

    function _shares(uint256 id) internal view returns (uint128 s) {
        (, s,,) = bond.bonds(id);
    }
}

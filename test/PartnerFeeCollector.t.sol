// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ShadowZapper} from "../src/ShadowZapper.sol";
import {PartnerFeeCollector} from "../src/fees/PartnerFeeCollector.sol";
import {MockERC20} from "./mocks/Mocks.sol";

/// A one-token basket with the zapper's interface: 1 share (18 dec) per 1e-12 of the 6-dec dollar, i.e. $1 a share.
contract MockZapBasket is ERC20 {
    IERC20 public immutable usd;

    constructor(IERC20 u) ERC20("Mock basket", "mB") {
        usd = u;
    }

    function tokens() external view returns (address[] memory t) {
        t = new address[](1);
        t[0] = address(usd);
    }

    function previewMint(uint256 shares) public view returns (address[] memory t, uint256[] memory a) {
        t = new address[](1);
        t[0] = address(usd);
        a = new uint256[](1);
        a[0] = shares / 1e12;
    }

    function mint(uint256 shares, address receiver, address[] calldata, uint256[] calldata) external returns (uint256[] memory a) {
        (, a) = previewMint(shares);
        usd.transferFrom(msg.sender, address(this), a[0]);
        _mint(receiver, shares);
    }

    function redeem(uint256 shares, address receiver, uint256[] calldata, uint256) external returns (uint256[] memory a) {
        (, a) = previewMint(shares);
        _burn(msg.sender, shares);
        usd.transfer(receiver, a[0]);
    }
}

contract PartnerFeeCollectorTest is Test {
    event PartnerFee(
        address indexed partner, address indexed token, address indexed payer, uint256 base, uint16 feeBps, uint256 fee, bytes32 ref
    );

    MockERC20 usdc;
    PartnerFeeCollector col;
    ShadowZapper zap;
    MockZapBasket basket;
    address safe = makeAddr("safe");
    address user = makeAddr("user");
    address partner = makeAddr("partner");
    bytes32 constant REF = keccak256("order-42");

    function setUp() public {
        usdc = new MockERC20("USDC", 6);
        col = new PartnerFeeCollector();
        zap = new ShadowZapper(safe);
        basket = new MockZapBasket(IERC20(address(usdc)));
        vm.startPrank(safe);
        zap.setRouter(address(col), true);
        zap.setBasket(address(basket), true);
        vm.stopPrank();
        usdc.mint(user, 10_000e6);
    }

    // ---------- collect on its own ----------

    function test_collect_paysFeeAndTags() public {
        vm.startPrank(user);
        usdc.approve(address(col), 5e6);
        vm.expectEmit(true, true, true, true, address(col));
        emit PartnerFee(partner, address(usdc), user, 1_000e6, 50, 5e6, REF);
        uint256 fee = col.collect(address(usdc), 1_000e6, 50, partner, REF);
        vm.stopPrank();
        assertEq(fee, 5e6);
        assertEq(usdc.balanceOf(partner), 5e6);
        assertEq(usdc.balanceOf(user), 9_995e6);
        assertEq(usdc.balanceOf(address(col)), 0);
    }

    function test_collect_zeroFeeStillTags() public {
        vm.expectEmit(true, true, true, true, address(col));
        emit PartnerFee(partner, address(usdc), user, 1_000e6, 0, 0, REF);
        vm.prank(user);
        assertEq(col.collect(address(usdc), 1_000e6, 0, partner, REF), 0);
        assertEq(usdc.balanceOf(partner), 0);
    }

    function test_collect_capsFeeAtOnePercent() public {
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(PartnerFeeCollector.FeeTooHigh.selector, uint16(101)));
        col.collect(address(usdc), 1_000e6, 101, partner, REF);
    }

    function test_collect_baseCannotExceedCallerBalance() public {
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(PartnerFeeCollector.BaseExceedsBalance.selector, 10_001e6, 10_000e6));
        col.collect(address(usdc), 10_001e6, 100, partner, REF);
    }

    function test_collect_rejectsZeroPartner() public {
        vm.prank(user);
        vm.expectRevert(PartnerFeeCollector.ZeroPartner.selector);
        col.collect(address(usdc), 1_000e6, 50, address(0), REF);
    }

    /// An approval someone else gave the collector can't be spent by a third party: collect only pulls from msg.sender.
    function test_collect_cannotPullFromAnotherWallet() public {
        vm.prank(user);
        usdc.approve(address(col), type(uint256).max);
        address thief = makeAddr("thief");
        vm.prank(thief);
        vm.expectRevert(abi.encodeWithSelector(PartnerFeeCollector.BaseExceedsBalance.selector, 1_000e6, 0));
        col.collect(address(usdc), 1_000e6, 100, thief, REF);
        assertEq(usdc.balanceOf(user), 10_000e6);
    }

    function testFuzz_collect_feeIsExactAndCapped(uint256 base, uint16 bps) public {
        base = bound(base, 0, 10_000e6);
        bps = uint16(bound(bps, 0, 100));
        vm.startPrank(user);
        usdc.approve(address(col), type(uint256).max);
        uint256 fee = col.collect(address(usdc), base, bps, partner, REF);
        vm.stopPrank();
        assertEq(fee, (base * bps) / 10_000);
        assertLe(fee, base / 100);
        assertEq(usdc.balanceOf(partner), fee);
    }

    // ---------- through the real ShadowZapper ----------

    function _feeLeg(uint256 base, uint16 bps) internal view returns (ShadowZapper.Swap memory s) {
        s = ShadowZapper.Swap({
            target: address(col),
            tokenIn: address(usdc),
            amountIn: (base * bps) / 10_000,
            data: abi.encodeCall(PartnerFeeCollector.collect, (address(usdc), base, bps, partner, REF))
        });
    }

    /// A fee step on the zapper's whole balance (base = ALL); `approve` is the fee on the balance it will see.
    function _feeLegAll(uint256 expectedBalance, uint16 bps) internal view returns (ShadowZapper.Swap memory s) {
        s = ShadowZapper.Swap({
            target: address(col),
            tokenIn: address(usdc),
            amountIn: (expectedBalance * bps) / 10_000,
            data: abi.encodeCall(PartnerFeeCollector.collect, (address(usdc), col.ALL(), bps, partner, REF))
        });
    }

    function test_collect_allUsesCallerBalance() public {
        vm.startPrank(user);
        usdc.approve(address(col), 100e6);
        vm.expectEmit(true, true, true, true, address(col));
        emit PartnerFee(partner, address(usdc), user, 10_000e6, 100, 100e6, REF);
        assertEq(col.collect(address(usdc), col.ALL(), 100, partner, REF), 100e6);
        vm.stopPrank();
        assertEq(usdc.balanceOf(partner), 100e6);
    }

    /// Withdrawal with base = ALL as the last step: the fee is exactly the rate on the real payout, here $1,000 → $5.
    function test_zapOut_allTakesFeeOnActualPayout() public {
        vm.startPrank(user);
        usdc.approve(address(zap), 1_000e6);
        zap.zapIn(address(basket), address(usdc), 1_000e6, 1_000e18, new ShadowZapper.Swap[](0), user);
        basket.approve(address(zap), 1_000e18);
        ShadowZapper.Swap[] memory s = new ShadowZapper.Swap[](1);
        s[0] = _feeLegAll(1_000e6, 50);
        // minOut = what's guaranteed minus the fee on it (here the payout is exact, so 995)
        uint256 out = zap.zapOut(address(basket), address(usdc), 1_000e18, s, 995e6, user);
        vm.stopPrank();
        assertEq(out, 995e6);
        assertEq(usdc.balanceOf(partner), 5e6);
        assertEq(usdc.balanceOf(address(zap)), 0);
    }

    /// The builder approves the fee on 1.5x the expected payout (the real payout isn't known yet); the collector still
    /// pulls only the exact fee on what arrived, and the zapper resets the approval afterwards.
    function test_zapOut_allWithHeadroomApprovalPullsExactFee() public {
        vm.startPrank(user);
        usdc.approve(address(zap), 1_000e6);
        zap.zapIn(address(basket), address(usdc), 1_000e6, 1_000e18, new ShadowZapper.Swap[](0), user);
        basket.approve(address(zap), 1_000e18);
        ShadowZapper.Swap[] memory s = new ShadowZapper.Swap[](1);
        s[0] = _feeLegAll(1_500e6, 50);
        zap.zapOut(address(basket), address(usdc), 1_000e18, s, 995e6, user);
        vm.stopPrank();
        assertEq(usdc.balanceOf(partner), 5e6);
        assertEq(usdc.balanceOf(user), 9_995e6);
        assertEq(usdc.allowance(address(zap), address(col)), 0);
    }

    /// Deposit with base = ALL as the first step: the zapper holds exactly the deposit, so the fee is exact too.
    function test_zapIn_allEqualsDeposit() public {
        ShadowZapper.Swap[] memory s = new ShadowZapper.Swap[](1);
        s[0] = _feeLegAll(1_000e6, 50);
        vm.startPrank(user);
        usdc.approve(address(zap), 1_000e6);
        zap.zapIn(address(basket), address(usdc), 1_000e6, 995e18, s, user);
        vm.stopPrank();
        assertEq(usdc.balanceOf(partner), 5e6);
        assertEq(basket.balanceOf(user), 995e18);
        assertEq(usdc.balanceOf(address(zap)), 0);
    }

    /// Deposit $1,000 with a 0.5% partner fee: $5 to the partner, $995 of shares to the user, nothing left in the zapper.
    function test_zapIn_withPartnerFee() public {
        ShadowZapper.Swap[] memory s = new ShadowZapper.Swap[](1);
        s[0] = _feeLeg(1_000e6, 50);
        vm.startPrank(user);
        usdc.approve(address(zap), 1_000e6);
        vm.expectEmit(true, true, true, true, address(col));
        emit PartnerFee(partner, address(usdc), address(zap), 1_000e6, 50, 5e6, REF);
        zap.zapIn(address(basket), address(usdc), 1_000e6, 995e18, s, user);
        vm.stopPrank();
        assertEq(usdc.balanceOf(partner), 5e6);
        assertEq(basket.balanceOf(user), 995e18);
        assertEq(usdc.balanceOf(user), 9_000e6);
        assertEq(usdc.balanceOf(address(zap)), 0);
        assertEq(usdc.allowance(address(zap), address(col)), 0);
    }

    /// A deposit that asks for more shares than what's left after the fee fails as a whole: the partner gets nothing.
    function test_zapIn_feeCountsAgainstTheDeposit() public {
        ShadowZapper.Swap[] memory s = new ShadowZapper.Swap[](1);
        s[0] = _feeLeg(1_000e6, 50);
        vm.startPrank(user);
        usdc.approve(address(zap), 1_000e6);
        vm.expectRevert();
        zap.zapIn(address(basket), address(usdc), 1_000e6, 1_000e18, s, user);
        vm.stopPrank();
        assertEq(usdc.balanceOf(partner), 0);
        assertEq(usdc.balanceOf(user), 10_000e6);
    }

    /// Cash out $1,000 of shares with a 0.5% fee on the payout: $5 to the partner, $995 to the user.
    function test_zapOut_withPartnerFee() public {
        vm.startPrank(user);
        usdc.approve(address(zap), 1_000e6);
        zap.zapIn(address(basket), address(usdc), 1_000e6, 1_000e18, new ShadowZapper.Swap[](0), user);
        basket.approve(address(zap), 1_000e18);
        ShadowZapper.Swap[] memory s = new ShadowZapper.Swap[](1);
        s[0] = _feeLeg(1_000e6, 50);
        uint256 out = zap.zapOut(address(basket), address(usdc), 1_000e18, s, 995e6, user);
        vm.stopPrank();
        assertEq(out, 995e6);
        assertEq(usdc.balanceOf(partner), 5e6);
        assertEq(usdc.balanceOf(user), 9_995e6);
        assertEq(basket.balanceOf(user), 0);
        assertEq(usdc.balanceOf(address(zap)), 0);
    }

    /// The user's minOut still binds after the fee: asking for the full $1,000 with a fee leg reverts.
    function test_zapOut_minOutBindsAfterFee() public {
        vm.startPrank(user);
        usdc.approve(address(zap), 1_000e6);
        zap.zapIn(address(basket), address(usdc), 1_000e6, 1_000e18, new ShadowZapper.Swap[](0), user);
        basket.approve(address(zap), 1_000e18);
        ShadowZapper.Swap[] memory s = new ShadowZapper.Swap[](1);
        s[0] = _feeLeg(1_000e6, 50);
        vm.expectRevert(abi.encodeWithSelector(ShadowZapper.InsufficientOut.selector, 995e6, 1_000e6));
        zap.zapOut(address(basket), address(usdc), 1_000e18, s, 1_000e6, user);
        vm.stopPrank();
    }
}

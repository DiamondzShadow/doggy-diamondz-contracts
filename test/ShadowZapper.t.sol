// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Base} from "./ShadowBasket.t.sol";
import {ShadowZapper} from "../src/ShadowZapper.sol";

/// The allowlisted-vault approval leak (found 12-04 after the ApeChain exploit): an ERC-4626 vault is allowlisted as a
/// zap target, and the vault is itself an ERC-20. A caller could have the zapper call vault.approve(attacker, max);
/// the approval outlived the transaction. These tests run with no RPC (mocks only).
contract ShadowZapperUnitTest is Base {
    ShadowZapper zap;
    address attacker = makeAddr("attacker");

    function setUp() public override {
        super.setUp();
        zap = new ShadowZapper(admin);
        vm.startPrank(admin);
        zap.setRouter(address(yUsdc), true); // the vault, as on Base (setRouter(vault))
        zap.setBasket(address(basket), true);
        vm.stopPrank();
        usdc.mint(attacker, 1_000e6);
        vm.prank(attacker);
        usdc.approve(address(zap), type(uint256).max);
    }

    function _swap(bytes memory data) internal view returns (ShadowZapper.Swap[] memory s) {
        s = new ShadowZapper.Swap[](1);
        s[0] = ShadowZapper.Swap({target: address(yUsdc), tokenIn: address(usdc), amountIn: 0, data: data});
    }

    function _zap(bytes memory data) internal {
        vm.prank(attacker);
        zap.zapIn(address(basket), address(usdc), 1e6, 1e18, _swap(data), attacker);
    }

    function test_vaultApproveThroughZapperIsRefused() public {
        bytes memory data = abi.encodeCall(IERC20.approve, (attacker, type(uint256).max));
        vm.expectRevert(abi.encodeWithSelector(ShadowZapper.ForbiddenCall.selector, 0, IERC20.approve.selector));
        _zap(data);
        assertEq(yUsdc.allowance(address(zap), attacker), 0, "no allowance planted");
    }

    function test_otherGrantingCallsAreRefused() public {
        bytes[4] memory calls = [
            abi.encodeCall(IERC20.transfer, (attacker, 1)),
            abi.encodeCall(IERC20.transferFrom, (address(zap), attacker, 1)),
            abi.encodeWithSignature("increaseAllowance(address,uint256)", attacker, 1),
            abi.encodeWithSignature("permit(address,address,uint256,uint256,uint8,bytes32,bytes32)", address(zap), attacker, 1, 0, 0, bytes32(0), bytes32(0))
        ];
        for (uint256 i; i < calls.length; ++i) {
            bytes4 sel = bytes4(calls[i]);
            vm.expectRevert(abi.encodeWithSelector(ShadowZapper.ForbiddenCall.selector, 0, sel));
            _zap(calls[i]);
        }
    }

    function test_vaultDepositStillWorks() public {
        // the legitimate use: put dollars into the vault through the zapper (what the API builds for a vault leg)
        bytes memory data = abi.encodeWithSignature("deposit(uint256,address)", 1e6, address(zap));
        ShadowZapper.Swap[] memory s = new ShadowZapper.Swap[](1);
        s[0] = ShadowZapper.Swap({target: address(yUsdc), tokenIn: address(usdc), amountIn: 1e6, data: data});
        uint256 before = usdc.balanceOf(attacker);
        // the basket has no vault component, so mint will need WETH/WBTC the zap does not buy: expect the mint step to
        // fail, but NOT on ForbiddenCall (the deposit call itself is allowed)
        vm.prank(attacker);
        try zap.zapIn(address(basket), address(usdc), 1e6, 1e18, s, attacker) {} catch (bytes memory err) {
            assertTrue(bytes4(err) != ShadowZapper.ForbiddenCall.selector, "deposit must not be refused as a forbidden call");
        }
        assertEq(usdc.balanceOf(attacker), before, "a failed zap leaves the caller's dollars where they were");
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {HyperCore} from "@hyper-evm-lib/test/simulation/HyperCore.sol";
import {CoreSimulatorLib} from "@hyper-evm-lib/test/simulation/CoreSimulatorLib.sol";
import {PrecompileLib} from "@hyper-evm-lib/src/PrecompileLib.sol";
import {CoreWriterLib} from "@hyper-evm-lib/src/CoreWriterLib.sol";

import {HlpVault} from "../src/venues/HlpVault.sol";
import {ShadowBond} from "../src/ShadowBond.sol";

/// HyperEVM mainnet fork + hyper-evm-lib's HyperCore simulator.
/// Note: the simulator's vault lock is 1 day (real HLP: 4 days); the contract defers to the
/// precompile's lockedUntilTimestamp either way.
contract HlpVaultForkTest is Test {
    address constant USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    address constant HLP = 0xdfc24b077bc1425AD1DEA75bCB6f8158E10Df303;

    HyperCore hyperCore;
    HlpVault vault;
    ShadowBond bond;

    address admin = makeAddr("admin");
    address keeper = makeAddr("keeper");
    address feeTo = makeAddr("feeTo");
    address alice = makeAddr("alice");

    function setUp() public {
        vm.createSelectFork(vm.envOr("HYPEREVM_RPC", string("https://rpc.hyperliquid.xyz/evm")));
        hyperCore = CoreSimulatorLib.init();

        vault = new HlpVault(admin, keeper, USDC, HLP);
        CoreSimulatorLib.forceAccountActivation(address(vault));
        bond = new ShadowBond("ShadowVault HLP Bond", "svHLPB", admin, address(vault), feeTo, 100e6);
        bytes32 bondRole = vault.BOND_ROLE();
        vm.prank(admin);
        vault.grantRole(bondRole, address(bond));

        deal(USDC, alice, 10_000e6);
        vm.prank(alice);
        IERC20(USDC).approve(address(bond), type(uint256).max);
    }

    function _issue(uint256 amount, uint64 term) internal returns (uint256 id) {
        vm.prank(alice);
        id = bond.issue(amount, term, alice);
        // The simulator's nextBlock() decodes every Transfer log as ERC-20; the bond NFT's ERC-721
        // Transfer has empty data and would make it revert. Drain logs (nothing here bridges).
        vm.getRecordedLogs();
    }

    /// Pull everything back from HLP to the EVM float, one simulated block per leg.
    function _unwindAll() internal {
        uint64 eq = PrecompileLib.userVaultEquity(address(vault), HLP).equity;
        vm.prank(keeper);
        vault.unwind(eq);
        CoreSimulatorLib.nextBlock();
        uint64 perp = PrecompileLib.withdrawable(address(vault));
        vm.prank(keeper);
        vault.perpToSpot(perp);
        CoreSimulatorLib.nextBlock();
        vm.prank(keeper);
        vault.sweep(perp);
        CoreSimulatorLib.nextBlock();
    }

    function test_pushLandsInHlpAndValueIsConservedInTransit() public {
        _issue(1_000e6, 30 days);
        assertEq(vault.totalAssets(), 1_000e6);

        vm.prank(keeper);
        vault.push(900e6);
        // Before the CoreWriter actions land: floor keeps value whole.
        assertEq(vault.idle(), 100e6);
        assertEq(vault.totalAssets(), 1_000e6, "transit floor");

        CoreSimulatorLib.nextBlock();
        assertEq(PrecompileLib.userVaultEquity(address(vault), HLP).equity, 900e6, "landed in HLP");
        assertEq(vault.totalAssets(), 1_000e6, "no double count after landing");

        vm.roll(block.number + vault.SETTLE_BLOCKS() + 1);
        assertEq(vault.totalAssets(), 1_000e6, "live read after window");
    }

    function test_hlpGainFlowsToBondAtMaturity() public {
        uint256 id = _issue(1_000e6, 30 days);
        vm.prank(keeper);
        vault.push(1_000e6);
        CoreSimulatorLib.nextBlock();

        // HLP +2% over the term
        CoreSimulatorLib.setVaultMultiplier(HLP, 1.02e18);
        vm.warp(block.timestamp + 30 days);
        vm.roll(block.number + 100);
        assertApproxEqAbs(vault.totalAssets(), 1_020e6, 1, "equity marked up");

        _unwindAll();
        assertApproxEqAbs(vault.idle(), 1_020e6, 1, "back on EVM");

        (uint256 payout, uint256 fee, bool early) = bond.preview(id);
        assertFalse(early);
        // 2%/yr for 30 days on $1,000 ≈ $1.64, under the $20 yield
        assertApproxEqAbs(fee, uint256(1_000e6 * 200 * 30 days) / (365 days * 10_000), 2);
        uint256 before = IERC20(USDC).balanceOf(alice);
        vm.prank(alice);
        bond.redeem(id, alice, payout);
        assertEq(IERC20(USDC).balanceOf(alice) - before, payout);
        assertGt(payout, 1_000e6, "earned yield");
        assertEq(IERC20(USDC).balanceOf(feeTo), fee);
    }

    function test_hlpLossIsPassedThroughAndFeeIsZero() public {
        uint256 id = _issue(1_000e6, 30 days);
        vm.prank(keeper);
        vault.push(1_000e6);
        CoreSimulatorLib.nextBlock();

        CoreSimulatorLib.setVaultMultiplier(HLP, 0.95e18); // HLP −5%
        vm.warp(block.timestamp + 30 days);
        vm.roll(block.number + 100);
        _unwindAll();

        (uint256 payout, uint256 fee,) = bond.preview(id);
        assertEq(fee, 0, "mgmt fee capped at zero yield");
        assertApproxEqAbs(payout, 950e6, 1, "loss passed through");
    }

    function test_redeemRevertsWhileMoneyIsInHlp() public {
        uint256 id = _issue(1_000e6, 30 days);
        vm.prank(keeper);
        vault.push(1_000e6);
        CoreSimulatorLib.nextBlock();
        vm.warp(block.timestamp + 30 days);

        assertEq(vault.maxRedeem(address(bond)), 0);
        vm.prank(alice);
        vm.expectRevert(); // ERC4626ExceededMaxRedeem: keeper must unwind first
        bond.redeem(id, alice, 0);
    }

    function test_unwindRevertsDuringHlpLock() public {
        _issue(1_000e6, 30 days);
        vm.prank(keeper);
        vault.push(1_000e6);
        CoreSimulatorLib.nextBlock();

        vm.prank(keeper);
        vm.expectRevert(); // CoreWriterLib__StillLockedUntilTimestamp
        vault.unwind(500e6);
    }

    function test_onlyBondCanDepositOrRedeem() public {
        deal(USDC, address(this), 500e6);
        IERC20(USDC).approve(address(vault), type(uint256).max);
        bytes32 role = vault.BOND_ROLE();
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, address(this), role));
        vault.deposit(500e6, address(this));
    }

    function test_onlyKeeperMovesMoney() public {
        _issue(1_000e6, 30 days);
        bytes32 role = vault.KEEPER_ROLE();
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, address(this), role));
        vault.push(500e6);
    }

    function test_depositDuringTransitKeepsSharePriceFair() public {
        _issue(1_000e6, 30 days);
        vm.prank(keeper);
        vault.push(1_000e6);
        // Same block, before landing: a second bond must not get cheap shares.
        uint256 shares1 = IERC4626(address(vault)).balanceOf(address(bond));
        _issue(1_000e6, 30 days);
        uint256 shares2 = IERC4626(address(vault)).balanceOf(address(bond)) - shares1;
        assertApproxEqRel(shares2, shares1, 1e12, "same price for same deposit");
        assertEq(vault.totalAssets(), 2_000e6);
    }

    /// Security report 12-13: re-opening transit used to copy the old floor forward forever, so after an
    /// HLP loss the keeper could hold the pre-loss value by moving dust every few blocks.
    function test_keeperCannotPinOldFloorAcrossHlpLoss() public {
        _issue(1_000e6, 30 days);
        vm.prank(keeper);
        vault.push(1_000e6);
        uint256 start = vault.transitStartBlock();
        CoreSimulatorLib.nextBlock();
        CoreSimulatorLib.setVaultMultiplier(HLP, 0.5e18); // HLP −50%

        // A move inside the open window keeps the floor and the window's start.
        vm.roll(start + 10);
        vm.prank(keeper);
        vault.sweep(1e6);
        assertEq(vault.transitStartBlock(), start, "window not restarted");
        assertEq(vault.transitUntilBlock(), start + 30);

        // Past the cap: the keeper can't stretch the window again.
        vm.roll(start + 21);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(HlpVault.TransitWindowFull.selector, start + 30));
        vault.sweep(1e6);

        // Window over: the loss shows, and a new window floors at the live value, not the old one.
        vm.roll(start + 31);
        uint256 live = vault.totalAssets();
        assertLt(live, 600e6, "loss shows once the window ends");
        vm.prank(keeper);
        vault.sweep(1e6);
        assertEq(vault.transitFloor(), live, "new floor = live value");
        assertEq(vault.totalAssets(), live);
    }

    /// Back-to-back legs (unwind → perpToSpot → sweep, one block apart) still share one window and floor.
    function test_backToBackLegsShareOneWindow() public {
        _issue(1_000e6, 30 days);
        vm.prank(keeper);
        vault.push(1_000e6);
        CoreSimulatorLib.nextBlock();
        vm.warp(block.timestamp + 2 days);
        vm.roll(block.number + 100);
        _unwindAll();
        assertEq(vault.idle(), 1_000e6, "all back in the float");
        assertEq(vault.totalAssets(), 1_000e6);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ProjectBondFactory} from "../src/ProjectBondFactory.sol";
import {ProjectBond} from "../src/ProjectBond.sol";
import {BondParams} from "../src/BondTypes.sol";

interface ILockzAdmin {
    function setFeeExempt(address account, bool exempt) external;
    function positionManagerKind(address) external view returns (uint8);
    function isLock(address) external view returns (bool);
}

interface IPositionLock {
    function owner() external view returns (address);
    function unlockTime() external view returns (uint64);
}

/// Arbitrum fork: the SDM pilot against the real SDM/USDC v4 pool, Lockz factory and Arb Safe.
/// Run: ARB_RPC=… forge test --match-path test/ProjectBondFork.t.sol
contract ProjectBondForkTest is Test {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    address constant SDM = 0x602b869eEf1C9F0487F31776bad8Af3C4A173394;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant PM = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address constant POSM = 0xd88F38F930b7952f2DB2432Cb002E7abbF3dD869;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant LOCKZ = 0x492ECCaD3FA51d0B0725A25F0DD8d26535d61455;
    address constant ARB_SAFE = 0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363;
    address constant SEEDER = 0x99333EF0cD07671990f7e56032A41E4494a077B2; // the 0.5% buyback recipient

    ProjectBondFactory f;
    uint256 signerPk = 0x5D3;
    address keeper = makeAddr("keeper");
    uint256 spot0;

    function setUp() public {
        string memory rpc = vm.envOr("ARB_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        f = new ProjectBondFactory(
            ARB_SAFE, USDC, PM, POSM, PERMIT2, LOCKZ, vm.addr(signerPk), ARB_SAFE, SEEDER, 200, 50, 5e6
        );
        vm.startPrank(ARB_SAFE);
        ILockzAdmin(LOCKZ).setFeeExempt(address(f), true);
        f.grantRole(f.KEEPER_ROLE(), keeper);
        vm.stopPrank();
        spot0 = _spot();
    }

    function _key() internal pure returns (PoolKey memory) {
        return PoolKey(Currency.wrap(SDM), Currency.wrap(USDC), 20000, 400, IHooks(address(0)));
    }

    /// USDC raw per whole SDM × 1e18 (SDM is currency0).
    function _spot() internal view returns (uint256) {
        (uint160 s,,,) = IPoolManager(PM).getSlot0(_key().toId());
        return Math.mulDiv(Math.mulDiv(s, s, 1 << 96), 1e36, 1 << 96);
    }

    function _params(uint256 start) internal pure returns (BondParams memory) {
        return BondParams({
            token: SDM,
            project: ARB_SAFE,
            capacity: 750_000e18,
            poolSide: 500_000e18,
            walletCap: 75_000e18,
            startPrice: start,
            floorPrice: (start * 85) / 95,
            decayBpsPerDay: 20,
            bumpBps: 500,
            lpBps: 6000,
            earnBps: 0,
            release: 30 days,
            duration: 11 days,
            lockDuration: 365 days,
            earnTerm: 0,
            poolFee: 20000,
            tickSpacing: 400,
            maxDiscountBps: 800,maxPerHourBps: 10_000
        });
    }

    function _open(BondParams memory p) internal returns (ProjectBond b) {
        uint256 dl = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, f.openDigest(p, 1, dl));
        if (IERC20(SDM).balanceOf(ARB_SAFE) < 1_250_000e18) deal(SDM, ARB_SAFE, 1_250_000e18);
        vm.startPrank(ARB_SAFE);
        IERC20(SDM).approve(address(f), type(uint256).max);
        b = ProjectBond(f.open(p, 1, dl, abi.encodePacked(r, s, v)));
        vm.stopPrank();
    }

    function _buyers(ProjectBond b, uint256 n, uint256 amt) internal {
        vm.prank(keeper);
        f.postPrice(SDM, spot0); // the keeper's reference = the pool's price today
        for (uint256 i; i < n; ++i) {
            address u = address(uint160(0xB000 + i));
            deal(USDC, u, amt);
            vm.startPrank(u);
            IERC20(USDC).approve(address(b), amt);
            b.buy(amt, 0, u);
            vm.stopPrank();
        }
    }

    function test_fork_poolAndLockzReady() public {
        assertGt(spot0, 0, "pool initialized");
        assertEq(ILockzAdmin(LOCKZ).positionManagerKind(POSM), 1, "Lockz accepts the v4 PositionManager");
        emit log_named_decimal_uint("SDM spot, USDC per SDM", spot0 / 1e18, 6);
    }

    function test_fork_fullPilotCycle() public {
        ProjectBond b = _open(_params((spot0 * 95) / 100)); // starts 5% under market
        assertApproxEqAbs(b.spotPrice(), spot0, 1);

        _buyers(b, 8, 400e6); // $3,200
        assertGt(b.sold(), 0);
        assertEq(IERC20(USDC).balanceOf(SEEDER) > 0, true);

        vm.warp(block.timestamp + 11 days);
        b.close();

        uint256 lp = b.lpQuote();
        assertEq(lp, (3_200e6 * 9750 / 10_000) * 6000 / 10_000);

        uint256 safeSdm = IERC20(SDM).balanceOf(ARB_SAFE);
        (uint160 sq,,,) = IPoolManager(PM).getSlot0(_key().toId());
        vm.prank(keeper);
        (uint256 positionId, address lock) =
            b.lockLiquidity(uint160((uint256(sq) * 995) / 1000), uint160((uint256(sq) * 1005) / 1000), 0, (lp * 99) / 100, block.timestamp);

        assertTrue(ILockzAdmin(LOCKZ).isLock(lock), "a real Lockz lock");
        assertEq(IERC721(POSM).ownerOf(positionId), lock, "position is in the lock");
        assertEq(IPositionLock(lock).owner(), ARB_SAFE, "the Safe owns the lock");
        assertEq(IPositionLock(lock).unlockTime(), uint64(block.timestamp + 365 days));
        assertLe(IERC20(USDC).balanceOf(address(b)), 0, "every pool-share dollar used or returned");
        assertGt(IERC20(SDM).balanceOf(ARB_SAFE), safeSdm, "unused pool-side SDM went back");
        // what's left in the bond is exactly what buyers are owed
        assertEq(IERC20(SDM).balanceOf(address(b)), b.sold());

        vm.warp(block.timestamp + 30 days);
        vm.prank(address(uint160(0xB000)));
        b.claim(1);
        assertGt(IERC20(SDM).balanceOf(address(uint160(0xB000))), 0);
    }

    function test_fork_bandRefusesBadPoolPrice() public {
        // a bond priced far above the pool: the pool would be under 0.9× its last price
        BondParams memory p = _params((spot0 * 150) / 100);
        p.floorPrice = p.startPrice;
        ProjectBond b = _open(p);
        _buyers(b, 1, 100e6);
        vm.warp(block.timestamp + 11 days);
        b.close();
        (uint160 sq,,,) = IPoolManager(PM).getSlot0(_key().toId());
        uint160 lo = uint160((uint256(sq) * 995) / 1000);
        uint160 hi = uint160((uint256(sq) * 1005) / 1000);
        vm.prank(keeper);
        vm.expectPartialRevert(ProjectBond.KeeperOutOfRange.selector); // a keeper only locks within ±5% of the average paid
        b.lockLiquidity(lo, hi, 0, 0, block.timestamp);
        vm.prank(ARB_SAFE);
        vm.expectPartialRevert(ProjectBond.OutOfBand.selector); // and even the Safe can't lock under 0.9× the average paid
        b.lockLiquidity(lo, hi, 0, 0, block.timestamp);
        // the project can still take the pool share after the grace period
        vm.warp(block.timestamp + 30 days);
        vm.prank(ARB_SAFE);
        b.releasePoolShare();
        assertEq(IERC20(USDC).balanceOf(address(b)), 0);
    }
}

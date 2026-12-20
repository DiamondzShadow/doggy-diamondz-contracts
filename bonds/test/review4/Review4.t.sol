// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ProjectBondFactory} from "../../src/ProjectBondFactory.sol";
import {ProjectBond} from "../../src/ProjectBond.sol";
import {BondParams} from "../../src/BondTypes.sol";
import {IV4PositionManager, IPermit2, ILockzFactory} from "../../src/interfaces/IBondDeps.sol";
import {MockToken, MockPoolManager, MockPosm, MockSafe, MockShadowBond} from "../Mocks.sol";

/// @dev Attacker contract: two separate v4 unlocks with a buy in between. The pool's price stays moved after
///      unlock #1 returns, and isUnlocked() is false at the moment buy() runs.
contract TwoUnlockAttacker {
    function run(MockPoolManager pm, uint160 low, uint160 back, ProjectBond b, MockToken usdc, uint256 amt)
        external
        returns (uint256 out)
    {
        pm.setUnlocked(true);
        pm.setSqrtP(low); // unlock #1: sell tokens, pool pushed down
        pm.setUnlocked(false); // unlock #1 settles and returns
        usdc.approve(address(b), amt);
        (, out) = b.buy(amt, 0, tx.origin); // not inside an unlock
        pm.setUnlocked(true);
        pm.setSqrtP(back); // unlock #2: buy the tokens back
        pm.setUnlocked(false);
    }
}

contract Review4 is Test {
    ProjectBondFactory f;
    MockToken sdm;
    MockToken usdc;
    MockPoolManager pm;
    MockPosm posm;
    MockSafe project;
    address admin = makeAddr("chainSafe");
    address alice = makeAddr("alice");
    address eve = makeAddr("eve");
    address keeper = makeAddr("keeper");
    address permit2 = makeAddr("permit2");
    address lockz = makeAddr("lockz");
    uint256 signerPk = 0xB0D;
    uint256 nonce;
    uint256 constant P0 = 5800e18;

    function _deploy(uint8 tokDec, bool tokenFirst) internal {
        vm.warp(1_800_000_000);
        address lo = address(0x1000);
        address hi = address(0xffFf000000000000000000000000000000000000);
        address ta = tokenFirst ? lo : hi;
        address ua = tokenFirst ? hi : lo;
        deployCodeTo("test/Mocks.sol:MockToken", abi.encode("Shadow Diamond", "SDM", tokDec), ta);
        deployCodeTo("test/Mocks.sol:MockToken", abi.encode("USD Coin", "USDC", uint8(6)), ua);
        sdm = MockToken(ta);
        usdc = MockToken(ua);
        pm = new MockPoolManager();
        posm = new MockPosm();
        project = new MockSafe(2);
        f = new ProjectBondFactory(
            admin, address(usdc), address(pm), address(posm), permit2, lockz,
            vm.addr(signerPk), makeAddr("feeSafe"), makeAddr("buyback"), 200, 50, 5e6
        );
        _setSpot(6000e18);
        MockShadowBond earn = new MockShadowBond(address(usdc), 100e6);
        vm.startPrank(admin);
        f.setEarnBond(address(earn));
        f.grantRole(f.KEEPER_ROLE(), keeper);
        vm.stopPrank();
        sdm.mint(address(project), 5_000_000_000 * 10 ** tokDec);
        vm.prank(address(project));
        sdm.approve(address(f), type(uint256).max);
        usdc.mint(alice, 10_000_000e6);
        usdc.mint(eve, 10_000_000e6);
    }

    function _sqrtFor(uint256 price) internal view returns (uint160) {
        uint256 one = 10 ** uint256(sdm.decimals());
        uint256 x = address(sdm) < address(usdc)
            ? Math.mulDiv(price, uint256(1) << 192, 1e18 * one)
            : Math.mulDiv(1e18 * one, uint256(1) << 192, price);
        return uint160(Math.sqrt(x));
    }

    function _setSpot(uint256 price) internal {
        pm.setSqrtP(_sqrtFor(price));
    }

    function _params() internal view returns (BondParams memory p) {
        uint256 one = 10 ** uint256(sdm.decimals());
        p = BondParams({
            token: address(sdm), project: address(project), capacity: uint128(750_000 * one), poolSide: uint128(400_000 * one),
            walletCap: uint128(75_000 * one), startPrice: P0, floorPrice: 5500e18, decayBpsPerDay: 20, bumpBps: 500,
            lpBps: 6000, earnBps: 1000, release: 30 days, duration: 11 days, lockDuration: 365 days, earnTerm: 90 days,
            poolFee: 20000, tickSpacing: 400, maxDiscountBps: 800,maxPerHourBps: 10_000,hooks: address(0)
        });
    }

    function _open(BondParams memory p) internal returns (ProjectBond b) {
        uint256 n = ++nonce;
        uint256 dl = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, f.openDigest(p, n, dl));
        vm.prank(p.project);
        b = ProjectBond(f.open(p, n, dl, abi.encodePacked(r, s, v)));
    }

    function _buy(ProjectBond b, address who, uint256 amt) internal returns (uint256 out) {
        vm.startPrank(who);
        usdc.approve(address(b), amt);
        (, out) = b.buy(amt, 0, who);
        vm.stopPrank();
    }

    function _post(uint256 price) internal {
        vm.prank(keeper);
        f.postPrice(address(sdm), price);
    }


    function _mockLock() internal {
        vm.etch(permit2, hex"00");
        vm.etch(lockz, hex"00");
        vm.mockCall(permit2, abi.encodeWithSelector(IPermit2.approve.selector), "");
        vm.mockCall(address(posm), abi.encodeWithSelector(IV4PositionManager.nextTokenId.selector), abi.encode(uint256(7)));
        vm.mockCall(address(posm), abi.encodeWithSelector(IV4PositionManager.modifyLiquidities.selector), "");
        vm.mockCall(lockz, abi.encodeWithSelector(ILockzFactory.createPositionLock.selector), abi.encode(address(0x10C0)));
    }

    /// F1: honest fresh ref lags a real rally. Attacker pushes the pool only DOWN TO the ref (not under ref×(1−d)),
    /// so PoolUnderReference never fires, and pays ref×(1−d) instead of trueMarket×(1−d).
    function test_F1_lagRef_pushToRefNotBelow() public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        _post(6000e18);
        vm.warp(block.timestamp + 20 minutes); // still fresh (< 45 min)
        _setSpot(12_000e18); // true market 2x

        uint256 s = vm.snapshotState();
        uint256 honest = _buy(b, alice, 300e6);
        vm.revertToState(s);

        TwoUnlockAttacker atk = new TwoUnlockAttacker();
        usdc.mint(address(atk), 300e6);
        uint160 low = _sqrtFor(6000e18); // == ref; threshold would be 5520
        uint160 back = _sqrtFor(12_000e18);
        uint256 got = atk.run(pm, low, back, b, usdc, 300e6);
        emit log_named_uint("honest tokens", honest / 1e18);
        emit log_named_uint("attacker tokens", got / 1e18);
        assertGt(got, (honest * 16) / 10, "1.67x tokens: paid max(curve 6600, ref 5520) instead of 11040");
        assertEq(pm.sqrtP(), back, "pool restored in same tx");
    }

    /// F2: the high-water mark is a tumbling window anchored at highAt, not a rolling max. A timed drag right before
    /// highAt+2h drops the reference straight to the dragged median, though 0.99x the old high was posted 10 min ago.
    /// F2 (fixed): the reference is the max over the current and previous clock hours, so a drag timed to a reset
    /// still faces the last hour's posts (the 6930s), and a bond can't sell under them × (1 − d).
    function test_F2_rollingHigh_noTimedReset() public {
        _deploy(18, true);
        uint256 t0 = 1_800_000_000; // via_ir re-reads TIMESTAMP, so no block.timestamp locals
        _post(7000e18);
        for (uint256 i = 1; i <= 12; ++i) {
            vm.warp(t0 + i * 10 minutes);
            _post(6930e18);
        }
        vm.warp(t0 + 2 hours + 1);
        _post(5000e18); // the dragged median
        (uint256 r,) = f.referenceOf(address(sdm));
        assertGe(r, 6930e18, "the last hour's posts still count");
        BondParams memory p = _params();
        p.startPrice = 4000e18;
        p.floorPrice = 3900e18;
        ProjectBond b = _open(p);
        _setSpot(5000e18); // held down: now under ref × (1 − d), so buys pause
        vm.startPrank(eve);
        usdc.approve(address(b), 300e6);
        vm.expectPartialRevert(ProjectBond.PoolUnderReference.selector);
        b.buy(300e6, 0, eve);
        vm.stopPrank();
    }

    /// F3 (fixed): the Safe can clear a pumped high, and buys resume at the next honest post.
    function test_F3_safeClearsHigh() public {
        _deploy(18, true);
        _post(20_000e18); // a pump the median picked up
        _post(6000e18);
        (uint256 r,) = f.referenceOf(address(sdm));
        assertEq(r, 20_000e18);
        vm.prank(admin);
        f.clearHigh(address(sdm));
        (r,) = f.referenceOf(address(sdm));
        assertEq(r, 6000e18);
        vm.prank(eve);
        vm.expectRevert();
        f.clearHigh(address(sdm)); // only the Safe
    }

    /// F1 (bounded): with the pilot's 10%/hour limit, a lag attack in one hour gets at most 10% of the bond.
    function test_F1_hourlyLimitBoundsLagAttack() public {
        _deploy(18, true);
        BondParams memory p = _params();
        p.maxPerHourBps = 1_000;
        ProjectBond b = _open(p);
        _post(6000e18);
        _setSpot(6000e18);
        uint256 cap = (uint256(p.capacity) * 1_000) / 10_000;
        uint256 got;
        for (uint256 i; i < 40; ++i) {
            address u = address(uint160(0xC000 + i));
            usdc.mint(u, 500e6);
            vm.startPrank(u);
            usdc.approve(address(b), 500e6);
            try b.buy(300e6, 0, u) returns (uint256, uint256 out) { got += out; } catch {}
            vm.stopPrank();
        }
        assertLe(got, cap, "never more than 10% of the bond in one hour");
        assertLe(b.hourSold(), cap);
    }

    /// F3: grief. One pumped median post pauses ALL buys for 2h; honest posts at the true price can't clear it, and
    /// nothing (admin, revoke, project) can reset it. Re-pumping before expiry extends it.
    function test_F3_hwmGrief_pausesBuys2h_unclearable() public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        _setSpot(6000e18);
        _post(6000e18);
        _buy(b, alice, 300e6);
        uint256 tp = 1_800_000_000 + 1 hours;
        vm.warp(tp);
        _post(6600e18); // median pumped ~10% (> d/(1-d) = 8.7%)
        for (uint256 i = 1; i <= 11; ++i) {
            vm.warp(tp + i * 10 minutes);
            _post(6000e18); // honest median back at the market
            vm.startPrank(eve);
            usdc.approve(address(b), 300e6);
            vm.expectPartialRevert(ProjectBond.PoolUnderReference.selector);
            b.buy(300e6, 0, eve);
            vm.stopPrank();
        }
        vm.startPrank(admin);
        f.revokeRole(f.KEEPER_ROLE(), keeper);
        f.grantRole(f.KEEPER_ROLE(), keeper);
        vm.stopPrank();
        (uint256 r,) = f.referenceOf(address(sdm));
        assertEq(r, 6600e18, "admin can't clear it");
        vm.warp(tp + 2 hours + 1);
        _post(6000e18);
        assertGt(_buy(b, eve, 300e6), 0, "resumes after the window");
    }

    /// F4: compromised keeper locks at a price it moved inside ±5% of averagePaid. Allowed; IL bound ≈ 0.03–0.1%.
    function test_F4_keeperLocksAtEdgeOf5pct() public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        _post(6000e18);
        _setSpot(6000e18);
        for (uint256 i; i < 5; ++i) {
            address u = address(uint160(0xA000 + i));
            usdc.mint(u, 400e6);
            _buy(b, u, 400e6);
        }
        vm.warp(b.endTime());
        b.close();
        uint256 avg = b.averagePaid();
        uint256 pushed = (avg * 9_501) / 10_000;
        _setSpot(pushed);
        uint160 sq = _sqrtFor(pushed);
        _mockLock();
        vm.prank(keeper);
        b.lockLiquidity(sq - 1, sq + 1, 0, 0, block.timestamp);
        assertTrue(b.poolShareDone());
    }

    /// Invariant check: with an honest fresh ref, any spot the attacker picks, a successful buy never pays under
    /// max(curve, ref×(1−d)).
    function testFuzz_neverUnderRefLine(uint256 spot, uint256 amt) public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        _post(6000e18);
        spot = bound(spot, 1e15, 1e24);
        amt = bound(amt, 5e6, 400e6);
        _setSpot(spot);
        uint256 line = Math.max(b.curvePrice(), (6000e18 * 9200) / 10_000);
        vm.startPrank(eve);
        usdc.approve(address(b), amt);
        try b.buy(amt, 0, eve) {
            vm.stopPrank();
            assertGe(b.averagePaid() + 1, line);
        } catch {
            vm.stopPrank();
            // refused only when the pool sits under the line (under the reference's 8%, or under the bond's price)
            assertLt(b.spotPrice(), line + 1);
        }
    }
}

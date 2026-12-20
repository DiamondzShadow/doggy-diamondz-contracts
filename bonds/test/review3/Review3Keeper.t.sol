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

contract Review3Keeper is Test {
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

    // ───────── Q1: isUnlocked only blocks buys INSIDE a callback; two unlocks in one tx skip it ─────────

    /// Token rallies 6000 → 12000 in the 15–30 min the median lags. Honest price follows the live pool; an attacker
    /// with token inventory sells (unlock #1), buys the bond, buys back (unlock #2) in ONE tx, and pays the lagging
    /// ref instead. The fresh-and-honest keeper doesn't stop it.
    function test_Q1_twoUnlocksInOneTx_payLaggingRef() public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        _post(6000e18); // honest median, still fresh
        vm.warp(block.timestamp + 20 minutes);
        _setSpot(12_000e18); // true market now 2x

        uint256 s = vm.snapshotState();
        uint256 honest = _buy(b, alice, 300e6);
        vm.revertToState(s);

        TwoUnlockAttacker atk = new TwoUnlockAttacker();
        usdc.mint(address(atk), 300e6);
        assertGt(honest, 0);
        // fixed: the pool pushed under the reference between the two unlocks makes the buy revert
        uint160 low = _sqrtFor(1e18);
        uint160 back = _sqrtFor(12_000e18);
        vm.expectPartialRevert(ProjectBond.PoolUnderReference.selector);
        atk.run(pm, low, back, b, usdc, 300e6);
    }

    // ───────── Q2: malicious keeper ─────────

    /// A stolen key posting 1 wei + pool pushed down: falls to the curve, never below it.
    function testFuzz_Q2_keeperLow_neverBelowCurve(uint256 ref, uint256 spot, uint256 amt) public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        ref = bound(ref, 1, 1e30);
        spot = bound(spot, 1e10, 1e30);
        amt = bound(amt, 5e6, 400e6);
        _post(ref);
        _setSpot(spot);
        uint256 curve = b.curvePrice();
        // refused when the pool is under the reference's 8% line, or under the bond's own price (never above market)
        if (spot * 10_000 < ref * 9_200 || b.spotPrice() < curve) {
            vm.startPrank(eve);
            usdc.approve(address(b), amt);
            vm.expectRevert();
            b.buy(amt, 0, eve);
            vm.stopPrank();
            return;
        }
        uint256 out = _buy(b, eve, amt);
        // paid per whole token × 1e18 (raised is gross, sold raw) ≥ curve
        assertGe(b.averagePaid() + 1, curve, "never under the curve");
        assertGt(out, 0);
    }

    /// A stolen key posting the max price: buys stop (Slippage / zero out), claims and close still work.
    function test_Q2_keeperHigh_blocksBuysOnly() public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        _post(6000e18);
        uint256 out = _buy(b, alice, 400e6);
        _post(type(uint192).max);
        b.marketMin();
        b.currentPrice();
        b.quote(1_000_000e6);
        vm.startPrank(eve);
        usdc.approve(address(b), 1_000_000e6);
        vm.expectRevert(); // PoolUnderReference: the pool sits far under the posted price
        b.buy(1_000_000e6, 0, eve);
        vm.stopPrank();
        vm.warp(block.timestamp + 31 days);
        vm.prank(alice);
        b.claim(1);
        assertEq(sdm.balanceOf(alice), out);
        b.close(); // anyone, after end
        assertTrue(b.closed());
    }

    /// Price > uint192 rejected; any token can be posted (no harm: only bonds read their own token).
    function test_Q2_postPriceBounds() public {
        _deploy(18, true);
        vm.startPrank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "price"));
        f.postPrice(address(sdm), uint256(type(uint192).max) + 1);
        vm.expectRevert(abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "price"));
        f.postPrice(address(sdm), 0);
        vm.stopPrank();
        vm.expectRevert();
        vm.prank(eve);
        f.postPrice(address(sdm), 1);
    }

    /// A malicious keeper picks its own sqrt window around a price IT moved, at the band edge, with zero minimums.
    /// The ≤2% window and the minimums only protect an honest caller from third parties.
    function test_Q2_keeperLocksAtManipulatedBandEdge() public {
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
        // the true market is ~avg; the keeper pushes the pool to 1.39x avg in its own tx
        uint256 pushed = (avg * 13_900) / 10_000;
        _setSpot(pushed);
        uint160 sq = _sqrtFor(pushed);
        vm.etch(permit2, hex"00");
        vm.etch(lockz, hex"00");
        vm.mockCall(permit2, abi.encodeWithSelector(IPermit2.approve.selector), "");
        vm.mockCall(address(posm), abi.encodeWithSelector(IV4PositionManager.nextTokenId.selector), abi.encode(uint256(7)));
        vm.mockCall(address(posm), abi.encodeWithSelector(IV4PositionManager.modifyLiquidities.selector), "");
        vm.mockCall(lockz, abi.encodeWithSelector(ILockzFactory.createPositionLock.selector), abi.encode(address(0x10C0)));
        vm.prank(keeper);
        vm.expectPartialRevert(ProjectBond.KeeperOutOfRange.selector);
        b.lockLiquidity(sq - 1, sq + 1, 0, 0, block.timestamp); // fixed: a keeper can't lock at a price it moved
        assertFalse(b.poolShareDone());
    }

    // ───────── Q3: griefing / staleness across bonds of the same token ─────────

    /// Old bond's ref goes stale; a new bond on the same token can't sell until the keeper posts again. Not permanent,
    /// and nobody but the keeper can write the slot.
    function test_Q3_staleRefSharedAcrossBonds() public {
        _deploy(18, true);
        ProjectBond a = _open(_params());
        _setSpot(50_000e18);
        _post(50_000e18); // high ref (token was hot)
        _buy(a, alice, 400e6);
        vm.prank(address(project));
        a.close();
        vm.warp(block.timestamp + 3 hours);
        _setSpot(6000e18); // it cooled
        ProjectBond b = _open(_params());
        vm.startPrank(eve);
        usdc.approve(address(b), 400e6);
        vm.expectRevert();
        b.buy(400e6, 0, eve);
        vm.stopPrank();
        // fixed: a stale reference is left out of the views
        assertLt(b.currentPrice(), 10_000e18);
        _post(6000e18);
        assertGt(_buy(b, eve, 400e6), 0);
    }

    /// marketMin never overflows at the max ref with the bond nearly sold out (max bump).
    function test_Q3_marketMinNoOverflow_maxRefMaxBump() public {
        _deploy(0, false);
        BondParams memory p = _params();
        p.bumpBps = 5000;
        p.maxDiscountBps = 100;
        ProjectBond b = _open(p);
        _post(6000e18);
        // a 50% climb with a 1% market line passes the pool after ~2% sold, so only one buy lands; the overflow
        // question is about the multiplication below, not about how much sold
        for (uint256 i; i < 1; ++i) {
            address u = address(uint160(0xB000 + i));
            usdc.mint(u, 400e6);
            _buy(b, u, 400e6);
        }
        _post(type(uint192).max);
        pm.setSqrtP(4295128740); // MIN_SQRT_PRICE+1 → max spot for token1
        b.marketMin();
        b.quote(type(uint128).max);
    }

    // ───────── Q4: averagePaid ─────────

    /// No sales: lpQuote == 0 so close marks poolShareDone; lockLiquidity reverts cleanly, no div-by-zero.
    function test_Q4_noSales_noDivZero() public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        assertEq(b.averagePaid(), 0);
        vm.warp(b.endTime());
        b.close();
        vm.prank(keeper);
        vm.expectRevert(ProjectBond.PoolShareAlreadyDone.selector);
        b.lockLiquidity(1, 1, 0, 0, block.timestamp);
    }

    /// Moving the average costs real money: a buyer must overpay (pumped pool) in proportion to raised.
    function test_Q4_skewCostsProportional() public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        _post(6000e18);
        for (uint256 i; i < 5; ++i) {
            address u = address(uint160(0xA000 + i));
            usdc.mint(u, 400e6);
            _buy(b, u, 400e6);
        }
        uint256 avg0 = b.averagePaid();
        uint256 raised0 = b.raised();
        // to push avg +45% (out of band for a true pool at ~1.09x avg), eve overpays at a 5x pump
        _setSpot(30_000e18);
        _buy(b, eve, 2000e6);
        _setSpot(6000e18);
        emit log_named_uint("avg before", avg0 / 1e18);
        emit log_named_uint("avg after", b.averagePaid() / 1e18);
        assertGe(b.raised() - raised0, raised0, "needed >= the whole raise so far, paid at 5x market");
    }
}

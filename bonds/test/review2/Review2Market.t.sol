// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ProjectBondFactory} from "../../src/ProjectBondFactory.sol";
import {ProjectBond} from "../../src/ProjectBond.sol";
import {BondParams} from "../../src/BondTypes.sol";
import {MockToken, MockPoolManager, MockPosm, MockSafe, MockShadowBond} from "../Mocks.sol";

contract Review2Market is Test {
    ProjectBondFactory f;
    MockToken sdm;
    MockToken usdc;
    MockPoolManager pm;
    MockSafe project;
    address admin = makeAddr("chainSafe");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address eve = makeAddr("eve");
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
        project = new MockSafe(2);
        f = new ProjectBondFactory(
            admin, address(usdc), address(pm), address(new MockPosm()), makeAddr("permit2"), makeAddr("lockz"),
            vm.addr(signerPk), makeAddr("feeSafe"), makeAddr("buyback"), 200, 50, 5e6
        );
        _setSpot(6000e18);
        MockShadowBond earn = new MockShadowBond(address(usdc), 100e6);
        vm.prank(admin);
        f.setEarnBond(address(earn));
        bytes32 kr = f.KEEPER_ROLE();
        vm.prank(admin);
        f.grantRole(kr, address(this));
        sdm.mint(address(project), 5_000_000_000 * 10 ** tokDec);
        vm.prank(address(project));
        sdm.approve(address(f), type(uint256).max);
        usdc.mint(alice, 10_000_000e6);
        usdc.mint(bob, 10_000_000e6);
        usdc.mint(eve, 10_000_000e6);
    }

    function _setSpot(uint256 price) internal {
        uint256 one = 10 ** uint256(sdm.decimals());
        uint256 x = address(sdm) < address(usdc)
            ? Math.mulDiv(price, uint256(1) << 192, 1e18 * one)
            : Math.mulDiv(1e18 * one, uint256(1) << 192, price);
        pm.setSqrtP(uint160(Math.sqrt(x)));
    }

    function _params() internal view returns (BondParams memory p) {
        uint256 one = 10 ** uint256(sdm.decimals());
        p = BondParams({
            token: address(sdm), project: address(project), capacity: uint128(750_000 * one), poolSide: uint128(400_000 * one),
            walletCap: uint128(75_000 * one), startPrice: P0, floorPrice: 5500e18, decayBpsPerDay: 20, bumpBps: 2000,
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
        f.postPrice(address(sdm), price);
    }

    /// Q1 (fixed): token rallies to $0.10 and the keeper's median caught up. Pushing the pool down inside the buy
    /// transaction no longer reaches the curve: the posted reference price holds the market line.
    function test_downManipulation_heldByReference() public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        _setSpot(100_000e18); // $0.10
        _post(100_000e18);
        uint256 honest = _buy(b, alice, 400e6);
        assertGt(honest, 0);
        _setSpot(1000e18); // attacker, same block: pool pushed under the curve
        vm.startPrank(eve);
        usdc.approve(address(b), 400e6);
        vm.expectPartialRevert(ProjectBond.PoolUnderReference.selector);
        b.buy(400e6, 0, eve); // refused, not cheapened
        vm.stopPrank();
    }

    /// Q1 (fixed): the zero-capital version runs inside a v4 unlock callback; buys from there are refused.
    function test_buyInsideUnlockRefused() public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        _post(6000e18);
        pm.setUnlocked(true);
        vm.startPrank(eve);
        usdc.approve(address(b), 400e6);
        vm.expectRevert(ProjectBond.InsidePoolSwap.selector);
        b.buy(400e6, 0, eve);
        vm.stopPrank();
    }

    /// Q2 (still holds): a pumped pool hurts only that buyer; the curve is untouched.
    function test_pumpOnlyHitsThatBuyer_curveUntouched() public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        _post(6000e18);
        uint256 curveBefore = b.curvePrice();
        _setSpot(20_000e18); // pumped 3.3x, buyer with minOut=0 overpays
        _buy(b, alice, 1000e6);
        _setSpot(6000e18);
        assertApproxEqRel(b.lastPrice(), curveBefore * 10_133 / 10_000, 0.01e18);
        assertEq(b.currentPrice(), b.curvePrice());
    }

    /// Q3 (fixed): one min buy with a pumped pool right before the end barely moves the band's reference (the
    /// average price paid), so the true pool price stays inside [0.9x, 1.4x] of it.
    function test_lastSecondGrief_doesntMoveBand() public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        _setSpot(6600e18);
        _post(6600e18);
        for (uint256 i; i < 5; ++i) {
            address u = address(uint160(0xA000 + i));
            usdc.mint(u, 400e6);
            _buy(b, u, 400e6);
        }
        uint256 avgBefore = b.averagePaid();
        vm.warp(b.endTime() - 1);
        _post(6600e18);
        _setSpot(9000e18); // pump ~1.36x inside eve's tx
        _buy(b, eve, 5e6);
        _setSpot(6600e18);
        uint256 avgAfter = b.averagePaid();
        assertApproxEqRel(avgAfter, avgBefore, 0.01e18, "a $5 buy can't move the average");
        uint256 spot = b.spotPrice();
        assertGe(spot, (avgAfter * 9_000) / 10_000);
        assertLe(spot, (avgAfter * 14_000) / 10_000);
    }

    /// Q3 (fixed, other direction): token rallied; the pool pushed down on a last buy can't pin the band either.
    function test_lastSecondGrief_downDirection_doesntMoveBand() public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        _setSpot(12_000e18);
        _post(12_000e18);
        _buy(b, alice, 400e6);
        _buy(b, bob, 400e6);
        uint256 avgBefore = b.averagePaid();
        vm.warp(b.endTime() - 1);
        _post(12_000e18);
        _setSpot(1000e18);
        vm.startPrank(eve);
        usdc.approve(address(b), 5e6);
        vm.expectPartialRevert(ProjectBond.PoolUnderReference.selector);
        b.buy(5e6, 0, eve); // the push-down buy can't even happen now
        vm.stopPrank();
        _setSpot(12_000e18);
        assertEq(b.averagePaid(), avgBefore);
    }

    /// Q3 (fixed): when the market line binds it climbs with sales, so splitting a buy gains nothing meaningful.
    function test_splitBuys_whenMarketBinds() public {
        _deploy(18, true);
        ProjectBond b = _open(_params());
        _setSpot(100_000e18);
        _post(100_000e18);
        uint256 oneShot;
        {
            uint256 s = vm.snapshotState();
            oneShot = _buy(b, alice, 6900e6);
            vm.revertToState(s);
        }
        uint256 split;
        for (uint256 i; i < 10; ++i) split += _buy(b, alice, 690e6);
        emit log_named_uint("one shot", oneShot / 1e18);
        emit log_named_uint("ten splits", split / 1e18);
        assertLe(split, (oneShot * 10_050) / 10_000, "within 0.5%");
    }

    /// Q4: marketMin / spot never overflow across the whole sqrt range, both orderings, decimals 0 and 18.
    function _sweep(uint8 dec, bool tokenFirst) internal {
        _deploy(dec, tokenFirst);
        ProjectBond b = _open(_params());
        _post(6000e18);
        uint160[6] memory s = [
            TickMath.MIN_SQRT_PRICE, TickMath.MIN_SQRT_PRICE + 1, uint160(1 << 96), uint160(1 << 128),
            TickMath.MAX_SQRT_PRICE - 2, TickMath.MAX_SQRT_PRICE - 1
        ];
        for (uint256 i; i < s.length; ++i) {
            pm.setSqrtP(s[i]);
            b.marketMin();
            b.currentPrice();
            b.quote(5e6);
        }
    }

    function test_sweep_t0_d18() public { _sweep(18, true); }
    function test_sweep_t1_d18() public { _sweep(18, false); }
    function test_sweep_t0_d0() public { _sweep(0, true); }
    function test_sweep_t1_d0() public { _sweep(0, false); }

    function testFuzz_spotRoundTrip(uint256 price, bool tokenFirst) public {
        _deploy(18, tokenFirst);
        ProjectBond b = _open(_params());
        price = bound(price, 1e17, 1e30); // harness range (USDC raw x1e18 per whole token)
        _setSpot(price);
        assertApproxEqRel(b.spotPrice(), price, 1e12); // within 1e-6
    }
}

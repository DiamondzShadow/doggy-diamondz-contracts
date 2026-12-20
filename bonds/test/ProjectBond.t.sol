// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ProjectBondFactory} from "../src/ProjectBondFactory.sol";
import {ProjectBond} from "../src/ProjectBond.sol";
import {BondParams} from "../src/BondTypes.sol";
import {MockToken, TaxToken, MockPoolManager, MockPosm, MockSafe, MockShadowBond} from "./Mocks.sol";

contract ProjectBondTest is Test {
    ProjectBondFactory f;
    MockToken sdm;
    MockToken usdc;
    MockPoolManager pm;
    MockSafe project;
    MockShadowBond earn;
    address admin = makeAddr("chainSafe");
    address feeSafe = makeAddr("feeSafe");
    address feeBuyback = makeAddr("buyback");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    uint256 signerPk = 0xB0D;
    address signer;
    uint256 nonce;

    uint256 constant P0 = 6600e18; // $0.0066 per whole token (USDC raw × 1e18)
    uint256 REF = 7000e18; // the keeper's reference price the helpers post

    function setUp() public {
        vm.warp(1_800_000_000);
        signer = vm.addr(signerPk);
        sdm = new MockToken("Shadow Diamond", "SDM", 18);
        usdc = new MockToken("USD Coin", "USDC", 6);
        pm = new MockPoolManager();
        project = new MockSafe(2);
        f = new ProjectBondFactory(
            admin, address(usdc), address(pm), address(new MockPosm()), makeAddr("permit2"), makeAddr("lockz"),
            signer, feeSafe, feeBuyback, 200, 50, 5e6
        );
        _setSpot(7000e18); // the pool sits over the curve; the market line (8% under it) is under the curve too
        bytes32 kr = f.KEEPER_ROLE();
        vm.prank(admin);
        f.grantRole(kr, address(this));
        f.postPrice(address(sdm), 7000e18);
        earn = new MockShadowBond(address(usdc), 100e6);
        vm.prank(admin);
        f.setEarnBond(address(earn));
        sdm.mint(address(project), 5_000_000_000e18);
        vm.prank(address(project));
        sdm.approve(address(f), type(uint256).max);
        for (uint256 i; i < 2; ++i) {
            address u = i == 0 ? alice : bob;
            usdc.mint(u, 1_000_000e6);
        }
    }

    /// Point the mock pool at a price (USDC raw per whole token × 1e18).
    function _setSpot(uint256 price) internal {
        uint256 x = address(sdm) < address(usdc)
            ? Math.mulDiv(price, uint256(1) << 192, 1e36) // token is currency0
            : Math.mulDiv(1e36, uint256(1) << 192, price); // token is currency1
        pm.setSqrtP(uint160(Math.sqrt(x)));
    }

    function _params() internal view returns (BondParams memory p) {
        p = BondParams({
            token: address(sdm),
            project: address(project),
            capacity: 750_000e18,
            poolSide: 400_000e18,
            walletCap: 75_000e18,
            startPrice: P0,
            floorPrice: 5916e18,
            decayBpsPerDay: 20,
            bumpBps: 2000,
            lpBps: 6000,
            earnBps: 1000,
            release: 30 days,
            duration: 11 days,
            lockDuration: 365 days,
            earnTerm: 90 days,
            poolFee: 20000,
            tickSpacing: 400,
            maxDiscountBps: 800,maxPerHourBps: 10_000,hooks: address(0)
        });
    }

    function _sign(BondParams memory p, uint256 n, uint256 deadline) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, f.openDigest(p, n, deadline));
        return abi.encodePacked(r, s, v);
    }

    function _open(BondParams memory p) internal returns (ProjectBond b) {
        uint256 n = ++nonce;
        uint256 dl = block.timestamp + 1 days;
        bytes memory sig = _sign(p, n, dl);
        vm.prank(p.project);
        b = ProjectBond(f.open(p, n, dl, sig));
    }

    function _buy(ProjectBond b, address who, uint256 amt) internal returns (uint256 id, uint256 out) {
        f.postPrice(address(sdm), REF);
        vm.startPrank(who);
        usdc.approve(address(b), amt);
        (id, out) = b.buy(amt, 0, who);
        vm.stopPrank();
    }

    // ───────── open ─────────

    function test_open_movesTokensAndRecords() public {
        ProjectBond b = _open(_params());
        assertEq(sdm.balanceOf(address(b)), 1_150_000e18);
        assertEq(f.openBond(address(sdm)), address(b));
        assertTrue(f.isBond(address(b)));
        assertEq(b.currentPrice(), P0);
        assertEq(b.name(), "SDM bond release");
        assertEq(b.symbol(), "bSDM");
        assertTrue(b.isOpen());
    }

    function test_open_refusals() public {
        BondParams memory p = _params();
        uint256 dl = block.timestamp + 1 days;

        // not the project
        bytes memory sig = _sign(p, 99, dl);
        vm.prank(alice);
        vm.expectRevert(ProjectBondFactory.NotProject.selector);
        f.open(p, 99, dl, sig);

        // signed by someone else
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBAD, f.openDigest(p, 98, dl));
        vm.prank(address(project));
        vm.expectRevert(ProjectBondFactory.BadSignature.selector);
        f.open(p, 98, dl, abi.encodePacked(r, s, v));

        // params changed after signing
        sig = _sign(p, 97, dl);
        BondParams memory changed = _params();
        changed.floorPrice = 1e18;
        vm.prank(address(project));
        vm.expectRevert(ProjectBondFactory.BadSignature.selector);
        f.open(changed, 97, dl, sig);

        // expired
        sig = _sign(p, 96, dl);
        vm.warp(dl + 1);
        vm.prank(address(project));
        vm.expectRevert(ProjectBondFactory.Expired.selector);
        f.open(p, 96, dl, sig);
    }

    function _expectBad(BondParams memory p, bytes memory err) internal {
        uint256 n = ++nonce;
        uint256 dl = block.timestamp + 1 days;
        bytes memory sig = _sign(p, n, dl);
        vm.prank(p.project);
        vm.expectRevert(err);
        f.open(p, n, dl, sig);
    }

    function test_open_limits() public {
        BondParams memory p = _params();
        p.capacity = 250_000_001e18; // > 5% of 5B
        p.walletCap = 1;
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "capacity"));

        p = _params();
        p.walletCap = 75_001e18; // > 10% of capacity
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "walletCap"));

        p = _params();
        p.release = 13 days;
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "release"));

        p = _params();
        p.duration = 31 days;
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "duration"));

        p = _params();
        p.floorPrice = P0 + 1;
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "price"));

        p = _params();
        p.decayBpsPerDay = 101;
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "curve"));

        p = _params();
        p.poolSide = 0;
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "poolSide"));

        p = _params();
        p.lockDuration = 29 days;
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "lock"));

        p = _params();
        p.lpBps = 9500;
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "split"));

        uint160 keep = pm.sqrtP();
        pm.setSqrtP(0);
        _expectBad(_params(), abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "pool"));
        pm.setSqrtP(keep);

        p = _params();
        p.maxDiscountBps = 0;
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "maxDiscount"));
        p.maxDiscountBps = 2001;
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "maxDiscount"));

        // a 1-of-n Safe, or a plain wallet, can't open a bond
        p = _params();
        p.project = address(new MockSafe(1));
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.NotSafe.selector));
        p.project = alice;
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.NotSafe.selector));
    }

    function test_open_oneBondPerToken_thenAgainAfterClose() public {
        ProjectBond b = _open(_params());
        _expectBad(_params(), abi.encodeWithSelector(ProjectBondFactory.AlreadyOpen.selector, address(b)));
        vm.prank(address(project));
        b.close();
        assertEq(f.openBond(address(sdm)), address(0));
        _open(_params());
    }

    function test_open_refusesTransferTax() public {
        TaxToken tax = new TaxToken();
        tax.mint(address(project), 5_000_000_000e18);
        vm.prank(address(project));
        tax.approve(address(f), type(uint256).max);
        BondParams memory p = _params();
        p.token = address(tax);
        _expectBad(p, abi.encodeWithSelector(ProjectBondFactory.TransferTaxed.selector, 1_150_000e18, 1_138_500e18));
    }

    // ───────── price ─────────

    function test_price_driftsDownToFloor() public {
        ProjectBond b = _open(_params());
        vm.warp(block.timestamp + 1 days);
        assertEq(b.currentPrice(), P0 - (P0 * 20) / 10_000);
        vm.warp(block.timestamp + 10_000 days);
        _setSpot(6000e18); // a market 8% line (5,520) under the floor
        assertEq(b.currentPrice(), 5916e18);
    }

    function test_price_buyBumpsAndPaysMidpoint() public {
        ProjectBond b = _open(_params());
        (uint256 out, uint256 before, uint256 afterP) = b.quote(100e6);
        assertEq(before, P0);
        // ~15,151 tokens for $100 at $0.0066; the midpoint bump costs a hair
        assertApproxEqRel(out, 15_151e18, 0.003e18);
        assertLt(out, 15_151_515e15);
        assertEq(afterP, P0 + (P0 * 2000 * out) / (750_000e18 * 10_000));
        (, uint256 got) = _buy(b, alice, 100e6);
        assertEq(got, out);
        assertEq(b.currentPrice(), afterP);
    }

    // ───────── buy ─────────

    function test_buy_feesAndSplit() public {
        ProjectBond b = _open(_params());
        uint256 projBefore = usdc.balanceOf(address(project));
        _buy(b, alice, 100e6);
        // 2.0% Safe, 0.5% buyback, net 97.5: 60% pool, 10% earning, 30% treasury
        assertEq(usdc.balanceOf(feeSafe), 2e6);
        assertEq(usdc.balanceOf(feeBuyback), 0.5e6);
        assertEq(b.lpQuote(), 58.5e6);
        assertEq(b.earnQuote(), 9.75e6);
        assertEq(usdc.balanceOf(address(project)) - projBefore, 29.25e6);
        assertEq(usdc.balanceOf(address(b)), 58.5e6 + 9.75e6);
        assertEq(b.raised(), 100e6);
        assertEq(b.ownerOf(1), alice);
    }

    function test_buy_refusals() public {
        ProjectBond b = _open(_params());
        vm.startPrank(alice);
        usdc.approve(address(b), type(uint256).max);

        vm.expectRevert(abi.encodeWithSelector(ProjectBond.BelowMinimum.selector, 4e6, 5e6));
        b.buy(4e6, 0, alice);

        vm.expectRevert();
        b.buy(100e6, 20_000e18, alice); // slippage

        // wallet cap: 75,000 tokens ≈ $495 at the start price
        b.buy(450e6, 0, alice);
        vm.expectRevert();
        b.buy(100e6, 0, alice);
        vm.stopPrank();

        vm.prank(address(project));
        b.setPaused(true);
        vm.startPrank(bob);
        usdc.approve(address(b), type(uint256).max);
        vm.expectRevert(ProjectBond.IsPaused.selector);
        b.buy(100e6, 0, bob);
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert(ProjectBond.NotAllowed.selector);
        b.setPaused(false);
        vm.prank(admin); // chain Safe holds PAUSER_ROLE
        b.setPaused(false);

        vm.warp(block.timestamp + 11 days);
        vm.prank(bob);
        vm.expectRevert(ProjectBond.NotOpen.selector);
        b.buy(100e6, 0, bob);
    }

    function test_buy_cannotOversell() public {
        BondParams memory p = _params();
        p.capacity = 20_000e18;
        p.walletCap = 2_000e18;
        ProjectBond b = _open(p);
        uint256 sold;
        for (uint256 i; i < 12; ++i) {
            address u = address(uint160(0x1000 + i));
            usdc.mint(u, 1_000e6);
            vm.startPrank(u);
            usdc.approve(address(b), type(uint256).max);
            try b.buy(13e6, 0, u) returns (uint256, uint256 out) {
                sold += out;
            } catch {}
            vm.stopPrank();
        }
        assertLe(b.sold(), 20_000e18);
        assertEq(b.sold(), sold);
    }

    // ───────── claim ─────────

    function test_claim_linear_transferable_keptForRefund() public {
        ProjectBond b = _open(_params());
        (uint256 id, uint256 out) = _buy(b, alice, 100e6);
        assertEq(b.claimable(id), 0);
        vm.warp(block.timestamp + 15 days);
        assertEq(b.claimable(id), out / 2);
        vm.prank(alice);
        b.claim(id);
        assertEq(sdm.balanceOf(alice), out / 2);

        vm.prank(bob);
        vm.expectRevert(ProjectBond.NotAllowed.selector);
        b.claim(id);

        vm.prank(alice);
        b.transferFrom(alice, bob, id);
        vm.prank(address(project));
        b.setPaused(true); // claims never pause
        vm.warp(block.timestamp + 30 days);
        vm.prank(bob);
        b.claim(id);
        assertEq(sdm.balanceOf(bob), out - out / 2);
        assertEq(b.ownerOf(id), bob); // kept after the last claim, so a refund can still be paid on it
        assertEq(b.claimable(id), 0);
        assertEq(b.claimedTotal(), out);
    }

    // ───────── close ─────────

    function test_close_onlyProjectBeforeEnd_returnsUnsold_earns() public {
        ProjectBond b = _open(_params());
        for (uint256 i; i < 3; ++i) {
            address u = address(uint160(0x2000 + i));
            usdc.mint(u, 1_000e6);
            _buy(b, u, 450e6);
        }
        uint128 soldAmt = b.sold();
        vm.prank(alice);
        vm.expectRevert(ProjectBond.NotEnded.selector);
        b.close();

        uint256 projSdm = sdm.balanceOf(address(project));
        uint256 projUsdc = usdc.balanceOf(address(project));
        vm.prank(address(project));
        b.close();
        assertEq(sdm.balanceOf(address(project)) - projSdm, 750_000e18 - soldAmt);
        // earning share 10% of 97.5% of $1,350 = $131.625 ≥ $100 minimum → ShadowBond for the project
        assertEq(earn.issued(), 131.625e6);
        assertEq(earn.lastTo(), address(project));
        assertEq(usdc.balanceOf(address(project)), projUsdc);
        // the buyers' tokens and the pool side stay
        assertEq(sdm.balanceOf(address(b)), soldAmt + 400_000e18);
        assertFalse(b.isOpen());

        vm.prank(address(project));
        vm.expectRevert(ProjectBond.AlreadyClosed.selector);
        b.close();
    }

    function test_close_anyoneAfterEnd_earnFallsBackToProject() public {
        ProjectBond b = _open(_params());
        _buy(b, alice, 100e6); // earning share $9.75 < $100 minimum
        vm.warp(block.timestamp + 11 days);
        uint256 projUsdc = usdc.balanceOf(address(project));
        vm.prank(bob);
        b.close();
        assertEq(usdc.balanceOf(address(project)) - projUsdc, 9.75e6);
        assertEq(earn.issued(), 0);
    }

    function test_close_brokenEarnBondCantBlockClose() public {
        ProjectBond b = _open(_params());
        for (uint256 i; i < 3; ++i) {
            address u = address(uint160(0x3000 + i));
            usdc.mint(u, 1_000e6);
            _buy(b, u, 450e6);
        }
        earn.setBroken(true);
        uint256 projUsdc = usdc.balanceOf(address(project));
        vm.prank(address(project));
        b.close();
        assertEq(usdc.balanceOf(address(project)) - projUsdc, 131.625e6);
        assertEq(usdc.allowance(address(b), address(earn)), 0);
    }

    function test_close_noSales_returnsEverything() public {
        ProjectBond b = _open(_params());
        uint256 before = sdm.balanceOf(address(project));
        vm.warp(block.timestamp + 11 days);
        b.close();
        assertEq(sdm.balanceOf(address(project)) - before, 1_150_000e18);
        assertTrue(b.poolShareDone());
        assertEq(sdm.balanceOf(address(b)), 0);
    }

    function test_poolShare_graceThenBuyersAreRefunded() public {
        ProjectBond b = _open(_params());
        _buy(b, alice, 100e6);
        vm.warp(block.timestamp + 11 days);
        b.close();

        vm.prank(alice);
        vm.expectRevert(ProjectBond.NotAllowed.selector);
        b.lockLiquidity(1, 1, 0, 0, block.timestamp);

        vm.expectRevert(ProjectBond.GraceNotOver.selector);
        b.refundPoolShare();

        vm.warp(block.timestamp + 30 days);
        uint256 s0 = sdm.balanceOf(address(project));
        uint256 u0 = usdc.balanceOf(address(project));
        vm.prank(address(0xC0FFEE)); // anyone can trigger it
        b.refundPoolShare();
        // the project gets back only its own pool-side tokens, never the buyers' dollars
        assertEq(sdm.balanceOf(address(project)) - s0, 400_000e18);
        assertEq(usdc.balanceOf(address(project)), u0);
        assertEq(b.refundPool(), 58.5e6);
        assertEq(b.refundOf(1), 58.5e6); // the only buyer gets all of it
        vm.prank(bob);
        vm.expectRevert(ProjectBond.NotAllowed.selector);
        b.claimRefund(1);
        uint256 a0 = usdc.balanceOf(alice);
        vm.prank(alice);
        b.claimRefund(1);
        assertEq(usdc.balanceOf(alice) - a0, 58.5e6);
        vm.prank(alice);
        vm.expectRevert(ProjectBond.NothingToRefund.selector);
        b.claimRefund(1);
        vm.expectRevert(ProjectBond.PoolShareAlreadyDone.selector);
        b.refundPoolShare();
        // only the buyer's tokens are left
        assertEq(sdm.balanceOf(address(b)), b.sold());
        assertEq(usdc.balanceOf(address(b)), 0);
    }

    function test_refund_splitsByTokensBought() public {
        ProjectBond b = _open(_params());
        (uint256 ia, uint256 outA) = _buy(b, alice, 100e6);
        (uint256 ib, uint256 outB) = _buy(b, bob, 300e6);
        vm.warp(block.timestamp + 11 days);
        b.close();
        vm.warp(block.timestamp + 30 days);
        b.refundPoolShare();
        uint256 pool = b.refundPool();
        assertEq(b.refundOf(ia), (pool * outA) / (outA + outB));
        assertEq(b.refundOf(ib), (pool * outB) / (outA + outB));
        // a fully claimed release still gets its refund
        vm.warp(block.timestamp + 31 days);
        vm.startPrank(alice);
        b.claim(ia);
        b.claimRefund(ia);
        vm.stopPrank();
        vm.prank(bob);
        b.claimRefund(ib);
        assertLe(usdc.balanceOf(address(b)), 2); // at most rounding dust
    }

    function test_bondsCantBeCalledByOutsiders() public {
        vm.expectRevert(ProjectBondFactory.NotBond.selector);
        f.bondClosed(address(sdm));
        vm.expectRevert(ProjectBondFactory.NotBond.selector);
        f.lockPosition(1, alice, uint64(block.timestamp + 1));
    }

    function test_feesCapped_andFixedPerBond() public {
        ProjectBond b = _open(_params());
        vm.startPrank(admin);
        vm.expectRevert(ProjectBondFactory.FeeTooHigh.selector);
        f.setFees(400, 101);
        f.setFees(400, 100);
        vm.stopPrank();
        _buy(b, alice, 100e6);
        assertEq(usdc.balanceOf(feeSafe), 2e6); // the open bond keeps 2.0%
    }

    /// Escrow always covers what buyers are owed plus what hasn't been settled.
    function testFuzz_escrowCovers(uint96 a, uint96 c, uint32 dt) public {
        ProjectBond b = _open(_params());
        uint256 amtA = bound(uint256(a), 5e6, 450e6);
        uint256 amtC = bound(uint256(c), 5e6, 450e6);
        (uint256 id,) = _buy(b, alice, amtA);
        vm.warp(block.timestamp + bound(uint256(dt), 0, 40 days));
        if (b.isOpen()) _buy(b, bob, amtC);
        if (b.claimable(id) != 0) {
            vm.prank(alice);
            b.claim(id);
        }
        uint256 owed = uint256(b.sold()) - b.claimedTotal();
        uint256 unsettled = b.closed() ? 0 : uint256(750_000e18) - b.sold();
        uint256 pool = b.poolShareDone() ? 0 : 400_000e18;
        assertGe(sdm.balanceOf(address(b)), owed + unsettled + pool);
        assertGe(usdc.balanceOf(address(b)), b.lpQuote() + b.earnQuote());
    }

    // ───────── review fixes ─────────

    /// Review finding 6: the last buy fills exactly what's left and pays only for it.
    function test_buy_lastBuyFillsWhatsLeft() public {
        BondParams memory p = _params();
        p.capacity = 20_000e18;
        p.walletCap = 2_000e18;
        p.bumpBps = 500;
        ProjectBond b = _open(p); // the live 5% climb: the market line (92% × 1.05) stays under the pool to the last token
        uint256 i;
        while (b.sold() + 2_000e18 <= 20_000e18 && i < 20) {
            address u = address(uint160(0x5000 + i++));
            usdc.mint(u, 1_000e6);
            vm.startPrank(u);
            usdc.approve(address(b), type(uint256).max);
            (uint256 got,,) = b.quote(13e6);
            if (b.sold() + got > 20_000e18) { vm.stopPrank(); break; }
            b.buy(13e6, 0, u);
            vm.stopPrank();
        }
        uint256 left = 20_000e18 - b.sold();
        assertGt(left, 0);
        address last = address(0x6000);
        usdc.mint(last, 1_000e6);
        vm.startPrank(last);
        usdc.approve(address(b), type(uint256).max);
        uint256 before = usdc.balanceOf(last);
        (, uint256 out) = b.buy(13e6, 0, last);
        vm.stopPrank();
        assertEq(out, left);
        assertEq(b.sold(), 20_000e18);
        assertLt(before - usdc.balanceOf(last), 13e6, "paid only for what was left");
        assertFalse(b.isOpen());
        b.close(); // anyone can close a sold-out bond
    }

    /// Review finding 1: the keeper's sqrt-price window must be narrow and must contain the pool price.
    function test_lockLiquidity_window() public {
        ProjectBond b = _open(_params());
        _buy(b, alice, 100e6);
        vm.warp(block.timestamp + 11 days);
        b.close();
        address keeper = makeAddr("keeper");
        vm.startPrank(admin);
        f.grantRole(f.KEEPER_ROLE(), keeper);
        vm.stopPrank();
        uint160 sq = pm.sqrtP(); // the mock pool's sqrt price
        vm.startPrank(keeper);
        vm.expectRevert(ProjectBond.BadWindow.selector);
        b.lockLiquidity(0, sq, 0, 0, block.timestamp);
        vm.expectRevert(ProjectBond.BadWindow.selector);
        b.lockLiquidity(sq, uint160((uint256(sq) * 103) / 100), 0, 0, block.timestamp); // 3% wide
        vm.expectRevert(abi.encodeWithSelector(ProjectBond.OutsideWindow.selector, sq, sq + 1, sq + 2));
        b.lockLiquidity(sq + 1, sq + 2, 0, 0, block.timestamp);
        vm.stopPrank();
    }

    /// Review finding 5: anything the earning bond doesn't pull goes to the project, not stuck in the bond.
    function test_close_earnBondPullsLess_restGoesToProject() public {
        ProjectBond b = _open(_params());
        for (uint256 i; i < 3; ++i) {
            address u = address(uint160(0x7000 + i));
            usdc.mint(u, 1_000e6);
            _buy(b, u, 450e6);
        }
        earn.setPullBps(5_000);
        uint256 projUsdc = usdc.balanceOf(address(project));
        vm.prank(address(project));
        b.close();
        assertEq(earn.issued(), 131.625e6 / 2);
        assertEq(usdc.balanceOf(address(project)) - projUsdc, 131.625e6 - 131.625e6 / 2);
        assertEq(usdc.balanceOf(address(b)), b.lpQuote());
    }

    /// Review finding 2: a config change after signing kills the old signature.
    function test_open_configChangeKillsOldSignature() public {
        BondParams memory p = _params();
        uint256 dl = block.timestamp + 1 days;
        bytes memory sig = _sign(p, 500, dl);
        vm.prank(admin);
        f.setFees(300, 50);
        vm.prank(address(project));
        vm.expectRevert(ProjectBondFactory.BadSignature.selector);
        f.open(p, 500, dl, sig);
    }

    // ───────── the 8% market line ─────────

    /// The token runs up 10×: the bond sells at most 8% under the pool, not at its old curve.
    function test_market_runUp_priceFollowsPool() public {
        ProjectBond b = _open(_params());
        _setSpot(66_000e18); // $0.066, 10× the bond's start
        uint256 spot = b.spotPrice();
        assertApproxEqRel(b.currentPrice(), (spot * 92) / 100, 1e12);
        assertEq(b.curvePrice(), P0); // the curve itself hasn't moved
        (, uint256 out) = _buy(b, alice, 100e6);
        assertApproxEqRel(out, (100e6 * 1e36) / ((spot * 92) / 100), 0.002e18); // ~1,647 tokens, not ~15,151
        assertLt(b.lastPrice(), (P0 * 101) / 100, "a pumped pool can't lift the curve");
        // the pool falls back: the bond is back on its own curve, not stuck above market
        _setSpot(6000e18);
        assertApproxEqRel(b.currentPrice(), b.curvePrice(), 1e12);
        assertLt(b.currentPrice(), (P0 * 101) / 100);
    }

    /// The pool sits under the curve: the market line changes nothing.
    function test_market_belowCurve_noEffect() public {
        ProjectBond b = _open(_params());
        assertEq(b.currentPrice(), b.curvePrice());
        assertLt(b.marketMin(), b.curvePrice());
    }

    // ───────── the keeper's reference price ─────────

    /// The attack the second review found: SDM rallies, the attacker pushes the pool down inside their transaction.
    /// The keeper's reference price (posted earlier, from minutes of samples) still holds the line.
    function test_reference_holdsWhenPoolPushedDown() public {
        ProjectBond b = _open(_params());
        _setSpot(66_000e18); // a real rally
        REF = 66_000e18; // the keeper's median caught up
        (, uint256 honest) = _buy(b, alice, 100e6);
        assertLt(honest, 2_000e18); // ~1,640 SDM for $100 at 8% under $0.066, not ~15,000
        _setSpot(1000e18); // attacker crashes the pool inside their own transaction
        f.postPrice(address(sdm), REF);
        vm.startPrank(bob);
        usdc.approve(address(b), 100e6);
        vm.expectPartialRevert(ProjectBond.PoolUnderReference.selector);
        b.buy(100e6, 0, bob); // refused, not cheapened
        vm.stopPrank();
    }

    function test_reference_staleStopsBuys_thenFreshAgain() public {
        ProjectBond b = _open(_params());
        vm.warp(block.timestamp + 2 hours + 1);
        vm.startPrank(alice);
        usdc.approve(address(b), 100e6);
        vm.expectPartialRevert(ProjectBond.StalePrice.selector);
        b.buy(100e6, 0, alice);
        vm.stopPrank();
        _buy(b, alice, 100e6); // the helper posts a fresh price first
    }

    function test_reference_buysFromInsideAPoolSwapRefused() public {
        ProjectBond b = _open(_params());
        pm.setUnlocked(true);
        vm.startPrank(alice);
        usdc.approve(address(b), 100e6);
        vm.expectRevert(ProjectBond.InsidePoolSwap.selector);
        b.buy(100e6, 0, alice);
        vm.stopPrank();
    }

    function test_reference_onlyKeeperPosts() public {
        vm.prank(alice);
        vm.expectRevert();
        f.postPrice(address(sdm), 1e18);
    }

    /// When the market line sets the price, it still climbs with sales (the cumulative bump).
    function test_marketLine_climbsWithSales() public {
        ProjectBond b = _open(_params());
        _setSpot(66_000e18);
        REF = 66_000e18;
        uint256 before = b.currentPrice();
        for (uint256 i; i < 5; ++i) {
            address u = address(uint160(0x8800 + i));
            usdc.mint(u, 1_000e6);
            _buy(b, u, 400e6);
        }
        assertGt(b.currentPrice(), before, "price went up with sales");
    }
}

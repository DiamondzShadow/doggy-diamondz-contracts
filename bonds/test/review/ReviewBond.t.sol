// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {ProjectBondFactory} from "../../src/ProjectBondFactory.sol";
import {ProjectBond} from "../../src/ProjectBond.sol";
import {BondParams, BondConfig} from "../../src/BondTypes.sol";
import {MockToken, MockPoolManager, MockPosm, MockSafe, MockShadowBond} from "../Mocks.sol";

/// Passes earnPreflight, takes the USDC, issues nothing.
contract SinkEarnBond {
    address public ASSET;
    uint256 public constant minDeposit = 0;
    bool public constant paused = false;

    constructor(address a) {
        ASSET = a;
    }

    function isTerm(uint64) external pure returns (bool) {
        return true;
    }

    function issue(uint256 amount, uint64, address) external returns (uint256) {
        IERC20(ASSET).transferFrom(msg.sender, address(this), amount);
        return 0;
    }
}

/// Burns all gas it is given in issue().
contract GasEaterEarnBond {
    address public ASSET;
    uint256 public constant minDeposit = 0;
    bool public constant paused = false;

    constructor(address a) {
        ASSET = a;
    }

    function isTerm(uint64) external pure returns (bool) {
        return true;
    }

    function issue(uint256, uint64, address) external pure returns (uint256) {
        while (true) {}
        return 0;
    }
}

/// Tries to re-enter the bond from the release-NFT callback.
contract Reenterer is IERC721Receiver {
    ProjectBond public b;
    bytes public lastErr;
    uint8 public mode; // 1 buy, 2 claim, 3 close

    function arm(ProjectBond b_, uint8 m) external {
        b = b_;
        mode = m;
        IERC20(address(0)).totalSupply; // silence
    }

    function onERC721Received(address, address, uint256 id, bytes calldata) external returns (bytes4) {
        if (mode == 1) {
            try b.buy(5e6, 0, address(this)) {} catch (bytes memory e) { lastErr = e; }
        } else if (mode == 2) {
            try b.claim(id) {} catch (bytes memory e) { lastErr = e; }
        } else if (mode == 3) {
            try b.close() {} catch (bytes memory e) { lastErr = e; }
        }
        return this.onERC721Received.selector;
    }
}

contract ReviewBondTest is Test {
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
    uint256 constant P0 = 5800e18;

    function setUp() public {
        vm.warp(1_800_000_000);
        signer = vm.addr(signerPk);
        deployCodeTo("test/Mocks.sol:MockToken", abi.encode("USD Coin", "USDC", uint8(6)), address(0xffFf000000000000000000000000000000000000));
        usdc = MockToken(address(0xffFf000000000000000000000000000000000000));
        pm = new MockPoolManager();
        pm.setSqrtP(1); // tokens below sort first, so their pool price is ~0 and the market line stays out of the way
        project = new MockSafe(2);
        f = new ProjectBondFactory(
            admin, address(usdc), address(pm), address(new MockPosm()), makeAddr("permit2"), makeAddr("lockz"),
            signer, feeSafe, feeBuyback, 200, 50, 5e6
        );
        earn = new MockShadowBond(address(usdc), 100e6);
        vm.prank(admin);
        f.setEarnBond(address(earn));
        bytes32 kr = f.KEEPER_ROLE();
        vm.prank(admin);
        f.grantRole(kr, address(this));
        sdm = _token(18);
        usdc.mint(alice, 1_000_000e6);
        usdc.mint(bob, 1_000_000e6);
    }

    uint160 tokenSeq = 0x1000;

    function _token(uint8 d) internal returns (MockToken t) {
        address at = address(++tokenSeq);
        deployCodeTo("test/Mocks.sol:MockToken", abi.encode("Shadow Diamond", "SDM", d), at);
        t = MockToken(at);
        t.mint(address(project), 5_000_000_000 * 10 ** uint256(d));
        vm.prank(address(project));
        t.approve(address(f), type(uint256).max);
    }

    function _params(address token, uint8 d) internal view returns (BondParams memory p) {
        uint256 one = 10 ** uint256(d);
        p = BondParams({
            token: token,
            project: address(project),
            capacity: uint128(750_000 * one),
            poolSide: uint128(400_000 * one),
            walletCap: uint128(75_000 * one),
            startPrice: P0,
            floorPrice: 5500e18,
            decayBpsPerDay: 20,
            bumpBps: 500,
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

    function _sig(BondParams memory p, uint256 n, uint256 dl) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, f.openDigest(p, n, dl));
        return abi.encodePacked(r, s, v);
    }

    function _open(BondParams memory p) internal returns (ProjectBond b) {
        uint256 n = ++nonce;
        uint256 dl = block.timestamp + 1 days;
        bytes memory sig = _sig(p, n, dl);
        vm.prank(p.project);
        b = ProjectBond(f.open(p, n, dl, sig));
    }

    function _fresh(ProjectBond b) internal {
        f.postPrice(b.params().token, 1);
        // the pool 10% over the start price: buys run under market for the whole bond (5% climb, 8% market line)
        uint256 one = 10 ** uint256(MockToken(b.params().token).decimals());
        pm.setSqrtP(uint160(Math.sqrt(Math.mulDiv((P0 * 110) / 100, uint256(1) << 192, 1e18 * one))));
    }

    function _buy(ProjectBond b, address who, uint256 amt) internal returns (uint256 id, uint256 out) {
        _fresh(b);
        vm.startPrank(who);
        usdc.approve(address(b), amt);
        (id, out) = b.buy(amt, 0, who);
        vm.stopPrank();
    }

    // ───────── R1: the signature does not cover BondConfig ─────────

    /// The listing signer signs BondParams only. Between signing and open(), the chain Safe can switch the earning
    /// bond, the fee split (up to 5%), the fee recipients and minBuy; the same signature still opens the bond, which
    /// then freezes the new values. Here the earning share ends up in a contract that issues nothing.
    function test_R1_configChangedAfterSigning_oldSigRefused() public {
        BondParams memory p = _params(address(sdm), 18);
        uint256 dl = block.timestamp + 1 days;
        bytes memory sig = _sig(p, 77, dl);

        SinkEarnBond sink = new SinkEarnBond(address(usdc));
        vm.startPrank(admin);
        f.setEarnBond(address(sink));
        f.setFees(400, 100); // 5% instead of 2.5%
        vm.stopPrank();

        // fixed: the signature covers configHash(), so a config change after signing kills it
        vm.prank(address(project));
        vm.expectRevert(ProjectBondFactory.BadSignature.selector);
        f.open(p, 77, dl, sig);
        // a fresh signature over the new config opens, and the project can see what it gets
        sig = _sig(p, 78, dl);
        vm.prank(address(project));
        ProjectBond b = ProjectBond(f.open(p, 78, dl, sig));
        BondConfig memory c = b.config();
        assertEq(c.earnBond, address(sink));
        assertEq(c.feeSafeBps + c.feeBuybackBps, 500);

        for (uint256 i; i < 3; ++i) {
            address u = address(uint160(0x4000 + i));
            usdc.mint(u, 1_000e6);
            _buy(b, u, 400e6); // under the 75k wallet cap at the bond's price
        }
        uint256 e = b.earnQuote();
        vm.prank(address(project));
        b.close();
        assertEq(usdc.balanceOf(address(sink)), e, "earning share went to the swapped-in bond");
        assertGt(e, 0);
    }

    // ───────── R2: release NFT resale can be front-run by the seller's claim ─────────

    function test_R2_resale_sellerClaimsBeforeTransfer() public {
        ProjectBond b = _open(_params(address(sdm), 18));
        (uint256 id, uint256 out) = _buy(b, alice, 400e6);
        vm.warp(block.timestamp + 29 days);
        // a buyer agrees to pay for `remaining` as seen now
        (uint128 amount, uint128 claimed,) = b.releases(id);
        uint256 quotedRemaining = amount - claimed;
        assertEq(quotedRemaining, out);
        // seller claims right before the sale settles (same block), then the NFT moves
        vm.startPrank(alice);
        b.claim(id);
        b.transferFrom(alice, bob, id);
        vm.stopPrank();
        (amount, claimed,) = b.releases(id);
        uint256 got = amount - claimed;
        console2.log("buyer expected", quotedRemaining / 1e18, "got", got / 1e18);
        assertLt(got * 10, quotedRemaining, "buyer of the NFT gets under 10% of what was listed");
    }

    // ───────── checked: price math ─────────

    /// Splitting one buy into two (same block) gets slightly more tokens than one buy (the midpoint uses the
    /// pre-bump estimate out0), but the gain is second order: bounded well under 0.5% at the max bump.
    function testFuzz_splitVsSingle(uint256 amt, uint16 bump) public {
        BondParams memory p = _params(address(sdm), 18);
        p.bumpBps = uint16(bound(bump, 0, 5000));
        p.walletCap = p.capacity / 10;
        ProjectBond b1 = _open(p);
        vm.prank(address(project));
        b1.close(); // frees the token slot
        amt = bound(amt, 10e6, 490e6);

        ProjectBond bs = _open(p);
        (uint256 single,,) = bs.quote(amt);
        (, uint256 t1) = _buy(bs, alice, amt / 2);
        (, uint256 t2) = _buy(bs, bob, amt - amt / 2);
        uint256 split = t1 + t2;
        if (split > single) assertLe((split - single) * 10_000, single * 50, "split gain < 0.5%");
    }

    // ───────── checked: escrow over a full life, any decimals ─────────

    function _check(ProjectBond b, MockToken t, uint256 cap, uint256 pool) internal view {
        uint256 owed = uint256(b.sold()) - b.claimedTotal();
        uint256 unsold = b.closed() ? 0 : cap - b.sold();
        uint256 poolTok = b.poolShareDone() ? 0 : pool;
        assertGe(t.balanceOf(address(b)), owed + unsold + poolTok, "token escrow");
        assertGe(usdc.balanceOf(address(b)), b.lpQuote() + b.earnQuote(), "usdc escrow");
    }

    function testFuzz_escrowLifecycle(uint8 dec, uint256 seed) public {
        uint8 d = uint8(bound(dec, 0, 18));
        MockToken t = _token(d);
        BondParams memory p = _params(address(t), d);
        ProjectBond b = _open(p);
        uint256 n = bound(seed % 13, 1, 12);
        uint256[] memory ids = new uint256[](n);
        address[] memory who = new address[](n);
        for (uint256 i; i < n; ++i) {
            who[i] = address(uint160(0x9000 + i));
            uint256 amt = bound(uint256(keccak256(abi.encode(seed, i))), 5e6, 480e6);
            usdc.mint(who[i], amt);
            vm.warp(block.timestamp + (uint256(keccak256(abi.encode(seed, i, 1))) % 1 days));
            if (!b.isOpen()) break;
            _fresh(b);
            vm.startPrank(who[i]);
            usdc.approve(address(b), amt);
            try b.buy(amt, 0, who[i]) returns (uint256 id, uint256) {
                ids[i] = id;
            } catch {}
            vm.stopPrank();
            _check(b, t, p.capacity, p.poolSide);
            if (ids[i] != 0 && b.claimable(ids[i]) != 0) {
                vm.prank(who[i]);
                b.claim(ids[i]);
            }
            _check(b, t, p.capacity, p.poolSide);
        }
        vm.warp(block.timestamp + 11 days);
        b.close();
        _check(b, t, p.capacity, p.poolSide);
        vm.warp(block.timestamp + 30 days);
        if (!b.poolShareDone()) b.refundPoolShare();
        _check(b, t, p.capacity, p.poolSide);
        vm.warp(block.timestamp + 31 days);
        for (uint256 i; i < n; ++i) {
            if (ids[i] != 0 && b.claimable(ids[i]) != 0) {
                vm.prank(who[i]);
                b.claim(ids[i]);
            }
            if (ids[i] != 0 && b.refundOf(ids[i]) != 0) {
                vm.prank(who[i]);
                b.claimRefund(ids[i]);
            }
        }
        assertEq(t.balanceOf(address(b)), 0, "every token paid out");
        assertLe(usdc.balanceOf(address(b)), n, "every dollar paid out, up to rounding dust");
    }

    // ───────── checked: reentrancy from the release-NFT callback ─────────

    function test_reentryFromMintCallbackIsBlocked() public {
        ProjectBond b = _open(_params(address(sdm), 18));
        Reenterer r = new Reenterer();
        usdc.mint(address(r), 100e6);
        vm.prank(address(r));
        usdc.approve(address(b), type(uint256).max);
        bytes4 guardErr = bytes4(keccak256("ReentrancyGuardReentrantCall()"));
        for (uint8 m = 1; m <= 3; ++m) {
            _fresh(b);
            r.arm(b, m);
            vm.prank(address(r));
            b.buy(10e6, 0, address(r));
            assertEq(bytes4(r.lastErr()), guardErr);
        }
    }

    // ───────── checked: a gas-eating earning bond can't block close for good ─────────

    function test_gasEaterEarnBond_closeStillWorksWithEnoughGas() public {
        GasEaterEarnBond g = new GasEaterEarnBond(address(usdc));
        vm.prank(admin);
        f.setEarnBond(address(g));
        ProjectBond b = _open(_params(address(sdm), 18));
        _buy(b, alice, 400e6);
        vm.warp(block.timestamp + 11 days);
        uint256 e = b.earnQuote();
        uint256 before = usdc.balanceOf(address(project));
        b.close{gas: 8_000_000}();
        assertEq(usdc.balanceOf(address(project)) - before, e, "fell back to the project");
    }
}

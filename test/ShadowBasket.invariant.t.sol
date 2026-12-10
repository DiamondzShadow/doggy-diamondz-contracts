// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {MockERC20, MockFeed} from "./mocks/Mocks.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// Random mint / redeem / rebalance / auction / bid / price moves / time warps.
contract Handler is Test {
    ShadowBasket public basket;
    ChainlinkPriceOracle public oracle;
    MockERC20[3] public toks;
    MockFeed[3] public feeds;
    address public admin;
    address[] public actors;

    // ghosts
    bool public redeemFailed;
    bool public backingDropped;
    bool public bidBelowFloor;
    uint256 public bidsFilled;
    uint256 public auctionsOpened;
    mapping(address => uint256) public ghostIn;
    mapping(address => uint256) public ghostOut;

    constructor(ShadowBasket b, ChainlinkPriceOracle o, MockERC20[3] memory t, MockFeed[3] memory f, address a) {
        basket = b;
        oracle = o;
        toks = t;
        feeds = f;
        admin = a;
        for (uint256 i; i < 3; ++i) {
            address act = makeAddr(string(abi.encode("actor", i)));
            actors.push(act);
            for (uint256 j; j < 3; ++j) {
                t[j].mint(act, 1e40);
                vm.prank(act);
                t[j].approve(address(b), type(uint256).max);
            }
        }
    }

    function recordSeed(address token, uint256 amt) external {
        ghostIn[token] += amt;
    }

    function _ratios() internal view returns (uint256[] memory r) {
        address[] memory t = basket.tokens();
        r = new uint256[](t.length);
        uint256 s = basket.totalSupply();
        for (uint256 i; i < t.length; ++i) r[i] = Math.mulDiv(MockERC20(t[i]).balanceOf(address(basket)), 1e36, s);
    }

    function mint(uint256 actorSeed, uint256 shares) external {
        address act = actors[actorSeed % actors.length];
        shares = bound(shares, 1, 1_000_000e18); // sub-$100 mints revert (BelowMinimumEntry) and are caught
        basket.accrueFees();
        uint256[] memory before = _ratios();
        address[] memory t = basket.tokens();
        uint256[] memory max = new uint256[](t.length);
        uint256[] memory bal = new uint256[](t.length);
        for (uint256 i; i < t.length; ++i) {
            max[i] = type(uint256).max;
            bal[i] = MockERC20(t[i]).balanceOf(address(basket));
        }
        vm.prank(act);
        try basket.mint(shares, act, t, max) {
            for (uint256 i; i < t.length; ++i) ghostIn[t[i]] += MockERC20(t[i]).balanceOf(address(basket)) - bal[i];
            uint256[] memory afterR = _ratios();
            for (uint256 i; i < afterR.length; ++i) if (afterR[i] < before[i]) backingDropped = true;
        } catch {}
    }

    function redeem(uint256 actorSeed, uint256 frac) external {
        address act = actors[actorSeed % actors.length];
        uint256 bal = basket.balanceOf(act);
        if (bal == 0) return;
        uint256 shares = bound(frac, 1, bal);
        basket.accrueFees();
        uint256[] memory before = _ratios();
        address[] memory t = basket.tokens();
        uint256[] memory b0 = new uint256[](t.length);
        for (uint256 i; i < t.length; ++i) b0[i] = MockERC20(t[i]).balanceOf(address(basket));
        vm.prank(act);
        try basket.redeem(shares, act, new uint256[](0), 0) {
            for (uint256 i; i < t.length; ++i) ghostOut[t[i]] += b0[i] - MockERC20(t[i]).balanceOf(address(basket));
            if (basket.totalSupply() > 0) {
                uint256[] memory afterR = _ratios();
                for (uint256 i; i < afterR.length && i < before.length; ++i) {
                    if (afterR[i] < before[i]) backingDropped = true;
                }
            }
        } catch {
            redeemFailed = true;
        }
    }

    function movePrice(uint256 idx, uint256 bps) external {
        idx = idx % 3;
        bps = bound(bps, 8_000, 12_000);
        int256 p = feeds[idx].answer();
        feeds[idx].set(int256(Math.max(uint256(p) * bps / 10_000, 1)));
    }

    function warp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 6 hours));
        for (uint256 i; i < 3; ++i) feeds[i].set(feeds[i].answer()); // keep feeds fresh
    }

    function rebalance(uint256 w0, uint256 w1) public {
        w0 = bound(w0, 0, 10_000);
        w1 = bound(w1, 0, 10_000 - w0);
        address[] memory t = new address[](3);
        uint256[] memory w = new uint256[](3);
        for (uint256 i; i < 3; ++i) t[i] = address(toks[i]);
        w[0] = w0;
        w[1] = w1;
        w[2] = 10_000 - w0 - w1;
        vm.prank(admin);
        try basket.startRebalance(t, w, 1 days, 300, 5_000) {} catch {}
    }

    function open(uint256 s, uint256 b, uint256 frac, uint256 premium) public {
        address sell = address(toks[s % 3]);
        address buy = address(toks[b % 3]);
        if (!basket.isComponent(sell) || sell == buy) return;
        uint256 bal = MockERC20(sell).balanceOf(address(basket));
        uint256 amt = bound(frac, 1, Math.max(bal / 2, 1));
        try basket.fairPrice(sell, buy) returns (uint256 fair) {
            uint256 start = fair * (10_000 + bound(premium, 0, 500)) / 10_000;
            uint256 end = fair * 9_800 / 10_000;
            vm.prank(admin);
            try basket.openAuction(sell, buy, amt, start, end, 1 hours) {
                ++auctionsOpened;
            } catch {}
        } catch {}
    }

    function bid(uint256 actorSeed, uint256 frac, uint256 dt) external {
        // Compose: if nothing is live, set up a rebalance + auction from the same entropy so the
        // fill path is exercised in most runs instead of relying on a lucky call order.
        if (!basket.auctionLive()) {
            (uint64 nonce, uint64 deadline,,) = basket.rebalance();
            if (nonce == 0 || block.timestamp >= deadline) rebalance(frac, actorSeed);
            open(frac, frac >> 8, frac >> 16, dt);
        }
        if (!basket.auctionLive()) return;
        vm.warp(block.timestamp + bound(dt, 0, 50 minutes));
        if (!basket.auctionLive()) return;
        address act = actors[actorSeed % actors.length];
        (address sell, address buy, uint256 rem,,,,,) = basket.auction();
        uint256 amt = bound(frac, 1, rem);
        uint256 sellBal0 = MockERC20(sell).balanceOf(address(basket));
        uint256 buyBal0 = MockERC20(buy).balanceOf(address(basket));
        vm.prank(act);
        try basket.bid(amt, type(uint256).max) returns (uint256 paid) {
            ++bidsFilled;
            ghostOut[sell] += sellBal0 - MockERC20(sell).balanceOf(address(basket));
            ghostIn[buy] += MockERC20(buy).balanceOf(address(basket)) - buyBal0;
            uint256 vOut = oracle.valueOf(sell, amt);
            uint256 vIn = oracle.valueOf(buy, paid);
            // 3% max discount + 1 raw unit of rounding on each side
            if (vIn + oracle.valueOf(buy, 1) < vOut * 9_700 / 10_000) bidBelowFloor = true;
        } catch {}
    }
}

contract ShadowBasketInvariant is Test {
    Handler h;
    ShadowBasket basket;
    MockERC20[3] toks;

    function setUp() public {
        vm.warp(1_800_000_000);
        address admin = makeAddr("safe");
        MockFeed[3] memory feeds;
        toks[0] = new MockERC20("WETH", 18);
        toks[1] = new MockERC20("WBTC", 8);
        toks[2] = new MockERC20("USDC", 6);
        feeds[0] = new MockFeed(8, 3000e8);
        feeds[1] = new MockFeed(8, 100_000e8);
        feeds[2] = new MockFeed(8, 1e8);
        ChainlinkPriceOracle oracle = new ChainlinkPriceOracle(admin, address(0));
        vm.startPrank(admin);
        for (uint256 i; i < 3; ++i) oracle.setFeed(address(toks[i]), address(feeds[i]), 1 days);
        basket = new ShadowBasket("Shadow Majors", "sMAJ", admin, address(oracle), makeAddr("treasury"), 50, 200);
        basket.grantRole(basket.REBALANCE_MANAGER_ROLE(), admin);
        basket.grantRole(basket.AUCTION_LAUNCHER_ROLE(), admin);
        vm.stopPrank();

        h = new Handler(basket, oracle, toks, feeds, admin);

        address[] memory t = new address[](3);
        uint256[] memory a = new uint256[](3);
        a[0] = 1e18;
        a[1] = 3e6;
        a[2] = 3000e6;
        for (uint256 i; i < 3; ++i) {
            t[i] = address(toks[i]);
            toks[i].mint(admin, a[i]);
            vm.prank(admin);
            toks[i].approve(address(basket), a[i]);
            h.recordSeed(t[i], a[i]);
        }
        vm.prank(admin);
        basket.seed(t, a, 9000e18, admin);

        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](7);
        sel[0] = Handler.mint.selector;
        sel[1] = Handler.redeem.selector;
        sel[2] = Handler.movePrice.selector;
        sel[3] = Handler.warp.selector;
        sel[4] = Handler.rebalance.selector;
        sel[5] = Handler.open.selector;
        sel[6] = Handler.bid.selector;
        targetSelector(FuzzSelector({addr: address(h), selectors: sel}));
    }

    /// Coverage probe: logs per-run auction activity so a vacuous pass is visible
    /// One line per run (fills) in cache/auction-coverage.txt.
    function afterInvariant() public {
        vm.writeLine("cache/auction-coverage.txt", vm.toString(h.bidsFilled()));
    }

    /// INV-1: a holder can always redeem.
    function invariant_redeemNeverFails() public view {
        assertFalse(h.redeemFailed());
    }

    /// Mint/redeem rounding always favours the basket: per-share backing never drops.
    function invariant_backingNeverDiluted() public view {
        assertFalse(h.backingDropped());
    }

    /// Auctions never fill below oracle fair − maxDiscount.
    function invariant_bidsRespectOracleFloor() public view {
        assertFalse(h.bidBelowFloor());
    }

    /// INV-2: the only outflows are redeem + bid — balances reconcile exactly with tracked flows.
    function invariant_balancesReconcile() public view {
        for (uint256 i; i < 3; ++i) {
            address t = address(toks[i]);
            assertEq(toks[i].balanceOf(address(basket)), h.ghostIn(t) - h.ghostOut(t));
        }
    }
}

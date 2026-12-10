// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Base} from "./ShadowBasket.t.sol";
import {ShadowRebalanceReceiver} from "../src/cre/ShadowRebalanceReceiver.sol";

contract ShadowRebalanceReceiverTest is Base {
    ShadowRebalanceReceiver rx;
    address forwarder = makeAddr("forwarder");
    address author = makeAddr("workflowOwner");
    bytes32 constant WF_ID = keccak256("rebalance-agent");

    function setUp() public override {
        super.setUp();
        rx = new ShadowRebalanceReceiver(admin, forwarder, author);
        vm.startPrank(admin);
        basket.grantRole(basket.REBALANCE_MANAGER_ROLE(), address(rx));
        basket.grantRole(basket.AUCTION_LAUNCHER_ROLE(), address(rx));
        rx.setPolicy(address(basket), _policy());
        vm.stopPrank();
    }

    function _policy() internal pure returns (ShadowRebalanceReceiver.BasketPolicy memory) {
        return ShadowRebalanceReceiver.BasketPolicy({
            enabled: true,
            minWeightBps: 1000,
            maxWeightBps: 6000,
            maxDiscountBps: 200,
            maxAuctionBps: 2000,
            maxTtl: 3 days,
            maxAuctionDuration: 1 days,
            minRebalanceInterval: 1 days
        });
    }

    function _meta(bytes32 id, address owner) internal pure returns (bytes memory) {
        return abi.encodePacked(id, bytes10("rebalance"), owner, bytes2(0)); // 64 bytes, like KeystoneForwarder
    }

    /// 50/30/20 → 40/30/30: sell WETH for USDC.
    function _report(uint64 at, bool start, bool open) internal view returns (ShadowRebalanceReceiver.Report memory r) {
        r.requestedAt = at;
        r.basket = address(basket);
        r.doStart = start;
        r.tokens = new address[](3);
        r.tokens[0] = address(weth);
        r.tokens[1] = address(wbtc);
        r.tokens[2] = address(usdc);
        r.weightsBps = new uint256[](3);
        r.weightsBps[0] = 4000;
        r.weightsBps[1] = 3000;
        r.weightsBps[2] = 3000;
        r.ttl = 3 days;
        r.maxDiscountBps = 200;
        r.maxAuctionBps = 2000;
        r.doOpen = open;
        r.sell = address(weth);
        r.buy = address(usdc);
        r.sellAmount = uint256(990e18) / 3000; // ~$990 of WETH (under the $1000 excess cap)
        uint256 fair = basket.fairPrice(address(weth), address(usdc));
        r.startPrice = fair * 10_200 / 10_000;
        r.endPrice = fair * 9_850 / 10_000;
        r.duration = 1 hours;
    }

    function _send(ShadowRebalanceReceiver.Report memory r) internal {
        vm.prank(forwarder);
        rx.onReport(_meta(WF_ID, author), abi.encode(r));
    }

    function test_startAndOpen() public {
        _send(_report(uint64(block.timestamp), true, true));
        assertEq(basket.targetBps(address(weth)), 4000);
        assertEq(basket.targetBps(address(usdc)), 3000);
        assertTrue(basket.auctionLive());
        assertEq(rx.lastRequestedAt(address(basket)), block.timestamp);
    }

    function test_onlyForwarder() public {
        bytes memory rep = abi.encode(_report(uint64(block.timestamp), true, false));
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.UnauthorizedForwarder.selector, address(this)));
        rx.onReport(_meta(WF_ID, author), rep);
    }

    function test_wrongAuthor() public {
        address evil = makeAddr("evil");
        bytes memory rep = abi.encode(_report(uint64(block.timestamp), true, false));
        vm.prank(forwarder);
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.InvalidAuthor.selector, evil, author));
        rx.onReport(_meta(WF_ID, evil), rep);
    }

    function test_pinnedWorkflowId() public {
        vm.prank(admin);
        rx.setExpectedWorkflow(author, WF_ID);
        bytes32 other = keccak256("other");
        bytes memory rep = abi.encode(_report(uint64(block.timestamp), true, false));
        vm.prank(forwarder);
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.InvalidWorkflowId.selector, other, WF_ID));
        rx.onReport(_meta(other, author), rep);
        _send(_report(uint64(block.timestamp), true, false)); // the pinned id still works
    }

    function test_disabledBasket() public {
        ShadowRebalanceReceiver.BasketPolicy memory p = _policy();
        p.enabled = false;
        vm.prank(admin);
        rx.setPolicy(address(basket), p);
        ShadowRebalanceReceiver.Report memory r = _report(uint64(block.timestamp), true, false);
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.BasketDisabled.selector, address(basket)));
        _send(r);
    }

    function test_freshness() public {
        uint64 nowTs = uint64(block.timestamp);
        ShadowRebalanceReceiver.Report memory future = _report(nowTs + 1, true, false);
        ShadowRebalanceReceiver.Report memory stale = _report(nowTs - 2 hours, true, false);
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.FutureReport.selector, nowTs + 1, block.timestamp));
        _send(future);
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.StaleReport.selector, nowTs - 2 hours, block.timestamp));
        _send(stale);
    }

    function test_replay() public {
        ShadowRebalanceReceiver.Report memory r = _report(uint64(block.timestamp), true, false);
        _send(r);
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.ReplayedReport.selector, r.requestedAt, r.requestedAt));
        _send(r);
    }

    function test_minInterval() public {
        // explicit times: via_ir can reuse a cached block.timestamp across vm.warp
        uint64 t0 = uint64(block.timestamp);
        _send(_report(t0, true, false));
        vm.warp(t0 + 1 hours);
        ShadowRebalanceReceiver.Report memory early = _report(t0 + 1 hours, true, false);
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.TooSoon.selector, t0, uint64(1 days)));
        _send(early);
        uint64 t2 = t0 + 1 hours + 1 days;
        vm.warp(t2);
        _freshFeeds(t2);
        _send(_report(t2, true, false));
        assertEq(rx.lastRebalanceAt(address(basket)), t2);
    }

    function _freshFeeds(uint256 t) internal {
        fUsdc.setUpdatedAt(t);
        fWeth.setUpdatedAt(t);
        fWbtc.setUpdatedAt(t);
    }

    function test_openOnlyAfterStart() public {
        _send(_report(uint64(block.timestamp), true, false));
        vm.warp(block.timestamp + 1 minutes);
        _send(_report(uint64(block.timestamp), false, true)); // auction-only report, no interval needed
        assertTrue(basket.auctionLive());
    }

    function test_weightBounds() public {
        ShadowRebalanceReceiver.Report memory r = _report(uint64(block.timestamp), true, false);
        r.weightsBps[0] = 7000;
        r.weightsBps[1] = 2000;
        r.weightsBps[2] = 1000;
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.WeightOutOfBounds.selector, address(weth), 7000));
        _send(r);
    }

    function test_weightsSum() public {
        ShadowRebalanceReceiver.Report memory r = _report(uint64(block.timestamp), true, false);
        r.weightsBps[2] = 2900;
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.BadWeightsSum.selector, 9900));
        _send(r);
    }

    function test_unknownTokenNeedsAllowlist() public {
        ShadowRebalanceReceiver.Report memory r = _report(uint64(block.timestamp), true, false);
        r.tokens[2] = address(yUsdc); // priced by the oracle but not a component
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.TokenNotAllowed.selector, address(yUsdc)));
        _send(r);
        vm.prank(admin);
        rx.setTokenAllowed(address(basket), address(yUsdc), true);
        r.requestedAt += 1;
        vm.warp(block.timestamp + 1);
        _send(r);
        assertEq(basket.targetBps(address(yUsdc)), 3000);
    }

    function test_capsFromPolicyNotReport() public {
        ShadowRebalanceReceiver.Report memory r = _report(uint64(block.timestamp), true, false);
        r.maxDiscountBps = 500;
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.CapExceeded.selector, "discount"));
        _send(r);
        r.maxDiscountBps = 200;
        r.ttl = 10 days;
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.CapExceeded.selector, "ttl"));
        _send(r);
        r.ttl = 3 days;
        r.maxAuctionBps = 5000;
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.CapExceeded.selector, "auctionSize"));
        _send(r);
        r.maxAuctionBps = 2000;
        r.doOpen = true;
        r.duration = 2 days;
        vm.expectRevert(abi.encodeWithSelector(ShadowRebalanceReceiver.CapExceeded.selector, "duration"));
        _send(r);
    }

    function test_basketFloorStillApplies() public {
        ShadowRebalanceReceiver.Report memory r = _report(uint64(block.timestamp), true, true);
        r.endPrice = r.endPrice * 90 / 100; // ~11% under fair — below the basket's 2% floor
        vm.expectRevert(); // ShadowBasket.PriceBelowFloor
        _send(r);
    }

    function test_onlyAdminConfigures() public {
        vm.expectRevert();
        rx.setPolicy(address(basket), _policy());
        vm.expectRevert();
        rx.setForwarder(address(1));
    }

    function test_supportsReceiverInterface() public view {
        assertTrue(rx.supportsInterface(0x805f2132)); // IReceiver.onReport selector-derived interface id
    }

    /// The CRE workflow (TypeScript, viem) encodes the report; this decodes the exact bytes it wrote.
    /// Regenerate with `bun test` in cre/rebalance/rebalance-agent.
    function test_decodesWorkflowEncoding() public view {
        bytes memory raw = vm.parseBytes(vm.readFile("test/fixtures/cre_report.hex"));
        ShadowRebalanceReceiver.Report memory r = abi.decode(raw, (ShadowRebalanceReceiver.Report));
        assertEq(r.requestedAt, 1_800_000_000);
        assertEq(r.basket, address(0xb1));
        assertTrue(r.doStart);
        assertEq(r.tokens.length, 2);
        assertEq(r.tokens[1], address(0xa2));
        assertEq(r.weightsBps[0], 6000);
        assertEq(r.weightsBps[1], 4000);
        assertEq(r.ttl, 259200);
        assertEq(r.maxDiscountBps, 200);
        assertEq(r.maxAuctionBps, 2000);
        assertTrue(r.doOpen);
        assertEq(r.sell, address(0xa1));
        assertEq(r.buy, address(0xa2));
        assertEq(r.sellAmount, 123456789);
        assertEq(r.startPrice, 1e27);
        assertEq(r.endPrice, 98e25);
        assertEq(r.duration, 3600);
    }
}

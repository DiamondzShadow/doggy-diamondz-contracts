// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Base} from "./ShadowBasket.t.sol";
import {ShadowRatchetMarks} from "../src/cre/ShadowRatchetMarks.sol";

contract ShadowRatchetMarksTest is Base {
    ShadowRatchetMarks marks;
    address forwarder = makeAddr("forwarder");
    address author = makeAddr("workflowOwner");
    bytes32 constant WF_ID = keccak256("rebalance-agent");
    uint64 t0;

    function setUp() public override {
        super.setUp();
        address[] memory b = new address[](1);
        b[0] = address(basket);
        marks = new ShadowRatchetMarks(admin, forwarder, author, b);
        t0 = uint64(block.timestamp);
    }

    function _meta(bytes32 id, address owner) internal pure returns (bytes memory) {
        return abi.encodePacked(id, bytes10("rebalance"), owner, bytes2(0)); // 64 bytes, like KeystoneForwarder
    }

    function _send(uint64 at, bool up) internal {
        vm.prank(forwarder);
        marks.onReport(_meta(WF_ID, author), abi.encode(ShadowRatchetMarks.Report(at, address(basket), up)));
    }

    /// A later run: move the clock to the report's time, then deliver it.
    function _later(uint64 at, bool up) internal {
        vm.warp(at);
        _send(at, up);
    }

    function _mark() internal view returns (uint256 m, bool up) {
        (uint192 a,, bool c) = marks.markOf(address(basket));
        return (a, c);
    }

    /// Move every risky price by `pct` percent (100 = unchanged) and keep the feeds fresh.
    function _prices(uint256 pct) internal {
        fWeth.set(int256(3000e8 * pct / 100));
        fWbtc.set(int256(100_000e8 * pct / 100));
        fUsdc.set(1e8);
    }

    function test_firstReportStartsTheMarkAtTheSharePriceOnChain() public {
        uint256 px = marks.sharePrice(address(basket));
        assertGt(px, 0);
        _send(t0, false);
        (uint256 m, bool up) = _mark();
        assertEq(m, px);
        assertFalse(up);
    }

    function test_markOnlyClimbsWhileTheTrendIsUnchanged() public {
        _send(t0, false);
        (uint256 start,) = _mark();

        _prices(80); // the basket falls: nothing to record, the mark stays
        vm.expectRevert(ShadowRatchetMarks.NothingToRecord.selector);
        _later(t0 + 1, false);
        (uint256 m,) = _mark();
        assertEq(m, start);

        _prices(120); // a new high: the mark follows it up
        _later(t0 + 2, false);
        (m,) = _mark();
        assertGt(m, start);
        assertEq(m, marks.sharePrice(address(basket)));
    }

    function test_rearmResetsTheMarkDownToTodaysPrice() public {
        _send(t0, false);
        (uint256 high,) = _mark();
        _prices(70);
        _later(t0 + 1, true); // the trend came back: re-arm at today's lower price
        (uint256 m, bool up) = _mark();
        assertLt(m, high);
        assertEq(m, marks.sharePrice(address(basket)));
        assertTrue(up);

        // while the trend stays up a lower price does not move the mark again
        _prices(60);
        vm.expectRevert(ShadowRatchetMarks.NothingToRecord.selector);
        _later(t0 + 2, true);

        // trend turns down: the flag is recorded, the mark is kept (no re-arm on the way down)
        _later(t0 + 3, false);
        (uint256 m2, bool up2) = _mark();
        assertEq(m2, m);
        assertFalse(up2);
    }

    function test_theVeryFirstReportIsNotARearm() public view {
        (,, bool rearmed, bool changes) = marks.preview(address(basket), true);
        assertFalse(rearmed);
        assertTrue(changes);
    }

    function test_onlyTheForwarderAndTheExpectedWorkflow() public {
        bytes memory rep = abi.encode(ShadowRatchetMarks.Report(t0, address(basket), false));
        vm.expectRevert(abi.encodeWithSelector(ShadowRatchetMarks.UnauthorizedForwarder.selector, address(this)));
        marks.onReport(_meta(WF_ID, author), rep);

        vm.prank(forwarder);
        vm.expectRevert(abi.encodeWithSelector(ShadowRatchetMarks.InvalidAuthor.selector, alice, author));
        marks.onReport(_meta(WF_ID, alice), rep);

        vm.prank(admin);
        marks.setExpectedWorkflow(author, WF_ID);
        vm.prank(forwarder);
        vm.expectRevert(abi.encodeWithSelector(ShadowRatchetMarks.InvalidWorkflowId.selector, bytes32(uint256(1)), WF_ID));
        marks.onReport(_meta(bytes32(uint256(1)), author), rep);

        _send(t0, false); // the pinned workflow is accepted
    }

    function test_rejectsStaleFutureReplayedAndDisabled() public {
        vm.warp(t0 + 2 hours);
        _prices(100);
        vm.expectRevert(abi.encodeWithSelector(ShadowRatchetMarks.StaleReport.selector, t0, block.timestamp));
        _send(t0, false);
        vm.expectRevert(abi.encodeWithSelector(ShadowRatchetMarks.FutureReport.selector, uint64(block.timestamp + 1), block.timestamp));
        _send(uint64(block.timestamp + 1), false);

        uint64 nowTs = uint64(block.timestamp);
        _send(nowTs, false);
        _prices(130);
        vm.expectRevert(abi.encodeWithSelector(ShadowRatchetMarks.ReplayedReport.selector, nowTs, nowTs));
        _send(nowTs, false);

        vm.prank(admin);
        marks.setEnabled(address(basket), false);
        vm.expectRevert(abi.encodeWithSelector(ShadowRatchetMarks.BasketDisabled.selector, address(basket)));
        _send(nowTs + 1, false);
    }

    function test_onlyTheSafeAdministers() public {
        vm.startPrank(alice);
        vm.expectRevert();
        marks.setEnabled(address(basket), false);
        vm.expectRevert();
        marks.resetMark(address(basket));
        vm.expectRevert();
        marks.setExpectedWorkflow(alice, bytes32(0));
        vm.stopPrank();

        _send(t0, false);
        vm.prank(admin);
        marks.resetMark(address(basket));
        (uint256 m,) = _mark();
        assertEq(m, 0);
    }
}

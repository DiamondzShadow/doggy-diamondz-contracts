// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPriceOracle} from "../interfaces/IPriceOracle.sol";
import {IReceiver} from "./ShadowRebalanceReceiver.sol";

interface IShadowBasketView {
    function tokens() external view returns (address[] memory);
    function oracle() external view returns (address);
    function totalSupply() external view returns (uint256);
}

/// @title ShadowRatchetMarks
/// @notice The memory of the re-armed ratchet (agent/src/ratchet.ts), kept on-chain so the rule can run as a
///         Chainlink CRE workflow. A workflow remembers nothing between runs, and the ratchet needs two things
///         from the last run: the basket's best share price since the last re-arm (the "mark") and whether
///         the basket's mix was above its long average (the trend).
///
///         The workflow reads `markOf` each run and sends a report here only when one of them changes.
///         The report carries the trend alone. The share price is NOT taken from the report: this contract
///         reads it from the basket and the oracle itself, so a report cannot invent a price.
///           - trend unchanged or down: mark = max(mark, share price now)
///           - trend just came back up (re-arm): mark = share price now
///         What a wrong trend can do: a re-arm sets the mark to the share price of that moment, so the
///         exposure goes back to MULT x (1 - FLOOR) (60% with floor 0.8 and mult 3), never above it. A trend
///         source that keeps flipping down then up would re-arm on every flip, the mark would follow the
///         price down, and the floor would never reduce exposure: the protection would be switched off,
///         leaving the basket at its normal 60%. That is why the trend comes from DON consensus over
///         finished daily candles and why the workflow id is pinned here.
///
///         This contract holds no funds and no role on any basket. It only records.
contract ShadowRatchetMarks is IReceiver, AccessControl {
    struct Mark {
        uint192 mark; // best share price since the last re-arm, USD 1e18 per share
        uint64 updatedAt;
        bool up; // was the mix above its average at the last report
    }

    /// Exact ABI the workflow encodes (keep in sync with cre/rebalance/rebalance-agent/report.ts MARK_ABI).
    struct Report {
        uint64 requestedAt; // DON time (seconds)
        address basket;
        bool up;
    }

    address public forwarder;
    address public expectedAuthor; // workflow owner; required
    bytes32 public expectedWorkflowId; // 0 = not pinned (set it once the workflow is deployed)
    uint64 public maxReportAge = 1 hours;

    mapping(address basket => bool) public enabled;
    mapping(address basket => Mark) public markOf;
    mapping(address basket => uint64) public lastRequestedAt;

    event ForwarderSet(address forwarder);
    event ExpectedWorkflowSet(address author, bytes32 workflowId);
    event MaxReportAgeSet(uint64 maxAge);
    event BasketEnabled(address indexed basket, bool enabled);
    event MarkSet(address indexed basket, uint256 mark, uint256 sharePrice, bool up, bool rearmed, uint64 requestedAt);

    error UnauthorizedForwarder(address caller);
    error InvalidAuthor(address received, address expected);
    error InvalidWorkflowId(bytes32 received, bytes32 expected);
    error ZeroAddress();
    error BasketDisabled(address basket);
    error StaleReport(uint64 requestedAt, uint256 nowTs);
    error FutureReport(uint64 requestedAt, uint256 nowTs);
    error ReplayedReport(uint64 requestedAt, uint64 last);
    error NothingToRecord();
    error NoShares(address basket);
    error BadAge();

    constructor(address admin, address forwarder_, address expectedAuthor_, address[] memory baskets) {
        if (admin == address(0) || forwarder_ == address(0) || expectedAuthor_ == address(0)) revert ZeroAddress();
        forwarder = forwarder_;
        expectedAuthor = expectedAuthor_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        emit ForwarderSet(forwarder_);
        emit ExpectedWorkflowSet(expectedAuthor_, bytes32(0));
        for (uint256 i; i < baskets.length; ++i) {
            if (baskets[i] == address(0)) revert ZeroAddress();
            enabled[baskets[i]] = true;
            emit BasketEnabled(baskets[i], true);
        }
    }

    // ═════════════════ views ═════════════════

    /// @notice USD value of one share, 1e18. Same arithmetic as the keepers: the oracle's value of every
    ///         component the basket holds, over the shares in issue.
    function sharePrice(address basket) public view returns (uint256) {
        IShadowBasketView b = IShadowBasketView(basket);
        uint256 supply = b.totalSupply();
        if (supply == 0) revert NoShares(basket);
        IPriceOracle o = IPriceOracle(b.oracle());
        address[] memory toks = b.tokens();
        uint256 nav;
        for (uint256 i; i < toks.length; ++i) {
            nav += o.valueOf(toks[i], IERC20(toks[i]).balanceOf(basket));
        }
        return nav * 1e18 / supply;
    }

    /// @notice What a report with this trend would store, and whether it would change anything.
    function preview(address basket, bool up) public view returns (uint256 mark, uint256 price, bool rearmed, bool changes) {
        Mark memory m = markOf[basket];
        price = sharePrice(basket);
        rearmed = m.mark != 0 && up && !m.up;
        mark = (m.mark == 0 || rearmed || price > m.mark) ? price : m.mark;
        changes = mark != m.mark || up != m.up;
    }

    // ═════════════════ CRE entry ═════════════════

    function onReport(bytes calldata metadata, bytes calldata report) external override {
        if (msg.sender != forwarder) revert UnauthorizedForwarder(msg.sender);
        (bytes32 workflowId, address owner) = _decodeMetadata(metadata);
        if (owner != expectedAuthor) revert InvalidAuthor(owner, expectedAuthor);
        if (expectedWorkflowId != bytes32(0) && workflowId != expectedWorkflowId) {
            revert InvalidWorkflowId(workflowId, expectedWorkflowId);
        }

        Report memory r = abi.decode(report, (Report));
        if (!enabled[r.basket]) revert BasketDisabled(r.basket);
        if (r.requestedAt > block.timestamp) revert FutureReport(r.requestedAt, block.timestamp);
        if (block.timestamp - r.requestedAt > maxReportAge) revert StaleReport(r.requestedAt, block.timestamp);
        if (r.requestedAt <= lastRequestedAt[r.basket]) revert ReplayedReport(r.requestedAt, lastRequestedAt[r.basket]);

        (uint256 mark, uint256 price, bool rearmed, bool changes) = preview(r.basket, r.up);
        if (!changes) revert NothingToRecord();
        lastRequestedAt[r.basket] = r.requestedAt;
        markOf[r.basket] = Mark({mark: uint192(mark), updatedAt: uint64(block.timestamp), up: r.up});
        emit MarkSet(r.basket, mark, price, r.up, rearmed, r.requestedAt);
    }

    /// Same layout as Chainlink's ReceiverTemplate: abi.encodePacked(bytes32 id, bytes10 name, address owner)
    function _decodeMetadata(bytes memory metadata) internal pure returns (bytes32 workflowId, address owner) {
        assembly {
            workflowId := mload(add(metadata, 32))
            owner := shr(mul(12, 8), mload(add(metadata, 74)))
        }
    }

    // ═════════════════ admin (the Safe) ═════════════════

    function setForwarder(address f) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (f == address(0)) revert ZeroAddress();
        forwarder = f;
        emit ForwarderSet(f);
    }

    function setExpectedWorkflow(address author, bytes32 workflowId) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (author == address(0)) revert ZeroAddress();
        expectedAuthor = author;
        expectedWorkflowId = workflowId;
        emit ExpectedWorkflowSet(author, workflowId);
    }

    function setMaxReportAge(uint64 a) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (a == 0 || a > 1 days) revert BadAge();
        maxReportAge = a;
        emit MaxReportAgeSet(a);
    }

    function setEnabled(address basket, bool on) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (basket == address(0)) revert ZeroAddress();
        enabled[basket] = on;
        emit BasketEnabled(basket, on);
    }

    /// @notice Clear a basket's mark so the next report starts it again at the share price of that moment.
    function resetMark(address basket) external onlyRole(DEFAULT_ADMIN_ROLE) {
        delete markOf[basket];
        emit MarkSet(basket, 0, 0, false, false, 0);
    }

    function supportsInterface(bytes4 id) public view override(AccessControl, IERC165) returns (bool) {
        return id == type(IReceiver).interfaceId || super.supportsInterface(id);
    }
}

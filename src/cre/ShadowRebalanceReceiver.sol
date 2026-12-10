// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

/// Chainlink CRE receiver interface (KeystoneForwarder calls `onReport`).
interface IReceiver is IERC165 {
    function onReport(bytes calldata metadata, bytes calldata report) external;
}

interface IShadowBasketRebalance {
    function startRebalance(address[] calldata toks, uint256[] calldata weightsBps, uint64 ttl, uint16 maxDiscountBps, uint16 maxAuctionBps)
        external;
    function openAuction(address sell, address buy, uint256 sellAmount, uint256 startPrice, uint256 endPrice, uint64 duration)
        external
        returns (uint256);
    function isComponent(address token) external view returns (bool);
}

/// @title ShadowRebalanceReceiver
/// @notice The rebalance agent, run as a Chainlink CRE workflow. Every DON node asks the model for target
///         weights; the workflow takes the median per weight, checks it against policy, and the DON signs one
///         report. The KeystoneForwarder delivers it here. This contract holds the basket's
///         REBALANCE_MANAGER_ROLE + AUCTION_LAUNCHER_ROLE (instead of an agent key) and holds no funds.
///
///         Nothing in the report is trusted as a limit. Every bound below is set by the Safe:
///           - only the configured forwarder, and only the expected workflow owner (+ id once deployed);
///           - per basket: enabled, token allowlist (or existing component), weight bounds, discount / auction /
///             TTL / duration caps, a minimum interval between rebalances;
///           - reports must be fresh, not from the future, and strictly newer than the last one per basket.
///         The basket then applies its own limits (weights = 100%, oracle-floored auctions, size caps,
///         redeem always open).
contract ShadowRebalanceReceiver is IReceiver, AccessControl {
    bytes32 public constant CONFIG_ROLE = keccak256("CONFIG_ROLE");
    uint256 public constant BPS = 10_000;

    struct BasketPolicy {
        bool enabled;
        uint16 minWeightBps; // every listed token's weight must be in [min, max]
        uint16 maxWeightBps;
        uint16 maxDiscountBps; // caps the report's per-rebalance discount
        uint16 maxAuctionBps; // caps the report's per-auction size (% of NAV)
        uint64 maxTtl; // caps rebalance TTL (seconds)
        uint64 maxAuctionDuration; // caps auction duration (seconds)
        uint64 minRebalanceInterval; // seconds between two startRebalance calls
    }

    /// Exact ABI the workflow encodes (keep in sync with cre/rebalance-agent/main.ts REPORT_ABI).
    struct Report {
        uint64 requestedAt; // DON time (seconds)
        address basket;
        bool doStart;
        address[] tokens;
        uint256[] weightsBps;
        uint64 ttl;
        uint16 maxDiscountBps;
        uint16 maxAuctionBps;
        bool doOpen;
        address sell;
        address buy;
        uint256 sellAmount;
        uint256 startPrice;
        uint256 endPrice;
        uint64 duration;
    }

    address public forwarder;
    address public expectedAuthor; // workflow owner; required
    bytes32 public expectedWorkflowId; // 0 = not pinned (set it once the workflow is deployed)
    uint64 public maxReportAge = 1 hours;

    mapping(address basket => BasketPolicy) public policyOf;
    mapping(address basket => mapping(address token => bool)) public tokenAllowed;
    mapping(address basket => uint64) public lastRequestedAt;
    mapping(address basket => uint64) public lastRebalanceAt;

    event ForwarderSet(address forwarder);
    event ExpectedWorkflowSet(address author, bytes32 workflowId);
    event MaxReportAgeSet(uint64 maxAge);
    event PolicySet(address indexed basket, BasketPolicy policy);
    event TokenAllowed(address indexed basket, address indexed token, bool allowed);
    event RebalanceSubmitted(address indexed basket, uint64 requestedAt, bytes32 workflowId);
    event AuctionSubmitted(address indexed basket, uint256 auctionId, uint64 requestedAt);

    error UnauthorizedForwarder(address caller);
    error InvalidAuthor(address received, address expected);
    error InvalidWorkflowId(bytes32 received, bytes32 expected);
    error ZeroAddress();
    error BasketDisabled(address basket);
    error StaleReport(uint64 requestedAt, uint256 nowTs);
    error FutureReport(uint64 requestedAt, uint256 nowTs);
    error ReplayedReport(uint64 requestedAt, uint64 last);
    error TooSoon(uint64 last, uint64 minInterval);
    error TokenNotAllowed(address token);
    error WeightOutOfBounds(address token, uint256 weightBps);
    error BadWeightsSum(uint256 sum);
    error LengthMismatch();
    error CapExceeded(string what);
    error NothingToDo();
    error BadPolicy();

    constructor(address admin, address forwarder_, address expectedAuthor_) {
        if (admin == address(0) || forwarder_ == address(0) || expectedAuthor_ == address(0)) revert ZeroAddress();
        forwarder = forwarder_;
        expectedAuthor = expectedAuthor_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(CONFIG_ROLE, admin);
        emit ForwarderSet(forwarder_);
        emit ExpectedWorkflowSet(expectedAuthor_, bytes32(0));
    }

    // ═════════════════ CRE entry ═════════════════

    function onReport(bytes calldata metadata, bytes calldata report) external override {
        if (msg.sender != forwarder) revert UnauthorizedForwarder(msg.sender);
        (bytes32 workflowId,, address owner) = _decodeMetadata(metadata);
        if (owner != expectedAuthor) revert InvalidAuthor(owner, expectedAuthor);
        if (expectedWorkflowId != bytes32(0) && workflowId != expectedWorkflowId) {
            revert InvalidWorkflowId(workflowId, expectedWorkflowId);
        }

        Report memory r = abi.decode(report, (Report));
        BasketPolicy memory p = policyOf[r.basket];
        if (!p.enabled) revert BasketDisabled(r.basket);
        if (r.requestedAt > block.timestamp) revert FutureReport(r.requestedAt, block.timestamp);
        if (block.timestamp - r.requestedAt > maxReportAge) revert StaleReport(r.requestedAt, block.timestamp);
        if (r.requestedAt <= lastRequestedAt[r.basket]) revert ReplayedReport(r.requestedAt, lastRequestedAt[r.basket]);
        if (!r.doStart && !r.doOpen) revert NothingToDo();
        lastRequestedAt[r.basket] = r.requestedAt;

        IShadowBasketRebalance basket = IShadowBasketRebalance(r.basket);
        if (r.doStart) {
            _checkStart(basket, r, p);
            lastRebalanceAt[r.basket] = uint64(block.timestamp);
            basket.startRebalance(r.tokens, r.weightsBps, r.ttl, r.maxDiscountBps, r.maxAuctionBps);
            emit RebalanceSubmitted(r.basket, r.requestedAt, workflowId);
        }
        if (r.doOpen) {
            if (r.duration > p.maxAuctionDuration) revert CapExceeded("duration");
            uint256 id = basket.openAuction(r.sell, r.buy, r.sellAmount, r.startPrice, r.endPrice, r.duration);
            emit AuctionSubmitted(r.basket, id, r.requestedAt);
        }
    }

    function _checkStart(IShadowBasketRebalance basket, Report memory r, BasketPolicy memory p) internal view {
        uint64 last = lastRebalanceAt[r.basket];
        if (last != 0 && block.timestamp < uint256(last) + p.minRebalanceInterval) revert TooSoon(last, p.minRebalanceInterval);
        if (r.tokens.length != r.weightsBps.length) revert LengthMismatch();
        if (r.ttl > p.maxTtl) revert CapExceeded("ttl");
        if (r.maxDiscountBps > p.maxDiscountBps) revert CapExceeded("discount");
        if (r.maxAuctionBps > p.maxAuctionBps) revert CapExceeded("auctionSize");
        uint256 sum;
        for (uint256 i; i < r.tokens.length; ++i) {
            address t = r.tokens[i];
            if (!tokenAllowed[r.basket][t] && !basket.isComponent(t)) revert TokenNotAllowed(t);
            uint256 w = r.weightsBps[i];
            if (w < p.minWeightBps || w > p.maxWeightBps) revert WeightOutOfBounds(t, w);
            sum += w;
        }
        if (sum != BPS) revert BadWeightsSum(sum);
    }

    /// Same layout as Chainlink's ReceiverTemplate: abi.encodePacked(bytes32 id, bytes10 name, address owner)
    /// (KeystoneForwarder passes 64 bytes: those 62 + a 2-byte reportId).
    function _decodeMetadata(bytes memory metadata) internal pure returns (bytes32 workflowId, bytes10 workflowName, address owner) {
        assembly {
            workflowId := mload(add(metadata, 32))
            workflowName := mload(add(metadata, 64))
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
        if (a == 0 || a > 1 days) revert BadPolicy();
        maxReportAge = a;
        emit MaxReportAgeSet(a);
    }

    function setPolicy(address basket, BasketPolicy calldata p) external onlyRole(CONFIG_ROLE) {
        if (basket == address(0)) revert ZeroAddress();
        if (p.minWeightBps > p.maxWeightBps || p.maxWeightBps > BPS || p.maxDiscountBps == 0 || p.maxAuctionBps == 0) {
            revert BadPolicy();
        }
        policyOf[basket] = p;
        emit PolicySet(basket, p);
    }

    function setTokenAllowed(address basket, address token, bool allowed) external onlyRole(CONFIG_ROLE) {
        tokenAllowed[basket][token] = allowed;
        emit TokenAllowed(basket, token, allowed);
    }

    function supportsInterface(bytes4 id) public view override(AccessControl, IERC165) returns (bool) {
        return id == type(IReceiver).interfaceId || super.supportsInterface(id);
    }
}

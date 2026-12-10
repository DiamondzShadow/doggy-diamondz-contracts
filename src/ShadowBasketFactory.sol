// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ShadowBasket} from "./ShadowBasket.sol";
import {ShadowBasketDeployer} from "./ShadowBasketDeployer.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title ShadowBasketFactory
/// @notice Anyone can create and seed a ShadowBasket with their own components and weights, on any
///         chain where the V16 oracle + fee sink are already deployed.
///
/// The hard part is that `ShadowBasket.seed` is admin-only, so a permissionless creator cannot seed a
/// basket they do not control — and giving a stranger `DEFAULT_ADMIN_ROLE` would let them point the
/// basket at a fake oracle and drain it. This factory resolves that WITHOUT changing ShadowBasket:
/// it deploys with ITSELF as admin, pulls the creator's components, seeds, grants admin + pauser to
/// the protocol Safe, and renounces — all inside one transaction. At no point does the creator, or
/// the factory after that transaction, hold admin.
///
/// What the creator does get is their chosen `agent` on `REBALANCE_MANAGER_ROLE` +
/// `AUCTION_LAUNCHER_ROLE` — exactly the surface our own keepers run with. The agent can propose
/// weights and open Chainlink-floored auctions; it can never change the oracle, the fees or the
/// fee recipient, and redemption is always open.
///
/// Fees are not negotiable: `FEE_RECIPIENT` is immutable and set to this chain's fee sink (the
/// Arbitrum SdmSeederV4, or that chain's forwarder), so every user-created basket feeds $SDM on the
/// same 2% mint / 2%-a-year terms as our own baskets.
contract ShadowBasketFactory is AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint256 public constant MAX_TOKENS = 20;
    /// @notice Declared weights must match what was actually deposited to within this much, per token.
    uint256 public constant WEIGHT_TOLERANCE_BPS = 200;

    /// @notice Protocol Safe that ends up admin + pauser of every basket this factory creates.
    address public immutable SAFE;
    /// @notice Immutable fee sink for every basket: this chain's seeder or fee forwarder.
    address public immutable FEE_RECIPIENT;
    uint256 public immutable MINT_FEE_BPS;
    uint256 public immutable TVL_FEE_BPS;
    /// @notice Holds the basket creation code, so this factory stays under the EIP-170 size limit.
    ///         Immutable: the code a basket is made from can never be swapped out.
    ShadowBasketDeployer public immutable DEPLOYER;

    IPriceOracle public oracle;
    /// @notice Floor on the seed so the registry cannot be spammed with dust baskets.
    uint256 public minSeedUsd = 100e18;
    bool public paused;

    struct Info {
        address creator;
        address agent;
        uint64 createdAt;
        uint256 seedUsd1e18;
        address[] tokens;
        uint256[] targetBps;
    }

    address[] public baskets;
    mapping(address => Info) private _info;
    mapping(address => address[]) public basketsOf;
    /// @notice Agent changes are requests, not writes: only the Safe holds the roles to act on one.
    mapping(address => address) public pendingAgent;

    event BasketCreated(
        address indexed basket,
        address indexed creator,
        address indexed agent,
        string name,
        string symbol,
        address[] tokens,
        uint256[] targetBps,
        uint256 seedUsd1e18,
        uint256 shares
    );
    event AgentChangeRequested(address indexed basket, address indexed creator, address indexed agent);
    event OracleSet(address oracle);
    event MinSeedSet(uint256 usd1e18);
    event PausedSet(bool paused);

    error ZeroAddress();
    error LengthMismatch();
    error TooManyTokens();
    error DuplicateToken(address token);
    error NotPriceable(address token);
    error WeightsMustSumTo10000(uint256 got);
    error WeightOffTarget(address token, uint256 actualBps, uint256 targetBps);
    error SeedTooSmall(uint256 usd1e18, uint256 min);
    error ZeroAmount();
    error NotCreator();
    error IsPaused();

    constructor(
        address admin,
        address safe_,
        address oracle_,
        address feeRecipient_,
        uint256 mintFeeBps_,
        uint256 tvlFeeBps_,
        address deployer_
    ) {
        if (admin == address(0) || safe_ == address(0) || oracle_ == address(0) || feeRecipient_ == address(0)) {
            revert ZeroAddress();
        }
        if (deployer_ == address(0)) revert ZeroAddress();
        DEPLOYER = ShadowBasketDeployer(deployer_);
        SAFE = safe_;
        FEE_RECIPIENT = feeRecipient_;
        MINT_FEE_BPS = mintFeeBps_;
        TVL_FEE_BPS = tvlFeeBps_;
        oracle = IPriceOracle(oracle_);
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    // ── creation ───────────────────────────────────────────────────────────────

    /// @notice Create and seed a basket in one transaction. Caller must have approved every
    ///         component to this factory for at least `amounts[i]`.
    /// @param targetBps_ the weights the creator is asking for. They must match the oracle value of
    ///        `amounts` to within `WEIGHT_TOLERANCE_BPS` per token, so a basket cannot advertise
    ///        50/50 and be funded 90/10.
    /// @param agent gets REBALANCE_MANAGER + AUCTION_LAUNCHER only. address(0) = the creator.
    /// @return basket the new basket; shares are minted to the creator at $1.00 each.
    function createBasket(
        string calldata name_,
        string calldata symbol_,
        address[] calldata toks,
        uint256[] calldata amounts,
        uint256[] calldata targetBps_,
        address agent
    ) external nonReentrant returns (address basket) {
        if (paused) revert IsPaused();
        if (toks.length != amounts.length || toks.length != targetBps_.length) revert LengthMismatch();
        if (toks.length == 0 || toks.length > MAX_TOKENS) revert TooManyTokens();

        uint256 sum;
        uint256 nav;
        uint256[] memory valueUsd = new uint256[](toks.length);
        for (uint256 i; i < toks.length; ++i) {
            if (toks[i] == address(0)) revert ZeroAddress();
            if (amounts[i] == 0) revert ZeroAmount();
            for (uint256 j; j < i; ++j) if (toks[j] == toks[i]) revert DuplicateToken(toks[i]);
            if (!oracle.hasPrice(toks[i])) revert NotPriceable(toks[i]);
            valueUsd[i] = oracle.valueOf(toks[i], amounts[i]);
            nav += valueUsd[i];
            sum += targetBps_[i];
        }
        if (sum != BPS) revert WeightsMustSumTo10000(sum);
        if (nav < minSeedUsd) revert SeedTooSmall(nav, minSeedUsd);

        // declared weights have to be what was actually funded
        for (uint256 i; i < toks.length; ++i) {
            uint256 actual = (valueUsd[i] * BPS) / nav;
            uint256 diff = actual > targetBps_[i] ? actual - targetBps_[i] : targetBps_[i] - actual;
            if (diff > WEIGHT_TOLERANCE_BPS) revert WeightOffTarget(toks[i], actual, targetBps_[i]);
        }

        // factory is admin only for the length of this call
        ShadowBasket b = ShadowBasket(
            DEPLOYER.deploy(
                name_, symbol_, address(this), address(oracle), FEE_RECIPIENT, MINT_FEE_BPS, TVL_FEE_BPS
            )
        );
        basket = address(b);

        for (uint256 i; i < toks.length; ++i) {
            IERC20(toks[i]).safeTransferFrom(msg.sender, address(this), amounts[i]);
            IERC20(toks[i]).forceApprove(basket, amounts[i]);
        }
        // shares == NAV in 1e18 => the basket opens at exactly $1.00 a share, like G1/G2/sBASE
        b.seed(toks, amounts, nav, msg.sender);

        address agent_ = agent == address(0) ? msg.sender : agent;
        b.grantRole(b.REBALANCE_MANAGER_ROLE(), agent_);
        b.grantRole(b.AUCTION_LAUNCHER_ROLE(), agent_);
        b.grantRole(b.PAUSER_ROLE(), SAFE);
        b.grantRole(b.DEFAULT_ADMIN_ROLE(), SAFE);
        b.renounceRole(b.DEFAULT_ADMIN_ROLE(), address(this));

        baskets.push(basket);
        basketsOf[msg.sender].push(basket);
        Info storage inf = _info[basket];
        inf.creator = msg.sender;
        inf.agent = agent_;
        inf.createdAt = uint64(block.timestamp);
        inf.seedUsd1e18 = nav;
        inf.tokens = toks;
        inf.targetBps = targetBps_;

        emit BasketCreated(basket, msg.sender, agent_, name_, symbol_, toks, targetBps_, nav, nav);
    }

    /// @notice Ask for this basket's agent to be changed. Deliberately only a request: the roles
    ///         live with the Safe once the basket exists, so a creator can never silently hand
    ///         rebalance power to a new address. The Safe (or the approval queue watching this
    ///         event) grants and revokes the roles.
    function requestAgentChange(address basket, address agent) external {
        if (_info[basket].creator != msg.sender) revert NotCreator();
        if (agent == address(0)) revert ZeroAddress();
        pendingAgent[basket] = agent;
        emit AgentChangeRequested(basket, msg.sender, agent);
    }

    // ── views ──────────────────────────────────────────────────────────────────

    function basketCount() external view returns (uint256) {
        return baskets.length;
    }

    function info(address basket)
        external
        view
        returns (address creator, address agent, uint64 createdAt, uint256 seedUsd1e18, address[] memory toks, uint256[] memory tgt)
    {
        Info storage i = _info[basket];
        return (i.creator, i.agent, i.createdAt, i.seedUsd1e18, i.tokens, i.targetBps);
    }

    /// @notice Page the registry so a front end never has to guess at array bounds.
    function page(uint256 offset, uint256 limit) external view returns (address[] memory out) {
        uint256 n = baskets.length;
        if (offset >= n) return new address[](0);
        uint256 end = offset + limit > n ? n : offset + limit;
        out = new address[](end - offset);
        for (uint256 i; i < out.length; ++i) out[i] = baskets[offset + i];
    }

    /// @notice What `createBasket` would do, without doing it — for a UI preview.
    function quote(address[] calldata toks, uint256[] calldata amounts)
        external
        view
        returns (uint256 nav1e18, uint256[] memory actualBps, bool allPriceable)
    {
        actualBps = new uint256[](toks.length);
        uint256[] memory v = new uint256[](toks.length);
        allPriceable = true;
        for (uint256 i; i < toks.length; ++i) {
            if (!oracle.hasPrice(toks[i])) { allPriceable = false; continue; }
            v[i] = oracle.valueOf(toks[i], amounts[i]);
            nav1e18 += v[i];
        }
        if (nav1e18 == 0) return (0, actualBps, allPriceable);
        for (uint256 i; i < toks.length; ++i) actualBps[i] = (v[i] * BPS) / nav1e18;
    }

    // ── admin ──────────────────────────────────────────────────────────────────

    function setOracle(address oracle_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (oracle_ == address(0)) revert ZeroAddress();
        oracle = IPriceOracle(oracle_);
        emit OracleSet(oracle_);
    }

    function setMinSeedUsd(uint256 usd1e18) external onlyRole(DEFAULT_ADMIN_ROLE) {
        minSeedUsd = usd1e18;
        emit MinSeedSet(usd1e18);
    }

    function setPaused(bool p) external onlyRole(DEFAULT_ADMIN_ROLE) {
        paused = p;
        emit PausedSet(p);
    }
}

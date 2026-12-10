// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @dev The parts of CrabGiftMarketV2 (Arbitrum 0x4fe8382146a2238054932a6e37Ff00E50A83F042) this contract uses.
interface IGiftMarket {
    function nextGiftTypeId() external view returns (uint256);
    function nextLootBoxTierId() external view returns (uint256);
    function giftTypes(uint256 id)
        external
        view
        returns (
            uint256 giftTypeId,
            string memory name,
            uint256 redeemValue,
            uint256 purchasePrice,
            uint256 redeemValueToken,
            uint256 purchasePriceToken,
            uint256 rarity,
            bool active
        );
    function getLootBoxTier(uint256 tierId)
        external
        view
        returns (
            string memory name,
            uint256 price,
            uint256 priceToken,
            uint256 minGifts,
            uint256 maxGifts,
            uint256[] memory eligibleGiftIds,
            bool active
        );
    function updateGiftType(
        uint256 giftTypeId,
        uint256 purchasePrice,
        uint256 redeemValue,
        uint256 purchasePriceToken,
        uint256 redeemValueToken,
        uint256 rarity,
        bool active
    ) external;
    function updateLootBoxTier(uint256 tierId, uint256 price, uint256 priceToken, bool active) external;
}

/// @dev Zodiac Roles v2 module: runs a call as its avatar (the Safe) when the caller holds `roleKey`.
interface IRoles {
    function execTransactionWithRole(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        bytes32 roleKey,
        bool shouldRevert
    ) external returns (bool success);
}

interface IFeed {
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @title GiftEthRebalancer
/// @notice Keeps the gift market's ETH prices in line with its USDC prices, using only on-chain data.
///
///         The market stores two prices per gift type and loot box tier: ETH (18 decimals) and USDC (6 decimals).
///         USDC is canonical; the ETH leg is derived: wei = usdc * 1e20 / price8 (Chainlink ETH/USD, 8 decimals).
///         When the feed has moved more than MIN_DRIFT_BPS from the rate implied by gift #0, `rebalance()` re-derives
///         every gift type's two ETH legs and every active tier's ETH price at one feed reading.
///
///         The market's owner is the Safe. The Safe's Roles module lets ONLY this contract call `updateGiftType` and
///         `updateLootBoxTier`. Every argument this contract passes is read from the market itself or derived from
///         the feed, so no caller can choose a price: anyone may call `rebalance()`, and the most it can do is apply
///         the current Chainlink price. It has no owner and nothing in it can be changed after deployment.
///         The Safe, as the market's owner, keeps its own admin path (a Safe transaction signed by its owners); what this
///         removes is any automated or hot key that can choose a price.
/// @custom:security-contact di0zchain@diamondzshadow.net
contract GiftEthRebalancer {
    IGiftMarket public immutable market;
    IRoles public immutable roles;
    bytes32 public immutable roleKey;
    IFeed public immutable ethUsdFeed;
    IFeed public immutable sequencerFeed;

    /// @notice Act only when the feed is more than this far from the rate the stored prices imply (5%).
    uint256 public constant MIN_DRIFT_BPS = 500;
    /// @notice The feed's latest answer must be younger than this.
    uint256 public constant MAX_FEED_AGE = 3 hours;
    /// @notice After the Arbitrum sequencer comes back up, wait this long before trusting the feed.
    uint256 public constant SEQUENCER_GRACE = 1 hours;
    /// @notice A feed answer outside $100 .. $100,000 is treated as broken.
    int256 public constant MIN_PRICE8 = 100e8;
    int256 public constant MAX_PRICE8 = 100_000e8;

    error SequencerDown();
    error SequencerGrace(uint256 upSince);
    error StaleFeed(uint256 updatedAt);
    error PriceOutOfBand(int256 price8);
    error InBand(uint256 driftBps);

    event Rebalanced(uint256 price8, uint256 implied8, uint256 driftBps, uint256 giftTypes, uint256 tiers);

    constructor(IGiftMarket market_, IRoles roles_, bytes32 roleKey_, IFeed ethUsdFeed_, IFeed sequencerFeed_) {
        market = market_;
        roles = roles_;
        roleKey = roleKey_;
        ethUsdFeed = ethUsdFeed_;
        sequencerFeed = sequencerFeed_;
    }

    /// @notice The checked feed price (8 decimals). Reverts while the sequencer is down or in its grace period, when
    ///         the answer is stale, or when it is outside the sanity band.
    function price() public view returns (uint256) {
        (, int256 up, uint256 startedAt,,) = sequencerFeed.latestRoundData();
        if (up != 0) revert SequencerDown();
        if (block.timestamp - startedAt <= SEQUENCER_GRACE) revert SequencerGrace(startedAt);
        (, int256 answer,, uint256 updatedAt,) = ethUsdFeed.latestRoundData();
        if (block.timestamp - updatedAt > MAX_FEED_AGE) revert StaleFeed(updatedAt);
        if (answer < MIN_PRICE8 || answer > MAX_PRICE8) revert PriceOutOfBand(answer);
        return uint256(answer);
    }

    /// @notice Feed price, the rate gift #0's stored legs imply, and how far apart they are (bps of the implied).
    ///         A gift #0 without an ETH price implies nothing: drift is then reported as the maximum.
    function drift() public view returns (uint256 driftBps, uint256 price8, uint256 implied8) {
        price8 = price();
        (,,, uint256 buyE,, uint256 buyT,,) = market.giftTypes(0);
        if (buyE == 0) return (type(uint256).max, price8, 0);
        implied8 = (buyT * 1e20) / buyE;
        if (implied8 == 0) return (type(uint256).max, price8, 0);
        uint256 diff = price8 > implied8 ? price8 - implied8 : implied8 - price8;
        driftBps = (diff * 10_000) / implied8;
    }

    /// @notice Re-derive every gift type's ETH legs and every active tier's ETH price at the current feed reading.
    ///         Reverts (InBand) when the feed is within MIN_DRIFT_BPS of the stored rate. Callable by anyone.
    function rebalance() external {
        (uint256 driftBps, uint256 price8, uint256 implied8) = drift();
        if (driftBps <= MIN_DRIFT_BPS) revert InBand(driftBps);

        uint256 gifts = market.nextGiftTypeId();
        for (uint256 id; id < gifts; ++id) {
            (,,,, uint256 redT, uint256 buyT, uint256 rarity, bool active) = market.giftTypes(id);
            _asSafe(
                abi.encodeCall(
                    IGiftMarket.updateGiftType,
                    (id, (buyT * 1e20) / price8, (redT * 1e20) / price8, buyT, redT, rarity, active)
                )
            );
        }

        uint256 tiers = market.nextLootBoxTierId();
        uint256 updatedTiers;
        for (uint256 id; id < tiers; ++id) {
            (, , uint256 priceToken,,,, bool active) = market.getLootBoxTier(id);
            if (!active || priceToken == 0) continue; // retired tiers and tiers without a USDC price are left alone
            _asSafe(abi.encodeCall(IGiftMarket.updateLootBoxTier, (id, (priceToken * 1e20) / price8, priceToken, active)));
            ++updatedTiers;
        }

        emit Rebalanced(price8, implied8, driftBps, gifts, updatedTiers);
    }

    /// @dev One market call, made by the Safe through the Roles module; reverts if the module refuses or the call fails.
    function _asSafe(bytes memory data) private {
        roles.execTransactionWithRole(address(market), 0, data, 0, roleKey, true);
    }
}

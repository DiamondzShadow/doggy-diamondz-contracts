// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPriceOracle} from "../interfaces/IPriceOracle.sol";

// GMX V2 SyntheticsReader (gmx-synthetics reader/Reader.sol; ABI checked against the gmx-io sdk 2.9.1).
interface IGmxReader {
    struct MarketProps { address marketToken; address indexToken; address longToken; address shortToken; }
    struct PriceProps { uint256 min; uint256 max; }
    struct PoolValueInfo {
        int256 poolValue; int256 longPnl; int256 shortPnl; int256 netPnl;
        uint256 longTokenAmount; uint256 shortTokenAmount; uint256 longTokenUsd; uint256 shortTokenUsd;
        uint256 totalBorrowingFees; uint256 borrowingFeePoolFactor; uint256 impactPoolAmount; uint256 lentImpactPoolAmount;
    }
    function getMarket(address dataStore, address key) external view returns (MarketProps memory);
    function getMarketTokenPrice(
        address dataStore, MarketProps memory market, PriceProps memory indexTokenPrice, PriceProps memory longTokenPrice,
        PriceProps memory shortTokenPrice, bytes32 pnlFactorType, bool maximize
    ) external view returns (int256, PoolValueInfo memory);
}

interface IAggregatorV3 {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @title ChainlinkPriceOracle
/// @notice Chainlink-only pricing for ShadowBasket components (no Pyth — ecosystem rule).
///         Two source kinds:
///           - FEED:     a Chainlink USD feed for the token itself.
///           - ERC4626:  a yield-vault share (steakUSDG, Fluid fUSDC, …) priced as
///                       convertToAssets(1 share) × price(underlying). Lets a basket hold its
///                       stable sleeve in a yield vault directly, with no adapter.
///           - GMX_MARKET: a GMX V2 GM token, priced by GMX's own Reader.getMarketTokenPrice fed with the
///                       Chainlink prices of its index/long/short tokens (all must be FEED sources).
///                       Conservative side: MAX_PNL_FACTOR_FOR_WITHDRAWALS, maximize = false. No keeper.
///         Every read enforces per-feed staleness and, on L2s, the Chainlink sequencer-uptime
///         feed plus a grace period. Any failure REVERTS; it never prices a token at 0.
contract ChainlinkPriceOracle is IPriceOracle, AccessControl {
    bytes32 public constant ORACLE_ADMIN_ROLE = keccak256("ORACLE_ADMIN_ROLE");

    uint256 public constant MAX_STALENESS = 3 days;
    uint256 public constant SEQUENCER_GRACE = 1 hours;

    enum Kind {
        NONE,
        FEED,
        ERC4626,
        GMX_MARKET
    }

    /// GMX market wiring for GMX_MARKET sources.
    struct GmxMarket {
        IGmxReader reader;
        address dataStore;
        address indexToken;
        address longToken;
        address shortToken;
    }

    bytes32 public constant GMX_PNL_FACTOR_FOR_WITHDRAWALS = keccak256(abi.encode("MAX_PNL_FACTOR_FOR_WITHDRAWALS"));

    struct Source {
        Kind kind;
        address feed; // FEED: aggregator. ERC4626: unused.
        uint32 staleness; // FEED only
        uint8 tokenDecimals;
        address underlying; // ERC4626 only
    }

    /// @notice Chainlink L2 sequencer-uptime feed; address(0) on chains without one.
    IAggregatorV3 public immutable SEQUENCER;

    mapping(address token => Source) public sources;
    mapping(address gmToken => GmxMarket) public gmxMarkets;

    event SourceSet(address indexed token, Kind kind, address feed, uint32 staleness, address underlying);

    error ZeroAddress();
    error NoSource(address token);
    error StalePrice(address token, uint256 updatedAt);
    error InvalidPrice(address token, int256 answer);
    error SequencerDown();
    error SequencerGrace();
    error BadStaleness();
    error NestedVault();
    error GmxLegUnpriced(address token);
    error GmxMarketMismatch(address gmToken);

    constructor(address admin, address sequencerFeed) {
        if (admin == address(0)) revert ZeroAddress();
        SEQUENCER = IAggregatorV3(sequencerFeed);
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ORACLE_ADMIN_ROLE, admin);
    }

    function setFeed(address token, address feed, uint32 staleness) external onlyRole(ORACLE_ADMIN_ROLE) {
        if (token == address(0) || feed == address(0)) revert ZeroAddress();
        if (staleness == 0 || staleness > MAX_STALENESS) revert BadStaleness();
        sources[token] = Source(Kind.FEED, feed, staleness, IERC20Metadata(token).decimals(), address(0));
        emit SourceSet(token, Kind.FEED, feed, staleness, address(0));
    }

    /// @dev The underlying must already have a FEED source; vault-of-vault is rejected so a
    ///      single convertToAssets() is the only extra trust.
    function setERC4626(address vault) external onlyRole(ORACLE_ADMIN_ROLE) {
        if (vault == address(0)) revert ZeroAddress();
        address underlying = IERC4626(vault).asset();
        if (sources[underlying].kind != Kind.FEED) revert NestedVault();
        sources[vault] = Source(Kind.ERC4626, address(0), 0, IERC20Metadata(vault).decimals(), underlying);
        emit SourceSet(vault, Kind.ERC4626, address(0), 0, underlying);
    }

    /// @notice Price a GMX V2 GM token. Market legs are read from GMX itself (no hand-entered addresses) and
    ///         each must already have a Chainlink FEED source. Re-run after a GMX Reader/DataStore upgrade.
    function setGmxMarket(address gmToken, address reader, address dataStore) external onlyRole(ORACLE_ADMIN_ROLE) {
        if (gmToken == address(0) || reader == address(0) || dataStore == address(0)) revert ZeroAddress();
        IGmxReader.MarketProps memory m = IGmxReader(reader).getMarket(dataStore, gmToken);
        if (m.marketToken != gmToken) revert GmxMarketMismatch(gmToken);
        if (sources[m.indexToken].kind != Kind.FEED) revert GmxLegUnpriced(m.indexToken);
        if (sources[m.longToken].kind != Kind.FEED) revert GmxLegUnpriced(m.longToken);
        if (sources[m.shortToken].kind != Kind.FEED) revert GmxLegUnpriced(m.shortToken);
        gmxMarkets[gmToken] = GmxMarket(IGmxReader(reader), dataStore, m.indexToken, m.longToken, m.shortToken);
        sources[gmToken] = Source(Kind.GMX_MARKET, reader, 0, IERC20Metadata(gmToken).decimals(), address(0));
        emit SourceSet(gmToken, Kind.GMX_MARKET, reader, 0, address(0));
    }

    function removeSource(address token) external onlyRole(ORACLE_ADMIN_ROLE) {
        delete sources[token];
        delete gmxMarkets[token];
        emit SourceSet(token, Kind.NONE, address(0), 0, address(0));
    }

    function hasPrice(address token) external view returns (bool) {
        return sources[token].kind != Kind.NONE;
    }

    function price(address token) public view returns (uint256) {
        _checkSequencer();
        return _price(token);
    }

    function valueOf(address token, uint256 amount) external view returns (uint256) {
        _checkSequencer();
        return Math.mulDiv(amount, _price(token), 10 ** sources[token].tokenDecimals);
    }

    function _price(address token) internal view returns (uint256) {
        Source memory s = sources[token];
        if (s.kind == Kind.FEED) return _feedPrice(token, s);
        if (s.kind == Kind.ERC4626) {
            uint256 assetsPerShare = IERC4626(token).convertToAssets(10 ** s.tokenDecimals);
            Source memory u = sources[s.underlying];
            return Math.mulDiv(assetsPerShare, _feedPrice(s.underlying, u), 10 ** u.tokenDecimals);
        }
        if (s.kind == Kind.GMX_MARKET) return _gmxMarketPrice(token);
        revert NoSource(token);
    }

    function _feedPrice(address token, Source memory s) internal view returns (uint256) {
        (, int256 answer,, uint256 updatedAt,) = IAggregatorV3(s.feed).latestRoundData();
        if (answer <= 0) revert InvalidPrice(token, answer);
        if (updatedAt == 0 || block.timestamp - updatedAt > s.staleness) revert StalePrice(token, updatedAt);
        uint8 fd = IAggregatorV3(s.feed).decimals();
        return fd <= 18 ? uint256(answer) * 10 ** (18 - fd) : uint256(answer) / 10 ** (fd - 18);
    }

    /// @dev GMX prices are USD × 1e30 per smallest token unit; the market token price comes back as USD × 1e30 per
    ///      whole GM token. Chainlink legs: usd1e18PerWhole × 1e12 / 10^decimals.
    function _gmxMarketPrice(address gmToken) internal view returns (uint256) {
        GmxMarket memory g = gmxMarkets[gmToken];
        IGmxReader.PriceProps memory pi = _gmxLegPrice(g.indexToken);
        IGmxReader.PriceProps memory pl = g.longToken == g.indexToken ? pi : _gmxLegPrice(g.longToken);
        IGmxReader.PriceProps memory ps = _gmxLegPrice(g.shortToken);
        (int256 p,) = g.reader.getMarketTokenPrice(
            g.dataStore, IGmxReader.MarketProps(gmToken, g.indexToken, g.longToken, g.shortToken), pi, pl, ps,
            GMX_PNL_FACTOR_FOR_WITHDRAWALS, false
        );
        if (p <= 0) revert InvalidPrice(gmToken, p);
        return uint256(p) / 1e12; // 1e30 → 1e18 per whole GM token
    }

    function _gmxLegPrice(address token) internal view returns (IGmxReader.PriceProps memory) {
        Source memory s = sources[token];
        if (s.kind != Kind.FEED) revert GmxLegUnpriced(token);
        uint256 p = Math.mulDiv(_feedPrice(token, s), 1e12, 10 ** s.tokenDecimals);
        return IGmxReader.PriceProps(p, p);
    }

    function _checkSequencer() internal view {
        if (address(SEQUENCER) == address(0)) return;
        (, int256 answer, uint256 startedAt,,) = SEQUENCER.latestRoundData();
        if (answer != 0) revert SequencerDown();
        if (block.timestamp - startedAt <= SEQUENCER_GRACE) revert SequencerGrace();
    }
}

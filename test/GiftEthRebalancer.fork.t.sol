// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {GiftEthRebalancer, IGiftMarket, IRoles, IFeed} from "../src/gift/GiftEthRebalancer.sol";

interface IModuleFactory {
    function deployModule(address masterCopy, bytes memory initializer, uint256 saltNonce) external returns (address proxy);
}

interface IRolesAdmin {
    function scopeTarget(bytes32 roleKey, address targetAddress) external;
    function allowFunction(bytes32 roleKey, address targetAddress, bytes4 selector, uint8 options) external;
    function assignRoles(address module, bytes32[] calldata roleKeys, bool[] calldata memberOf) external;
    function setUp(bytes memory initParams) external;
}

interface ISafe {
    function enableModule(address module) external;
    function isModuleEnabled(address module) external view returns (bool);
}

interface IOwned {
    function owner() external view returns (address);
    function transferOwnership(address to) external;
    function acceptOwnership() external;
}

/// Arbitrum fork: the setup scripts/gift-roles.sh builds (Roles module owned by the Safe, the Safe owning the gift
/// market, the rebalancer the only role member), then the rebalancer's math, guards and permissions.
contract GiftEthRebalancerForkTest is Test {
    address constant SAFE = 0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363;
    address constant DEPLOYER = 0xC5D133296E17BA25DF0409a6C31607bf3B78e3e3;
    IGiftMarket constant MARKET = IGiftMarket(0x4fe8382146a2238054932a6e37Ff00E50A83F042);
    address constant FACTORY = 0x000000000000aDdB49795b0f9bA5BC298cDda236;
    address constant ROLES_MASTERCOPY = 0x9646fDAD06d3e24444381f44362a3B0eB343D337;
    address constant ETH_USD = 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612;
    address constant SEQUENCER = 0xFdB631F5EE196F0ed6FAa767959853A9F217697D;
    bytes32 constant ROLE = bytes32("gift-rebalancer");

    address roles;
    GiftEthRebalancer reb;

    function setUp() public {
        string memory rpc = vm.envOr("ARB_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true); // no RPC: skip loudly rather than pass asserting nothing
            return;
        }
        vm.createSelectFork(rpc);

        bytes memory init = abi.encodeCall(IRolesAdmin.setUp, (abi.encode(SAFE, SAFE, SAFE)));
        roles = IModuleFactory(FACTORY).deployModule(ROLES_MASTERCOPY, init, uint256(keccak256("gift-rebalancer-test")));
        reb = new GiftEthRebalancer(MARKET, IRoles(roles), ROLE, IFeed(ETH_USD), IFeed(SEQUENCER));

        vm.startPrank(SAFE);
        IRolesAdmin(roles).scopeTarget(ROLE, address(MARKET));
        IRolesAdmin(roles).allowFunction(ROLE, address(MARKET), IGiftMarket.updateGiftType.selector, 0);
        IRolesAdmin(roles).allowFunction(ROLE, address(MARKET), IGiftMarket.updateLootBoxTier.selector, 0);
        bytes32[] memory keys = new bytes32[](1);
        keys[0] = ROLE;
        bool[] memory yes = new bool[](1);
        yes[0] = true;
        IRolesAdmin(roles).assignRoles(address(reb), keys, yes);
        ISafe(SAFE).enableModule(roles);
        vm.stopPrank();

        vm.prank(DEPLOYER);
        IOwned(address(MARKET)).transferOwnership(SAFE);
        vm.prank(SAFE);
        IOwned(address(MARKET)).acceptOwnership();
        assertEq(IOwned(address(MARKET)).owner(), SAFE);
    }

    // ── helpers ────────────────────────────────────────────────────────────────────────────────────────────────
    function _feed(int256 answer, uint256 updatedAt) internal {
        vm.mockCall(ETH_USD, abi.encodeWithSelector(IFeed.latestRoundData.selector), abi.encode(uint80(1), answer, updatedAt, updatedAt, uint80(1)));
    }

    function _sequencer(int256 status, uint256 startedAt) internal {
        vm.mockCall(SEQUENCER, abi.encodeWithSelector(IFeed.latestRoundData.selector), abi.encode(uint80(1), status, startedAt, startedAt, uint80(1)));
    }

    function _implied8() internal view returns (uint256) {
        (,,, uint256 buyE,, uint256 buyT,,) = MARKET.giftTypes(0);
        return (buyT * 1e20) / buyE;
    }

    // ── tests ──────────────────────────────────────────────────────────────────────────────────────────────────
    function test_rebalance_sets_every_eth_leg_from_the_feed() public {
        uint256 p = (_implied8() * 110) / 100; // ETH 10% above what the stored prices imply
        _feed(int256(p), block.timestamp);
        address anyone = makeAddr("anyone");
        vm.prank(anyone); // permissionless
        reb.rebalance();

        uint256 n = MARKET.nextGiftTypeId();
        assertGt(n, 0);
        for (uint256 id; id < n; ++id) {
            (,, uint256 redE, uint256 buyE, uint256 redT, uint256 buyT,,) = MARKET.giftTypes(id);
            assertEq(buyE, (buyT * 1e20) / p, "purchase ETH leg");
            assertEq(redE, (redT * 1e20) / p, "redeem ETH leg");
        }
        uint256 t = MARKET.nextLootBoxTierId();
        for (uint256 id; id < t; ++id) {
            (, uint256 priceE, uint256 priceT,,,, bool active) = MARKET.getLootBoxTier(id);
            if (active && priceT != 0) assertEq(priceE, (priceT * 1e20) / p, "tier ETH price");
        }
        (uint256 d,,) = reb.drift();
        assertLe(d, 1, "in line with the feed afterwards");
    }

    function test_in_band_does_nothing() public {
        _feed(int256((_implied8() * 10_300) / 10_000), block.timestamp); // 3% off: below the 5% threshold
        vm.expectPartialRevert(GiftEthRebalancer.InBand.selector);
        reb.rebalance();
    }

    function test_refuses_a_stale_feed() public {
        _feed(int256(_implied8() * 2), block.timestamp - 4 hours);
        vm.expectRevert(abi.encodeWithSelector(GiftEthRebalancer.StaleFeed.selector, block.timestamp - 4 hours));
        reb.rebalance();
    }

    function test_refuses_an_absurd_price() public {
        _feed(int256(50e8), block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(GiftEthRebalancer.PriceOutOfBand.selector, int256(50e8)));
        reb.rebalance();
    }

    function test_refuses_while_the_sequencer_is_down_or_just_back() public {
        _feed(int256(_implied8() * 2), block.timestamp);
        _sequencer(1, block.timestamp - 2 hours);
        vm.expectRevert(GiftEthRebalancer.SequencerDown.selector);
        reb.rebalance();
        _sequencer(0, block.timestamp - 10 minutes);
        vm.expectRevert(abi.encodeWithSelector(GiftEthRebalancer.SequencerGrace.selector, block.timestamp - 10 minutes));
        reb.rebalance();
    }

    function test_only_the_rebalancer_holds_the_role() public {
        bytes memory set = abi.encodeCall(IGiftMarket.updateGiftType, (0, 1, 1, 1, 1, 1, true));
        address attacker = makeAddr("attacker");
        vm.prank(attacker);
        vm.expectRevert();
        IRoles(roles).execTransactionWithRole(address(MARKET), 0, set, 0, ROLE, true);
        vm.prank(DEPLOYER);
        vm.expectRevert();
        IRoles(roles).execTransactionWithRole(address(MARKET), 0, set, 0, ROLE, true);
    }

    function test_deployer_can_no_longer_set_prices() public {
        vm.prank(DEPLOYER);
        vm.expectRevert();
        MARKET.updateGiftType(0, 1, 1, 1, 1, 1, true);
    }
}

/// Fork-only stand-in for the ETH/USD feed (deploy/arb-gift-rebalancer.sh --fork places its code at the feed's
/// address): slot 0 = answer (8 decimals), slot 1 = updatedAt.
contract FeedStub {
    uint256 internal answer;
    uint256 internal updatedAt;

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, int256(answer), updatedAt, updatedAt, 1);
    }
}

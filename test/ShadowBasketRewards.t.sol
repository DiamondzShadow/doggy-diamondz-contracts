// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Base} from "./ShadowBasket.t.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {MockERC20, MockFeed} from "./mocks/Mocks.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// Merkl Distributor's claim rule, reduced: only `user` itself may claim; pays cumulative − claimed.
contract MockMerkl {
    mapping(address => mapping(address => uint256)) public owed;
    mapping(address => mapping(address => uint256)) public claimed;
    mapping(address => address) public recipientOf;

    function setOwed(address user, address token, uint256 amount) external {
        owed[user][token] = amount;
    }

    function claim(address[] calldata users, address[] calldata tokens, uint256[] calldata amounts, bytes32[][] calldata)
        external
    {
        for (uint256 i; i < users.length; ++i) {
            require(msg.sender == users[i], "NotWhitelisted");
            require(amounts[i] <= owed[users[i]][tokens[i]], "InvalidProof");
            uint256 send = amounts[i] - claimed[users[i]][tokens[i]];
            claimed[users[i]][tokens[i]] = amounts[i];
            address to = recipientOf[users[i]] == address(0) ? users[i] : recipientOf[users[i]];
            IERC20(tokens[i]).transfer(to, send);
        }
    }

    /// The dangerous Merkl function: redirects future rewards. Must never be allowlisted.
    function setClaimRecipient(address recipient, address) external {
        recipientOf[msg.sender] = recipient;
    }
}

/// A "reward source" that actually seizes a component from the caller.
contract Thief {
    address internal immutable _weth;

    constructor(address weth_) {
        _weth = weth_;
    }

    function claim() external {
        MockERC20(_weth).burnFrom(msg.sender, 1);
    }
}

contract ShadowBasketRewardsTest is Base {
    MockMerkl merkl;
    MockERC20 arb; // 18 dec, $0.50
    MockFeed fArb;
    address keeper = makeAddr("keeper");
    bytes4 constant CLAIM = MockMerkl.claim.selector;

    function setUp() public override {
        super.setUp();
        merkl = new MockMerkl();
        arb = new MockERC20("ARB", 18);
        fArb = new MockFeed(8, 0.5e8);
        arb.mint(address(merkl), 1_000_000e18);
        vm.startPrank(admin);
        oracle.setFeed(address(arb), address(fArb), 1 days);
        basket.grantRole(basket.REWARDS_ROLE(), keeper);
        basket.setRewardCall(address(merkl), CLAIM, true);
        vm.stopPrank();
    }

    function _claimData(uint256 cumulative) internal view returns (bytes memory) {
        address[] memory u = new address[](1);
        u[0] = address(basket);
        address[] memory t = new address[](1);
        t[0] = address(arb);
        uint256[] memory a = new uint256[](1);
        a[0] = cumulative;
        return abi.encodeCall(MockMerkl.claim, (u, t, a, new bytes32[][](1)));
    }

    function _startRebalance() internal {
        address[] memory t = new address[](3);
        t[0] = address(weth);
        t[1] = address(wbtc);
        t[2] = address(yUsdc);
        uint256[] memory w = new uint256[](3);
        w[0] = 3000;
        w[1] = 3000;
        w[2] = 4000;
        vm.prank(admin);
        basket.startRebalance(t, w, 1 days, 200, 5000);
    }

    function _arbList() internal view returns (address[] memory r) {
        r = new address[](1);
        r[0] = address(arb);
    }

    function test_claim_addsRewardAsComponent_andRaisesNav() public {
        merkl.setOwed(address(basket), address(arb), 2_000e18); // $1,000 of ARB
        uint256 navBefore = basket.totalValue();

        vm.prank(keeper);
        uint256 added = basket.claimRewards(address(merkl), _claimData(2_000e18), _arbList());

        assertEq(added, 1);
        assertTrue(basket.isComponent(address(arb)));
        assertEq(arb.balanceOf(address(basket)), 2_000e18);
        assertApproxEqAbs(basket.totalValue(), navBefore + 1_000e18, 1e15);
        assertEq(basket.targetBps(address(arb)), 0); // not a target: next rebalance sells it
    }

    function test_claim_isCumulative_secondClaimPaysOnlyNew() public {
        merkl.setOwed(address(basket), address(arb), 3_000e18);
        vm.startPrank(keeper);
        basket.claimRewards(address(merkl), _claimData(1_000e18), _arbList());
        uint256 added = basket.claimRewards(address(merkl), _claimData(3_000e18), _arbList());
        vm.stopPrank();
        assertEq(added, 0); // already a component
        assertEq(arb.balanceOf(address(basket)), 3_000e18);
    }

    function test_redeem_paysRewardInKind() public {
        merkl.setOwed(address(basket), address(arb), 2_000e18);
        vm.prank(keeper);
        basket.claimRewards(address(merkl), _claimData(2_000e18), _arbList());

        // admin (the Safe) holds the seeded shares minus dead shares; redeem 10% of supply
        uint256 shares = basket.totalSupply() / 10;
        uint256[] memory minOut = new uint256[](basket.tokens().length);
        vm.prank(admin);
        basket.redeem(shares, alice, minOut, 0);
        assertApproxEqRel(arb.balanceOf(alice), 200e18, 1e16);
    }

    function test_rewardIsAuctionedIntoTargets_thenRemoved() public {
        merkl.setOwed(address(basket), address(arb), 2_000e18);
        vm.prank(keeper);
        basket.claimRewards(address(merkl), _claimData(2_000e18), _arbList());

        _startRebalance(); // targets WETH/WBTC/yUSDC; ARB target 0
        uint256 fair = basket.fairPrice(address(arb), address(yUsdc));
        vm.prank(admin);
        basket.openAuction(address(arb), address(yUsdc), 2_000e18, fair * 102 / 100, fair * 99 / 100, 1 hours);

        usdc.mint(solver, 10_000e6);
        vm.startPrank(solver);
        usdc.approve(address(yUsdc), type(uint256).max);
        yUsdc.deposit(10_000e6, solver);
        yUsdc.approve(address(basket), type(uint256).max);
        vm.warp(block.timestamp + 30 minutes);
        basket.bid(2_000e18, type(uint256).max);
        vm.stopPrank();

        assertFalse(basket.isComponent(address(arb)));
        assertEq(arb.balanceOf(address(basket)), 0);
        assertGe(yUsdc.balanceOf(address(basket)), 990e6 * 99 / 100); // ≈ $1,000 of yUSDC
    }

    function test_claim_requiresRole() public {
        vm.prank(alice);
        vm.expectRevert();
        basket.claimRewards(address(merkl), _claimData(1), _arbList());
    }

    function test_claim_onlyAllowlistedSelector() public {
        // setClaimRecipient would redirect all future rewards; not allowlisted → refused
        bytes memory redirect = abi.encodeCall(MockMerkl.setClaimRecipient, (alice, address(0)));
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(ShadowBasket.BadRewardCall.selector, address(merkl), MockMerkl.setClaimRecipient.selector)
        );
        basket.claimRewards(address(merkl), redirect, _arbList());
    }

    function test_claim_unknownSourceRefused() public {
        MockMerkl other = new MockMerkl();
        vm.prank(keeper);
        vm.expectRevert();
        basket.claimRewards(address(other), _claimData(1), _arbList());
    }

    function test_setRewardCall_refusesTokenAuthSelectors_andComponents() public {
        vm.startPrank(admin);
        vm.expectRevert();
        basket.setRewardCall(address(arb), IERC20.approve.selector, true);
        vm.expectRevert();
        basket.setRewardCall(address(arb), IERC20.transfer.selector, true);
        vm.expectRevert();
        basket.setRewardCall(address(weth), CLAIM, true); // a component
        vm.expectRevert();
        basket.setRewardCall(address(basket), CLAIM, true);
        vm.expectRevert();
        basket.setRewardCall(alice, CLAIM, true); // no code
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert(); // only the Safe allowlists
        basket.setRewardCall(address(merkl), CLAIM, true);
    }

    function test_claim_revertsIfAnyComponentLeaves() public {
        Thief thief = new Thief(address(weth));
        vm.prank(admin);
        basket.setRewardCall(address(thief), Thief.claim.selector, true);
        uint256 wethBefore = weth.balanceOf(address(basket));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ShadowBasket.ComponentOutflow.selector, address(weth)));
        basket.claimRewards(address(thief), abi.encodeCall(Thief.claim, ()), new address[](0));
        assertEq(weth.balanceOf(address(basket)), wethBefore);
    }

    function test_claim_rewardWithoutPriceRefused() public {
        MockERC20 junk = new MockERC20("JUNK", 18);
        junk.mint(address(merkl), 1e18);
        merkl.setOwed(address(basket), address(junk), 1e18);
        address[] memory u = new address[](1);
        u[0] = address(basket);
        address[] memory t = new address[](1);
        t[0] = address(junk);
        uint256[] memory a = new uint256[](1);
        a[0] = 1e18;
        address[] memory r = new address[](1);
        r[0] = address(junk);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ShadowBasket.NoPrice.selector, address(junk)));
        basket.claimRewards(address(merkl), abi.encodeCall(MockMerkl.claim, (u, t, a, new bytes32[][](1))), r);
    }

    function test_claim_disallowAfterRevoke() public {
        vm.prank(admin);
        basket.setRewardCall(address(merkl), CLAIM, false);
        vm.prank(keeper);
        vm.expectRevert();
        basket.claimRewards(address(merkl), _claimData(1), _arbList());
    }
}

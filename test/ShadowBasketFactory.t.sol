// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {ShadowBasketFactory} from "../src/ShadowBasketFactory.sol";
import {ShadowBasketDeployer} from "../src/ShadowBasketDeployer.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {MockERC20, MockFeed} from "./mocks/Mocks.sol";

contract ShadowBasketFactoryTest is Test {
    ShadowBasketFactory factory;
    ChainlinkPriceOracle oracle;
    MockERC20 weth;
    MockERC20 wbtc;
    MockERC20 usdc;
    MockERC20 rando;

    address safe = makeAddr("protocol-safe");
    address feeSink = makeAddr("fee-sink");
    address alice = makeAddr("alice");
    address agent = makeAddr("alice-agent");
    address attacker = makeAddr("attacker");

    function setUp() public {
        weth = new MockERC20("WETH", 18);
        wbtc = new MockERC20("WBTC", 8);
        usdc = new MockERC20("USDC", 6);
        rando = new MockERC20("RANDO", 18);
        oracle = new ChainlinkPriceOracle(address(this), address(0));
        oracle.setFeed(address(weth), address(new MockFeed(8, 2_000e8)), 1 days);
        oracle.setFeed(address(wbtc), address(new MockFeed(8, 60_000e8)), 1 days);
        oracle.setFeed(address(usdc), address(new MockFeed(8, 1e8)), 1 days);
        factory = new ShadowBasketFactory(
            address(this), safe, address(oracle), feeSink, 200, 200, address(new ShadowBasketDeployer())
        );
    }

    /// $4,000 WETH + $4,000 WBTC + $2,000 USDC = 40/40/20 on a $10,000 seed
    function _fund(address who) internal returns (address[] memory t, uint256[] memory a, uint256[] memory w) {
        t = new address[](3);
        a = new uint256[](3);
        w = new uint256[](3);
        t[0] = address(weth); a[0] = 2e18;      w[0] = 4000; // $4,000
        t[1] = address(wbtc); a[1] = 0.0666667e8; w[1] = 4000; // ~$4,000
        t[2] = address(usdc); a[2] = 2_000e6;   w[2] = 2000; // $2,000
        for (uint256 i; i < 3; ++i) {
            MockERC20(t[i]).mint(who, a[i]);
            vm.prank(who);
            IERC20(t[i]).approve(address(factory), type(uint256).max);
        }
    }

    function test_create_seedsAtOneDollarAndHandsAdminToSafe() public {
        (address[] memory t, uint256[] memory a, uint256[] memory w) = _fund(alice);
        vm.prank(alice);
        address addr = factory.createBasket("Alice Majors", "aMAJ", t, a, w, agent);
        ShadowBasket b = ShadowBasket(addr);

        // $1.00 a share, like every basket we seed by hand
        assertApproxEqRel(b.totalValue(), 10_000e18, 0.001e18, "NAV ~ $10,000");
        assertApproxEqRel(b.totalSupply(), 10_000e18, 0.001e18, "supply == NAV => $1.00/share");
        assertEq(b.balanceOf(alice), b.totalSupply() - b.DEAD_SHARES(), "creator holds the shares");

        // the whole point: nobody but the Safe is admin, not even the factory
        assertTrue(b.hasRole(b.DEFAULT_ADMIN_ROLE(), safe), "Safe is admin");
        assertTrue(b.hasRole(b.PAUSER_ROLE(), safe), "Safe can pause");
        assertFalse(b.hasRole(b.DEFAULT_ADMIN_ROLE(), address(factory)), "factory renounced admin");
        assertFalse(b.hasRole(b.DEFAULT_ADMIN_ROLE(), alice), "creator is NOT admin");

        // the creator's agent gets exactly the keeper surface and nothing more
        assertTrue(b.hasRole(b.REBALANCE_MANAGER_ROLE(), agent), "agent can rebalance");
        assertTrue(b.hasRole(b.AUCTION_LAUNCHER_ROLE(), agent), "agent can auction");
        assertFalse(b.hasRole(b.DEFAULT_ADMIN_ROLE(), agent), "agent is NOT admin");
        assertFalse(b.hasRole(b.PAUSER_ROLE(), agent), "agent cannot pause");

        // fees are ours, not the creator's
        assertEq(b.feeRecipient(), feeSink, "fees go to the protocol sink");
        assertEq(b.mintFeeBps(), 200);
        assertEq(b.tvlFeeBps(), 200);
        assertEq(factory.basketCount(), 1);
    }

    /// A creator who is also admin could repoint the oracle and drain the basket. Prove they cannot.
    function test_creatorCannotTouchOracleOrFees() public {
        (address[] memory t, uint256[] memory a, uint256[] memory w) = _fund(alice);
        vm.prank(alice);
        ShadowBasket b = ShadowBasket(factory.createBasket("A", "A", t, a, w, agent));
        // hoist every view call OUT of the expectRevert window: vm.expectRevert applies to the
        // next CALL, and b.DEFAULT_ADMIN_ROLE() is a call that would swallow it.
        bytes32 adminRole = b.DEFAULT_ADMIN_ROLE();
        vm.startPrank(alice);
        vm.expectRevert();
        b.setOracle(address(1));
        vm.expectRevert();
        b.setFees(0, 0);
        vm.expectRevert();
        b.setFeeRecipient(alice);
        vm.expectRevert();
        b.grantRole(adminRole, alice);
        vm.stopPrank();
    }

    /// Declared weights must be the funded weights — no advertising 50/50 and funding 90/10.
    function test_rejectsWeightsThatDoNotMatchTheDeposit() public {
        (address[] memory t, uint256[] memory a,) = _fund(alice);
        uint256[] memory lie = new uint256[](3);
        lie[0] = 8000; lie[1] = 1000; lie[2] = 1000; // actually 40/40/20
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ShadowBasketFactory.WeightOffTarget.selector, address(weth), 3999, 8000));
        factory.createBasket("Liar", "LIE", t, a, lie, agent);
    }

    function test_rejectsWeightsNotSummingTo10000() public {
        (address[] memory t, uint256[] memory a,) = _fund(alice);
        uint256[] memory w = new uint256[](3);
        w[0] = 4000; w[1] = 4000; w[2] = 1000;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ShadowBasketFactory.WeightsMustSumTo10000.selector, 9000));
        factory.createBasket("X", "X", t, a, w, agent);
    }

    /// An unpriceable token would make NAV and every later rebalance meaningless.
    function test_rejectsTokenTheOracleCannotPrice() public {
        address[] memory t = new address[](2);
        uint256[] memory a = new uint256[](2);
        uint256[] memory w = new uint256[](2);
        t[0] = address(weth); a[0] = 5e18; w[0] = 5000;
        t[1] = address(rando); a[1] = 1e18; w[1] = 5000;
        weth.mint(alice, 5e18); rando.mint(alice, 1e18);
        vm.startPrank(alice);
        IERC20(address(weth)).approve(address(factory), type(uint256).max);
        IERC20(address(rando)).approve(address(factory), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(ShadowBasketFactory.NotPriceable.selector, address(rando)));
        factory.createBasket("X", "X", t, a, w, agent);
        vm.stopPrank();
    }

    function test_rejectsDustAndDuplicates() public {
        address[] memory t = new address[](1);
        uint256[] memory a = new uint256[](1);
        uint256[] memory w = new uint256[](1);
        t[0] = address(usdc); a[0] = 10e6; w[0] = 10000; // $10 < $100 floor
        usdc.mint(alice, 10e6);
        vm.startPrank(alice);
        IERC20(address(usdc)).approve(address(factory), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(ShadowBasketFactory.SeedTooSmall.selector, 10e18, 100e18));
        factory.createBasket("Dust", "D", t, a, w, agent);
        vm.stopPrank();

        address[] memory t2 = new address[](2);
        uint256[] memory a2 = new uint256[](2);
        uint256[] memory w2 = new uint256[](2);
        t2[0] = address(usdc); t2[1] = address(usdc);
        a2[0] = 100e6; a2[1] = 100e6; w2[0] = 5000; w2[1] = 5000;
        usdc.mint(alice, 200e6);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ShadowBasketFactory.DuplicateToken.selector, address(usdc)));
        factory.createBasket("Dup", "D", t2, a2, w2, agent);
    }

    /// The factory must not be left holding a component after a create.
    function test_factoryKeepsNothing() public {
        (address[] memory t, uint256[] memory a, uint256[] memory w) = _fund(alice);
        vm.prank(alice);
        factory.createBasket("A", "A", t, a, w, agent);
        for (uint256 i; i < t.length; ++i) {
            assertEq(IERC20(t[i]).balanceOf(address(factory)), 0, "factory holds no dust");
        }
    }

    /// Agent changes are a request only — a creator must not be able to move rebalance power alone.
    function test_agentChangeIsOnlyARequest() public {
        (address[] memory t, uint256[] memory a, uint256[] memory w) = _fund(alice);
        vm.prank(alice);
        ShadowBasket b = ShadowBasket(factory.createBasket("A", "A", t, a, w, agent));
        address newAgent = makeAddr("new-agent");

        vm.prank(attacker);
        vm.expectRevert(ShadowBasketFactory.NotCreator.selector);
        factory.requestAgentChange(address(b), newAgent);

        vm.prank(alice);
        factory.requestAgentChange(address(b), newAgent);
        assertEq(factory.pendingAgent(address(b)), newAgent, "request recorded");
        assertFalse(b.hasRole(b.REBALANCE_MANAGER_ROLE(), newAgent), "but NOT granted without the Safe");

        // only the Safe can actually move it
        vm.startPrank(safe);
        b.grantRole(b.REBALANCE_MANAGER_ROLE(), newAgent);
        b.revokeRole(b.REBALANCE_MANAGER_ROLE(), agent);
        vm.stopPrank();
        assertTrue(b.hasRole(b.REBALANCE_MANAGER_ROLE(), newAgent));
        assertFalse(b.hasRole(b.REBALANCE_MANAGER_ROLE(), agent));
    }

    function test_quoteMatchesWhatCreateWouldDo() public {
        (address[] memory t, uint256[] memory a,) = _fund(alice);
        (uint256 nav, uint256[] memory bps, bool ok) = factory.quote(t, a);
        assertTrue(ok, "all priceable");
        assertApproxEqRel(nav, 10_000e18, 0.001e18);
        assertApproxEqAbs(bps[0], 4000, 2);
        assertApproxEqAbs(bps[1], 4000, 2);
        assertApproxEqAbs(bps[2], 2000, 2);
    }

    function test_pauseStopsCreationAndOnlyAdminCanPause() public {
        vm.prank(attacker);
        vm.expectRevert();
        factory.setPaused(true);
        factory.setPaused(true);
        (address[] memory t, uint256[] memory a, uint256[] memory w) = _fund(alice);
        vm.prank(alice);
        vm.expectRevert(ShadowBasketFactory.IsPaused.selector);
        factory.createBasket("A", "A", t, a, w, agent);
    }

    function test_registryPagesAndTracksPerCreator() public {
        for (uint256 i; i < 3; ++i) {
            (address[] memory t, uint256[] memory a, uint256[] memory w) = _fund(alice);
            vm.prank(alice);
            factory.createBasket("A", "A", t, a, w, agent);
        }
        assertEq(factory.basketCount(), 3);
        assertEq(factory.page(0, 2).length, 2);
        assertEq(factory.page(2, 5).length, 1);
        assertEq(factory.page(9, 5).length, 0, "offset past the end is empty, not a revert");
        assertEq(factory.basketsOf(alice, 2), factory.page(2, 1)[0]);
        (address creator, address ag,, uint256 seed, address[] memory toks, uint256[] memory tgt) =
            factory.info(factory.page(0, 1)[0]);
        assertEq(creator, alice);
        assertEq(ag, agent);
        assertApproxEqRel(seed, 10_000e18, 0.001e18);
        assertEq(toks.length, 3);
        assertEq(tgt[0], 4000);
    }

    /// Anyone can create, and redemption is open to whoever holds shares.
    function test_permissionlessAndRedeemable() public {
        (address[] memory t, uint256[] memory a, uint256[] memory w) = _fund(attacker);
        vm.prank(attacker);
        ShadowBasket b = ShadowBasket(factory.createBasket("Anon", "ANON", t, a, w, address(0)));
        assertTrue(b.hasRole(b.REBALANCE_MANAGER_ROLE(), attacker), "agent defaults to the creator");
        uint256 shares = b.balanceOf(attacker);
        vm.prank(attacker);
        b.redeem(shares / 2, attacker, new uint256[](0), 0);
        assertGt(IERC20(address(weth)).balanceOf(attacker), 0, "redeems in kind");
    }

    /// EIP-170: a contract over 24,576 bytes of runtime code cannot be deployed to mainnet at all.
    /// `forge test` does not enforce this, so without an explicit check the whole suite passes on a
    /// factory that reverts on deployment -- which is exactly what happened at 28,513 bytes before
    /// basket creation moved into ShadowBasketDeployer.
    function test_factoryAndDeployerFitOnChain() public {
        uint256 limit = 24_576;
        uint256 f = address(factory).code.length;
        uint256 d = address(factory.DEPLOYER()).code.length;
        assertLe(f, limit, "ShadowBasketFactory exceeds EIP-170 and cannot be deployed");
        assertLe(d, limit, "ShadowBasketDeployer exceeds EIP-170 and cannot be deployed");
        emit log_named_uint("factory runtime bytes ", f);
        emit log_named_uint("deployer runtime bytes", d);
    }
}

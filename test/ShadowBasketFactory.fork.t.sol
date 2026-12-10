// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {ShadowBasketFactory} from "../src/ShadowBasketFactory.sol";
import {ShadowBasketDeployer} from "../src/ShadowBasketDeployer.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";

/// The permissionless factory against the ORACLE AND FEE SINK WE ACTUALLY DEPLOYED on Base, so this
/// covers the live wiring and not a local re-rig:
///   BASE_RPC="<uniblock chainId=8453>" forge test --match-path test/ShadowBasketFactory.fork.t.sol
///
/// The point under test is the admin handoff. `ShadowBasket.seed` is admin-only, so a stranger cannot
/// seed a basket they do not control, and handing them admin would let them re-point the oracle. The
/// factory is admin for exactly one transaction. Here a funded stranger — not the Safe, not the
/// deployer — creates a basket and we assert nobody but the Safe can administer it afterwards.
contract ShadowBasketFactoryForkTest is Test {
    // Live V16 on Base, broadcast 2026-12-02 (see deploy log / commit 4ea7e2a)
    ChainlinkPriceOracle constant ORACLE = ChainlinkPriceOracle(0x92C562ca63298d56ebd7e62652C53c6487D6b9b8);
    address constant FORWARDER = 0xa915cB676a5E46757b5B2c90b532828636efda2D; // CCTP fee sink, domain 6 -> Arb 3
    address constant SAFE = 0xA7A09aF8a58E248a33a7f43deC7f1983ba82921E;

    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;

    ShadowBasketFactory factory;
    address stranger = makeAddr("stranger-off-the-street");
    address theirAgent = makeAddr("their-own-keeper");
    bool forked;

    address[] toks;
    uint256[] amounts;
    uint256[] bps;

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC", string(""));
        if (bytes(rpc).length == 0) {
            // No RPC configured: SKIP loudly. A bare `return` here let every test in
            // this suite report green while asserting nothing against a live chain.
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        require(block.chainid == 8453, "not Base mainnet");
        forked = true;

        // deployed exactly as deploy/product.sh factory base would: admin -> Safe, fees -> live forwarder
        factory = new ShadowBasketFactory(
            SAFE, SAFE, address(ORACLE), FORWARDER, 200, 200, address(new ShadowBasketDeployer())
        );

        // 20 / 40 / 40, sized off the LIVE feeds so the weights hold whatever the price is today
        toks = [USDC, WETH, CBBTC];
        bps = [uint256(2_000), 4_000, 4_000];
        amounts = new uint256[](3);
        for (uint256 i; i < 3; ++i) {
            uint256 wantUsd = (1_000e18 * bps[i]) / 10_000;
            uint256 dec = IERC20Metadata(toks[i]).decimals();
            amounts[i] = (wantUsd * (10 ** dec)) / ORACLE.price(toks[i]);
            deal(toks[i], stranger, amounts[i]);
        }
    }

    function _create() internal returns (ShadowBasket b) {
        vm.startPrank(stranger);
        for (uint256 i; i < toks.length; ++i) IERC20(toks[i]).approve(address(factory), amounts[i]);
        b = ShadowBasket(factory.createBasket("Stranger Growth", "sSTR", toks, amounts, bps, theirAgent));
        vm.stopPrank();
    }

    /// A stranger creates a real basket on live Base, and it opens at exactly $1.00 a share.
    function test_strangerCreatesBasket_opensAtOneDollar() public {
        ShadowBasket b = _create();

        uint256 nav = b.totalValue();
        uint256 supply = b.totalSupplyWithFees();
        assertApproxEqRel(nav, 1_000e18, 0.02e18, "NAV ~ the $1,000 of components that went in");
        // seed mints `nav` shares against `nav` of value => $1.0000 a share, like G1/G2/sBASE
        assertApproxEqRel(nav * 1e18 / supply, 1e18, 0.0001e18, "share price opens at $1.00");
        assertEq(b.balanceOf(stranger), supply - b.DEAD_SHARES(), "creator holds all but the dead shares");
    }

    /// The handoff: admin is the Safe, and nobody else — not the creator, not their agent, not the
    /// factory that was admin a moment ago.
    function test_adminLandsOnSafeAndNowhereElse() public {
        ShadowBasket b = _create();
        bytes32 ADMIN = b.DEFAULT_ADMIN_ROLE();

        assertTrue(b.hasRole(ADMIN, SAFE), "Safe is admin");
        assertFalse(b.hasRole(ADMIN, address(factory)), "factory renounced in the same tx");
        assertFalse(b.hasRole(ADMIN, stranger), "creator never gets admin");
        assertFalse(b.hasRole(ADMIN, theirAgent), "agent never gets admin");
        assertTrue(b.hasRole(b.PAUSER_ROLE(), SAFE), "Safe can pause");

        // what the creator's agent DOES get is our own keeper surface, and only that
        assertTrue(b.hasRole(b.REBALANCE_MANAGER_ROLE(), theirAgent), "agent may propose weights");
        assertTrue(b.hasRole(b.AUCTION_LAUNCHER_ROLE(), theirAgent), "agent may open auctions");
    }

    /// The creator cannot re-point the oracle or the fees — the reason the factory exists.
    function test_creatorCannotRepointOracleOrFees() public {
        ShadowBasket b = _create();
        vm.startPrank(stranger);
        vm.expectRevert();
        b.setOracle(address(0xBAD));
        vm.expectRevert();
        b.setFeeRecipient(stranger);
        vm.stopPrank();
        assertEq(address(b.oracle()), address(ORACLE), "still the live oracle");
        assertEq(b.feeRecipient(), FORWARDER, "fees still go to the Base forwarder");
    }

    /// Fees are not negotiable: every user basket pays $SDM on our terms, 2% / 2%.
    function test_feesAreOursAndImmutable() public {
        ShadowBasket b = _create();
        assertEq(b.feeRecipient(), FORWARDER, "fee sink = the deployed CCTP forwarder");
        assertEq(b.mintFeeBps(), 200, "2% mint");
        assertEq(b.tvlFeeBps(), 200, "2% a year");
        assertEq(factory.FEE_RECIPIENT(), FORWARDER, "factory cannot be re-pointed either");
    }

    /// The factory is a conduit, not a custodian: it keeps none of the components and no shares.
    function test_factoryKeepsNothing() public {
        ShadowBasket b = _create();
        for (uint256 i; i < toks.length; ++i) {
            assertEq(IERC20(toks[i]).balanceOf(address(factory)), 0, "no component left in the factory");
        }
        assertEq(b.balanceOf(address(factory)), 0, "no shares left in the factory");
    }

    /// Redemption is the exit that is never pausable; the creator can walk away with the components.
    function test_creatorCanRedeemOnLiveBase() public {
        ShadowBasket b = _create();
        uint256 shares = b.balanceOf(stranger) / 2;
        uint256[] memory minOut = new uint256[](toks.length);

        vm.prank(stranger);
        b.redeem(shares, stranger, minOut, 0);

        for (uint256 i; i < toks.length; ++i) {
            assertGt(IERC20(toks[i]).balanceOf(stranger), 0, "got the component back in kind");
        }
        assertApproxEqRel(b.totalValue() * 1e18 / b.totalSupplyWithFees(), 1e18, 0.0001e18, "redeem is NAV-neutral");
    }

    /// A basket whose declared weights are not what was funded must be refused, on live prices.
    function test_rejectsMisdeclaredWeightsOnLivePrices() public {
        uint256[] memory lie = new uint256[](3);
        lie[0] = 8_000; // claims 80% USDC while funding 20%
        lie[1] = 1_000;
        lie[2] = 1_000;
        vm.startPrank(stranger);
        for (uint256 i; i < toks.length; ++i) IERC20(toks[i]).approve(address(factory), amounts[i]);
        vm.expectRevert();
        factory.createBasket("Liar", "sLIE", toks, amounts, lie, theirAgent);
        vm.stopPrank();
    }

    /// `quote` must match what creation actually produces, so a UI preview is honest.
    function test_quoteMatchesCreation() public {
        (uint256 navQuoted, uint256[] memory actualBps, bool allPriceable) = factory.quote(toks, amounts);
        assertTrue(allPriceable, "live oracle prices all three");
        ShadowBasket b = _create();
        assertApproxEqRel(b.totalValue(), navQuoted, 0.0001e18, "quoted NAV == created NAV");
        for (uint256 i; i < toks.length; ++i) {
            assertApproxEqAbs(actualBps[i], bps[i], 200, "quoted weights within tolerance of declared");
        }
    }
}

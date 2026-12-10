// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {CctpFeeForwarder} from "../src/fees/FeeForwarders.sol";

/// V16 on Base mainnet (chain 8453), the same shape as Arc.fork.t.sol:
///   BASE_RPC="<uniblock chainId=8453>" forge test --match-path test/Base.fork.t.sol
///
/// Base specifics exercised here: an OP-stack L2 that DOES publish a Chainlink sequencer-uptime feed
/// (so the oracle is built with it, unlike Polygon/Arc), native USDC (6 dec), cbBTC (8 dec), and
/// CCTP V2 domain 6 -> Arbitrum 3 for fees.
contract BaseForkTest is Test {
    // Chainlink directory (feeds-base-mainnet) + token contracts, all read on-chain 2026-12-02
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address constant AERO = 0x940181a94A35A4569E4529A3CDfB74e38FD98631;
    address constant LINK = 0x88Fb150BDc53A65fe94Dea0c9BA0a6dAf8C6e196;
    address constant FEED_USDC = 0x7e860098F58bBFC8648a4311b374B1D669a2bc6B;
    address constant FEED_ETH = 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;
    address constant FEED_CBBTC = 0x07DA0E54543a844a80ABE69c8A12F22B3aA59f9D;
    address constant FEED_AERO = 0x4EC5970fC728C5f65ba413992CD5fF6FD70fcfF0;
    address constant FEED_LINK = 0x17CAb8FE31E32f08326e5E27412894e49B0f9D65;
    address constant SEQUENCER = 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;
    address constant TOKEN_MESSENGER_V2 = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d;
    uint32 constant HB = 25 hours; // Base price feeds run a 24 h heartbeat

    ChainlinkPriceOracle oracle;
    ShadowBasket basket;
    address safe = makeAddr("base-safe");
    address user = makeAddr("user");
    address seeder = makeAddr("arb-seeder");
    bool forked;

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
        oracle = new ChainlinkPriceOracle(safe, SEQUENCER); // OP-stack L2: uptime feed enforced on every read
        vm.startPrank(safe);
        oracle.setFeed(USDC, FEED_USDC, HB);
        oracle.setFeed(WETH, FEED_ETH, HB);
        oracle.setFeed(CBBTC, FEED_CBBTC, HB);
        oracle.setFeed(AERO, FEED_AERO, HB);
        oracle.setFeed(LINK, FEED_LINK, HB);
        // Seed lineup is the deep-liquidity set only (USDC/WETH/cbBTC are "ready" in the universe scout,
        // 2026-12-02). AERO/LINK/cbETH/DAI price fine but are thin on Base v3 -> the Safe can add them
        // later as in-kind sleeves; see test_baseWiderLineup_pricesButIsThin.
        basket = new ShadowBasket("Shadow Base Growth", "sBASE", safe, address(oracle), safe, 200, 200);
        vm.stopPrank();
    }

    function test_baseFeeds_allPriced() public view {
        assertTrue(oracle.hasPrice(USDC) && oracle.hasPrice(WETH) && oracle.hasPrice(CBBTC), "majors priced");
        assertTrue(oracle.hasPrice(AERO) && oracle.hasPrice(LINK), "AERO + LINK priced");
        assertEq(oracle.valueOf(USDC, 100e6) / 1e18, 99, "USDC ~ $1 (floor of ~$99.9)");
        assertGt(oracle.price(CBBTC), 0, "cbBTC priced from its own cbBTC/USD feed");
    }

    /// The sequencer-uptime feed is live and wired: a reported outage must fail every read closed.
    function test_baseSequencerGate_failsClosed() public {
        assertGt(oracle.price(WETH), 0, "reads fine while the sequencer is up");
        vm.mockCall(
            SEQUENCER,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), int256(1), block.timestamp, block.timestamp, uint80(1)) // 1 = down
        );
        vm.expectRevert();
        oracle.price(WETH);
    }

    function _seed() internal returns (address[] memory t) {
        // $1000: WETH 40 / cbBTC 40 / USDC 20
        t = new address[](3);
        t[0] = WETH; t[1] = CBBTC; t[2] = USDC;
        uint256[3] memory usd = [uint256(400e18), 400e18, 200e18];
        uint8[3] memory dec = [18, 8, 6];
        uint256[] memory a = new uint256[](3);
        vm.startPrank(safe);
        for (uint256 i; i < 3; ++i) {
            a[i] = (usd[i] * 10 ** dec[i]) / oracle.price(t[i]);
            deal(t[i], safe, a[i]);
            IERC20(t[i]).approve(address(basket), type(uint256).max);
        }
        basket.seed(t, a, 1000e18, safe);
        vm.stopPrank();
    }

    function test_baseBasket_seedMintRedeem() public {
        _seed();
        assertApproxEqRel(basket.totalValue(), 1000e18, 0.01e18, "NAV ~ $1000");
        (address[] memory toks, uint256[] memory need) = basket.previewMint(100e18);
        for (uint256 i; i < toks.length; ++i) {
            deal(toks[i], user, need[i]);
            vm.prank(user);
            IERC20(toks[i]).approve(address(basket), type(uint256).max);
        }
        vm.prank(user);
        basket.mint(100e18, user, toks, need);
        assertApproxEqRel(basket.totalValue(), 1100e18, 0.02e18, "NAV ~ $1100 after a $100 mint");
        uint256 shares = basket.balanceOf(user);
        vm.prank(user);
        basket.redeem(shares, user, new uint256[](0), 0);
        assertGt(IERC20(CBBTC).balanceOf(user), 0, "redeem pays cbBTC in kind");
        assertGt(IERC20(WETH).balanceOf(user), 0, "and WETH in kind");
    }

    /// The wider Base lineup is priceable today, so the Safe can add any of it with `setFeed` + a
    /// rebalance. Kept out of the seed because the universe scout measures them as thin on Base v3.
    function test_baseWiderLineup_pricesButIsThin() public view {
        assertGt(oracle.price(AERO), 0, "AERO priced (Aerodrome is its real venue, not v3)");
        assertGt(oracle.price(LINK), 0, "LINK priced");
        assertEq(oracle.valueOf(WETH, 1e18), oracle.price(WETH), "price() is already 1e18-scaled USD");
    }

    /// Base fees → Arbitrum seeder over CCTP V2 (domain 6 → 3), the same forwarder as Polygon/HyperEVM/Arc.
    function test_baseFeeForwarder_burnsToArbitrum() public {
        CctpFeeForwarder fwd = new CctpFeeForwarder(safe, USDC, address(oracle), TOKEN_MESSENGER_V2, seeder, 25e6);
        deal(USDC, address(fwd), 250e6);
        vm.recordLogs();
        vm.prank(makeAddr("anyone"));
        fwd.forward();
        assertEq(IERC20(USDC).balanceOf(address(fwd)), 0, "all USDC burned");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == TOKEN_MESSENGER_V2 && logs[i].topics.length >= 3) {
                (uint256 amt, bytes32 recipient, uint32 domain) = abi.decode(logs[i].data, (uint256, bytes32, uint32));
                assertEq(amt, 250e6);
                assertEq(recipient, bytes32(uint256(uint160(seeder))));
                assertEq(domain, 3, "destination = Arbitrum");
                found = true;
            }
        }
        assertTrue(found, "DepositForBurn not emitted");
    }
}

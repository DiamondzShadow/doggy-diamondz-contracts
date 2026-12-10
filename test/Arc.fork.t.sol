// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {CctpFeeForwarder} from "../src/fees/FeeForwarders.sol";

/// V16 on Arc mainnet (chain 5042). Needs Arc Foundry — standard forge/anvil cannot execute Arc's USDC:
///   ARC_RPC=https://rpc.mainnet.arc.io arc-forge test --network arc --match-path test/Arc.fork.t.sol
///
/// Arc specifics exercised here: USDC is the native gas token (18-dec native interface) AND an ERC-20 at
/// 0x3600…0000 (6 dec) sharing ONE balance; L1 (no sequencer feed); Chainlink feeds with 24 h heartbeats.
contract ArcForkTest is Test {
    // docs.arc.io/arc/references/contract-addresses (mainnet) + Chainlink directory (feeds-arc-mainnet), 2026-11-17
    address constant USDC = 0x3600000000000000000000000000000000000000;
    address constant WETH = 0x128cC466B61f542da60c70e3aA11c10e19B84EDB;
    address constant CIRBTC = 0x171A4217b86A807A64eB94757Db6849fb4bDbAA0;
    address constant EURC = 0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1;
    address constant FEED_USDC = 0x84EA90AC252Dc437031461836DB5164219147905;
    address constant FEED_ETH = 0x50FCDD99D6762D1C170DC6A9111db944AEE6D364;
    address constant FEED_BTC = 0xa109B535C70C8Be9995be64Bb6751AcDB27e03De;
    address constant FEED_EURC = 0x361b95c10b76Ca3f35C686d423e43A951755Bf23;
    address constant TOKEN_MESSENGER_V2 = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d;
    uint32 constant HB = 25 hours; // Arc feeds: 24 h heartbeat

    ChainlinkPriceOracle oracle;
    ShadowBasket basket;
    address safe = makeAddr("safe");
    address user = makeAddr("user");
    address seeder = makeAddr("arb-seeder");
    bool forked;

    function setUp() public {
        string memory rpc = vm.envOr("ARC_RPC", string(""));
        if (bytes(rpc).length == 0) {
            // No RPC configured: SKIP loudly. A bare `return` here let every test in
            // this suite report green while asserting nothing against a live chain.
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        require(block.chainid == 5042, "not Arc mainnet");
        forked = true;
        oracle = new ChainlinkPriceOracle(safe, address(0)); // L1: no sequencer-uptime feed
        vm.startPrank(safe);
        oracle.setFeed(USDC, FEED_USDC, HB);
        oracle.setFeed(WETH, FEED_ETH, HB);
        oracle.setFeed(CIRBTC, FEED_BTC, HB); // cirBTC 1:1 BTC (Chainlink also runs cirBTC Proof of Reserve)
        oracle.setFeed(EURC, FEED_EURC, HB);
        basket = new ShadowBasket("Shadow Arc Majors", "sARC", safe, address(oracle), safe, 200, 200);
        vm.stopPrank();
    }

    /// Native USDC (18 dec) and the ERC-20 view (6 dec) are one balance.
    function _fundUsdc(address who, uint256 usdc6) internal {
        vm.deal(who, usdc6 * 1e12);
    }

    function test_arcUsdcIsOneBalanceTwoInterfaces() public {
        _fundUsdc(user, 123e6);
        assertEq(IERC20(USDC).balanceOf(user), 123e6, "ERC-20 view of native USDC");
        assertEq(oracle.valueOf(USDC, 100e6) / 1e18, 99, "USDC ~ $1 (Chainlink)"); // rounding floor of ~$99.97
    }

    function _seed() internal returns (address[] memory t) {
        // $1000: WETH 40 / cirBTC 30 / EURC 10 / USDC 20
        t = new address[](4);
        t[0] = WETH; t[1] = CIRBTC; t[2] = EURC; t[3] = USDC;
        uint256[4] memory usd = [uint256(400e18), 300e18, 100e18, 200e18];
        uint8[4] memory dec = [18, 8, 6, 6];
        uint256[] memory a = new uint256[](4);
        vm.startPrank(safe);
        for (uint256 i; i < 4; ++i) {
            a[i] = (usd[i] * 10 ** dec[i]) / oracle.price(t[i]);
            if (t[i] == USDC) _fundUsdc(safe, a[i] + 1e6); // + gas
            else deal(t[i], safe, a[i]);
            IERC20(t[i]).approve(address(basket), type(uint256).max);
        }
        basket.seed(t, a, 1000e18, safe);
        vm.stopPrank();
    }

    function test_arcBasket_seedMintRedeem() public {
        _seed();
        assertApproxEqRel(basket.totalValue(), 1000e18, 0.01e18, "NAV ~ $1000");
        (address[] memory toks, uint256[] memory need) = basket.previewMint(100e18);
        for (uint256 i; i < toks.length; ++i) {
            if (toks[i] == USDC) _fundUsdc(user, need[i] + 1e6);
            else deal(toks[i], user, need[i]);
            vm.prank(user);
            IERC20(toks[i]).approve(address(basket), type(uint256).max);
        }
        vm.prank(user);
        basket.mint(100e18, user, toks, need);
        uint256 usdcBefore = IERC20(USDC).balanceOf(user);
        uint256 shares = basket.balanceOf(user);
        vm.prank(user);
        basket.redeem(shares, user, new uint256[](0), 0);
        assertGt(IERC20(USDC).balanceOf(user), usdcBefore, "redeem pays native USDC back");
        assertGt(IERC20(CIRBTC).balanceOf(user), 0, "and cirBTC in kind");
    }

    /// Arc fees → Arbitrum seeder over CCTP V2 (domain 26 → 3), same forwarder as Polygon/HyperEVM.
    function test_arcFeeForwarder_burnsToArbitrum() public {
        CctpFeeForwarder fwd = new CctpFeeForwarder(safe, USDC, address(oracle), TOKEN_MESSENGER_V2, seeder, 25e6);
        _fundUsdc(address(fwd), 250e6);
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

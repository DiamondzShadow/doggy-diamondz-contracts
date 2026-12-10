// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CctpFeeForwarder, AcrossFeeForwarder} from "../src/fees/FeeForwarders.sol";
import {DutchSales} from "../src/fees/DutchSales.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";

/// Polygon → Arbitrum over CCTP V2, against live Polygon state.
/// Run: POLYGON_RPC=<url> forge test --match-contract CctpFeeForwarderFork
contract CctpFeeForwarderForkTest is Test {
    address constant USDC_POLY = 0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359; // native USDC
    address constant TOKEN_MESSENGER_V2 = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d;
    address constant FEED_USDC_POLY = 0xfE4A8cc5b5B2366C1B58Bea3858e81843581b2F7;
    address seeder = makeAddr("arb-seeder");
    address safe = makeAddr("safe");
    CctpFeeForwarder fwd;
    bool forked;

    function setUp() public {
        string memory rpc = vm.envOr("POLYGON_RPC", string(""));
        if (bytes(rpc).length == 0) {
            // No RPC configured: SKIP loudly. A bare `return` here let every test in
            // this suite report green while asserting nothing against a live chain.
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        forked = true;
        ChainlinkPriceOracle o = new ChainlinkPriceOracle(safe, address(0)); // PoS: no sequencer feed
        vm.prank(safe);
        o.setFeed(USDC_POLY, FEED_USDC_POLY, 1 days);
        fwd = new CctpFeeForwarder(safe, USDC_POLY, address(o), TOKEN_MESSENGER_V2, seeder, 1e6);
    }

    function test_forward_burnsToArbitrumSeeder() public {
        deal(USDC_POLY, address(fwd), 250e6);
        uint256 supply0 = IERC20(USDC_POLY).totalSupply();
        vm.recordLogs();
        vm.prank(makeAddr("anyone")); // permissionless
        fwd.forward();
        assertEq(IERC20(USDC_POLY).balanceOf(address(fwd)), 0);
        assertEq(supply0 - IERC20(USDC_POLY).totalSupply(), 250e6, "USDC burned on Polygon");
        // DepositForBurn(address burnToken, uint256 amount, address depositor, bytes32 mintRecipient,
        //                uint32 destinationDomain, ...) — recipient + domain must be our seeder on Arbitrum.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == TOKEN_MESSENGER_V2 && logs[i].topics.length >= 3) {
                (, bytes32 recipient, uint32 domain) = abi.decode(logs[i].data, (uint256, bytes32, uint32));
                assertEq(recipient, bytes32(uint256(uint160(seeder))));
                assertEq(domain, 3);
                found = true;
            }
        }
        assertTrue(found, "DepositForBurn not emitted");
    }

    function test_forward_belowMinimumReverts() public {
        deal(USDC_POLY, address(fwd), 0.5e6);
        vm.expectPartialRevert(CctpFeeForwarder.BelowMinimum.selector);
        fwd.forward();
    }
}

/// Robinhood Chain → Arbitrum over Across (USDG → USDC), against live RH state.
contract AcrossFeeForwarderForkTest is Test {
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant SPOKE_RH = 0xD29C85F15DF544bA632C9E25829fd29d767d7978;
    address constant ARB_USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant MORPHO_BLUE_RH = 0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010; // USDG holder for the fork
    address seeder = makeAddr("arb-seeder");
    address safe = makeAddr("safe");
    address bot = makeAddr("cre-bot");
    AcrossFeeForwarder fwd;

    function setUp() public {
        vm.createSelectFork(vm.envOr("RH_RPC", string("https://rpc.mainnet.chain.robinhood.com")));
        // Oracle is only used for auctions here; any non-zero address satisfies the constructor.
        ChainlinkPriceOracle o = new ChainlinkPriceOracle(safe, address(0));
        fwd = new AcrossFeeForwarder(safe, USDG, address(o), SPOKE_RH, seeder, ARB_USDC);
        vm.startPrank(safe);
        fwd.grantRole(fwd.FORWARDER_ROLE(), bot);
        vm.stopPrank();
        vm.prank(MORPHO_BLUE_RH);
        IERC20(USDG).transfer(address(fwd), 100e6);
    }

    function test_forward_depositsToAcrossForSeeder() public {
        uint256 spoke0 = IERC20(USDG).balanceOf(SPOKE_RH);
        vm.prank(bot);
        fwd.forward(100e6, 99.9e6, address(0), uint32(block.timestamp), 0, 2 hours);
        assertEq(IERC20(USDG).balanceOf(address(fwd)), 0);
        assertEq(IERC20(USDG).balanceOf(SPOKE_RH) - spoke0, 100e6, "USDG escrowed in Across");
    }

    function test_forward_rejectsOutputBelowFloor() public {
        vm.prank(bot);
        vm.expectPartialRevert(DutchSales.Slippage.selector);
        fwd.forward(100e6, 99e6, address(0), uint32(block.timestamp), 0, 2 hours); // 1% > 0.30% cap
    }

    function test_forward_roleGated() public {
        vm.prank(makeAddr("anyone"));
        vm.expectRevert();
        fwd.forward(100e6, 99.9e6, address(0), uint32(block.timestamp), 0, 2 hours);
    }
}

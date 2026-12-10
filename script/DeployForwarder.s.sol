// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {CctpFeeForwarder, AcrossFeeForwarder} from "../src/fees/FeeForwarders.sol";

interface ISafeF {
    function getThreshold() external view returns (uint256);
}

/// Step 2 of the V16 rollout: one fee forwarder per non-Arbitrum chain, pointing at the Arbitrum
/// SdmSeederV4 (ARB_SEEDER). The seeder address is IMMUTABLE in each forwarder — deploy Arbitrum first.
///   Polygon (137), HyperEVM (999), Base (8453), Arc (5042): CctpFeeForwarder  (USDC → CCTP V2 → Arbitrum domain 3)
///   Robinhood Chain (4663):         AcrossFeeForwarder (USDG → Across → Arbitrum USDC)
contract DeployForwarder is Script {
    address constant TOKEN_MESSENGER_V2 = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d; // same on every EVM chain
    address constant ARB_USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    uint256 constant MIN_FORWARD = 25e6; // batch: don't bridge less than $25

    function run() external {
        address seeder = vm.envAddress("ARB_SEEDER");
        require(seeder != address(0), "ARB_SEEDER");
        (address safe, address quote, address feed, address sequencer, bool across) = _chain();
        require(safe.code.length > 0, "SAFE has no code");
        console.log("chain", block.chainid, "safe threshold", ISafeF(safe).getThreshold());
        address operator = vm.envOr("FORWARDER_OPERATOR", safe);

        vm.startBroadcast();
        address deployer = msg.sender;
        // sequencer == address(0) on PoS / L1-style chains and on L2s with no Chainlink uptime feed
        ChainlinkPriceOracle oracle = new ChainlinkPriceOracle(deployer, sequencer);
        // Base (8453) and Arc (5042) USDC/USD are 24 h heartbeat feeds -> 25 h staleness; 1 day elsewhere
        uint32 staleness = (block.chainid == 5042 || block.chainid == 8453) ? 25 hours : 1 days;
        if (feed != address(0)) oracle.setFeed(quote, feed, staleness);

        address fwd;
        if (across) {
            AcrossFeeForwarder f = new AcrossFeeForwarder(
                deployer, quote, address(oracle), 0xD29C85F15DF544bA632C9E25829fd29d767d7978, seeder, ARB_USDC
            );
            f.grantRole(f.FORWARDER_ROLE(), operator);
            f.grantRole(f.DEFAULT_ADMIN_ROLE(), safe);
            if (deployer != safe) f.renounceRole(f.DEFAULT_ADMIN_ROLE(), deployer);
            fwd = address(f);
        } else {
            CctpFeeForwarder f = new CctpFeeForwarder(deployer, quote, address(oracle), TOKEN_MESSENGER_V2, seeder, MIN_FORWARD);
            f.grantRole(f.FORWARDER_ROLE(), operator);
            f.grantRole(f.DEFAULT_ADMIN_ROLE(), safe);
            if (deployer != safe) f.renounceRole(f.DEFAULT_ADMIN_ROLE(), deployer);
            fwd = address(f);
        }
        oracle.grantRole(oracle.DEFAULT_ADMIN_ROLE(), safe);
        oracle.grantRole(oracle.ORACLE_ADMIN_ROLE(), safe);
        if (deployer != safe) {
            oracle.renounceRole(oracle.ORACLE_ADMIN_ROLE(), deployer);
            oracle.renounceRole(oracle.DEFAULT_ADMIN_ROLE(), deployer);
        }
        vm.stopBroadcast();
        console.log("ORACLE   ", address(oracle));
        console.log("FORWARDER", fwd);
        console.log("-> ARB SEEDER", seeder);
    }

    function _chain() internal returns (address safe, address quote, address feed, address sequencer, bool across) {
        if (block.chainid == 137) {
            return (
                0xdF46A5083C01C82b2e70fF97E9cf27fC80000851, // Polygon Safe
                0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359, // native USDC
                0xfE4A8cc5b5B2366C1B58Bea3858e81843581b2F7, // USDC/USD
                address(0), // Polygon PoS: no sequencer feed
                false
            );
        }
        if (block.chainid == 999) {
            return (0x6052C6559eD5e5CbE74Ac0D42205Ad4A1CFBEd43, 0xb88339CB7199b77E23DB6E890353E22632Ba630f, address(0), address(0), false);
        }
        if (block.chainid == 4663) {
            return (0x6A9edB61177cD3fEc4D7Ff4FA096527C6f168f35, 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168, address(0), address(0), true);
        }
        if (block.chainid == 5042) {
            // Arc: USDC ERC-20 interface (6 dec) over native USDC; Chainlink USDC/USD (24 h heartbeat). CCTP domain 26 → 3.
            address arcSafe = vm.envOr("ARC_SAFE", address(0));
            require(arcSafe != address(0), "ARC_SAFE not set - create a Safe on Arc first");
            return (arcSafe, 0x3600000000000000000000000000000000000000, 0x84EA90AC252Dc437031461836DB5164219147905, address(0), false);
        }
        if (block.chainid == 8453) {
            // Base: native USDC (6 dec), Chainlink USDC/USD (24 h heartbeat) + the Base L2 sequencer
            // uptime feed, CCTP V2 domain 6 -> Arbitrum 3 (destination is immutable in CctpFeeForwarder).
            address baseSafe = vm.envOr("BASE_SAFE", address(0));
            require(baseSafe != address(0), "BASE_SAFE not set - create a Safe on Base first");
            return (
                baseSafe,
                0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913, // native USDC
                0x7e860098F58bBFC8648a4311b374B1D669a2bc6B, // USDC/USD
                0xBCF85224fc0756B9Fa45aA7892530B47e10b6433, // L2 sequencer uptime
                false
            );
        }
        revert("unsupported chain");
    }
}

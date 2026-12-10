// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {SdmSeederV4} from "../src/SdmSeederV4.sol";
import {ShadowZapper} from "../src/ShadowZapper.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

interface ISafe {
    function getThreshold() external view returns (uint256);
    function getOwners() external view returns (address[] memory);
}

/// Step 1 of the V16 rollout: the Arbitrum hub (oracle, 2% SDM v4 seeder, zapper).
/// Every other chain's fee forwarder is constructed with this seeder's address, so this runs FIRST.
///
/// Owner decisions (2026-11-16): start price $0.0157 / SDM, price band ±30%.
///   token0 = SDM (18 dec), token1 = USDC (6 dec) ⇒ raw price 1.57e-14
///   sqrtPriceX96 = 9927260309147276913276, tick ≈ -317868
///   band: tick -321434 ($0.01099) .. -315244 ($0.02041)
///
/// Dry run (default, read-only):   ./deploy/arbitrum.sh
/// Broadcast:                      ./deploy/arbitrum.sh --execute
contract DeployArbitrum is Script {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    // ── Arbitrum One (verified on-chain 2026-11-16) ──
    address constant SAFE = 0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363; // Arbitrum Safe (v1.4.1)
    address constant SDM = 0x602b869eEf1C9F0487F31776bad8Af3C4A173394;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant WBTC = 0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f;
    address constant ARB = 0x912CE59144191C1204E64559FE8253a0e49E6548;
    address constant FEED_USDC = 0x50834F3163758fcC1Df9973b6e91f0F0F0434aD3;
    address constant FEED_ETH = 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612;
    address constant FEED_WBTC = 0xd0C7101eACbB49F3deCcCc166d238410D6D46d57;
    address constant FEED_ARB = 0xb2A824043730FE05F3DA2efaFa1CBbe83fa548D6;
    address constant SEQUENCER = 0xFdB631F5EE196F0ed6FAa767959853A9F217697D;
    address constant POOL_MANAGER = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address constant POSM = 0xd88F38F930b7952f2DB2432Cb002E7abbF3dD869;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant SWAP_ROUTER_02 = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;

    uint24 constant LP_FEE = 20_000; // 2%
    int24 constant TICK_SPACING = 400;
    uint160 constant START_SQRT_PRICE_X96 = 9927260309147276913276; // $0.0157 / SDM
    int24 constant BAND_MIN = -321434; // −30%
    int24 constant BAND_MAX = -315244; // +30%

    function run() external {
        require(block.chainid == 42161, "Arbitrum One only");
        require(SAFE.code.length > 0, "SAFE has no code");
        uint256 threshold = ISafe(SAFE).getThreshold();
        console.log("Safe threshold", threshold, "owners", ISafe(SAFE).getOwners().length);
        address operator = vm.envOr("SEEDER_OPERATOR", SAFE);

        vm.startBroadcast();
        address deployer = msg.sender;

        ChainlinkPriceOracle oracle = new ChainlinkPriceOracle(deployer, SEQUENCER);
        oracle.setFeed(USDC, FEED_USDC, 1 days);
        oracle.setFeed(WETH, FEED_ETH, 1 days);
        oracle.setFeed(WBTC, FEED_WBTC, 1 days);
        oracle.setFeed(ARB, FEED_ARB, 1 days);

        SdmSeederV4 seeder =
            new SdmSeederV4(deployer, POOL_MANAGER, POSM, PERMIT2, SDM, USDC, LP_FEE, TICK_SPACING, address(oracle));
        PoolKey memory key = seeder.poolKey();
        (uint160 existing,,,) = IPoolManager(POOL_MANAGER).getSlot0(key.toId());
        if (existing == 0) {
            seeder.initializePool(START_SQRT_PRICE_X96);
        } else {
            console.log("pool already initialized; sqrtPriceX96", existing);
        }
        seeder.setPriceBand(BAND_MIN, BAND_MAX);
        seeder.grantRole(seeder.SEEDER_ROLE(), operator);

        ShadowZapper zapper = new ShadowZapper(deployer);
        zapper.setRouter(SWAP_ROUTER_02, true);

        // hand every admin role to the Safe, then drop the deployer's
        oracle.grantRole(oracle.DEFAULT_ADMIN_ROLE(), SAFE);
        oracle.grantRole(oracle.ORACLE_ADMIN_ROLE(), SAFE);
        seeder.grantRole(seeder.DEFAULT_ADMIN_ROLE(), SAFE);
        zapper.grantRole(zapper.DEFAULT_ADMIN_ROLE(), SAFE);
        if (deployer != SAFE) {
            oracle.renounceRole(oracle.ORACLE_ADMIN_ROLE(), deployer);
            oracle.renounceRole(oracle.DEFAULT_ADMIN_ROLE(), deployer);
            seeder.renounceRole(seeder.DEFAULT_ADMIN_ROLE(), deployer);
            zapper.renounceRole(zapper.DEFAULT_ADMIN_ROLE(), deployer);
        }
        vm.stopBroadcast();

        (uint160 sqrtP, int24 tick,, uint24 fee) = IPoolManager(POOL_MANAGER).getSlot0(key.toId());
        console.log("ORACLE ", address(oracle));
        console.log("SEEDER ", address(seeder));
        console.log("ZAPPER ", address(zapper));
        console.log("pool sqrtPriceX96", sqrtP);
        console.log("pool tick");
        console.logInt(tick);
        console.log("pool lpFee", fee);
        require(fee == LP_FEE, "lp fee mismatch");
        require(tick >= BAND_MIN && tick <= BAND_MAX, "start price outside band");
    }
}

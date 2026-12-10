// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ShadowBasketFactory} from "../src/ShadowBasketFactory.sol";
import {ShadowBasketDeployer} from "../src/ShadowBasketDeployer.sol";
import {SafeOf} from "./SafeOf.sol";

interface ISafeT {
    function getThreshold() external view returns (uint256);
}

/// Step 5 of the V16 rollout: the permissionless basket factory for one chain.
///
/// Env (names only):
///   ORACLE          that chain's ChainlinkPriceOracle (Arbitrum step 1, elsewhere the forwarder's)
///   FEE_RECIPIENT   Arbitrum: the SdmSeederV4. Other chains: that chain's fee forwarder.
///   MIN_SEED_USD    optional, 1e18. Default is the contract's $100.
///
/// Admin of the factory -> that chain's Safe, and the Safe is also the admin + pauser of every
/// basket the factory creates. Fees are immutable at 2% mint / 2%-a-year to FEE_RECIPIENT, so a
/// user-created basket pays $SDM on the same terms as ours.
contract DeployFactory is Script {
    uint256 constant MINT_FEE_BPS = 200;
    uint256 constant TVL_FEE_BPS = 200;

    function run() external {
        address safe = SafeOf.safe(block.chainid);
        require(safe.code.length > 0, "SAFE has no code");
        address oracle = vm.envAddress("ORACLE");
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        require(oracle.code.length > 0, "ORACLE has no code");
        require(feeRecipient.code.length > 0, "FEE_RECIPIENT has no code (seeder / forwarder expected)");
        uint256 minSeed = vm.envOr("MIN_SEED_USD", uint256(0));
        console.log("chain", block.chainid, "safe threshold", ISafeT(safe).getThreshold());

        vm.startBroadcast();
        address deployer = msg.sender;
        // holds the basket creation code; keeps the factory under EIP-170's 24,576 bytes
        ShadowBasketDeployer bd = new ShadowBasketDeployer();
        ShadowBasketFactory f = new ShadowBasketFactory(
            deployer, safe, oracle, feeRecipient, MINT_FEE_BPS, TVL_FEE_BPS, address(bd)
        );
        if (minSeed != 0) f.setMinSeedUsd(minSeed);
        f.grantRole(f.DEFAULT_ADMIN_ROLE(), safe);
        if (deployer != safe) f.renounceRole(f.DEFAULT_ADMIN_ROLE(), deployer);
        vm.stopBroadcast();

        require(f.hasRole(f.DEFAULT_ADMIN_ROLE(), safe), "safe not admin");
        require(deployer == safe || !f.hasRole(f.DEFAULT_ADMIN_ROLE(), deployer), "deployer still admin");
        require(f.SAFE() == safe && f.FEE_RECIPIENT() == feeRecipient, "wiring");
        require(address(f.DEPLOYER()) == address(bd), "deployer wiring");
        console.log("FACTORY  ", address(f));
        console.log("DEPLOYER ", address(bd));
        console.log("admin    ", safe);
        console.log("oracle   ", oracle);
        console.log("fees  ->", feeRecipient);
        console.log("minSeed  ", f.minSeedUsd());
        console.log("next: anyone can call createBasket(name, symbol, tokens, amounts, targetBps, agent)");
    }
}

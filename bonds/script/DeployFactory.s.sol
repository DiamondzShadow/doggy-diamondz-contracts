// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {ProjectBondFactory} from "../src/ProjectBondFactory.sol";

/// Arbitrum mainnet: deploys ProjectBondFactory (it deploys the ProjectBond implementation in its constructor).
/// Admin + pauser = the Arb Safe. The deployer gets no role. Fees 2.0% Safe + 0.5% SDM seeder, min buy 5 USDC.
contract DeployFactory is Script {
    address constant SAFE = 0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant PM = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address constant POSM = 0xd88F38F930b7952f2DB2432Cb002E7abbF3dD869;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant LOCKZ = 0x492ECCaD3FA51d0B0725A25F0DD8d26535d61455;
    address constant SEEDER = 0x99333EF0cD07671990f7e56032A41E4494a077B2;
    address constant SIGNER = 0xcFD4CA5Be9DE898e700A00677aB83bd092553073;

    function run() external returns (ProjectBondFactory f) {
        require(block.chainid == 42161, "Arbitrum only");
        vm.startBroadcast();
        f = new ProjectBondFactory(SAFE, USDC, PM, POSM, PERMIT2, LOCKZ, SIGNER, SAFE, SEEDER, 200, 50, 5e6);
        vm.stopBroadcast();
        require(f.hasRole(f.DEFAULT_ADMIN_ROLE(), SAFE) && f.hasRole(f.PAUSER_ROLE(), SAFE), "roles");
        require(!f.hasRole(f.DEFAULT_ADMIN_ROLE(), msg.sender), "deployer must have no role");
        console2.log("FACTORY", address(f));
        console2.log("IMPLEMENTATION", f.implementation());
    }
}

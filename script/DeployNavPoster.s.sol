// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {NavPoster} from "../src/venues/NavPoster.sol";

interface IRoles {
    function NAV_ROLE() external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function grantRole(bytes32 role, address account) external;
    function revokeRole(bytes32 role, address account) external;
}

/// @notice Arbitrum: deploy NavPoster for the two GLV vaults and print the Safe batch that moves NAV_ROLE from the
///         keeper EOA to it. The deployer only deploys; the role switch is the Safe's (it is the vaults' admin).
/// Usage: PK=<deployer key> forge script script/DeployNavPoster.s.sol --rpc-url <arbitrum rpc> [--broadcast]
contract DeployNavPoster is Script {
    address constant SAFE = 0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363; // Arbitrum Safe: DEFAULT_ADMIN_ROLE on both vaults
    address constant KEEPER = 0xC5D133296E17BA25DF0409a6C31607bf3B78e3e3; // posts GLV prices today (agent glv keeper)
    address constant GLV_A = 0xeCe61eD30a55ACd281b1D26A7e3444d6c4b72a6c;
    address constant GLV_B = 0x35974B5ee953e3D5be1217f4869e9F09e441eE20;

    function run() external {
        require(block.chainid == 42161, "Arbitrum only");
        address[] memory vaults = new address[](2);
        (vaults[0], vaults[1]) = (GLV_A, GLV_B);
        for (uint256 i; i < 2; ++i) {
            IRoles v = IRoles(vaults[i]);
            require(v.hasRole(bytes32(0), SAFE), "Safe is not the vault admin");
            require(v.hasRole(v.NAV_ROLE(), KEEPER), "keeper doesn't hold NAV_ROLE");
        }
        vm.startBroadcast(vm.envUint("PK"));
        NavPoster poster = new NavPoster(SAFE, KEEPER, vaults);
        vm.stopBroadcast();
        console2.log("NavPoster", address(poster));

        // the Safe batch (Transaction Builder: four calls, value 0)
        bytes32 role = IRoles(GLV_A).NAV_ROLE();
        console2.log("Safe batch, in this order:");
        for (uint256 i; i < 2; ++i) {
            console2.log(vaults[i]);
            console2.logBytes(abi.encodeCall(IRoles.grantRole, (role, address(poster))));
            console2.log(vaults[i]);
            console2.logBytes(abi.encodeCall(IRoles.revokeRole, (role, KEEPER)));
        }
    }
}

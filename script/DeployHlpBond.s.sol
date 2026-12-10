// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ShadowBond} from "../src/ShadowBond.sol";
import {HlpVault} from "../src/venues/HlpVault.sol";
import {SafeOf} from "./SafeOf.sol";

/// HLP bond on HyperEVM (owner 2026-11-19: "deploy the HLP bond first").
/// Deploys HlpVault (ERC-4626 over Hyperliquid HLP) + a ShadowBond on top of it, wires BOND_ROLE, and hands every
/// admin role to the HyperEVM Safe. The deployer keeps no admin role; it stays KEEPER (moves money float <-> HLP)
/// unless HLP_KEEPER is set.
///
/// Env (names only):
///   FEE_RECIPIENT  the HyperEVM CctpFeeForwarder (USDC -> CCTP -> Arbitrum SDM seeder). Deploy it first.
///   HLP_KEEPER     optional keeper address (default: the deployer).
///
/// After this: (1) activate the vault's HyperCore account by sending it >= 2 USDC on HyperCore (1 USDC is the
/// activation fee); CoreWriter actions from an unactivated account are rejected. (2) Keeper pushes the float into
/// HLP only after activation has landed in an earlier block.
contract DeployHlpBond is Script {
    address constant USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f; // HyperEVM USDC (Circle)
    address constant HLP = 0xdfc24b077bc1425AD1DEA75bCB6f8158E10Df303; // Hyperliquid HLP vault on HyperCore

    function run() external {
        require(block.chainid == 999, "HyperEVM mainnet only");
        address safe = SafeOf.safe(block.chainid);
        require(safe.code.length > 0, "SAFE has no code");
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        require(feeRecipient.code.length > 0, "FEE_RECIPIENT has no code (deploy the HyperEVM forwarder first)");
        address keeperEnv = vm.envOr("HLP_KEEPER", address(0));
        // Resume: reuse an HlpVault this deployer already created (e.g. a run that ran out of gas after it).
        address existingVault = vm.envOr("HLP_VAULT", address(0));

        vm.startBroadcast();
        address deployer = msg.sender;
        address keeper = keeperEnv == address(0) ? deployer : keeperEnv;

        HlpVault vault;
        if (existingVault != address(0)) {
            require(existingVault.code.length > 0, "HLP_VAULT has no code");
            vault = HlpVault(payable(existingVault));
            require(vault.hasRole(vault.DEFAULT_ADMIN_ROLE(), deployer), "deployer is not admin of HLP_VAULT");
            require(vault.totalSupply() == 0, "HLP_VAULT already has shares");
            require(address(vault.HLP()) == HLP && vault.asset() == USDC, "HLP_VAULT wiring mismatch");
            if (!vault.hasRole(vault.KEEPER_ROLE(), keeper)) vault.grantRole(vault.KEEPER_ROLE(), keeper);
        } else {
            vault = new HlpVault(deployer, keeper, USDC, HLP);
        }
        ShadowBond bond = new ShadowBond("Shadow HLP Bond", "sHLP", deployer, address(vault), feeRecipient, 100e6);
        vault.grantRole(vault.BOND_ROLE(), address(bond));

        // hand over: Safe becomes admin of both; deployer renounces admin
        bytes32 admin = vault.DEFAULT_ADMIN_ROLE();
        vault.grantRole(admin, safe);
        bond.grantRole(bond.PAUSER_ROLE(), safe);
        bond.grantRole(admin, safe);
        if (deployer != safe) {
            vault.renounceRole(admin, deployer);
            bond.renounceRole(admin, deployer);
        }
        vm.stopBroadcast();

        require(vault.hasRole(admin, safe) && bond.hasRole(admin, safe), "safe not admin");
        require(deployer == safe || (!vault.hasRole(admin, deployer) && !bond.hasRole(admin, deployer)), "deployer still admin");
        require(vault.hasRole(vault.BOND_ROLE(), address(bond)), "bond lacks BOND_ROLE");
        require(vault.hasRole(vault.KEEPER_ROLE(), keeper), "keeper missing");
        console.log("chain      ", block.chainid);
        console.log("HLP VAULT  ", address(vault));
        console.log("HLP BOND   ", address(bond));
        console.log("asset      ", vault.asset());
        console.log("keeper     ", keeper);
        console.log("fees  ->   ", feeRecipient);
        console.log("admin      ", safe);
    }
}

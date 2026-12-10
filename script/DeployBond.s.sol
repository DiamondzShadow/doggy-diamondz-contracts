// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ShadowBond} from "../src/ShadowBond.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeOf} from "./SafeOf.sol";
import {SparkPsmSusdsVault, IPSM3} from "../src/adapters/SparkPsmSusdsVault.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// Step 4b of the V16 rollout: bond NFTs over one ERC-4626 yield vault (no basket behind them).
///
/// Env (names only):
///   FEE_RECIPIENT   Arbitrum: the SdmSeederV4. Other chains: that chain's fee forwarder. Fees are paid in the
///                   vault's asset, so the asset must be the recipient's quote token (USDC / RH USDG).
///   VAULT           optional; defaults per chain (verified 2026-11-17):
///                     Arbitrum  Fluid fUSDC  0x1A996cb54bb95462040408C06122D45D6Cdb6096 (asset USDC)
///                     Robinhood steakUSDG    0xBeEff033F34C046626B8D0A041844C5d1A5409dd (asset USDG)
///   BOND_NAME, BOND_SYMBOL  optional; default "Shadow Bond" / "sBOND"
///   SERIES          optional; "susds" (Arbitrum only) deploys SparkPsmSusdsVault (sUSDS via Spark PSM3) as the
///                   vault, names it "Shadow Savings Bond" / "sSAVE" and sets mgmt 0.5%/yr (owner 2026-11-18).
///   MGMT_FEE_BPS    optional override of the mgmt fee for this series (contract default 200; cap 500).
///
/// Terms 30/90/180/365 days, mgmt 2%/yr capped at yield earned, 1% early exit (contract defaults).
/// Min deposit $100 in asset units. Admin + pauser → the chain's Safe; the deployer keeps no role.
contract DeployBond is Script {
    function run() external {
        address safe = SafeOf.safe(block.chainid);
        require(safe.code.length > 0, "SAFE has no code");
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        require(feeRecipient.code.length > 0, "FEE_RECIPIENT has no code (seeder / forwarder expected)");
        bool susds = keccak256(bytes(vm.envOr("SERIES", string("")))) == keccak256("susds");
        address vault = vm.envOr("VAULT", _defaultVault());
        if (susds) require(block.chainid == 42161, "SERIES=susds is Arbitrum only");
        require(susds || vault != address(0), "VAULT not set and no default for this chain");
        uint256 mgmtBps = vm.envOr("MGMT_FEE_BPS", susds ? uint256(50) : uint256(200));
        string memory name = vm.envOr("BOND_NAME", string(susds ? "Shadow Savings Bond" : "Shadow Bond"));
        string memory symbol = vm.envOr("BOND_SYMBOL", string(susds ? "sSAVE" : "sBOND"));

        vm.startBroadcast();
        address deployer = msg.sender;
        if (susds) {
            vault = address(
                new SparkPsmSusdsVault(
                    IERC20(0xaf88d065e77c8cC2239327C5EDb3A432268e5831), // USDC
                    IERC20(0xdDb46999F8891663a8F2828d25298f70416d7610), // sUSDS
                    IPSM3(0x2B05F8e1cACC6974fD79A673a341Fe1f58d27266) // Spark PSM3
                )
            );
        }
        address asset = IERC4626(vault).asset();
        uint256 minDeposit = 100 * 10 ** IERC20Metadata(asset).decimals();
        ShadowBond bond = new ShadowBond(name, symbol, deployer, vault, feeRecipient, minDeposit);
        if (mgmtBps != bond.mgmtFeeBps()) bond.setFees(mgmtBps, bond.earlyExitBps());
        bond.grantRole(bond.PAUSER_ROLE(), safe);
        bond.grantRole(bond.DEFAULT_ADMIN_ROLE(), safe);
        if (deployer != safe) bond.renounceRole(bond.DEFAULT_ADMIN_ROLE(), deployer);
        vm.stopBroadcast();

        require(bond.hasRole(bond.DEFAULT_ADMIN_ROLE(), safe), "safe not admin");
        require(deployer == safe || !bond.hasRole(bond.DEFAULT_ADMIN_ROLE(), deployer), "deployer still admin");
        console.log("chain", block.chainid);
        console.log("BOND     ", address(bond));
        console.log("vault    ", vault);
        console.log("asset    ", asset);
        console.log("minDeposit", minDeposit);
        console.log("fees  ->", feeRecipient);
        console.log("mgmtBps  ", bond.mgmtFeeBps());
    }

    function _defaultVault() internal view returns (address) {
        if (block.chainid == 42161) return 0x1A996cb54bb95462040408C06122D45D6Cdb6096;
        if (block.chainid == 4663) return 0xBeEff033F34C046626B8D0A041844C5d1A5409dd;
        return address(0);
    }
}

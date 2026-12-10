// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {IPriceOracle} from "../src/interfaces/IPriceOracle.sol";
import {SafeOf} from "./SafeOf.sol";

/// Step 4a of the V16 rollout: one ShadowBasket on the current chain.
///
/// Env (names only):
///   BASKET_NAME, BASKET_SYMBOL      e.g. "Shadow Majors", "sMAJ"
///   ORACLE                          that chain's ChainlinkPriceOracle (step 1 on Arbitrum; the forwarder's oracle elsewhere)
///   FEE_RECIPIENT                   Arbitrum: the SdmSeederV4. Other chains: that chain's fee forwarder.
///   BASKET_TOKENS                   comma-separated component list. Not stored by the deploy (components are set by
///                                   the Safe's `seed`), but checked here so a basket can't be deployed onto an oracle
///                                   that can't price it. Every one must also be priceable by FEE_RECIPIENT's oracle,
///                                   or harvested fee components can never be sold.
///   AGENT (optional)                rebalance agent wallet → REBALANCE_MANAGER_ROLE + AUCTION_LAUNCHER_ROLE only.
///
/// Fees are the owner's 2026-11-16 numbers: 2% mint, 2%/yr management. Min entry $100 (contract default).
/// Admin + pauser → the chain's Safe; the deployer keeps no role. Seeding is NOT done here: `seed` needs the
/// admin role, so the Safe seeds (it must hold the component tokens) — see deploy/README.md.
contract DeployBasket is Script {
    uint256 constant MINT_FEE_BPS = 200;
    uint256 constant TVL_FEE_BPS = 200;

    function run() external {
        address safe = SafeOf.safe(block.chainid);
        require(safe.code.length > 0, "SAFE has no code");
        string memory name = vm.envString("BASKET_NAME");
        string memory symbol = vm.envString("BASKET_SYMBOL");
        address oracle = vm.envAddress("ORACLE");
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        address[] memory toks = vm.envAddress("BASKET_TOKENS", ",");
        address agent = vm.envOr("AGENT", address(0));
        require(oracle.code.length > 0, "ORACLE has no code");
        require(feeRecipient.code.length > 0, "FEE_RECIPIENT has no code (seeder / forwarder expected)");
        require(toks.length > 0 && toks.length <= 20, "BASKET_TOKENS: 1..20 tokens");
        for (uint256 i; i < toks.length; ++i) {
            if (!IPriceOracle(oracle).hasPrice(toks[i])) {
                console.log("no oracle price for", toks[i]);
                revert("component not priceable by ORACLE - Safe must setFeed/setERC4626 first");
            }
        }

        vm.startBroadcast();
        address deployer = msg.sender;
        ShadowBasket b = new ShadowBasket(name, symbol, deployer, oracle, feeRecipient, MINT_FEE_BPS, TVL_FEE_BPS);
        if (agent != address(0)) {
            b.grantRole(b.REBALANCE_MANAGER_ROLE(), agent);
            b.grantRole(b.AUCTION_LAUNCHER_ROLE(), agent);
        }
        b.grantRole(b.PAUSER_ROLE(), safe);
        b.grantRole(b.DEFAULT_ADMIN_ROLE(), safe);
        if (deployer != safe) b.renounceRole(b.DEFAULT_ADMIN_ROLE(), deployer);
        vm.stopBroadcast();

        require(b.hasRole(b.DEFAULT_ADMIN_ROLE(), safe), "safe not admin");
        require(deployer == safe || !b.hasRole(b.DEFAULT_ADMIN_ROLE(), deployer), "deployer still admin");
        console.log("chain", block.chainid);
        console.log("BASKET   ", address(b));
        console.log("admin    ", safe);
        console.log("fees  ->", feeRecipient);
        console.log("agent    ", agent);
        console.log("next: Safe approves each component to the basket, then calls seed(tokens, amounts, shares, receiver)");
    }
}

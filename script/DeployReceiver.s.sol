// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ShadowRebalanceReceiver} from "../src/cre/ShadowRebalanceReceiver.sol";
import {SafeOf} from "./SafeOf.sol";

/// CRE rebalance receiver on Arbitrum One: admin = Arbitrum Safe, forwarder = Chainlink KeystoneForwarder.
///
/// Env (names only): WORKFLOW_OWNER (optional). Default = the Safe itself, which matches NO workflow, so the
/// receiver rejects every report (fail-closed) until the Safe calls
/// setExpectedWorkflow(<organization owner address>, <deployed workflow id>).
/// The deployer gets no role. Baskets are enabled later per basket via setPolicy + the two basket roles.
contract DeployReceiver is Script {
    // Verified on-chain 2026-11-17: typeAndVersion() = "KeystoneForwarder 1.0.0"
    address constant KEYSTONE_FORWARDER = 0xF8344CFd5c43616a4366C34E3EEE75af79a74482;

    function run() external {
        require(block.chainid == 42161, "Arbitrum One only");
        address safe = SafeOf.safe(block.chainid);
        require(safe.code.length > 0, "SAFE has no code");
        require(KEYSTONE_FORWARDER.code.length > 0, "forwarder has no code");
        address author = vm.envOr("WORKFLOW_OWNER", safe);

        vm.startBroadcast();
        ShadowRebalanceReceiver rx = new ShadowRebalanceReceiver(safe, KEYSTONE_FORWARDER, author);
        vm.stopBroadcast();

        require(rx.hasRole(rx.DEFAULT_ADMIN_ROLE(), safe) && rx.hasRole(rx.CONFIG_ROLE(), safe), "safe roles");
        require(!rx.hasRole(rx.DEFAULT_ADMIN_ROLE(), msg.sender) || msg.sender == safe, "deployer has admin");
        console.log("RECEIVER ", address(rx));
        console.log("admin    ", safe);
        console.log("forwarder", KEYSTONE_FORWARDER);
        console.log("author   ", author);
        if (author == safe) console.log("fail-closed: Safe must setExpectedWorkflow(orgOwner, workflowId) before any report is accepted");
    }
}

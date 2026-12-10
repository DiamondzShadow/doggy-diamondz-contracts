// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {AcrossFeeForwarder} from "../src/fees/FeeForwarders.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {SafeOf} from "./SafeOf.sol";

/// D1 Degen basket on Robinhood Chain (weights approved by the owner 2026-11-19, evm/config/tiers.json).
/// One run, deployer-administered until the end, then every admin role goes to the Robinhood Chain Safe:
///   1. ChainlinkPriceOracle with USDG + all 11 component feeds (no L2 sequencer feed exists on Robinhood Chain).
///   2. AcrossFeeForwarder: basket fees (USDG) → Across → Arbitrum SdmSeederV4 (same as DeployForwarder, chain 4663).
///   3. ShadowBasket "ShadowVault Degen" (svDGN): 2% mint + 2%/yr, $100 min, fees → the forwarder.
/// Not done here: seeding. `seed` needs the admin role, so the Safe buys/holds the 11 tokens at the approved
/// weights and calls seed(tokens, amounts, shares, receiver). Until then the basket cannot be minted.
contract DeployDegenBasket is Script {
    address constant ARB_SEEDER = 0x99333EF0cD07671990f7e56032A41E4494a077B2;
    address constant ARB_USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant ACROSS_SPOKE = 0xD29C85F15DF544bA632C9E25829fd29d767d7978;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant USDG_FEED = 0x61B7e5650328764B076A108EFF5fa7282a1B9aD2;
    uint16 constant MINT_FEE_BPS = 200;
    uint16 constant TVL_FEE_BPS = 200;

    struct Comp {
        string sym;
        address token;
        address feed;
        uint32 staleness;
        uint256 weightBps;
    }

    function comps() public pure returns (Comp[] memory c) {
        c = new Comp[](11);
        c[0] = Comp("GLD", 0xC9a981FEE1F9DEc688bb123ccDeCc63D0deBFC4e, 0x470A51258068043bd43dC0a56245625C9fE86eB0, 3 days, 1798);
        c[1] = Comp("META", 0xc0D6457C16Cc70d6790Dd43521C899C87ce02f35, 0x7C38C00C30BEe9378381E7B6135d7283356D71b1, 3 days, 1297);
        c[2] = Comp("NVDA", 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC, 0x379EC4f7C378F34a1B47E4F3cbeBCbAC3E8E9F15, 3 days, 1230);
        c[3] = Comp("cbBTC", 0xCEC185eB182c47d1bA1EFc84e6959e18cd620Be4, 0x0009cD492adf8167f9eEBf1293556A673530a21a, 1 days, 1038);
        c[4] = Comp("TSLA", 0x322F0929c4625eD5bAd873c95208D54E1c003b2d, 0x4A1166a659A55625345e9515b32adECea5547C38, 3 days, 916);
        c[5] = Comp("WETH", 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73, 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9, 1 days, 814);
        c[6] = Comp("SPCX", 0x4a0E65A3EcceC6dBe60AE065F2e7bb85Fae35eEa, 0xB265810950ba6c5C0Ff821c9963014a56fD8Bffb, 3 days, 751);
        c[7] = Comp("PLTR", 0x894E1EC2D74FFE5AEF8Dc8A9e84686acCB964F2A, 0x820ABedFF239034956B7A9d2F0a331f9F075eB4c, 3 days, 739);
        c[8] = Comp("COIN", 0x6330D8C3178a418788dF01a47479c0ce7CCF450b, 0xA3a468A452940B7D6b69991207B508c609a98Ef2, 3 days, 508);
        c[9] = Comp("CRCL", 0xdF0992E440dD0be65BD8439b609d6D4366bf1CB5, 0x6652eDf64bA3731C4F2D3ce821A0Fb1f1f6b482a, 3 days, 480);
        c[10] = Comp("MSTR", 0xec262a75e413fAfD0dF80480274532C79D42da09, 0x396118bdFB181e6240E74D243F266B061c0edc3D, 3 days, 429);
    }

    function run() external {
        require(block.chainid == 4663, "Robinhood Chain only");
        address safe = SafeOf.safe(block.chainid);
        require(safe.code.length > 0, "Safe has no code");
        Comp[] memory c = comps();
        uint256 sum;
        for (uint256 i; i < c.length; ++i) {
            require(c[i].token.code.length > 0 && c[i].feed.code.length > 0, c[i].sym);
            sum += c[i].weightBps;
        }
        require(sum == 10_000, "weights must sum to 100%");

        vm.startBroadcast();
        address deployer = msg.sender;

        ChainlinkPriceOracle oracle = new ChainlinkPriceOracle(deployer, address(0));
        oracle.setFeed(USDG, USDG_FEED, 1 days);
        for (uint256 i; i < c.length; ++i) oracle.setFeed(c[i].token, c[i].feed, c[i].staleness);

        AcrossFeeForwarder fwd = new AcrossFeeForwarder(deployer, USDG, address(oracle), ACROSS_SPOKE, ARB_SEEDER, ARB_USDC);
        fwd.grantRole(fwd.FORWARDER_ROLE(), safe);
        fwd.grantRole(fwd.DEFAULT_ADMIN_ROLE(), safe);

        ShadowBasket b = new ShadowBasket("ShadowVault Degen", "svDGN", deployer, address(oracle), address(fwd), MINT_FEE_BPS, TVL_FEE_BPS);
        b.grantRole(b.PAUSER_ROLE(), safe);
        b.grantRole(b.DEFAULT_ADMIN_ROLE(), safe);

        oracle.grantRole(oracle.ORACLE_ADMIN_ROLE(), safe);
        oracle.grantRole(oracle.DEFAULT_ADMIN_ROLE(), safe);
        if (deployer != safe) {
            b.renounceRole(b.DEFAULT_ADMIN_ROLE(), deployer);
            fwd.renounceRole(fwd.DEFAULT_ADMIN_ROLE(), deployer);
            oracle.renounceRole(oracle.ORACLE_ADMIN_ROLE(), deployer);
            oracle.renounceRole(oracle.DEFAULT_ADMIN_ROLE(), deployer);
        }
        vm.stopBroadcast();

        bytes32 admin = b.DEFAULT_ADMIN_ROLE();
        require(b.hasRole(admin, safe) && b.hasRole(b.PAUSER_ROLE(), safe), "basket: safe roles");
        require(fwd.hasRole(admin, safe) && oracle.hasRole(admin, safe) && oracle.hasRole(oracle.ORACLE_ADMIN_ROLE(), safe), "safe roles");
        require(
            !b.hasRole(admin, deployer) && !fwd.hasRole(admin, deployer) && !oracle.hasRole(admin, deployer)
                && !oracle.hasRole(oracle.ORACLE_ADMIN_ROLE(), deployer),
            "deployer still admin"
        );
        require(oracle.hasPrice(USDG), "USDG unpriced");
        for (uint256 i; i < c.length; ++i) {
            require(oracle.hasPrice(c[i].token), c[i].sym);
            console.log(c[i].sym, c[i].weightBps, oracle.price(c[i].token));
        }
        console.log("ORACLE    ", address(oracle));
        console.log("FORWARDER ", address(fwd));
        console.log("BASKET    ", address(b));
        console.log("admin Safe", safe);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ShadowBond} from "../src/ShadowBond.sol";
import {GlvVault} from "../src/venues/GlvVault.sol";
import {SafeOf} from "./SafeOf.sol";

/// GMX GLV bonds on Arbitrum (owner 2026-11-18: "Both"): GLV [ETH-USDC] and GLV [USDG-USDG].
/// Per pool: GlvVault (async GMX orders behind an idle USDC float) + ShadowBond, routes as fork-tested in
/// GlvVault.fork.t.sol, first GLV price set here (forceNav, admin-only), BOND_ROLE wired, every admin role to the
/// Arbitrum Safe, deployer renounced. Deployer stays KEEPER + NAV_ROLE (posts the GLV price, moves float ⇄ GLV).
///
/// Env (names only): NAV_ETH, NAV_USDG — USD per GLV, 18 dp, from GMX's own GLV valuation at run time.
contract DeployGlvBonds is Script {
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant USDG = 0x004B506865409877C9fA29bfb1ebA929984B9bbC;
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant GLV_ROUTER = 0x321EB66dD95ad33715ee615AAb8dAC6394E7b3F9;
    address constant GMX_GLV_VAULT = 0x393053B58f9678C9c28c2cE941fF6cac49C3F8f9;
    address constant GLV_ETH = 0x528A5bac7E746C9A509A1f4F6dF58A03d44279F9;
    address constant GLV_USDG = 0x4Cd5A94a30876320ac65F2e192493EE476f13866;
    address constant GM_ETH_USDC = 0x70d95587d40A2caf56bd97485aB3Eec10Bee6336; // ETH/USD [ETH-USDC]
    address constant GM_ETH_USDG = 0x6f095F58e9Eb2c583A1828202712c03962491d7e; // ETH/USD [USDG-USDG]
    address constant SWAP_USDC_USDG = 0x408E8e83d4b8Ac4BDefFDF896B49268A5FE5Ef44; // SWAP-ONLY [USDC-USDG]
    address constant FEE_RECIPIENT = 0x99333EF0cD07671990f7e56032A41E4494a077B2; // Arbitrum SDM seeder hub

    function run() external {
        require(block.chainid == 42161, "Arbitrum only");
        address safe = SafeOf.safe(block.chainid);
        require(safe.code.length > 0 && FEE_RECIPIENT.code.length > 0, "safe/fee recipient missing");
        uint256 navEth = vm.envUint("NAV_ETH");
        uint256 navUsdg = vm.envUint("NAV_USDG");
        require(navEth > 0.5e18 && navEth < 3e18 && navUsdg > 0.8e18 && navUsdg < 1.5e18, "NAV out of sane range");

        address[] memory none = new address[](0);
        address[] memory viaEth = new address[](1);
        viaEth[0] = GM_ETH_USDC;
        address[] memory viaSwap = new address[](1);
        viaSwap[0] = SWAP_USDC_USDG;

        vm.startBroadcast();
        address deployer = msg.sender;

        GlvVault ethVault = new GlvVault(deployer, deployer, USDC, GLV_ETH, GLV_ROUTER, GMX_GLV_VAULT, "ShadowVault GLV ETH", "svGLVe");
        ShadowBond ethBond = new ShadowBond("Shadow GMX ETH Bond", "sGLVE", deployer, address(ethVault), FEE_RECIPIENT, 100e6);
        // ETH-USDC: USDC is the short token; withdrawals swap the WETH leg to USDC through the same market.
        ethVault.setRoutes(GM_ETH_USDC, WETH, USDC, none, GM_ETH_USDC, viaEth, none);
        ethVault.forceNav(navEth);
        _wire(ethVault, ethBond, safe, deployer);

        GlvVault usdgVault = new GlvVault(deployer, deployer, USDC, GLV_USDG, GLV_ROUTER, GMX_GLV_VAULT, "ShadowVault GLV USDG", "svGLVg");
        ShadowBond usdgBond = new ShadowBond("Shadow GMX USDG Bond", "sGLVG", deployer, address(usdgVault), FEE_RECIPIENT, 100e6);
        // USDG: USDC ⇄ USDG through GMX's swap-only market both ways.
        usdgVault.setRoutes(GM_ETH_USDG, USDG, USDG, viaSwap, GM_ETH_USDG, viaSwap, viaSwap);
        usdgVault.forceNav(navUsdg);
        _wire(usdgVault, usdgBond, safe, deployer);
        vm.stopBroadcast();

        _check(ethVault, ethBond, safe, deployer);
        _check(usdgVault, usdgBond, safe, deployer);
        console.log("GLV ETH  VAULT", address(ethVault));
        console.log("GLV ETH  BOND ", address(ethBond));
        console.log("GLV USDG VAULT", address(usdgVault));
        console.log("GLV USDG BOND ", address(usdgBond));
        console.log("keeper + nav  ", deployer);
        console.log("admin (Safe)  ", safe);
    }

    function _wire(GlvVault v, ShadowBond b, address safe, address deployer) internal {
        bytes32 admin = v.DEFAULT_ADMIN_ROLE();
        v.grantRole(v.BOND_ROLE(), address(b));
        v.grantRole(admin, safe);
        b.grantRole(b.PAUSER_ROLE(), safe);
        b.grantRole(admin, safe);
        if (deployer != safe) {
            v.renounceRole(admin, deployer);
            b.renounceRole(admin, deployer);
        }
    }

    function _check(GlvVault v, ShadowBond b, address safe, address deployer) internal view {
        bytes32 admin = v.DEFAULT_ADMIN_ROLE();
        require(v.hasRole(admin, safe) && b.hasRole(admin, safe) && b.hasRole(b.PAUSER_ROLE(), safe), "safe not admin");
        require(!v.hasRole(admin, deployer) && !b.hasRole(admin, deployer), "deployer still admin");
        require(v.hasRole(v.BOND_ROLE(), address(b)), "bond lacks BOND_ROLE");
        require(v.hasRole(v.KEEPER_ROLE(), deployer) && v.hasRole(v.NAV_ROLE(), deployer), "keeper/nav missing");
        require(v.navFresh() && v.depositMarket() != address(0), "nav/routes not set");
        require(address(b.VAULT()) == address(v) && b.feeRecipient() == FEE_RECIPIENT, "bond wiring");
    }
}

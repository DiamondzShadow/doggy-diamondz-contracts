// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {MockERC20, MockFeed} from "../test/mocks/Mocks.sol";

/// LOCAL ANVIL ONLY — deploys a mock 3-token basket so the rebalance agent can be exercised end to end.
contract LocalDemo is Script {
    function run() external {
        require(block.chainid == 31337, "local anvil only");
        address agent = vm.envAddress("AGENT");
        vm.startBroadcast();
        address admin = msg.sender;
        MockERC20 weth = new MockERC20("WETH", 18);
        MockERC20 wbtc = new MockERC20("WBTC", 8);
        MockERC20 usdc = new MockERC20("USDC", 6);
        ChainlinkPriceOracle o = new ChainlinkPriceOracle(admin, address(0));
        o.setFeed(address(weth), address(new MockFeed(8, 3000e8)), 1 days);
        o.setFeed(address(wbtc), address(new MockFeed(8, 100_000e8)), 1 days);
        o.setFeed(address(usdc), address(new MockFeed(8, 1e8)), 1 days);
        ShadowBasket b = new ShadowBasket("Shadow Majors", "sMAJ", admin, address(o), admin, 200, 200);
        b.grantRole(b.REBALANCE_MANAGER_ROLE(), agent);
        b.grantRole(b.AUCTION_LAUNCHER_ROLE(), agent);
        weth.mint(admin, 10e18);
        wbtc.mint(admin, 1e8);
        usdc.mint(admin, 100_000e6);
        weth.approve(address(b), type(uint256).max);
        wbtc.approve(address(b), type(uint256).max);
        usdc.approve(address(b), type(uint256).max);
        address[] memory t = new address[](3);
        t[0] = address(weth);
        t[1] = address(wbtc);
        t[2] = address(usdc);
        uint256[] memory a = new uint256[](3);
        a[0] = 2e18; // $6000  (60%)
        a[1] = 0.01e8; // $1000 (10%)
        a[2] = 3000e6; // $3000 (30%)
        b.seed(t, a, 10_000e18, admin);
        vm.stopBroadcast();
        console.log("BASKET", address(b));
        console.log("WETH", address(weth));
        console.log("WBTC", address(wbtc));
        console.log("USDC", address(usdc));
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

interface ISdm {
    function owner() external view returns (address);
    function grantMintRole(address) external;
    function setMaxSupply(uint256) external;
}

/// Read-only fork check (nothing is sent). Before 12-19 the deployer (token owner) could add a minter and mint with
/// no CCIP message, and raise the Arbitrum cap. After the 12-19 ownership move, only 2-of-3 Safes can.
/// Run: forge test --match-path test/SdmMintPower.fork.t.sol -vv
contract SdmMintPowerFork is Test {
    address constant DEPLOYER = 0xC5D133296E17BA25DF0409a6C31607bf3B78e3e3;

    function _check(string memory rpc, address sdm, address safe, bool hasSetMax) internal {
        vm.createSelectFork(rpc);
        assertEq(ISdm(sdm).owner(), safe, "token owned by the 2-of-3 Safe");
        vm.prank(DEPLOYER);
        vm.expectRevert();
        ISdm(sdm).grantMintRole(address(0xBEEF));
        if (hasSetMax) {
            vm.prank(DEPLOYER);
            vm.expectRevert();
            ISdm(sdm).setMaxSupply(10_000_000_000e18);
        }
    }

    function test_arb_deployerCantMint() public {
        _check("https://arb1.arbitrum.io/rpc", 0x602b869eEf1C9F0487F31776bad8Af3C4A173394, 0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363, true);
    }

    function test_base_deployerCantMint() public {
        _check("https://mainnet.base.org", 0x64F5a84b57C8BEa114e4a9afB6BD23001A3702f0, 0xf0e09Bc074e36086f40787F8A02F1895F429342A, false);
    }

    function test_rh_deployerCantMint() public {
        _check("https://rpc.mainnet.chain.robinhood.com", 0x764A7cfe40984180c55554D9A1Cfb341D1BD0CF3, 0x6A9edB61177cD3fEc4D7Ff4FA096527C6f168f35, false);
    }
}

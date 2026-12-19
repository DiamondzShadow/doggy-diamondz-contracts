// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ProjectBondFactory} from "../src/ProjectBondFactory.sol";
import {BondParams} from "../src/BondTypes.sol";

interface ILockz { function setFeeExempt(address, bool) external; }

/// LOCAL ANVIL FORK ONLY (anvil --fork-url <arbitrum> --auto-impersonate): deploys the factory and opens the SDM
/// pilot bond from the impersonated Arb Safe so the Dex page can be checked against real contracts. Never run on mainnet.
contract LocalPilot is Script {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    address constant SDM = 0x602b869eEf1C9F0487F31776bad8Af3C4A173394;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant PM = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address constant POSM = 0xd88F38F930b7952f2DB2432Cb002E7abbF3dD869;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant LOCKZ = 0x492ECCaD3FA51d0B0725A25F0DD8d26535d61455;
    address constant SAFE = 0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363;
    address constant SEEDER = 0x99333EF0cD07671990f7e56032A41E4494a077B2;

    function run() external {
        require(block.chainid == 42161 && address(SAFE).code.length > 0, "fork only");
        require(vm.envOr("LOCAL_FORK_OK", uint256(0)) == 1, "set LOCAL_FORK_OK=1: anvil fork only");
        uint256 signerPk = 0x5D3;
        vm.startBroadcast(0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266); // anvil account 0
        ProjectBondFactory f = new ProjectBondFactory(SAFE, USDC, PM, POSM, PERMIT2, LOCKZ, vm.addr(signerPk), SAFE, SEEDER, 200, 50, 5e6);
        vm.stopBroadcast();

        PoolKey memory key = PoolKey(Currency.wrap(SDM), Currency.wrap(USDC), 20000, 400, IHooks(address(0)));
        (uint160 s,,,) = IPoolManager(PM).getSlot0(key.toId());
        uint256 spot = Math.mulDiv(Math.mulDiv(s, s, 1 << 96), 1e36, 1 << 96);
        uint256 start = (spot * 95) / 100;
        BondParams memory p = BondParams({
            token: SDM, project: SAFE, capacity: 750_000e18, poolSide: 500_000e18, walletCap: 75_000e18,
            startPrice: start, floorPrice: (start * 85) / 95, decayBpsPerDay: 20, bumpBps: 500, lpBps: 6000, earnBps: 0,
            release: 30 days, duration: 11 days, lockDuration: 365 days, earnTerm: 0, poolFee: 20000, tickSpacing: 400,
            maxDiscountBps: 800,maxPerHourBps: 1_000
        });
        uint256 dl = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 ss) = vm.sign(signerPk, f.openDigest(p, 1, dl));

        vm.startBroadcast(SAFE);
        ILockz(LOCKZ).setFeeExempt(address(f), true);
        IERC20(SDM).approve(address(f), type(uint256).max);
        address bond = f.open(p, 1, dl, abi.encodePacked(r, ss, v));
        vm.stopBroadcast();
        console2.log("FACTORY", address(f));
        console2.log("BOND", bond);
    }
}

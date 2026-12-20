// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ProjectBondFactory} from "../src/ProjectBondFactory.sol";
import {BondParams} from "../src/BondTypes.sol";

/// Read-only: the SDM pilot terms at today's pool price, and the digest the listing signer signs. Sends nothing.
contract PilotTerms is Script {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    address constant SDM = 0x602b869eEf1C9F0487F31776bad8Af3C4A173394;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant PM = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address constant SAFE = 0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363;
    ProjectBondFactory constant F = ProjectBondFactory(0x27b55bf37A428cc44e31Ff9D14D86dED015C1c09);

    function terms() public view returns (BondParams memory p, uint256 spot) {
        PoolKey memory key = PoolKey(Currency.wrap(SDM), Currency.wrap(USDC), 20000, 400, IHooks(address(0)));
        (uint160 s,,,) = IPoolManager(PM).getSlot0(key.toId());
        spot = Math.mulDiv(Math.mulDiv(s, s, 1 << 96), 1e36, 1 << 96);
        uint256 start = (spot * 95) / 100;
        p = BondParams({
            token: SDM, project: SAFE, capacity: 750_000e18, poolSide: 500_000e18, walletCap: 75_000e18,
            startPrice: start, floorPrice: (spot * 85) / 100, decayBpsPerDay: 20, bumpBps: 500, lpBps: 6000, earnBps: 0,
            release: 30 days, duration: 11 days, lockDuration: 365 days, earnTerm: 0, poolFee: 20000, tickSpacing: 400,
            maxDiscountBps: 800,maxPerHourBps: 1_000,hooks: address(0)
        });
    }

    function run() external view {
        uint256 deadline = vm.envUint("DEADLINE");
        (BondParams memory p, uint256 spot) = terms();
        console2.log("SPOT", spot);
        console2.log("START", p.startPrice);
        console2.log("FLOOR", p.floorPrice);
        console2.log("DEADLINE", deadline);
        console2.logBytes32(F.openDigest(p, 1, deadline));
        console2.log("CONFIGHASH");
        console2.logBytes32(F.configHash());
    }
}

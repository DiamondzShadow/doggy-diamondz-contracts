// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ProjectBondFactory} from "../../src/ProjectBondFactory.sol";
import {BondParams} from "../../src/BondTypes.sol";
import {MockPoolManager, MockPosm} from "../Mocks.sol";

/// Checks openDigest against a field-by-field EIP-712 encoding (what viem/ethers produce), incl. int24 sign extension.
contract ReviewEip712Test is Test {
    function test_digestMatchesFieldByFieldEncoding() public {
        ProjectBondFactory f = new ProjectBondFactory(
            address(1), address(2), address(new MockPoolManager()), address(new MockPosm()), address(4), address(5),
            address(6), address(7), address(8), 200, 50, 5e6
        );
        BondParams memory p = BondParams({
            token: address(0x1111),
            project: address(0x2222),
            capacity: 750_000e18,
            poolSide: 400_000e18,
            walletCap: 75_000e18,
            startPrice: 6600e18,
            floorPrice: 5916e18,
            decayBpsPerDay: 20,
            bumpBps: 2000,
            lpBps: 6000,
            earnBps: 1000,
            release: 30 days,
            duration: 11 days,
            lockDuration: 365 days,
            earnTerm: 90 days,
            poolFee: 20000,
            tickSpacing: -400, // negative only to exercise sign extension
            maxDiscountBps: 800,maxPerHourBps: 1_000,hooks: address(0)
        });
        bytes memory a = abi.encode(
            f.OPEN_TYPEHASH(), p.token, p.project, uint256(p.capacity), uint256(p.poolSide), uint256(p.walletCap),
            p.startPrice, p.floorPrice, uint256(p.decayBpsPerDay), uint256(p.bumpBps), uint256(p.lpBps),
            uint256(p.earnBps), uint256(p.release), uint256(p.duration), uint256(p.lockDuration), uint256(p.earnTerm),
            uint256(p.poolFee), int256(p.tickSpacing), uint256(p.maxDiscountBps), uint256(p.maxPerHourBps), p.hooks, f.configHash(), uint256(9), uint256(123)
        );
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("Doggy Diamondz Bonds"),
                keccak256("1"),
                block.chainid,
                address(f)
            )
        );
        bytes32 want = keccak256(abi.encodePacked("\x19\x01", domain, keccak256(a)));
        assertEq(f.openDigest(p, 9, 123), want);
    }
}

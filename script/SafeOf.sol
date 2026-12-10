// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {VmSafe} from "forge-std/Vm.sol";

/// Per-chain admin Safes (same-looking addresses are NOT interchangeable across chains).
/// 🚨 Arbitrum, HyperEVM and Robinhood are 1-of-1 deployer-owned as of 2026-11-16 — add owners before real money.
/// Chains whose Safe is not pinned here yet read an env override (`BASE_SAFE`, `ARC_SAFE`) so a deploy can
/// never silently fall back to the wrong chain's Safe. Pin the constant as soon as the Safe exists.
library SafeOf {
    VmSafe private constant VM = VmSafe(address(uint160(uint256(keccak256("hevm cheat code")))));

    function safe(uint256 chainId) internal view returns (address) {
        if (chainId == 42161) return 0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363; // Arbitrum
        if (chainId == 137) return 0xdF46A5083C01C82b2e70fF97E9cf27fC80000851; // Polygon (1-of-2)
        if (chainId == 999) return 0x6052C6559eD5e5CbE74Ac0D42205Ad4A1CFBEd43; // HyperEVM
        if (chainId == 4663) return 0x6A9edB61177cD3fEc4D7Ff4FA096527C6f168f35; // Robinhood Chain
        if (chainId == 8453) return _fromEnv("BASE_SAFE"); // Base — not created yet
        if (chainId == 5042) return _fromEnv("ARC_SAFE"); // Arc — owner-created 0xe516045CF4D1e880C6d0b4872153595485Ef4218
        revert("no Safe for this chain");
    }

    function _fromEnv(string memory key) private view returns (address a) {
        a = VM.envOr(key, address(0));
        require(a != address(0), string.concat(key, " not set - create the Safe on this chain first"));
    }
}

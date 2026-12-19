// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @dev Uniswap v4 PositionManager (v4-periphery), the parts used here.
interface IV4PositionManager {
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
    function nextTokenId() external view returns (uint256);
}

/// @dev Uniswap Permit2, the part used here.
interface IPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

/// @dev Doggy Diamondz Lockz factory, the part used here.
interface ILockzFactory {
    function createPositionLock(address positionManager, uint256 tokenId, address owner, uint64 unlockTime)
        external
        payable
        returns (address lock);
}

/// @dev Doggy Diamondz ShadowBond (V16), the parts used here.
interface IShadowBond {
    function ASSET() external view returns (address);
    function minDeposit() external view returns (uint256);
    function isTerm(uint64 term) external view returns (bool);
    function paused() external view returns (bool);
    function issue(uint256 amount, uint64 term, address to) external returns (uint256 id);
}

/// @dev Safe, the part used here.
interface ISafeThreshold {
    function getThreshold() external view returns (uint256);
}

/// @dev What a bond asks its factory.
interface IProjectBondFactory {
    function hasRole(bytes32 role, address account) external view returns (bool);
    function bondClosed(address token) external;
    function lockPosition(uint256 tokenId, address owner, uint64 unlockTime) external returns (address lock);
    function referenceOf(address token) external view returns (uint256 price, uint64 updatedAt);
}

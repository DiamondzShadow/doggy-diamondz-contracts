// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ShadowBasket} from "./ShadowBasket.sol";

/// @title ShadowBasketDeployer
/// @notice Holds the ShadowBasket creation code so ShadowBasketFactory does not have to.
///
/// `new ShadowBasket(...)` inlines the basket's entire initcode into whatever contract contains it.
/// With that line inside the factory, the factory compiled to 28,513 bytes of runtime code and could
/// not be deployed at all (EIP-170 caps a contract at 24,576). Moving the one line here keeps the
/// basket's initcode in its own contract and brings the factory back under the limit.
///
/// `deploy` is deliberately permissionless and adds no privilege: the caller names the basket's
/// `admin`, which is exactly what calling `new ShadowBasket(...)` directly would already let anyone
/// do. A basket made here is not seeded and is not in the factory's registry, so only the factory's
/// own path produces a basket this protocol recognises. This contract holds no funds and no roles.
contract ShadowBasketDeployer {
    /// @notice Deploy a bare ShadowBasket whose DEFAULT_ADMIN_ROLE is `admin` (the factory, when
    ///         called from `createBasket`, for the length of that one transaction).
    function deploy(
        string calldata name_,
        string calldata symbol_,
        address admin,
        address oracle_,
        address feeRecipient_,
        uint256 mintFeeBps_,
        uint256 tvlFeeBps_
    ) external returns (address) {
        return address(
            new ShadowBasket(name_, symbol_, admin, oracle_, feeRecipient_, mintFeeBps_, tvlFeeBps_)
        );
    }
}

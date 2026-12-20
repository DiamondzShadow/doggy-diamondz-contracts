// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice What a project asks for when it opens a bond. Signed by the listing signer, checked by the factory.
/// @dev All fields are value types, so `abi.encode(TYPEHASH, params, nonce, deadline)` is the EIP-712 struct encoding.
///      Prices are quote-token raw units per ONE WHOLE project token, scaled by 1e18.
struct BondParams {
    address token; //          the project's token being sold
    address project; //        the project's Safe: opens, closes early, gets the treasury share, owns the LP lock
    uint128 capacity; //       tokens for sale
    uint128 poolSide; //       extra tokens held for the liquidity side (0 when lpBps == 0)
    uint128 walletCap; //      most tokens one receiving wallet can buy
    uint256 startPrice; //     opening price
    uint256 floorPrice; //     the price never goes under this
    uint16 decayBpsPerDay; //  price drift down per day while nobody buys
    uint16 bumpBps; //         price rise for buying the whole capacity
    uint16 lpBps; //           share of the net quote that becomes locked liquidity
    uint16 earnBps; //         share of the net quote that goes into a ShadowBond for the project
    uint32 release; //         seconds over which each buy is released
    uint32 duration; //        seconds the bond is open
    uint32 lockDuration; //    seconds the liquidity stays locked in Lockz
    uint64 earnTerm; //        ShadowBond term for the earning share
    uint24 poolFee; //         the token/quote Uniswap v4 pool (hooks must be zero)
    int24 tickSpacing;
    uint16 maxDiscountBps; //  the price never sits more than this under the pool's price (e.g. 800 = 8%)
    uint16 maxPerHourBps; //   at most this share of capacity sells in any clock hour (e.g. 1000 = 10%)
    address hooks; //          the pool's v4 hook: zero, or one the factory allows (e.g. Doggy Diamondz Launch's fee hook)
}

/// @notice Set by the factory at open and fixed for the life of the bond.
struct BondConfig {
    address quote;
    address poolManager;
    address posm;
    address permit2;
    address earnBond;
    address feeSafe;
    address feeBuyback;
    uint16 feeSafeBps;
    uint16 feeBuybackBps;
    uint128 minBuy;
}

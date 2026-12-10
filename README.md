# Doggy Diamondz Vault contracts

The smart contracts behind [Doggy Diamondz Vault](https://vault.diamondz.one): tokenized baskets of crypto, stocks and
gold, the zapper that buys into them in one transaction, bonds, price oracles, the Chainlink CRE rebalance receiver and
the venue vaults. Solidity 0.8.24, Foundry, MIT.

Every deployed contract is verified on its block explorer, and every address is listed in the
[contract addresses page](https://github.com/DiamondzShadow/doggy-diamondz-docs/blob/main/contract-addresses.md).
Each chain's contracts are administered by that chain's Safe multisig.

## Build and test

```sh
git clone --recurse-submodules https://github.com/DiamondzShadow/doggy-diamondz-contracts.git
cd doggy-diamondz-contracts
forge build
forge test --no-match-path "test/*.fork.t.sol"            # 107 tests, including the ShadowBasket invariant suite
forge test --match-path "test/*.fork.t.sol" --fork-url $RPC   # 16 suites against live Arbitrum, Base and Robinhood Chain state
FOUNDRY_PROFILE=hyper forge test --match-path "test/HlpVault*" # HyperEVM vault, needs solc 0.8.28
```

## Contracts

2,777 non-comment, non-blank lines.

| Area | File | Lines | What it does |
|---|---|---|---|
| Baskets | `ShadowBasket.sol` | 539 | ERC-20 basket of weighted tokens: deposits, redemptions, Dutch-auction rebalances, rewards |
| | `ShadowBasketFactory.sol`, `ShadowBasketDeployer.sol` | 209 | Deploys baskets with the platform's rules |
| | `ShadowZapper.sol` | 125 | One-transaction buy and sell of a basket from USDC or ETH |
| Rebalancing | `cre/ShadowRebalanceReceiver.sol` | 168 | Takes rebalance reports from a Chainlink CRE workflow |
| | `cre/ShadowRatchetMarks.sol` | 130 | Ratchet floors that lock in gains |
| | `gift/GiftEthRebalancer.sol` | 125 | On-chain rebalancer for the gift market |
| Prices | `oracle/ChainlinkPriceOracle.sol` | 155 | Chainlink feeds with staleness and pause checks |
| | `oracle/PoolPriceFeed.sol` | 183 | Uniswap pool prices for tokens with no Chainlink feed |
| Bonds and yield | `ShadowBond.sol` | 133 | Fixed-term bonds |
| | `adapters/SparkPsmSusdsVault.sol` | 63 | sUSDS through Spark's PSM |
| | `venues/GlvVault.sol` | 374 | GMX GLV vault |
| | `venues/HlpVault.sol` | 137 | Hyperliquid HLP vault on HyperEVM |
| | `SdmSeederV4.sol` | 161 | Seeds SDM liquidity on Uniswap v4 |
| Fees | `fees/FeeForwarders.sol`, `fees/DutchSales.sol`, `fees/PartnerFeeCollector.sol` | 269 | Fee routing to the Safe, fee-token sales, partner fees |
| | `interfaces/IPriceOracle.sol` | 6 | |

`script/` holds the deploy scripts; they read keys and RPC URLs from the environment and contain none.
`config/` holds the basket tiers and fee settings the scripts deploy.

## Security

Report a vulnerability to the security contact in each contract's header.

This repository is a snapshot of the contracts in the private development repository at `ccebb1c`.

# Doggy Diamondz Vault contracts

The smart contracts behind [Doggy Diamondz Vault](https://vault.diamondz.one): tokenized baskets of crypto, stocks and
gold, the zapper that buys into them in one transaction, bonds, price oracles, the Chainlink CRE rebalance receiver and
the venue vaults. Solidity 0.8.24, Foundry, MIT.

Every deployed contract is verified on its block explorer, and every address is listed in the
[contract addresses page](https://github.com/DiamondzShadow/doggy-diamondz-docs/blob/main/contract-addresses.md).

## Build and test

```sh
git clone --recurse-submodules https://github.com/DiamondzShadow/doggy-diamondz-contracts.git
cd doggy-diamondz-contracts
forge build
forge test --no-match-path "test/*.fork.t.sol"                # 107 tests, including the ShadowBasket invariant suite
forge test --match-path "test/*.fork.t.sol" --fork-url $RPC   # 15 suites against live Arbitrum, Base, Robinhood Chain and Arc state
FOUNDRY_PROFILE=hyper forge test --match-path "test/HlpVault*" # HyperEVM vault, needs solc 0.8.28
```

## Audit scope

2,777 non-comment, non-blank lines: everything in `src/`.

| Area | File | Lines | What it does |
|---|---|---|---|
| Baskets | `ShadowBasket.sol` | 539 | ERC-20 basket share: in-kind mint and redeem, Chainlink-floored Dutch-auction rebalances, TVL fee, reward claims |
| | `ShadowBasketFactory.sol` | 192 | Permissionless basket creation; hands admin to the protocol Safe in the same transaction |
| | `ShadowBasketDeployer.sol` | 17 | Holds the basket creation code for the factory |
| | `ShadowZapper.sol` | 125 | One-transaction cash in and out of a basket with USDC or USDG; swaps happen outside the basket |
| Rebalancing | `cre/ShadowRebalanceReceiver.sol` | 168 | Takes signed Chainlink CRE rebalance reports; holds the basket's rebalance roles |
| | `cre/ShadowRatchetMarks.sol` | 130 | On-chain memory of the ratchet rule (best share price since re-arm, trend) for a CRE workflow |
| | `gift/GiftEthRebalancer.sol` | 125 | Re-derives the gift market's ETH prices from its USDC prices and Chainlink ETH/USD |
| Prices | `oracle/ChainlinkPriceOracle.sol` | 155 | Chainlink feeds, ERC-4626 shares and GMX market tokens, with staleness and sequencer checks |
| | `oracle/PoolPriceFeed.sol` | 183 | Uniswap pool price (V3 TWAP, V4 median of recorded ticks) for tokens with no Chainlink feed |
| | `interfaces/IPriceOracle.sol` | 6 | The oracle interface baskets read |
| Bonds and yield | `ShadowBond.sol` | 133 | Fixed-term bond NFTs over one ERC-4626 yield vault; fees capped at the yield earned |
| | `venues/GlvVault.sol` | 374 | ERC-4626 over GMX V2 GLV on Arbitrum, USDC in and out |
| | `venues/HlpVault.sol` | 137 | ERC-4626 over Hyperliquid HLP on HyperEVM, through an idle USDC float |
| | `adapters/SparkPsmSusdsVault.sol` | 63 | ERC-4626 holding sUSDS through Spark PSM3 (marked "evaluation" in its header) |
| Fees | `SdmSeederV4.sol` | 161 | Turns fees into locked SDM liquidity on a Uniswap v4 pool, inside a price band the Safe sets |
| | `fees/DutchSales.sol` | 122 | Shared fee harvest and Chainlink-floored Dutch sales of fee tokens |
| | `fees/FeeForwarders.sol` | 123 | Sends fees from other chains to the Arbitrum seeder through CCTP V2 or Across |
| | `fees/PartnerFeeCollector.sol` | 24 | Pays and tags an integration partner's fee inside a zapper transaction |

**Out of scope:** OpenZeppelin, Uniswap v4-periphery, forge-std and hyper-evm-lib (in `lib/`); the deploy scripts in
`script/` and the settings in `config/`; the protocols the contracts call (Chainlink, Uniswap, GMX, Hyperliquid,
Morpho, Fluid, Spark, Circle CCTP, Across); and the off-chain keepers, agent and CRE workflow code.

## Trust model

- **The Safe** (a multisig per chain) holds `DEFAULT_ADMIN_ROLE` on every contract it administers. On a basket it can
  change the oracle, set fees up to fixed caps (mint fee at most 5%, TVL fee at most 10% a year), set the fee recipient
  and the minimum mint, unpause, and allowlist exact reward-claim calls. It cannot allowlist token approve or transfer
  functions, and it has no function that moves a basket's tokens out.
- **Holders** can always redeem. Redeem is in-kind, never paused, and reads no oracle, keeper or auction state; a
  component whose transfer reverts can be skipped so the rest still comes out.
- **Basket outflows** happen only through `redeem` and auction `bid`. There is no rescue, sweep or arbitrary call.
- **Rebalancing:** `REBALANCE_MANAGER_ROLE` sets target weights and `AUCTION_LAUNCHER_ROLE` opens Dutch auctions.
  Anyone may fill an auction, but never below the Chainlink fair price minus the basket's maximum discount, checked
  at open and again at every fill. On rebalanced baskets these roles are held by `ShadowRebalanceReceiver`, which
  accepts reports only from the configured Chainlink forwarder, workflow owner and workflow id. Reports must be fresh,
  newer than the last one, and inside the Safe's per-basket bounds (token allowlist, weight bounds, auction caps,
  minimum interval).
- **Basket creators** using the factory never hold admin. Their chosen agent gets only the two rebalancing roles, and
  cannot change the oracle or the fees.
- **Pausers** (`PAUSER_ROLE`) can stop minting and auctions. Only the Safe can unpause.
- **The zapper** holds nothing between transactions. It only calls routers the Safe allowlists, with exact approvals
  reset to zero after each swap. Users bound their own slippage with `shares` on the way in and `minOut` on the way out.
- **Keepers** (`KEEPER_ROLE`) move money between a venue vault and its venue and never take custody: `push` and `pull`
  on the GLV vault, whose orders carry minimum outputs floored on-chain from the vault's value; `push`, `unwind`,
  `perpToSpot` and `sweep` on the HLP vault, which keep the money inside the vault's own HyperEVM and HyperCore
  accounts. `POKER_ROLE` records Uniswap V4 ticks for `PoolPriceFeed`, at most once per
  interval; the feed uses the median.
- **Fees** go to the seeder on Arbitrum. The CCTP forwarder's destination is fixed, so anyone may trigger it. The
  Across forwarder (Robinhood Chain) needs `FORWARDER_ROLE`, and its output is floored on-chain at the amount minus
  the maximum bridge fee; if no relayer fills, Across refunds the forwarder.
  Seeded liquidity is locked: the seeder has no function that removes liquidity or moves the position NFT.
- **The oracle** reverts on stale feeds, a down L2 sequencer or its grace period. It never prices a token at 0.

## Properties the tests check

The invariant suite (`test/ShadowBasket.invariant.t.sol`) runs random mints, redeems, rebalances, auctions, bids,
price moves and time warps, and checks after every step:

- A holder can always redeem.
- Mint and redeem rounding always favors the basket: backing per share never drops.
- Auctions never fill below the oracle fair price minus the maximum discount.
- The only outflows are redeem and bid: balances reconcile exactly with tracked flows.

The unit and fuzz tests check:

- **Baskets:** mint is pro-rata and rounds up; a mint below the minimum, or after the basket changed, reverts; mint
  slippage limits hold; a mint-and-redeem round trip never profits; redeem works while paused and with no oracle; a
  blocked token can be skipped on redeem; the TVL fee accrues; stale prices and the sequencer grace period revert.
- **Auctions:** the floor is enforced at open; auction size is capped; a bid reverts when the oracle moves up; expired
  auctions need the role to reopen; several auctions run and fill independently; a token can't be sold twice, or
  bought and sold at once; new targets close every auction; a sold-out component is removed.
- **Rewards:** claims need the role and an allowlisted selector; token approve and transfer selectors are refused;
  a claim reverts if any component leaves; a reward with no price is refused; rewards become components and are
  auctioned into the targets.
- **Factory:** a new basket seeds at $1 and hands admin to the Safe; the creator can't touch the oracle or fees;
  weights must match the deposit and sum to 100%; unpriced, dust and duplicate tokens are refused; the factory keeps
  nothing; a pause stops creation and only the admin can pause.
- **Zapper:** approvals of the vault through the zapper and other granting calls are refused; the partner fee is
  exact, capped at 1%, can't pull from another wallet, and counts against the deposit; `minOut` binds after the fee.
- **CRE receiver:** only the forwarder, the expected workflow author and the pinned workflow id are accepted; stale,
  future and replayed reports are refused; the minimum interval, weight bounds, weight sum and token allowlist hold;
  caps come from the Safe's policy, never the report; the basket's own floor still applies.
- **Ratchet marks:** the mark starts at the on-chain share price, only climbs while the trend is unchanged, and a
  re-arm resets it to today's price; only the forwarder and the expected workflow can report; only the Safe administers.
- **Bonds:** $100 minimum; only listed terms; the fee is capped at the yield and never eats principal at maturity;
  early exit pays the penalty; a transferred bond pays its new owner; redeem works while paused; bonds are isolated;
  payout plus fee always equals the gross (fuzz).

The fork tests run the same contracts against live chain state: baskets of stocks, gold and GMX tokens, the factory,
the zapper's swap routes, the fee forwarders, the seeder, the GLV, HLP and sUSDS vaults, pool price feeds and the gift
rebalancer.

## Security

Report a vulnerability to di0zchain@diamondzshadow.net. Nine of the eighteen files also name it in a
`@custom:security-contact` tag. The other nine (`ShadowBasketFactory`, `ShadowBasketDeployer`,
`ShadowRebalanceReceiver`, `ShadowRatchetMarks`, `ChainlinkPriceOracle`, `DutchSales`, `FeeForwarders`,
`SparkPsmSusdsVault` and `IPriceOracle`) were deployed without the tag; adding it now would stop their source
matching the verified on-chain code, so it will be added when each is next deployed.

This repository is a snapshot of the contracts in the private development repository at `ccebb1c`.

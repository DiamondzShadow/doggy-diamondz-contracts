# Doggy Diamondz Vault contracts

The smart contracts behind [Doggy Diamondz Vault](https://vault.diamondz.one): tokenized baskets of crypto, stocks and
gold, the zapper that buys into them in one transaction, bonds, price oracles, the Chainlink CRE rebalance receiver and
the venue vaults. Solidity 0.8.24, Foundry, MIT.

Every deployed contract is verified on its block explorer, and every address is listed in the
[contract addresses page](https://github.com/DiamondzShadow/doggy-diamondz-docs/blob/main/contract-addresses.md).

## Deployments

Every address below holds the contract named, checked on chain on 2026-12-10. Each chain's contracts are administered by
that chain's Safe multisig.

### Base

Admin Safe [`0xA7A09aF8a58E248a33a7f43deC7f1983ba82921E`](https://basescan.org/address/0xA7A09aF8a58E248a33a7f43deC7f1983ba82921E)

| Contract | What it is | Address |
|---|---|---|
| `ShadowBasket` | Blue-Chip Shield (sBCS): Coinbase stock tokens, gold and dollar yield | [`0xab6C7DaC175Aa2c7E0E6465fdAA25069a3dAEa05`](https://basescan.org/address/0xab6C7DaC175Aa2c7E0E6465fdAA25069a3dAEa05) |
| `ShadowBasket` | Big Tech Balanced (sBTB): Coinbase stock tokens, Bitcoin, gold and dollar yield | [`0x00B5CF11d18E9Bd1cC78683a83E722b11265ED15`](https://basescan.org/address/0x00B5CF11d18E9Bd1cC78683a83E722b11265ED15) |
| `ShadowBasket` | AI Build-out (sAIB): Microsoft, Google, Amazon, Meta, Nvidia, AMD and Palantir stock tokens, gold and dollar yield | [`0xE25b2F45e31e67712F9fb8C3b42ae3a1138D86bd`](https://basescan.org/address/0xE25b2F45e31e67712F9fb8C3b42ae3a1138D86bd) |
| `ShadowBasket` | Stock Frontier (sSFR): Apple, Nvidia, Tesla, Palantir and AMD stock tokens, Bitcoin and gold | [`0xA5e7696E02f4366B79722e9F4D21c1E8eb3F1b95`](https://basescan.org/address/0xA5e7696E02f4366B79722e9F4D21c1E8eb3F1b95) |
| `ShadowBasket` | Base Growth (sBASE) | [`0xFD5250DEBe7F35ad74d921565eE2bB818c1e45F4`](https://basescan.org/address/0xFD5250DEBe7F35ad74d921565eE2bB818c1e45F4) |
| `ShadowBasket` | Majors (sMAJR) | [`0x262354001dF2e8b659a0D951fF6315c24E7BFbDD`](https://basescan.org/address/0x262354001dF2e8b659a0D951fF6315c24E7BFbDD) |
| `ShadowBasket` | Cycle (sCYCL) | [`0x6ab0146A6266189037854c36EcafA1f8A7f54ebd`](https://basescan.org/address/0x6ab0146A6266189037854c36EcafA1f8A7f54ebd) |
| `ShadowZapper` | One-transaction USDC in and out | [`0x39d3A53b43E4F24fFD7Bd225Dc38641Dc63b5928`](https://basescan.org/address/0x39d3A53b43E4F24fFD7Bd225Dc38641Dc63b5928) |
| `ChainlinkPriceOracle` | Prices every basket holding, including the Coinbase stock feeds | [`0x92C562ca63298d56ebd7e62652C53c6487D6b9b8`](https://basescan.org/address/0x92C562ca63298d56ebd7e62652C53c6487D6b9b8) |
| `ShadowBasketFactory` | Permissionless basket creation | [`0x2e537E5Ba83ac92B941A5b827f15436009c369eD`](https://basescan.org/address/0x2e537E5Ba83ac92B941A5b827f15436009c369eD) |
| `ShadowBasketDeployer` | Holds the basket creation code for the factory | [`0x7bb91Cdf976CBC835eff8Fa57a2bc18987382135`](https://basescan.org/address/0x7bb91Cdf976CBC835eff8Fa57a2bc18987382135) |
| `ShadowRatchetMarks` | Ratchet memory for the Chainlink CRE workflow | [`0xa20391ba380141181681db9999D67199Cd2eF313`](https://basescan.org/address/0xa20391ba380141181681db9999D67199Cd2eF313) |
| `CctpFeeForwarder` | Sends Base fees to the Arbitrum seeder over CCTP V2 | [`0xa915cB676a5E46757b5B2c90b532828636efda2D`](https://basescan.org/address/0xa915cB676a5E46757b5B2c90b532828636efda2D) |
| `PartnerFeeCollector` | Integration partner fees (same address on Base, Arbitrum and Robinhood Chain) | [`0x5F2B10C64C621F5781f953e08e8d70a243589e23`](https://basescan.org/address/0x5F2B10C64C621F5781f953e08e8d70a243589e23) |

Replaced on Base, listed for the record: the first `ShadowZapper`
[`0x89e34d602ac7189b29dA63dDc2032Ed6BF51C394`](https://basescan.org/address/0x89e34d602ac7189b29dA63dDc2032Ed6BF51C394) and the first `ShadowBasketFactory`
[`0xE88cbbbF752d5b7c44994A353AA8BaA77a020D54`](https://basescan.org/address/0xE88cbbbF752d5b7c44994A353AA8BaA77a020D54). The vault site uses the addresses above.

### Arbitrum One

Admin Safe [`0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363`](https://arbiscan.io/address/0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363)

| Contract | What it is | Address |
|---|---|---|
| `ShadowBasket` | Global Shield | [`0xC98600A61a1231ed9CD17e0A76cA906c41ABf103`](https://arbiscan.io/address/0xC98600A61a1231ed9CD17e0A76cA906c41ABf103) |
| `ShadowBasket` | Global Growth | [`0xe5A8B910B0fEC5EC65569eca442d20e062233e03`](https://arbiscan.io/address/0xe5A8B910B0fEC5EC65569eca442d20e062233e03) |
| `ShadowZapper` | One-transaction USDC in and out | [`0xD002e22c2875A814eEC4A966Ad2794A3CfB558b9`](https://arbiscan.io/address/0xD002e22c2875A814eEC4A966Ad2794A3CfB558b9) |
| `ChainlinkPriceOracle` | Basket prices | [`0x35267De02649F20d3455878919Ab36417eA5EF57`](https://arbiscan.io/address/0x35267De02649F20d3455878919Ab36417eA5EF57) |
| `ShadowBasketFactory` | Permissionless basket creation | [`0xb3f442B8ca0De5e7FEDA29b8B69297372711069E`](https://arbiscan.io/address/0xb3f442B8ca0De5e7FEDA29b8B69297372711069E) |
| `ShadowRebalanceReceiver` | Chainlink CRE rebalance reports | [`0x0a190a2A874A72011844BcFce4F6492204343209`](https://arbiscan.io/address/0x0a190a2A874A72011844BcFce4F6492204343209) |
| `ShadowRatchetMarks` | Ratchet memory for the Chainlink CRE workflow | [`0x7EFe68b08d0D32AA58604F2365d16f38Fd6F76b5`](https://arbiscan.io/address/0x7EFe68b08d0D32AA58604F2365d16f38Fd6F76b5) |
| `ShadowBond` | GMX ETH bond (sGLVE) | [`0xaa0Fb7De8a0f199fb7c4B3d420C531d7918CF0b2`](https://arbiscan.io/address/0xaa0Fb7De8a0f199fb7c4B3d420C531d7918CF0b2) |
| `ShadowBond` | GMX USDG bond (sGLVG) | [`0xF58c21729397268cFc4308652521ab139885fb34`](https://arbiscan.io/address/0xF58c21729397268cFc4308652521ab139885fb34) |
| `ShadowBond` | Savings bond (sSAVE) | [`0xd2F63C8ce8c368E771FEC8aCDf5F9C3a82F6525C`](https://arbiscan.io/address/0xd2F63C8ce8c368E771FEC8aCDf5F9C3a82F6525C) |
| `GlvVault` | GLV [ETH-USDC] vault | [`0xeCe61eD30a55ACd281b1D26A7e3444d6c4b72a6c`](https://arbiscan.io/address/0xeCe61eD30a55ACd281b1D26A7e3444d6c4b72a6c) |
| `GlvVault` | GLV [USDG] vault | [`0x35974B5ee953e3D5be1217f4869e9F09e441eE20`](https://arbiscan.io/address/0x35974B5ee953e3D5be1217f4869e9F09e441eE20) |
| `NavPoster` | Rate limit on both GLV vaults' price posts (holds their `NAV_ROLE`) | [`0x3ea39a880059fe9d30C9D7fcEb5a30f06CFAA043`](https://arbiscan.io/address/0x3ea39a880059fe9d30C9D7fcEb5a30f06CFAA043) |
| `SparkPsmSusdsVault` | sUSDS vault for the savings bond | [`0xfc434eA3C303dC36549B1d05Ed4b9D6efF534e9B`](https://arbiscan.io/address/0xfc434eA3C303dC36549B1d05Ed4b9D6efF534e9B) |
| `SdmSeederV4` | Turns fees from every chain into locked SDM liquidity | [`0x99333EF0cD07671990f7e56032A41E4494a077B2`](https://arbiscan.io/address/0x99333EF0cD07671990f7e56032A41E4494a077B2) |
| `GiftEthRebalancer` | Gift market ETH prices from Chainlink | [`0xe4868Af84e039EdaA00C10A4E14bac1852f879Eb`](https://arbiscan.io/address/0xe4868Af84e039EdaA00C10A4E14bac1852f879Eb) |
| `PartnerFeeCollector` | Integration partner fees | [`0x5F2B10C64C621F5781f953e08e8d70a243589e23`](https://arbiscan.io/address/0x5F2B10C64C621F5781f953e08e8d70a243589e23) |
| `ProjectBondFactory` (v3) | Bonds for projects: one bond per token; never sells above market; unlocked pool share goes back to buyers; Doggy Diamondz Launch pools ([`bonds/`](bonds/)) | [`0xcB8FB9B550B5D68f3273A0B854Dc5D9A01564331`](https://arbiscan.io/address/0xcB8FB9B550B5D68f3273A0B854Dc5D9A01564331) |
| `ProjectBondFactory` (v2) | The SDM pilot bond's factory ([`bonds/`](bonds/)) | [`0x27b55bf37A428cc44e31Ff9D14D86dED015C1c09`](https://arbiscan.io/address/0x27b55bf37A428cc44e31Ff9D14D86dED015C1c09) |
| `ProjectBond` | SDM bond (pilot), a clone of [`0x9e1cCCe0eaa60Ae3589D77D08E4A9b4318d86a64`](https://arbiscan.io/address/0x9e1cCCe0eaa60Ae3589D77D08E4A9b4318d86a64) | [`0xf5E6B438128fde95749664e63598B30235298687`](https://arbiscan.io/address/0xf5E6B438128fde95749664e63598B30235298687) |

Robinhood Chain and HyperEVM addresses are on the
[contract addresses page](https://github.com/DiamondzShadow/doggy-diamondz-docs/blob/main/contract-addresses.md).

## Build and test

```sh
git clone --recurse-submodules https://github.com/DiamondzShadow/doggy-diamondz-contracts.git
cd doggy-diamondz-contracts
forge build
forge test --no-match-path "test/*.fork.t.sol"                # 117 tests, including the ShadowBasket invariant suite
forge test --match-path "test/*.fork.t.sol" --fork-url $RPC   # 15 suites against live Arbitrum, Base, Robinhood Chain and Arc state
FOUNDRY_PROFILE=hyper forge test --match-path "test/HlpVault*" # HyperEVM vault, needs solc 0.8.28
(cd bonds && forge test --no-match-path "test/*.fork.t.sol")  # Bonds for projects (Solidity 0.8.28, its own OpenZeppelin 5.4.0)
```

## Audit scope

2,877 non-comment, non-blank lines: everything in `src/`.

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
| | `venues/NavPoster.sol` | 91 | Sits in front of the GLV vaults' `NAV_ROLE`: at most 5% total move per 24-hour window, 15 minutes between posts |
| | `venues/HlpVault.sol` | 146 | ERC-4626 over Hyperliquid HLP on HyperEVM, through an idle USDC float |
| | `adapters/SparkPsmSusdsVault.sol` | 63 | ERC-4626 holding sUSDS through Spark PSM3 (marked "evaluation" in its header) |
| Fees | `SdmSeederV4.sol` | 161 | Turns fees into locked SDM liquidity on a Uniswap v4 pool, inside a price band the Safe sets |
| | `fees/DutchSales.sol` | 122 | Shared fee harvest and Chainlink-floored Dutch sales of fee tokens |
| | `fees/FeeForwarders.sol` | 123 | Sends fees from other chains to the Arbitrum seeder through CCTP V2 or Across |
| | `fees/PartnerFeeCollector.sol` | 24 | Pays and tags an integration partner's fee inside a zapper transaction |

**Out of scope:** OpenZeppelin, Uniswap v4-periphery, forge-std and hyper-evm-lib (in `lib/`); the deploy scripts in
`script/` and the settings in `config/`; the protocols the contracts call (Chainlink, Uniswap, GMX, Hyperliquid,
Morpho, Fluid, Spark, Circle CCTP, Across); and the off-chain keepers, agent and CRE workflow code.

## Trust model

- **The Safe** (one per chain) holds `DEFAULT_ADMIN_ROLE` on every contract it administers. On a basket it can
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
- **GLV prices** are posted through `NavPoster`, the only `NAV_ROLE` holder on both GLV vaults. It caps the total
  move at 5% per 24-hour window (the Safe can raise that to at most 10%) with at least 15 minutes between posts, so
  repeated posts cannot walk the price. Larger moves need the Safe's `forceNav`.
- **Keepers** (`KEEPER_ROLE`) move money between a venue vault and its venue and never take custody: `push` and `pull`
  on the GLV vault, whose orders carry minimum outputs floored on-chain from the vault's value; `push`, `unwind`,
  `perpToSpot` and `sweep` on the HLP vault, which keep the money inside the vault's own HyperEVM and HyperCore
  accounts. During a move the HLP vault's value is floored at its live value from when the move window opened; a
  move inside an open window keeps that floor, and a window closes at most 40 blocks after it opened, so a keeper
  cannot hold an old value in place after an HLP loss. The HyperEVM vault
  `0x6891b0862ca1Cb7E06805AD2039f234A1718dEBc` and its bond `0xB6f3aAe8aEeE63E516a20C818b1795E2518BfBf4` (deployed
  2026-12-14) run this rule. `POKER_ROLE` records Uniswap V4 ticks for `PoolPriceFeed`, at most once per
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

Report a vulnerability to di0zchain@diamondzshadow.net. Nine of the nineteen files also name it in a
`@custom:security-contact` tag. The other ten (`NavPoster`, `ShadowBasketFactory`, `ShadowBasketDeployer`,
`ShadowRebalanceReceiver`, `ShadowRatchetMarks`, `ChainlinkPriceOracle`, `DutchSales`, `FeeForwarders`,
`SparkPsmSusdsVault` and `IPriceOracle`) were deployed without the tag; adding it now would stop their source
matching the verified on-chain code, so it will be added when each is next deployed.

This repository is a snapshot of the contracts in the private development repository at `ccebb1c`.

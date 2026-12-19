# Doggy Diamondz Bonds for projects

A project sells some of its own token through a bond. Buyers pay USDC, get the token a little under market, and
receive it every day over a fixed release. The project's dollars go into its own Uniswap pool as locked liquidity
(through [Lockz](https://lockz.diamondz.one)), to its Safe, and optionally into a Doggy Diamondz yield bond. Nothing is
sold on the chart.

Buy page: `https://dex.diamondz.one/bonds/<chainId>/<bond address>`. Solidity 0.8.28, Foundry, MIT.

## Deployed (Arbitrum One)

| Contract | What it is | Address |
|---|---|---|
| `ProjectBondFactory` | Opens one bond per token with terms our listing signer approved; holds the keeper's reference price | [`0x27b55bf37A428cc44e31Ff9D14D86dED015C1c09`](https://arbiscan.io/address/0x27b55bf37A428cc44e31Ff9D14D86dED015C1c09) |
| `ProjectBond` (implementation) | The code every bond is a clone of | [`0x9e1cCCe0eaa60Ae3589D77D08E4A9b4318d86a64`](https://arbiscan.io/address/0x9e1cCCe0eaa60Ae3589D77D08E4A9b4318d86a64) |
| `ProjectBond` | SDM bond (pilot): 750,000 SDM, 30-day release | [`0xf5E6B438128fde95749664e63598B30235298687`](https://arbiscan.io/address/0xf5E6B438128fde95749664e63598B30235298687) |

Both contracts are verified on Arbiscan and on Sourcify (exact match). The factory's admin and pauser is the Arbitrum
2-of-3 Safe [`0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363`](https://arbiscan.io/address/0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363);
the deployer holds no role. The keeper role belongs to
[`0x40D1A10509819dB0581200f3DD98bEA894EB7662`](https://arbiscan.io/address/0x40D1A10509819dB0581200f3DD98bEA894EB7662).
The deploy receipt is in `deployments/arbitrum-factory-v2.json`.

## How the price works

The bond's price is the higher of two lines:

- **The curve.** A sequential Dutch auction: it drifts down `decayBpsPerDay` a day while nobody buys, never goes under
  the project's `floorPrice`, and each buy moves it up by `bumpBps × amount / capacity`.
- **The market line.** `maxDiscountBps` under the higher of the token's live Uniswap v4 pool price and the keeper's
  reference price, raised by `bumpBps × sold / capacity` so it climbs as the bond sells.

A buy pays the midpoint of that price across its own size. The keeper's reference is the highest post across the
current and previous clock hours; the keeper posts a median of the pool every 10 minutes (`keeper/price-keeper.mjs`).

Buys are refused when:

- the keeper's last post is more than 45 minutes old;
- the pool sits more than `maxDiscountBps` under the reference (a pool pushed down can't cheapen the bond);
- the buy comes from inside a Uniswap v4 unlock (a swap callback);
- more than `maxPerHourBps` of the bond would sell in the current clock hour;
- the buyer's `to` address would pass `walletCap`.

Claims never pause. Each release NFT pays out linearly to whoever holds it.

## Who can do what

| Role | Can do |
|---|---|
| Project (its Safe, 2 owners or more) | Open a bond with signed terms, close early, receive its share, own the liquidity lock, pause new buys |
| Buyer | Buy, claim, transfer or sell the release NFT |
| Listing signer | Sign approved terms (EIP-712). The signature covers the factory's fee and earning-bond settings, so changing them voids it |
| Keeper | Post the reference price; run the liquidity step only while the pool is within ±5% of the average price paid |
| Chain Safe | Fees (capped at 5%), recipients, signer, earning bond, clearing a stuck reference high, pausing new buys |
| Anyone | Close a bond after it ends or sells out |

Nobody can move tokens held by a bond except buyer releases, unsold tokens going back to the project at close, and the
liquidity step. On-chain limits: at most 5% of supply per bond, release 14–365 days, open 3–30 days, wallet cap ≤ 10% of
the bond, market line 1–20% under, one open bond per token, no fee-on-transfer tokens.

## Tests

```bash
git submodule update --init --recursive
cd bonds
forge test --no-match-path 'test/*.fork.t.sol'           # unit + the security review suites
ARB_RPC=https://arb1.arbitrum.io/rpc forge test --match-path test/ProjectBondFork.t.sol   # against Arbitrum
```

`test/review*/` hold the exploit tests from four independent security reviews. Each attack they found is now refused,
and each test proves it.

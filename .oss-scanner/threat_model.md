# Threat model

## What this project does and where untrusted input enters
- Solidity contracts (Foundry) that hold user funds: ShadowBasket index tokens, ShadowZapper (USDC in/out), ShadowBond NFTs over
  ERC-4626 venue vaults (GlvVault, HlpVault, SparkPsmSusdsVault), price oracles, fee contracts, and the Chainlink CRE receivers.
- Untrusted: any caller of `mint`, `redeem`, `bid`, `accrueFees`, `zapIn`, `zapOut`, `issue`, bond `redeem`, `createBasket`,
  `collect`, permissionless fee harvesting and forwarding, and any token or router the caller can choose within the allowlists.
- Trusted but bounded: each chain's Safe (DEFAULT_ADMIN_ROLE) and the keepers (REBALANCE_MANAGER, AUCTION_LAUNCHER, KEEPER,
  FORWARDER, POKER roles). The README's Trust model lists what each role must NOT be able to do; any way for a role to exceed
  those bounds is in scope.
- Chainlink feeds, ERC-4626 `convertToAssets`, GMX and Hyperliquid are external dependencies; report where our handling of a
  stale, zero or manipulated value breaks an invariant.

## Components that matter most / least
- Most: `src/ShadowBasket.sol` (holdings, redeem, auctions), `src/ShadowZapper.sol`, `src/ShadowBond.sol`, `src/venues/*`,
  `src/oracle/*`, `src/cre/ShadowRebalanceReceiver.sol`, `src/ShadowBasketFactory.sol`.
- Less: `src/fees/*`, `src/gift/*`, `src/SdmSeederV4.sol` (protocol fees, not user principal) — still in scope.
- Out of scope: `lib/` (OpenZeppelin, Uniswap, forge-std, hyper-evm-lib), `script/`, `config/`, `test/`.

## How to exercise it
- `forge test --offline --no-match-path "test/*.fork.t.sol"` runs 107 unit, fuzz and invariant tests.
- `test/ShadowBasket.invariant.t.sol` encodes the core invariants: a holder can always redeem; backing per share never drops;
  auctions never fill below oracle fair minus the maximum discount; the only outflows are redeem and bid.
- `test/mocks/Mocks.sol` has mock tokens and price feeds for writing new tests offline.

## How you rate severity
- Critical: theft or permanent loss of user funds (basket holdings, bond principal, in-flight zap funds) by an untrusted caller,
  or permanently blocking redeem (basket or bond) for holders.
- High: a keeper or creator role taking value beyond its documented bounds; breaking an invariant above; minting shares
  without paying the pro-rata components; an auction filling below the oracle floor.
- Medium: temporary denial of mint, redeem or bond exit; fee accounting errors that move value between holders and the fee
  recipient; mispricing that needs an external dependency to misbehave.
- Low: rounding dust, gas griefing, event or view inaccuracies.

## Anything to leave alone
- The Safe holding admin roles is a known centralization point; report admin-only paths only if they break a documented bound
  (fee caps, "no function moves basket tokens out", "creator never holds admin").
- Do not report stray tokens sent directly to ShadowZapper being sweepable: the zapper holds nothing between transactions by design.

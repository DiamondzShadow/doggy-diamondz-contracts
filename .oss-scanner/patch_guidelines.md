# How we would like patches made

## Size and scope of a fix
- As narrow as possible: change only the faulty function and keep storage layout and public interfaces unchanged. These
  contracts are deployed and non-upgradeable, so a patch is a reference for the next version, not a hot fix.

## Code style
- Solidity 0.8.24, `forge fmt`. Comments only where the code is not obvious; NatSpec on public functions in the existing style.

## Tests
- Add a regression test next to the closest existing file in `test/` (for example `test/ShadowBasket.t.sol`), using the mocks
  in `test/mocks/Mocks.sol`. It must fail before the patch and pass after, offline.

## Branch and commit message
- Against `main`; subject line `Contract: what changed`.

# How we would like reports written

## Layout
- Title: one line naming the contract, the function and the outcome.
- Severity, using the scale in threat_model.md.
- Impact: who loses what, in which deployed situation (plain English, two or three sentences).
- Root cause: the exact lines and why the check is missing or wrong.
- Reproducer: a Foundry test (offline, using test/mocks) that shows the impact; include the assertion that fails.
- Suggested fix: the smallest change, plus the invariant it restores.

## Tone and length
- Short and factual; no speculation beyond what the reproducer shows. Under one page when possible.

## Facts to state
- Which roles (if any) the attacker needs, and whether the issue needs an external dependency (Chainlink, GMX, Hyperliquid,
  Morpho) to misbehave.

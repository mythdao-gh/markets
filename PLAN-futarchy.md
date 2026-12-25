# Futarchy in markets

A decision made by comparing two conditional markets built from the existing
`Event`/`OutcomeToken`/`Resolver`/`CreditsRegistry`/`EventFactory` stack. No new
market primitive; no change to `Resolver`'s economics.

## The decision

One proposal, two `Event`s over the same underlying with the **same
`resolutionBlock` T**, each with 2 outcomes (`0 = GOOD`, `1 = BAD`):

- `passEvent`: "if the proposal passes, will the metric be ≥ threshold at T?"
- `failEvent`: "if the proposal fails, will the metric be ≥ threshold at T?"

Implied odds come from the outcome tokens' **real supplies**, which are frozen at
T because `Event.deposit` closes there:

```text
p_good(market) = realSupply(GOOD) / (realSupply(GOOD) + realSupply(BAD))
```

**Pass iff `p_good(pass) > p_good(fail)`**, compared by cross-multiplication in
integers:

```text
passGood * failTotal > failGood * passTotal
```

## Guards

- **`minPool`** on each market: `realSupply(GOOD) + realSupply(BAD)` must reach
  it, or the verdict is `Undecided`. A thin market must not decide.
- `Undecided` is **terminal** — `Event.deposit` closes at T, so a thin market
  cannot be topped up once the decision is possible. Fund before T.
- Deposits are real underlying: moving a market costs capital and loses to
  arbitrage. That is the incentive, not a guarantee; `minPool` is the floor
  below which arbitrage is not worth it.

## Lifecycle

```text
FutarchyFactory.create(params)
  → EventFactory.createEvent ×2 (beacon-proxied, pinned impls)
  → new FutarchyDecision(Config{passEvent, failEvent, T, minPool, target, value, data})

after T:  decide()  — permissionless; records pass/fail (or Undecided), emits Decided
          execute() — once, only after a pass; performs the single configured call
```

`decide()` is separated from `execute()` so the verdict is observable even if the
target call reverts. `execute()` performs the configured `(target, value, data)`
call exactly once, with a reentrancy-safe ordering (`executed = true` first).

## Where the payout comes from

1. **Bounty decided by market** (the vetting case): the decision's `target` is an
   escrow/payee; pass ⇒ the contributor is paid. Fund the decision before
   `execute()`.
2. **Ownership decided by market** (the governance case): `execute()` is the only
   outflow path, so an `Ownable`/beacon owner (or an `sc` `GovernanceAuthority`
   governor slot) can be pointed at a decision that performs the ownership change.
   No `sc` code change: a governor is an address.

## Tests

`test/Futarchy.t.sol` — 11 tests: pass, fail, `Undecided` (thin market, terminal),
odds frozen at T, decide before T rejected, no double decide, execute pays once /
rejected when failed / rejected before decision, one-sided deposit moving the odds
(and costing capital), factory wiring (two events, same underlying and T).

`forge test` → 41 tests pass (30 existing + 11 new); `forge build --sizes` →
`FutarchyDecision` 5,817 B, `FutarchyFactory` 11,414 B (both under 16 KiB).

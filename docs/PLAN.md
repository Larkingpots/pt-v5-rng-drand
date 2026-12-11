# PoolTogether V5 drand RNG: Development, Deployment and Testing Plan

Oct 21, 2026

## Overview

The work runs in six phases, each gated on the one before, except that the testnet run can overlap the audit. Mainnet deployment waits for both. The design itself is fixed in the companion document, *PoolTogether V5 drand RNG: Specification*.

| Phase | Delivers | Gate to move on |
| --- | --- | --- |
| 1. Development | `RngDrand`, deploy configs and scripts, draw bot | Code complete; unit tests pass |
| 2. Testing | Unit, invariant, fork and integration test suites | Every test in the matrix passes, including fork tests on all six chains |
| 3. Audit | Audit report on `RngDrand` and `BLS2.sol` | Every finding fixed or accepted in writing; fixes re-tested |
| 4. Testnet run | Sepolia, then Arbitrum Sepolia and Base Sepolia, 4-hour draws | Pass criteria met for 1–2 weeks with no missed or wrong draw |
| 5. Mainnet deployment | New pool stack on six chains | Every chain passes the post-deploy checks |
| 6. Migration | Announcements, app pointed at new vaults | Users informed with shutdown dates; old pools left to time out |

Durations are not fixed yet. The audit's length depends on the firm chosen, and the testnet run is 1–2 weeks once started.

## At a glance

```text
Roadmap: mainnet waits for both the audit and the testnet run

  1. Development        RngDrand, deploy scripts, draw bot
        │  gate: code complete, unit tests pass
  2. Testing            unit, integration, invariant, fork, bot tests
        │  gate: full test matrix passes
        ├──────────────────────────────┐
  3. Audit                       4. Testnet run
     RngDrand and BLS2.sol          Sepolia, then Arbitrum + Base Sepolia
        │                              │ (runs alongside the audit)
        ├──────────────────────────────┘
        │  gate: audit closed + testnet passes
  5. Mainnet deployment  one chain at a time, Ethereum last
        │  gate: first draw awarded per chain
  6. Migration          announcements; users move to new vaults
```

The testnet run starts once testing passes and runs alongside the audit; mainnet starts only when both are done.

## Repositories and deliverables

One new repository holds the contract; three existing GenerationSoftware repositories are forked and changed.

| Repository | Status | Changes |
| --- | --- | --- |
| `pt-v5-rng-drand` | **New**, modelled on [pt-v5-rng-witnet](https://github.com/GenerationSoftware/pt-v5-rng-witnet) | `src/RngDrand.sol`; [randa-mu/bls-solidity](https://github.com/randa-mu/bls-solidity) as a library pinned to one commit; unit, invariant and fork tests; Foundry |
| [pt-v5-mainnet](https://github.com/GenerationSoftware/pt-v5-mainnet) | Fork | New RNG type `drand` in `DeployPrizePool.s.sol`; deploy order changed so `RngDrand` comes after PrizePool; new Ethereum settings; new start times on every chain; Scroll config removed |
| [pt-v5-testnet](https://github.com/GenerationSoftware/pt-v5-testnet) | Fork | New `sepolia.json`; Arbitrum Sepolia and Base Sepolia switched to `drand`; one extra Sepolia config with Ethereum's mainnet settings |
| [pt-v5-autotasks-monorepo](https://github.com/GenerationSoftware/pt-v5-autotasks-monorepo) | Fork | `packages/draw-auction` gains a drand path (fetch beacon, `fulfillAndFinishDraw`) and a no-profit mode for our own bot |

Extending the existing `draw-auction` bot, rather than writing a separate one, means third-party operators get drand support from the same package they already run.

**Why the deploy order changes.** The current script creates the RNG first, then PrizePool, then DrawManager. `RngDrand` needs the PrizePool address in its constructor, so the new order is PrizePool → `RngDrand` → DrawManager → `setDrawManager`. No precomputed addresses are needed.

## Phase 1: Development

Phase 1 produces the contract, the deploy changes and the bot, each built against the specification. It's done when every task below is ticked and the unit tests pass.

### `RngDrand` contract

- [x] Create `pt-v5-rng-drand`; pin `bls-solidity` to one reviewed commit; pin `pt-v5-draw-manager` and `pt-v5-prize-pool` to the versions `pt-v5-mainnet` deploys
- [x] Constants: quicknet public key, genesis time 1692803367, period 3, hash-to-curve domain
- [x] Constructor: `prizePool`, `roundDelay`, check round and signature; revert with `BeaconCheckFailed` on failure
- [x] `requestRandomNumber`: draw ID from PrizePool, round from close time + delay, one packed storage slot
- [x] `startDraw` wrapper
- [x] `fulfill`: early return for a stored round (no event, no state change), 48-byte length check, decompression, hash-to-curve, pairing check requiring both `pairingSuccess` and `callSuccess` (named in `verifySingle`'s order), `sha256(signature)` stored once
- [x] `fulfillAndFinishDraw` wrapper
- [x] IRng functions, with `isRequestFailed` returning false
- [x] `roundAt` and `targetRound` views; events and errors as specified
- [x] NatSpec on every external function

### Deploy configs and scripts

- [ ] `pt-v5-mainnet`: add the `drand` RNG type and reorder the deploy (PrizePool → `RngDrand` → DrawManager → `setDrawManager`)
- [ ] Pick a check round and signature for the constructor and store them in each config
- [ ] Ethereum config: `draw_period_seconds` 1209600, `grand_prize_period_draws` 13, `draw_timeout` 10
- [ ] Every chain: `rng.type` = `drand`, `round_delay` 120, a new `first_draw_starts_at` aligned to the TWAB period offset
- [ ] Remove `scroll.json` from the mainnet deploy set
- [ ] `pt-v5-testnet`: add `sepolia.json`; switch Arbitrum Sepolia and Base Sepolia to `drand`; add the Sepolia pool with Ethereum mainnet settings
- [ ] A post-deploy check script that reads every setting back from the chain and compares it with the config (used in phases 4 and 5)

### Draw bot

- [ ] `draw-auction` package: detect a `drand` RNG and use `RngDrand.startDraw`
- [ ] Compute the target round, wait for its publish time, fetch the signature from drand's HTTP API with a second relay as backup
- [ ] Call `fulfillAndFinishDraw`; skip when `canFinishDraw()` is already false
- [ ] No-profit mode: act regardless of reward; a gas price cap per chain
- [ ] Alerts: failed transaction, drand API unreachable, low balance, draw near expiry
- [ ] Config per chain: RPC URL, `RngDrand` and DrawManager addresses, reward recipient, gas cap, drand endpoints

## Phase 2: Testing

Phase 2 is done when every row of the matrix below passes, including the fork tests on all six mainnets and three testnets. Unit, integration and invariant tests run in CI with no network. Fork tests and full deploy dry runs need RPC endpoints, so they run on a developer machine or in GitHub Actions with RPC URLs stored as secrets.

**Test vectors.** Real quicknet rounds and signatures fetched from drand's API, stored as fixtures in the repo.

### Unit tests (`RngDrand` alone)

| Test | Proves |
| --- | --- |
| Several real rounds verify and store `sha256(signature)` | Verification matches drand |
| A signature posted with the wrong round reverts | Round and signature are bound |
| A tampered signature reverts | No forged values |
| The non-canonical variant (x + p) of a valid signature reverts with `InvalidSignature` specifically | One accepted encoding per round |
| 47-, 49- and 96-byte signatures revert; the infinity and uncompressed flags revert (with the library's own errors) | Strict input format |
| Posting a stored round again, with a valid or a junk signature, succeeds with no event and no state change | Values can't be overwritten |
| `requestRandomNumber` before the draw closes reverts | No early requests |
| Target round equals `roundAt(close + 120)` for many close times, including exact round boundaries | Round binding is correct |
| A repeated request keeps the round and updates only the block | Re-requests can't change outcomes |
| `isRequestFailed` is false in every state; `randomNumber` reverts before fulfilment; unknown requests revert | IRng behaviour |
| Constructor: a valid check passes; an invalid check reverts with `BeaconCheckFailed`; with the precompiles absent it reverts (any revert) | Deploy-time safety |

### Integration tests (real DrawManager and PrizePool, pinned versions)

| Test | Proves |
| --- | --- |
| Full cycle: `startDraw` → `fulfill` → `finishDraw`, and the same via `fulfillAndFinishDraw` | The whole loop works with unmodified contracts |
| Beacon posted before `startDraw` | Order doesn't matter |
| `startDraw` called after the round is already public | Same round, same outcome |
| Beacon never posted: the finish auction expires and the next draw is awarded with rolled-over contributions | Missed draws are safe |
| A second `startDraw` for the same draw reverts | The retry path is unreachable |
| Several draws skipped; the next request uses the latest closed draw | Draw ID keying survives gaps |
| No awards for `drawTimeout` draws shuts the pool down; deposits and `withdrawShutdownBalance` still work | Failure returns funds |
| PrizePool and DrawManager deploy with Ethereum's settings (14 days, 13, 10) | Constructor and TWAB alignment accept them |

### Invariant and fuzz tests

- [x] Under any sequence of requests and fulfilments by any accounts, a draw's random number never changes once set
- [x] A draw's round never depends on who calls or when
- [x] `isRequestFailed` is always false
- [x] `roundAt` is correct and non-decreasing for any timestamp after genesis

### Fork tests (each mainnet and testnet)

- [x] The constructor's beacon check passes, which confirms EIP-2537 on that chain. It must run on the chain's own node (`eth_call` of the creation code), not in Foundry's local EVM: a Foundry fork takes its precompiles from `evm_version` in `foundry.toml`, so a fork alone proves nothing about the chain
- [x] Recent real rounds verify on the chain's node (`eth_call` with `RngDrand`'s code placed by state override)
- [ ] The full deploy script runs end to end on the fork, and the post-deploy check script passes
- [ ] Gas report per chain for `requestRandomNumber`, `fulfill` and `fulfillAndFinishDraw` (`fulfill` and the deploy done, from node estimates; the other two need a deployed PrizePool and DrawManager, so they come from the testnet run)

### Bot tests (local chain, mocked drand API)

- [ ] Normal path: start, wait for the round, fetch, finish
- [ ] Primary drand endpoint down: the bot falls back to the relay
- [ ] Another bot finished first: the bot skips without sending
- [ ] Gas price above the cap: the bot alerts instead of sending

## Phase 3: Audit

The audit covers the only new on-chain code: `RngDrand` and the unaudited `BLS2.sol` it depends on. Mainnet deployment waits for it.

**In scope**

- `RngDrand.sol`
- `BLS2.sol` from `bls-solidity`, at the pinned commit, including point decompression and hash-to-curve
- The `drand` changes to `DeployPrizePool.s.sol` (deploy order, constructor arguments), as a separate follow-up review once they are written. The first audit covers `RngDrand.sol` and `BLS2.sol`

**Out of scope:** DrawManager, PrizePool, PrizeVault and the other unchanged contracts, which are redeployed byte-for-byte from audited versions. The bot is off-chain and can't affect outcomes.

**Questions the auditors must answer explicitly**

1. Can any input other than the draw's close time affect which round a draw uses?
2. Can any encoding other than the canonical one verify for a round, giving a different `sha256(signature)`?
3. Can DrawManager's retry path be reached?
4. Can a stored value be overwritten or replaced?
5. Does a missing or failing precompile ever lead to acceptance rather than a revert?
6. Is `BLS2.sol` correct for quicknet's scheme (`bls-unchained-g1-rfc9380`): subgroup checks, hash-to-curve, decompression, pairing inputs?
7. Does `RngDrand` read `verifySingle`'s `(pairingSuccess, callSuccess)` in the right order and require both? drand's `QuicknetRegistry` demo names them the other way round.

**Notes for the auditors:** `BLS2`'s own reverts (missing compressed flag, infinity flag, failed `modexp`) surface unwrapped, by design (specification decision 15). `fulfill` returns early for a stored round without verifying (decision 16). The constant `P_PLUS_ONE_SLASH_2` holds (p + 1) / 4, which is the correct exponent despite the name.

**Inputs given to the auditors:** the specification, this plan, the test suite with coverage report, the fork-test results, and the pinned commits.

**Exit criteria:** every finding is fixed or accepted in writing with a reason; every fix has a test; the full test matrix passes again. Any code change after the audit goes back to the auditors before mainnet.

**Open:** which audit firm, and its timeline and cost.

## Phase 4: Testnet run

The testnet run proves the whole system with real drand beacons over many draws: first on Sepolia, then on Arbitrum Sepolia and Base Sepolia. It can start as soon as Phase 2 passes, alongside the audit. If audit fixes change the code, the testnets are redeployed and run again before mainnet.

### Stage A: Ethereum Sepolia

- [ ] Deploy the testnet stack with 4-hour draws (6 a day), using the repo's mock tokens and mock yield vaults
- [ ] Deploy a second prize pool with Ethereum's mainnet settings (14 days, 13, 10). Deployment alone is the test; it doesn't need to draw
- [ ] Run the post-deploy check script on both
- [ ] Run our draw bot in no-profit mode
- [ ] Fund prizes by donating prize tokens (`donatePrizeTokens`) or through the liquidation bots
- [ ] Run until at least 30 consecutive draws (5 days) pass the criteria below

### Stage B: Arbitrum Sepolia and Base Sepolia

- [ ] Same deployment, 4-hour draws, started once Stage A meets its criteria
- [ ] Run for 1–2 weeks: 40–80 draws per chain

### Drills, on every testnet

- [ ] Stop the bot so one draw misses its finish auction; confirm the next draw awards the rolled-over contributions
- [ ] Post the beacon before `startDraw`
- [ ] Call `startDraw` after the round is already published
- [ ] Run two bot instances at once; confirm one finishes and the other skips cleanly
- [ ] Block the primary drand endpoint; confirm the bot uses the relay
- [ ] Deposit and withdraw across a draw's close; confirm only pre-close balances count
- [ ] Claim prizes with the claimer bot

### Pass criteria

1. Every draw outside the drills is awarded.
2. An independent check script confirms, for every draw, that the on-chain winning number equals `sha256` of drand's published signature for `roundAt(close + 120)`. It reads the on-chain value from `randomness[round]` or `RoundFulfilled`, never from the signature in a transaction's input.
3. No unexpected reverts in bot or contract calls.
4. Gas per draw recorded per chain and in line with the fork-test estimates.
5. Prizes are claimable and claimed.

The independent check script carries over to mainnet monitoring (see Operations).

## Phase 5: Mainnet deployment

Mainnet goes out one chain at a time, low-stakes chains first and Ethereum last. Each chain must pass its post-deploy checks and award its first draw correctly before the next one is deployed.

### Before the first chain

- [ ] Audit closed and testnet pass criteria met
- [ ] Configs reviewed by a second person: every value matches the specification's parameter table
- [ ] Each chain's `first_draw_starts_at` is in the future and aligned to the TWAB period, timed so the first draw closes when someone is watching
- [ ] Constructor check round and signature recorded in each config
- [ ] Deployer and bot wallets funded on all six chains
- [ ] Old pools' `shutdownAt()` read on all seven chains, for Phase 6

### Chain order

| Order | Chain | Why here |
| --- | --- | --- |
| 1 | Gnosis | Small TVL; slot-based clock; a low-stakes first run |
| 2 | Arbitrum | Small TVL; the chain with the most unusual timestamps |
| 3 | World Chain | OP Stack |
| 4 | Base | OP Stack, larger TVL |
| 5 | Optimism | Largest TVL |
| 6 | Ethereum | Highest gas; its first draw closes 14 days after start |

### Steps on each chain

1. Run the deploy script: TwabController → PrizePool → `RngDrand` (prize pool, 120, check round and signature) → DrawManager → `setDrawManager`, then the rest of the stack the current script deploys (claimer, liquidation pair factory and router, vault factory, staking vault and POOL prize vault, vault booster factory, TWAB rewards).
2. Verify all sources on the chain's block explorer.
3. Run the post-deploy check script. It must confirm:
   - DrawManager's `rng` is `RngDrand`, and PrizePool's `drawManager` is DrawManager
   - `RngDrand.prizePool` is that PrizePool, and `roundDelay` is 120
   - every PrizePool and DrawManager setting matches the config
4. Start our draw bot; configure the claimer and liquidation bots; give third-party operators the new addresses.
5. Vault owners create their vaults through the new factory.
6. Update the app, the subgraph and the deployment pages in the docs.
7. Watch the first draw: confirm it is awarded and that the independent check script passes. Then move to the next chain.

## Phase 6: Migration and communication

Users migrate themselves; the work is telling every group what changed, by when, and what to do.

| Audience | Message | When |
| --- | --- | --- |
| Depositors, per chain | New vault addresses; the old pool's shutdown date; how to withdraw and later claim the shutdown share | When that chain's new pool awards its first draw |
| Scroll depositors | No new pool; withdraw any time; claim the shutdown share after the old pool shuts down | With the first announcement |
| Vault owners and integrators, including the public-goods vault | Re-create vaults through the new factory, with their own fee settings | Before each chain's launch |
| Bot operators | New addresses; drand support in `draw-auction` | Before each chain's launch |
| Everyone | Reminder to claim `withdrawShutdownBalance` | As each old pool shuts down |

- [ ] Point the app at the new vaults and show a withdraw path on the old ones
- [ ] Mark the old contracts as deprecated on the docs deployment pages
- [ ] Publish the specification, so users can see how randomness now works

## Operations after launch

After launch, nobody can change the contracts, so operations come down to keeping draws finishing and checking every value.

**Monitoring, per chain:**

- [ ] Every draw is started and finished within its auction windows; alert when a draw is halfway through its finish auction and still unfinished
- [ ] The independent check script verifies every awarded value against drand's published signature
- [ ] Bot wallet balances, with an alert at a set floor
- [ ] drand API and relay health
- [ ] Which bots finish draws, to see whether third-party operators take over from ours
- [ ] drand announcements about quicknet

**Runbook:**

| Event | Action |
| --- | --- |
| One missed draw | No on-chain action; contributions roll over. Find out why the bots missed it |
| Several missed draws in a row | Run more bot instances and check drand's status. Count the remaining runway before `drawTimeout` |
| quicknet stops for good | Nothing on-chain can fix it. Tell users; pools shut down and return funds; plan a redeploy |
| Bug found in `RngDrand` or `BLS2.sol` | Tell users to withdraw if prizes are at risk; plan a fixed redeploy. Deposits are never at risk |

## Risks and open items

The biggest risk is a bug in the unaudited BLS library; the biggest unknown is the audit's timeline.

| Risk | Mitigation |
| --- | --- |
| Bug in `BLS2.sol` or `RngDrand` | Audit, real-round test vectors, fork tests on every chain, a testnet run with value checks |
| Audit takes longer than planned | Run the testnet in parallel; nothing else on the critical path depends on the audit |
| No third-party bots pick up drand draws on mainnet | Our bot runs on every chain; auction rewards from the reserve cover its gas over time |
| drand API outage when a draw needs its beacon | Relay fallback in the bot; beacons stay fetchable later, and the finish auction lasts 3 hours to 1 day |
| Ethereum prizes too small to be worth claiming at 14-day draws | The tier count adjusts on its own; simulate the expected tier count before launch |
| Configuration mistake on a chain | Second-person config review, the post-deploy check script, one chain at a time |

**Open items**

- [ ] Choose the audit firm; agree its timeline and cost
- [ ] Decide who hosts and funds our draw bot, and where its rewards go
- [ ] Choose RPC providers for fork tests, the bot and the check scripts
- [x] Decide whether the 120-second delay stays a constructor setting or becomes a constant: **constructor setting** (decided Dec 11, 2026)
- [ ] Read `shutdownAt()` on all seven old prize pools
- [ ] Set launch dates per chain (`first_draw_starts_at`)
- [ ] Confirm which peripheral contracts need redeploying with the new pools (EzDepositor, PrizePoolTwabRewards, TwabRewards, VaultBooster)
- [ ] Assign owners for the app, subgraph and docs updates
- [ ] Simulate Ethereum's expected tier count and prize sizes at 14-day draws

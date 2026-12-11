# PoolTogether V5 drand RNG: Specification

Oct 21, 2026

## Summary

PoolTogether V5 replaces Witnet with drand quicknet as its randomness source through one new contract, `RngDrand`, and redeploys the prize pool stack on six chains. No other protocol code changes.

- **New:** `RngDrand` implements the existing `IRng` interface, verifies drand quicknet beacons on-chain, and is the `rng` that each new DrawManager points at directly.
- **Unchanged code, redeployed:** DrawManager, PrizePool, PrizeVault (via the vault factory), TwabController, Claimer and the liquidation contracts.
- **Chains:** Ethereum, Optimism, Base, Arbitrum, Gnosis and World Chain. Scroll is not redeployed.
- **No admin power over randomness:** `RngDrand` has no owner, no switch and no upgrade path.
- **New settings:** Ethereum moves from 28-day to 14-day draws. Every L2 keeps its current settings.
- **Status:** design agreed. Implementation has not started; the separate development, deployment and testing plan covers it.

## Background

The current V5 pools can't get randomness, and no contract in them can be repointed at a new source, so a full redeploy is the only fix.

### How V5 uses randomness today

1. A draw closes. Its TWAB balances are fixed at the close time.
2. A bot calls `startDraw(rewardRecipient, rngRequestId)` on DrawManager. DrawManager requires `rng.requestedAtBlock(rngRequestId) == block.number`, so the request and the start happen in the same block.
3. Once `rng.isRequestComplete(id)` is true, a bot calls `finishDraw(rewardRecipient)`. DrawManager reads `rng.randomNumber(id)` and calls `prizePool.awardDraw(randomNumber)`.
4. Both calls are paid by auction rewards drawn from the prize pool reserve.

The random number only decides **who** wins. Each prize check is `keccak256(drawId, vault, user, tier, prizeIndex, winningRandomNumber)` compared against the user's TWAB-weighted winning zone. Prize **sizes** come from tier liquidity and the number of tiers, which adjusts with how many prizes were claimed in the previous draw.

### Why Witnet must go

Witnet results reach each chain through a bridge run by a single operator. That bridge no longer works, so `isRequestComplete` never becomes true and no draw can finish.

### Why a redeploy is required

| Contract | What is fixed | Source |
| --- | --- | --- |
| DrawManager | `rng` is `immutable` | pt-v5-draw-manager |
| PrizePool | `setDrawManager` can be called only once | pt-v5-prize-pool |
| RngWitnet | `witnetRandomness` is `immutable` | pt-v5-rng-witnet |
| PrizeVault | `prizePool` is `immutable` (via `Claimable`) | pt-v5-vault |

### What happens to a pool with no draws

- After `drawTimeout` draws pass with no award, `isShutdown()` becomes true permanently, and `awardDraw` can never run again.
- Deposits are never at risk. Vault withdrawals don't depend on draws.
- After shutdown, each user claims their share of the remaining prize liquidity with `withdrawShutdownBalance`.

## Decisions

Sixteen decisions are settled; the sections after this one specify how each is implemented.

| # | Decision | Why |
| --- | --- | --- |
| 1 | Randomness comes from drand **quicknet** (BLS12-381) | drand's main network; cheaper to verify than evmnet (about 131–141k vs 159k gas); one backend to build and audit |
| 2 | No evmnet fallback | Every target chain has the EIP-2537 precompiles quicknet needs |
| 3 | No switch, no owner, no upgrade path on the RNG | No multisig could hold that power without compromising decentralization. If quicknet stops or the verifier has a bug, pools shut down and funds return to users; recovery is a redeploy. Native RNG will also need a redeploy |
| 4 | `isRequestFailed` always returns false | Removes DrawManager's retry path, which would otherwise let someone who blocks a beacon force a re-roll |
| 5 | Each draw's value comes from a drand round fixed by the draw's close time, read from PrizePool, never from the caller | The caller can't steer which round is used; calling early or late gives no choice of outcome |
| 6 | Round delay of **120 seconds** (40 rounds) after draw close, set per deploy as a constructor parameter | Covers normal clock skew on all six chains. A longer delay doesn't widen drand's attack surface. A constructor parameter rather than a constant, so a chain could use a different delay without a code change; the post-deploy check confirms 120 |
| 7 | The draw ID is the request ID | One request per draw; no separate request counter; a repeated request can't change the outcome |
| 8 | `RngDrand` checks a known quicknet beacon in its constructor | On a chain without EIP-2537 the deploy reverts, instead of every draw failing silently |
| 9 | Chains: Ethereum, Optimism, Base, Arbitrum, Gnosis, World Chain | Scroll is dropped (about $1k TVL, EIP-2537 unconfirmed). Arbitrum stays, accepting its sequencer's timestamp latitude |
| 10 | Ethereum: 14-day draws, grand prize every **13** draws (26 weeks), `drawTimeout` **10** (20 weeks) | More frequent draws. 13 draws is the closest fit to half a year; 10 draws keeps today's 20-week shutdown runway |
| 11 | L2 settings unchanged | Daily draws, grand prize every 91 draws, `drawTimeout` 60 |
| 12 | Vault ownership unchanged | Per-vault ownership is intentional, so integrators can set their own fees and settings |
| 13 | Testnets: Ethereum Sepolia first, then Arbitrum Sepolia and Base Sepolia, all with 4-hour draws | Sepolia tests the core loop on the simplest stack; the two L2 testnets cover Arbitrum and OP Stack timing |
| 14 | An in-house draw bot with no profit logic | Needed for testnet, where no profit-seeking bot will run; kept on mainnet as a fallback |
| 15 | `fulfill` lets `BLS2`'s own reverts surface unwrapped; only `verifySingle`'s results map to `InvalidSignature` | The library reverts on its own only for a missing compressed flag, a set infinity flag, or a failed `modexp` (`assert`). Every other failure, including a failed pairing or a missing precompile, comes back through `verifySingle`'s return values. Wrapping the rest would need an external self-call for no security gain: every failure still reverts |
| 16 | `fulfill` on an already-stored round returns before verification, with no event and no state change | Saves the losing bot about 140k gas when two bots race to post the same round. Off-chain checks read the stored value or `RoundFulfilled`, never the signature in transaction input |

## Randomness source: drand quicknet

Quicknet publishes a threshold BLS signature every 3 seconds, and anyone can verify it on-chain against one fixed public key.

| Property | Value |
| --- | --- |
| Chain hash | `52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971` |
| Scheme | `bls-unchained-g1-rfc9380`: signatures on G1 (48 bytes compressed), public key on G2 |
| Genesis time | 1692803367 (round 1) |
| Period | 3 seconds |
| Round at time `t` | `(t - 1692803367) / 3 + 1` (integer division) |
| Signed message | `sha256(round as 8-byte big-endian)` |
| Hash-to-curve domain | `BLS_SIG_BLS12381G1_XMD:SHA-256_SSWU_RO_NUL_` |
| Random value | `sha256(signature)` |
| Public key (G2, hex) | `83cf0f2896adee7eb8b5f01fcad3912212c437e0073e911fb90022d3e760183c8c4b450b6a0a6c3ac6a5776a2d1064510d1fec758c921cc22b0e17e63aaf4bcb5ed66304de9cf809bd274ca73bab4af5a6e9c76a4bc09e76eae8991ef5ece45a` |
| Precompiles used | EIP-2537 (BLS12-381 pairing and curve ops), SHA-256 (`0x02`), modexp (`0x05`, for point decompression) |
| Verification gas | About 131k (uncompressed signature) to 141k (compressed), per drand's benchmark, which predates Fusaka. Since Fusaka's ModExp repricing (EIP-7883) decompression costs far more; see Gas, measured |

**Verifier library.** `BLS2.sol` from [randa-mu/bls-solidity](https://github.com/randa-mu/bls-solidity), MIT-licensed and published by the drand team. Its README says it is experimental and unaudited, so it is in audit scope. The repo's `QuicknetRegistry` demo shows the exact verification calls and is the reference for `RngDrand`, except for the order of `verifySingle`'s return values (see `fulfill`). The library's square-root exponent constant is named `P_PLUS_ONE_SLASH_2` but holds (p + 1) / 4, the correct exponent: the name is wrong, the math is right, and the real-round fixtures confirm decompression end to end.

**Key continuity.** drand can rotate League of Entropy members by resharing the key, which leaves the group public key unchanged. Membership changes therefore don't break `RngDrand`. Only retiring quicknet would.

**Fetching beacons.** Bots read signed rounds from drand's public HTTP API (`/{chain hash}/public/{round}`) or any drand relay. Every value is checked on-chain, so the source the bot uses doesn't need to be trusted.

**EIP-2537 by chain:**

| Chain | Active since |
| --- | --- |
| Ethereum | Pectra (May 2025) |
| Optimism, Base | Isthmus, May 9, 2025 |
| Gnosis | Pectra, April 30, 2025 |
| World Chain | Isthmus, November 25, 2025 |
| Arbitrum | ArbOS 51, January 8, 2026 |

Sources: [drand: verifying quicknet on Ethereum](https://docs.drand.love/blog/2025/08/26/verifying-bls12-on-ethereum) · [quicknet chain info](https://api.drand.sh/52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971/info) · [OP Stack Isthmus](https://docs.optimism.io/op-stack/protocol/hardforks/isthmus) · [Gnosis Pectra spec](https://docs.gnosischain.com/about/specs/hard-forks/pectra) · [World Chain config](https://github.com/ethereum-optimism/superchain-registry/blob/main/superchain/configs/mainnet/worldchain.toml) · [ArbOS 51](https://docs.arbitrum.io/run-arbitrum-node/arbos-releases/arbos51)

## `RngDrand` contract

`RngDrand` is a single immutable contract per chain: it implements `IRng` for DrawManager, takes requests keyed by draw ID, and accepts verified quicknet beacons from anyone.

### Constructor and immutables

```solidity
constructor(
    PrizePool prizePool_,     // the pool whose draws this serves
    uint48 roundDelay_,       // seconds after draw close: 120 on every chain
    uint64 checkRound_,       // a known past quicknet round
    bytes memory checkSig_    // its 48-byte compressed signature
)
```

- Stores `prizePool` and `roundDelay` as `immutable`. The quicknet public key, genesis time, period and hash-to-curve domain are constants.
- Verifies `checkSig_` for `checkRound_` and reverts with `BeaconCheckFailed` if verification fails. On a chain without EIP-2537 the deploy fails instead of producing a pool that can never draw. There, calls to the missing precompile addresses "succeed" with no output; the library reads that as a failed pairing or fails earlier with its own revert. Either way the deploy reverts, so the test for missing precompiles expects any revert, not specifically `BeaconCheckFailed`.
- No owner, no admin functions, no proxy.

### Storage

| Variable | Type | Meaning |
| --- | --- | --- |
| `requests` | `mapping(uint32 drawId => Request)` | `Request { uint64 round; uint64 requestedAtBlock; }` packed in one slot |
| `randomness` | `mapping(uint64 round => bytes32)` | `sha256(signature)` for each verified round; zero until posted |

### Functions

```solidity
// Requests (anyone)
function requestRandomNumber() external returns (uint32 requestId, uint256 lockBlock);
function startDraw(DrawManager drawManager, address rewardRecipient) external returns (uint24 drawId);

// Fulfilment (anyone)
function fulfill(uint64 round, bytes calldata signature) external;
function fulfillAndFinishDraw(DrawManager drawManager, uint64 round, bytes calldata signature, address rewardRecipient) external returns (uint24 drawId);

// IRng (called by DrawManager)
function requestedAtBlock(uint32 requestId) external view returns (uint256);
function isRequestComplete(uint32 requestId) external view returns (bool);
function isRequestFailed(uint32 requestId) external pure returns (bool);   // always false
function randomNumber(uint32 requestId) external view returns (uint256);

// Helpers (views)
function roundAt(uint256 timestamp) public pure returns (uint64);
function targetRound(uint24 drawId) public view returns (uint64);
```

**`requestRandomNumber`**

1. Reads `drawId = prizePool.getDrawIdToAward()` and `closesAt = prizePool.drawClosesAt(drawId)`. Reverts with `DrawNotClosed` if `closesAt > block.timestamp`.
2. Sets `round = roundAt(closesAt + roundDelay)`. No caller input reaches this calculation.
3. Writes `requests[drawId] = { round, block.number }` and returns `(drawId, block.number)`.
4. A repeated request for the same draw rewrites only the block number. The round can't change, so neither can the outcome.

**`startDraw`** calls `requestRandomNumber()`, then `drawManager.startDraw(rewardRecipient, requestId)` in the same transaction, which satisfies DrawManager's same-block rule.

**`fulfill`**

1. If `randomness[round]` is already set, returns immediately: no verification, no event, no state change. A junk signature for a stored round therefore succeeds and changes nothing.
2. Reverts with `InvalidSignatureLength` unless `signature` is exactly 48 bytes.
3. Decompresses the signature (`BLS2.g1UnmarshalCompressed`), hashes `sha256(round)` to G1 with the quicknet domain, and checks the pairing against the public key with `BLS2.verifySingle`.
   - `verifySingle` returns `(pairingSuccess, callSuccess)`, in that order. drand's `QuicknetRegistry` demo unpacks them the other way round, which is harmless there only because it requires both. `RngDrand` names them correctly and reverts with `InvalidSignature` unless both are true. A failed pairing, a failed or missing precompile, and a non-canonical field element all end here.
   - The library reverts with its own error, not `InvalidSignature`, in three cases only: the compressed flag is missing, the infinity flag is set, or the `modexp` call fails (an `assert`, unreachable on a real chain).
   - Every failure reverts; none leads to acceptance.
4. Stores `randomness[round] = sha256(signature)` and emits `RoundFulfilled`. `RoundFulfilled` fires only for a verified signature.

**`fulfillAndFinishDraw`** calls `fulfill`, then `drawManager.finishDraw(rewardRecipient)`, so a bot finishes a draw in one transaction.

**IRng functions**

- `requestedAtBlock`: the stored block. Reverts with `UnknownRequest` if the draw was never requested.
- `isRequestComplete`: true once `randomness[requests[id].round]` is non-zero.
- `isRequestFailed`: always `false`.
- `randomNumber`: `uint256(randomness[requests[id].round])`. Reverts with `RequestNotComplete` before that.

### Events and errors

- Events: `RandomNumberRequested(uint32 indexed drawId, uint64 round, address indexed sender)`, `RoundFulfilled(uint64 indexed round, bytes32 randomness, address indexed sender)`.
- Errors: `DrawNotClosed`, `UnknownRequest`, `RequestNotComplete`, `InvalidSignatureLength`, `InvalidSignature`, `BeaconCheckFailed`.

### Gas, measured

Measured in tests on an Osaka EVM against the pinned PrizePool and DrawManager, and confirmed on all six chains' nodes with `eth_estimateGas` for `fulfill` and the deploy (Dec 11, 2026). Totals include the 21k base cost of a transaction. On Arbitrum and the OP Stack chains an L1 data fee comes on top.

All six chains price ModExp under Fusaka's EIP-7883. Point decompression calls ModExp with a 48-byte exponent, which now costs about 75k more than before Fusaka. This is why `fulfill` costs well above drand's pre-Fusaka benchmark. Bots must set gas limits to match.

| Step | Gas |
| --- | --- |
| `requestRandomNumber` | About 58k for a draw's first request (about 37k of execution: one new storage slot plus the PrizePool reads); about 28k for a repeat |
| `startDraw` (request plus `DrawManager.startDraw`) | About 120k; about 150k for the first draw ever |
| `fulfill`, new round | About 258k (node estimates: about 261k on every chain; 262k on Arbitrum) |
| `fulfill`, already-stored round | About 24k (early return) |
| `fulfillAndFinishDraw` (includes `PrizePool.awardDraw`) | About 383k; about 512k for the first award |
| A failed `fulfill` | Most of the gas sent: a failing EIP-2537 call consumes all gas forwarded to it |
| Deploy, including the beacon check | About 1.84M (node estimates) |

## Round binding and security rules

Each draw's random value is the quicknet round published 120 seconds after the draw closes, so nobody can know it while deposits still count, and nobody can choose a different round.

```text
Draw lifecycle (one draw, from close to award)

  Draw closes            +120 s     Round published        Beacon posted            Draw finished
  TWAB balances  ───────────────▶  drand signs round ───▶ fulfill(), by anyone ──▶ finishDraw() awards
  fixed at                          for close + 120 s      BLS-verified on-chain    winners by TWAB
  drawClosesAt                                                                           ▲
       │                                                                                 │
       └──────────▶  startDraw(): requests the draw's round  ───── needed to finish ─────┘
                     any time in the start auction,
                     before or after the round is published
```

`startDraw` can run before or after the round is published; either way it requests the same round. `finishDraw` needs both the request and the posted beacon.

### Rules `RngDrand` must enforce

1. **The round depends only on the draw.** `round = roundAt(drawClosesAt + 120)`, with the close time read from PrizePool. Callers supply no timestamps or round numbers. A caller-supplied value could point at an already-published round and let the caller pick winners.
2. **No re-rolls.** `isRequestFailed` always returns false, so DrawManager's retry path can never run. A draw whose beacon is never posted is skipped, not re-rolled.
3. **Only canonical signatures count.** The random value is `sha256(signature bytes)`, so two encodings of one valid signature would give two outcomes. Exactly 48 bytes are accepted. The EIP-2537 precompiles reject field elements at or above the field modulus and points outside the subgroup, which leaves one accepted encoding per round.
   - How x + p is caught: `g1UnmarshalCompressed` masks x to 381 bits but does not reduce it mod p. y is computed from x mod p (the `modexp` precompile reduces its input), but the raw x goes into the pairing call unchanged. EIP-2537 rejects it, `callSuccess` comes back false, and `fulfill` reverts with `InvalidSignature`. This holds only because `RngDrand` requires `callSuccess`.
   - A test must confirm that the x + p variant of a valid signature reverts with `InvalidSignature` specifically.
4. **Read-only after fulfilment.** A stored round's value can't be overwritten.
5. **Off-chain readers use the stored value.** Check scripts and monitoring read `randomness[round]` or the `RoundFulfilled` event, never the signature in a transaction's input. Because a stored round's `fulfill` returns early, a successful transaction can carry a junk signature that was never used.

### When the value becomes public

- TWAB balances for a draw are fixed at `drawClosesAt`, so deposits made after close don't count for that draw.
- The target round appears about 120 seconds later. Starting the draw late doesn't matter: the round is fixed by the draw, so knowing it early gives no choice of outcome.

### What the 120-second delay covers

The delay protects against the chain's clock running behind real time when the draw closes. A clock running ahead is harmless.

| Chain | Normal clock behaviour | Covered by 120 s? |
| --- | --- | --- |
| Ethereum | 12-second slots tied to real time | Yes |
| Gnosis | 5-second slots tied to real time | Yes |
| Optimism, Base, World Chain | Timestamps advance a fixed 2 seconds per block. After a sequencer outage, catch-up blocks carry past timestamps | Yes for normal operation; a long outage's catch-up is a sequencer trust assumption |
| Arbitrum | The sequencer sets timestamps, and the rules allow them to lag up to 24 hours behind L1 | Yes for an honest sequencer. A malicious one is outside what any delay of minutes can cover; Arbitrum is kept with this trust assumption accepted |

### Does delay length change security?

No. Only a colluding threshold of League of Entropy nodes could know a round early, and they can compute any round at any time whatever the delay. Everyone else can't know a round until it is published. Balances are frozen at close, so the gap gives nothing to exploit. Longer windows matter for RANDAO, blockhash or commit-reveal schemes, not for drand.

### Missed draws

- A draw is missed only if no one posts the beacon and finishes it before the finish auction expires (`auctionDuration` after `startDraw`: 3 hours on L2s, 1 day on Ethereum). The 120-second delay is far shorter.
- A missed draw's contributions roll into the next draw that is awarded. Nothing is lost.
- Repeated misses for `drawTimeout` draws shut the pool down, with funds returned as described under Background.

## Trust model and threats

On-chain, nothing is trusted: verification is math against a fixed key and anyone can relay. Off-chain, the design trusts that fewer than a threshold of League of Entropy nodes collude, and that each L2's sequencer behaves honestly.

| Threat | Can it happen? | Impact | Mitigation |
| --- | --- | --- | --- |
| Relayer posts a fake value | No | None | Every beacon is BLS-verified against the quicknet key |
| Relayer withholds the beacon | Yes | That draw is delayed | Any bot can post it, including ours; a missed draw rolls over |
| Caller picks a favourable round | No | None | The round comes from the draw's close time, never from input |
| Re-roll by blocking a beacon | No | None | `isRequestFailed` is always false |
| Two encodings of one signature | No | None | Precompiles reject non-canonical points; covered by a test |
| League of Entropy threshold colludes | Very unlikely | They could know outcomes early and deposit before close | Accepted. drand is a threshold network of independent operators |
| Malicious or catching-up L2 sequencer | Possible | Deposits timestamped before close after the round is public | Accepted as part of L2 trust; 120 s covers honest skew |
| Bug in `RngDrand` or `BLS2.sol` | Possible | Draws stop, or wrong values accepted | Audit, fork tests against real rounds, testnet run. No patch path: a bug means a redeploy |
| drand retires quicknet | Unlikely | Draws stop; pools shut down; funds return to users | Redeploy with a new source |
| EIP-2537 missing on a chain | Ruled out for the six chains | Pool could never draw | The constructor's beacon check makes such a deploy revert |

**Blast radius.** No failure in the randomness path can touch deposits. The worst outcomes are lost or rigged prizes for the draws affected, or a shutdown that returns remaining prize liquidity to users.

## Chains and parameters

Only Ethereum's draw settings change; every chain gets `RngDrand` with a 120-second round delay.

| Chain | Draw period | Grand prize every | `drawTimeout` | Draw auction (duration / target) | Max auction reward (prize token) | Starting tiers |
| --- | --- | --- | --- | --- | --- | --- |
| Ethereum | **14 days** (was 28) | **13 draws, 26 weeks** (was 6 draws, 24 weeks) | **10 draws, 20 weeks** (was 5 draws, 20 weeks) | 1 day / 12 hours | 1.0 | 4 |
| Optimism | 1 day | 91 draws | 60 draws | 3 hours / 1 hour | 0.033 | 4 |
| Base | 1 day | 91 draws | 60 draws | 3 hours / 1 hour | 0.033 | 5 |
| Arbitrum | 1 day | 91 draws | 60 draws | 3 hours / 1 hour | 0.033 | 5 |
| Gnosis | 1 day | 91 draws | 60 draws | 3 hours / 1 hour | 0.033 | 4 |
| World Chain | 1 day | 91 draws | 60 draws | 3 hours / 1 hour | 0.033 | 4 |

**Shared on all chains, unchanged:** tier liquidity utilisation 0.5; tier shares 100; canary shares 4; reserve shares 30; claimer maximum fee 10% (reached after 1 day on Ethereum, 6 hours on L2s); TWAB period 1 hour. The DrawManager setting `draw_auction_max_retries` (2) stays in the config but has no effect, because no request ever counts as failed.

**Constraint checks for Ethereum:** `drawTimeout` 10 is no more than `grandPrizePeriodDraws` 13. The 14-day period is a multiple of the 1-hour TWAB period. The 1-day auction is far longer than the 120-second delay.

**Testnets.** Ethereum Sepolia, Arbitrum Sepolia and Base Sepolia use the existing testnet settings: 4-hour draws, grand prize every 91 draws, `drawTimeout` 91, 1-hour auctions. Sepolia also gets one extra pool with Ethereum's exact mainnet settings, to prove they deploy cleanly.

Current values come from the per-chain configs in [GenerationSoftware/pt-v5-mainnet](https://github.com/GenerationSoftware/pt-v5-mainnet). Its recorded PrizePool addresses match the [PoolTogether deployment docs](https://dev.pooltogether.com/protocol/deployments/ethereum/) on all six chains.

## Draw bot

The in-house draw bot starts and finishes every draw on its own, with no profit logic. It runs on testnet and stays on mainnet as a fallback for profit-seeking bots.

**Loop, per chain, every minute or so:**

1. If `drawManager.canStartDraw()` is true, call `rngDrand.startDraw(drawManager, rewardRecipient)`.
2. If a draw is started but not finished, read its target round with `rngDrand.targetRound(drawId)`.
3. Once that round is published (its time is `1692803367 + (round - 1) * 3`), fetch the signature from drand's HTTP API, with a second relay as backup.
4. Call `rngDrand.fulfillAndFinishDraw(drawManager, round, signature, rewardRecipient)`. If `canFinishDraw()` is already false because another bot finished the draw, skip it.

**Behaviour:**

- **No profit check.** It acts whether or not the auction reward covers gas. Rewards it earns go to a configured recipient.
- **Gas cap per chain.** It refuses to send above a configured gas price and alerts instead, so a fee spike can't drain its wallet.
- **Alerts.** On a failed transaction, an unreachable drand API, a low wallet balance, or a draw within one auction window of expiring unfinished.
- **Stateless.** Every decision is read from the contracts, so a restart or a second instance is safe. Duplicate transactions revert harmlessly.
- **Config:** RPC URL, `RngDrand` and DrawManager addresses per chain, reward recipient, gas cap, drand endpoints, alert channel.

Claimer and liquidation bots are unchanged; they don't interact with `RngDrand`.

## Migration of existing pools

Users move from the old vaults to the new ones themselves. Old pools need no on-chain action; they shut down on their own.

- **Old pools, all seven chains including Scroll:** draws have stopped. Each shuts down permanently `drawTimeout` draws after its last awarded draw, readable as `shutdownAt()` on its PrizePool.
- **Deposits:** withdrawable from old vaults at any time, before or after shutdown.
- **Leftover prize liquidity:** after an old pool shuts down, each user claims their share with `withdrawShutdownBalance`.
- **New pools:** users deposit into the new vaults once the app points at them. Vault owners re-create their vaults through the new factory with their own fee settings.
- **Communication:** an announcement per chain gives the new vault addresses, the date each old pool shuts down, and how to withdraw and claim. Scroll users get the same notice, without a new vault.

The shutdown dates are live values and still need to be read from each old PrizePool.

## Out of scope and future work

The redeploy changes the randomness source and Ethereum's draw settings, and nothing else.

**Not changing:** prize math, tiers, fees, reserve logic, vault code, vault ownership, claimer and liquidation contracts, and any L2 parameter.

**Considered and rejected:**

| Option | Why it was dropped |
| --- | --- |
| `SwitchableRng` router with a one-time, timelocked switch to native RNG | Needs a trusted key holder (governance or multisig) that the community can't yet staff without compromising decentralization |
| Upgradeable RNG adapter behind a proxy | More admin power than a switch, plus storage-layout and upgrade-bypass risks |
| evmnet (BN254) fallback | Not needed: all six chains have EIP-2537 |
| Keeping Scroll | About $1k TVL and EIP-2537 unconfirmed |

**Future: native Ethereum randomness.** Today's `PREVRANDAO` can be biased by block proposers on Ethereum. It is predictable on OP Stack chains and constant on Arbitrum. Proposals such as EIP-8321 (Draft, July 2026) are not scheduled for any fork. If native randomness becomes usable, adopting it means a new adapter and another redeploy and migration. Any such adapter must still target a value that is unpublished when the draw closes, as `RngDrand` does.

**Future: Scroll.** It can be added later with the same contracts once EIP-2537 is confirmed there. The deploy-time beacon check would catch it if support is still missing.

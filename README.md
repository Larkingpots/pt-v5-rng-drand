# pt-v5-rng-drand

> **Unaudited. Do not deploy.** This code is awaiting audit.

`RngDrand` is a randomness source for PoolTogether V5 that replaces Witnet with [drand quicknet](https://docs.drand.love/blog/2025/08/26/verifying-bls12-on-ethereum). Every beacon is verified on-chain against quicknet's public key using the EIP-2537 BLS12-381 precompiles, so anyone can relay it and nobody has to be trusted.

It implements the existing `IRng` interface, so the DrawManager, PrizePool and the rest of the V5 stack are redeployed unchanged and point at `RngDrand` instead of `RngWitnet`. It has no owner, no admin functions, no upgrade path and no pause.

## How it works

1. **Request.** When a draw closes, anyone calls `startDraw`. `RngDrand` reads the draw ID and close time from the PrizePool and binds the draw to the quicknet round published `roundDelay` (120) seconds after close. No caller input reaches that calculation, and the draw ID doubles as the request ID.
2. **Fulfil.** Once the round is out, anyone posts its 48-byte signature with `fulfill` (or `fulfillAndFinishDraw`). The signature is verified on-chain and `sha256(signature)` is stored as the round's random value. A stored round can never be overwritten.
3. **Award.** DrawManager reads the value through `IRng` and awards the draw.

`isRequestFailed` always returns `false`, which keeps DrawManager's retry path unreachable: a draw whose beacon is never posted is skipped, never re-rolled.

The full design, decisions and threat model are in [docs/SPEC.md](docs/SPEC.md). The delivery plan and test matrix are in [docs/PLAN.md](docs/PLAN.md).

## Audit scope

| File | Lines | Notes |
| --- | --- | --- |
| [`src/RngDrand.sol`](src/RngDrand.sol) | 240 | New contract |
| [`lib/bls-solidity/src/libraries/BLS2.sol`](https://github.com/randa-mu/bls-solidity/blob/11af179a8287d978659aae07adb66aa60f64b8a6/src/libraries/BLS2.sol) | 363 | BLS verifier from drand's team, at `11af179`. Experimental and unaudited upstream |
| [`lib/bls-solidity/src/libraries/Precompiles.sol`](https://github.com/randa-mu/bls-solidity/blob/11af179a8287d978659aae07adb66aa60f64b8a6/src/libraries/Precompiles.sol) | 24 | Precompile addresses used by `BLS2` |

**Out of scope:** DrawManager, PrizePool, TwabController and the other V5 contracts. They are already audited and pinned below to the exact commits the live pools were deployed from. They're used here only in integration tests. `git submodule status` lists every pinned commit for comparison with upstream.

**Later, separately:** the deploy-script changes in a fork of pt-v5-mainnet (new deploy order PrizePool → `RngDrand` → DrawManager, and `RngDrand`'s constructor arguments). They will follow as a short review of their own.

**For context:** [pt-v5-rng-witnet](https://github.com/GenerationSoftware/pt-v5-rng-witnet) is the contract this replaces, behind the same `IRng` interface.

### Questions we'd like answered explicitly

1. Can any input other than the draw's close time affect which round a draw uses?
2. Can any encoding other than the canonical one verify for a round, giving a different `sha256(signature)`?
3. Can DrawManager's retry path be reached?
4. Can a stored value be overwritten or replaced?
5. Does a missing or failing precompile ever lead to acceptance rather than a revert?
6. Is `BLS2.sol` correct for quicknet's scheme (`bls-unchained-g1-rfc9380`): subgroup checks, hash-to-curve, decompression, pairing inputs?
7. Does `RngDrand` read `verifySingle`'s results in the right order and require both?

### Things worth knowing

- `BLS2.verifySingle` returns `(pairingSuccess, callSuccess)`. drand's own `QuicknetRegistry` demo unpacks them in the opposite order, which is harmless there only because it requires both. `RngDrand` names them correctly and requires both.
- `BLS2` reverts with its own errors for a signature missing the compressed flag, one with the infinity flag set, or a failed ModExp call. Every other failure, including a bad pairing or a missing precompile, comes back through `verifySingle` and reverts as `InvalidSignature`.
- `fulfill` on a round that's already stored returns straight away: no verification, no event, no state change. Off-chain checks must read the stored value or the `RoundFulfilled` event, never the signature in transaction input.
- Non-canonical encodings (x + p) are rejected because `BLS2` passes x to the pairing precompile unreduced and EIP-2537 rejects field elements at or above p. A test covers this.
- A failing EIP-2537 call consumes all the gas forwarded to it, so an invalid signature costs the caller most of the gas it sent. Nothing is ever accepted either way.
- `BLS2`'s constant `P_PLUS_ONE_SLASH_2` actually holds (p + 1) / 4, the correct square-root exponent. The name is wrong; the maths is right.

## Build and test

Requires [Foundry](https://getfoundry.sh) (tested with v1.10.1).

```sh
git clone --recursive https://github.com/Larkingpots/pt-v5-rng-drand
cd pt-v5-rng-drand
forge build
forge test
```

- **Unit, integration, invariant and fuzz tests** run offline against real quicknet rounds stored in [`test/fixtures/quicknet.json`](test/fixtures/quicknet.json), fetched from drand's public API. Integration tests use the real, pinned DrawManager and PrizePool.
- **Coverage:** `forge coverage --no-match-coverage "(test|lib|script)/"`. `RngDrand.sol` is at 100% of branches and functions.
- **Fork tests** check each chain's own node. Copy `.env.example` to `.env`, fill in RPC URLs, then run `forge test --match-path "test/fork/*" -vv`. Chains without a URL are skipped.

Tests run on an Osaka EVM (`evm_version = "osaka"`), so gas matches the target chains, which all price ModExp under Fusaka's EIP-7883.

## Chain checks

A Foundry fork runs code in Foundry's own EVM, so it can't show whether a chain actually has EIP-2537. The fork tests send `eth_call` and `eth_estimateGas` to each chain's node instead:

- the constructor's beacon check must succeed for a known round and revert for a wrong one;
- `fulfill` must verify real rounds, with `RngDrand`'s code placed through a state override;
- non-canonical, tampered and wrong-round signatures must revert.

Results on Dec 11, 2026, with public RPCs:

| Chain | Deploy gas | `fulfill` gas |
| --- | --- | --- |
| Ethereum | 1,837,230 | ~261,500 |
| Optimism | 1,837,230 | ~261,500 |
| Base | 1,837,230 | ~261,500 |
| Arbitrum | 1,843,621 | ~261,800 |
| Gnosis | 1,837,230 | ~261,500 |
| World Chain | 1,837,230 | ~261,500 |
| Sepolia | 11,067,183 | ~344,200 |
| Arbitrum Sepolia | 1,837,230 | ~261,500 |
| Base Sepolia | 1,837,230 | ~261,500 |

Sepolia's estimates are well above every other chain's and still need explaining before the testnet run.

## Gas

From tests against the real PrizePool and DrawManager, including the 21k base transaction cost. L2s add an L1 data fee.

| Call | Gas |
| --- | --- |
| `startDraw` | ~120k (~150k for the first draw) |
| `fulfill`, new round | ~258k |
| `fulfill`, already stored | ~24k |
| `fulfillAndFinishDraw` | ~383k (~512k for the first award) |
| Deploy, including the beacon check | ~1.84M |

## Dependencies

| Library | Commit | Note |
| --- | --- | --- |
| [randa-mu/bls-solidity](https://github.com/randa-mu/bls-solidity) | `11af179a8287d978659aae07adb66aa60f64b8a6` | Latest on `main` (Dec 15, 2025) |
| [GenerationSoftware/pt-v5-draw-manager](https://github.com/GenerationSoftware/pt-v5-draw-manager) | `1fe208b28f371d393c8889323b4f11e8cc58fcb4` | As deployed by pt-v5-mainnet `14acd50` |
| [GenerationSoftware/pt-v5-prize-pool](https://github.com/GenerationSoftware/pt-v5-prize-pool) | `fedd70f3b62086895ee4f0f2224f941e4cdb89b0` | As deployed by pt-v5-mainnet `14acd50` |
| [GenerationSoftware/pt-v5-twab-controller](https://github.com/GenerationSoftware/pt-v5-twab-controller) | `29926961b2ecfa89e0f61a6d874c71b6f8e29112` | As deployed by pt-v5-mainnet `14acd50` |
| [foundry-rs/forge-std](https://github.com/foundry-rs/forge-std) | `3b20d60d14b343ee4f908cb8079495c07f5e8981` | |

`prb-math`, OpenZeppelin, `ring-buffer-lib` and `uniform-random-number` come from pt-v5-prize-pool's own `lib/`, mirroring pt-v5-mainnet's remappings.

## Layout

```
src/RngDrand.sol              the contract
test/RngDrand.t.sol           unit tests
test/integration/             full draw cycles with the real DrawManager and PrizePool
test/invariant/               invariant and fuzz tests
test/fork/                    per-chain checks against each chain's node
test/fixtures/quicknet.json   real quicknet rounds and signatures
docs/                         specification and delivery plan
```

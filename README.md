# pt-v5-rng-drand

`RngDrand`: PoolTogether V5 randomness from drand quicknet, verified on-chain with EIP-2537. It has no owner, no admin and no upgrade path. Design: [docs/SPEC.md](docs/SPEC.md). Plan and checklists: [docs/PLAN.md](docs/PLAN.md).

## Build and test

Needs Foundry (tested with v1.10.1).

```sh
git submodule update --init --recursive
forge build
forge test
forge test --gas-report
```

Tests run offline against real quicknet rounds stored in `test/fixtures/quicknet.json`. Fork tests read RPC URLs from env vars and are skipped when unset.

## Pinned dependencies

| Library | Commit | Note |
| --- | --- | --- |
| randa-mu/bls-solidity | `11af179a8287d978659aae07adb66aa60f64b8a6` | Latest on `main` as of Dec 1, 2026 (no newer commits). Unaudited; in audit scope |
| GenerationSoftware/pt-v5-draw-manager | `1fe208b28f371d393c8889323b4f11e8cc58fcb4` | As deployed by pt-v5-mainnet `14acd50` |
| GenerationSoftware/pt-v5-prize-pool | `fedd70f3b62086895ee4f0f2224f941e4cdb89b0` | As deployed by pt-v5-mainnet `14acd50` |
| GenerationSoftware/pt-v5-twab-controller | `29926961b2ecfa89e0f61a6d874c71b6f8e29112` | As deployed by pt-v5-mainnet `14acd50` |
| foundry-rs/forge-std | `3b20d60d14b343ee4f908cb8079495c07f5e8981` | |

`prb-math`, OpenZeppelin, `ring-buffer-lib` and `uniform-random-number` come from pt-v5-prize-pool's own `lib/`, as pt-v5-mainnet remaps them.

## Notes for auditors

- `BLS2.verifySingle` returns `(pairingSuccess, callSuccess)`; drand's `QuicknetRegistry` demo names them in reverse. `RngDrand` names them correctly and requires both.
- `BLS2`'s own reverts (missing compressed flag, infinity flag, failed `modexp` assert) surface unwrapped (spec decision 15).
- `fulfill` returns early for a stored round, before verification and without an event (spec decision 16).
- A failing EIP-2537 call consumes all gas forwarded to it, so an invalid signature costs the caller about 63/64 of the gas left at that point. Nothing is accepted either way.
- `P_PLUS_ONE_SLASH_2` in `BLS2` holds (p + 1) / 4, the correct square-root exponent despite its name.

## Fork test results (Dec 11, 2026, public RPCs)

All nine chains pass. On each, the chain's own node ran the constructor's beacon check (valid round succeeds, wrong round reverts) and `fulfill` for three real rounds (x + p, tampered and wrong-round signatures revert). Gas is the node's `eth_estimateGas`.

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

Local tests run on an Osaka EVM so their gas matches these chains (Fusaka's ModExp repricing, EIP-7883, adds about 75k to `fulfill`). Sepolia's estimates are far higher than every other chain's; it may be running a newer fork's gas pricing. To check before the Sepolia testnet run.

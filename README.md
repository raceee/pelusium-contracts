# pelusium-contracts

Sui Move contracts for [Pelusium](https://www.pelusium.world), a neutral freight board for EVE Frontier.

The `pelusium_jobs` package handles escrow, pickup, delivery, payout, and dock access for Cycle 8 freight and goods jobs between DESs (Deployable Energy Systems, formerly SSUs).

## Live deployment (Stillness testnet)

| Item | Value |
| --- | --- |
| Package ID (v4) | `0x6eeacb83fbffc217a2a4584ad17e1cb4e1328c6f30e1f83f1bb4eb1c22d3490a` |
| Original package ID | `0x0fd361e52c1146ac23c7bcaf46f935345560f2bdb509663fe8a710b200964835` |
| Shared `Config` | `0x7c2879afef26754e591cb11638721c138375827d008bf5cf64c0922feb7359f5` |
| Shared `DockRegistry` | `0x6ceadf8582f155eb5a92bf0111fe56529344fcbaf29ee6fe015e91731224962d` |
| Protocol fee | 2% (200 bps, capped at 250 bps), paid to the `Config` treasury |

The live package is an upgrade of the original package, so type and event origins use the original package ID.

Private DES location decrypt uses `job::seal_approve`. The Seal identity is this Job's object id, so ciphertext cannot be reused on another job. The poster can always approve; the current live assigned, claim, or slice freighter can approve after Accept. Cancelled or reclaimed assignments drop the old freighter. Membership in a designated organization does not grant decrypt. This is a compatible addition; it does not change `Job` fields or existing function signatures.

A poster may restrict Accept to an organization, or to a team within that organization, via `org_gate` (`set_org_gate` / `set_team_gate`). Current board membership is checked on-chain at Accept (`accept_for_org` / `claim_remainder_for_org`). Ungated jobs and individually designated freighters keep using `accept` / `claim_remainder`. The gate is a dynamic field on `Job`; existing jobs keep working.

## Integrating with Pelusium's freight board

These contracts are MIT licensed. You can read them, audit them, and compose Move calls against them.

To have your jobs appear on Pelusium's board at [pelusium.world](https://www.pelusium.world) and reach Pelusium's freighters:

1. Create jobs on the live `pelusium_jobs` package and shared `Config` listed above. Jobs created on a separate deployment are not indexed by Pelusium.
2. Register your pickup and drop-off DESs with Pelusium's `DockRegistry`, so freighters can dock, pick up, and deliver.

You can do both through [`@pelusium/sdk`](https://www.npmjs.com/package/@pelusium/sdk), [`@pelusium/cli`](https://www.npmjs.com/package/@pelusium/cli), or the Builder API. See the integration docs at <https://www.pelusium.world/docs/integrate>.

## Build and test

```sh
sui move build
sui move test
```

The CCP world-contracts dependencies are vendored under `vendor/`; see [`vendor/README.md`](./vendor/README.md).

## License

MIT. See [`LICENSE`](./LICENSE). The vendored world-contracts packages keep CCP's MIT license in [`vendor/LICENSE`](./vendor/LICENSE).

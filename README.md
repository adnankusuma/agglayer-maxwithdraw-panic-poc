# PG-1 — VaultBridgeToken maxWithdraw/maxRedeem panic at zero vault liquidity

Proof of concept for the Agglayer Vault Bridge finding: `VaultBridgeToken`'s
ERC-4626 views `maxWithdraw`, `maxRedeem`, `previewWithdraw`, and
`previewRedeem` revert with Solidity `Panic(0x12)` (division by zero) when the
yield vault reports `maxWithdraw == 0` while `previewWithdraw(0)` succeeds.
ERC-4626 requires the max views to return 0 in that state, never revert.

Root cause: `_simulateWithdraw` (`src/VaultBridgeToken.sol:591`) caps the
simulated vault withdrawal at the vault's `maxWithdraw`, then divides by that
capped amount in the solvency `Math.mulDiv` (line 621) without a zero check.
When the capped amount is 0 and the reserve does not cover the queried
amount, the division panics. Reserve-funded withdrawals themselves still
execute; only the views break, which breaks integrators, routers, and UIs
that quote exits through the standard ERC-4626 surface.

## Source provenance

`src/` contains the verified deployed sources of the four production
contracts (GenericVaultBridgeToken implementation
`0xcc865b0324121b43728176024f58bdbb3afd6f29`, VaultBridgeTokenPart2,
VaultBridgeTokenInitializer, MigrationManager) as published by the block
explorer's verified-source bundles, plus their OpenZeppelin 5.1.0
dependencies under `dependencies/`. Compiling this tree (solc 0.8.29, via-IR,
optimizer 833 runs, cancun) reproduces the deployed implementation bytecode
exactly (metadata trailer aside).

`src/fixed/` contains fix variants used only by the separation controls:
`VaultBridgeTokenPg1Fix` (zero-liquidity early return in
`_simulateWithdraw`), `VaultBridgeTokenP31Fix` (failure-isolated
rebalance-up solvency check), `VaultBridgeTokenYs1Fix` (recoverable-NAV
`stakedAssets` plus pro-rata loss assessment on exit), and
`VaultBridgeTokenPart2_821Fix` (saturating migration discrepancy), each with
its Part2 copy and generic wrapper.

## Cells

Finding proof (`test/Pg1.t.sol`):

- `test_T13_maxWithdrawPanic_zeroVaultLiquidity` — original cell: admin swaps
  the yield vault to one reporting zero liquidity (supply 12,000,000, reserve
  6,000,000). All four views panic; a reserve-covered holder still reads
  2,000,000; a 6,000,000 reserve withdrawal succeeds.
- `test_T13b_maxWithdrawPanic_liquidityCappedVault` — no vault swap. A
  MetaMorpho-shaped liquidity-capped vault (`LiquidityCappedVault` in
  `test/Mocks.sol`) is driven to zero liquidity through borrows at full
  utilization, face value intact. Variant (a), the live reserve-0
  configuration: all four views panic instead of returning 0; restoring
  liquidity makes the same views answer 10,000,000 again. Variant (b),
  reserve 6,000,000 of 12,000,000 supply: all four views panic instead of
  returning the reserve amount; the reserve withdrawal succeeds.
- `test_Control_healthyVaultViewsAnswer` — with vault liquidity available,
  all views answer and a full withdrawal executes.

Separation controls (`test/FixIndependence.t.sol`): each sibling fix is
applied and the other defects are shown to persist, in both directions —
FI-1/FI-2 vs the auto-rebalance brick (P3-1), FI-3/FI-4 vs the unrealized
bad-debt window (YS-1), FI-5a/FI-5b vs the `completeMigration` underflow
(filed as Cantina #821).

## Run

```bash
forge test --match-test 'test_T13_maxWithdrawPanic_zeroVaultLiquidity|test_T13b_maxWithdrawPanic_liquidityCappedVault' -vv
forge test -vv   # full suite: finding cells + controls + separation cells
```

No external dependencies: the test base ships its own minimal cheatcode
interface and assertions, so a bare Foundry install is enough.

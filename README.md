# PoC — VaultBridgeToken maxWithdraw-family views panic at zero yield-vault liquidity

Cantina Agglayer bounty (Smart Contracts). Parameter-governance audit pass,
7 Dec 2026. Primary finding: Low. A second, conditional candidate
(deposit-triggered reserve strip) is included with its caveats.

## Primary bug: division by zero in `_simulateWithdraw`

`VaultBridgeToken._simulateWithdraw` (deployed source,
`src/VaultBridgeToken.sol` lines 591-640) computes the solvency check as

```solidity
Math.mulDiv(
    convertToAssets(totalSupply() + yield()) - reservedAssets(),
    burnedYieldVaultShares,
    maxWithdraw_
)
```

where `maxWithdraw_` is the yield vault's `maxWithdraw(address(this))`
capped at the remaining simulated amount. When the yield vault reports
`maxWithdraw == 0` — a legitimate ERC-4626 state for an illiquid vault
(e.g. a lending market at 100% utilization) or an empty replacement
vault — and `previewWithdraw(0)` returns 0 (standard ERC-4626
behaviour), the `mulDiv` divides by zero and panics (0x12).

The panic propagates to `maxWithdraw`, `maxRedeem`, `previewWithdraw`
and `previewRedeem` whenever the internal reserve does not cover the
caller's full balance. ERC-4626 requires `maxWithdraw` and `maxRedeem`
to never revert; here they panic instead of returning the
reserve-funded amount. The reserve-funded `withdraw` itself still
executes, so the withdrawable amount exists but is undiscoverable
through the standard views, and any on-chain integrator that calls
`maxWithdraw`/`maxRedeem` to size an exit reverts with it.

Missing guard: return the reserve amount (or handle the zero-liquidity
case) before the solvency `mulDiv` when `maxWithdraw_ == 0`, mirroring
the existing preview-failure branch that returns `$.reservedAssets`.

## Proof (`test_T13_maxWithdrawPanic_zeroVaultLiquidity`)

50% minimum reserve, 1% slippage, supply 10,000,000 / reserve
5,000,000, then the token is pointed at an illiquid vault (shares
outstanding, `maxWithdraw == 0`, `previewWithdraw(0) == 0`) and a fresh
2,000,000 deposit brings the reserve to 6,000,000 (supply 12,000,000):

- Control with a healthy vault: `maxWithdraw(alice) == 10,000,000`.
- Illiquid vault: `maxWithdraw`, `maxRedeem`, `previewWithdraw` and
  `previewRedeem` all panic (division by zero).
- `withdraw(6,000,000)` from the reserve still succeeds — the amount
  the views should have reported.

Live state at verification (7 Dec 2026, block 26,577,903): all five
vbTokens have `minimumReservePercentage = 0`, slippage 1%, reserve
approximately 0 (vbETH holds 1 ETH against 2,723.957 ETH supply), and
every yield vault currently reports `maxWithdraw` equal to the staked
balance (liquidity sufficient today). The panic activates when a yield
vault's available liquidity reaches zero, which for the four
MetaMorpho vaults happens at full market utilization; with reserve
approximately 0, every holder's `maxWithdraw`/`maxRedeem` would panic
instead of returning 0. No funds are lost by the panic itself;
composability and exit discovery break during exactly the illiquidity
event. Severity: Low (may grade Informational if triage weights the
view-only impact).

## Secondary candidate: deposit-triggered reserve strip (conditional)

`_deposit` runs a best-effort rebalance-down when the post-deposit
reserve percentage exceeds both `3 * minimumReservePercentage` and
10%. The rebalance-down deposits the excess reserve into the yield
vault with no impairment guard: the deposit solvency check passes at
the impaired share price, so reserve that would have funded par exits
is converted into impaired vault shares. `test_T12_depositTriggeredStrip`
quantifies it at the live configuration (`minimumReservePercentage =
0`): reserve 2,000,000 (20% of 10,000,000 supply, accumulated while the
vault deposit cap binds), vault impaired 5% (deficit 400,000), cap
capacity restored, a 1,000 dust deposit strips the full 2,000,000
reserve into the impaired vault; `maxWithdraw` falls from 2,000,000 to
0 and exits freeze until governance raises slippage (after the raise,
the first exiter recovers 9,601,000 of 10,000,000; the dust depositor's
1,000 shares are left against 0 backing). `test_T12b_stripControl`
bounds the strip by freed cap capacity (400,000) when no cap raise
occurs. Live reachability: vbETH's MetaMorpho vault currently reports
`maxDeposit(vbETH) == 0`, so vbETH deposits accumulate in the reserve;
the reserve percentage crosses 10% after roughly 303 ETH of net
deposits. Caveat: rebalancing toward the configured minimum reserve
is intended behaviour, and this mechanism is adjacent to the
previously reported auto-rebalance brick (P3-1); it is presented as a
conditional Low candidate, not a certainty.

## Run

```
forge test --match-contract ParamGovTest -vv
```

15 tests cover the full parameter-governance pass: rebalancer churn
bounds, early-exit races, pause asymmetry, transient-yield
crystallization, deposit-at-par into deficit (both configurations),
`setYieldVault` stranding and recovery cost, slippage extremes
(including the 50% tail-freeze bound), view overstatement under the
P3-1 brick, bank-run split, setter bounds census, evil-vault capture
mechanics, the reserve strip, and the maxWithdraw panic. Test
amounts are in 6-decimal mock units (10,000,000 = 10 units).

## Honest caveats

Harness deploys the production contracts (Part1+Part2+Initializer
singletons, TransparentUpgradeableProxies, MigrationManager) against
mock ERC-4626 vaults; the illiquid-vault mock models standard
ERC-4626 zero-liquidity behaviour (`maxWithdraw == 0`,
`previewWithdraw(0) == 0`). Deployed `_simulateWithdraw` source was
verified byte-identical to the harness source. No live vault is
illiquid today; both findings are conditional on vault-liquidity /
impairment states. No funds move in either proof beyond the stated
amounts.

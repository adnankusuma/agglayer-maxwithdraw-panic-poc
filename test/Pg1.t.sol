// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Pg1Base} from "./Pg1Base.sol";
import {LiquidityCappedVault, IlliquidVault} from "./Mocks.sol";
import {VaultBridgeToken} from "../src/VaultBridgeToken.sol";

/// @notice PG-1: VaultBridgeToken maxWithdraw/maxRedeem/preview* panic with
/// division by zero when the yield vault reports maxWithdraw == 0.
/// ERC-4626 requires maxWithdraw/maxRedeem to return 0 in that state, never revert.
contract Pg1Test is Pg1Base {
    /// @notice Original T13 cell: admin swaps the yield vault to a vault that
    /// reports zero liquidity; supply 12,000,000, reserve 6,000,000.
    function test_T13_maxWithdrawPanic_zeroVaultLiquidity() public {
        LiquidityCappedVault healthy = new LiquidityCappedVault(usdc);
        (VaultBridgeToken vb,,) = _deploySystem(address(healthy), 5e17); // 50% min reserve

        _deposit(vb, alice, 10_000_000 * U);
        assertEq(vb.maxWithdraw(alice), 10_000_000 * U, "control: healthy maxWithdraw");

        // Admin swaps the yield vault to one reporting zero liquidity.
        IlliquidVault illiq = new IlliquidVault(usdc);
        vm.prank(admin);
        _part2(vb).setYieldVault(address(illiq));

        _deposit(vb, bob, 2_000_000 * U);
        assertEq(vb.totalSupply(), 12_000_000 * U, "supply 12M");
        assertEq(vb.reservedAssets(), 6_000_000 * U, "reserve 6M");
        assertEq(illiq.balanceOf(address(vb)), 1_000_000 * U, "illiquid vault shares 1M");
        assertEq(illiq.maxWithdraw(address(vb)), 0, "vault reports zero liquidity");
        assertEq(illiq.previewWithdraw(0), 0, "previewWithdraw(0) succeeds with 0");

        // All four views panic instead of returning the reserve-backed amount.
        expectPanicDivZero();
        vb.maxWithdraw(alice);
        expectPanicDivZero();
        vb.maxRedeem(alice);
        expectPanicDivZero();
        vb.previewWithdraw(7_000_000 * U);
        expectPanicDivZero();
        vb.previewRedeem(7_000_000 * U);

        // A holder fully covered by the reserve is unaffected (control).
        assertEq(vb.maxWithdraw(bob), 2_000_000 * U, "bob covered by reserve");

        // The reserve itself is still withdrawable; only the views break.
        uint256 before = usdc.balanceOf(alice);
        _withdraw(vb, alice, 6_000_000 * U);
        assertEq(usdc.balanceOf(alice) - before, 6_000_000 * U, "reserve withdrawal succeeds");
    }

    /// @notice T13b: no vault swap. A liquidity-capped MetaMorpho-shaped vault is
    /// driven to zero liquidity through borrows (full utilization), in both the
    /// live reserve-0 configuration and a reserve-holding configuration.
    function test_T13b_maxWithdrawPanic_liquidityCappedVault() public {
        // ----- Variant (a): live configuration, reserve 0 -----
        {
            LiquidityCappedVault vault = new LiquidityCappedVault(usdc);
            (VaultBridgeToken vb,,) = _deploySystem(address(vault), 0); // live minReserve = 0

            _deposit(vb, alice, 10_000_000 * U);
            assertEq(vb.reservedAssets(), 0, "a: reserve 0");
            assertEq(vault.balanceOf(address(vb)), 10_000_000 * U, "a: vb holds 10M vault shares");
            assertEq(vb.maxWithdraw(alice), 10_000_000 * U, "a: control healthy maxWithdraw");

            // Borrowers draw all idle cash; nothing is repayable on demand.
            vault.lend(10_000_000 * U);
            assertEq(vault.maxWithdraw(address(vb)), 0, "a: vault maxWithdraw 0 at full utilization");
            assertEq(vault.previewWithdraw(0), 0, "a: previewWithdraw(0) succeeds with 0");
            assertEq(vault.convertToAssets(10_000_000 * U), 10_000_000 * U, "a: face value intact 10M");
            assertEq(vb.totalAssets(), 10_000_000 * U, "a: vb totalAssets still 10M");

            // ERC-4626 requires 0 here; every view panics instead.
            expectPanicDivZero();
            vb.maxWithdraw(alice);
            expectPanicDivZero();
            vb.maxRedeem(alice);
            expectPanicDivZero();
            vb.previewWithdraw(1);
            expectPanicDivZero();
            vb.previewRedeem(1);

            // Control: once liquidity returns, the same views answer normally.
            vault.repay(10_000_000 * U);
            assertEq(vb.maxWithdraw(alice), 10_000_000 * U, "a: views recover with liquidity");
        }

        // ----- Variant (b): reserve holds 6,000,000 of 12,000,000 supply -----
        {
            LiquidityCappedVault vault = new LiquidityCappedVault(usdc);
            (VaultBridgeToken vb,,) = _deploySystem(address(vault), 5e17); // 50% min reserve

            _deposit(vb, alice, 10_000_000 * U);
            _deposit(vb, bob, 2_000_000 * U);
            assertEq(vb.totalSupply(), 12_000_000 * U, "b: supply 12M");
            assertEq(vb.reservedAssets(), 6_000_000 * U, "b: reserve 6M");
            assertEq(vault.balanceOf(address(vb)), 6_000_000 * U, "b: staked shares 6M");
            assertEq(vb.maxWithdraw(alice), 10_000_000 * U, "b: control healthy maxWithdraw");

            // Full utilization through borrows; no vault swap.
            vault.lend(6_000_000 * U);
            assertEq(vault.maxWithdraw(address(vb)), 0, "b: vault maxWithdraw 0");
            assertEq(vault.previewWithdraw(0), 0, "b: previewWithdraw(0) succeeds with 0");

            // ERC-4626 requires maxWithdraw(alice) == 6,000,000 (the reserve);
            // all four views panic instead.
            expectPanicDivZero();
            vb.maxWithdraw(alice);
            expectPanicDivZero();
            vb.maxRedeem(alice);
            expectPanicDivZero();
            vb.previewWithdraw(7_000_000 * U);
            expectPanicDivZero();
            vb.previewRedeem(7_000_000 * U);

            // A holder fully covered by the reserve is unaffected (control).
            assertEq(vb.maxWithdraw(bob), 2_000_000 * U, "b: bob covered by reserve");

            // The reserve is still withdrawable; only the views break.
            uint256 before = usdc.balanceOf(alice);
            _withdraw(vb, alice, 6_000_000 * U);
            assertEq(usdc.balanceOf(alice) - before, 6_000_000 * U, "b: reserve withdrawal succeeds");
            assertEq(vb.reservedAssets(), 0, "b: reserve drained by withdrawal");
            assertEq(vb.totalSupply(), 6_000_000 * U, "b: supply 6M after withdrawal");
        }
    }

    /// @notice Control: with vault liquidity available, all views answer and
    /// withdrawals/redeems execute normally in both reserve configurations.
    function test_Control_healthyVaultViewsAnswer() public {
        LiquidityCappedVault vault = new LiquidityCappedVault(usdc);
        (VaultBridgeToken vb,,) = _deploySystem(address(vault), 5e17);

        _deposit(vb, alice, 10_000_000 * U);
        // Lend half the staked cash but keep it repayable: liquidity stays > 0.
        vault.lend(5_000_000 * U);
        vault.setMarketLiquidity(5_000_000 * U);

        assertEq(vb.maxWithdraw(alice), 10_000_000 * U, "maxWithdraw answers");
        assertEq(vb.maxRedeem(alice), 10_000_000 * U, "maxRedeem answers");
        assertEq(vb.previewWithdraw(4_000_000 * U), 4_000_000 * U, "previewWithdraw answers");
        assertEq(vb.previewRedeem(4_000_000 * U), 4_000_000 * U, "previewRedeem answers");

        uint256 before = usdc.balanceOf(alice);
        _withdraw(vb, alice, 10_000_000 * U);
        assertEq(usdc.balanceOf(alice) - before, 10_000_000 * U, "full withdrawal succeeds");
        assertEq(vb.totalSupply(), 0, "supply zero after exit");
    }
}

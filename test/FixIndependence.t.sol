// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Pg1Base} from "./Pg1Base.sol";
import {LiquidityCappedVault, MockBridge} from "./Mocks.sol";
import {VaultBridgeToken} from "../src/VaultBridgeToken.sol";
import {MigrationManager} from "../src/MigrationManager.sol";
import {GenericVaultBridgeTokenPg1Fix} from "../src/fixed/GenericVaultBridgeTokenPg1Fix.sol";
import {VaultBridgeTokenPart2Pg1Fix} from "../src/fixed/VaultBridgeTokenPart2Pg1Fix.sol";
import {GenericVaultBridgeTokenP31Fix} from "../src/fixed/GenericVaultBridgeTokenP31Fix.sol";
import {VaultBridgeTokenPart2P31Fix} from "../src/fixed/VaultBridgeTokenPart2P31Fix.sol";
import {GenericVaultBridgeTokenYs1Fix} from "../src/fixed/GenericVaultBridgeTokenYs1Fix.sol";
import {VaultBridgeTokenPart2Ys1Fix} from "../src/fixed/VaultBridgeTokenPart2Ys1Fix.sol";
import {GenericVaultBridgeToken} from "../src/vault-bridge-tokens/GenericVaultBridgeToken.sol";
import {VaultBridgeTokenPart2_821Fix} from "../src/fixed/VaultBridgeTokenPart2_821Fix.sol";

/// @notice Fix-independence cells (Phase 5.5 gate 2): applying a sibling
/// finding's fix must leave PG-1's panic intact, and applying PG-1's fix must
/// leave each sibling defect intact. Siblings: P3-1 (auto-rebalance brick),
/// YS-1 (unrealized bad-debt window), #821 (completeMigration underflow).
contract FixIndependenceTest is Pg1Base {
    function _pg1FixedSystem(address vault, uint256 minReserve)
        internal
        returns (VaultBridgeToken vb, MigrationManager mm, MockBridge bridge)
    {
        (vb, mm, bridge) = _deploySystemCustom(
            address(new GenericVaultBridgeTokenPg1Fix()), address(new VaultBridgeTokenPart2Pg1Fix()), vault, minReserve
        );
    }

    function _p31FixedSystem(address vault, uint256 minReserve) internal returns (VaultBridgeToken vb) {
        (vb,,) = _deploySystemCustom(
            address(new GenericVaultBridgeTokenP31Fix()), address(new VaultBridgeTokenPart2P31Fix()), vault, minReserve
        );
    }

    function _ys1FixedSystem(address vault, uint256 minReserve) internal returns (VaultBridgeToken vb) {
        (vb,,) = _deploySystemCustom(
            address(new GenericVaultBridgeTokenYs1Fix()), address(new VaultBridgeTokenPart2Ys1Fix()), vault, minReserve
        );
    }

    /// @notice FI-1: PG-1 fix applied -> P3-1 auto-rebalance brick still fires.
    function test_FI1_pg1Fix_p31BrickPersists() public {
        LiquidityCappedVault vault = new LiquidityCappedVault(usdc);
        (VaultBridgeToken vb,,) = _pg1FixedSystem(address(vault), 5e17);

        _deposit(vb, alice, 10_000_000 * U);
        vault.lend(5_000_000 * U);
        vault.setMarketLiquidity(5_000_000 * U);
        vault.writeDown(250_000 * U); // 5% vault loss, market stays liquid
        assertEq(vault.convertToAssets(5_000_000 * U), 4_750_000 * U, "staked face 4.75M after loss");

        _withdraw(vb, alice, 4_900_000 * U); // tranche keeping reserve% > 1%
        assertEq(vb.reservedAssets(), 100_000 * U, "reserve 100k");
        assertEq(vb.totalSupply(), 5_100_000 * U, "supply 5.1M");
        // PG-1 fix is active and liquidity is positive: the view answers.
        assertEq(vb.maxWithdraw(alice), 100_000 * U, "view answers reserve amount");

        // The next reserve-funded withdrawal still bricks through auto-rebalance.
        uint256 expectedBurned = vault.previewWithdraw(2_500_000 * U);
        vm.expectRevert(
            abi.encodeWithSignature(
                "ExcessiveYieldVaultSharesBurned(uint256,uint256)", expectedBurned, 2_500_000 * U
            )
        );
        vm.prank(alice);
        vb.withdraw(100_000 * U, alice, alice);
    }

    /// @notice FI-2: P3-1 fix applied -> brick gone, PG-1 panic still fires.
    function test_FI2_p31Fix_pg1PanicPersists() public {
        // Leg 1: the P3-1 fix removes the brick.
        {
            LiquidityCappedVault vault = new LiquidityCappedVault(usdc);
            VaultBridgeToken vb = _p31FixedSystem(address(vault), 5e17);
            _deposit(vb, alice, 10_000_000 * U);
            vault.lend(5_000_000 * U);
            vault.setMarketLiquidity(5_000_000 * U);
            vault.writeDown(250_000 * U);

            uint256 before = usdc.balanceOf(alice);
            _withdraw(vb, alice, 4_900_000 * U);
            _withdraw(vb, alice, 100_000 * U); // bricked without the fix
            assertEq(usdc.balanceOf(alice) - before, 5_000_000 * U, "both tranches pay out");
            assertEq(vb.reservedAssets(), 0, "reserve drained, rebalance skipped");
        }
        // Leg 2: PG-1 panic persists under the P3-1 fix.
        {
            LiquidityCappedVault vault = new LiquidityCappedVault(usdc);
            VaultBridgeToken vb = _p31FixedSystem(address(vault), 5e17);
            _deposit(vb, alice, 10_000_000 * U);
            _deposit(vb, bob, 2_000_000 * U);
            vault.lend(6_000_000 * U);
            assertEq(vault.maxWithdraw(address(vb)), 0, "vault at zero liquidity");

            expectPanicDivZero();
            vb.maxWithdraw(alice);
            expectPanicDivZero();
            vb.maxRedeem(alice);
            expectPanicDivZero();
            vb.previewWithdraw(7_000_000 * U);
            expectPanicDivZero();
            vb.previewRedeem(7_000_000 * U);

            _withdraw(vb, alice, 6_000_000 * U);
        }
    }

    /// @notice FI-3: PG-1 fix applied -> YS-1 unrealized bad-debt window still transfers value.
    function test_FI3_pg1Fix_ys1WindowPersists() public {
        LiquidityCappedVault vault = new LiquidityCappedVault(usdc);
        (VaultBridgeToken vb,,) = _pg1FixedSystem(address(vault), 0);

        _deposit(vb, alice, 5_000_000 * U);
        _deposit(vb, bob, 5_000_000 * U);
        vault.lend(10_000_000 * U);

        // PG-1 fix is active: at zero liquidity the views answer 0, no panic.
        assertEq(vb.maxWithdraw(alice), 0, "fixed view returns 0 at zero liquidity");
        assertEq(vb.maxRedeem(alice), 0, "fixed maxRedeem returns 0");

        // Open the YS-1 window: liquid market, +100k face interest, 500k unrealized bad debt.
        vault.setMarketLiquidity(10_000_000 * U);
        vault.accrueInterest(100_000 * U);
        vault.setUnrealizedBadDebt(500_000 * U);
        assertEq(vault.totalAssets(), 10_100_000 * U, "face NAV 10.1M");
        assertEq(vault.recoverableAssets(), 9_600_000 * U, "recoverable 9.6M");
        (bool positive, uint256 difference) = vb.backingDifference();
        assertTrue(positive, "solvency gate reads surplus");
        assertEq(difference, 100_000 * U, "phantom surplus 100k");
        assertEq(vb.yield(), 100_000 * U, "phantom yield 100k");

        // Phantom yield mints against insolvent loans.
        vm.prank(admin);
        _part2(vb).collectYield();
        assertEq(vb.balanceOf(yieldRecipient), 100_000 * U, "phantom yield minted");

        // Early exiter leaves at par.
        uint256 before = usdc.balanceOf(alice);
        _withdraw(vb, alice, 5_000_000 * U);
        assertEq(usdc.balanceOf(alice) - before, 5_000_000 * U, "alice exits at par");

        // Losses realize; the tail is frozen despite 4.5M of vault liquidity.
        vault.realizeLoss();
        assertEq(vault.availableLiquidity(), 4_500_000 * U, "4.5M liquidity remains");
        assertEq(vb.maxWithdraw(bob), 0, "bob maxWithdraw 0 after realization");
        // Even withdrawing exactly the vault's reported maxWithdraw reverts on solvency.
        uint256 expectedBurned = vault.previewWithdraw(4_500_000 * U);
        vm.expectRevert(
            abi.encodeWithSignature(
                "ExcessiveYieldVaultSharesBurned(uint256,uint256)", expectedBurned, 4_500_000 * U
            )
        );
        vm.prank(bob);
        vb.withdraw(4_500_000 * U, bob, bob);
        // And a full par exit reverts as well.
        vm.expectRevert(abi.encodeWithSignature("AssetsTooLarge(uint256,uint256)", 4_500_000 * U, 5_000_000 * U));
        vm.prank(bob);
        vb.withdraw(5_000_000 * U, bob, bob);
    }

    /// @notice FI-4: YS-1 fix applied -> window transfer gone, PG-1 panic still fires.
    function test_FI4_ys1Fix_pg1PanicPersists() public {
        // Leg 1: the YS-1 fix removes the window transfer.
        {
            LiquidityCappedVault vault = new LiquidityCappedVault(usdc);
            VaultBridgeToken vb = _ys1FixedSystem(address(vault), 0);
            _deposit(vb, alice, 5_000_000 * U);
            _deposit(vb, bob, 5_000_000 * U);
            vault.lend(10_000_000 * U);
            vault.setMarketLiquidity(10_000_000 * U);
            vault.accrueInterest(100_000 * U);
            vault.setUnrealizedBadDebt(500_000 * U);

            (bool positive, uint256 difference) = vb.backingDifference();
            assertFalse(positive, "recoverable NAV reads deficit");
            assertEq(difference, 400_000 * U, "deficit 400k");
            assertEq(vb.yield(), 0, "no phantom yield");

            vm.expectRevert(abi.encodeWithSignature("NoYield()"));
            vm.prank(admin);
            _part2(vb).collectYield();

            // Exits are haircut pro-rata: each 5M holder receives 4.8M.
            uint256 aliceBefore = usdc.balanceOf(alice);
            _withdraw(vb, alice, 5_000_000 * U);
            assertEq(usdc.balanceOf(alice) - aliceBefore, 4_800_000 * U, "alice haircut to 4.8M");
            uint256 bobBefore = usdc.balanceOf(bob);
            _withdraw(vb, bob, 5_000_000 * U);
            assertEq(usdc.balanceOf(bob) - bobBefore, 4_800_000 * U, "bob haircut to 4.8M");
            assertEq(vb.totalSupply(), 0, "supply zero after pro-rata exits");
        }
        // Leg 2: PG-1 panic persists under the YS-1 fix.
        {
            LiquidityCappedVault vault = new LiquidityCappedVault(usdc);
            VaultBridgeToken vb = _ys1FixedSystem(address(vault), 0);
            _deposit(vb, alice, 10_000_000 * U);
            vault.lend(10_000_000 * U);
            assertEq(vault.maxWithdraw(address(vb)), 0, "vault at zero liquidity");

            expectPanicDivZero();
            vb.maxWithdraw(alice);
            expectPanicDivZero();
            vb.maxRedeem(alice);
            expectPanicDivZero();
            vb.previewWithdraw(1);
            expectPanicDivZero();
            vb.previewRedeem(1);
        }
    }

    /// @notice FI-5a: PG-1 fix applied -> #821 completeMigration underflow still fires.
    function test_FI5a_pg1Fix_821UnderflowPersists() public {
        LiquidityCappedVault vault = new LiquidityCappedVault(usdc);
        (VaultBridgeToken vb, MigrationManager mm, MockBridge bridge) = _pg1FixedSystem(address(vault), 0);

        _deposit(vb, alice, 10_000_000 * U);
        vault.lend(10_000_000 * U);
        assertEq(vb.maxWithdraw(alice), 0, "PG-1 fix active: view returns 0");

        _configureConverter(mm, vb);
        usdc.mint(address(mm), 2_000_000 * U);
        // Surplus migration: assets (1.5M) exceed requiredAssets for 1M shares.
        expectPanicUnderflow();
        bridge.deliverCompleteMigration(mm, converter, 1, 1_000_000 * U, 1_500_000 * U);
    }

    /// @notice FI-5b: #821 fix applied -> surplus migration completes, PG-1 panic still fires.
    function test_FI5b_821Fix_pg1PanicPersists() public {
        // Leg 1: the #821 fix lets the surplus migration complete.
        {
            LiquidityCappedVault vault = new LiquidityCappedVault(usdc);
            (VaultBridgeToken vb, MigrationManager mm, MockBridge bridge) = _deploySystemCustom(
                address(new GenericVaultBridgeToken()), address(new VaultBridgeTokenPart2_821Fix()), address(vault), 0
            );
            _deposit(vb, alice, 10_000_000 * U);
            _configureConverter(mm, vb);
            usdc.mint(address(mm), 2_000_000 * U);
            bridge.deliverCompleteMigration(mm, converter, 1, 1_000_000 * U, 1_500_000 * U);
            assertEq(vb.totalSupply(), 11_000_000 * U, "migration minted 1M shares");
            assertEq(usdc.balanceOf(address(mm)), 500_000 * U, "MM paid out 1.5M");
        }
        // Leg 2: PG-1 panic persists under the #821 fix.
        {
            LiquidityCappedVault vault = new LiquidityCappedVault(usdc);
            (VaultBridgeToken vb,,) = _deploySystemCustom(
                address(new GenericVaultBridgeToken()), address(new VaultBridgeTokenPart2_821Fix()), address(vault), 0
            );
            _deposit(vb, alice, 10_000_000 * U);
            vault.lend(10_000_000 * U);

            expectPanicDivZero();
            vb.maxWithdraw(alice);
            expectPanicDivZero();
            vb.maxRedeem(alice);
            expectPanicDivZero();
            vb.previewWithdraw(1);
            expectPanicDivZero();
            vb.previewRedeem(1);
        }
    }
}

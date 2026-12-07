// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {VbBase} from "./VbBase.sol";
import {VaultBridgeToken} from "../../src/VaultBridgeToken.sol";
import {VaultBridgeTokenPart2} from "../../src/VaultBridgeTokenPart2.sol";
import {FeeERC20, MockYieldVault} from "./Mocks.sol";
import {IERC20} from "@ozfull/contracts/token/ERC20/IERC20.sol";
import {TransparentUpgradeableProxy} from "@ozfull/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {GenericVaultBridgeToken} from "../../src/vault-bridge-tokens/GenericVaultBridgeToken.sol";

/// @notice Pass-3 directed tests: each test either proves a kill (candidate dies with exact numbers)
/// or reproduces a candidate's mechanism. Numbers asserted exactly.
contract VbDirectedTest is VbBase {
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal attacker = makeAddr("attacker");

    function setUp() public {
        _deploySystem(0, 1e16); // live config: minReserve 0%, slippage 1%
    }

    // ---------- token-integration footguns ----------

    /// Fee-on-transfer underlying: deposit must revert (exact-delta receive check).
    function test_feeOnTransfer_depositReverts() public {
        FeeERC20 fee = new FeeERC20(100); // 1% fee
        MockYieldVault feeVault = new MockYieldVault(IERC20(address(fee)));
        GenericVaultBridgeToken impl = new GenericVaultBridgeToken();
        VaultBridgeToken.InitializationParameters memory p = VaultBridgeToken.InitializationParameters({
            owner: admin,
            name: "vbFee",
            symbol: "vbFEE",
            underlyingToken: address(fee),
            minimumReservePercentage: 0,
            yieldVault: address(feeVault),
            yieldRecipient: yieldRecipient,
            lxlyBridge: address(bridge),
            minimumYieldVaultDeposit: 0,
            migrationManager: address(mm),
            yieldVaultMaximumSlippagePercentage: 1e16,
            vaultBridgeTokenPart2: address(part2)
        });
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
            address(impl), proxyAdminOwner, abi.encodeCall(GenericVaultBridgeToken.initialize, (address(initializer), p))
        );
        GenericVaultBridgeToken vbFee = GenericVaultBridgeToken(payable(address(proxy)));

        fee.mint(alice, 1_000_000);
        vm.startPrank(alice);
        fee.approve(address(vbFee), type(uint256).max);
        vm.expectRevert(
            abi.encodeWithSelector(VaultBridgeToken.InsufficientUnderlyingTokenReceived.selector, 990_000, 1_000_000)
        );
        vbFee.deposit(1_000_000, alice);
        vm.stopPrank();
    }

    /// Stray direct donation: invisible to accounting, stranded, not extractable by anyone.
    function test_strayDonation_strandedNotExtractable() public {
        _fundUser(alice, 1_000_000);
        vm.prank(alice);
        vb.deposit(1_000_000, alice);

        // Attacker donates directly (bypasses deposit accounting).
        underlying.mint(attacker, 500_000);
        vm.prank(attacker);
        underlying.transfer(address(vb), 500_000);

        assertEq(vb.totalAssets(), 1_000_000, "donation must not change totalAssets");
        assertEq(vb.yield(), 0, "donation must not create yield");
        assertEq(vb.reservedAssets(), 0);

        // Alice redeems everything: gets exactly her 1:1, donation stays stranded.
        vm.prank(alice);
        uint256 got = vb.redeem(1_000_000, alice, alice);
        assertEq(got, 1_000_000);
        assertEq(underlying.balanceOf(address(vb)), 500_000, "stray donation stranded");
        assertEq(vb.totalSupply(), 0);
        assertEq(vb.totalAssets(), 0, "stranded donation not counted as backing");
    }

    /// First-depositor / donation inflation: conversion is pure 1:1, no price to inflate.
    function test_firstDepositor_noInflation() public {
        _fundUser(attacker, 1_000_000);
        _fundUser(alice, 1_000_000);
        vm.prank(attacker);
        vb.deposit(1, attacker); // 1 wei first deposit
        vm.prank(attacker);
        underlying.transfer(address(vb), 999_999); // donation attempt
        vm.prank(alice);
        uint256 shares = vb.deposit(1_000_000, alice);
        assertEq(shares, 1_000_000, "alice shares unaffected by donation");
        vm.prank(alice);
        assertEq(vb.redeem(shares, alice, alice), 1_000_000, "alice round-trips exactly");
    }

    // ---------- two-step value attribution (yield) ----------

    /// Deposit/withdraw around collectYield must not change collectable yield.
    function test_yieldAttribution_noSandwich() public {
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);

        // Vault earns 1_000_000 (10%).
        underlying.mint(address(vault), 1_000_000);
        assertEq(vb.yield(), 1_000_000);

        // Attacker deposits just before collection.
        _fundUser(attacker, 5_000_000);
        vm.prank(attacker);
        vb.deposit(5_000_000, attacker);
        assertEq(vb.yield(), 1_000_000, "deposit must not change yield");

        vm.prank(collector);
        VaultBridgeTokenPart2(payable(address(vb))).collectYield();
        assertEq(vb.balanceOf(yieldRecipient), 1_000_000, "recipient gets exactly the yield");
        assertEq(vb.yield(), 0);

        // Attacker exits whole: no yield captured.
        vm.prank(attacker);
        assertEq(vb.redeem(5_000_000, attacker, attacker), 5_000_000);

        // Withdraw-before-collect variant: fresh yield, alice withdraws half first.
        underlying.mint(address(vault), 500_000);
        assertEq(vb.yield(), 500_000);
        vm.prank(alice);
        vb.withdraw(5_000_000, alice, alice);
        assertEq(vb.yield(), 500_000, "withdraw must not change yield");
    }

    /// burn + re-collect loop creates no value.
    function test_burnRecollect_noValueCreation() public {
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        underlying.mint(address(vault), 1_000_000);
        vm.prank(collector);
        VaultBridgeTokenPart2(payable(address(vb))).collectYield();
        assertEq(vb.balanceOf(yieldRecipient), 1_000_000);

        vm.prank(yieldRecipient);
        VaultBridgeTokenPart2(payable(address(vb))).burn(1_000_000);
        assertEq(vb.yield(), 1_000_000, "burned yield becomes collectable again");
        vm.prank(collector);
        VaultBridgeTokenPart2(payable(address(vb))).collectYield();
        assertEq(vb.balanceOf(yieldRecipient), 1_000_000, "re-collect restores exactly, no more");

        // Recipient redeems: total out == yield earned, alice backing intact.
        vm.prank(yieldRecipient);
        assertEq(vb.redeem(1_000_000, yieldRecipient, yieldRecipient), 1_000_000);
        vm.prank(alice);
        assertEq(vb.redeem(10_000_000, alice, alice), 10_000_000);
    }

    /// donateAsYield: donor funds become recipient yield, donor gets nothing back.
    function test_donateAsYield_flowsToRecipientOnly() public {
        _fundUser(alice, 1_000_000);
        vm.prank(alice);
        vb.deposit(1_000_000, alice);
        _fundUser(attacker, 200_000);
        vm.prank(attacker);
        VaultBridgeTokenPart2(payable(address(vb))).donateAsYield(200_000);
        assertEq(vb.yield(), 200_000);
        assertEq(vb.balanceOf(attacker), 0);
        vm.prank(collector);
        VaultBridgeTokenPart2(payable(address(vb))).collectYield();
        assertEq(vb.balanceOf(yieldRecipient), 200_000);
    }

    // ---------- migration (#821 class) ----------

    /// assets == shares: completes, backing conserved, vb locked in bridge.
    function test_migration_assetsEqShares_succeeds() public {
        _completeMigration(1_000_000, 1_000_000);
        assertEq(vb.totalSupply(), 1_000_000);
        assertEq(vb.totalAssets(), 1_000_000, "backing == supply after migration");
        assertEq(vb.balanceOf(address(bridge)), 1_000_000, "vb locked in bridge");
        assertEq(underlying.balanceOf(address(mm)), 0, "MM fully pulled");
        assertEq(bridge.leafCount(), 1);
    }

    /// #821 repro: assets > shares underflows (panic 0x11), migration bricks, assets stranded in MM.
    function test_migration_assetsGtShares_underflows821() public {
        underlying.mint(address(mm), 1_100_000); // asset leaf claimed first
        bytes memory data = abi.encode(uint8(0), abi.encode(uint256(1_000_000), uint256(1_100_000)));
        vm.prank(address(bridge));
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x11));
        mm.onMessageReceived(converter, NETWORK_Y, data);
        // Retry also fails; funds stranded (no sweep path on MM).
        vm.prank(address(bridge));
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x11));
        mm.onMessageReceived(converter, NETWORK_Y, data);
        assertEq(underlying.balanceOf(address(mm)), 1_100_000, "assets stranded in MigrationManager");
        assertEq(vb.totalSupply(), 0);
    }

    /// assets < shares: fund covers discrepancy; without fund reverts, donation unblocks (documented flow).
    function test_migration_assetsLtShares_fundFlow() public {
        // No fund: revert CannotCompleteMigration.
        underlying.mint(address(mm), 900_000);
        bytes memory data = abi.encode(uint8(0), abi.encode(uint256(1_000_000), uint256(900_000)));
        vm.prank(address(bridge));
        vm.expectRevert(
            abi.encodeWithSelector(VaultBridgeToken.CannotCompleteMigration.selector, 1_000_000, 900_000, 0)
        );
        mm.onMessageReceived(converter, NETWORK_Y, data);

        // Anyone tops up the fund; retry succeeds.
        _fundUser(bob, 100_000);
        vm.prank(bob);
        VaultBridgeTokenPart2(payable(address(vb))).donateForCompletingMigration(100_000);
        assertEq(vb.migrationFeesFund(), 100_000);

        vm.prank(address(bridge));
        mm.onMessageReceived(converter, NETWORK_Y, data);
        assertEq(vb.migrationFeesFund(), 0, "fund consumed exactly");
        assertEq(vb.totalSupply(), 1_000_000);
        assertEq(vb.totalAssets(), 1_000_000, "900k assets + 100k fund == 1M backing");
    }

    /// Message before asset: reverts on insufficient MM balance; succeeds after asset lands (retryable, not bricked).
    function test_migration_messageBeforeAsset_retryable() public {
        bytes memory data = abi.encode(uint8(0), abi.encode(uint256(1_000_000), uint256(1_000_000)));
        vm.prank(address(bridge));
        vm.expectRevert(); // SafeERC20 insufficient balance
        mm.onMessageReceived(converter, NETWORK_Y, data);

        underlying.mint(address(mm), 1_000_000); // asset leaf claimed
        vm.prank(address(bridge));
        mm.onMessageReceived(converter, NETWORK_Y, data);
        assertEq(vb.totalSupply(), 1_000_000);
    }

    /// Cross-migration pairing: two migrations, message2 completes against asset1+2 pool; totals conserved.
    function test_migration_crossPairing_conserves() public {
        underlying.mint(address(mm), 3_000_000); // both asset leaves claimed
        bytes memory d1 = abi.encode(uint8(0), abi.encode(uint256(1_000_000), uint256(1_000_000)));
        bytes memory d2 = abi.encode(uint8(0), abi.encode(uint256(2_000_000), uint256(2_000_000)));
        vm.prank(address(bridge));
        mm.onMessageReceived(converter, NETWORK_Y, d2); // second message first
        vm.prank(address(bridge));
        mm.onMessageReceived(converter, NETWORK_Y, d1);
        assertEq(vb.totalSupply(), 3_000_000);
        assertEq(vb.totalAssets(), 3_000_000);
        assertEq(underlying.balanceOf(address(mm)), 0);
    }

    /// completeMigration guards: only MigrationManager; originNetwork != lxlyId; shares > 0.
    function test_migration_guards() public {
        vm.prank(attacker);
        vm.expectRevert(VaultBridgeToken.Unauthorized.selector);
        VaultBridgeTokenPart2(payable(address(vb))).completeMigration(NETWORK_Y, 100, 100);

        vm.prank(address(mm));
        vm.expectRevert(VaultBridgeToken.InvalidOriginNetwork.selector);
        VaultBridgeTokenPart2(payable(address(vb))).completeMigration(0, 100, 100);

        vm.prank(address(mm));
        vm.expectRevert(VaultBridgeToken.InvalidShares.selector);
        VaultBridgeTokenPart2(payable(address(vb))).completeMigration(NETWORK_Y, 0, 0);
    }

    /// Unconfigured origin: MigrationManager rejects (confused-deputy kill).
    function test_migration_unconfiguredOrigin_reverts() public {
        bytes memory data = abi.encode(uint8(0), abi.encode(uint256(100), uint256(100)));
        vm.prank(address(bridge));
        vm.expectRevert(); // Unauthorized (vbToken == 0)
        mm.onMessageReceived(attacker, NETWORK_Y, data);

        vm.prank(address(bridge));
        vm.expectRevert();
        mm.onMessageReceived(converter, 99, data); // wrong network

        // Non-bridge caller rejected outright.
        vm.prank(attacker);
        vm.expectRevert();
        mm.onMessageReceived(converter, NETWORK_Y, data);
    }

    /// Unknown instruction enum value: abi.decode reverts, nullifier not silently consumed (bridge-side tx reverts).
    function test_migration_unknownInstruction_reverts() public {
        bytes memory data = abi.encode(uint8(7), abi.encode(uint256(100), uint256(100)));
        vm.prank(address(bridge));
        vm.expectRevert();
        mm.onMessageReceived(converter, NETWORK_Y, data);
    }

    // ---------- claimAndRedeem ----------

    /// Third-party claimAndRedeem against a victim reverts on allowance; self claimAndRedeem works.
    function test_claimAndRedeem_allowanceGate() public {
        _fundUser(alice, 2_000_000);
        vm.prank(alice);
        vb.deposit(2_000_000, alice);
        // Simulate bridge holding alice's returning vbTokens (locked on L1).
        vm.prank(alice);
        vb.transfer(address(bridge), 1_000_000);

        bytes32[32] memory proof;
        // Attacker tries to claim alice's leaf and redeem to self.
        vm.prank(attacker);
        vm.expectRevert(); // ERC20InsufficientAllowance in _withdraw
        vb.claimAndRedeem(proof, proof, 0, bytes32(0), bytes32(0), alice, 1_000_000, attacker, "");

        // Alice claims her own leaf and redeems.
        vm.prank(alice);
        uint256 assets = vb.claimAndRedeem(proof, proof, 0, bytes32(0), bytes32(0), alice, 1_000_000, alice, "");
        assertEq(assets, 1_000_000);
        assertEq(underlying.balanceOf(alice), 1_000_000);
    }

    // ---------- pause coverage ----------

    function test_pauseCoverage() public {
        _fundUser(alice, 1_000_000);
        vm.prank(alice);
        vb.deposit(1_000_000, alice);
        underlying.mint(address(vault), 100_000);

        vm.prank(pauser);
        VaultBridgeTokenPart2(payable(address(vb))).pause();

        vm.prank(alice);
        vm.expectRevert();
        vb.deposit(1, alice);
        vm.prank(alice);
        vm.expectRevert();
        vb.redeem(1, alice, alice);
        vm.prank(alice);
        vm.expectRevert();
        vb.transfer(bob, 1);
        vm.prank(alice);
        vm.expectRevert();
        VaultBridgeTokenPart2(payable(address(vb))).donateForCompletingMigration(1);

        // Documented restore/collect paths remain open while paused.
        vm.prank(collector);
        VaultBridgeTokenPart2(payable(address(vb))).collectYield();
        assertEq(vb.balanceOf(yieldRecipient), 100_000);
        _fundUser(bob, 50_000);
        vm.prank(bob);
        VaultBridgeTokenPart2(payable(address(vb))).donateAsYield(50_000);

        vm.prank(admin);
        VaultBridgeTokenPart2(payable(address(vb))).unpause();
        vm.prank(alice);
        vb.redeem(1_000_000, alice, alice);
    }

    // ---------- vault loss / slippage freeze ----------

    /// Vault loses 5% (> 1% slippage): vault-side withdrawals revert; reserve still pays; admin raising slippage recovers.
    function test_vaultLoss_freezeAndRecovery() public {
        _deploySystem(0, 1e16);
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        assertEq(vb.reservedAssets(), 0, "all staked at minReserve 0");

        vault.realizeLoss(500_000); // 5% bad debt
        (bool positive, uint256 diff) = vb.backingDifference();
        assertFalse(positive);
        assertEq(diff, 500_000);

        // Withdrawal needing vault assets reverts (solvency ratio check).
        vm.prank(alice);
        vm.expectRevert();
        vb.withdraw(1_000_000, alice, alice);

        // Admin raises slippage to 10%: withdrawals resume at the lossy rate; loss socialized by design.
        vm.prank(admin);
        VaultBridgeTokenPart2(payable(address(vb))).setYieldVaultMaximumSlippagePercentage(1e17);
        vm.prank(alice);
        uint256 got = vb.redeem(1_000_000, alice, alice);
        assertEq(got, 1_000_000, "1:1 payout resumes; remaining holders bear the 5% shortfall");
        (bool pos2, uint256 diff2) = vb.backingDifference();
        assertFalse(pos2);
        assertEq(diff2, 500_000, "shortfall persists against remaining supply");
    }

    /// CANDIDATE (pass 3): with minimumReservePercentage >= 10%, a fully reserve-funded withdrawal
    /// is bricked by the post-withdraw best-effort auto-rebalance: _withdrawFromYieldVault's solvency
    /// require reverts when vault loss > slippage, unwinding the user's withdrawal.
    function test_vaultLoss_reserveWithdrawBrickedByAutoRebalance() public {
        _deploySystem(5e17, 1e16); // 50% min reserve, 1% slippage
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        assertEq(vb.reservedAssets(), 5_000_000);
        assertEq(vb.stakedAssets(), 5_000_000);

        vault.realizeLoss(250_000); // 5% loss on staked half (> 1% slippage)

        // Tranche that keeps reserve% > 1% succeeds (pure reserve payout).
        vm.prank(alice);
        uint256 got = vb.withdraw(4_900_000, alice, alice);
        assertEq(got, 4_900_000);
        assertEq(vb.reservedAssets(), 100_000);
        assertEq(vb.totalSupply(), 5_100_000);

        // Next withdrawal drops reserve% <= 1% -> auto-rebalance -> solvency require reverts -> bricked,
        // even though the 100_000 reserve fully funds it.
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(VaultBridgeToken.ExcessiveYieldVaultSharesBurned.selector, 2_631_579, 2_500_000)
        );
        vb.withdraw(100_000, alice, alice);

        // Admin recovery: raise slippage -> withdrawal + rebalance succeed.
        vm.prank(admin);
        VaultBridgeTokenPart2(payable(address(vb))).setYieldVaultMaximumSlippagePercentage(1e17);
        vm.prank(alice);
        assertEq(vb.withdraw(100_000, alice, alice), 100_000);
    }

    /// Control: live config (minReserve = 0) has no auto-rebalance; reserve-funded withdrawal works during vault loss.
    function test_vaultLoss_liveConfig_reserveWithdrawWorks() public {
        _deploySystem(0, 1e16);
        vault.setDepositCap(5_000_000); // force half into reserve
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        assertEq(vb.reservedAssets(), 5_000_000);

        vault.realizeLoss(250_000); // 5% loss on staked half
        vm.prank(alice);
        uint256 got = vb.withdraw(5_000_000, alice, alice);
        assertEq(got, 5_000_000, "live config: reserve withdrawal unaffected");
    }

    // ---------- vault misbehavior boundaries ----------

    /// Vault deposit reverts (all data shapes): deposit falls back to reserve, no brick.
    function test_vaultDepositRevert_fallsBackToReserve() public {
        _fundUser(alice, 1_000_000);
        for (uint8 mode = 1; mode <= 3; mode++) {
            vault.setDepositRevertMode(mode);
            uint256 before = vb.reservedAssets();
            vm.prank(alice);
            vb.deposit(100_000, alice);
            assertEq(vb.reservedAssets(), before + 100_000, "failed vault deposit reserves instead");
        }
        vault.setDepositRevertMode(0);
        vm.prank(alice);
        assertEq(vb.redeem(300_000, alice, alice), 300_000);
    }

    /// Vault convertToAssets reverts: stakedAssets() breaks -> deposit reverts (integration boundary, documented assumption).
    function test_vaultConvertReverts_depositReverts() public {
        _fundUser(alice, 1_000_000);
        vm.prank(alice);
        vb.deposit(500_000, alice);
        vault.setConvertReverts(true);
        vm.prank(alice);
        vm.expectRevert();
        vb.deposit(100_000, alice);
        vault.setConvertReverts(false);
        vm.prank(alice);
        vb.deposit(100_000, alice); // recovers when vault behaves
    }

    /// Vault deposit cap: excess reserves, no revert.
    function test_vaultDepositCap_reservesExcess() public {
        vault.setDepositCap(400_000);
        _fundUser(alice, 1_000_000);
        vm.prank(alice);
        vb.deposit(1_000_000, alice);
        assertEq(vb.reservedAssets(), 600_000);
        assertEq(vb.stakedAssets(), 400_000);
        assertEq(vb.totalAssets(), 1_000_000);
    }

    /// Reentrant yield vault: callback into vbToken during deposit/withdraw is blocked by transient guard.
    function test_reentrantVault_blocked() public {
        _fundUser(alice, 1_000_000);
        vm.prank(alice);
        vb.deposit(500_000, alice);

        bytes memory reenterData = abi.encodeWithSelector(VaultBridgeToken.withdraw.selector, 1, address(vault), alice);
        vault.setReenter(address(vb), reenterData, true, true);

        vm.prank(alice);
        vb.deposit(100_000, alice);
        assertFalse(vault.lastReenterSucceeded(), "reentry during deposit blocked");

        vm.prank(alice);
        vb.withdraw(100_000, alice, alice);
        assertFalse(vault.lastReenterSucceeded(), "reentry during withdraw blocked");
    }

    // ---------- rebalance bounds ----------

    function test_rebalanceReserve_bounds() public {
        _deploySystem(5e17, 1e16); // 50% min reserve
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        assertEq(vb.reservedAssets(), 5_000_000);

        // Non-rebalancer cannot rebalance.
        vm.prank(attacker);
        vm.expectRevert();
        VaultBridgeTokenPart2(payable(address(vb))).rebalanceReserve();

        // Yield accrues in vault; reserve% drops below 50% of supply+yield? reserve target is on supply only.
        underlying.mint(address(vault), 1_000_000);
        vm.prank(collector);
        VaultBridgeTokenPart2(payable(address(vb))).collectYield(); // supply now 11M; min reserve = 5.5M > 5M reserve
        vm.prank(rebalancer);
        VaultBridgeTokenPart2(payable(address(vb))).rebalanceReserve();
        assertEq(vb.reservedAssets(), 5_500_000, "rebalanced up to 50% of new supply");
        assertEq(vb.totalAssets(), 11_000_000, "backing conserved across rebalance");
    }

    // ---------- Part2 singleton inertness ----------

    /// Direct calls on the Part2 singleton: storage empty, guarded functions revert; no value path.
    function test_part2Singleton_inert() public {
        vm.prank(attacker);
        vm.expectRevert();
        part2.completeMigration(NETWORK_Y, 100, 100);
        vm.prank(attacker);
        vm.expectRevert();
        part2.collectYield();
        vm.prank(attacker);
        vm.expectRevert();
        part2.rebalanceReserve();
        assertEq(underlying.balanceOf(address(part2)), 0);
    }

    // ---------- depositAndBridge ----------

    function test_depositAndBridge_locksInBridge() public {
        _fundUser(alice, 1_000_000);
        vm.prank(alice);
        uint256 shares = vb.depositAndBridge(1_000_000, alice, NETWORK_Y, false);
        assertEq(shares, 1_000_000);
        assertEq(vb.balanceOf(address(bridge)), 1_000_000);
        assertEq(vb.balanceOf(alice), 0);
        assertEq(vb.totalAssets(), 1_000_000);

        vm.prank(alice);
        vm.expectRevert(VaultBridgeToken.InvalidDestinationNetworkId.selector);
        vb.depositAndBridge(1, alice, 0, false);
    }

    // ---------- VbETH paths ----------

    function test_vbEth_depositWithdrawExact() public {
        vm.deal(alice, 10 ether);
        vm.prank(alice);
        uint256 shares = vbEth.depositGasToken{value: 3 ether}(alice);
        assertEq(shares, 3 ether);
        assertEq(vbEth.totalAssets(), 3 ether);
        assertEq(weth.balanceOf(address(wethVault)), 3 ether, "ETH wrapped and staked");

        vm.prank(alice);
        uint256 got = vbEth.redeem(3 ether, alice, alice);
        assertEq(got, 3 ether);
        assertEq(weth.balanceOf(alice), 3 ether, "redeem pays WETH exactly");
        assertEq(alice.balance, 7 ether);
    }

    function test_vbEth_strayEthStranded() public {
        vm.deal(attacker, 5 ether);
        vm.prank(attacker);
        (bool ok,) = address(vbEth).call{value: 2 ether}("");
        assertTrue(ok, "receive() accepts ETH");
        assertEq(vbEth.totalAssets(), 0, "stray ETH not counted as backing");
        assertEq(vbEth.reservedAssets(), 0);

        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vbEth.depositGasToken{value: 1 ether}(alice);
        vm.prank(alice);
        vbEth.redeem(1 ether, alice, alice);
        assertEq(address(vbEth).balance, 2 ether, "stray ETH remains stranded");
    }

    // ---------- round-trip fuzz (directed) ----------

    function testFuzz_roundTrip_neverProfits(uint256 amount) public {
        amount = bound(amount, 1, 1e12);
        _fundUser(alice, amount);
        vm.prank(alice);
        uint256 shares = vb.deposit(amount, alice);
        assertEq(shares, amount);
        vm.prank(alice);
        uint256 got = vb.redeem(shares, alice, alice);
        assertEq(got, amount, "round-trip exactly 1:1");
    }

    function testFuzz_migration_conserves(uint256 shares, uint256 shortfall) public {
        shares = bound(shares, 1, 1e12);
        shortfall = bound(shortfall, 0, shares);
        uint256 assets = shares - shortfall;
        if (shortfall > 0) {
            _fundUser(bob, shortfall);
            vm.prank(bob);
            VaultBridgeTokenPart2(payable(address(vb))).donateForCompletingMigration(shortfall);
        }
        _completeMigration(shares, assets);
        assertEq(vb.totalSupply(), shares);
        assertEq(vb.totalAssets(), shares, "backing == supply for any assets<=shares with fund cover");
        assertEq(vb.migrationFeesFund(), 0);
    }
}

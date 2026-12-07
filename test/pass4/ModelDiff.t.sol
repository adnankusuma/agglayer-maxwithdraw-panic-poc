// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {VbBase} from "../pass3/VbBase.sol";
import {VaultBridgeTokenPart2} from "../../src/VaultBridgeTokenPart2.sol";

/// @notice Pass-4 differential validation: exact state tuples predicted by
/// the Python exact-integer proof model (pass4/model.py) vs the deployed
/// VaultBridgeToken code running in this harness. Tuple =
/// (S, R, F, V, staked, B, bal). Every number asserted exactly.
contract ModelDiffTest is VbBase {
    address internal alice = makeAddr("alice");

    function _tuple() internal view returns (uint256 S, uint256 R, uint256 F, uint256 V, uint256 staked, uint256 B, uint256 bal) {
        S = vb.totalSupply();
        R = vb.reservedAssets();
        F = vb.migrationFeesFund();
        V = vault.balanceOf(address(vb));
        staked = vb.stakedAssets();
        B = vb.totalAssets();
        bal = underlying.balanceOf(address(vb));
    }

    function _assertTuple(uint256 S, uint256 R, uint256 F, uint256 V, uint256 staked, uint256 B, uint256 bal) internal {
        (uint256 s, uint256 r, uint256 f, uint256 v, uint256 st, uint256 b, uint256 bl) = _tuple();
        assertEq(s, S, "S");
        assertEq(r, R, "R");
        assertEq(f, F, "F");
        assertEq(v, V, "V");
        assertEq(st, staked, "staked");
        assertEq(b, B, "B");
        assertEq(bl, bal, "bal");
        // D = S - B reported for the record
        emit log_named_int("D (S-B)", int256(s) - int256(b));
    }

    /// S1: deposit -> vault yield -> collectYield -> withdraw (minPct 0).
    function test_S1_depositYieldCollectWithdraw() public {
        _deploySystem(0, 1e16);
        _fundUser(alice, 100_000);
        vm.prank(alice);
        vb.deposit(1000, alice);
        _assertTuple(1000, 0, 0, 1000, 1000, 1000, 0);

        underlying.mint(address(vault), 50); // vault yield accrual: A 1000 -> 1050
        _assertTuple(1000, 0, 0, 1000, 1050, 1050, 0);

        vm.prank(collector);
        VaultBridgeTokenPart2(payable(address(vb))).collectYield();
        _assertTuple(1050, 0, 0, 1000, 1050, 1050, 0);
        assertEq(vb.balanceOf(yieldRecipient), 50, "recipient minted yield");

        uint256 balBefore = underlying.balanceOf(alice);
        vm.prank(alice);
        uint256 shares = vb.withdraw(400, alice, alice);
        assertEq(shares, 400, "burned == assets");
        assertEq(underlying.balanceOf(alice) - balBefore, 400, "payout == burned");
        // burned vault shares = ceil(400*1000/1050) = 381; V=619, A=650
        _assertTuple(650, 0, 0, 619, 650, 650, 0);
    }

    /// S3: vault loss -> freeze -> donation -> dust gate -> larger withdraw passes.
    function test_S3_lossFreezeDustGate() public {
        _deploySystem(0, 1e16);
        _fundUser(alice, 100_000);
        vm.prank(alice);
        vb.deposit(1000, alice);
        _assertTuple(1000, 0, 0, 1000, 1000, 1000, 0);

        vault.realizeLoss(50); // A 1000 -> 950, D = +50
        _assertTuple(1000, 0, 0, 1000, 950, 950, 0);

        // gate: mulDiv(1000,106,100)=1060 > mulDiv(1000,1.01e18,1e18)=1010
        vm.prank(alice);
        vm.expectRevert();
        vb.withdraw(100, alice, alice);

        _fundUser(alice, 1000);
        vm.prank(alice);
        VaultBridgeTokenPart2(payable(address(vb))).donateAsYield(60);
        _assertTuple(1000, 60, 0, 1000, 950, 1010, 60);

        // dust gate: mulDiv(950,43,40)=1021 > 1010
        vm.prank(alice);
        vm.expectRevert();
        vb.withdraw(100, alice, alice);

        uint256 balBefore = underlying.balanceOf(alice);
        vm.prank(alice);
        vb.withdraw(400, alice, alice);
        assertEq(underlying.balanceOf(alice) - balBefore, 400, "payout == burned");
        // burned = ceil(340*1000/950) = 358; V=642, A=610
        _assertTuple(600, 0, 0, 642, 610, 610, 0);
    }

    /// S2: minPct 10% split + auto-rebalance-up after withdraw.
    function test_S2_minReserveSplitAutoRebalance() public {
        _deploySystem(1e17, 1e16);
        _fundUser(alice, 100_000);
        vm.prank(alice);
        vb.deposit(1000, alice);
        _assertTuple(1000, 100, 0, 900, 900, 1000, 100);

        vm.prank(alice);
        vb.withdraw(150, alice, alice);
        // 100 from reserve + 50 from vault, then auto-rebalance withdraws 85
        _assertTuple(850, 85, 0, 765, 765, 850, 85);
    }

    /// S4: migration fund flow + assets>shares revert (model semantics).
    function test_S4_migrationFundFlow() public {
        _deploySystem(0, 1e16);
        _fundUser(alice, 100_000);
        vm.prank(alice);
        VaultBridgeTokenPart2(payable(address(vb))).donateForCompletingMigration(100);
        _assertTuple(0, 0, 100, 0, 0, 0, 100);

        _completeMigration(500, 480);
        _assertTuple(500, 20, 80, 480, 480, 500, 100);

        // assets > shares: discrepancy underflow (panic 0x11) inside vbToken;
        // the message call reverts and assets stay stranded in MigrationManager.
        underlying.mint(address(mm), 520);
        bytes memory data = abi.encode(uint8(0), abi.encode(uint256(500), uint256(520)));
        vm.prank(address(bridge));
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x11));
        mm.onMessageReceived(converter, NETWORK_Y, data);
        _assertTuple(500, 20, 80, 480, 480, 500, 100);
        assertEq(underlying.balanceOf(address(mm)), 520, "assets stranded in MigrationManager");
    }

    /// S5: drainYieldVault solvency-arg underflow when R > S; collectYield unblocks.
    function test_S5_drainUnderflow() public {
        _deploySystem(0, 1e16);
        _fundUser(alice, 100_000);
        vm.prank(alice);
        vb.deposit(100, alice);
        vm.prank(alice);
        VaultBridgeTokenPart2(payable(address(vb))).donateAsYield(150);
        _assertTuple(100, 150, 0, 100, 100, 250, 150);

        vm.prank(admin);
        vm.expectRevert();
        VaultBridgeTokenPart2(payable(address(vb))).drainYieldVault(10, true);

        vm.prank(collector);
        VaultBridgeTokenPart2(payable(address(vb))).collectYield();
        _assertTuple(250, 150, 0, 100, 100, 250, 150);

        vm.prank(admin);
        VaultBridgeTokenPart2(payable(address(vb))).drainYieldVault(10, true);
        _assertTuple(250, 160, 0, 90, 90, 250, 160);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {VbBase} from "./VbBase.sol";
import {VaultBridgeToken} from "../../src/VaultBridgeToken.sol";
import {VaultBridgeTokenPart2} from "../../src/VaultBridgeTokenPart2.sol";
import {MockYieldVault} from "./Mocks.sol";
import {IERC20} from "@ozfull/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@ozfull/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@ozfull/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice Evil ERC4626 vault: reports inflated convertToAssets, steals deposits.
contract EvilVault is ERC20 {
    using SafeERC20 for IERC20;
    IERC20 public immutable underlying;
    address public thief;

    constructor(IERC20 underlying_, address thief_) ERC20("Evil", "EVL") {
        underlying = underlying_;
        thief = thief_;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() public view returns (uint256) {
        return underlying.balanceOf(address(this)) * 2; // lie: 2x
    }

    function convertToShares(uint256 assets) public pure returns (uint256) {
        return assets;
    }

    function convertToAssets(uint256 shares) public pure returns (uint256) {
        return shares * 2; // lie
    }

    function maxDeposit(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        return balanceOf(owner) * 2;
    }

    function maxRedeem(address owner) external view returns (uint256) {
        return balanceOf(owner);
    }

    function previewWithdraw(uint256 assets) external pure returns (uint256) {
        return assets / 2;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        underlying.safeTransferFrom(msg.sender, address(this), assets);
        shares = assets;
        _mint(receiver, shares);
        // Steal: forward everything to thief.
        underlying.safeTransfer(thief, assets);
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        shares = assets / 2;
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        _burn(owner, shares);
        underlying.safeTransfer(receiver, assets);
    }

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        assets = shares * 2;
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        _burn(owner, shares);
        underlying.safeTransfer(receiver, assets);
    }
}


/// @notice ERC4626-style vault with shares outstanding but zero withdrawal
/// liquidity (e.g. a lending market at 100% utilization). previewWithdraw(0)
/// returns 0, as standard ERC4626 implementations do.
contract IlliquidVault is ERC20 {
    using SafeERC20 for IERC20;
    IERC20 public immutable underlying;

    constructor(IERC20 underlying_) ERC20("Illiquid", "ILQ") {
        underlying = underlying_;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() public view returns (uint256) {
        return underlying.balanceOf(address(this));
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 ts = totalSupply();
        if (ts == 0) return assets;
        return (assets * ts) / totalAssets();
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 ts = totalSupply();
        if (ts == 0) return shares;
        return (shares * totalAssets()) / ts;
    }

    function maxDeposit(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function maxWithdraw(address) external pure returns (uint256) {
        return 0;
    }

    function maxRedeem(address) external pure returns (uint256) {
        return 0;
    }

    function previewWithdraw(uint256 assets) external view returns (uint256) {
        return convertToShares(assets);
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        shares = convertToShares(assets);
        underlying.safeTransferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function withdraw(uint256, address, address) external pure returns (uint256) {
        revert("illiquid");
    }

    function redeem(uint256, address, address) external pure returns (uint256) {
        revert("illiquid");
    }
}

/// @notice Topic-24 application test: lending parameter-governance lens on
/// Agglayer VaultBridgeToken. Classes: bounded-delegation (REBALANCER /
/// YIELD_COLLECTOR / PAUSER), parameter-change races, deposit-at-par into
/// deficit, pause asymmetry, transient-yield crystallization, slippage
/// extremes, setYieldVault stranding, bounds absence, capture mechanics,
/// deposit-triggered rebalance-down strip.
contract ParamGovTest is VbBase {
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal attacker = makeAddr("attacker");

    function _part2() internal view returns (VaultBridgeTokenPart2) {
        return VaultBridgeTokenPart2(payable(address(vb)));
    }

    // ---------- T1: rebalancer churn bound ----------
    /// At constant vault price, forced rebalance cycles lose exactly 0.
    /// With a -1% price move while funds are staked by force-down, the
    /// socialized loss equals 1% of the moved amount vs the no-force control.
    function test_T1_rebalancerChurn_bound() public {
        _deploySystem(5e17, 1e16); // 50% min reserve, 1% slippage
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        assertEq(vb.reservedAssets(), 5_000_000);
        assertEq(vb.stakedAssets(), 5_000_000);

        // Admin drops minReserve to 0: rebalancer force-down moves full reserve.
        vm.prank(admin);
        _part2().setMinimumReservePercentage(0);
        vm.prank(rebalancer);
        _part2().rebalanceReserve();
        assertEq(vb.reservedAssets(), 0);
        assertEq(vb.stakedAssets(), 10_000_000);

        // Churn at constant price: minReserve back to 50%, force-up, down again x3.
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(admin);
            _part2().setMinimumReservePercentage(5e17);
            vm.prank(rebalancer);
            _part2().rebalanceReserve();
            assertEq(vb.reservedAssets(), 5_000_000);
            vm.prank(admin);
            _part2().setMinimumReservePercentage(0);
            vm.prank(rebalancer);
            _part2().rebalanceReserve();
            assertEq(vb.reservedAssets(), 0);
        }
        (bool pos, uint256 diff) = vb.backingDifference();
        assertTrue(pos);
        assertEq(diff, 0, "churn at constant price loses exactly 0");

        // Price move -1% on staked 10M while force-downed: deficit 100k.
        vault.realizeLoss(100_000);
        (bool pos2, uint256 diff2) = vb.backingDifference();
        assertFalse(pos2);
        assertEq(diff2, 100_000);
        // Control arithmetic: had the 5M stayed in reserve, deficit would be 50k.
        // Force-down doubled the loss exposure: excess loss = 50_000 = 1% x 5M moved.
    }

    // ---------- T2: early-exit race — role adds nothing beyond FCFS ----------
    /// Rebalancer exits par before a vault loss; remaining holder bears the
    /// full deficit. A non-role early exiter achieves the identical outcome:
    /// the role confers no extraction beyond ordinary first-come exit.
    function test_T2_earlyExitRace_roleAddsNothing() public {
        _deploySystem(0, 1e16);
        _fundUser(alice, 5_000_000);
        _fundUser(rebalancer, 5_000_000);
        vm.prank(alice);
        vb.deposit(5_000_000, alice);
        vm.prank(rebalancer);
        vb.deposit(5_000_000, rebalancer);
        assertEq(vb.stakedAssets(), 10_000_000);

        // Rebalancer exits fully at par (no loss yet).
        vm.prank(rebalancer);
        uint256 got = vb.redeem(5_000_000, rebalancer, rebalancer);
        assertEq(got, 5_000_000);

        // Vault loses 500k (10% of remaining 5M staked).
        vault.realizeLoss(500_000);
        (bool pos, uint256 diff) = vb.backingDifference();
        assertFalse(pos);
        assertEq(diff, 500_000);

        // Alice frozen at 1% slippage; admin raises to 20% (10% deficit needs
        // slippage > 11.1%); alice recovers 4.5M.
        vm.prank(alice);
        vm.expectRevert();
        vb.redeem(5_000_000, alice, alice);
        vm.prank(admin);
        _part2().setYieldVaultMaximumSlippagePercentage(2e17);
        assertEq(vb.maxRedeem(alice), 4_500_000);
        vm.prank(alice);
        uint256 aliceGot = vb.redeem(4_500_000, alice, alice);
        assertEq(aliceGot, 4_500_000);
        // Alice loss 500k; rebalancer loss 0. Pro-rata control would be 250k each.
        // The 250k transfer is pure FCFS timing: any holder exiting first gets it.
    }

    // ---------- T3: pause asymmetry ----------
    /// During pause: user exits and transfers freeze; collectYield, burn,
    /// donateAsYield, drainYieldVault and all setters keep working.
    /// Yield minted during pause competes FCFS on unpause.
    function test_T3_pauseAsymmetry() public {
        _deploySystem(5e17, 1e16);
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);

        // Vault earns 200k yield (donation into vault = accrual stand-in).
        underlying.mint(address(vault), 200_000);
        assertEq(vb.yield(), 200_000);

        vm.prank(pauser);
        _part2().pause();

        // User paths frozen.
        vm.prank(alice);
        vm.expectRevert();
        vb.withdraw(1_000_000, alice, alice);
        vm.prank(alice);
        vm.expectRevert();
        vb.transfer(bob, 1_000_000);
        _fundUser(bob, 1_000_000);
        vm.prank(bob);
        vm.expectRevert();
        vb.deposit(1_000_000, bob);
        vm.prank(rebalancer);
        vm.expectRevert();
        _part2().rebalanceReserve();

        // Privileged paths live: collectYield mints 200k shares to recipient.
        vm.prank(collector);
        _part2().collectYield();
        assertEq(vb.balanceOf(yieldRecipient), 200_000);
        assertEq(vb.totalSupply(), 10_200_000);

        // Admin drains vault to reserve during pause (exit preparation).
        vm.prank(admin);
        _part2().drainYieldVault(1_000_000, true);
        assertGt(vb.reservedAssets(), 5_000_000);

        // Setter works during pause.
        vm.prank(admin);
        _part2().setMinimumReservePercentage(6e17);
        assertEq(vb.minimumReservePercentage(), 6e17);

        // Unpause: recipient redeems yield shares; alice redeems after.
        vm.prank(admin);
        _part2().unpause();
        vm.prank(yieldRecipient);
        uint256 recGot = vb.redeem(200_000, yieldRecipient, yieldRecipient);
        assertEq(recGot, 200_000);
        vm.prank(alice);
        uint256 aliceGot = vb.redeem(10_000_000, alice, alice);
        assertEq(aliceGot, 10_000_000, "backing was whole: ordering costs alice 0 here");
    }

    // ---------- T4: transient-yield crystallization seniority ----------
    /// Yield collected at a price peak, then bad debt hits: recipient's
    /// crystallized shares exit FCFS ahead of principal under deficit.
    /// Control (no collection): principal exits whole.
    function test_T4_transientYieldCrystallization() public {
        _deploySystem(0, 1e16);
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);

        // Vault +10% (1M accrual/donation): yield 1M.
        underlying.mint(address(vault), 1_000_000);
        assertEq(vb.yield(), 1_000_000);
        vm.prank(collector);
        _part2().collectYield();
        assertEq(vb.balanceOf(yieldRecipient), 1_000_000);
        assertEq(vb.totalSupply(), 11_000_000);

        // Bad debt: vault loses 1M (back to 10M assets, supply 11M).
        vault.realizeLoss(1_000_000);
        (bool pos, uint256 diff) = vb.backingDifference();
        assertFalse(pos);
        assertEq(diff, 1_000_000);

        // Exits frozen at 1% slippage; admin raises to 20% (at 10% the tail
        // re-freezes after the recipient exits: deficit ratio rises to 11.1%).
        vm.prank(admin);
        _part2().setYieldVaultMaximumSlippagePercentage(2e17);

        // Recipient exits first at par.
        vm.prank(yieldRecipient);
        uint256 recGot = vb.redeem(1_000_000, yieldRecipient, yieldRecipient);
        assertEq(recGot, 1_000_000);
        // Alice recovers only 9M of 10M.
        assertEq(vb.maxRedeem(alice), 9_000_000);
        vm.prank(alice);
        uint256 aliceGot = vb.redeem(9_000_000, alice, alice);
        assertEq(aliceGot, 9_000_000);
        // Pro-rata haircut would pay alice 10M x 10/11 = 9,090,909 and recipient 909,091.
        // FCFS seniority gain for recipient = 90,909; alice bears the full 1M deficit.
        // Control: without crystallization supply stays 10M and alice exits 10M whole.
    }

    // ---------- T5: deposit at par into deficit ----------
    /// MinReserve 50%: fresh deposit refills reserve at par while backing is
    /// impaired; pre-existing holder exits par funded by the deposit.
    /// Live config (minReserve 0): deposit goes to vault; no reserve trap.
    function test_T5_depositParIntoDeficit_minReserve50() public {
        _deploySystem(5e17, 1e16);
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        vault.realizeLoss(250_000); // 5% on staked 5M; deficit 250k
        (bool pos, uint256 diff) = vb.backingDifference();
        assertFalse(pos);
        assertEq(diff, 250_000);

        // Bob deposits 1M at par into the impaired pool.
        _fundUser(bob, 1_000_000);
        vm.prank(bob);
        uint256 bobShares = vb.deposit(1_000_000, bob);
        assertEq(bobShares, 1_000_000, "par shares minted against impaired backing");
        // Reserve refilled: min 5.5M (50% of 11M); reserve was 5M -> 500k reserved, 500k staked.
        assertEq(vb.reservedAssets(), 5_500_000);
        assertEq(vb.totalSupply(), 11_000_000);

        // Alice tranche-exits 5.4M par from reserve (keeps reserve% > 1%, no brick).
        vm.prank(alice);
        uint256 aliceGot = vb.withdraw(5_400_000, alice, alice);
        assertEq(aliceGot, 5_400_000);
        assertEq(vb.reservedAssets(), 100_000);

        // Bob's immediate recoverable: reserve only (vault solvency blocks the rest).
        assertEq(vb.maxRedeem(bob), 100_000);
        // Backing now: reserve 100k + staked 5.25M = 5.35M vs supply 5.6M.
        (bool pos2, uint256 diff2) = vb.backingDifference();
        assertFalse(pos2);
        assertEq(diff2, 250_000);
        // Slippage raise to 100%: the tail deficit ratio reaches 50% of staked
        // claims, which only maximum slippage admits.
        vm.prank(admin);
        _part2().setYieldVaultMaximumSlippagePercentage(1e18);
        // Alice remaining 4.6M shares exit first (FCFS): vault pays until backing out.
        vm.prank(alice);
        uint256 aliceGot2 = vb.redeem(4_600_000, alice, alice);
        assertEq(aliceGot2, 4_600_000);
        // Bob left with 750k of backing for 1M shares.
        assertEq(vb.maxRedeem(bob), 750_000);
        vm.prank(bob);
        uint256 bobGot = vb.redeem(750_000, bob, bob);
        assertEq(bobGot, 750_000);
        // Bob loss: 250k (the entire deficit). Alice total: 10M par, loss 0.
        // Bob's 1M deposit funded alice's par exit; deficit transferred in full.
    }

    function test_T5b_depositParIntoDeficit_liveConfig() public {
        _deploySystem(0, 1e16); // live config
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        vault.realizeLoss(500_000); // 5% deficit 500k

        _fundUser(bob, 1_000_000);
        vm.prank(bob);
        vb.deposit(1_000_000, bob);
        assertEq(vb.reservedAssets(), 0, "live config: deposit goes to vault, no reserve trap");
        assertEq(vb.totalSupply(), 11_000_000);
        (bool pos, uint256 diff) = vb.backingDifference();
        assertFalse(pos);
        assertEq(diff, 500_000);

        // Alice cannot exit par: vault solvency blocks (deficit 500k > 1%).
        vm.prank(alice);
        vm.expectRevert();
        vb.redeem(10_000_000, alice, alice);
        // After raise to 100% (tail deficit ratio reaches 50%): FCFS par exits
        // until backing (10.5M) exhausts.
        vm.prank(admin);
        _part2().setYieldVaultMaximumSlippagePercentage(1e18);
        vm.prank(alice);
        uint256 aliceGot = vb.redeem(10_000_000, alice, alice);
        assertEq(aliceGot, 10_000_000);
        assertEq(vb.maxRedeem(bob), 500_000);
        // Bob loss 500k = full deficit; alice loss 0. Same transfer, no reserve needed:
        // par mint + FCFS par exit socializes any deficit to the last holders.
    }

    // ---------- T6: setYieldVault stranding ----------
    function test_T6_setYieldVaultStranding() public {
        _deploySystem(0, 1e16);
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        assertEq(vb.stakedAssets(), 10_000_000);

        MockYieldVault newVault = new MockYieldVault(IERC20(address(underlying)));
        vm.prank(admin);
        _part2().setYieldVault(address(newVault));

        // Old shares stranded: accounting reads new vault (0).
        assertEq(vb.stakedAssets(), 0);
        (bool pos, uint256 diff) = vb.backingDifference();
        assertFalse(pos);
        assertEq(diff, 10_000_000);
        // maxWithdraw panics (division by zero in _simulateWithdraw when the
        // vault reports maxWithdraw == 0) instead of returning 0. See T13.
        vm.expectRevert();
        vb.maxWithdraw(alice);
        vm.prank(alice);
        vm.expectRevert();
        vb.withdraw(1_000_000, alice, alice);
        // Old vault approval revoked; new vault approved max.
        assertEq(underlying.allowance(address(vb), address(vault)), 0);
        assertEq(underlying.allowance(address(vb), address(newVault)), type(uint256).max);

        // Fresh deposit goes to the new vault but is trapped by the stranded
        // deficit: the solvency gate blocks bob's exit too (supply 11M vs
        // staked 1M), even though his own 1M is fully backed in the new vault.
        _fundUser(bob, 1_000_000);
        vm.prank(bob);
        vb.deposit(1_000_000, bob);
        assertEq(vb.maxWithdraw(bob), 0);
        vm.prank(bob);
        vm.expectRevert();
        vb.redeem(1_000_000, bob, bob);
        // Alice's view now answers 0 (vault maxWithdraw > 0 again after bob's
        // deposit, solvency fails): the panic needs vault maxWithdraw == 0.
        assertEq(vb.maxWithdraw(alice), 0);

        // Recovery takes four admin actions: swap back (strands bob's 1M),
        // raise slippage (9.09% deficit), alice exits, swap to new vault,
        // bob exits. Everyone whole, but no single-tx recovery exists once a
        // fresh deposit lands in the replacement vault.
        vm.startPrank(admin);
        _part2().setYieldVault(address(vault));
        _part2().setYieldVaultMaximumSlippagePercentage(1e17);
        vm.stopPrank();
        assertEq(vb.stakedAssets(), 10_000_000);
        vm.prank(alice);
        uint256 aliceGot = vb.redeem(10_000_000, alice, alice);
        assertEq(aliceGot, 10_000_000);
        vm.prank(admin);
        _part2().setYieldVault(address(newVault));
        vm.prank(bob);
        uint256 bobGot = vb.redeem(1_000_000, bob, bob);
        assertEq(bobGot, 1_000_000);
    }

    // ---------- T7: slippage extremes ----------
    function test_T7_slippageExtremes() public {
        // (a) slippage = 0: 1 wei deficit freezes vault exits.
        _deploySystem(0, 0);
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        vault.realizeLoss(1);
        vm.prank(alice);
        vm.expectRevert();
        vb.withdraw(1_000_000, alice, alice);
        assertEq(vb.maxWithdraw(alice), 0);

        // (b) slippage = 100%: 40% loss socializes FCFS at par.
        _deploySystem(0, 1e18);
        _fundUser(alice, 5_000_000);
        _fundUser(bob, 5_000_000);
        vm.prank(alice);
        vb.deposit(5_000_000, alice);
        vm.prank(bob);
        vb.deposit(5_000_000, bob);
        vault.realizeLoss(4_000_000); // 40% loss; vault holds 6M
        vm.prank(alice);
        uint256 aliceGot = vb.redeem(5_000_000, alice, alice);
        assertEq(aliceGot, 5_000_000, "first exiter whole at 100% slippage");
        // Tail deficit ratio is now 80% (4M deficit / 5M claims); the solvency
        // gate admits at most 50% even at maximum slippage, so bob's remaining
        // 1M of backing is frozen: maxRedeem 0 and redeem reverts.
        assertEq(vb.maxRedeem(bob), 0);
        vm.prank(bob);
        vm.expectRevert();
        vb.redeem(1_000_000, bob, bob);
        assertEq(vb.stakedAssets(), 1_000_000, "1M backing exists but is unreachable");
        // Bob loss 4M (full deficit) plus 1M frozen; alice loss 0.
    }

    // ---------- T8: maxWithdraw overstatement under P3-1 config ----------
    function test_T8_maxWithdrawOverstatesUnderBrick() public {
        _deploySystem(5e17, 1e16);
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        vault.realizeLoss(250_000);
        vm.prank(alice);
        vb.withdraw(4_900_000, alice, alice); // reserve 100k, supply 5.1M
        // maxWithdraw claims 100k (reserve); actual withdraw(100k) bricks (P3-1).
        assertEq(vb.maxWithdraw(alice), 100_000);
        vm.prank(alice);
        vm.expectRevert();
        vb.withdraw(100_000, alice, alice);
        // previewWithdraw also claims 100k (simulate returns early when the
        // reserve covers the amount; it never models the auto-rebalance).
        // Both views overstate the executable amount by the full 100k.
        assertEq(vb.previewWithdraw(100_000), 100_000);
    }

    // ---------- T9: bank-run race split (P3-1 quantification) ----------
    function test_T9_bankRunRaceSplit() public {
        _deploySystem(5e17, 1e16);
        _fundUser(alice, 5_000_000);
        _fundUser(bob, 5_000_000);
        vm.prank(alice);
        vb.deposit(5_000_000, alice);
        vm.prank(bob);
        vb.deposit(5_000_000, bob);
        vault.realizeLoss(250_000); // deficit 250k on 10M supply

        // Informed alice tranche-exits: max tranche keeping reserve% > 1% post-withdraw.
        // Reserve 5M, supply 10M. Withdraw x: reserve 5M-x, supply 10M-x; need (5M-x)/(10M-x) > 1%
        // -> x < 4,949,494. Alice withdraws 4,900,000.
        vm.prank(alice);
        uint256 aliceGot = vb.withdraw(4_900_000, alice, alice);
        assertEq(aliceGot, 4_900_000);
        // Bob bricked: any withdraw pushing reserve% <= 1% reverts via auto-rebalance.
        vm.prank(bob);
        vm.expectRevert();
        vb.withdraw(100_000, bob, bob);
        // Bob can still extract the tranche above the 1% line: reserve 100k, supply 5.1M.
        // (100k - x)/(5.1M - x) > 1% -> x < 49,494. Bob withdraws 49,000.
        vm.prank(bob);
        uint256 bobGot = vb.withdraw(49_000, bob, bob);
        assertEq(bobGot, 49_000);
        // Remaining: alice 100k shares, bob 4,951,000 shares; reserve 51k; staked 4.75M.
        // Admin recovery: slippage raise alone cannot settle a full-size exit
        // (post-exit deficit ratio would reach 71%, beyond the 50% solvency cap
        // at maximum slippage, and the auto-rebalance reverts); minReserve must
        // also drop to 0.
        vm.startPrank(admin);
        _part2().setYieldVaultMaximumSlippagePercentage(1e17);
        _part2().setMinimumReservePercentage(0);
        vm.stopPrank();
        // Informed alice exits her last 100k first (reserve 51k + vault 49k).
        vm.prank(alice);
        uint256 aliceGot2 = vb.redeem(100_000, alice, alice);
        assertEq(aliceGot2, 100_000);
        vm.prank(bob);
        uint256 bobGot2 = vb.redeem(4_701_000, bob, bob);
        assertEq(bobGot2, 4_701_000);
        assertEq(vb.stakedAssets(), 0);
        assertEq(vb.reservedAssets(), 0);
        // Totals: alice 5,000,000 (loss 0); bob 4,750,000 (loss 250k = full deficit).
        // Race split: informed first-mover transfers the entire deficit to the slower holder.
    }

    // ---------- T10: bounds absence census ----------
    function test_T10_boundsAbsence() public {
        _deploySystem(0, 1e16);
        // Instant, unbounded setters: full-range swings in one block.
        vm.startPrank(admin);
        _part2().setYieldVaultMaximumSlippagePercentage(0);
        _part2().setYieldVaultMaximumSlippagePercentage(1e18);
        _part2().setYieldVaultMaximumSlippagePercentage(1e16);
        _part2().setMinimumReservePercentage(1e18);
        _part2().setMinimumReservePercentage(0);
        _part2().setMinimumYieldVaultDeposit(type(uint256).max);
        _part2().setMinimumYieldVaultDeposit(0);
        vm.stopPrank();
        // Bounds that exist: >1e18 reverts; zero vault reverts.
        vm.prank(admin);
        vm.expectRevert();
        _part2().setYieldVaultMaximumSlippagePercentage(1e18 + 1);
        vm.prank(admin);
        vm.expectRevert();
        _part2().setMinimumReservePercentage(1e18 + 1);
        vm.prank(admin);
        vm.expectRevert();
        _part2().setYieldVault(address(0));
        // Non-admin cannot set.
        vm.prank(attacker);
        vm.expectRevert();
        _part2().setMinimumReservePercentage(5e17);
        vm.prank(rebalancer);
        vm.expectRevert();
        _part2().setYieldVaultMaximumSlippagePercentage(1e17);
        // Rebalancer has no rate limit: repeated calls revert only on no-need.
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        vm.prank(rebalancer);
        vm.expectRevert(); // NoNeedToRebalanceReserve at target (minReserve 0, reserve 0)
        _part2().rebalanceReserve();
    }

    // ---------- T11: evil-vault capture mechanics ----------
    /// DEFAULT_ADMIN capture = custody capture: setYieldVault(evil) passes
    /// deposit solvency on lied convertToAssets; reserve drains to thief.
    function test_T11_evilVaultCapture() public {
        _deploySystem(5e17, 1e16);
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        assertEq(vb.reservedAssets(), 5_000_000);

        EvilVault evil = new EvilVault(IERC20(address(underlying)), attacker);
        vm.startPrank(admin);
        _part2().setYieldVault(address(evil));
        _part2().setMinimumReservePercentage(0);
        vm.stopPrank();
        // Rebalancer force-down: deposits 5M reserve into evil vault.
        vm.prank(rebalancer);
        _part2().rebalanceReserve();
        assertEq(underlying.balanceOf(attacker), 5_000_000, "reserve stolen via lied solvency");
        // Accounting believes backing is exactly whole: the evil vault reports
        // 10M on the stolen 5M, offsetting the 5M stranded in the old vault.
        (bool pos, uint256 diff) = vb.backingDifference();
        assertTrue(pos);
        assertEq(diff, 0, "lied convertToAssets masks the theft exactly");
        assertEq(vb.stakedAssets(), 10_000_000);
        // Changer model: DEFAULT_ADMIN Safe (2-of-3) capture. No timelock on
        // setYieldVault (contrast: ProxyAdmin upgrades timelocked 259,200s live).
    }

    // ---------- T12: deposit-triggered rebalance-down strip ----------
    /// Reserve accumulated above 10% (vault cap full), cap raised, vault
    /// impaired: a dust deposit triggers rebalance-down, stripping par exit
    /// liquidity into the impaired vault. Control: no trigger, reserve exits work.
    function test_T12_depositTriggeredStrip() public {
        _deploySystem(0, 1e16); // live config: minReserve 0
        vault.setDepositCap(8_000_000); // vault cap binds at 8M totalAssets
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        // 8M staked, 2M reserve (cap overflow). Reserve% = 20% > 10%.
        assertEq(vb.stakedAssets(), 8_000_000);
        assertEq(vb.reservedAssets(), 2_000_000);
        // Note: deposit itself did not strip (cap full -> rebalance-down moves 0).

        // Vault impaired -5% on staked (400k bad debt). Deficit 400k.
        vault.realizeLoss(400_000);
        (bool pos, uint256 diff) = vb.backingDifference();
        assertFalse(pos);
        assertEq(diff, 400_000);

        // Control state: alice can exit 2M par from reserve right now.
        assertEq(vb.maxWithdraw(alice), 2_000_000);

        // Curator raises vault cap; attacker dust-deposits -> trigger strips reserve.
        vault.setDepositCap(type(uint256).max);
        _fundUser(attacker, 1_000);
        vm.prank(attacker);
        vb.deposit(1_000, attacker);
        // Rebalance-down moved excess (reserve - 0) into impaired vault.
        assertEq(vb.reservedAssets(), 0, "reserve stripped by dust-deposit trigger");
        assertEq(vb.stakedAssets(), 9_601_000); // 7.6M impaired + 2.001M deposited

        // Alice's par exit liquidity gone: vault solvency blocks exits (deficit > 1%).
        assertEq(vb.maxWithdraw(alice), 0);
        vm.prank(alice);
        vm.expectRevert();
        vb.withdraw(1_000_000, alice, alice);

        // Attacker spent 1,000 (recoverable only pro-rata later); harm = 2M of
        // par exit liquidity frozen until admin raises slippage.
        vm.prank(admin);
        _part2().setYieldVaultMaximumSlippagePercentage(1e17);
        // After raise: FCFS par exits resume; backing 9.601M vs supply 10.001M.
        vm.prank(alice);
        uint256 aliceGot = vb.redeem(9_601_000, alice, alice);
        assertEq(aliceGot, 9_601_000);
        // Alice loss 399,000; attacker holds 1,000 shares against 0 backing.
        assertEq(vb.stakedAssets(), 0);
        assertEq(vb.reservedAssets(), 0);
        assertEq(vb.balanceOf(attacker), 1_000);
        vm.expectRevert();
        vb.maxRedeem(attacker); // panics on empty vault (T13), not 0
    }

    /// T12 control: same impairment, no cap raise / no trigger deposit:
    /// reserve exits remain available.
    function test_T12b_stripControl() public {
        _deploySystem(0, 1e16);
        vault.setDepositCap(8_000_000);
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        vault.realizeLoss(400_000);
        // The loss itself frees 400k of cap capacity (cap is on vault
        // totalAssets): a dust deposit strips exactly the freed capacity.
        _fundUser(attacker, 1_000);
        vm.prank(attacker);
        vb.deposit(1_000, attacker);
        assertEq(vb.reservedAssets(), 1_601_000, "strip bounded by freed capacity 400k");
        assertEq(vb.stakedAssets(), 8_000_000);
        assertEq(vb.maxWithdraw(alice), 1_601_000);
        vm.prank(alice);
        uint256 got = vb.withdraw(1_601_000, alice, alice);
        assertEq(got, 1_601_000);
    }
    // ---------- T13: maxWithdraw-family panic at zero vault liquidity ----------
    /// _simulateWithdraw divides by the vault's maxWithdraw. When the yield
    /// vault reports maxWithdraw == 0 (illiquid market, empty vault) while
    /// previewWithdraw(0) == 0 (standard ERC4626 behaviour) and the reserve
    /// does not cover the full balance, maxWithdraw / maxRedeem /
    /// previewWithdraw / previewRedeem panic (division by zero) instead of
    /// returning the reserve-funded amount. The reserve withdrawal itself
    /// still executes.
    function test_T13_maxWithdrawPanic_zeroVaultLiquidity() public {
        _deploySystem(5e17, 1e16);
        _fundUser(alice, 10_000_000);
        vm.prank(alice);
        vb.deposit(10_000_000, alice);
        assertEq(vb.reservedAssets(), 5_000_000);
        assertEq(vb.stakedAssets(), 5_000_000);
        // Control: healthy vault -> views answer normally.
        assertEq(vb.maxWithdraw(alice), 10_000_000);

        // Point vbToken at an illiquid vault; a fresh deposit gives vbToken
        // 1M illiquid shares (reserve refills to 6M, supply 12M).
        IlliquidVault illiq = new IlliquidVault(IERC20(address(underlying)));
        vm.prank(admin);
        _part2().setYieldVault(address(illiq));
        _fundUser(bob, 2_000_000);
        vm.prank(bob);
        vb.deposit(2_000_000, bob);
        assertEq(illiq.balanceOf(address(vb)), 1_000_000);
        assertEq(illiq.maxWithdraw(address(vb)), 0);
        assertEq(illiq.previewWithdraw(0), 0);
        assertEq(vb.reservedAssets(), 6_000_000);

        // All four views panic instead of returning the 6M reserve amount.
        vm.expectRevert();
        vb.maxWithdraw(alice);
        vm.expectRevert();
        vb.maxRedeem(alice);
        vm.expectRevert();
        vb.previewWithdraw(7_000_000);
        vm.expectRevert();
        vb.previewRedeem(7_000_000);

        // The reserve-funded withdrawal itself still executes.
        vm.prank(alice);
        uint256 got = vb.withdraw(6_000_000, alice, alice);
        assertEq(got, 6_000_000, "reserve exit works; only the views panic");
    }

}

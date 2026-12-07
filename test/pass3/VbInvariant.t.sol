// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {VbBase} from "./VbBase.sol";
import {VaultBridgeToken} from "../../src/VaultBridgeToken.sol";
import {VaultBridgeTokenPart2} from "../../src/VaultBridgeTokenPart2.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";

interface IERC20View {
    function balanceOf(address) external view returns (uint256);
}

/// @notice Handler driving the Vault Bridge system through randomized action sequences.
/// Ghost variables track every underlying unit minted and every stray donation so the
/// invariants can assert exact conservation.
contract VbHandler is VbBase {
    address[] internal users;
    mapping(address => uint256) internal funded;
    mapping(address => int256) internal netTransferInflow;

    uint256 public ghostMinted; // all underlying ever minted (user funding + vault yield injections)
    uint256 public ghostStray; // direct donations to vb (unaccounted)
    uint256 public ghostLoss; // vault losses realized
    uint256 public ghostVaultOps; // actions that may touch the yield vault (rounding-dust bound)
    bool public lossEnabled;

    constructor(bool lossEnabled_) {
        lossEnabled = lossEnabled_;
        _deploySystem(0, 1e16);
        users.push(makeAddr("u1"));
        users.push(makeAddr("u2"));
        users.push(makeAddr("u3"));
        for (uint256 i = 0; i < users.length; i++) {
            underlying.mint(users[i], 1_000_000_000);
            ghostMinted += 1_000_000_000;
            funded[users[i]] = 1_000_000_000;
            vm.prank(users[i]);
            underlying.approve(address(vb), type(uint256).max);
        }
        // Yield recipient starts empty; collector/rebalancer/pauser funded for donations.
        underlying.mint(collector, 100_000_000);
        ghostMinted += 100_000_000;
        funded[collector] = 100_000_000;
        vm.prank(collector);
        underlying.approve(address(vb), type(uint256).max);
    }

    function _user(uint256 seed) internal view returns (address) {
        return users[seed % users.length];
    }

    function deposit(uint256 seed, uint256 amount) external {
        address u = _user(seed);
        amount = bound(amount, 1, 50_000_000);
        if (underlying.balanceOf(u) < amount) return;
        ghostVaultOps++;
        vm.prank(u);
        try vb.deposit(amount, u) {} catch {}
    }

    function mintShares(uint256 seed, uint256 shares) external {
        address u = _user(seed);
        shares = bound(shares, 1, 50_000_000);
        if (underlying.balanceOf(u) < shares) return;
        ghostVaultOps++;
        vm.prank(u);
        try vb.mint(shares, u) {} catch {}
    }

    function withdraw(uint256 seed, uint256 amount) external {
        address u = _user(seed);
        uint256 bal = vb.balanceOf(u);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        ghostVaultOps++;
        vm.prank(u);
        try vb.withdraw(amount, u, u) {} catch {}
    }

    function redeem(uint256 seed, uint256 shares) external {
        address u = _user(seed);
        uint256 bal = vb.balanceOf(u);
        if (bal == 0) return;
        shares = bound(shares, 1, bal);
        ghostVaultOps++;
        vm.prank(u);
        try vb.redeem(shares, u, u) {} catch {}
    }

    function transferVb(uint256 seed, uint256 amount) external {
        address from = _user(seed);
        address to = _user(seed >> 8);
        if (from == to) return;
        uint256 bal = vb.balanceOf(from);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        vm.prank(from);
        try vb.transfer(to, amount) {
            netTransferInflow[from] -= int256(amount);
            netTransferInflow[to] += int256(amount);
        } catch {}
    }

    function depositAndBridge(uint256 seed, uint256 amount) external {
        address u = _user(seed);
        amount = bound(amount, 1, 20_000_000);
        if (underlying.balanceOf(u) < amount) return;
        ghostVaultOps++;
        vm.prank(u);
        try vb.depositAndBridge(amount, u, NETWORK_Y, false) {} catch {}
    }

    function donateAsYield(uint256 seed, uint256 amount) external {
        address u = _user(seed);
        amount = bound(amount, 1, 5_000_000);
        if (underlying.balanceOf(u) < amount) return;
        ghostVaultOps++;
        vm.prank(u);
        try VaultBridgeTokenPart2(payable(address(vb))).donateAsYield(amount) {} catch {}
    }

    function donateForMigration(uint256 seed, uint256 amount) external {
        address u = _user(seed);
        amount = bound(amount, 1, 5_000_000);
        if (underlying.balanceOf(u) < amount) return;
        vm.prank(u);
        try VaultBridgeTokenPart2(payable(address(vb))).donateForCompletingMigration(amount) {} catch {}
    }

    function collectYield() external {
        vm.prank(collector);
        try VaultBridgeTokenPart2(payable(address(vb))).collectYield() {} catch {}
    }

    function burnYield(uint256 amount) external {
        uint256 bal = vb.balanceOf(yieldRecipient);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        vm.prank(yieldRecipient);
        try VaultBridgeTokenPart2(payable(address(vb))).burn(amount) {} catch {}
    }

    function recipientRedeem(uint256 amount) external {
        uint256 bal = vb.balanceOf(yieldRecipient);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        ghostVaultOps++;
        vm.prank(yieldRecipient);
        try vb.redeem(amount, yieldRecipient, yieldRecipient) {} catch {}
    }

    function rebalance() external {
        ghostVaultOps++;
        vm.prank(rebalancer);
        try VaultBridgeTokenPart2(payable(address(vb))).rebalanceReserve() {} catch {}
    }

    function completeMigration(uint256 shares, uint256 shortfall) external {
        shares = bound(shares, 1, 20_000_000);
        shortfall = bound(shortfall, 0, shares);
        uint256 assets = shares - shortfall;
        // Top up fund from collector if needed.
        if (vb.migrationFeesFund() < shortfall) {
            uint256 need = shortfall - vb.migrationFeesFund();
            if (underlying.balanceOf(collector) < need) return;
            vm.prank(collector);
            try VaultBridgeTokenPart2(payable(address(vb))).donateForCompletingMigration(need) {} catch {
                return;
            }
        }
        underlying.mint(address(mm), assets);
        ghostMinted += assets;
        ghostVaultOps++;
        bytes memory data = abi.encode(uint8(0), abi.encode(shares, assets));
        vm.prank(address(bridge));
        try mm.onMessageReceived(converter, NETWORK_Y, data) {} catch {}
    }

    function strayDonate(uint256 seed, uint256 amount) external {
        address u = _user(seed);
        amount = bound(amount, 1, 1_000_000);
        if (underlying.balanceOf(u) < amount) return;
        vm.prank(u);
        underlying.transfer(address(vb), amount);
        ghostStray += amount;
    }

    function vaultYield(uint256 amount) external {
        amount = bound(amount, 1, 10_000_000);
        underlying.mint(address(vault), amount);
        ghostMinted += amount;
    }

    function vaultLoss(uint256 amount) external {
        if (!lossEnabled) return;
        uint256 bal = underlying.balanceOf(address(vault));
        if (bal == 0) return;
        amount = bound(amount, 1, bal / 20 + 1); // <= ~5% per hit
        vault.realizeLoss(amount);
        ghostLoss += amount;
    }

    function togglePause() external {
        if (vb.paused()) {
            vm.prank(admin);
            VaultBridgeTokenPart2(payable(address(vb))).unpause();
        } else {
            vm.prank(pauser);
            VaultBridgeTokenPart2(payable(address(vb))).pause();
        }
    }

    // --- ghost views for invariants ---
    function usersList() external view returns (address[] memory) {
        return users;
    }

    function fundedOf(address u) external view returns (uint256) {
        return funded[u];
    }

    function entitlementOf(address u) external view returns (uint256) {
        int256 e = int256(funded[u]) + netTransferInflow[u];
        return e < 0 ? 0 : uint256(e);
    }

    function vbToken() external view returns (address) {
        return address(vb);
    }

    function vaultAddr() external view returns (address) {
        return address(vault);
    }

    function bridgeAddr() external view returns (address) {
        return address(bridge);
    }

    function mmAddr() external view returns (address) {
        return address(mm);
    }

    function underlyingAddr() external view returns (address) {
        return address(underlying);
    }

    function yieldRecipientAddr() external view returns (address) {
        return yieldRecipient;
    }

    function collectorAddr() external view returns (address) {
        return collector;
    }
}

abstract contract VbInvariantBase is StdInvariant, VbBase {
    VbHandler internal handler;

    function _setupHandler(bool lossEnabled) internal {
        handler = new VbHandler(lossEnabled);
        targetContract(address(handler));
    }

    // Type shim: reuse handler-deployed vb through its address.
    function _vb() internal view returns (VaultBridgeToken) {
        return VaultBridgeToken(payable(handler.vbToken()));
    }

    /// Conservation: every minted underlying unit is accounted for across all holders
    /// (vb valued 1:1 with underlying; bridge-locked vb included; vault loss goes to 0xdead).
    function invariant_conservation() public view {
        uint256 sum = ghostSum();
        assertEq(sum, handler.ghostMinted(), "conservation violated");
    }

    function ghostSum() internal view returns (uint256 sum) {
        VaultBridgeToken t = _vb();
        sum += underlyingBalance(handler.vbToken());
        sum += underlyingBalance(handler.vaultAddr());
        sum += underlyingBalance(handler.bridgeAddr());
        sum += underlyingBalance(handler.mmAddr());
        sum += underlyingBalance(address(0xdead));
        sum += underlyingBalance(handler.collectorAddr());
        sum += underlyingBalance(handler.yieldRecipientAddr());
        address[] memory us = handler.usersList();
        for (uint256 i = 0; i < us.length; i++) {
            sum += underlyingBalance(us[i]);
        }
        // vb balances are claims on the underlying counted above (vault + reserve + bridge-held
        // underlying is zero because bridge holds vb, whose backing sits in vault/reserve).
    }

    function underlyingBalance(address who) internal view returns (uint256) {
        return IERC20View(handler.underlyingAddr()).balanceOf(who);
    }

    /// Reserve accounting: real underlying balance of vb == reserve + migration fund + stray donations.
    function invariant_reserveAccounting() public view {
        VaultBridgeToken t = _vb();
        assertEq(
            underlyingBalance(handler.vbToken()),
            t.reservedAssets() + t.migrationFeesFund() + handler.ghostStray(),
            "reserve accounting desync"
        );
    }

    /// Solvency: backing covers supply up to vault rounding dust (<= 1 wei per vault op)
    /// plus realized vault losses (lossy variant).
    function invariant_solvency() public view {
        VaultBridgeToken t = _vb();
        assertGe(
            t.totalAssets() + handler.ghostLoss() + handler.ghostVaultOps(),
            t.totalSupply(),
            "solvency violated beyond dust/loss"
        );
    }

    /// No-profit: no user ends with more (underlying + vb) than funded + net vb transfer inflow.
    /// (Yield recipient excluded: yield is legitimately theirs; collector funded separately.)
    function invariant_noProfit() public view {
        VaultBridgeToken t = _vb();
        address[] memory us = handler.usersList();
        for (uint256 i = 0; i < us.length; i++) {
            uint256 wealth = underlyingBalance(us[i]) + t.balanceOf(us[i]);
            assertLe(wealth, handler.entitlementOf(us[i]), "user profited");
        }
    }
}

contract VbInvariantTest is VbInvariantBase {
    function setUp() public {
        _setupHandler(false);
    }
}

contract VbInvariantLossyTest is VbInvariantBase {
    function setUp() public {
        _setupHandler(true);
    }
}


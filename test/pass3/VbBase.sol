// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Test} from "forge-std/Test.sol";
import {TransparentUpgradeableProxy} from "@ozfull/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {IERC20} from "@ozfull/contracts/token/ERC20/IERC20.sol";

import {VaultBridgeToken} from "../../src/VaultBridgeToken.sol";
import {VaultBridgeTokenPart2} from "../../src/VaultBridgeTokenPart2.sol";
import {VaultBridgeTokenInitializer} from "../../src/VaultBridgeTokenInitializer.sol";
import {GenericVaultBridgeToken} from "../../src/vault-bridge-tokens/GenericVaultBridgeToken.sol";
import {VbETH} from "../../src/vault-bridge-tokens/vbETH/VbETH.sol";
import {MigrationManager} from "../../src/MigrationManager.sol";

import {MockERC20, MockWETH, MockYieldVault, MockBridge} from "./Mocks.sol";

/// @notice Deploys the Vault Bridge system the way production does:
/// Part2 + Initializer singletons, vbToken behind TransparentUpgradeableProxy,
/// MigrationManager behind proxy, mock LxLy bridge, mock yield vault.
abstract contract VbBase is Test {
    address internal admin = makeAddr("admin"); // DEFAULT_ADMIN_ROLE holder (Safe in prod)
    address internal proxyAdminOwner = makeAddr("proxyAdminOwner");
    address internal yieldRecipient = makeAddr("yieldRecipient");
    address internal collector = makeAddr("collector");
    address internal rebalancer = makeAddr("rebalancer");
    address internal pauser = makeAddr("pauser");
    address internal converter = makeAddr("nativeConverter"); // network-20 converter (origin address)

    uint32 internal constant NETWORK_Y = 20;

    MockERC20 internal underlying;
    MockWETH internal weth;
    MockYieldVault internal vault;
    MockYieldVault internal wethVault;
    MockBridge internal bridge;

    VaultBridgeTokenPart2 internal part2;
    VaultBridgeTokenInitializer internal initializer;

    GenericVaultBridgeToken internal vb; // proxy-typed as impl for ABI access
    VbETH internal vbEth;
    MigrationManager internal mm;

    function _deploySystem(uint256 minReservePct, uint256 slippage) internal {
        underlying = new MockERC20("Mock USD", "MUSD", 6);
        weth = new MockWETH();
        vault = new MockYieldVault(IERC20(address(underlying)));
        wethVault = new MockYieldVault(IERC20(address(weth)));
        bridge = new MockBridge();

        part2 = new VaultBridgeTokenPart2();
        initializer = new VaultBridgeTokenInitializer();

        // MigrationManager first (vbToken init needs its address)
        MigrationManager mmImpl = new MigrationManager();
        TransparentUpgradeableProxy mmProxy = new TransparentUpgradeableProxy(
            address(mmImpl), proxyAdminOwner, abi.encodeCall(MigrationManager.initialize, (admin, address(bridge)))
        );
        mm = MigrationManager(payable(address(mmProxy)));

        // Generic vbToken
        GenericVaultBridgeToken vbImpl = new GenericVaultBridgeToken();
        VaultBridgeToken.InitializationParameters memory p = VaultBridgeToken.InitializationParameters({
            owner: admin,
            name: "Vault Bridge Mock USD",
            symbol: "vbMUSD",
            underlyingToken: address(underlying),
            minimumReservePercentage: minReservePct,
            yieldVault: address(vault),
            yieldRecipient: yieldRecipient,
            lxlyBridge: address(bridge),
            minimumYieldVaultDeposit: 0,
            migrationManager: address(mm),
            yieldVaultMaximumSlippagePercentage: slippage,
            vaultBridgeTokenPart2: address(part2)
        });
        TransparentUpgradeableProxy vbProxy = new TransparentUpgradeableProxy(
            address(vbImpl),
            proxyAdminOwner,
            abi.encodeCall(GenericVaultBridgeToken.initialize, (address(initializer), p))
        );
        vb = GenericVaultBridgeToken(payable(address(vbProxy)));

        // VbETH
        VbETH vbEthImpl = new VbETH();
        VaultBridgeToken.InitializationParameters memory pe = p;
        pe.name = "Vault Bridge ETH";
        pe.symbol = "vbETH";
        pe.underlyingToken = address(weth);
        pe.yieldVault = address(wethVault);
        TransparentUpgradeableProxy vbEthProxy = new TransparentUpgradeableProxy(
            address(vbEthImpl),
            proxyAdminOwner,
            abi.encodeCall(VbETH.initialize, (address(initializer), pe))
        );
        vbEth = VbETH(payable(address(vbEthProxy)));

        // Roles: admin holds all in prod Safes; split here for access tests.
        vm.startPrank(admin);
        vb.grantRole(vb.YIELD_COLLECTOR_ROLE(), collector);
        vb.grantRole(vb.REBALANCER_ROLE(), rebalancer);
        vb.grantRole(vb.PAUSER_ROLE(), pauser);
        vbEth.grantRole(vbEth.YIELD_COLLECTOR_ROLE(), collector);
        vbEth.grantRole(vbEth.REBALANCER_ROLE(), rebalancer);
        vbEth.grantRole(vbEth.PAUSER_ROLE(), pauser);

        // Configure network-20 converter for both vbTokens.
        uint32[] memory nets = new uint32[](1);
        nets[0] = NETWORK_Y;
        address[] memory convs = new address[](1);
        convs[0] = converter;
        mm.configureNativeConverters(nets, convs, payable(address(vb)));
        vm.stopPrank();
    }

    /// @notice Fund MigrationManager with `assets` underlying (as a claimed asset leaf would)
    /// then deliver the COMPLETE_MIGRATION message as the bridge.
    function _completeMigration(uint256 shares, uint256 assets) internal {
        underlying.mint(address(mm), assets);
        bytes memory data = abi.encode(uint8(0), abi.encode(shares, assets)); // instruction 0 = COMPLETE_MIGRATION (checked in test)
        vm.prank(address(bridge));
        mm.onMessageReceived(converter, NETWORK_Y, data);
    }

    function _fundUser(address user, uint256 amount) internal {
        underlying.mint(user, amount);
        vm.prank(user);
        underlying.approve(address(vb), type(uint256).max);
    }
}

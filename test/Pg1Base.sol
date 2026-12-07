// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {MinimalTest} from "./MinimalTest.sol";
import {MockERC20, MockBridge, MinimalProxy} from "./Mocks.sol";
import {VaultBridgeToken} from "../src/VaultBridgeToken.sol";
import {VaultBridgeTokenPart2} from "../src/VaultBridgeTokenPart2.sol";
import {VaultBridgeTokenInitializer} from "../src/VaultBridgeTokenInitializer.sol";
import {GenericVaultBridgeToken} from "../src/vault-bridge-tokens/GenericVaultBridgeToken.sol";
import {MigrationManager} from "../src/MigrationManager.sol";

/// @notice Production-shaped deployment base: Part2 + Initializer singletons,
/// MigrationManager behind a proxy, GenericVaultBridgeToken behind a proxy.
abstract contract Pg1Base is MinimalTest {
    uint256 internal constant SLIPPAGE = 1e16; // 1%
    uint256 internal constant U = 1e6; // 1 USDC (6 decimals)

    address internal admin;
    address internal alice;
    address internal bob;
    address internal carol;
    address internal yieldRecipient;
    address internal converter;

    MockERC20 internal usdc;

    function setUp() public virtual {
        admin = makeAddr("admin");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        carol = makeAddr("carol");
        yieldRecipient = makeAddr("yieldRecipient");
        converter = makeAddr("nativeConverter");
        usdc = new MockERC20();
    }

    /// @notice Deploy a full system with the production implementation + Part2.
    function _deploySystem(address vault, uint256 minReserve)
        internal
        returns (VaultBridgeToken vb, MigrationManager mm, MockBridge bridge)
    {
        return _deploySystemCustom(
            address(new GenericVaultBridgeToken()), address(new VaultBridgeTokenPart2()), vault, minReserve
        );
    }

    /// @notice Deploy a full system with caller-supplied vbToken implementation
    /// and Part2 singleton (used by the fix-independence variant cells).
    function _deploySystemCustom(address impl, address part2, address vault, uint256 minReserve)
        internal
        returns (VaultBridgeToken vb, MigrationManager mm, MockBridge bridge)
    {
        VaultBridgeTokenInitializer initializer = new VaultBridgeTokenInitializer();
        bridge = new MockBridge();

        MigrationManager mmImpl = new MigrationManager();
        mm = MigrationManager(
            payable(address(
                new MinimalProxy(address(mmImpl), abi.encodeCall(MigrationManager.initialize, (admin, address(bridge))))
            ))
        );

        VaultBridgeToken.InitializationParameters memory params = VaultBridgeToken.InitializationParameters({
            owner: admin,
            name: "Vault Bridge USDC",
            symbol: "vbUSDC",
            underlyingToken: address(usdc),
            minimumReservePercentage: minReserve,
            yieldVault: vault,
            yieldRecipient: yieldRecipient,
            lxlyBridge: address(bridge),
            minimumYieldVaultDeposit: 0,
            migrationManager: address(mm),
            yieldVaultMaximumSlippagePercentage: SLIPPAGE,
            vaultBridgeTokenPart2: part2
        });

        vb = VaultBridgeToken(
            payable(address(
                new MinimalProxy(
                    impl, abi.encodeCall(GenericVaultBridgeToken.initialize, (address(initializer), params))
                )
            ))
        );

        vm.startPrank(admin);
        vb.grantRole(vb.YIELD_COLLECTOR_ROLE(), admin);
        vb.grantRole(vb.REBALANCER_ROLE(), admin);
        vm.stopPrank();

        _fundUser(vb, alice);
        _fundUser(vb, bob);
        _fundUser(vb, carol);
    }

    function _fundUser(VaultBridgeToken vb, address user) internal {
        usdc.mint(user, 100_000_000 * U);
        vm.prank(user);
        usdc.approve(address(vb), type(uint256).max);
    }

    function _part2(VaultBridgeToken vb) internal pure returns (VaultBridgeTokenPart2) {
        return VaultBridgeTokenPart2(payable(address(vb)));
    }

    function _deposit(VaultBridgeToken vb, address user, uint256 assets) internal returns (uint256 shares) {
        vm.prank(user);
        shares = vb.deposit(assets, user);
    }

    function _withdraw(VaultBridgeToken vb, address user, uint256 assets) internal returns (uint256 shares) {
        vm.prank(user);
        shares = vb.withdraw(assets, user, user);
    }

    function _configureConverter(MigrationManager mm, VaultBridgeToken vb) internal {
        uint32[] memory ids = new uint32[](1);
        ids[0] = 1;
        address[] memory converters = new address[](1);
        converters[0] = converter;
        vm.prank(admin);
        mm.configureNativeConverters(ids, converters, payable(address(vb)));
    }
}

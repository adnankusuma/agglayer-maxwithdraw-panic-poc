// SPDX-License-Identifier: LicenseRef-PolygonLabs-Open-Attribution OR LicenseRef-PolygonLabs-Source-Available
pragma solidity 0.8.29;

import {VaultBridgeTokenYs1Fix} from "./VaultBridgeTokenYs1Fix.sol";
import {IVersioned} from "../etc/IVersioned.sol";

/// @notice Generic wrapper for the Ys1Fix fix-independence variant.
contract GenericVaultBridgeTokenYs1Fix is VaultBridgeTokenYs1Fix {
    constructor() {
        _disableInitializers();
    }

    function initialize(address initializer_, VaultBridgeTokenYs1Fix.InitializationParameters calldata initParams)
        external
        initializer
    {
        __VaultBridgeToken_init(initializer_, initParams);
    }

    function version() external pure virtual returns (string memory) {
        return "0.5.0";
    }
}

// SPDX-License-Identifier: LicenseRef-PolygonLabs-Open-Attribution OR LicenseRef-PolygonLabs-Source-Available
pragma solidity 0.8.29;

import {VaultBridgeTokenP31Fix} from "./VaultBridgeTokenP31Fix.sol";
import {IVersioned} from "../etc/IVersioned.sol";

/// @notice Generic wrapper for the P31Fix fix-independence variant.
contract GenericVaultBridgeTokenP31Fix is VaultBridgeTokenP31Fix {
    constructor() {
        _disableInitializers();
    }

    function initialize(address initializer_, VaultBridgeTokenP31Fix.InitializationParameters calldata initParams)
        external
        initializer
    {
        __VaultBridgeToken_init(initializer_, initParams);
    }

    function version() external pure virtual returns (string memory) {
        return "0.5.0";
    }
}

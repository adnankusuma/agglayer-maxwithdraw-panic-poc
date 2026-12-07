// SPDX-License-Identifier: LicenseRef-PolygonLabs-Open-Attribution OR LicenseRef-PolygonLabs-Source-Available
pragma solidity 0.8.29;

import {VaultBridgeTokenPg1Fix} from "./VaultBridgeTokenPg1Fix.sol";
import {IVersioned} from "../etc/IVersioned.sol";

/// @notice Generic wrapper for the Pg1Fix fix-independence variant.
contract GenericVaultBridgeTokenPg1Fix is VaultBridgeTokenPg1Fix {
    constructor() {
        _disableInitializers();
    }

    function initialize(address initializer_, VaultBridgeTokenPg1Fix.InitializationParameters calldata initParams)
        external
        initializer
    {
        __VaultBridgeToken_init(initializer_, initParams);
    }

    function version() external pure virtual returns (string memory) {
        return "0.5.0";
    }
}

// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.0 <0.9.0;

import {DeployScript} from "./DeployScript.sol";

import {ExtensibleFallbackHandler} from "safe/handler/ExtensibleFallbackHandler.sol";

/// @title Extensible fallback handler deployment
/// @author mfw78
/// @notice Deploys the Safe extensible fallback handler using the configured salt.
contract DeployExtensibleFallbackHandler is DeployScript {
    /// @notice Broadcast the deployment if the predicted CREATE2 address is empty.
    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        bytes32 salt = deploymentSalt();

        vm.startBroadcast(deployerPrivateKey);

        if (pending("ExtensibleFallbackHandler", salt, type(ExtensibleFallbackHandler).creationCode)) {
            new ExtensibleFallbackHandler{salt: salt}();
        }

        vm.stopBroadcast();
    }
}

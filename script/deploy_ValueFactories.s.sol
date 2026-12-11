// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.0 <0.9.0;

import {DeployScript} from "./DeployScript.sol";

import {CurrentBlockTimestampFactory} from "../src/value_factories/CurrentBlockTimestampFactory.sol";

/// @title Value factory deployment
/// @author mfw78
/// @notice Deploys the factory that supplies the current block timestamp.
contract DeployValueFactories is DeployScript {
    /// @notice Broadcast the deployment if the predicted CREATE2 address is empty.
    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        bytes32 salt = deploymentSalt();

        vm.startBroadcast(deployerPrivateKey);

        if (pending("CurrentBlockTimestampFactory", salt, type(CurrentBlockTimestampFactory).creationCode)) {
            new CurrentBlockTimestampFactory{salt: salt}();
        }

        vm.stopBroadcast();
    }
}

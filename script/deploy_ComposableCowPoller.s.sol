// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.0 <0.9.0;

import {DeployScript} from "./DeployScript.sol";

import {ComposableCoW} from "../src/ComposableCoW.sol";
import {ComposableCowPoller, ICowShedFactory} from "../src/ComposableCowPoller.sol";

/// @title ComposableCowPoller deployment
/// @author Anxo Rodriguez
/// @notice Deploys a poller for the configured ComposableCoW and CowShed factory.
contract DeployComposableCowPoller is DeployScript {
    /// @notice Broadcast the deployment if the predicted CREATE2 address is empty.
    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        bytes32 salt = deploymentSalt();
        ComposableCoW composableCow = composableCoWAddress();
        ICowShedFactory cowShedFactory = cowShedFactoryForComposableCoWAddress();
        bytes memory initcode =
            abi.encodePacked(type(ComposableCowPoller).creationCode, abi.encode(composableCow, cowShedFactory));

        vm.startBroadcast(deployerPrivateKey);

        if (pending("ComposableCowPoller", salt, initcode)) {
            new ComposableCowPoller{salt: salt}(composableCow, cowShedFactory);
        }

        vm.stopBroadcast();
    }
}

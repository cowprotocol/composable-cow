// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {GPv2Settlement} from "cowprotocol/contracts/GPv2Settlement.sol";
import {IPool} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {IGiverPositionManager} from "aave-v4/src/position-manager/interfaces/IGiverPositionManager.sol";
import {ITakerPositionManager} from "aave-v4/src/position-manager/interfaces/ITakerPositionManager.sol";

import {IFlashLoanRouter} from "../../lib/flash-loan-router/src/interface/IFlashLoanRouter.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {IConditionalOrder} from "../interfaces/IConditionalOrder.sol";
import {AaveV4PositionProtector} from "./AaveV4PositionProtector.sol";

/// @notice Deploys one V4 Protector per borrower and dependency configuration.
contract AaveV4PositionProtectorFactory {
    struct Dependencies {
        IConditionalOrder handler;
        ComposableCoW registry;
        GPv2Settlement settlement;
        IPool flashLender;
        IFlashLoanRouter router;
        IGiverPositionManager giver;
        ITakerPositionManager taker;
    }

    /// @notice Returns the caller's Protector for these dependencies, deploying it on first use.
    function deploy(Dependencies calldata deps) external returns (AaveV4PositionProtector) {
        bytes memory initCode = _initCode(msg.sender, deps);
        address protector = Create2.computeAddress(0, keccak256(initCode));
        if (protector.code.length == 0) protector = Create2.deploy(0, 0, initCode);
        return AaveV4PositionProtector(protector);
    }

    /// @notice Returns the borrower's Protector address before or after deployment.
    function predict(address borrower, Dependencies calldata deps) external view returns (address) {
        return Create2.computeAddress(0, keccak256(_initCode(borrower, deps)));
    }

    function _initCode(address borrower, Dependencies calldata deps) internal pure returns (bytes memory) {
        // The borrower in the constructor arguments already distinguishes CREATE2 addresses.
        return bytes.concat(
            type(AaveV4PositionProtector).creationCode,
            abi.encode(
                deps.handler,
                deps.registry,
                deps.settlement,
                deps.flashLender,
                deps.router,
                borrower,
                deps.giver,
                deps.taker
            )
        );
    }
}

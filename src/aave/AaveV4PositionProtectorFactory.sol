// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {IPool} from "aave-v3-origin/contracts/interfaces/IPool.sol";
import {IGiverPositionManager} from "aave-v4/src/position-manager/interfaces/IGiverPositionManager.sol";
import {ITakerPositionManager} from "aave-v4/src/position-manager/interfaces/ITakerPositionManager.sol";

import {IFlashLoanRouter} from "../../lib/flash-loan-router/src/interface/IFlashLoanRouter.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {IConditionalOrder} from "../interfaces/IConditionalOrder.sol";
import {AaveV4PositionProtector} from "./AaveV4PositionProtector.sol";

/// @notice Deploys one V4 Protector per borrower with fixed protocol dependencies.
contract AaveV4PositionProtectorFactory {
    AaveV4ProtectorCreationCode private immutable codeStore;
    IConditionalOrder private immutable handler;
    ComposableCoW private immutable registry;
    IPool private immutable flashLender;
    IFlashLoanRouter private immutable router;
    IGiverPositionManager private immutable giver;
    ITakerPositionManager private immutable taker;

    constructor(
        IConditionalOrder handler_,
        ComposableCoW registry_,
        IPool flashLender_,
        IFlashLoanRouter router_,
        IGiverPositionManager giver_,
        ITakerPositionManager taker_
    ) {
        codeStore = new AaveV4ProtectorCreationCode();
        handler = handler_;
        registry = registry_;
        flashLender = flashLender_;
        router = router_;
        giver = giver_;
        taker = taker_;
    }

    /// @notice Returns the caller's Protector, deploying it on first use.
    function deploy() external returns (AaveV4PositionProtector) {
        bytes memory initCode = _initCode(msg.sender);
        address protector = Create2.computeAddress(0, keccak256(initCode));
        if (protector.code.length == 0) protector = Create2.deploy(0, 0, initCode);
        return AaveV4PositionProtector(protector);
    }

    /// @notice Returns the borrower's Protector address before or after deployment.
    function predict(address borrower) external view returns (address) {
        return Create2.computeAddress(0, keccak256(_initCode(borrower)));
    }

    function _initCode(address borrower) private view returns (bytes memory) {
        // The borrower in the constructor arguments already distinguishes CREATE2 addresses.
        return bytes.concat(codeStore.get(), abi.encode(handler, registry, flashLender, router, borrower, giver, taker));
    }
}

/// @dev Keeps the Protector's creation code outside the factory's size-limited runtime.
contract AaveV4ProtectorCreationCode {
    function get() external pure returns (bytes memory) {
        return type(AaveV4PositionProtector).creationCode;
    }
}

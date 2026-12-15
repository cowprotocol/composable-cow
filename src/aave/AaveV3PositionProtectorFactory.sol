// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {CoWSettlement} from "../vendored/CoWSettlement.sol";
import {IAaveFlashLender} from "../vendored/IAaveFlashLender.sol";
import {IPoolAddressesProviderRegistry} from "aave-v3-origin/contracts/interfaces/IPoolAddressesProviderRegistry.sol";

import {IFlashLoanRouter} from "../vendored/IFlashLoanRouter.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {IConditionalOrder} from "../interfaces/IConditionalOrder.sol";
import {AaveV3PositionProtector} from "./AaveV3PositionProtector.sol";

/// @notice Deploys one Protector per borrower and market.
/// @author CoW Foundation
contract AaveV3PositionProtectorFactory {
    /// @notice The borrower already has a Protector with different dependencies for this market.
    error ConflictingDeployment();

    /// @notice Emitted when the factory deploys a new Protector.
    /// @param borrower Borrower who owns the Protector.
    /// @param protector Address of the new Protector.
    event ProtectorDeployed(address indexed borrower, address indexed protector);

    /// @notice Protectors deployed by each borrower, in deployment order.
    mapping(address borrower => address[]) internal protectors;
    mapping(address borrower => mapping(address market => address)) private byMarket;

    struct Dependencies {
        IConditionalOrder handler;
        ComposableCoW registry;
        CoWSettlement settlement;
        IAaveFlashLender flashLender;
        IFlashLoanRouter router;
        IPoolAddressesProviderRegistry providerRegistry;
        address market;
    }

    /// @notice Deploys the caller's Protector or reuses it if all dependencies match.
    /// @param deps Contract addresses to deploy with.
    /// @return The caller's new or existing Protector.
    function deploy(Dependencies calldata deps) external returns (AaveV3PositionProtector) {
        bytes memory initCode = _initCode(msg.sender, deps);
        address protector = Create2.computeAddress(0, keccak256(initCode));
        address existing = byMarket[msg.sender][deps.market];
        if (existing == address(0)) {
            byMarket[msg.sender][deps.market] = protector;
            Create2.deploy(0, 0, initCode);
            protectors[msg.sender].push(protector);
            emit ProtectorDeployed(msg.sender, protector);
        } else {
            require(existing == protector, ConflictingDeployment());
        }
        return AaveV3PositionProtector(protector);
    }

    /// @notice Lists the Protectors this factory deployed for a borrower.
    /// @param borrower Borrower to look up.
    /// @return Protector addresses in deployment order.
    function getProtectors(address borrower) external view returns (address[] memory) {
        return protectors[borrower];
    }

    /// @notice Gives the same address before and after deployment.
    /// @param borrower Account to protect.
    /// @param deps Contract addresses to deploy with.
    /// @return Where the factory deploys this Protector.
    function predict(address borrower, Dependencies calldata deps) external view returns (address) {
        return Create2.computeAddress(0, keccak256(_initCode(borrower, deps)));
    }

    function _initCode(address borrower, Dependencies calldata deps) internal pure returns (bytes memory) {
        // CREATE2 includes the borrower in the address calculation, so the salt can stay zero.
        return bytes.concat(
            type(AaveV3PositionProtector).creationCode,
            abi.encode(
                deps.handler,
                deps.registry,
                deps.settlement,
                deps.flashLender,
                deps.router,
                borrower,
                deps.providerRegistry,
                deps.market
            )
        );
    }
}

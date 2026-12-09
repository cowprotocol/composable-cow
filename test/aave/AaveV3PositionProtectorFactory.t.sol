// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IPoolAddressesProviderRegistry} from "aave-v3-origin/contracts/interfaces/IPoolAddressesProviderRegistry.sol";

import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {AaveV3PositionProtector} from "../../src/aave/AaveV3PositionProtector.sol";
import {AaveV3PositionProtectorFactory} from "../../src/aave/AaveV3PositionProtectorFactory.sol";
import {AavePositionProtection} from "../../src/types/AavePositionProtection.sol";
import {CoWSettlement} from "../../src/vendored/CoWSettlement.sol";
import {IAaveFlashLender} from "../../src/vendored/IAaveFlashLender.sol";
import {IFlashLoanRouter} from "../../src/vendored/IFlashLoanRouter.sol";
import {CoWProtocol} from "../helpers/CoWProtocol.t.sol";

contract AaveV3PositionProtectorFactoryTest is CoWProtocol {
    AaveV3PositionProtectorFactory internal factory;
    AaveV3PositionProtectorFactory.Dependencies internal deps;
    AaveV3PositionProtector internal protector;
    address internal borrower = makeAddr("borrower");

    function setUp() public override {
        super.setUp();
        address registry = makeAddr("provider registry");
        vm.etch(registry, hex"00"); // The constructor requires a deployed provider registry.
        deps = AaveV3PositionProtectorFactory.Dependencies({
            handler: new AavePositionProtection(),
            registry: new ComposableCoW(address(settlement)),
            settlement: CoWSettlement(address(settlement)),
            flashLender: IAaveFlashLender(makeAddr("lender")),
            router: IFlashLoanRouter(deployCode("./test/vendored/FlashLoanRouter.json", abi.encode(settlement))),
            providerRegistry: IPoolAddressesProviderRegistry(registry)
        });

        factory = new AaveV3PositionProtectorFactory();
        vm.prank(borrower);
        protector = factory.deploy(deps);
    }

    function test_fuzz_success_factoryPredictsDistinctProtectorsAndReusesDeployments(address other) external {
        vm.assume(other != borrower && other != address(0));
        vm.prank(borrower);
        assertEq(address(factory.deploy(deps)), address(protector));

        address predicted = factory.predict(other, deps);
        assertTrue(predicted != address(protector));
        assertEq(predicted.code.length, 0);

        vm.prank(other);
        AaveV3PositionProtector second = factory.deploy(deps);

        assertEq(address(second), predicted);
        assertEq(second.borrower(), other);
        assertEq(factory.predict(borrower, deps), address(protector));
    }

    function test_success_newDependenciesDeployAnotherProtectorForSameBorrower() external {
        AaveV3PositionProtectorFactory.Dependencies memory updated = deps;
        updated.router = IFlashLoanRouter(deployCode("./test/vendored/FlashLoanRouter.json", abi.encode(settlement)));
        address predicted = factory.predict(borrower, updated);
        assertTrue(predicted != address(protector));
        vm.startPrank(borrower);
        assertEq(address(factory.deploy(updated)), predicted);
        assertEq(address(factory.deploy(updated)), predicted);
        assertEq(address(factory.deploy(deps)), address(protector));
        vm.stopPrank();
    }

    function test_success_factoryRetriesDeploymentOnceProviderRegistryHasCode() external {
        address registry = makeAddr("new provider registry");
        AaveV3PositionProtectorFactory.Dependencies memory updated = deps;
        updated.providerRegistry = IPoolAddressesProviderRegistry(registry);
        address predicted = factory.predict(borrower, updated);

        vm.startPrank(borrower);
        vm.expectRevert(bytes("Create2: Failed on deploy"));
        factory.deploy(updated);
        assertEq(predicted.code.length, 0);

        // Once the missing registry exists, the same configuration can deploy at the original prediction.
        vm.etch(registry, hex"00");
        assertEq(address(factory.deploy(updated)), predicted);
        vm.stopPrank();
    }
}

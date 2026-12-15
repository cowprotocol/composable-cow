// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IPoolAddressesProviderRegistry} from "aave-v3-origin/contracts/interfaces/IPoolAddressesProviderRegistry.sol";

import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {AaveV3PositionProtector} from "../../src/aave/AaveV3PositionProtector.sol";
import {AaveV3PositionProtectorFactory} from "../../src/aave/AaveV3PositionProtectorFactory.sol";
import {AavePositionProtectionHandler} from "../../src/types/AavePositionProtectionHandler.sol";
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
        deps = AaveV3PositionProtectorFactory.Dependencies({
            handler: new AavePositionProtectionHandler(),
            registry: new ComposableCoW(address(settlement)),
            settlement: CoWSettlement(address(settlement)),
            flashLender: IAaveFlashLender(makeAddr("lender")),
            router: IFlashLoanRouter(makeAddr("router")),
            market: makeAddr("market"),
            providerRegistry: IPoolAddressesProviderRegistry(makeAddr("provider registry"))
        });

        factory = new AaveV3PositionProtectorFactory();
        assertLe(address(factory).code.length, 24_576, "V3 factory exceeds the EIP-170 code size limit");

        vm.prank(borrower);
        protector = factory.deploy(deps);
    }

    function test_fuzz_success_factoryPredictsDistinctProtectorsAndReusesDeployments(address other) external {
        vm.assume(other != borrower && other != address(0));
        assertEq(factory.getProtectors(other).length, 0);

        vm.recordLogs();
        vm.prank(borrower);
        assertEq(address(factory.deploy(deps)), address(protector));
        assertEq(vm.getRecordedLogs().length, 0);

        address predicted = factory.predict(other, deps);
        assertTrue(predicted != address(protector));
        assertEq(predicted.code.length, 0);

        vm.expectEmit(address(factory));
        emit AaveV3PositionProtectorFactory.ProtectorDeployed(other, predicted);
        vm.prank(other);
        AaveV3PositionProtector second = factory.deploy(deps);

        assertEq(address(second), predicted);
        assertEq(second.borrower(), other);
        address[] memory listed = factory.getProtectors(other);
        assertEq(listed.length, 1);
        assertEq(listed[0], predicted);
        assertEq(factory.predict(borrower, deps), address(protector));
    }

    function test_revertWhen_sameMarketHasDifferentDependencies() external {
        deps.router = IFlashLoanRouter(makeAddr("other router"));
        vm.prank(borrower);
        vm.expectRevert(AaveV3PositionProtectorFactory.ConflictingDeployment.selector);
        factory.deploy(deps);
        assertEq(factory.getProtectors(borrower).length, 1);
    }

    function test_success_sameBorrowerCanProtectAnotherMarket() external {
        AaveV3PositionProtectorFactory.Dependencies memory updated = deps;
        updated.market = makeAddr("other market");
        address predicted = factory.predict(borrower, updated);
        assertTrue(predicted != address(protector));
        vm.startPrank(borrower);
        assertEq(address(factory.deploy(updated)), predicted);
        assertEq(address(factory.deploy(updated)), predicted);
        assertEq(address(factory.deploy(deps)), address(protector));
        vm.stopPrank();

        address[] memory listed = factory.getProtectors(borrower);
        assertEq(listed.length, 2);
        assertEq(listed[0], address(protector));
        assertEq(listed[1], predicted);
    }

    function test_revertWhen_providerRegistryIsZero() external {
        deps.market = makeAddr("other market");
        deps.providerRegistry = IPoolAddressesProviderRegistry(address(0));

        vm.prank(borrower);
        vm.expectRevert(bytes("Create2: Failed on deploy"));
        factory.deploy(deps);
    }
}

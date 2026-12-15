// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {IGiverPositionManager} from "aave-v4/src/position-manager/interfaces/IGiverPositionManager.sol";
import {ITakerPositionManager} from "aave-v4/src/position-manager/interfaces/ITakerPositionManager.sol";

import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {AaveV4PositionProtector} from "../../src/aave/AaveV4PositionProtector.sol";
import {AaveV4PositionProtectorFactory} from "../../src/aave/AaveV4PositionProtectorFactory.sol";
import {AavePositionProtectionHandler} from "../../src/types/AavePositionProtectionHandler.sol";
import {CoWSettlement} from "../../src/vendored/CoWSettlement.sol";
import {IAaveFlashLender} from "../../src/vendored/IAaveFlashLender.sol";
import {IFlashLoanRouter} from "../../src/vendored/IFlashLoanRouter.sol";
import {CoWProtocol} from "../helpers/CoWProtocol.t.sol";

contract AaveV4PositionProtectorFactoryTest is CoWProtocol {
    AaveV4PositionProtectorFactory internal factory;
    AaveV4PositionProtectorFactory.Dependencies internal deps;
    AaveV4PositionProtector internal protector;
    address internal borrower = makeAddr("borrower");

    function setUp() public override {
        super.setUp();
        address giver = makeAddr("giver");
        address taker = makeAddr("taker");
        vm.etch(giver, hex"00"); // The constructor requires deployed managers.
        vm.etch(taker, hex"00");
        deps = AaveV4PositionProtectorFactory.Dependencies({
            handler: new AavePositionProtectionHandler(),
            registry: new ComposableCoW(address(settlement)),
            settlement: CoWSettlement(address(settlement)),
            flashLender: IAaveFlashLender(makeAddr("lender")),
            router: IFlashLoanRouter(makeAddr("router")),
            market: makeAddr("market"),
            giver: IGiverPositionManager(giver),
            taker: ITakerPositionManager(taker)
        });

        factory = new AaveV4PositionProtectorFactory();
        assertLe(address(factory).code.length, 24_576, "V4 factory exceeds the EIP-170 code size limit");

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
        emit AaveV4PositionProtectorFactory.ProtectorDeployed(other, predicted);
        vm.prank(other);
        AaveV4PositionProtector second = factory.deploy(deps);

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
        vm.expectRevert(AaveV4PositionProtectorFactory.ConflictingDeployment.selector);
        factory.deploy(deps);
        assertEq(factory.getProtectors(borrower).length, 1);
    }

    function test_success_sameBorrowerCanProtectAnotherMarket() external {
        AaveV4PositionProtectorFactory.Dependencies memory updated = deps;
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

    function test_fuzz_success_factoryRetriesDeploymentOnceManagerHasCode(bool replaceGiver) external {
        address manager = makeAddr("new manager");
        AaveV4PositionProtectorFactory.Dependencies memory updated = deps;
        updated.market = makeAddr("other market");
        if (replaceGiver) updated.giver = IGiverPositionManager(manager);
        else updated.taker = ITakerPositionManager(manager);
        address predicted = factory.predict(borrower, updated);

        vm.startPrank(borrower);
        vm.expectRevert(bytes("Create2: Failed on deploy"));
        factory.deploy(updated);
        assertEq(predicted.code.length, 0);

        // Once the missing manager exists, the same configuration can deploy at the original prediction.
        vm.etch(manager, hex"00");
        assertEq(address(factory.deploy(updated)), predicted);
        vm.stopPrank();
    }
}

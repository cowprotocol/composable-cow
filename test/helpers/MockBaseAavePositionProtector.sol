// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {ComposableCoW} from "../../src/ComposableCoW.sol";
import {BaseAavePositionProtector} from "../../src/aave/BaseAavePositionProtector.sol";
import {IConditionalOrder} from "../../src/interfaces/IConditionalOrder.sol";
import {CoWSettlement} from "../../src/vendored/CoWSettlement.sol";
import {IAaveFlashLender} from "../../src/vendored/IAaveFlashLender.sol";
import {IFlashLoanRouter} from "../../src/vendored/IFlashLoanRouter.sol";

/// @notice Simulates an Aave position while using the real CoW settlement flow.
contract MockBaseAavePositionProtector is BaseAavePositionProtector {
    uint256 internal debt;
    uint256 internal repaymentFee;
    uint256 internal withdrawalRounding;
    uint256 internal healthFactor;
    uint256 internal healthFactorAfterRepayment;
    uint256 internal collateralPrice;
    uint256 internal debtPrice;
    uint8 internal collateralDecimals;
    uint8 internal debtDecimals;

    constructor(
        IConditionalOrder handler,
        ComposableCoW registry,
        CoWSettlement settlement,
        IAaveFlashLender lender,
        IFlashLoanRouter router,
        address borrower,
        address market
    ) BaseAavePositionProtector(handler, registry, settlement, lender, router, borrower, market) {}

    function setProtection(Limits calldata limits, Pair[] calldata pairs) external onlyBorrower whenIdle {
        _beginProtection(limits);
        for (uint256 i; i < pairs.length; ++i) {
            _addPair(pairs[i]);
        }
        _finishProtection();
    }

    function setWithdrawalRounding(uint256 amount) external {
        withdrawalRounding = amount;
    }

    function setDebt(uint256 amount) external {
        debt = amount;
    }

    function setRepaymentFee(uint256 amount) external {
        repaymentFee = amount;
    }

    function setHealthFactors(uint256 current, uint256 afterRepayment) external {
        healthFactor = current;
        healthFactorAfterRepayment = afterRepayment;
    }

    function setOraclePrices(
        uint256 collateralTokenPrice,
        uint256 debtTokenPrice,
        uint8 collateralTokenDecimals,
        uint8 debtTokenDecimals
    ) external {
        collateralPrice = collateralTokenPrice;
        debtPrice = debtTokenPrice;
        collateralDecimals = collateralTokenDecimals;
        debtDecimals = debtTokenDecimals;
    }

    function _position(PositionProtectionConfig memory currentConfig)
        internal
        view
        override
        returns (Position memory p)
    {
        p.debt = debt;
        p.healthFactor = healthFactor;
        p.allowance = currentConfig.collateralToken.allowance(BORROWER, address(this));

        if (p.allowance != 0 && p.debt != 0 && _isInTriggerRange(p.healthFactor, currentConfig.triggerHF)) {
            p.collateralBalance = currentConfig.collateralToken.balanceOf(BORROWER);
        }
    }

    function _debtBalance(PositionProtectionConfig memory) internal view override returns (uint256) {
        return debt;
    }

    function _healthFactor(address) internal view override returns (uint256) {
        return healthFactor;
    }

    function _marketPrices(PositionProtectionConfig memory)
        internal
        view
        override
        returns (uint256, uint256, uint8, uint8)
    {
        return (collateralPrice, debtPrice, collateralDecimals, debtDecimals);
    }

    function _repayPositionDebt(PositionProtectionConfig memory currentConfig, uint256 amount) internal override {
        debt -= amount;
        healthFactor = healthFactorAfterRepayment;
        require(currentConfig.debtToken.transfer(address(FLASH_LENDER), amount + repaymentFee));
    }

    function _withdrawCollateral(PositionProtectionConfig memory currentConfig, uint256 amount)
        internal
        override
        returns (uint256)
    {
        require(currentConfig.collateralToken.transferFrom(BORROWER, address(this), amount));
        if (withdrawalRounding != 0) {
            require(currentConfig.collateralToken.transferFrom(BORROWER, address(FLASH_LENDER), withdrawalRounding));
        }
        return amount + withdrawalRounding;
    }

    function _refundUnusedCollateral(PositionProtectionConfig memory currentConfig, uint256 amount)
        internal
        override
        returns (uint256)
    {
        require(currentConfig.collateralToken.transfer(BORROWER, amount));
        return amount;
    }
}

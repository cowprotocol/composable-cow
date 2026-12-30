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
    TokenPair[] internal pairs;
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
        address borrower
    ) BaseAavePositionProtector(handler, registry, settlement, lender, router, borrower) {}

    function setProtection(PositionProtectionConfig calldata newConfig, TokenPair calldata pair)
        external
        onlyBorrower
        whenIdle
    {
        _clearPairs(pairs);
        _approvePair(pair.collateralToken, pair.debtToken);
        pairs.push(pair);
        _setProtection(newConfig);
    }

    function quoteInputs() external view override returns (PositionQuoteData[] memory) {
        return _quoteInputs(pairs);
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

    function _position(PositionProtectionConfig memory config, TokenPair memory pair)
        internal
        view
        override
        returns (Position memory p)
    {
        p.debt = debt;
        p.healthFactor = healthFactor;
        p.allowance = pair.collateralToken.allowance(BORROWER, address(this));

        if (p.allowance != 0 && p.debt != 0 && _isInTriggerRange(p.healthFactor, config.deleverageTriggerHF)) {
            p.collateralBalance = pair.collateralToken.balanceOf(BORROWER);
        }
    }

    function _debtBalance(TokenPair memory) internal view override returns (uint256) {
        return debt;
    }

    function _healthFactor(address) internal view override returns (uint256) {
        return healthFactor;
    }

    function _marketPrices(TokenPair memory) internal view override returns (uint256, uint256, uint8, uint8) {
        return (collateralPrice, debtPrice, collateralDecimals, debtDecimals);
    }

    function _repayPositionDebt(TokenPair memory pair, uint256 amount) internal override {
        debt -= amount;
        healthFactor = healthFactorAfterRepayment;
        require(pair.debtToken.transfer(address(FLASH_LENDER), amount + repaymentFee));
    }

    function _withdrawCollateral(TokenPair memory pair, uint256 amount) internal override returns (uint256) {
        require(pair.collateralToken.transferFrom(BORROWER, address(this), amount));
        if (withdrawalRounding != 0) {
            require(pair.collateralToken.transferFrom(BORROWER, address(FLASH_LENDER), withdrawalRounding));
        }
        return amount + withdrawalRounding;
    }

    function _refundUnusedCollateral(TokenPair memory pair, uint256 amount) internal override returns (uint256) {
        require(pair.collateralToken.transfer(BORROWER, amount));
        return amount;
    }
}

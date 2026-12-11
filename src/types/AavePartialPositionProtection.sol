// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {BaseConditionalOrder} from "../BaseConditionalOrder.sol";
import {ComposableCoW} from "../ComposableCoW.sol";
import {IConditionalOrder, GPv2Order} from "../interfaces/IConditionalOrder.sol";
import {IERC20} from "cowprotocol/contracts/interfaces/IERC20.sol";

interface IPartialPositionProtector {
    function composableCoW() external view returns (ComposableCoW);
    function partialOrderEligible(bytes32 digest, uint256 generation) external view returns (bool);
}

/// @notice A single BUY may rescue a position in pieces. An expired partial order can leave it below target.
contract AavePartialPositionProtection is BaseConditionalOrder {
    struct Quote {
        IERC20 sellToken;
        IERC20 buyToken;
        uint256 sellAmount;
        uint256 buyAmount;
        bytes32 appData;
        uint32 validTo;
        uint256 generation;
    }

    function getTradeableOrder(address owner, address, bytes32, bytes calldata, bytes calldata input)
        public
        view
        override
        returns (GPv2Order.Data memory order)
    {
        if (input.length == 0) revert IConditionalOrder.PollTryNextBlock("repayment quote required");
        require(input.length > 224, IConditionalOrder.OrderNotValid("invalid partial quote length"));
        Quote memory q = abi.decode(input, (Quote));
        // The signed app-data hash must bind the registration even if the signature is reconstructed.
        bytes calldata document = input[224:];
        bytes memory prefix = abi.encodePacked('{"appCode":"aave-protection-', Strings.toString(q.generation), '",');
        require(
            document.length >= prefix.length && keccak256(document[:prefix.length]) == keccak256(prefix)
                && keccak256(document) == q.appData,
            IConditionalOrder.OrderNotValid("different registration app data")
        );
        require(
            address(q.sellToken) != address(0) && address(q.buyToken) != address(0) && q.sellToken != q.buyToken
                && q.sellAmount != 0 && q.buyAmount != 0 && q.validTo > block.timestamp,
            IConditionalOrder.OrderNotValid("invalid partial quote")
        );
        order = GPv2Order.Data(
            q.sellToken,
            q.buyToken,
            owner,
            q.sellAmount,
            q.buyAmount,
            q.validTo,
            q.appData,
            0,
            GPv2Order.KIND_BUY,
            true,
            GPv2Order.BALANCE_ERC20,
            GPv2Order.BALANCE_ERC20
        );
        IPartialPositionProtector protector = IPartialPositionProtector(owner);
        bytes32 digest = GPv2Order.hash(order, protector.composableCoW().domainSeparator());
        require(
            protector.partialOrderEligible(digest, q.generation),
            IConditionalOrder.PollTryNextBlock("position ineligible")
        );
    }
}

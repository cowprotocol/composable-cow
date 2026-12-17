// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.0 <0.9.0;

/// @title Aggregator V3 price feed
/// @author Felix Leupold
/// @notice Reads an oracle answer and the round in which it was reported.
interface IAggregatorV3Interface {
    /// @notice Returns the number of decimals in the feed answer.
    function decimals() external view returns (uint8);

    /// @notice Returns a description of the feed.
    function description() external view returns (string memory);

    /// @notice Returns the version of the aggregator.
    function version() external view returns (uint256);

    /// @notice Reads the answer for a specific round.
    /// @param _roundId The round to look up.
    /// @return roundId The round identifier.
    /// @return answer The answer reported by the feed.
    /// @return startedAt The timestamp when the round started.
    /// @return updatedAt The timestamp when the answer was updated.
    /// @return answeredInRound The round in which the answer was computed.
    function getRoundData(uint80 _roundId)
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);

    /// @notice Reads the most recent round.
    /// @return roundId The round identifier.
    /// @return answer The answer reported by the feed.
    /// @return startedAt The timestamp when the round started.
    /// @return updatedAt The timestamp when the answer was updated.
    /// @return answeredInRound The round in which the answer was computed.
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

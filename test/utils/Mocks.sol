// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IRng} from "pt-v5-draw-manager/interfaces/IRng.sol";

/// @dev Minimal PrizePool stand-in: only the two reads RngDrand makes.
contract MockPrizePool {
    uint24 public drawIdToAward;
    uint48 public firstDrawOpensAt;
    uint48 public drawPeriodSeconds;

    constructor(uint48 firstDrawOpensAt_, uint48 drawPeriodSeconds_) {
        firstDrawOpensAt = firstDrawOpensAt_;
        drawPeriodSeconds = drawPeriodSeconds_;
        drawIdToAward = 1;
    }

    function setDrawIdToAward(uint24 drawId) external {
        drawIdToAward = drawId;
    }

    function getDrawIdToAward() external view returns (uint24) {
        return drawIdToAward;
    }

    /// @dev Same formula as PrizePool.drawClosesAt.
    function drawClosesAt(uint24 drawId) external view returns (uint48) {
        return firstDrawOpensAt + drawId * drawPeriodSeconds;
    }
}

/// @dev Minimal DrawManager stand-in that enforces the same-block rule and reads the random number.
contract MockDrawManager {
    IRng public rng;
    uint32 public startedRequestId;
    uint256 public awardedRandomNumber;
    address public lastRecipient;

    error RngRequestNotInSameBlock();
    error RngRequestNotComplete();

    constructor(IRng rng_) {
        rng = rng_;
    }

    function startDraw(address rewardRecipient, uint32 rngRequestId) external returns (uint24) {
        if (rng.requestedAtBlock(rngRequestId) != block.number) revert RngRequestNotInSameBlock();
        startedRequestId = rngRequestId;
        lastRecipient = rewardRecipient;
        return uint24(rngRequestId);
    }

    function finishDraw(address rewardRecipient) external returns (uint24) {
        if (!rng.isRequestComplete(startedRequestId)) revert RngRequestNotComplete();
        awardedRandomNumber = rng.randomNumber(startedRequestId);
        lastRecipient = rewardRecipient;
        return uint24(startedRequestId);
    }
}

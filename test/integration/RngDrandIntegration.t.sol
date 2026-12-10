// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {
    DrawManager,
    AlreadyStartedDraw,
    AuctionExpired,
    PrizePoolShutdown,
    RngRequestNotComplete
} from "pt-v5-draw-manager/DrawManager.sol";
import {PrizePool} from "pt-v5-prize-pool/PrizePool.sol";

import {RngDrand} from "../../src/RngDrand.sol";
import {IntegrationBase} from "./IntegrationBase.sol";

/// @dev Integration tests against the pinned, unmodified DrawManager and PrizePool.
contract RngDrandIntegrationTest is IntegrationBase {
    function setUp() public {
        _deploy(_testnetSettings());
        _contribute(100e18);
    }

    // ------------------------------------------------------------------------------------------------------
    // Full cycle
    // ------------------------------------------------------------------------------------------------------

    function test_fullCycle_startFulfillFinish() public {
        uint64 round = _roundForDraw(1);
        _warpToClose(1, ROUND_DELAY + 30);
        assertEq(rng.targetRound(1), round);

        vm.prank(botA);
        uint24 drawId = rng.startDraw(drawManager, botA);
        assertEq(drawId, 1);
        assertFalse(drawManager.canFinishDraw(), "beacon not posted yet");

        vm.warp(block.timestamp + 10 minutes);
        vm.roll(block.number + 50);
        rng.fulfill(round, _sigFor(round));
        assertTrue(drawManager.canFinishDraw());

        vm.prank(botB);
        assertEq(drawManager.finishDraw(botB), 1);
        assertEq(prizePool.getLastAwardedDrawId(), 1);
        assertEq(prizePool.getWinningRandomNumber(), uint256(sha256(_sigFor(round))));
    }

    function test_fullCycle_fulfillAndFinishDraw() public {
        uint64 round = _roundForDraw(1);
        _warpToClose(1, ROUND_DELAY + 30);
        rng.startDraw(drawManager, botA);
        vm.warp(block.timestamp + 10 minutes);
        vm.roll(block.number + 50);

        vm.prank(botB);
        assertEq(rng.fulfillAndFinishDraw(drawManager, round, _sigFor(round), botB), 1);
        assertEq(prizePool.getWinningRandomNumber(), uint256(sha256(_sigFor(round))));
    }

    /// @dev Several consecutive draws, each with its own real beacon.
    function test_fullCycle_consecutiveDraws() public {
        for (uint24 d = 1; d <= 6; d++) {
            _contribute(10e18);
            uint64 round = _roundForDraw(d);
            _warpToClose(d, ROUND_DELAY + 5 minutes);
            vm.roll(block.number + 1);
            assertTrue(drawManager.canStartDraw());
            assertEq(rng.startDraw(drawManager, botA), d);
            vm.roll(block.number + 1);
            assertEq(rng.fulfillAndFinishDraw(drawManager, round, _sigFor(round), botB), d);
            assertEq(prizePool.getWinningRandomNumber(), uint256(sha256(_sigFor(round))));
        }
        assertEq(prizePool.getLastAwardedDrawId(), 6);
    }

    // ------------------------------------------------------------------------------------------------------
    // Ordering
    // ------------------------------------------------------------------------------------------------------

    function test_beaconPostedBeforeStartDraw() public {
        uint64 round = _roundForDraw(1);
        _warpToClose(1, ROUND_DELAY + 1);
        rng.fulfill(round, _sigFor(round));

        vm.roll(block.number + 1);
        rng.startDraw(drawManager, botA);
        assertTrue(drawManager.canFinishDraw(), "complete as soon as it is requested");
        drawManager.finishDraw(botB);
        assertEq(prizePool.getWinningRandomNumber(), uint256(sha256(_sigFor(round))));
    }

    /// @dev Starting late, long after the round is public, binds the same round and gives the same outcome.
    function test_startDrawAfterRoundPublic_sameRound() public {
        uint64 round = _roundForDraw(1);
        // the start auction lasts 1 hour from close; start 50 minutes in
        _warpToClose(1, 50 minutes);
        vm.prank(bob);
        rng.startDraw(drawManager, bob);
        (uint64 requested,) = rng.requests(1);
        assertEq(requested, round);

        rng.fulfillAndFinishDraw(drawManager, round, _sigFor(round), bob);
        assertEq(prizePool.getWinningRandomNumber(), uint256(sha256(_sigFor(round))));
    }

    /// @dev Posting any other real round does not complete the draw.
    function test_otherRoundDoesNotComplete() public {
        _warpToClose(1, ROUND_DELAY + 1);
        rng.startDraw(drawManager, botA);
        uint64 other = _roundForDraw(2);
        rng.fulfill(other, _sigFor(other));
        assertFalse(drawManager.canFinishDraw());
        vm.expectRevert(RngRequestNotComplete.selector);
        drawManager.finishDraw(botB);
    }

    // ------------------------------------------------------------------------------------------------------
    // Missed draws and retries
    // ------------------------------------------------------------------------------------------------------

    /// @dev The beacon is never posted: the finish auction expires, the next draw is awarded, and draw 1's
    /// contributions roll into it.
    function test_beaconNeverPosted_rollsOver() public {
        _warpToClose(1, ROUND_DELAY + 1);
        rng.startDraw(drawManager, botA);
        assertEq(prizePool.reserve(), 0, "nothing awarded yet");

        // finish auction (1 hour from start) expires
        vm.warp(block.timestamp + 1 hours + 1);
        assertFalse(drawManager.canFinishDraw());
        uint64 round1 = _roundForDraw(1);
        rng.fulfill(round1, _sigFor(round1));
        vm.expectRevert(AuctionExpired.selector);
        drawManager.finishDraw(botB);

        // draw 2: no new contributions; only draw 1's money exists
        uint64 round2 = _roundForDraw(2);
        _warpToClose(2, ROUND_DELAY + 1);
        vm.roll(block.number + 1);
        assertEq(prizePool.getDrawIdToAward(), 2);
        assertEq(rng.startDraw(drawManager, botA), 2);
        rng.fulfillAndFinishDraw(drawManager, round2, _sigFor(round2), botB);

        assertEq(prizePool.getLastAwardedDrawId(), 2);
        assertEq(prizePool.getWinningRandomNumber(), uint256(sha256(_sigFor(round2))));
        // all money was contributed during draw 1 and none after, so a non-zero reserve after awarding draw 2
        // shows draw 1's contributions were included
        assertGt(prizePool.getTotalContributedBetween(1, 1), 0);
        assertGt(prizePool.reserve(), 0, "draw 1 contributions rolled into draw 2");
    }

    /// @dev DrawManager's retry path is unreachable: a second start for the same draw always reverts.
    function test_secondStartDrawSameDraw_reverts() public {
        _warpToClose(1, ROUND_DELAY + 1);
        rng.startDraw(drawManager, botA);
        assertFalse(drawManager.canStartDraw());

        vm.roll(block.number + 1);
        vm.expectRevert(AlreadyStartedDraw.selector);
        rng.startDraw(drawManager, botB);

        // also through a direct request + DrawManager call in one block
        vm.roll(block.number + 1);
        (uint32 id,) = rng.requestRandomNumber();
        vm.expectRevert(AlreadyStartedDraw.selector);
        drawManager.startDraw(botB, id);

        // even after the finish auction has expired
        vm.warp(block.timestamp + 2 hours);
        vm.roll(block.number + 1);
        assertFalse(drawManager.canStartDraw());
    }

    /// @dev Draws 1-3 are never started. When draw 4 closes, the request keys on draw 4 and binds its round.
    function test_skippedDraws_requestUsesLatestClosedDraw() public {
        uint64 round4 = _roundForDraw(4);
        _warpToClose(4, ROUND_DELAY + 1);
        assertEq(prizePool.getDrawIdToAward(), 4);
        assertEq(rng.startDraw(drawManager, botA), 4);
        (uint64 requested,) = rng.requests(4);
        assertEq(requested, round4);
        (uint64 none,) = rng.requests(1);
        assertEq(none, 0);

        rng.fulfillAndFinishDraw(drawManager, round4, _sigFor(round4), botB);
        assertEq(prizePool.getLastAwardedDrawId(), 4);
        assertGt(_totalLiquidity(), 0);
    }

    function test_drawNotClosed_reverts() public {
        _warpToClose(1, 0);
        vm.warp(block.timestamp - 1);
        vm.expectRevert(RngDrand.DrawNotClosed.selector);
        rng.startDraw(drawManager, botA);
    }
}

/// @dev No awards for drawTimeout draws shuts the pool down; deposits and withdrawShutdownBalance still work.
contract RngDrandShutdownTest is IntegrationBase {
    function test_timeout_shutsDown_fundsReturn() public {
        Settings memory s = _testnetSettings();
        s.drawTimeout = 3;
        _deploy(s);
        _contribute(100e18);

        // nobody ever finishes a draw
        _warpToClose(1, ROUND_DELAY + 1);
        rng.startDraw(drawManager, botA);
        vm.warp(prizePool.shutdownAt());
        assertTrue(prizePool.isShutdown());

        vm.roll(block.number + 1);
        vm.expectRevert(PrizePoolShutdown.selector);
        rng.startDraw(drawManager, botA);

        // deposits and withdrawals in the vault are unaffected
        vm.startPrank(vault);
        twab.mint(bob, 5e18);
        twab.burn(alice, 10e18);
        vm.stopPrank();
        assertEq(twab.balanceOf(vault, bob), 5e18);

        // alice claims her share of the remaining prize liquidity
        uint256 before = prizeToken.balanceOf(alice);
        vm.prank(alice);
        uint256 out = prizePool.withdrawShutdownBalance(vault, alice);
        assertGt(out, 0);
        assertEq(prizeToken.balanceOf(alice) - before, out);
    }
}

/// @dev PrizePool and DrawManager accept Ethereum's new settings (14 days, 13, 10), with RngDrand.
contract RngDrandEthereumSettingsTest is IntegrationBase {
    function test_ethereumSettings_deployAndAward() public {
        _deploy(_ethereumSettings());
        assertEq(prizePool.drawPeriodSeconds(), 14 days);
        assertEq(prizePool.grandPrizePeriodDraws(), 13);
        assertEq(prizePool.drawTimeout(), 10);
        assertEq(drawManager.auctionDuration(), 1 days);
        assertEq(address(drawManager.rng()), address(rng));
        assertEq(address(rng.prizePool()), address(prizePool));
        assertEq(rng.roundDelay(), 120);

        _contribute(100e18);
        // draw 1 is bound to FIRST_ROUND under the base timing
        _warpToClose(1, ROUND_DELAY + 1 hours);
        assertEq(rng.targetRound(1), FIRST_ROUND);
        rng.startDraw(drawManager, botA);
        vm.warp(block.timestamp + 6 hours);
        vm.roll(block.number + 1);
        rng.fulfillAndFinishDraw(drawManager, FIRST_ROUND, _sigFor(FIRST_ROUND), botB);
        assertEq(prizePool.getWinningRandomNumber(), uint256(sha256(_sigFor(FIRST_ROUND))));
    }
}

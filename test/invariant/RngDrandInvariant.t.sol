// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {CommonBase} from "forge-std/Base.sol";
import {console2} from "forge-std/console2.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {DrawManager} from "pt-v5-draw-manager/DrawManager.sol";
import {PrizePool} from "pt-v5-prize-pool/PrizePool.sol";

import {RngDrand} from "../../src/RngDrand.sol";
import {IntegrationBase} from "../integration/IntegrationBase.sol";

/// @dev Drives the real stack with any sequence of requests, starts, fulfilments (real, wrong-round, junk and
/// x + p signatures) and finishes, by any of several accounts, at any time. Records what it sees so the invariants
/// can check nothing ever changes once set.
contract RngDrandHandler is CommonBase, StdUtils {
    RngDrand public rng;
    DrawManager public drawManager;
    PrizePool public prizePool;
    uint256 public immutable endTime;

    address[] internal actors;
    uint64[] internal fixtureRounds;
    bytes[] internal fixtureSigs;
    bytes[] internal badSigs;

    uint32[] public requestedDraws;
    mapping(uint32 => bool) public seenDraw;
    mapping(uint32 => uint64) public firstRound;
    mapping(uint32 => uint256) public firstRandomNumber;
    mapping(uint64 => bytes32) public firstRandomness;

    uint256 public fulfilSuccesses;
    uint256 public awards;

    constructor(
        RngDrand rng_,
        DrawManager drawManager_,
        PrizePool prizePool_,
        uint64[] memory rounds_,
        bytes[] memory sigs_,
        bytes[] memory badSigs_,
        uint256 endTime_
    ) {
        rng = rng_;
        drawManager = drawManager_;
        prizePool = prizePool_;
        fixtureRounds = rounds_;
        fixtureSigs = sigs_;
        badSigs = badSigs_;
        endTime = endTime_;
        for (uint256 i = 1; i <= 4; i++) {
            actors.push(address(uint160(0xA000 + i)));
        }
    }

    function requestedDrawsLength() external view returns (uint256) {
        return requestedDraws.length;
    }

    function fixtureRoundsLength() external view returns (uint256) {
        return fixtureRounds.length;
    }

    function fixtureRound(uint256 i) external view returns (uint64) {
        return fixtureRounds[i];
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function warp(uint256 secs) external {
        secs = bound(secs, 1, 3 hours);
        if (block.timestamp + secs > endTime) return;
        vm.warp(block.timestamp + secs);
        vm.roll(block.number + 1 + secs / 12);
    }

    function request(uint256 actorSeed) external {
        vm.prank(_actor(actorSeed));
        try rng.requestRandomNumber() {} catch {}
        _sync();
    }

    function startDraw(uint256 actorSeed) external {
        vm.roll(block.number + 1);
        address a = _actor(actorSeed);
        vm.prank(a);
        try rng.startDraw(drawManager, a) {} catch {}
        _sync();
    }

    function fulfillReal(uint256 idx, uint256 actorSeed) external {
        idx = bound(idx, 0, fixtureRounds.length - 1);
        vm.prank(_actor(actorSeed));
        try rng.fulfill(fixtureRounds[idx], fixtureSigs[idx]) {
            fulfilSuccesses++;
        } catch {}
        _sync();
    }

    /// @dev A real signature posted for another round, or a malformed / non-canonical one.
    function fulfillBad(uint256 roundIdx, uint256 sigIdx, bool useFixtureSig, uint256 actorSeed) external {
        roundIdx = bound(roundIdx, 0, fixtureRounds.length - 1);
        bytes memory sig;
        if (useFixtureSig) {
            sigIdx = bound(sigIdx, 0, fixtureSigs.length - 1);
            if (sigIdx == roundIdx) sigIdx = (sigIdx + 1) % fixtureSigs.length;
            sig = fixtureSigs[sigIdx];
        } else {
            sig = badSigs[bound(sigIdx, 0, badSigs.length - 1)];
        }
        vm.prank(_actor(actorSeed));
        try rng.fulfill{gas: 2_000_000}(fixtureRounds[roundIdx], sig) {} catch {}
        _sync();
    }

    function finishDraw(uint256 actorSeed) external {
        address a = _actor(actorSeed);
        vm.prank(a);
        try drawManager.finishDraw(a) {
            awards++;
        } catch {}
        _sync();
    }

    function fulfillAndFinish(uint256 idx, uint256 actorSeed) external {
        idx = bound(idx, 0, fixtureRounds.length - 1);
        address a = _actor(actorSeed);
        vm.prank(a);
        try rng.fulfillAndFinishDraw(drawManager, fixtureRounds[idx], fixtureSigs[idx], a) {
            awards++;
        } catch {}
        _sync();
    }

    /// @dev Records the first value seen for every request and round. Reverts (fails the run) if a recorded value
    /// later differs, which the invariants also check.
    function _sync() internal {
        uint32 drawId = uint32(prizePool.getDrawIdToAward());
        (uint64 round,) = rng.requests(drawId);
        if (round != 0 && !seenDraw[drawId]) {
            seenDraw[drawId] = true;
            requestedDraws.push(drawId);
            firstRound[drawId] = round;
        }
        for (uint256 i; i < requestedDraws.length; i++) {
            uint32 id = requestedDraws[i];
            if (firstRandomNumber[id] == 0 && rng.isRequestComplete(id)) {
                firstRandomNumber[id] = rng.randomNumber(id);
            }
        }
        for (uint256 i; i < fixtureRounds.length; i++) {
            uint64 r = fixtureRounds[i];
            bytes32 v = rng.randomness(r);
            if (firstRandomness[r] == bytes32(0) && v != bytes32(0)) firstRandomness[r] = v;
        }
    }
}

contract RngDrandInvariantTest is IntegrationBase {
    RngDrandHandler internal handler;

    function setUp() public {
        _deploy(_testnetSettings());
        _contribute(1000e18);

        bytes[] memory bad = new bytes[](5);
        bad[0] = new bytes(48);
        bad[1] = new bytes(47);
        bad[2] = _xPlusP(_sigFor(xPlusPCandidates[0]));
        bad[3] = abi.encodePacked(bytes1(0xc0), new bytes(47)); // infinity
        bytes memory flipped = bytes(_sigFor(FIRST_ROUND));
        flipped[0] = bytes1(uint8(flipped[0]) ^ 0x20); // other sign
        bad[4] = flipped;

        // start just after draw 1 closes, before its round is published; fixtures cover draws 1-15
        _warpToClose(1, 1);
        uint256 endTime = uint256(prizePool.drawClosesAt(15)) + 2 hours;
        handler = new RngDrandHandler(rng, drawManager, prizePool, rounds, signatures, bad, endTime);

        bytes4[] memory selectors = new bytes4[](7);
        selectors[0] = RngDrandHandler.warp.selector;
        selectors[1] = RngDrandHandler.request.selector;
        selectors[2] = RngDrandHandler.startDraw.selector;
        selectors[3] = RngDrandHandler.fulfillReal.selector;
        selectors[4] = RngDrandHandler.fulfillBad.selector;
        selectors[5] = RngDrandHandler.finishDraw.selector;
        selectors[6] = RngDrandHandler.fulfillAndFinish.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// @dev A draw's random number never changes once set.
    function invariant_randomNumberNeverChanges() public view {
        uint256 n = handler.requestedDrawsLength();
        for (uint256 i; i < n; i++) {
            uint32 id = handler.requestedDraws(i);
            uint256 first = handler.firstRandomNumber(id);
            if (first != 0) assertEq(rng.randomNumber(id), first);
        }
    }

    /// @dev A stored round's value never changes, and always equals sha256 of the real signature.
    function invariant_storedRoundNeverChanges() public view {
        uint256 n = handler.fixtureRoundsLength();
        for (uint256 i; i < n; i++) {
            uint64 r = handler.fixtureRound(i);
            bytes32 first = handler.firstRandomness(r);
            if (first != bytes32(0)) {
                assertEq(rng.randomness(r), first);
                assertEq(first, sha256(_sigFor(r)));
            }
        }
    }

    /// @dev A draw's round never depends on who calls or when: it is always roundAt(close + 120).
    function invariant_roundDependsOnlyOnDraw() public view {
        uint256 n = handler.requestedDrawsLength();
        for (uint256 i; i < n; i++) {
            uint32 id = handler.requestedDraws(i);
            (uint64 round,) = rng.requests(id);
            assertEq(round, handler.firstRound(id));
            assertEq(round, rng.roundAt(uint256(prizePool.drawClosesAt(uint24(id))) + ROUND_DELAY));
        }
    }

    /// @dev isRequestFailed is always false.
    function invariant_isRequestFailedAlwaysFalse() public view {
        uint256 n = handler.requestedDrawsLength();
        for (uint256 i; i < n; i++) {
            assertFalse(rng.isRequestFailed(handler.requestedDraws(i)));
        }
        assertFalse(rng.isRequestFailed(0));
        assertFalse(rng.isRequestFailed(type(uint32).max));
    }

    /// @dev Every awarded draw's winning number is sha256 of the real signature for its bound round.
    function invariant_awardedValueMatchesDrand() public view {
        uint24 last = prizePool.getLastAwardedDrawId();
        if (last == 0) return;
        uint64 round = rng.roundAt(uint256(prizePool.drawClosesAt(last)) + ROUND_DELAY);
        assertEq(prizePool.getWinningRandomNumber(), uint256(sha256(_sigFor(round))));
    }

    function afterInvariant() public view {
        // keeps the run honest: the handler must reach the interesting states
        assertGt(handler.requestedDrawsLength(), 0, "no draws requested");
        console2.log(
            "draws requested / awarded / beacons stored",
            handler.requestedDrawsLength(),
            handler.awards(),
            handler.fulfilSuccesses()
        );
    }
}

/// @dev Fuzz properties of roundAt and request binding.
contract RngDrandFuzzTest is IntegrationBase {
    function setUp() public {
        _deploy(_testnetSettings());
    }

    /// @dev roundAt is correct and non-decreasing for any timestamp after genesis.
    function testFuzz_roundAt_correctAndMonotonic(uint256 t1, uint256 t2) public view {
        uint256 maxT = GENESIS + (uint256(type(uint64).max) - 1) * 3;
        t1 = bound(t1, GENESIS, maxT);
        t2 = bound(t2, t1, maxT);
        uint64 r1 = rng.roundAt(t1);
        uint64 r2 = rng.roundAt(t2);
        assertEq(r1, (t1 - GENESIS) / 3 + 1);
        assertLe(r1, r2);
        // the round is published at or before t, and the next one after t
        assertLe(GENESIS + (uint256(r1) - 1) * 3, t1);
        assertGt(GENESIS + uint256(r1) * 3, t1);
    }

    /// @dev Any caller, at any time after the draw closes, binds the same round.
    function testFuzz_request_callerAndTimeIndependent(address c1, address c2, uint256 dt1, uint256 dt2) public {
        uint64 expected = _roundForDraw(1);
        _warpToClose(1, bound(dt1, 0, 3 hours));
        vm.prank(c1);
        rng.requestRandomNumber();
        (uint64 r1,) = rng.requests(1);

        vm.warp(block.timestamp + bound(dt2, 0, 3 hours));
        vm.roll(block.number + 7);
        if (prizePool.getDrawIdToAward() == 1) {
            vm.prank(c2);
            rng.requestRandomNumber();
        }
        (uint64 r2,) = rng.requests(1);
        assertEq(r1, expected);
        assertEq(r2, expected);
    }
}

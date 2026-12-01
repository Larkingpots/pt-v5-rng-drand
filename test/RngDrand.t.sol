// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {PrizePool} from "pt-v5-prize-pool/PrizePool.sol";
import {DrawManager} from "pt-v5-draw-manager/DrawManager.sol";
import {IRng} from "pt-v5-draw-manager/interfaces/IRng.sol";

import {RngDrand} from "../src/RngDrand.sol";
import {Fixtures} from "./utils/Fixtures.sol";
import {MockPrizePool, MockDrawManager} from "./utils/Mocks.sol";

/// @dev Cheatcode missing from the pinned forge-std's Vm interface but supported by forge.
interface VmEvmVersion {
    function setEvmVersion(string calldata evm) external;
}

contract RngDrandTest is Fixtures {
    uint48 internal constant ROUND_DELAY = 120;
    uint256 internal constant GENESIS = 1692803367;
    uint48 internal constant DRAW_PERIOD = 1 days;
    /// @dev A failing EIP-2537 call burns all gas forwarded to it, so each expected failure gets its own budget.
    uint256 internal constant FAIL_GAS = 2_000_000;

    event RandomNumberRequested(uint32 indexed drawId, uint64 round, address indexed sender);
    event RoundFulfilled(uint64 indexed round, bytes32 randomness, address indexed sender);

    RngDrand internal rng;
    MockPrizePool internal pool;
    MockDrawManager internal drawManager;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public {
        _loadFixtures();
        vm.warp(1_800_000_000);
        // first draw opens 10 draws ago, so draw 1 has closed
        pool = new MockPrizePool(uint48(block.timestamp - 10 * DRAW_PERIOD), DRAW_PERIOD);
        rng = new RngDrand(PrizePool(address(pool)), ROUND_DELAY, checkRound, checkSig);
        drawManager = new MockDrawManager(IRng(address(rng)));
    }

    // ------------------------------------------------------------------------------------------------------
    // Constructor
    // ------------------------------------------------------------------------------------------------------

    function test_constructor_validCheck() public view {
        assertEq(address(rng.prizePool()), address(pool));
        assertEq(rng.roundDelay(), ROUND_DELAY);
    }

    function test_constructor_wrongRound_reverts() public {
        vm.expectRevert(RngDrand.BeaconCheckFailed.selector);
        new RngDrand(PrizePool(address(pool)), ROUND_DELAY, checkRound + 1, checkSig);
    }

    function test_constructor_tamperedSig_reverts() public {
        bytes memory sig = bytes(checkSig);
        sig[20] = bytes1(uint8(sig[20]) ^ 0x01);
        vm.expectRevert(RngDrand.BeaconCheckFailed.selector);
        new RngDrand(PrizePool(address(pool)), ROUND_DELAY, checkRound, sig);
    }

    function test_constructor_wrongLength_reverts() public {
        vm.expectRevert(RngDrand.BeaconCheckFailed.selector);
        new RngDrand(PrizePool(address(pool)), ROUND_DELAY, checkRound, new bytes(47));
    }

    /// @dev On Cancun the EIP-2537 precompiles don't exist. Any revert is acceptable (spec: constructor section).
    function test_constructor_noPrecompiles_reverts() public {
        VmEvmVersion(address(vm)).setEvmVersion("cancun");
        bool ok;
        try new RngDrand(PrizePool(address(pool)), ROUND_DELAY, checkRound, checkSig) {
            ok = true;
        } catch {}
        assertFalse(ok, "deploy must revert without EIP-2537");
    }

    // ------------------------------------------------------------------------------------------------------
    // fulfill
    // ------------------------------------------------------------------------------------------------------

    function test_fulfill_realRounds() public {
        for (uint256 i; i < rounds.length; i++) {
            if (rounds[i] == checkRound) continue; // constructor does not store the check round
            assertEq(rng.randomness(rounds[i]), bytes32(0));
            vm.expectEmit(address(rng));
            emit RoundFulfilled(rounds[i], randomnessValues[i], alice);
            vm.prank(alice);
            rng.fulfill(rounds[i], signatures[i]);
            assertEq(rng.randomness(rounds[i]), randomnessValues[i], "matches drand randomness");
            assertEq(rng.randomness(rounds[i]), sha256(signatures[i]));
        }
    }

    function test_fulfill_checkRoundNotStoredByConstructor() public view {
        assertEq(rng.randomness(checkRound), bytes32(0));
    }

    function test_fulfill_wrongRound_reverts() public {
        vm.expectRevert(RngDrand.InvalidSignature.selector);
        rng.fulfill(rounds[1], signatures[0]);
        vm.expectRevert(RngDrand.InvalidSignature.selector);
        rng.fulfill(checkRound + 1, checkSig);
    }

    /// @dev Flipping a bit in x gives either an x with no curve point (garbage y, rejected by the precompile) or a
    /// different point (pairing fails). Both must end in InvalidSignature.
    function test_fulfill_tamperedSig_reverts() public {
        for (uint256 pos = 1; pos < 48; pos += 7) {
            bytes memory sig = bytes(signatures[3]);
            sig[pos] = bytes1(uint8(sig[pos]) ^ 0x01);
            vm.expectRevert(RngDrand.InvalidSignature.selector);
            rng.fulfill{gas: FAIL_GAS}(rounds[3], sig);
        }
    }

    /// @dev Flipping the sign flag gives -signature, a valid curve point that fails the pairing.
    function test_fulfill_flippedSignFlag_reverts() public {
        bytes memory sig = bytes(signatures[2]);
        sig[0] = bytes1(uint8(sig[0]) ^ 0x20);
        vm.expectRevert(RngDrand.InvalidSignature.selector);
        rng.fulfill(rounds[2], sig);
    }

    /// @dev Spec rule 3: the x + p encoding of a valid signature must revert with InvalidSignature specifically.
    /// BLS2 masks x to 381 bits without reducing it; modexp reduces it when computing y, but the raw x reaches the
    /// pairing precompile, which rejects field elements >= p, so callSuccess is false.
    function test_fulfill_nonCanonicalXPlusP_reverts() public {
        assertGt(xPlusPCandidates.length, 0);
        for (uint256 i; i < xPlusPCandidates.length; i++) {
            uint64 round = xPlusPCandidates[i];
            bytes memory canonical = _sigFor(round);
            bytes memory nonCanonical = _xPlusP(canonical);
            assertTrue(keccak256(nonCanonical) != keccak256(canonical));
            vm.expectRevert(RngDrand.InvalidSignature.selector);
            rng.fulfill{gas: FAIL_GAS}(round, nonCanonical);
            // the canonical one still verifies
            if (round != checkRound) {
                rng.fulfill(round, canonical);
                assertEq(rng.randomness(round), sha256(canonical));
            }
        }
    }

    function test_fulfill_wrongLengths_revert() public {
        uint256[3] memory lens = [uint256(47), 49, 96];
        for (uint256 i; i < lens.length; i++) {
            bytes memory sig = new bytes(lens[i]);
            for (uint256 j; j < sig.length && j < 48; j++) {
                sig[j] = signatures[0][j];
            }
            vm.expectRevert(RngDrand.InvalidSignatureLength.selector);
            rng.fulfill(rounds[0], sig);
        }
        vm.expectRevert(RngDrand.InvalidSignatureLength.selector);
        rng.fulfill(rounds[0], "");
    }

    function test_fulfill_uncompressedFlag_reverts() public {
        bytes memory sig = bytes(signatures[0]);
        sig[0] = bytes1(uint8(sig[0]) & 0x7f);
        vm.expectRevert(bytes("Invalid G1 point: not compressed"));
        rng.fulfill(rounds[0], sig);
    }

    function test_fulfill_infinityFlag_reverts() public {
        bytes memory sig = bytes(signatures[0]);
        sig[0] = bytes1(uint8(sig[0]) | 0x40);
        vm.expectRevert(bytes("unsupported: point at infinity"));
        rng.fulfill(rounds[0], sig);

        // canonical infinity encoding: 0xc0 followed by zeros
        bytes memory inf = new bytes(48);
        inf[0] = 0xc0;
        vm.expectRevert(bytes("unsupported: point at infinity"));
        rng.fulfill(rounds[0], inf);
    }

    function test_fulfill_storedRound_noopWithValidSig() public {
        rng.fulfill(rounds[0], signatures[0]);
        vm.recordLogs();
        vm.prank(bob);
        rng.fulfill(rounds[0], signatures[0]);
        assertEq(vm.getRecordedLogs().length, 0, "no event");
        assertEq(rng.randomness(rounds[0]), randomnessValues[0]);
    }

    function test_fulfill_storedRound_noopWithJunkSig() public {
        rng.fulfill(rounds[0], signatures[0]);
        bytes[3] memory junk = [bytes(""), new bytes(48), signatures[1]];
        for (uint256 i; i < junk.length; i++) {
            vm.recordLogs();
            vm.prank(bob);
            rng.fulfill(rounds[0], junk[i]);
            assertEq(vm.getRecordedLogs().length, 0, "no event");
            assertEq(rng.randomness(rounds[0]), randomnessValues[0], "value unchanged");
        }
    }

    // ------------------------------------------------------------------------------------------------------
    // requestRandomNumber
    // ------------------------------------------------------------------------------------------------------

    function test_request_beforeClose_reverts() public {
        pool.setDrawIdToAward(11); // closes at firstDrawOpensAt + 11 days, one day in the future
        vm.expectRevert(RngDrand.DrawNotClosed.selector);
        rng.requestRandomNumber();
    }

    function test_request_atExactClose_succeeds() public {
        pool.setDrawIdToAward(10); // closes exactly now
        (uint32 id,) = rng.requestRandomNumber();
        assertEq(id, 10);
    }

    function test_request_storesRoundAndBlock() public {
        pool.setDrawIdToAward(3);
        uint48 closesAt = pool.drawClosesAt(3);
        uint64 expected = uint64((uint256(closesAt) + ROUND_DELAY - GENESIS) / 3 + 1);

        vm.expectEmit(address(rng));
        emit RandomNumberRequested(3, expected, alice);
        vm.prank(alice);
        (uint32 id, uint256 lockBlock) = rng.requestRandomNumber();

        assertEq(id, 3);
        assertEq(lockBlock, block.number);
        (uint64 round, uint64 atBlock) = rng.requests(3);
        assertEq(round, expected);
        assertEq(atBlock, block.number);
        assertEq(rng.targetRound(3), expected);
        assertEq(rng.requestedAtBlock(3), block.number);
    }

    function test_request_repeated_keepsRoundUpdatesBlock() public {
        pool.setDrawIdToAward(4);
        rng.requestRandomNumber();
        (uint64 round1,) = rng.requests(4);

        vm.roll(block.number + 50);
        vm.warp(block.timestamp + 3 hours);
        vm.prank(bob);
        rng.requestRandomNumber();
        (uint64 round2, uint64 atBlock2) = rng.requests(4);

        assertEq(round2, round1);
        assertEq(atBlock2, block.number);
    }

    /// @dev Target round equals roundAt(close + 120) for any close time, including exact round boundaries.
    function testFuzz_request_targetRound(uint48 firstOpensAt, uint24 drawId, uint8 boundaryShift) public {
        uint48 period = 1 hours;
        firstOpensAt = uint48(bound(firstOpensAt, GENESIS, 4_000_000_000));
        drawId = uint24(bound(drawId, 1, 100_000));
        // optionally snap close+120 to an exact round boundary or one second either side
        uint256 closesAt = uint256(firstOpensAt) + uint256(drawId) * period;
        if (boundaryShift % 4 != 0) {
            uint256 t = closesAt + ROUND_DELAY;
            uint256 boundary = t - ((t - GENESIS) % 3) + 3 * (boundaryShift % 2);
            uint256 adj = boundary + (boundaryShift % 3) - 1;
            if (adj >= GENESIS + ROUND_DELAY + uint256(drawId) * period) {
                firstOpensAt = uint48(adj - ROUND_DELAY - uint256(drawId) * period);
                closesAt = uint256(firstOpensAt) + uint256(drawId) * period;
            }
        }
        MockPrizePool p = new MockPrizePool(firstOpensAt, period);
        RngDrand r = new RngDrand(PrizePool(address(p)), ROUND_DELAY, checkRound, checkSig);
        p.setDrawIdToAward(drawId);
        vm.warp(closesAt);
        (uint32 id,) = r.requestRandomNumber();
        (uint64 round,) = r.requests(id);
        assertEq(round, uint64((closesAt + ROUND_DELAY - GENESIS) / 3 + 1));
        // the round is published at or before close + delay, and the next round after it
        assertLe(GENESIS + (uint256(round) - 1) * 3, closesAt + ROUND_DELAY);
        assertGt(GENESIS + uint256(round) * 3, closesAt + ROUND_DELAY);
    }

    // ------------------------------------------------------------------------------------------------------
    // IRng
    // ------------------------------------------------------------------------------------------------------

    /// @dev Deploys a pool whose draw 1 is bound to fixture round `round`, and warps to just after the round.
    function _setupForRound(uint64 round) internal returns (MockPrizePool p, RngDrand r, MockDrawManager dm) {
        uint256 publishedAt = GENESIS + (uint256(round) - 1) * 3;
        uint256 closesAt = publishedAt - ROUND_DELAY;
        p = new MockPrizePool(uint48(closesAt - DRAW_PERIOD), DRAW_PERIOD);
        r = new RngDrand(PrizePool(address(p)), ROUND_DELAY, checkRound, checkSig);
        dm = new MockDrawManager(IRng(address(r)));
        vm.warp(publishedAt + 1);
        assertEq(r.targetRound(1), round);
    }

    function test_isRequestFailed_alwaysFalse() public {
        (, RngDrand r,) = _setupForRound(rounds[4]);
        assertFalse(r.isRequestFailed(0));
        assertFalse(r.isRequestFailed(1));
        assertFalse(r.isRequestFailed(type(uint32).max));
        r.requestRandomNumber();
        assertFalse(r.isRequestFailed(1));
        r.fulfill(rounds[4], signatures[4]);
        assertFalse(r.isRequestFailed(1));
    }

    function test_randomNumber_lifecycle() public {
        (, RngDrand r,) = _setupForRound(rounds[4]);
        r.requestRandomNumber();
        assertFalse(r.isRequestComplete(1));
        vm.expectRevert(RngDrand.RequestNotComplete.selector);
        r.randomNumber(1);

        r.fulfill(rounds[4], signatures[4]);
        assertTrue(r.isRequestComplete(1));
        assertEq(r.randomNumber(1), uint256(randomnessValues[4]));
    }

    function test_beaconBeforeRequest_completesOnRequest() public {
        (, RngDrand r,) = _setupForRound(rounds[5]);
        r.fulfill(rounds[5], signatures[5]);
        assertFalse(r.isRequestComplete(1), "not requested yet");
        r.requestRandomNumber();
        assertTrue(r.isRequestComplete(1));
        assertEq(r.randomNumber(1), uint256(randomnessValues[5]));
    }

    function test_startDraw_wrapper_sameBlock() public {
        (, RngDrand r, MockDrawManager dm) = _setupForRound(rounds[6]);
        uint24 drawId = r.startDraw(DrawManager(address(dm)), alice);
        assertEq(drawId, 1);
        assertEq(dm.startedRequestId(), 1);
        assertEq(dm.lastRecipient(), alice);
        assertEq(r.requestedAtBlock(1), block.number);
    }

    function test_fulfillAndFinishDraw_wrapper() public {
        (, RngDrand r, MockDrawManager dm) = _setupForRound(rounds[6]);
        r.startDraw(DrawManager(address(dm)), alice);
        vm.roll(block.number + 1);
        uint24 drawId = r.fulfillAndFinishDraw(DrawManager(address(dm)), rounds[6], signatures[6], bob);
        assertEq(drawId, 1);
        assertEq(dm.awardedRandomNumber(), uint256(randomnessValues[6]));
        assertEq(dm.lastRecipient(), bob);
    }

    function test_fulfillAndFinishDraw_roundAlreadyPosted() public {
        (, RngDrand r, MockDrawManager dm) = _setupForRound(rounds[6]);
        r.startDraw(DrawManager(address(dm)), alice);
        r.fulfill(rounds[6], signatures[6]);
        // a racing bot's junk signature is ignored; the stored value is used
        r.fulfillAndFinishDraw(DrawManager(address(dm)), rounds[6], new bytes(48), bob);
        assertEq(dm.awardedRandomNumber(), uint256(randomnessValues[6]));
    }

    function test_unknownRequest_reverts() public {
        vm.expectRevert(RngDrand.UnknownRequest.selector);
        rng.requestedAtBlock(1);
        assertFalse(rng.isRequestComplete(1));
        vm.expectRevert(RngDrand.RequestNotComplete.selector);
        rng.randomNumber(1);
    }

    // ------------------------------------------------------------------------------------------------------
    // roundAt
    // ------------------------------------------------------------------------------------------------------

    function test_roundAt_boundaries() public view {
        assertEq(rng.roundAt(GENESIS), 1);
        assertEq(rng.roundAt(GENESIS + 2), 1);
        assertEq(rng.roundAt(GENESIS + 3), 2);
        assertEq(rng.roundAt(GENESIS + 3 * 27_999_999), 28_000_000);
    }

    function test_roundAt_belowGenesis_reverts() public {
        vm.expectRevert();
        rng.roundAt(GENESIS - 1);
        vm.expectRevert();
        rng.roundAt(0);
    }

    function test_roundAt_overflow_reverts() public {
        vm.expectRevert();
        rng.roundAt(type(uint256).max);
    }
}

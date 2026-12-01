// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IRng} from "pt-v5-draw-manager/interfaces/IRng.sol";
import {DrawManager} from "pt-v5-draw-manager/DrawManager.sol";
import {PrizePool} from "pt-v5-prize-pool/PrizePool.sol";
import {SafeCast} from "openzeppelin/utils/math/SafeCast.sol";
import {BLS2} from "bls-solidity/libraries/BLS2.sol";

/// @title RngDrand
/// @notice PoolTogether V5 randomness source backed by drand quicknet beacons, verified on-chain.
/// @dev Each draw's random value is `sha256` of the quicknet signature for the round published `roundDelay`
/// seconds after the draw closes. The round depends only on the draw's close time, read from the PrizePool.
/// The contract has no owner, no admin functions and no upgrade path.
contract RngDrand is IRng {
    /// @notice A request for a draw's randomness. Packed into one storage slot.
    /// @param round The quicknet round whose signature decides the draw
    /// @param requestedAtBlock The block of the most recent request for the draw
    struct Request {
        uint64 round;
        uint64 requestedAtBlock;
    }

    /// @notice quicknet genesis time: the publish time of round 1
    uint256 public constant GENESIS_TIME = 1692803367;

    /// @notice quicknet round period in seconds
    uint256 public constant PERIOD = 3;

    /// @notice quicknet hash-to-curve domain separation tag
    string public constant DST = "BLS_SIG_BLS12381G1_XMD:SHA-256_SSWU_RO_NUL_";

    /// @notice The prize pool whose draws this contract serves
    PrizePool public immutable prizePool;

    /// @notice Seconds after a draw closes at which its quicknet round is published
    uint48 public immutable roundDelay;

    /// @notice Requests keyed by draw ID. The request ID is the draw ID.
    mapping(uint32 drawId => Request) public requests;

    /// @notice `sha256(signature)` for each verified round; zero until posted
    mapping(uint64 round => bytes32) public randomness;

    /// @notice Emitted when a draw's randomness is requested
    /// @param drawId The draw ID, which is also the request ID
    /// @param round The quicknet round bound to the draw
    /// @param sender The caller
    event RandomNumberRequested(uint32 indexed drawId, uint64 round, address indexed sender);

    /// @notice Emitted when a verified beacon is stored. Fires only for a verified signature.
    /// @param round The quicknet round
    /// @param randomness `sha256` of the round's signature
    /// @param sender The caller
    event RoundFulfilled(uint64 indexed round, bytes32 randomness, address indexed sender);

    /// @notice The draw to award has not closed yet
    error DrawNotClosed();

    /// @notice No request exists for the given request ID
    error UnknownRequest();

    /// @notice The request's round has not been fulfilled yet
    error RequestNotComplete();

    /// @notice The signature is not exactly 48 bytes
    error InvalidSignatureLength();

    /// @notice The signature does not verify for the round, or a precompile call failed
    error InvalidSignature();

    /// @notice The deploy-time check of a known quicknet round failed
    error BeaconCheckFailed();

    /// @notice Deploys the RNG for one prize pool and checks a known quicknet beacon.
    /// @dev Reverts with `BeaconCheckFailed` if `checkSig_` does not verify for `checkRound_`. On a chain without
    /// EIP-2537 the deploy reverts, either with `BeaconCheckFailed` or with a `BLS2` error.
    /// @param prizePool_ The pool whose draws this serves
    /// @param roundDelay_ Seconds after draw close (120 on every chain)
    /// @param checkRound_ A known past quicknet round
    /// @param checkSig_ Its 48-byte compressed signature
    constructor(PrizePool prizePool_, uint48 roundDelay_, uint64 checkRound_, bytes memory checkSig_) {
        if (checkSig_.length != 48 || !_verify(checkRound_, checkSig_)) revert BeaconCheckFailed();
        prizePool = prizePool_;
        roundDelay = roundDelay_;
    }

    // ----------------------------------------------------------------------------------------------------------
    // Requests
    // ----------------------------------------------------------------------------------------------------------

    /// @notice Requests randomness for the prize pool's draw to award. Callable by anyone.
    /// @dev The round is `roundAt(drawClosesAt(drawId) + roundDelay)`; no caller input reaches it. A repeated request
    /// for the same draw only updates `requestedAtBlock`, since the round is the same.
    /// @return requestId The draw ID, used as the request ID
    /// @return lockBlock The current block number
    function requestRandomNumber() public returns (uint32 requestId, uint256 lockBlock) {
        uint24 drawId = prizePool.getDrawIdToAward();
        uint48 closesAt = prizePool.drawClosesAt(drawId);
        if (closesAt > block.timestamp) revert DrawNotClosed();

        uint64 round = roundAt(uint256(closesAt) + roundDelay);
        // casting to 'uint64' is safe because block numbers stay far below 2^64
        // forge-lint: disable-next-line(unsafe-typecast)
        requests[drawId] = Request({round: round, requestedAtBlock: uint64(block.number)});

        emit RandomNumberRequested(drawId, round, msg.sender);
        return (drawId, block.number);
    }

    /// @notice Requests randomness and starts the draw on `drawManager` in one transaction, which satisfies
    /// DrawManager's same-block rule. Callable by anyone.
    /// @param drawManager The DrawManager whose `rng` is this contract
    /// @param rewardRecipient Recipient of the start-draw auction reward
    /// @return drawId The draw ID returned by DrawManager
    function startDraw(DrawManager drawManager, address rewardRecipient) external returns (uint24 drawId) {
        (uint32 requestId,) = requestRandomNumber();
        return drawManager.startDraw(rewardRecipient, requestId);
    }

    // ----------------------------------------------------------------------------------------------------------
    // Fulfilment
    // ----------------------------------------------------------------------------------------------------------

    /// @notice Posts a quicknet beacon. Callable by anyone.
    /// @dev If the round is already stored, returns immediately: no verification, no event, no state change.
    /// Otherwise the signature must be exactly 48 bytes and verify against the quicknet public key, or the call
    /// reverts. `BLS2` reverts with its own errors for a missing compressed flag or a set infinity flag.
    /// @param round The quicknet round
    /// @param signature The round's 48-byte compressed G1 signature
    function fulfill(uint64 round, bytes calldata signature) public {
        if (randomness[round] != bytes32(0)) return;
        if (signature.length != 48) revert InvalidSignatureLength();
        if (!_verify(round, signature)) revert InvalidSignature();

        bytes32 value = sha256(signature);
        randomness[round] = value;
        emit RoundFulfilled(round, value, msg.sender);
    }

    /// @notice Posts a quicknet beacon, then finishes the draw on `drawManager`, in one transaction.
    /// Callable by anyone.
    /// @param drawManager The DrawManager whose `rng` is this contract
    /// @param round The quicknet round
    /// @param signature The round's 48-byte compressed G1 signature
    /// @param rewardRecipient Recipient of the finish-draw auction reward
    /// @return drawId The draw ID returned by DrawManager
    function fulfillAndFinishDraw(
        DrawManager drawManager,
        uint64 round,
        bytes calldata signature,
        address rewardRecipient
    ) external returns (uint24 drawId) {
        fulfill(round, signature);
        return drawManager.finishDraw(rewardRecipient);
    }

    // ----------------------------------------------------------------------------------------------------------
    // IRng
    // ----------------------------------------------------------------------------------------------------------

    /// @notice The block of the most recent request for a draw.
    /// @dev Reverts with `UnknownRequest` if the draw was never requested.
    /// @param requestId The draw ID
    /// @return The block number
    function requestedAtBlock(uint32 requestId) external view returns (uint256) {
        Request memory request = requests[requestId];
        if (request.round == 0) revert UnknownRequest();
        return request.requestedAtBlock;
    }

    /// @notice Whether the request's round has a verified beacon.
    /// @param requestId The draw ID
    /// @return True once the round's randomness is stored
    function isRequestComplete(uint32 requestId) external view returns (bool) {
        return randomness[requests[requestId].round] != bytes32(0);
    }

    /// @notice Always false, which keeps DrawManager's retry path unreachable.
    /// @return False
    function isRequestFailed(uint32) external pure returns (bool) {
        return false;
    }

    /// @notice The random number for a request.
    /// @dev Reverts with `RequestNotComplete` until the round is fulfilled.
    /// @param requestId The draw ID
    /// @return `uint256(sha256(signature))` for the request's round
    function randomNumber(uint32 requestId) external view returns (uint256) {
        bytes32 value = randomness[requests[requestId].round];
        if (value == bytes32(0)) revert RequestNotComplete();
        return uint256(value);
    }

    // ----------------------------------------------------------------------------------------------------------
    // Helpers
    // ----------------------------------------------------------------------------------------------------------

    /// @notice The latest quicknet round published at or before `timestamp`.
    /// @dev `(timestamp - GENESIS_TIME) / PERIOD + 1`. Reverts (arithmetic underflow) below genesis.
    /// @param timestamp A Unix timestamp
    /// @return The round number
    function roundAt(uint256 timestamp) public pure returns (uint64) {
        return SafeCast.toUint64((timestamp - GENESIS_TIME) / PERIOD + 1);
    }

    /// @notice The round a draw is bound to: `roundAt(drawClosesAt(drawId) + roundDelay)`.
    /// @param drawId The draw ID
    /// @return The round number
    function targetRound(uint24 drawId) public view returns (uint64) {
        return roundAt(uint256(prizePool.drawClosesAt(drawId)) + roundDelay);
    }

    /// @dev Verifies a quicknet signature for `round` as drand's `QuicknetRegistry` demo does. `BLS2.verifySingle`
    /// returns `(pairingSuccess, callSuccess)`; the demo names them in reverse. Both must be true: `callSuccess` is
    /// false for any field element at or above p (including the x + p encoding), and `pairingSuccess` is false
    /// when the pairing fails or a precompile is missing and returns no output.
    function _verify(uint64 round, bytes memory signature) internal view returns (bool) {
        (bool pairingSuccess, bool callSuccess) = BLS2.verifySingle(
            BLS2.g1UnmarshalCompressed(signature),
            _publicKey(),
            BLS2.hashToPoint(bytes(DST), abi.encodePacked(sha256(abi.encodePacked(round))))
        );
        return pairingSuccess && callSuccess;
    }

    /// @dev quicknet's G2 public key, copied from `QuicknetRegistry`.
    function _publicKey() internal pure returns (BLS2.PointG2 memory) {
        return BLS2.PointG2(
            0x03cf0f2896adee7eb8b5f01fcad39122,
            0x12c437e0073e911fb90022d3e760183c8c4b450b6a0a6c3ac6a5776a2d106451,
            0x0d1fec758c921cc22b0e17e63aaf4bcb,
            0x5ed66304de9cf809bd274ca73bab4af5a6e9c76a4bc09e76eae8991ef5ece45a,
            0x01a714f2edb74119a2f2b0d5a7c75ba9,
            0x02d163700a61bc224ededd8e63aef7be1aaf8e93d7a9718b047ccddb3eb5d68b,
            0x0e5db2b6bfbb01c867749cadffca88b3,
            0x6c24f3012ba09fc4d3022c5c37dce0f977d3adb5d183c7477c442b1f04515273
        );
    }
}

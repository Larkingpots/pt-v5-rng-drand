// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";

/// @dev Loads real quicknet rounds from test/fixtures/quicknet.json (fetched from drand's public API).
abstract contract Fixtures is Test {
    // BLS12-381 field modulus p, split as in BLS2: 128 high bits and 256 low bits
    uint256 internal constant P_HI = 0x1a0111ea397fe69a4b1ba7b6434bacd7;
    uint256 internal constant P_LO = 0x64774b84f38512bf6730d2a0f6b0f6241eabfffeb153ffffb9feffffffffaaab;

    uint64 internal checkRound;
    bytes internal checkSig;
    uint64[] internal rounds;
    bytes[] internal signatures;
    bytes32[] internal randomnessValues;
    uint64[] internal xPlusPCandidates;

    function _loadFixtures() internal {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/quicknet.json"));
        uint256[] memory r = vm.parseJsonUintArray(json, ".rounds");
        bytes[] memory s = vm.parseJsonBytesArray(json, ".signatures");
        bytes32[] memory v = vm.parseJsonBytes32Array(json, ".randomness");
        uint256[] memory xp = vm.parseJsonUintArray(json, ".xPlusPCandidates");
        checkRound = uint64(vm.parseJsonUint(json, ".checkRound"));
        for (uint256 i; i < r.length; i++) {
            rounds.push(uint64(r[i]));
            signatures.push(s[i]);
            randomnessValues.push(v[i]);
            if (r[i] == checkRound) checkSig = s[i];
        }
        for (uint256 i; i < xp.length; i++) {
            xPlusPCandidates.push(uint64(xp[i]));
        }
        require(checkSig.length == 48, "check round missing from fixtures");
    }

    function _sigFor(uint64 round) internal view returns (bytes memory) {
        for (uint256 i; i < rounds.length; i++) {
            if (rounds[i] == round) return signatures[i];
        }
        revert("round not in fixtures");
    }

    /// @dev Returns the encoding with x replaced by x + p and the three flag bits kept. Only valid when
    /// x + p < 2^381, so the result still fits the 381 bits below the flags (fixture field `xPlusPCandidates`).
    function _xPlusP(bytes memory sig) internal pure returns (bytes memory out) {
        require(sig.length == 48, "len");
        uint256 hi;
        uint256 lo;
        assembly {
            hi := shr(128, mload(add(sig, 0x20)))
            lo := mload(add(sig, 0x30))
        }
        uint256 flags = hi & (uint256(0xE0) << 120);
        hi &= (uint256(1) << 125) - 1;
        unchecked {
            uint256 newLo = lo + P_LO;
            uint256 carry = newLo < lo ? 1 : 0;
            hi = hi + P_HI + carry;
            lo = newLo;
        }
        require(hi < (uint256(1) << 125), "x + p overflows 381 bits");
        hi |= flags;
        out = new bytes(48);
        assembly {
            mstore(add(out, 0x20), shl(128, hi))
            mstore(add(out, 0x30), lo)
        }
    }
}

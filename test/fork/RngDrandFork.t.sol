// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {console2} from "forge-std/console2.sol";
import {PrizePool} from "pt-v5-prize-pool/PrizePool.sol";

import {RngDrand} from "../../src/RngDrand.sol";
import {Fixtures} from "../utils/Fixtures.sol";

/// @notice Per-chain checks against each chain's own node.
/// @dev A Foundry fork runs code in Foundry's local EVM, whose precompiles come from `evm_version` in foundry.toml,
/// not from the chain. A constructor that passes on a fork therefore proves nothing about EIP-2537 on that chain.
/// These tests send `eth_call` and `eth_estimateGas` to the chain's node with `vm.rpc`, so the chain's own EVM runs
/// the code:
///   1. the RngDrand creation code with a valid check round must succeed, and with a wrong round must revert;
///   2. `fulfill` for real rounds must succeed, and for non-canonical or tampered signatures must revert. RngDrand's
///      runtime code is placed at a spare address with an eth_call state override, so nothing is deployed;
///   3. gas is estimated by the node for the deploy and for `fulfill`.
/// Read-only: no transaction is sent and no key is used. A test is skipped when its RPC env var is unset.
contract RngDrandForkTest is Fixtures {
    address internal constant RNG_AT = address(0x00000000000000000000000000000000D7a9d000);
    address internal constant DUMMY_POOL = address(0x00000000000000000000000000000000000000AA);

    function test_fork_ethereum() public {
        _run("MAINNET_RPC_URL", 1, "Ethereum");
    }

    function test_fork_optimism() public {
        _run("OPTIMISM_RPC_URL", 10, "Optimism");
    }

    function test_fork_base() public {
        _run("BASE_RPC_URL", 8453, "Base");
    }

    function test_fork_arbitrum() public {
        _run("ARBITRUM_RPC_URL", 42161, "Arbitrum");
    }

    function test_fork_gnosis() public {
        _run("GNOSIS_RPC_URL", 100, "Gnosis");
    }

    function test_fork_worldChain() public {
        _run("WORLD_RPC_URL", 480, "World Chain");
    }

    function test_fork_sepolia() public {
        _run("SEPOLIA_RPC_URL", 11155111, "Sepolia");
    }

    function test_fork_arbitrumSepolia() public {
        _run("ARBITRUM_SEPOLIA_RPC_URL", 421614, "Arbitrum Sepolia");
    }

    function test_fork_baseSepolia() public {
        _run("BASE_SEPOLIA_RPC_URL", 84532, "Base Sepolia");
    }

    function _run(string memory envName, uint256 chainId, string memory name) internal {
        string memory url = vm.envOr(envName, string(""));
        if (bytes(url).length == 0) {
            vm.skip(true, string.concat(envName, " not set"));
            return;
        }
        _loadFixtures();
        vm.createSelectFork(url);
        assertEq(block.chainid, chainId, "RPC URL points at the wrong chain");
        console2.log("==", name, "block", block.number);

        // 1. constructor beacon check, executed by the node
        bytes memory init = _initCode(checkRound, checkSig);
        // a revert here with BeaconCheckFailed (0x9c3528b6) means the chain lacks EIP-2537
        assertTrue(
            _nodeCallSucceeds(url, _txJson(address(0), init), ""),
            "creation with a valid check reverted on the node: EIP-2537 missing?"
        );
        assertFalse(
            _nodeCallSucceeds(url, _txJson(address(0), _initCode(checkRound + 1, checkSig)), ""),
            "creation with a wrong check round must revert on the node"
        );
        console2.log("deploy gas (node estimate)", _nodeEstimate(url, _txJson(address(0), init), ""));

        // runtime code with immutables, built locally, then placed on the node by state override
        RngDrand local = new RngDrand(PrizePool(DUMMY_POOL), 120, checkRound, checkSig);
        string memory overrides =
            string.concat('{"', vm.toString(RNG_AT), '":{"code":"', vm.toString(address(local).code), '"}}');

        // 2. real rounds verify on the node: the newest fixture, the check round and the first spaced round
        uint64 newest;
        for (uint256 i; i < rounds.length; i++) {
            if (rounds[i] > newest) newest = rounds[i];
        }
        uint64[3] memory sample = [newest, checkRound, uint64(28_004_800)];
        for (uint256 i; i < sample.length; i++) {
            bytes memory data = abi.encodeCall(RngDrand.fulfill, (sample[i], _sigFor(sample[i])));
            assertTrue(_nodeCallSucceeds(url, _txJson(RNG_AT, data), overrides), "real round must verify");
            console2.log(
                "fulfill gas (node estimate), round", sample[i], _nodeEstimate(url, _txJson(RNG_AT, data), overrides)
            );
        }

        // non-canonical (x + p), tampered and wrong-round signatures revert on the node
        uint64 xp = xPlusPCandidates[0];
        assertFalse(
            _nodeCallSucceeds(
                url, _txJson(RNG_AT, abi.encodeCall(RngDrand.fulfill, (xp, _xPlusP(_sigFor(xp))))), overrides
            ),
            "x + p must revert"
        );
        bytes memory tampered = bytes(_sigFor(checkRound));
        tampered[30] = bytes1(uint8(tampered[30]) ^ 0x01);
        assertFalse(
            _nodeCallSucceeds(
                url, _txJson(RNG_AT, abi.encodeCall(RngDrand.fulfill, (checkRound, tampered))), overrides
            ),
            "tampered signature must revert"
        );
        assertFalse(
            _nodeCallSucceeds(
                url, _txJson(RNG_AT, abi.encodeCall(RngDrand.fulfill, (checkRound + 1, checkSig))), overrides
            ),
            "wrong round must revert"
        );
    }

    // ------------------------------------------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------------------------------------------

    function _initCode(uint64 round, bytes memory sig) internal pure returns (bytes memory) {
        return abi.encodePacked(type(RngDrand).creationCode, abi.encode(DUMMY_POOL, uint48(120), round, sig));
    }

    /// @dev A call object. `to == address(0)` means contract creation. The gas is set explicitly because a failing
    /// EIP-2537 call burns all gas forwarded to it.
    function _txJson(address to, bytes memory data) internal pure returns (string memory) {
        string memory toField = to == address(0) ? "" : string.concat('"to":"', vm.toString(to), '",');
        return string.concat("{", toField, '"gas":"0x1c9c380","data":"', vm.toString(data), '"}');
    }

    function _params(string memory txJson, string memory overrides) internal pure returns (string memory) {
        if (bytes(overrides).length == 0) return string.concat("[", txJson, ',"latest"]');
        return string.concat("[", txJson, ',"latest",', overrides, "]");
    }

    function _nodeCallSucceeds(string memory url, string memory txJson, string memory overrides)
        internal
        returns (bool)
    {
        try vm.rpc(url, "eth_call", _params(txJson, overrides)) returns (bytes memory) {
            return true;
        } catch {
            return false;
        }
    }

    function _nodeEstimate(string memory url, string memory txJson, string memory overrides)
        internal
        returns (uint256 gas)
    {
        bytes memory raw = vm.rpc(url, "eth_estimateGas", _params(txJson, overrides));
        for (uint256 i; i < raw.length; i++) {
            gas = (gas << 8) | uint8(raw[i]);
        }
    }
}

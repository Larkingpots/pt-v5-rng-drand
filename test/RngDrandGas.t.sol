// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {console2} from "forge-std/console2.sol";
import {PrizePool} from "pt-v5-prize-pool/PrizePool.sol";

import {RngDrand} from "../src/RngDrand.sol";
import {Fixtures} from "./utils/Fixtures.sol";
import {MockPrizePool} from "./utils/Mocks.sol";

/// @dev Gas for a successful fulfil of a new round, per fixture. Logged with -vv.
contract RngDrandGasTest is Fixtures {
    function test_gas_fulfillNewRound() public {
        _loadFixtures();
        vm.warp(1_800_000_000);
        MockPrizePool pool = new MockPrizePool(uint48(block.timestamp - 10 days), 1 days);
        uint256 g = gasleft();
        RngDrand rng = new RngDrand(PrizePool(address(pool)), 120, checkRound, checkSig);
        console2.log("deploy incl. beacon check", g - gasleft());
        uint256 min = type(uint256).max;
        uint256 max;
        for (uint256 i; i < rounds.length; i++) {
            g = gasleft();
            rng.fulfill(rounds[i], signatures[i]);
            uint256 used = g - gasleft();
            if (used < min) min = used;
            if (used > max) max = used;
        }
        console2.log("fulfill new round min", min);
        console2.log("fulfill new round max", max);
        g = gasleft();
        rng.fulfill(rounds[0], signatures[0]);
        console2.log("fulfill stored round (early return)", g - gasleft());
    }
}

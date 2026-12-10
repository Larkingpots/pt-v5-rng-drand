// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {UD2x18} from "prb-math/UD2x18.sol";
import {PrizePool, ConstructorParams} from "pt-v5-prize-pool/PrizePool.sol";
import {TwabController} from "pt-v5-twab-controller/TwabController.sol";
import {DrawManager} from "pt-v5-draw-manager/DrawManager.sol";
import {IRng} from "pt-v5-draw-manager/interfaces/IRng.sol";
import {ERC20Mintable} from "../../lib/pt-v5-prize-pool/test/mocks/ERC20Mintable.sol";

import {RngDrand} from "../../src/RngDrand.sol";
import {Fixtures} from "../utils/Fixtures.sol";

/// @dev Deploys the real, pinned TwabController, PrizePool and DrawManager around RngDrand, in the order the new
/// deploy script uses: PrizePool -> RngDrand -> DrawManager -> setDrawManager.
///
/// Timing: draw 1 is placed so that `drawClosesAt(1) + 120` is exactly the publish time of quicknet round
/// 28,000,000. With 4-hour draws each later draw moves 4,800 rounds on, so draw k is bound to round
/// 28,000,000 + (k - 1) * 4,800. Those rounds are in the fixtures (`drawSpacedRounds`).
abstract contract IntegrationBase is Fixtures {
    uint256 internal constant GENESIS = 1692803367;
    uint48 internal constant ROUND_DELAY = 120;
    uint64 internal constant FIRST_ROUND = 28_000_000;
    uint32 internal constant TWAB_PERIOD = 1 hours;

    struct Settings {
        uint48 drawPeriod;
        uint24 grandPrizePeriodDraws;
        uint24 drawTimeout;
        uint8 numberOfTiers;
        uint48 auctionDuration;
        uint48 auctionTarget;
    }

    ERC20Mintable internal prizeToken;
    TwabController internal twab;
    PrizePool internal prizePool;
    RngDrand internal rng;
    DrawManager internal drawManager;
    Settings internal settings;

    address internal vault = makeAddr("vault");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal botA = makeAddr("botA");
    address internal botB = makeAddr("botB");

    /// @dev Testnet settings: 4-hour draws, grand prize every 91 draws, drawTimeout 91, 1-hour auctions.
    function _testnetSettings() internal pure returns (Settings memory) {
        return Settings(4 hours, 91, 91, 4, 1 hours, 15 minutes);
    }

    /// @dev Ethereum's new settings: 14-day draws, grand prize every 13 draws, drawTimeout 10, 1-day auction.
    function _ethereumSettings() internal pure returns (Settings memory) {
        return Settings(14 days, 13, 10, 4, 1 days, 12 hours);
    }

    function _publishedAt(uint64 round) internal pure returns (uint256) {
        return GENESIS + (uint256(round) - 1) * 3;
    }

    function _deploy(Settings memory s) internal {
        _loadFixtures();
        settings = s;
        uint48 firstDrawOpensAt = uint48(_publishedAt(FIRST_ROUND) - ROUND_DELAY - s.drawPeriod);
        vm.warp(firstDrawOpensAt - 1 days);

        prizeToken = new ERC20Mintable("Prize", "PRIZE");
        // the TWAB period offset must not be in the future; keep it aligned with the first draw
        twab = new TwabController(TWAB_PERIOD, uint32(firstDrawOpensAt - 2 days));
        prizePool = new PrizePool(
            ConstructorParams({
                prizeToken: prizeToken,
                twabController: twab,
                creator: address(this),
                tierLiquidityUtilizationRate: 0.5e18,
                drawPeriodSeconds: s.drawPeriod,
                firstDrawOpensAt: firstDrawOpensAt,
                grandPrizePeriodDraws: s.grandPrizePeriodDraws,
                numberOfTiers: s.numberOfTiers,
                tierShares: 100,
                canaryShares: 4,
                reserveShares: 30,
                drawTimeout: s.drawTimeout
            })
        );
        rng = new RngDrand(prizePool, ROUND_DELAY, checkRound, checkSig);
        drawManager = new DrawManager(
            prizePool,
            IRng(address(rng)),
            s.auctionDuration,
            s.auctionTarget,
            UD2x18.wrap(0.01e18),
            UD2x18.wrap(0.01e18),
            1e18,
            2,
            address(0)
        );
        prizePool.setDrawManager(address(drawManager));

        // a depositor, so draws have someone to win
        vm.prank(vault);
        twab.mint(alice, 1000e18);
    }

    function _contribute(uint256 amount) internal {
        prizeToken.mint(address(prizePool), amount);
        prizePool.contributePrizeTokens(vault, amount);
    }

    /// @dev The fixture round bound to draw `drawId` under the timing above (4-hour draws only).
    function _roundForDraw(uint24 drawId) internal view returns (uint64) {
        return FIRST_ROUND + uint64(drawId - 1) * uint64(settings.drawPeriod / 3);
    }

    function _warpToClose(uint24 drawId, uint256 plus) internal {
        vm.warp(uint256(prizePool.drawClosesAt(drawId)) + plus);
    }

    function _totalLiquidity() internal view returns (uint256 total) {
        uint8 n = prizePool.numberOfTiers();
        for (uint8 t; t < n; t++) {
            total += prizePool.getTierRemainingLiquidity(t);
        }
        total += prizePool.reserve();
    }
}

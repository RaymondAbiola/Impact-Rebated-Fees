// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ReplayHarness} from "./Replay.t.sol";
import {Params} from "../src/Params.sol";

/// The observation buffer behind the fixed settlement window, driven directly
/// so it can be pushed past its capacity cheaply.
contract HistoryTest is Test {
    address constant HOOK_ADDR = address(uint160(0x5555 << 144) | uint160(0x44));
    PoolId constant POOL = PoolId.wrap(bytes32(uint256(1)));
    uint256 constant START = 1_000_000;

    ReplayHarness hook;
    uint256 cardinality;

    function setUp() public {
        PoolManager manager = new PoolManager(address(this));
        deployCodeTo("Replay.t.sol:ReplayHarness", abi.encode(IPoolManager(address(manager)), address(this)), HOOK_ADDR);
        hook = ReplayHarness(HOOK_ADDR);
        cardinality = hook.OBSERVATION_CARDINALITY();
    }

    /// One entry per second at most, so this is what guarantees an unexpired
    /// receipt can always be judged.
    function test_bufferOutlivesTheExpiry() public view {
        assertGt(cardinality, Params.EXPIRY_SECONDS + 1);
    }

    function test_sameSecondSharesOneEntry() public {
        vm.warp(START);
        hook.observe(POOL, 10);
        hook.observe(POOL, -40);
        assertEq(hook.observationCount(POOL), 1);
        (, int24 lastTick,) = hook.observations(POOL);
        assertEq(lastTick, -40, "latest tick kept");

        vm.warp(START + 10);
        assertEq(hook.currentTickCumulative(POOL), -400, "carried the latest tick, not the first");
    }

    function test_noHistoryIsUnavailable() public {
        vm.warp(START);
        (, bool available) = hook.cumulativeAt(POOL, START);
        assertFalse(available);

        hook.observe(POOL, 5);
        (, available) = hook.cumulativeAt(POOL, START - 1);
        assertFalse(available, "before the first observation");
    }

    /// A receipt is judged on the cumulative at swap + window. Trade every
    /// second after it: the lookup has to hold right up to expiry, and is
    /// allowed to give out only once the buffer has wrapped past it.
    function test_historyCoversEveryUnexpiredReceipt() public {
        vm.warp(START);
        hook.observe(POOL, 0);
        uint256 close = START + Params.SETTLEMENT_WINDOW_SECONDS;

        for (uint256 t = 1; t <= cardinality + 10; ++t) {
            vm.warp(START + t);
            hook.observe(POOL, int24(int256(t % 7)) - 3);
            if (t < Params.EXPIRY_SECONDS) {
                (, bool available) = hook.cumulativeAt(POOL, close);
                assertTrue(available, "history lost before expiry");
            }
        }
        (, bool stillThere) = hook.cumulativeAt(POOL, START);
        assertFalse(stillThere, "oldest entry should be overwritten by now");
    }

    /// Binary search over a wrapped ring buffer against a plain reference.
    /// forge-config: default.fuzz.runs = 48
    /// forge-config: ci.fuzz.runs = 48
    function testFuzz_cumulativeAtMatchesALinearScan(uint256 seed, uint256 n, uint256 query) public {
        n = bound(n, 1, cardinality + 300);
        uint256[] memory ts = new uint256[](n);
        int24[] memory ticks = new int24[](n);
        int56[] memory cums = new int56[](n);

        uint256 t = START;
        int56 c;
        for (uint256 i; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            if (i != 0) {
                uint256 gap = 1 + r % 30;
                c += int56(ticks[i - 1]) * int56(uint56(gap));
                t += gap;
            }
            ts[i] = t;
            ticks[i] = int24(int256((r >> 128) % 2001) - 1000);
            cums[i] = c;
            vm.warp(t);
            assertEq(hook.observe(POOL, ticks[i]), c, "cumulative written");
        }

        uint256 target = ts[0] + query % (t - ts[0] + 50);
        if (target > t) vm.warp(target);

        uint256 oldest = n > cardinality ? n - cardinality : 0;
        (int56 got, bool available) = hook.cumulativeAt(POOL, target);
        if (target < ts[oldest]) {
            assertFalse(available, "reported history it no longer holds");
            return;
        }

        uint256 j = oldest;
        while (j + 1 < n && ts[j + 1] <= target) ++j;
        assertTrue(available);
        assertEq(got, cums[j] + int56(ticks[j]) * int56(uint56(target - ts[j])), "cumulative at target");
    }
}

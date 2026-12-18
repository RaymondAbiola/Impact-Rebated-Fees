// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IV4Router} from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {MockV4Router} from "@uniswap/v4-periphery/test/mocks/MockV4Router.sol";
import {ImpactRebatedFees} from "../src/ImpactRebatedFees.sol";
import {IImpactRebatedFees} from "../src/interfaces/IImpactRebatedFees.sol";
import {Params} from "../src/Params.sol";

contract SettlementTest is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    // low 14 bits must be afterSwap | afterSwapReturnsDelta
    address constant HOOK_ADDR = address(uint160(0x8888 << 144) | uint160(0x44));
    // the refund address named in hookData, deliberately not the router and
    // not this contract, which also pays for the swaps and collects bounties
    address constant TRADER = address(0xA11CE);

    PoolManager manager;
    ImpactRebatedFees hook;
    PoolSwapTest swapRouter;
    PoolModifyLiquidityTest liqRouter;
    MockERC20 token0;
    MockERC20 token1;
    PoolKey key;

    function setUp() public {
        manager = new PoolManager(address(this));

        MockERC20 a = new MockERC20("A", "A", 18);
        MockERC20 b = new MockERC20("B", "B", 18);
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);

        deployCodeTo("ImpactRebatedFees.sol:ImpactRebatedFees", abi.encode(IPoolManager(address(manager)), address(this)), HOOK_ADDR);
        hook = ImpactRebatedFees(HOOK_ADDR);

        swapRouter = new PoolSwapTest(manager);
        liqRouter = new PoolModifyLiquidityTest(manager);

        token0.mint(address(this), 1_000_000 ether);
        token1.mint(address(this), 1_000_000 ether);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        token0.approve(address(liqRouter), type(uint256).max);
        token1.approve(address(liqRouter), type(uint256).max);

        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 500,
            tickSpacing: 60,
            hooks: IHooks(HOOK_ADDR)
        });
        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));

        liqRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 100 ether, salt: 0}),
            ""
        );
    }

    function _swap(bool zeroForOne, int256 amount) internal returns (BalanceDelta) {
        return _swapWith(zeroForOne, amount, abi.encode(TRADER));
    }

    function _swapWith(bool zeroForOne, int256 amount, bytes memory hookData) internal returns (BalanceDelta) {
        return swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amount,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            hookData
        );
    }

    function _tick() internal view returns (int24 tick) {
        (, tick,,) = IPoolManager(address(manager)).getSlot0(key.toId());
    }

    function _ceilDiv(int256 a, int256 b) internal pure returns (int256 q) {
        q = a / b;
        if (a > 0 && a % b != 0) q += 1;
    }

    /// The PoolManager wraps whatever the hook reverts with.
    function _expectHookRevert(bytes4 selector) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                HOOK_ADDR,
                IHooks.afterSwap.selector,
                abi.encodeWithSelector(selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
    }

    function test_swapEscrowsTwentyFiveBpsOfUnspecified() public {
        _swap(true, -1 ether);

        assertEq(hook.nextReceiptId(), 1, "receipt written");
        (,,,,,,, uint128 escrowAmount, address escrowCurrency) = hook.receipts(0);

        // exact input zeroForOne, so the unspecified side is token1
        assertEq(escrowCurrency, address(token1), "escrow in output token");
        assertGt(escrowAmount, 0, "escrow taken");
        assertEq(hook.escrowed(address(token1)), escrowAmount, "escrow tracked");
        assertEq(manager.balanceOf(address(hook), CurrencyLibrary.toId(Currency.wrap(address(token1)))), escrowAmount);
    }

    /// Exact output: the unspecified side is the input, so the hook charges on
    /// top of what the pool needs and the trader pays both.
    function testFuzz_exactOutputEscrowsTwentyFiveBpsOfInput(uint96 amount, bool zeroForOne) public {
        int256 amt = int256(uint256(bound(amount, 0.001 ether, 5 ether)));
        BalanceDelta delta = _swap(zeroForOne, amt);

        (,,,,,,, uint128 escrowAmount, address escrowCurrency) = hook.receipts(0);
        int128 paid = zeroForOne ? delta.amount0() : delta.amount1();
        assertLt(paid, 0, "trader paid input");
        assertEq(escrowCurrency, zeroForOne ? address(token0) : address(token1), "escrow sits in the input token");

        uint256 poolInput = uint256(uint128(-paid)) - escrowAmount;
        assertApproxEqAbs(escrowAmount, poolInput * Params.ESCROW_FEE_BPS / 10_000, 1, "escrow rate");
    }

    /// A swap that takes no deposit still moves the price. Open receipts have
    /// to be judged on where it actually went, not on where the last swap
    /// that paid a deposit left it.
    function testFuzz_exemptSwapsStillCountTowardTheWindow(bool viaPause, bool zeroForOne) public {
        _swap(zeroForOne, -1 ether);
        (,,,,, int24 tickPost,,,) = hook.receipts(0);
        uint256 swappedAt = block.timestamp;

        if (viaPause) hook.setPaused(true);
        else hook.setMinEscrow(zeroForOne ? address(token1) : address(token0), type(uint128).max);

        vm.warp(swappedAt + 1);
        _swapWith(zeroForOne, -20 ether, "");
        assertEq(hook.nextReceiptId(), 1, "the exempt swap wrote no receipt");
        int24 moved = _tick();

        // one second where the first swap left the price, the rest where the
        // exempt swap moved it
        vm.warp(swappedAt + Params.SETTLEMENT_WINDOW_SECONDS);
        int256 displacement = (int256(moved) - int256(tickPost)) * int256(Params.SETTLEMENT_WINDOW_SECONDS - 1);
        if (zeroForOne) displacement = -displacement;

        (int256 drift,) = hook.driftOf(0);
        assertEq(drift, _ceilDiv(displacement, int256(Params.SETTLEMENT_WINDOW_SECONDS)), "drift follows the real path");
        assertGt(drift, int256(uint256(Params.THETA_BPS)), "and the move it would have missed is informed");
    }

    /// 25 bps of anything under 400 units rounds to nothing.
    function test_zeroFeeSwapWritesNoReceiptAndNeedsNoBeneficiary() public {
        _swapWith(true, -399, "");
        assertEq(hook.nextReceiptId(), 0, "no receipt for a zero deposit");
        assertEq(hook.observationCount(key.toId()), 1, "the price was still recorded");

        _swap(true, -399);
        assertEq(hook.nextReceiptId(), 0, "not even when a beneficiary is named");
    }

    function test_unknownReceiptCannotBeSettledOrRead() public {
        vm.expectRevert(ImpactRebatedFees.UnknownReceipt.selector);
        hook.settle(0);
        vm.expectRevert(ImpactRebatedFees.UnknownReceipt.selector);
        hook.driftOf(0);
    }

    function test_settleBeforeWindowReverts() public {
        _swap(true, -1 ether);
        vm.expectRevert(ImpactRebatedFees.WindowNotElapsed.selector);
        hook.settle(0);
    }

    function test_quietPoolRefundsTheTrader() public {
        _swap(true, -1 ether);
        (,,,,,,, uint128 escrowAmount,) = hook.receipts(0);

        // nothing else trades, so the tick never drifts
        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS + 1);

        uint256 routerBefore = token1.balanceOf(address(swapRouter));
        hook.settle(0);

        uint256 bounty = uint256(escrowAmount) * Params.BOUNTY_BPS / 10_000;
        assertEq(token1.balanceOf(TRADER), escrowAmount - bounty, "trader refunded less bounty");
        assertEq(token1.balanceOf(address(swapRouter)), routerBefore, "nothing stranded in the router");
        assertEq(hook.escrowed(address(token1)), 0, "escrow released");
    }

    /// Through a router that does not report the trader, refunding `sender`
    /// would strand the deposit in the router. Refuse instead.
    function test_swapWithoutBeneficiaryReverts() public {
        _expectHookRevert(ImpactRebatedFees.MissingBeneficiary.selector);
        _swapWith(true, -1 ether, "");
    }

    function test_zeroBeneficiaryReverts() public {
        _expectHookRevert(ImpactRebatedFees.InvalidBeneficiary.selector);
        _swapWith(true, -1 ether, abi.encode(address(0)));
    }

    function testFuzz_malformedHookDataReverts(bytes calldata junk) public {
        vm.assume(junk.length != 0 && junk.length != 32);
        _expectHookRevert(ImpactRebatedFees.InvalidHookData.selector);
        _swapWith(true, -1 ether, junk);
    }

    function testFuzz_refundGoesToTheNamedBeneficiary(address beneficiary) public {
        vm.assume(beneficiary != address(0) && beneficiary != address(this) && beneficiary != address(manager));
        _swapWith(true, -1 ether, abi.encode(beneficiary));
        (, address recorded,,,,,, uint128 escrowAmount,) = hook.receipts(0);
        assertEq(recorded, beneficiary, "receipt names the beneficiary");

        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS + 1);
        uint256 before = token1.balanceOf(beneficiary);
        hook.settle(0);
        uint256 bounty = uint256(escrowAmount) * Params.BOUNTY_BPS / 10_000;
        assertEq(token1.balanceOf(beneficiary) - before, escrowAmount - bounty, "refund reached the beneficiary");
    }

    /// A paused hook takes no deposit, so it has nothing to refund and no
    /// reason to block a swap that names nobody.
    function test_pausedHookDoesNotNeedABeneficiary() public {
        hook.setPaused(true);
        _swapWith(true, -1 ether, "");
        assertEq(hook.nextReceiptId(), 0);
    }

    function _routerSwap(MockV4Router router, address trader, bytes memory hookData) internal {
        _routerSwap(router, trader, hookData, bytes4(0));
    }

    function _routerSwap(MockV4Router router, address trader, bytes memory hookData, bytes4 hookError) internal {
        bytes memory actions = abi.encodePacked(
            uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL)
        );
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: key,
                zeroForOne: true,
                amountIn: 1 ether,
                amountOutMinimum: 0,
                minHopPriceX36: 0,
                hookData: hookData
            })
        );
        params[1] = abi.encode(key.currency0, type(uint256).max);
        params[2] = abi.encode(key.currency1, uint256(0));

        token0.mint(trader, 1 ether);
        vm.startPrank(trader);
        token0.approve(address(router), type(uint256).max);
        if (hookError != bytes4(0)) _expectHookRevert(hookError);
        router.executeActions(abi.encode(actions, params));
        vm.stopPrank();
    }

    /// The v4 periphery routers report the original caller, so a pool that
    /// trusts them stays routable without every integrator encoding hookData.
    function test_trustedRouterReportsTheTrader() public {
        MockV4Router router = new MockV4Router(manager);
        hook.setTrustedRouter(address(router), true);

        _routerSwap(router, TRADER, "");
        (, address recorded,,,,,, uint128 escrowAmount,) = hook.receipts(0);
        assertEq(recorded, TRADER, "beneficiary is the trader, not the router");

        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS + 1);
        uint256 before = token1.balanceOf(TRADER);
        hook.settle(0);
        uint256 bounty = uint256(escrowAmount) * Params.BOUNTY_BPS / 10_000;
        assertEq(token1.balanceOf(TRADER) - before, escrowAmount - bounty, "refund reached the trader");
        assertEq(token1.balanceOf(address(router)), 0, "nothing stranded in the router");
    }

    /// Explicit hookData wins even through a trusted router.
    function test_hookDataOverridesTrustedRouter() public {
        MockV4Router router = new MockV4Router(manager);
        hook.setTrustedRouter(address(router), true);
        address elsewhere = address(0xB0B);

        _routerSwap(router, TRADER, abi.encode(elsewhere));
        (, address recorded,,,,,,,) = hook.receipts(0);
        assertEq(recorded, elsewhere);
    }

    function test_untrustedRouterWithoutHookDataReverts() public {
        MockV4Router router = new MockV4Router(manager);
        _routerSwap(router, TRADER, "", ImpactRebatedFees.MissingBeneficiary.selector);
    }

    function test_cannotSettleTwice() public {
        _swap(true, -1 ether);
        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS + 1);
        hook.settle(0);
        vm.expectRevert(ImpactRebatedFees.AlreadySettled.selector);
        hook.settle(0);
    }

    function test_priceRunningOnPaysTheLps() public {
        _swap(true, -1 ether);
        (,,,,,,, uint128 escrowAmount,) = hook.receipts(0);

        // keep pushing the tick the same way the first trader was positioned
        vm.warp(block.timestamp + 1);
        _swap(true, -20 ether);

        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS + 1);
        (int256 drift, bool ready) = hook.driftOf(0);
        assertTrue(ready, "window elapsed");
        assertGt(drift, int256(uint256(Params.THETA_BPS)), "drift past threshold");

        uint256 traderBefore = token1.balanceOf(TRADER);
        uint256 keeperBefore = token1.balanceOf(address(this));
        uint256 escrowBefore = hook.escrowed(address(token1));

        hook.settle(0);

        uint256 bounty = uint256(escrowAmount) * Params.BOUNTY_BPS / 10_000;
        assertEq(token1.balanceOf(TRADER), traderBefore, "no refund to an informed trader");
        assertEq(token1.balanceOf(address(this)) - keeperBefore, bounty, "keeper paid the bounty");
        // the second swap has its own unsettled receipt, so only this one clears
        assertEq(escrowBefore - hook.escrowed(address(token1)), escrowAmount, "this receipt released");
    }

    /// An informed trader wants their receipt to read benign. Because the
    /// reference is time-weighted across the whole window, a late counter-trade
    /// barely moves it, so buying the verdict back means holding the price for
    /// most of the window rather than paying once at the end.
    function test_lateManipulationCannotBuyBackTheVerdict() public {
        _swap(true, -1 ether);

        vm.warp(block.timestamp + 1);
        _swap(true, -20 ether);

        // sit out almost the whole window, then shove the price back hard
        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS - 5);
        (int256 driftBefore,) = hook.driftOf(0);
        assertGt(driftBefore, int256(uint256(Params.THETA_BPS)), "informed before the attack");

        uint256 t1Before = token1.balanceOf(address(this));
        _swap(false, -40 ether);
        uint256 spent = t1Before - token1.balanceOf(address(this));

        vm.warp(block.timestamp + 6);
        (int256 driftAfter,) = hook.driftOf(0);

        assertGt(driftAfter, int256(uint256(Params.THETA_BPS)), "verdict survived a 40x late counter-trade");
        assertGt(spent, 0, "attack was not free");

        (,,,,,,, uint128 escrowAmount,) = hook.receipts(0);
        assertGt(spent, uint256(escrowAmount), "attack cost exceeds the escrow it would recover");
    }

    /// The window is sixty seconds, but settle can be called any time up to
    /// expiry. If the average kept running until settle, an informed trader
    /// who fails at sixty seconds could hold off and settle their own receipt
    /// the moment the running average dipped under the threshold. The verdict
    /// has to be the one the window closed on.
    function test_lateSettlementCannotWaitOutTheVerdict() public {
        _swap(true, -1 ether);
        (,,,,, int24 tickPost, int56 bookmark, uint128 escrowAmount,) = hook.receipts(0);
        uint256 swappedAt = block.timestamp;

        vm.warp(block.timestamp + 1);
        _swap(true, -20 ether);

        vm.warp(swappedAt + Params.SETTLEMENT_WINDOW_SECONDS);
        (int256 atClose, bool ready) = hook.driftOf(0);
        assertTrue(ready);
        assertGt(atClose, int256(uint256(Params.THETA_BPS)), "informed when the window closed");

        // the price swings back hard after the window, then the trader waits
        vm.warp(block.timestamp + 1);
        _swap(false, -40 ether);
        vm.warp(swappedAt + Params.EXPIRY_SECONDS / 2);

        // a running average would by now read benign: the hazard is real
        int256 elapsed = int256(block.timestamp - swappedAt);
        int256 runningMean = (int256(hook.currentTickCumulative(key.toId())) - int256(bookmark)) / elapsed;
        assertLe(int256(tickPost) - runningMean, int256(uint256(Params.THETA_BPS)), "running average reads benign");

        (int256 later,) = hook.driftOf(0);
        assertEq(later, atClose, "drift frozen at the close of the window");

        uint256 traderBefore = token1.balanceOf(TRADER);
        vm.prank(TRADER);
        hook.settle(0);
        uint256 bounty = uint256(escrowAmount) * Params.BOUNTY_BPS / 10_000;
        assertEq(token1.balanceOf(TRADER) - traderBefore, bounty, "settling it themselves earns only the bounty");
    }

    /// Nothing that happens after the window closes changes the drift.
    function testFuzz_verdictIgnoresTradesAfterTheWindow(uint96 amount, bool zeroForOne, uint16 gap, uint16 wait)
        public
    {
        _swap(true, -1 ether);
        uint256 swappedAt = block.timestamp;
        vm.warp(block.timestamp + 7);
        _swap(true, -3 ether);

        vm.warp(swappedAt + Params.SETTLEMENT_WINDOW_SECONDS + bound(gap, 0, 120));
        (int256 atClose,) = hook.driftOf(0);

        _swap(zeroForOne, -int256(uint256(bound(amount, 0.01 ether, 40 ether))));
        vm.warp(block.timestamp + bound(wait, 1, Params.EXPIRY_SECONDS));

        (int256 later,) = hook.driftOf(0);
        assertEq(later, atClose, "a later trade moved the verdict");
    }

    function test_pausedPoolTakesNoEscrow() public {
        hook.setPaused(true);
        _swap(true, -1 ether);
        assertEq(hook.nextReceiptId(), 0, "no receipt while paused");
        assertEq(hook.escrowed(address(token1)), 0);
    }

    function testFuzz_escrowIsAlwaysTwentyFiveBpsOfGross(uint96 amount, bool zeroForOne) public {
        int256 amt = -int256(uint256(bound(amount, 0.001 ether, 5 ether)));
        BalanceDelta delta = _swap(zeroForOne, amt);

        (,,,,,,, uint128 escrowAmount, address escrowCurrency) = hook.receipts(0);
        // exact input: the unspecified side is the output the trader received
        int128 netOut = zeroForOne ? delta.amount1() : delta.amount0();
        assertGt(netOut, 0, "trader received output");
        assertEq(
            escrowCurrency,
            zeroForOne ? address(token1) : address(token0),
            "escrow sits in the output token"
        );

        // the router's delta is already net of the hook fee, so gross it back up
        uint256 gross = uint256(uint128(netOut)) + escrowAmount;
        assertApproxEqAbs(escrowAmount, gross * Params.ESCROW_FEE_BPS / 10_000, 1, "escrow rate");
    }

    function testFuzz_settleOnlyAfterTheWindow(uint32 elapsed) public {
        _swap(true, -1 ether);
        uint256 wait = bound(elapsed, 1, Params.SETTLEMENT_WINDOW_SECONDS * 4);
        vm.warp(block.timestamp + wait);

        if (wait < Params.SETTLEMENT_WINDOW_SECONDS) {
            vm.expectRevert(ImpactRebatedFees.WindowNotElapsed.selector);
            hook.settle(0);
        } else {
            hook.settle(0);
            (,,,, bool settled,,,,) = hook.receipts(0);
            assertTrue(settled);
        }
    }

    function test_gasOverheadOfTheHook() public {
        _swap(true, -1 ether);
        uint256 g = gasleft();
        _swap(true, -1 ether);
        uint256 swapGas = g - gasleft();

        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS + 1);
        g = gasleft();
        hook.settle(0);
        uint256 settleGas = g - gasleft();

        emit log_named_uint("swap with hook (gas)", swapGas);
        emit log_named_uint("settle (gas)", settleGas);
    }

    function test_settleBatchSettlesEverythingReady() public {
        _swap(true, -1 ether);
        _swap(false, -1 ether);
        _swap(true, -1 ether);
        assertEq(hook.nextReceiptId(), 3);

        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS + 1);
        uint256[] memory ids = new uint256[](3);
        ids[0] = 0;
        ids[1] = 1;
        ids[2] = 2;
        hook.settleBatch(ids);

        for (uint256 i; i < 3; ++i) {
            (,,,, bool settled,,,,) = hook.receipts(i);
            assertTrue(settled, "receipt left unsettled");
        }
        assertEq(hook.escrowed(address(token0)), 0);
        assertEq(hook.escrowed(address(token1)), 0);
    }

    /// The whole point of the batch path: one bad id must not strand the rest.
    function test_settleBatchSkipsRatherThanReverting() public {
        _swap(true, -1 ether);
        _swap(true, -1 ether);

        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS + 1);
        hook.settle(0);

        _swap(true, -1 ether); // fresh, window still open
        uint256[] memory ids = new uint256[](3);
        ids[0] = 0; // already settled
        ids[1] = 1; // ready
        ids[2] = 2; // too early
        hook.settleBatch(ids);

        (,,,, bool one,,,,) = hook.receipts(1);
        (,,,, bool two,,,,) = hook.receipts(2);
        assertTrue(one, "ready receipt was skipped");
        assertFalse(two, "early receipt was settled anyway");
    }

    function test_settleBatchToleratesUnknownIds() public {
        _swap(true, -1 ether);
        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS + 1);

        uint256[] memory ids = new uint256[](2);
        ids[0] = 0;
        ids[1] = 999; // never existed
        vm.recordLogs();
        hook.settleBatch(ids);

        (,,,, bool settled,,,,) = hook.receipts(0);
        assertTrue(settled);
        (,,,, bool phantom,,,,) = hook.receipts(999);
        assertFalse(phantom, "an id never issued was marked settled");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 settlements;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IImpactRebatedFees.ReceiptSettled.selector) settlements++;
        }
        assertEq(settlements, 1, "a settlement event for a receipt that does not exist");
    }
}

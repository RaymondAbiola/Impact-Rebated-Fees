// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {ImpactRebatedFees} from "../src/ImpactRebatedFees.sol";
import {Params} from "../src/Params.sol";

contract Handler is Test {
    using PoolIdLibrary for PoolKey;

    PoolSwapTest immutable swapRouter;
    PoolModifyLiquidityTest immutable liqRouter;
    ImpactRebatedFees immutable hook;
    PoolKey key;

    uint256 public settledCount;
    uint256 public flushCount;
    mapping(uint256 => bool) public seenSettled;
    // the pool's only liquidity, so the fuzzer can empty it and hit the
    // donation queue
    bool public providing;

    constructor(PoolSwapTest _router, PoolModifyLiquidityTest _liq, ImpactRebatedFees _hook, PoolKey memory _key) {
        swapRouter = _router;
        liqRouter = _liq;
        hook = _hook;
        key = _key;
    }

    function _position(bool add) internal pure returns (ModifyLiquidityParams memory) {
        return ModifyLiquidityParams({
            tickLower: -60000, tickUpper: 60000, liquidityDelta: add ? int256(5000 ether) : -int256(5000 ether), salt: 0
        });
    }

    function toggleLiquidity() public {
        liqRouter.modifyLiquidity(key, _position(!providing), "");
        providing = !providing;
    }

    function flush(bool currency1) external {
        try hook.flushDonations(key.toId(), Currency.unwrap(currency1 ? key.currency1 : key.currency0)) {
            flushCount++;
        } catch {}
    }

    function swap(uint256 seed, uint96 amount) external {
        bool zeroForOne = seed % 2 == 0;
        int256 amt = -int256(uint256(bound(amount, 0.0001 ether, 2 ether)));
        try swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amt,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            abi.encode(address(this))
        ) {} catch {}
    }

    function advance(uint32 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, Params.SETTLEMENT_WINDOW_SECONDS * 3));
    }

    function settleOne(uint256 seed) external {
        uint256 n = hook.nextReceiptId();
        if (n == 0) return;
        // settled ids are retried on purpose: a second payout must be impossible
        uint256 id = seed % n;
        try hook.settle(id) {
            assertFalse(seenSettled[id], "settled twice");
            seenSettled[id] = true;
            settledCount++;
        } catch {}
    }
}

contract InvariantTest is Test {
    address constant HOOK_ADDR = address(uint160(0x9999 << 144) | uint160(0x44));

    PoolManager manager;
    ImpactRebatedFees hook;
    Handler handler;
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

        PoolSwapTest swapRouter = new PoolSwapTest(manager);
        PoolModifyLiquidityTest liqRouter = new PoolModifyLiquidityTest(manager);

        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 500,
            tickSpacing: 60,
            hooks: IHooks(HOOK_ADDR)
        });

        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));

        handler = new Handler(swapRouter, liqRouter, hook, key);
        token0.mint(address(handler), 10_000_000 ether);
        token1.mint(address(handler), 10_000_000 ether);
        vm.startPrank(address(handler));
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        token0.approve(address(liqRouter), type(uint256).max);
        token1.approve(address(liqRouter), type(uint256).max);
        vm.stopPrank();
        handler.toggleLiquidity();

        targetContract(address(handler));
    }

    /// Whatever the hook says it is holding must actually be there as claims.
    function invariant_escrowIsFullyBacked() public view {
        assertEq(
            hook.escrowed(address(token0)),
            manager.balanceOf(address(hook), CurrencyLibrary.toId(Currency.wrap(address(token0)))),
            "token0 escrow not backed"
        );
        assertEq(
            hook.escrowed(address(token1)),
            manager.balanceOf(address(hook), CurrencyLibrary.toId(Currency.wrap(address(token1)))),
            "token1 escrow not backed"
        );
    }

    /// Counted from the receipts themselves rather than from the hook's own
    /// ledger: every open receipt's deposit plus every queued donation, and
    /// nothing else, is what the hook says it holds.
    function invariant_escrowEqualsEveryLiability() public view {
        _assertLiabilities(address(token0));
        _assertLiabilities(address(token1));
    }

    function _assertLiabilities(address currency) internal view {
        uint256 owed = hook.pendingDonations(PoolIdLibrary.toId(key), currency);
        uint256 n = hook.nextReceiptId();
        for (uint256 i; i < n; ++i) {
            (,,,, bool settled,,, uint128 escrowAmount, address escrowCurrency) = hook.receipts(i);
            if (!settled && escrowCurrency == currency) owed += escrowAmount;
        }
        assertEq(hook.escrowed(currency), owed, "escrow does not match open liabilities");
    }

    /// Guards against the invariants passing over a dead pool. Deterministic
    /// rather than an afterInvariant hook, because the fuzzer is free to
    /// produce a short sequence where every call reverts and that is not a bug.
    function test_handlerActuallySwapsAndSettles() public {
        handler.swap(0, 1 ether);
        handler.swap(1, 1 ether);
        assertGt(hook.nextReceiptId(), 0, "handler cannot swap");

        handler.advance(uint32(Params.SETTLEMENT_WINDOW_SECONDS + 1));
        handler.settleOne(0);
        assertGt(handler.settledCount(), 0, "handler cannot settle");
    }

    /// And that the handler can reach the donation queue and drain it, so the
    /// liability invariant is checked with queued donations in play.
    function test_handlerReachesTheDonationQueue() public {
        handler.swap(0, 1 ether); // zeroForOne exact input: deposit in token1
        handler.toggleLiquidity(); // nobody in range now
        for (uint256 i; i < 4; ++i) {
            handler.advance(uint32(Params.SETTLEMENT_WINDOW_SECONDS * 3));
        }
        handler.settleOne(0); // expired, informed, nowhere to donate
        assertGt(hook.pendingDonations(PoolIdLibrary.toId(key), address(token1)), 0, "donation not queued");
        invariant_escrowEqualsEveryLiability();

        handler.toggleLiquidity();
        handler.flush(true);
        assertEq(handler.flushCount(), 1, "flush did not go through");
        assertEq(hook.pendingDonations(PoolIdLibrary.toId(key), address(token1)), 0);
        invariant_escrowEqualsEveryLiability();
        invariant_escrowIsFullyBacked();
    }

    /// A settled receipt stays settled and never pays out twice.
    function invariant_settledReceiptsStaySettled() public view {
        uint256 n = hook.nextReceiptId();
        for (uint256 i; i < n && i < 50; ++i) {
            if (handler.seenSettled(i)) {
                (,,,, bool settled,,,,) = hook.receipts(i);
                assertTrue(settled, "settled receipt reverted to unsettled");
            }
        }
    }
}

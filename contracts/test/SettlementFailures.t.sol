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
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {ImpactRebatedFees} from "../src/ImpactRebatedFees.sol";
import {Params} from "../src/Params.sol";

/// A token that refuses to send to blocked addresses, like USDC and USDT.
contract BlocklistToken is MockERC20 {
    mapping(address => bool) public blocked;

    constructor() MockERC20("Blocklist", "BL", 18) {}

    function block_(address who) external {
        blocked[who] = true;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        require(!blocked[to], "blocked");
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        require(!blocked[to], "blocked");
        return super.transferFrom(from, to, amount);
    }
}

/// No receive or fallback: any ETH sent here reverts.
contract EthRejector {}

/// Takes every bit of gas it is given.
contract GasBurner {
    receive() external payable {
        while (true) {}
    }
}

/// A keeper contract that cannot receive the ETH bounty.
contract RejectingKeeper {
    function settle(ImpactRebatedFees hook, uint256 id) external {
        hook.settle(id);
    }
}

/// Settlement must finish whatever the recipients, the token or the pool do.
/// None of these may leave a receipt unsettled or block a batch.
contract SettlementFailuresTest is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address constant HOOK_ADDR = address(uint160(0x4444 << 144) | uint160(0x44));
    address constant TRADER = address(0xA11CE);
    address constant BLOCKED = address(0xB10C);

    PoolManager manager;
    ImpactRebatedFees hook;
    PoolSwapTest swapRouter;
    PoolModifyLiquidityTest liqRouter;
    MockERC20 plain;
    BlocklistToken guarded;
    PoolKey key; // plain / guarded
    PoolKey ethKey; // native ETH / plain
    bool guardedIs1;

    ModifyLiquidityParams position =
        ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 100 ether, salt: 0});

    receive() external payable {}

    function setUp() public {
        manager = new PoolManager(address(this));
        deployCodeTo("ImpactRebatedFees.sol:ImpactRebatedFees", abi.encode(IPoolManager(address(manager)), address(this)), HOOK_ADDR);
        hook = ImpactRebatedFees(HOOK_ADDR);
        swapRouter = new PoolSwapTest(manager);
        liqRouter = new PoolModifyLiquidityTest(manager);

        plain = new MockERC20("Plain", "P", 18);
        guarded = new BlocklistToken();
        guarded.block_(BLOCKED);
        guardedIs1 = address(plain) < address(guarded);

        MockERC20[2] memory tokens = [plain, MockERC20(address(guarded))];
        for (uint256 i; i < 2; ++i) {
            tokens[i].mint(address(this), 1_000_000 ether);
            tokens[i].approve(address(swapRouter), type(uint256).max);
            tokens[i].approve(address(liqRouter), type(uint256).max);
        }

        key = PoolKey({
            currency0: Currency.wrap(guardedIs1 ? address(plain) : address(guarded)),
            currency1: Currency.wrap(guardedIs1 ? address(guarded) : address(plain)),
            fee: 500,
            tickSpacing: 60,
            hooks: IHooks(HOOK_ADDR)
        });
        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));
        liqRouter.modifyLiquidity(key, position, "");

        ethKey = PoolKey({
            currency0: CurrencyLibrary.ADDRESS_ZERO,
            currency1: Currency.wrap(address(plain)),
            fee: 500,
            tickSpacing: 60,
            hooks: IHooks(HOOK_ADDR)
        });
        manager.initialize(ethKey, TickMath.getSqrtPriceAtTick(0));
        vm.deal(address(this), 1_000 ether);
        liqRouter.modifyLiquidity{value: 200 ether}(ethKey, position, "");
    }

    /// Exact input into the guarded token, so the deposit sits in it.
    function _swapIntoGuarded(address beneficiary) internal {
        _swap(key, guardedIs1, beneficiary);
    }

    /// Exact input of the plain token for ETH, so the deposit sits in ETH.
    function _swapIntoEth(address beneficiary) internal {
        _swap(ethKey, false, beneficiary);
    }

    function _swap(PoolKey memory k, bool zeroForOne, address beneficiary) internal {
        _swap(k, zeroForOne, -1 ether, beneficiary);
    }

    function _swap(PoolKey memory k, bool zeroForOne, int256 amount, address beneficiary) internal {
        swapRouter.swap(
            k,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amount,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            abi.encode(beneficiary)
        );
    }

    function _split(uint256 id) internal view returns (uint256 payout, uint256 bounty) {
        (,,,,,,, uint128 escrowAmount,) = hook.receipts(id);
        bounty = uint256(escrowAmount) * Params.BOUNTY_BPS / 10_000;
        payout = escrowAmount - bounty;
    }

    function _claims(address owner, address currency) internal view returns (uint256) {
        return manager.balanceOf(owner, CurrencyLibrary.toId(Currency.wrap(currency)));
    }

    function test_blocklistedBeneficiaryIsRefundedInClaims() public {
        _swapIntoGuarded(BLOCKED);
        (uint256 payout, uint256 bounty) = _split(0);
        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS);

        hook.settle(0);

        (,,,, bool settled,,,,) = hook.receipts(0);
        assertTrue(settled, "settled despite the failed transfer");
        assertEq(_claims(BLOCKED, address(guarded)), payout, "refund held as a claim");
        assertEq(guarded.balanceOf(BLOCKED), 0);
        assertEq(_claims(address(this), address(guarded)), bounty, "bounty held as a claim");
        assertEq(hook.escrowed(address(guarded)), 0);
        assertEq(_claims(address(hook), address(guarded)), 0, "nothing left behind in the hook");
    }

    function test_ethRejectingBeneficiaryIsRefundedInClaims() public {
        address rejector = address(new EthRejector());
        _swapIntoEth(rejector);
        (uint256 payout,) = _split(0);
        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS);

        hook.settle(0);

        assertEq(_claims(rejector, address(0)), payout, "refund held as an ETH claim");
        assertEq(hook.escrowed(address(0)), 0);
    }

    /// A recipient that burns all the gas it is forwarded still cannot stop
    /// the fallback, which runs on gas that was held back.
    function test_gasBurningBeneficiaryCannotBlockSettlement() public {
        address burner = address(new GasBurner());
        _swapIntoEth(burner);
        (uint256 payout,) = _split(0);
        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS);

        hook.settle{gas: 2_000_000}(0);

        (,,,, bool settled,,,,) = hook.receipts(0);
        assertTrue(settled);
        assertEq(_claims(burner, address(0)), payout);
    }

    /// The settler can push a receipt onto the claims path, here by being a
    /// contract that cannot take ETH. The trader loses convenience, never value.
    function test_keeperThatRejectsEthStillSettles() public {
        RejectingKeeper keeper = new RejectingKeeper();
        _swapIntoEth(TRADER);
        (uint256 payout, uint256 bounty) = _split(0);
        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS);

        keeper.settle(hook, 0);

        assertEq(_claims(address(keeper), address(0)), bounty, "bounty held as a claim");
        assertEq(_claims(TRADER, address(0)) + TRADER.balance, payout, "trader got the full refund either way");
    }

    function test_oneBadReceiptDoesNotSinkTheBatch() public {
        _swapIntoGuarded(TRADER);
        // the other way, exact output, so this deposit is also in the guarded
        // token and the price moves back: both receipts read benign
        _swap(key, !guardedIs1, 0.5 ether, BLOCKED);
        (,,,,,,,, address currency1) = hook.receipts(1);
        assertEq(currency1, address(guarded));
        (uint256 payoutGood,) = _split(0);
        (uint256 payoutBad,) = _split(1);
        vm.warp(block.timestamp + Params.SETTLEMENT_WINDOW_SECONDS);

        uint256[] memory ids = new uint256[](2);
        ids[0] = 0;
        ids[1] = 1;
        hook.settleBatch(ids);

        assertEq(guarded.balanceOf(TRADER), payoutGood, "the good receipt was paid in tokens");
        assertEq(_claims(TRADER, address(guarded)), 0);
        assertEq(_claims(BLOCKED, address(guarded)), payoutBad, "the bad one fell back to claims");
        assertEq(hook.escrowed(address(guarded)), 0);
    }

    /// With nobody in range, donate() reverts. The receipt still settles; its
    /// donation waits until there is liquidity to receive it.
    function test_noLiquidityQueuesTheDonationUntilFlushed() public {
        _swapIntoGuarded(TRADER);
        (uint256 payout, uint256 bounty) = _split(0);

        ModifyLiquidityParams memory exit = position;
        exit.liquidityDelta = -position.liquidityDelta;
        liqRouter.modifyLiquidity(key, exit, "");
        assertEq(IPoolManager(address(manager)).getLiquidity(key.toId()), 0, "nobody in range");

        // expired, so informed whatever the price did
        vm.warp(block.timestamp + Params.EXPIRY_SECONDS);
        hook.settle(0);

        (,,,, bool settled,,,,) = hook.receipts(0);
        assertTrue(settled, "settled with nobody to donate to");
        assertEq(hook.pendingDonations(key.toId(), address(guarded)), payout, "donation queued");
        assertEq(hook.escrowed(address(guarded)), payout, "queued donation still counted as held");
        assertEq(_claims(address(hook), address(guarded)), payout, "and still backed");
        assertEq(_claims(address(this), address(guarded)), bounty, "keeper paid");
        assertEq(guarded.balanceOf(TRADER), 0, "no refund for an expired receipt");

        vm.expectRevert();
        hook.flushDonations(key.toId(), address(guarded));
        assertEq(hook.pendingDonations(key.toId(), address(guarded)), payout, "a failed flush keeps the queue");

        liqRouter.modifyLiquidity(key, position, "");
        (uint256 g0, uint256 g1) = IPoolManager(address(manager)).getFeeGrowthGlobals(key.toId());

        hook.flushDonations(key.toId(), address(guarded));

        (uint256 h0, uint256 h1) = IPoolManager(address(manager)).getFeeGrowthGlobals(key.toId());
        assertGt(guardedIs1 ? h1 - g1 : h0 - g0, 0, "LPs received the donation");
        assertEq(hook.pendingDonations(key.toId(), address(guarded)), 0);
        assertEq(hook.escrowed(address(guarded)), 0);
        assertEq(_claims(address(hook), address(guarded)), 0);
    }

    function test_flushWithNothingQueuedReverts() public {
        vm.expectRevert(ImpactRebatedFees.NothingToFlush.selector);
        hook.flushDonations(key.toId(), address(guarded));
    }
}

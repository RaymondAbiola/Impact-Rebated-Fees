// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@uniswap/hooks/base/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Params} from "./Params.sol";
import {IImpactRebatedFees} from "./interfaces/IImpactRebatedFees.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IMsgSender} from "@uniswap/v4-periphery/src/interfaces/IMsgSender.sol";

contract ImpactRebatedFees is BaseHook, IImpactRebatedFees, IUnlockCallback {
    using PoolIdLibrary for PoolKey;
    using BalanceDeltaLibrary for BalanceDelta;
    using StateLibrary for IPoolManager;

    uint256 public nextReceiptId;
    mapping(uint256 receiptId => Receipt) public receipts;
    mapping(address currency => uint256 amount) public escrowed;
    /// Observations kept per pool, at most one per second. Must exceed
    /// Params.EXPIRY_SECONDS, so the history a receipt is judged on survives
    /// for as long as the receipt can still be refunded. Here rather than in
    /// Params because an array length has to be a constant of this contract.
    uint256 public constant OBSERVATION_CARDINALITY = 1024;

    /// Each pool's price history, one entry per second it traded in, oldest
    /// overwritten first. Settlement reads the cumulative tick at the exact
    /// moment a receipt's window closed, which is usually in the past.
    mapping(PoolId poolId => Observation[OBSERVATION_CARDINALITY]) internal history;
    /// Total observations ever written for a pool. The newest sits at
    /// `(count - 1) % OBSERVATION_CARDINALITY`.
    mapping(PoolId poolId => uint256 count) public observationCount;
    mapping(PoolId poolId => PoolKey) public poolKeys;

    address public owner;
    bool public paused;
    bool private entered;
    /// per currency because the escrow lands in whichever token was unspecified,
    /// and 1e6 of USDC is nothing like 1e6 of WETH
    mapping(address currency => uint128 minimum) public minEscrow;
    /// Routers that report the trader through IMsgSender.msgSender(), such as
    /// the v4 periphery's V4Router and the Universal Router. Only these may
    /// swap without naming the beneficiary in hookData, because for any other
    /// contract nothing on chain says who the trader is.
    mapping(address router => bool trusted) public trustedRouters;

    error InvalidHookData();
    error MissingBeneficiary();
    error UnknownReceipt();
    error InvalidBeneficiary();
    error AlreadySettled();
    error WindowNotElapsed();
    error Unauthorized();
    error Reentrant();

    function previewEscrowFee(uint256 unspecifiedAmount) external pure returns (uint256) {
        return unspecifiedAmount * Params.ESCROW_FEE_BPS / 10_000;
    }

    uint160 public constant HOOK_FLAGS =
        Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;

    // owner is explicit rather than msg.sender: the hook is deployed through
    // the CREATE2 factory so that its address encodes the permission bits, and
    // msg.sender in here is that factory, not a key anyone holds
    constructor(IPoolManager manager, address initialOwner) BaseHook(manager) {
        owner = initialOwner;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    modifier nonReentrant() {
        if (entered) revert Reentrant();
        entered = true;
        _;
        entered = false;
    }

    function setOwner(address next) external onlyOwner {
        owner = next;
    }

    /// Pausing stops new escrow but leaves the pool tradeable, and existing
    /// receipts still settle. Bricking swaps would be a worse failure than
    /// collecting no fee.
    function setPaused(bool value) external onlyOwner {
        paused = value;
    }

    function setMinEscrow(address currency, uint128 minimum) external onlyOwner {
        minEscrow[currency] = minimum;
    }

    function setTrustedRouter(address router, bool trusted) external onlyOwner {
        trustedRouters[router] = trusted;
        emit TrustedRouterSet(router, trusted);
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: false,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function _afterSwap(address sender, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata hookData)
        internal
        override
        returns (bytes4, int128)
    {
        uint256 feeAmount = _handleSwap(sender, key, params, delta, hookData);
        return (IHooks.afterSwap.selector, int128(uint128(feeAmount)));
    }

    function _handleSwap(address sender, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata hookData)
        private
        returns (uint256 feeAmount)
    {
        if (hookData.length != 0 && hookData.length != 32) revert InvalidHookData();

        // every swap moves the price, deposit or not, so every swap is
        // recorded. Skipping the exempt ones would judge open receipts on a
        // price path that never happened
        PoolId id = key.toId();
        (, int24 tickPost,,) = poolManager.getSlot0(id);
        int56 cumulative = _observe(id, tickPost);

        (Currency feeCurrency, uint128 swapAmount) = _unspecifiedAmount(key, params, delta);
        feeAmount = uint256(swapAmount) * Params.ESCROW_FEE_BPS / 10_000;

        // a receipt that holds less than it costs to settle is worse than no
        // receipt at all, and one that holds nothing is pure noise
        if (paused || feeAmount == 0 || feeAmount < minEscrow[Currency.unwrap(feeCurrency)]) return 0;

        // resolved only once there is a deposit to refund, so a paused hook
        // never blocks a swap over its hookData
        address beneficiary = _beneficiary(sender, hookData);
        if (poolKeys[id].tickSpacing == 0) poolKeys[id] = key;

        uint256 receiptId = _recordReceipt(
            Receipt({
                poolId: PoolId.unwrap(id),
                beneficiary: beneficiary,
                swapTimestamp: uint64(block.timestamp),
                zeroForOne: params.zeroForOne,
                settled: false,
                tickPost: tickPost,
                tickCumulative: cumulative,
                escrowAmount: uint128(feeAmount),
                escrowCurrency: Currency.unwrap(feeCurrency)
            }),
            _abs(delta.amount0()),
            _abs(delta.amount1())
        );

        poolManager.mint(address(this), CurrencyLibrary.toId(feeCurrency), feeAmount);
        escrowed[Currency.unwrap(feeCurrency)] += feeAmount;
        emit HookFeeEscrowed(Currency.unwrap(feeCurrency), feeAmount, receiptId);
    }

    /// Who gets the refund. `sender` is whichever contract called the
    /// PoolManager, which for nearly every trade is a shared router, so it is
    /// never used directly: a refund sent there would sit in the router.
    /// The trader is named in hookData, or reported by a router the owner has
    /// trusted to do so. Anything else reverts rather than guess.
    function _beneficiary(address sender, bytes calldata hookData) private view returns (address beneficiary) {
        if (hookData.length == 32) beneficiary = abi.decode(hookData, (address));
        else if (trustedRouters[sender]) beneficiary = IMsgSender(sender).msgSender();
        else revert MissingBeneficiary();

        if (beneficiary == address(0)) revert InvalidBeneficiary();
    }

    /// Advance the pool's cumulative tick to now, then record the new tick.
    /// Same shape as the v3 oracle: cumulative carries the *previous* tick over
    /// the time it was live, so a single block cannot move the average.
    /// Swaps in the same second share one entry, since no time passed between
    /// them; that caps the history at one entry per second.
    function _observe(PoolId id, int24 tickPost) internal returns (int56 cumulative) {
        uint256 count = observationCount[id];
        if (count != 0) {
            uint256 slot = (count - 1) % OBSERVATION_CARDINALITY;
            Observation memory last = history[id][slot];
            if (last.timestamp == block.timestamp) {
                history[id][slot].lastTick = tickPost;
                return last.tickCumulative;
            }
            cumulative = _extend(last, block.timestamp);
        }
        history[id][count % OBSERVATION_CARDINALITY] =
            Observation({timestamp: uint64(block.timestamp), lastTick: tickPost, tickCumulative: cumulative});
        observationCount[id] = count + 1;
    }

    /// The most recent observation, in the shape the old single-slot getter had.
    function observations(PoolId id) external view returns (uint64 timestamp, int24 lastTick, int56 tickCumulative) {
        uint256 count = observationCount[id];
        if (count == 0) return (0, 0, 0);
        Observation memory obs = history[id][(count - 1) % OBSERVATION_CARDINALITY];
        return (obs.timestamp, obs.lastTick, obs.tickCumulative);
    }

    /// Cumulative tick brought forward to the current timestamp.
    function currentTickCumulative(PoolId id) public view returns (int56 cumulative) {
        (cumulative,) = cumulativeAt(id, block.timestamp);
    }

    /// Cumulative tick as it stood at `target`, which must not be in the
    /// future. `available` is false when the pool has no history that far
    /// back, either because it never traded before `target` or because the
    /// entry has been overwritten. The buffer holds more seconds than a
    /// receipt can live, so that never happens to a receipt that has not
    /// expired.
    function cumulativeAt(PoolId id, uint256 target) public view returns (int56 cumulative, bool available) {
        uint256 count = observationCount[id];
        if (count == 0) return (0, false);

        uint256 newest = count - 1;
        Observation memory obs = history[id][newest % OBSERVATION_CARDINALITY];
        if (obs.timestamp <= target) return (_extend(obs, target), true);

        uint256 oldest = count > OBSERVATION_CARDINALITY ? count - OBSERVATION_CARDINALITY : 0;
        obs = history[id][oldest % OBSERVATION_CARDINALITY];
        if (obs.timestamp > target) return (0, false);

        // entries are in time order: find the last one at or before target.
        // lo always satisfies timestamp <= target, hi never does
        uint256 lo = oldest;
        uint256 hi = newest;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (history[id][mid % OBSERVATION_CARDINALITY].timestamp <= target) lo = mid;
            else hi = mid;
        }
        return (_extend(history[id][lo % OBSERVATION_CARDINALITY], target), true);
    }

    function _extend(Observation memory obs, uint256 target) private pure returns (int56) {
        return obs.tickCumulative + int56(obs.lastTick) * int56(uint56(target - obs.timestamp));
    }

    function _recordReceipt(Receipt memory receipt, uint128 amount0, uint128 amount1)
        private
        returns (uint256 receiptId)
    {
        receiptId = nextReceiptId++;
        receipts[receiptId] = receipt;
        emit ReceiptRecorded(
            receiptId,
            receipt.poolId,
            receipt.beneficiary,
            receipt.swapTimestamp,
            receipt.tickPost,
            amount0,
            amount1,
            receipt.zeroForOne
        );
    }


    /// Drift across the settlement window, in ticks. One tick is 1.0001x, so a
    /// tick is within a rounding error of a basis point at the sizes we
    /// threshold on.
    ///
    /// The average runs over exactly the window and then stops, however late
    /// settle is called. If it ran on to the moment of settlement, whoever
    /// settles could wait for a moment when the average happened to look
    /// benign. While the window is still open this returns the drift so far.
    ///
    /// Rounded up, so `drift > THETA_BPS` holds exactly when the true average
    /// drift is above the threshold. Rounding down would refund a receipt
    /// whose average drift was 20.5 ticks.
    ///
    /// Returns zero drift if the history has been overwritten, which only
    /// happens long after expiry, when the verdict no longer depends on drift.
    function driftOf(uint256 receiptId) public view returns (int256 drift, bool ready) {
        if (receiptId >= nextReceiptId) revert UnknownReceipt();
        Receipt memory r = receipts[receiptId];
        uint256 elapsed = block.timestamp - r.swapTimestamp;
        ready = elapsed >= Params.SETTLEMENT_WINDOW_SECONDS;
        uint256 span = ready ? Params.SETTLEMENT_WINDOW_SECONDS : elapsed;
        if (span == 0) return (0, ready);

        (int56 closing, bool available) = cumulativeAt(PoolId.wrap(r.poolId), r.swapTimestamp + span);
        if (!available) return (0, ready);

        // how far the price sat from where the swap left it, summed over the
        // window: tick-seconds, so nothing is lost to division yet
        int256 displacement = int256(closing) - int256(r.tickCumulative) - int256(r.tickPost) * int256(span);
        // acquiring token1 pays off when token1 gets scarcer per token0, ie tick falls
        if (r.zeroForOne) displacement = -displacement;

        drift = displacement / int256(span);
        if (displacement > 0 && displacement % int256(span) != 0) drift += 1;
    }

    function settle(uint256 receiptId) public nonReentrant {
        _settle(receiptId, true);
    }

    /// Skips anything unknown, settled or not ready instead of reverting, so
    /// one bad id cannot take down the whole batch.
    function settleBatch(uint256[] calldata receiptIds) external nonReentrant {
        for (uint256 i; i < receiptIds.length; ++i) {
            _settle(receiptIds[i], false);
        }
    }

    function _settle(uint256 receiptId, bool strict) private {
        // an id that was never issued reads as an all-zero receipt that looks
        // long expired: settling it would write state and emit a settlement
        // for a swap that never happened
        if (receiptId >= nextReceiptId) {
            if (strict) revert UnknownReceipt();
            return;
        }
        Receipt storage r = receipts[receiptId];
        if (r.settled) {
            if (strict) revert AlreadySettled();
            return;
        }

        uint256 elapsed = block.timestamp - r.swapTimestamp;
        if (elapsed < Params.SETTLEMENT_WINDOW_SECONDS) {
            if (strict) revert WindowNotElapsed();
            return;
        }

        (int256 drift,) = driftOf(receiptId);
        bool expired = elapsed >= Params.EXPIRY_SECONDS;
        bool informed = expired || drift > int256(uint256(Params.THETA_BPS));

        uint256 amount = r.escrowAmount;
        address currency = r.escrowCurrency;
        address beneficiary = r.beneficiary;

        r.settled = true;

        uint256 bounty;
        uint256 payout;
        if (amount != 0) {
            bounty = amount * Params.BOUNTY_BPS / 10_000;
            payout = amount - bounty;
            escrowed[currency] -= amount;
            poolManager.unlock(
                abi.encode(receiptId, informed, currency, payout, bounty, beneficiary, msg.sender)
            );
        }

        emit ReceiptSettled(receiptId, beneficiary, informed, drift, currency, payout, bounty, expired);
    }

    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (
            uint256 receiptId,
            bool informed,
            address currency,
            uint256 payout,
            uint256 bounty,
            address beneficiary,
            address keeper
        ) = abi.decode(data, (uint256, bool, address, uint256, uint256, address, address));

        Currency c = Currency.wrap(currency);
        // burning the claim turns the escrow back into a credit we can spend
        poolManager.burn(address(this), CurrencyLibrary.toId(c), payout + bounty);

        if (payout != 0) {
            if (informed) {
                PoolKey memory key = poolKeys[PoolId.wrap(receipts[receiptId].poolId)];
                bool isZero = Currency.unwrap(key.currency0) == currency;
                poolManager.donate(key, isZero ? payout : 0, isZero ? 0 : payout, "");
            } else {
                poolManager.take(c, beneficiary, payout);
            }
        }
        if (bounty != 0) poolManager.take(c, keeper, bounty);
        return "";
    }

    function _unspecifiedAmount(PoolKey calldata key, SwapParams calldata params, BalanceDelta delta)
        private
        pure
        returns (Currency currency, uint128 amount)
    {
        bool specifiedTokenIs0 = (params.amountSpecified < 0 == params.zeroForOne);
        int128 raw;
        if (specifiedTokenIs0) {
            currency = key.currency1;
            raw = delta.amount1();
        } else {
            currency = key.currency0;
            raw = delta.amount0();
        }
        amount = uint128(uint256(raw < 0 ? -int256(raw) : int256(raw)));
    }

    function _abs(int128 value) private pure returns (uint128) {
        return uint128(uint256(value < 0 ? -int256(value) : int256(value)));
    }
}

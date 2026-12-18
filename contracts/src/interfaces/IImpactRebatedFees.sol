// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

interface IImpactRebatedFees {
    /// Snapshot of a pool's price history. One slot.
    struct Observation {
        uint64 timestamp;
        int24 lastTick;
        int56 tickCumulative;
    }

    /// What settlement needs later. Swap amounts are emitted, not stored.
    struct Receipt {
        bytes32 poolId;
        address beneficiary;
        uint64 swapTimestamp;
        bool zeroForOne;
        bool settled;
        int24 tickPost;
        int56 tickCumulative;
        uint128 escrowAmount;
        address escrowCurrency;
    }

    event ReceiptRecorded(
        uint256 indexed receiptId,
        bytes32 indexed poolId,
        address indexed beneficiary,
        uint64 swapTimestamp,
        int24 tickPost,
        uint128 amount0,
        uint128 amount1,
        bool zeroForOne
    );

    /// One settlement's money movements, carried through PoolManager.unlock.
    struct Payment {
        PoolId poolId;
        address currency;
        uint256 donation;
        address refundTo;
        uint256 refund;
        address keeper;
        uint256 bounty;
    }

    event TrustedRouterSet(address indexed router, bool trusted);

    /// A refund or bounty paid as an ERC-6909 claim because the token transfer failed.
    event PaidAsClaim(uint256 indexed receiptId, address indexed recipient, address currency, uint256 amount);

    /// A donation queued because the pool had no liquidity in range to receive it.
    event DonationQueued(bytes32 indexed poolId, address indexed currency, uint256 amount, uint256 indexed receiptId);

    event DonationsFlushed(bytes32 indexed poolId, address indexed currency, uint256 amount);

    event HookFeeEscrowed(address indexed currency, uint256 amount, uint256 indexed receiptId);

    event ReceiptSettled(
        uint256 indexed receiptId,
        address indexed beneficiary,
        bool informed,
        int256 driftTicks,
        address currency,
        uint256 payout,
        uint256 bounty,
        bool expired
    );
}

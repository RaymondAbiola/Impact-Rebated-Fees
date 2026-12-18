# Mechanism spec

Single source of truth for the classification rule and its parameters. The
offline classifier in `analysis/` and the hook in `contracts/` must agree with
this document and with each other.

## Fee split

A swap pays the pool's own fee plus a refundable deposit.

| Portion | Goes to | When | How |
|---|---|---|---|
| Pool fee | LPs | Immediately | The pool's static fee tier. The hook never touches it |
| `ESCROW_FEE` | Held by hook | At swap | Hook fee taken via `afterSwapReturnDelta`, minted as ERC-6909 claims |

The hook has exactly two permissions, `afterSwap` and `afterSwapReturnDelta`.
It does not override the LP fee, so the pool stays an ordinary statically priced
pool that routers can quote.

The deposit is `ESCROW_FEE` of the swap's unspecified side: the output of an
exact-input swap, or the input of an exact-output swap, in which case the trader
pays it on top. A deposit that rounds to zero, or falls below the owner's
per-currency `minEscrow`, is not taken and no receipt is written. Nothing is
taken while the hook is paused.

At settlement the deposit is either `donate()`d to the pool's LPs or refunded to
the trader.

## Reference price

The reference point is **where the swap left the price**: the pool's tick right
after the swap, `tickPost`.

This targets trades that leave the pool still mispriced: the price keeps moving
the way the trade was positioned, so the pool is about to be traded against
again at a stale price. A trade that moves the pool all the way to fair value,
where it then stays, reads as benign. That is a deliberate choice. An earlier
draft measured from the execution price, but the analysis gate below found that
comparison biased by the trade's own fee and price impact.

## Classification

Over the settlement window `[swapTimestamp, swapTimestamp + K]`, let
`displacement` be how far the price sat from `tickPost`, summed over time, in
tick-seconds and signed so that positive means the trade's way:

```
above        = (cumulativeTick(close) - cumulativeTick(swap)) - tickPost * K
displacement = zeroForOne ? -above : above     // selling token0 pays off when the tick falls

informed  if  displacement > THETA * K
```

In words: the trader is informed if, on average across the window, the price
kept moving the way their trade was positioned by more than `THETA` ticks.
One tick is a factor of 1.0001, so a tick is about a basis point.

- informed, or expired -> deposit donated to LPs
- otherwise            -> deposit refunded to the trader

The comparison is exact: nothing is divided before comparing. `driftOf()`
reports `displacement / K` rounded up, so `drift > THETA` holds exactly when the
receipt is informed.

The average is time-weighted rather than a spot reading, so a single-block price
push cannot move it. The cumulative tick carries each tick forward over the time
it was live, in the style of the v3 oracle.

**Every swap is recorded**, including swaps that take no deposit (paused, below
`minEscrow`, or rounding to zero). Those swaps still move the price, and
skipping them would judge open receipts on a price path that never happened.

**The window is fixed**: exactly `K` seconds from the swap, however late
`settle()` is called. The hook keeps a ring buffer of observations per pool (at
most one per second, 1024 entries, more than `EXPIRY` seconds) and reads the
cumulative tick as it stood when the window closed. An average that ran on until
settlement would let whoever settles, the trader included, wait for a moment
when it happened to read benign.

## Settlement

Anyone can call `settle(id)`, or `settleBatch(ids)`, once the window has closed.

- Whoever settles receives `BOUNTY` of the deposit. A trader settling their own
  receipt gets the refund and the bounty, so self-settling costs them nothing.
- `settle` reverts on an unknown, already settled or not yet ready id.
  `settleBatch` skips such ids, so one bad id cannot take down the batch.
- A receipt left unsettled for `EXPIRY` defaults to the LPs.

**Settlement never fails because of a payment.** Paying a receipt calls out to
the beneficiary, the settler, the token and the pool, and any of them can fail:
a contract that rejects ETH, a blocklisted address, a pool with no liquidity in
range to donate to. The payment runs in its own call, with gas held back, and if
it reverts the receipt is paid with calls that cannot fail:

- the refund and the bounty are transferred as ERC-6909 claims on the
  PoolManager, redeemable for the token at any time (`PaidAsClaim`);
- the donation is queued in `pendingDonations[pool][currency]` and stays counted
  in `escrowed` (`DonationQueued`). Anyone can call `flushDonations(pool,
  currency)` once the pool has liquidity in range; it reverts, leaving the queue
  intact, while it still has none.

Whoever settles can push a receipt onto the claims path, for example by sending
too little gas for the token transfer. That costs the trader convenience, never
value, and earns the settler nothing extra.

## Parameters

Locked by `analysis/economics.py`. These live in
`contracts/src/Params.sol` and are mirrored in `analysis/config.py`.

| Name | Value | Meaning |
|---|---|---|
| Pool fee | match the pool's existing tier | Paid to LPs at swap time, never refundable |
| `ESCROW_FEE` | 25 bps | Held, then refunded or donated |
| `K` | 60 seconds | Settlement window |
| `THETA` | 20 ticks (about 20 bps) | Average post-swap drift threshold for calling a trade informed |
| `minEscrow` | per currency, owner set | Below this deposit, no escrow and no receipt |
| `EXPIRY` | 10x `K` | After this, unsettled escrow defaults to LPs |
| `BOUNTY` | 200 bps of escrow | Paid to whoever calls settle |

The pool fee is not a free parameter. Set it to whatever the pool already
charges and the escrow becomes a pure surcharge on informed flow: no ordinary
trader pays more than they do today, and the LP gain comes entirely from
arbitrage. Setting it below the current tier means cutting the fee on the ~97%
of volume that is benign, which loses LPs money at constant volume no matter how
good the classifier is.

The refund is always exactly what was escrowed for that swap, less the bounty,
so it is capped by construction.

`K` and `THETA` were chosen by `analysis/economics.py`, on economics rather
than hit rate. The number that decides it is what a trade carrying no
information expects to pay on top of the base fee: it still trips the threshold
at the null rate, and pays the escrow when it does.

| Window | Theta | Flags | Uninformed pays | LP revenue |
|---|---|---|---|---|
| 120s | 10 bps | 13.8% | +2.95 bps | +94% |
| **60s** | **20 bps** | **3.2%** | **+0.71 bps** | **+32.7%** |
| 60s | 40 bps | 1.0% | +0.26 bps | +18.7% |

120s/10bps looks better on revenue and is not defensible: on a 5 bps base fee it
makes an ordinary trader 59% worse off, which is the opposite of what the hook
claims to do. 60s/20bps keeps that cost under a basis point while still moving a
third of base-fee revenue to LPs.

The escrow recovers about 43% of what informed flow captured at this setting.
Charging the full 58 bps that would recover 100% also doubles what benign
traders pay, so the gap is deliberate.

## Beneficiary

Swaps arrive through routers, so the swap's `sender` is the router, not the
trader, and is never used as the refund address. The refund goes to the address
in a 32-byte `hookData`. With no `hookData`, a router the owner has marked
trusted (`setTrustedRouter`) is asked for the trader through
`IMsgSender.msgSender()`, which the v4 periphery routers implement. Any other
swap that would take a deposit reverts with `MissingBeneficiary`, and a zero
address reverts with `InvalidBeneficiary`. A swap that takes no deposit needs no
beneficiary. Explicit `hookData` wins over a trusted router.

## Invariants

The test suite has to hold these:

- `escrowed[currency]` equals the hook's ERC-6909 claims in that currency
- `escrowed[currency]` equals the deposits on open receipts plus queued
  donations in that currency, counted from the receipts themselves
- a receipt settles at most once, and only a receipt that was issued
- every receipt has a settlement path, including after expiry, with no
  liquidity in range, and whatever the recipients or the token do
- refund never exceeds what was escrowed for that swap
- the hook never touches the pool fee
- trades after a receipt's window closes never change its verdict

## Known limitations

- **Donations can be captured by just-in-time liquidity.** `donate()` pays
  whoever is in range at the moment of settlement, not the LPs who were exposed
  to the informed trade. Someone can add a large narrow position, settle an
  informed receipt, and remove it in one transaction, collecting most of the
  donation and the bounty. This is a property of `donate()` in v4 generally.
  The likely direction is to release donations in small amounts on later swaps,
  so that collecting them means staying in range through real trading; that
  changes the economics and has to be checked in `analysis/` first.
- **Classification error.** This is statistical, not exact. The measured error
  rate is published rather than hidden (see below).
- **Manipulation.** Flipping a verdict means holding the pool's average price
  across the whole window. `test_lateManipulationCannotBuyBackTheVerdict` shows a
  40x counter-trade near the end of the window failing to flip one. It does not
  yet prove manipulation is uneconomic in general.
- **Admin.** A single owner, transferred in one step, with no timelock.

## Analysis gate

The first sweep compared execution-relative markout with a shuffled null and
showed a negative lift. That comparison is mechanically biased: execution
price includes the swap fee and own price impact, while the null does not. The
gate therefore decomposes markout into execution drag and post-swap drift, and
compares drift with the null. On the captured 26,209-swap fixture, the locked
120-second/10-bps cell has 13.79% real right-tail observations versus 12.00% in
the null (+1.79 percentage points). The complete distributions are in
`analysis/out/gate.json`; this is evidence of a weak but positive direction
signal, not a claim of exact informed-trader labeling.

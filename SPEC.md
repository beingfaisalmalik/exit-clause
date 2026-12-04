# Exit Clause: specification

What the two contracts promise, in enough detail to check the code against. Section numbers are
referred to from tests. Where this document and the code disagree, that is a bug; tell me which.

## 1. Parts

| Part | Where | Role |
|---|---|---|
| `ExitClauseGuard` | destination chain (Base Sepolia in the deployment) | Holds vault shares for depositors. Callback recipient. No owner, no upgrade path. |
| `ExitClauseReactive` | Reactive Network (Lasna) | Watches timelocks and vaults, decides, requests callbacks. Has an owner whose only power is `sweep`, which withdraws the contract's own lREACT balance. The owner cannot touch a position. |
| `QueuedCalls` | library inside the reactive contract | Pure functions that read a queued call. |

`setGuard` can be called once, by the deployer; after that the pairing is fixed. The guard's
reactive contract is fixed in its constructor.

## 2. Positions

A position is `(owner, vault, shares, govChainId, timelock, policy)` with a status: Active, Exited
or Disarmed.

- `arm(vault, assets, govChainId, timelock, policy)` takes `assets` of the vault's asset from the
  caller, deposits them, and keeps the shares. `armShares` takes existing shares instead. Both
  need `msg.value >= ARM_FEE`; all of it is added to the guard's callback reserve.
- `policy` is a non-zero combination of the bits in section 3; anything else reverts. A policy
  with a queued trigger needs a timelock address.
- `withdraw(id)` redeems to the owner. `disarm(id)` hands the shares themselves back. Only the
  owner can call either, and neither depends on Reactive Network.
- The guard never sends shares or assets anywhere but the position's owner (fuzzed:
  `testFuzz_fundsOnlyEverReachTheOwner`).

`govChainId` and `timelock` are whatever the depositor says. A depositor who names the wrong
timelock is simply never triggered by queue events; nobody else is affected.

## 3. Triggers

| Bit | Name | Fires when |
|---|---|---|
| 1 | `UPGRADE_QUEUED` | the timelock queues `upgradeTo`, `upgradeToAndCall` on the vault, or `upgrade`, `upgradeAndCall` on a ProxyAdmin with the vault as first argument |
| 2 | `OWNER_CHANGE_QUEUED` | the timelock queues `transferOwnership`, `renounceOwnership`, `grantRole`, `changeAdmin` on the vault, or `changeProxyAdmin` for it |
| 4 | `OTHER_CALL_QUEUED` | the timelock queues any other call that reaches the vault |
| 32 | `TIMELOCK_CHANGE_QUEUED` | the timelock queues any call on itself |
| 8 | `UPGRADED` | the vault emits ERC-1967 `Upgraded(address)` |
| 16 | `OWNER_CHANGED` | the vault emits `OwnershipTransferred(address,address)` |

A queued event produces exactly one reason per vault. A position is closed only if its policy
contains that reason.

## 4. Events the reactive contract subscribes to

| Chain | Contract | Event | Subscribed while |
|---|---|---|---|
| destination | the guard | `Armed`, `Exited`, `ExitQueued`, `Disarmed`, `ExitFailed`, `ExitSkipped` | always |
| Reactive Network | itself | `BacklogLeft(uint256)` | always |
| destination | each vault | `Upgraded`, `OwnershipTransferred` | at least one position in that vault is open |
| `govChainId` | each timelock | `CallScheduled` (OpenZeppelin), `QueueTransaction` (Compound-style) | at least one open position names that timelock |

Subscriptions are opened by the first position and closed by the last. A failed `subscribe` call
emits `SubscriptionFailed` and does not revert.

## 5. Reading a queued call

Given the timelock `T`, the queued `target` and `callData`:

1. `target == T`: reason 32 for every vault with an open position that names `T` (section 7).
2. Otherwise resolve, at most four levels deep:
   - `target` is a watched vault of `T`: reason by selector (section 3). Route 1.
   - `callData` is a ProxyAdmin call and its first argument is a watched vault: route 2.
   - `callData` is a bridge call (`depositTransaction`, `sendMessage(address,bytes,uint32)`,
     `createRetryableTicket`, `unsafeCreateRetryableTicket`, `sendMessageToChild`): take the
     contract it calls on the other chain and the nested call, and resolve again. Route 3.
3. If nothing resolved: the first 4,096 bytes of `callData` are read as 32-byte words at every
   4-byte step after the selector (so arguments of nested calls line up too). A word whose upper
   12 bytes are zero and which is not a small number is looked up among `T`'s vaults: at most 32
   lookups, at most 3 vaults. Each vault found is tripped with the strongest reason any selector
   in the call suggests (upgrade over owner change over other). Route 4.
4. Otherwise the event is ignored.

For `QueueTransaction` the function is taken from the `signature` string when it is not empty,
else from the first four bytes of `data`.

Malformed data never reverts: decoding is done through an external call to itself wrapped in
`try`, and every offset is bounds-checked (fuzzed: `testFuzz_anyQueuedCall_neverReverts`,
`testFuzz_bytesArg_neverReverts`, `testFuzz_bytesArg_matchesAbiDecode`,
`testFuzz_bridgedCallIsFoundWhateverSurroundsIt`).

## 6. From decision to exit

1. A decision is recorded as a *trip* on the vault: `(reason, ref, originTx, cursor)`, and the
   vault joins the backlog. The same log delivered twice records one trip.
2. `_work` takes vaults from the backlog and, for each trip, walks the vault's positions from the
   cursor: at most 40 slots per step and at most 5 matching positions per callback.
3. A callback `exit(reactive, ids, reason, ref, originTx)` is requested on the guard with
   `250,000 + 150,000 × ids.length` gas. The positions become Pending.
4. The guard, per position, in this order:
   - not Active: `ExitSkipped(…, 1)`;
   - reason not in policy: `ExitSkipped(…, 2)`;
   - queued reason and the timelock is on the guard's chain and the operation is no longer
     pending (`isOperationPending`, else `queuedTransactions`): `ExitSkipped(…, 3)`;
   - `vault.redeem(shares, owner, guard)` succeeds: `Exited`;
   - else `requestRedeem(shares, owner, guard)` (ERC-7540) succeeds **and** the guard's share
     balance fell by exactly `shares`: `ExitQueued`;
   - else `ExitFailed`. The position is unchanged.
5. The reactive contract hears the answer. `Exited`, `ExitQueued`, `Disarmed`: the watch closes.
   `ExitFailed`, `ExitSkipped`: the watch re-opens and a later event can try again.
6. If positions remain for a trip, the next batch is requested from the reaction to the previous
   answer.

A callback is accepted only from Reactive Network's callback proxy and only when the reactive
contract address the network stamps into the first argument is this project's. One position's
failure never reverts the batch.

## 7. Gas

A reactive transaction has 900,000 gas. No loop in `react()` is unbounded:

| Loop | Bound |
|---|---|
| positions scanned per step | 40, and stops when less than `DRAIN_GAS` (450,000) remains before a step |
| positions per callback | 5 |
| nested calls followed | 4 |
| calldata scanned for addresses | 4,096 bytes, 32 lookups, 3 vaults |
| vaults tripped by a timelock change | one at a time, each only while more than `TRIP_GAS` (220,000) remains |
| callback requests | only while more than `REQUEST_RESERVE` (330,000) remains |

When work is left over, the contract emits `BacklogLeft`. It is subscribed to that event, so the
network calls it again with a fresh allowance. `poke()` does the same by hand and is open to
anyone. Tests in `test/Routes.t.sol` (`test_gas_*`) run the worst cases with 900,000 gas and cold
storage, against a mock system contract that is more expensive than the real one.

## 8. When things go wrong

| What | Result |
|---|---|
| Callback never arrives | Positions stay Pending. After 120 s anyone may call `retry(id)`, which requests the same exit again. |
| Callback arrives twice | Second time: `ExitSkipped(…, 1)`. |
| Vault refuses `redeem` | ERC-7540 request, else `ExitFailed`; position intact; watch re-opens. |
| Operation cancelled before the callback lands | `ExitSkipped(…, 3)` when the timelock is on the guard's chain. When it is on another chain the guard cannot ask, and the position exits to its owner. |
| Reactive contract out of lREACT | Reactions stop until someone funds it and calls `coverDebt()`. Positions are safe; owners can `withdraw`. Assume events emitted meanwhile are missed. |
| Guard's callback reserve empty | Callbacks stop until `fundReserve()`; same consequences. |
| A log the contract does not understand | Ignored. `react()` does not revert. |
| Someone else's reactive contract calls `exit` | Reverts in the guard (`CallbackNotAuthorized`). Seen on chain: [`0xde391c00…`](https://sepolia.basescan.org/tx/0xde391c009497213e11132ba7c1d3f2f020de764a90a77a2c222d619242ada225). |

## 9. What is not promised

- That the vault pays. An exit is the vault's own `redeem`; fees, slippage, queues and locks are
  the vault's.
- That a call hidden inside a wrapper is recognised when the vault's address does not appear in it.
- That a cross-chain queue event still stands when the callback lands (section 8).
- Anything on mainnet. Nothing here is audited.

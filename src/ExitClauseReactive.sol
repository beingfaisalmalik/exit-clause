// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {ExitReasons} from "./ExitReasons.sol";
import {QueuedCalls} from "./QueuedCalls.sol";

/// @title Exit Clause reactive contract: watches a vault's admin events and orders exits.
/// @notice Lives on Reactive Network. It mirrors every armed position from the guard's events,
///         subscribes to each watched vault and timelock only while someone is watching it, decodes
///         what the admins are doing, applies each depositor's policy, and requests the exit callback.
/// @dev Event flow:
///      guard `Armed`                  -> open a watch, subscribe to the vault and its timelock
///      timelock `CallScheduled`       -> (OpenZeppelin) classify the queued call, trip the vaults it affects
///      timelock `QueueTransaction`    -> (Compound-style) the same
///                                        The timelock may live on a different chain from the vault.
///      vault `Upgraded`               -> trip the vault
///      vault `OwnershipTransferred`   -> trip the vault
///      guard `Exited` / `ExitQueued` / `Disarmed` -> close the watch, unsubscribe when the last watcher leaves
///      guard `ExitFailed` / `ExitSkipped` -> re-open the watch so a later event can try again
///      its own `BacklogLeft`          -> carry on with exits that did not fit in the previous transaction
contract ExitClauseReactive is AbstractReactive {
    // ------------------------------------------------------------ watched events

    /// @dev ERC-1967 `Upgraded(address indexed implementation)`.
    uint256 private constant UPGRADED_TOPIC = 0xbc7cd75a20ee27fd9adebab32041f755214dbc6bffa90cc0225b39da2e5c2d3b;
    /// @dev `OwnershipTransferred(address indexed previousOwner, address indexed newOwner)`.
    uint256 private constant OWNERSHIP_TOPIC = 0x8be0079c531659141344cd1fd0a4f28419497f9722a3daafe3b4186f6b6457e0;
    /// @dev OpenZeppelin TimelockController `CallScheduled(bytes32 indexed id, uint256 indexed index,
    ///      address target, uint256 value, bytes data, bytes32 predecessor, uint256 delay)`.
    uint256 private constant CALL_SCHEDULED_TOPIC = 0x4cf4410cc57040e44862ef0f45f3dd5a5e02db8eb8add648d4b0e236f1d07dca;
    /// @dev Compound-style Timelock `QueueTransaction(bytes32 indexed txHash, address indexed target,
    ///      uint256 value, string signature, bytes data, uint256 eta)`.
    uint256 private constant QUEUE_TRANSACTION_TOPIC =
        0x76e2796dc3a81d57b0e8504b647febcbeeb5f4af818e164f11eef8131a6a763f;

    // Guard events (see ExitClauseGuard).
    uint256 private constant ARMED_TOPIC =
        uint256(keccak256("Armed(uint256,address,address,uint256,address,uint8,uint256)"));
    uint256 private constant EXITED_TOPIC = uint256(keccak256("Exited(uint256,address,uint256,uint8,bytes32,bytes32)"));
    uint256 private constant EXIT_QUEUED_TOPIC =
        uint256(keccak256("ExitQueued(uint256,address,uint256,uint8,bytes32,bytes32,uint256)"));
    uint256 private constant DISARMED_TOPIC = uint256(keccak256("Disarmed(uint256,address,uint256)"));
    uint256 private constant EXIT_FAILED_TOPIC = uint256(keccak256("ExitFailed(uint256,uint8,bytes32)"));
    uint256 private constant EXIT_SKIPPED_TOPIC = uint256(keccak256("ExitSkipped(uint256,uint8,uint8)"));

    uint256 private constant BACKLOG_TOPIC = uint256(keccak256("BacklogLeft(uint256)"));

    // ------------------------------------------------------------ limits

    /// @notice Positions closed by one callback.
    uint256 public constant MAX_BATCH = 5;
    /// @notice Watch slots examined by one reactive transaction.
    uint256 public constant MAX_SCAN = 40;
    /// @notice Seconds after which an undelivered exit request may be sent again.
    uint256 public constant RETRY_AFTER = 120;
    /// @notice Vaults one queued call can trip when they are found by address inside a wrapper the
    ///         contract cannot decode. (A change to the timelock itself has no such limit.)
    uint256 public constant MAX_VAULTS_PER_EVENT = 3;
    /// @notice Gas that must be left in a reactive transaction to record one more trip.
    uint256 public constant TRIP_GAS = 220_000;
    /// @notice Address-like words looked up when searching an unknown wrapper for a vault.
    uint256 public constant MAX_LOOKUPS = 32;
    /// @notice Gas that must be left in a reactive transaction to start emptying one more vault.
    ///         Vaults that do not fit wait in the backlog for the next reactive transaction.
    uint256 public constant DRAIN_GAS = 450_000;
    /// @notice Gas kept back while scanning, so that the callback request itself always fits.
    uint256 public constant REQUEST_RESERVE = 330_000;
    uint64 private constant CALLBACK_BASE_GAS = 250_000;
    uint64 private constant CALLBACK_GAS_PER_POSITION = 150_000;

    // ------------------------------------------------------------ state

    uint8 private constant NONE = 0;
    uint8 private constant ACTIVE = 1;
    uint8 private constant PENDING = 2; // exit requested, waiting for the guard's answer

    /// @dev Mirror of one guard position.
    struct Watch {
        address vault;
        uint64 govChainId;
        uint8 policy;
        uint8 status;
        address timelock;
        uint32 slot; // index in the vault's slot list
        uint40 requestedAt; // when the exit was last requested
        uint24 trip; // trip the exit was requested for
    }

    /// @dev One admin event that should close matching positions of a vault.
    struct Trip {
        uint8 reason;
        uint32 cursor; // next slot to examine
        uint32 end; // slots armed after the event are not affected
        uint120 source; // which timelock queued it (see `_sourceOf`), zero for the vault's own events
        bytes32 ref; // operation id, new implementation or new owner
        bytes32 originTx;
    }

    struct VaultState {
        uint256[] slots; // position ids, zero once closed
        Trip[] trips;
        uint32 live; // open watches
        uint32 base; // first slot that can still hold an open watch
        uint32 head; // first trip that is not fully processed
        bool queued; // waiting in the backlog
    }

    /// @dev A change a timelock queued to its own rules, still to be spread over the vaults behind it.
    struct Fanout {
        bytes32 logKey;
        bytes32 ref;
        bytes32 originTx;
        uint64 chainId;
        address timelock;
        uint32 left; // vaults of the timelock's list not yet tripped
    }

    /// @dev What is watched through one timelock.
    struct TimelockState {
        uint32 watchers; // open watches that named this timelock
        address[] vaults; // vaults those watches are in
        mapping(address vault => uint256) watchersOf;
    }

    address public immutable owner;
    uint256 public immutable guardChainId;
    address public guard;

    mapping(uint256 id => Watch) private _watches;
    mapping(address vault => VaultState) private _vaults;
    mapping(bytes32 timelockKey => TimelockState) private _timelocks;
    mapping(bytes32 logKey => bool) private _seen;
    /// @dev Vaults with a trip that has not been started yet.
    address[] private _backlog;
    Fanout[] private _fanouts;
    uint256 private _fanoutHead;

    // ------------------------------------------------------------ events

    event GuardSet(uint256 indexed chainId, address indexed guard);
    event WatchOpened(uint256 indexed id, address indexed vault, address timelock, uint8 policy);
    event WatchClosed(uint256 indexed id, address indexed vault);
    event WatchReopened(uint256 indexed id, address indexed vault);
    event VaultSubscribed(uint256 indexed chainId, address indexed vault);
    event VaultUnsubscribed(uint256 indexed chainId, address indexed vault);
    event TimelockSubscribed(uint256 indexed chainId, address indexed timelock);
    event TimelockUnsubscribed(uint256 indexed chainId, address indexed timelock);
    /// @notice Reactive Network refused a subscription (for example an unsupported chain).
    event SubscriptionFailed(uint256 indexed chainId, address indexed target, uint256 topic0);
    /// @notice An admin event matched a watched vault.
    /// @param route How the vault was found in the queued call (`QueuedCalls.ROUTE_*`), zero for the
    ///        vault's own events.
    event Tripped(address indexed vault, uint8 reason, bytes32 ref, bytes32 originTx, uint256 trip, uint8 route);
    /// @notice A reactive transaction ended with work left: vaults waiting for their exits to be
    ///         requested, or timelock changes not yet spread over every vault.
    event BacklogLeft(uint256 waiting);
    /// @notice An exit callback was requested for these positions.
    event ExitRequested(address indexed vault, uint256 trip, uint8 reason, uint256[] ids);

    error NotOwner();
    error GuardAlreadySet();
    error NothingToRetry();

    /// @param guardChainId_ Chain the guard and the vaults live on.
    constructor(uint256 guardChainId_) payable {
        owner = msg.sender;
        guardChainId = guardChainId_;
        // Its own `BacklogLeft` event, on Reactive Network itself: how it asks for another turn.
        _subscribe(block.chainid, address(this), BACKLOG_TOPIC);
    }

    /// @notice Bind the guard and start listening to it. Callable once: the guard needs this
    ///         contract's address at construction, so it is deployed second.
    function setGuard(address guard_) external {
        if (msg.sender != owner) revert NotOwner();
        if (guard != address(0)) revert GuardAlreadySet();
        guard = guard_;
        SYSTEM.subscribe(guardChainId, guard_, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit GuardSet(guardChainId, guard_);
    }

    // ------------------------------------------------------------ react

    /// @inheritdoc IReactive
    /// @dev Never reverts on an unexpected log: a reverted reaction is still billed.
    function react(LogRecord calldata log_) external onlySystem {
        if (log_.contractAddress == address(this) && log_.chainId == block.chainid) {
            // Its own `BacklogLeft`: nothing to record, just carry on below with a fresh gas allowance.
        } else if (log_.chainId == guardChainId && log_.contractAddress == guard) {
            _onGuardEvent(log_);
        } else if (log_.topic0 == CALL_SCHEDULED_TOPIC) {
            _onCallScheduled(log_);
        } else if (log_.topic0 == QUEUE_TRANSACTION_TOPIC) {
            _onQueueTransaction(log_);
        } else if (log_.chainId == guardChainId && _vaults[log_.contractAddress].live > 0) {
            if (log_.topic0 == UPGRADED_TOPIC && log_.opCode == 2) {
                _trip(
                    _logKey(log_),
                    bytes32(log_.txHash),
                    log_.contractAddress,
                    ExitReasons.UPGRADED,
                    bytes32(log_.topic1),
                    0,
                    address(0),
                    0
                );
            } else if (log_.topic0 == OWNERSHIP_TOPIC && log_.opCode == 3) {
                _trip(
                    _logKey(log_),
                    bytes32(log_.txHash),
                    log_.contractAddress,
                    ExitReasons.OWNER_CHANGED,
                    bytes32(log_.topic2),
                    0,
                    address(0),
                    0
                );
            }
        }
        _work();
    }

    // ------------------------------------------------------------ guard events

    function _onGuardEvent(LogRecord calldata log_) private {
        uint256 id = log_.topic1;
        uint256 topic = log_.topic0;

        if (topic == ARMED_TOPIC) {
            if (log_.opCode != 4 || log_.data.length != 128) return;
            (uint256 govChainId, address timelock, uint8 policy,) =
                abi.decode(log_.data, (uint256, address, uint8, uint256));
            _open(id, address(uint160(log_.topic3)), uint64(govChainId), timelock, policy);
            return;
        }

        address vault = _watches[id].vault;
        if (vault == address(0)) return; // unknown or already closed

        if (topic == EXITED_TOPIC || topic == EXIT_QUEUED_TOPIC || topic == DISARMED_TOPIC) {
            _close(id);
        } else if (topic == EXIT_FAILED_TOPIC) {
            _reopen(id);
        } else if (topic == EXIT_SKIPPED_TOPIC && log_.data.length == 64) {
            (, uint8 why) = abi.decode(log_.data, (uint8, uint8));
            if (why == ExitReasons.SKIP_NOT_ACTIVE) _close(id);
            else _reopen(id);
        }
        // Each answer from the guard moves the vault's queue forward by one batch.
        _enqueue(vault);
    }

    function _open(uint256 id, address vault, uint64 govChainId, address timelock, uint8 policy) private {
        if (id == 0 || vault == address(0) || _watches[id].status != NONE) return;

        VaultState storage s = _vaults[vault];
        _watches[id] = Watch({
            vault: vault,
            govChainId: govChainId,
            policy: policy,
            status: ACTIVE,
            timelock: timelock,
            slot: uint32(s.slots.length),
            requestedAt: 0,
            trip: 0
        });
        s.slots.push(id);

        if (s.live++ == 0) {
            _subscribe(guardChainId, vault, UPGRADED_TOPIC);
            _subscribe(guardChainId, vault, OWNERSHIP_TOPIC);
            emit VaultSubscribed(guardChainId, vault);
        }
        if (timelock != address(0)) {
            TimelockState storage t = _timelocks[_timelockKey(govChainId, timelock)];
            if (t.watchers++ == 0) {
                _subscribe(govChainId, timelock, CALL_SCHEDULED_TOPIC);
                _subscribe(govChainId, timelock, QUEUE_TRANSACTION_TOPIC);
                emit TimelockSubscribed(govChainId, timelock);
            }
            if (t.watchersOf[vault]++ == 0) t.vaults.push(vault);
        }
        emit WatchOpened(id, vault, timelock, policy);
    }

    function _close(uint256 id) private {
        Watch storage w = _watches[id];
        if (w.status == NONE) return;
        address vault = w.vault;
        address timelock = w.timelock;
        uint64 govChainId = w.govChainId;

        VaultState storage s = _vaults[vault];
        s.slots[w.slot] = 0;
        delete _watches[id];

        if (--s.live == 0) {
            // Nothing left to protect: skip the old slots and trips, stop paying for the vault's events.
            s.base = uint32(s.slots.length);
            s.head = uint32(s.trips.length);
            _unsubscribe(guardChainId, vault, UPGRADED_TOPIC);
            _unsubscribe(guardChainId, vault, OWNERSHIP_TOPIC);
            emit VaultUnsubscribed(guardChainId, vault);
        }
        if (timelock != address(0)) {
            TimelockState storage t = _timelocks[_timelockKey(govChainId, timelock)];
            if (--t.watchersOf[vault] == 0) _forget(t.vaults, vault);
            if (--t.watchers == 0) {
                _unsubscribe(govChainId, timelock, CALL_SCHEDULED_TOPIC);
                _unsubscribe(govChainId, timelock, QUEUE_TRANSACTION_TOPIC);
                emit TimelockUnsubscribed(govChainId, timelock);
            }
        }
        emit WatchClosed(id, vault);
    }

    function _reopen(uint256 id) private {
        Watch storage w = _watches[id];
        if (w.status != PENDING) return;
        w.status = ACTIVE;
        emit WatchReopened(id, w.vault);
    }

    // ------------------------------------------------------------ timelock events

    function _onCallScheduled(LogRecord calldata log_) private {
        if (log_.opCode != 3) return;
        // Decoded through an external call so that malformed data from an arbitrary contract
        // cannot make this reaction revert.
        try this.decodeCallScheduled(log_.data) returns (address target, bytes memory callData) {
            _onQueued(log_, target, callData, bytes32(log_.topic1));
        } catch {}
    }

    function _onQueueTransaction(LogRecord calldata log_) private {
        if (log_.opCode != 3) return;
        try this.decodeQueueTransaction(log_.data) returns (bytes memory callData) {
            _onQueued(log_, address(uint160(log_.topic2)), callData, bytes32(log_.topic1));
        } catch {}
    }

    /// @dev `data` of an OpenZeppelin `CallScheduled` event.
    function decodeCallScheduled(bytes calldata data) external pure returns (address target, bytes memory callData) {
        (target,, callData,,) = abi.decode(data, (address, uint256, bytes, bytes32, uint256));
    }

    /// @dev `data` of a Compound-style `QueueTransaction` event. Those timelocks may carry the
    ///      function as a signature string with only the arguments in `data`.
    function decodeQueueTransaction(bytes calldata data) external pure returns (bytes memory callData) {
        (, string memory signature, bytes memory args,) = abi.decode(data, (uint256, string, bytes, uint256));
        if (bytes(signature).length == 0) return args;
        return abi.encodePacked(bytes4(keccak256(bytes(signature))), args);
    }

    /// @dev A timelock queued `callData` for `target`. Find every watched vault it concerns.
    function _onQueued(LogRecord calldata log_, address target, bytes memory callData, bytes32 ref) private {
        uint64 chain = uint64(log_.chainId);
        address timelock = log_.contractAddress;
        TimelockState storage t = _timelocks[_timelockKey(chain, timelock)];
        if (t.watchers == 0) return;

        // 1. The timelock is changing its own rules (a shorter delay, a new proposer). That concerns
        //    every vault watched through it, however many there are: note it once here and let
        //    `_work` spread it over the vaults, across as many reactive transactions as it takes.
        if (target == timelock) {
            _fanouts.push(
                Fanout({
                    logKey: _logKey(log_),
                    ref: ref,
                    originTx: bytes32(log_.txHash),
                    chainId: chain,
                    timelock: timelock,
                    left: uint32(t.vaults.length)
                })
            );
            return;
        }

        // 2. Follow the call to the contract it finally reaches: directly, through a ProxyAdmin,
        //    or across a bridge to another chain.
        (address vault, uint8 reason, uint8 route) = _resolve(t, target, callData);
        if (reason != 0) {
            _trip(_logKey(log_), bytes32(log_.txHash), vault, reason, ref, chain, timelock, route);
            return;
        }

        // 3. Calls wrapped in a way this contract does not know (governance executors, multisends):
        //    trip any vault watched through this timelock whose address appears in the call.
        (address[] memory mentioned, uint256 found) = _mentions(t, callData);
        if (found == 0) return;
        reason = QueuedCalls.strongestKind(callData);
        for (uint256 i = 0; i < found && gasleft() > TRIP_GAS; ++i) {
            _trip(
                _logKey(log_),
                bytes32(log_.txHash),
                mentioned[i],
                reason,
                ref,
                chain,
                timelock,
                QueuedCalls.ROUTE_MENTION
            );
        }
    }

    /// @dev Follows a queued call through ProxyAdmins and bridges until it reaches a vault watched
    ///      through this timelock.
    function _resolve(TimelockState storage t, address target, bytes memory callData)
        private
        view
        returns (address, uint8, uint8)
    {
        uint8 route = QueuedCalls.ROUTE_DIRECT;
        for (uint256 depth = 0; depth < QueuedCalls.MAX_DEPTH; ++depth) {
            bytes4 selector = QueuedCalls.selector(callData);
            if (t.watchersOf[target] > 0) return (target, QueuedCalls.kindOf(selector), route);

            address first = QueuedCalls.firstArg(callData);
            uint8 adminKind = QueuedCalls.proxyAdminKind(selector);
            if (adminKind != 0) {
                if (t.watchersOf[first] > 0) return (first, adminKind, QueuedCalls.ROUTE_PROXY_ADMIN);
                break;
            }
            uint256 slot = QueuedCalls.bridgePayloadSlot(selector);
            if (slot == 0) break;
            // A bridge call: the first argument is the contract called on the other chain.
            target = first;
            callData = QueuedCalls.bytesArg(callData, slot);
            route = QueuedCalls.ROUTE_BRIDGE;
        }
        return (address(0), 0, 0);
    }

    /// @dev Vaults watched through this timelock whose address appears as an argument anywhere in
    ///      `callData`.
    function _mentions(TimelockState storage t, bytes memory callData)
        private
        view
        returns (address[] memory vaults, uint256 found)
    {
        vaults = new address[](MAX_VAULTS_PER_EVENT);
        uint256 end = callData.length < QueuedCalls.MAX_SCAN_BYTES ? callData.length : QueuedCalls.MAX_SCAN_BYTES;
        uint256 lookups;
        // Arguments sit on 32-byte boundaries after a 4-byte selector, and every level of nesting
        // shifts them by another 4 bytes, so a step of 4 visits every argument at any depth.
        for (uint256 i = 4; i + 32 <= end && found < MAX_VAULTS_PER_EVENT && lookups < MAX_LOOKUPS; i += 4) {
            uint256 word;
            assembly ("memory-safe") {
                word := mload(add(add(callData, 32), i))
            }
            // An address argument: twelve zero bytes, then twenty bytes that are not a small number.
            if (word >> 160 != 0 || word >> 96 == 0) continue;
            address candidate = address(uint160(word));
            ++lookups;
            if (t.watchersOf[candidate] == 0) continue;
            bool repeated;
            for (uint256 j = 0; j < found; ++j) {
                if (vaults[j] == candidate) repeated = true;
            }
            if (!repeated) vaults[found++] = candidate;
        }
    }

    // ------------------------------------------------------------ trips

    function _trip(
        bytes32 logKey,
        bytes32 originTx,
        address vault,
        uint8 reason,
        bytes32 ref,
        uint64 govChainId,
        address timelock,
        uint8 route
    ) private {
        // The network may deliver a log more than once.
        bytes32 key = keccak256(abi.encode(logKey, vault));
        if (_seen[key]) return;
        _seen[key] = true;

        VaultState storage s = _vaults[vault];
        if (s.live == 0) return;

        s.trips
            .push(
                Trip({
                    reason: reason,
                    cursor: s.base,
                    end: uint32(s.slots.length),
                    source: timelock == address(0) ? 0 : _sourceOf(govChainId, timelock),
                    ref: ref,
                    originTx: originTx
                })
            );
        emit Tripped(vault, reason, ref, originTx, s.trips.length - 1, route);
        _enqueue(vault);
    }

    /// @dev Identifies one log of one transaction on one chain.
    function _logKey(LogRecord calldata log_) private pure returns (bytes32) {
        return keccak256(abi.encode(log_.chainId, log_.txHash, log_.logIndex));
    }

    /// @dev Trips one more vault for the oldest unfinished timelock change.
    ///      Walks the timelock's vault list from the end, so that vaults leaving the list meanwhile
    ///      (swap-and-pop) can at worst be visited twice, which `_seen` makes harmless, never skipped.
    function _fanoutStep() private {
        Fanout storage f = _fanouts[_fanoutHead];
        address[] storage list = _timelocks[_timelockKey(f.chainId, f.timelock)].vaults;
        uint256 left = f.left < list.length ? f.left : list.length;
        if (left == 0) {
            ++_fanoutHead;
            return;
        }
        f.left = uint32(--left);
        _trip(
            f.logKey,
            f.originTx,
            list[left],
            ExitReasons.TIMELOCK_CHANGE_QUEUED,
            f.ref,
            f.chainId,
            f.timelock,
            QueuedCalls.ROUTE_TIMELOCK
        );
        if (left == 0) ++_fanoutHead;
    }

    function _enqueue(address vault) private {
        VaultState storage s = _vaults[vault];
        if (s.queued || s.head >= s.trips.length) return;
        s.queued = true;
        _backlog.push(vault);
    }

    /// @dev Does as much outstanding work as this transaction has gas for: first the exits of
    ///      vaults already tripped, one batch each, then spreading timelock changes over more vaults.
    function _work() private {
        while (_backlog.length > 0 && gasleft() > DRAIN_GAS) {
            address vault = _backlog[_backlog.length - 1];
            _backlog.pop();
            _vaults[vault].queued = false;
            _drain(vault);
        }
        while (_fanoutHead < _fanouts.length && gasleft() > TRIP_GAS) {
            _fanoutStep();
        }
        // Out of gas allowance with work left. The contract is subscribed to this event, so the
        // network calls `react` again and the work continues without anyone's help.
        uint256 waiting = _backlog.length + (_fanouts.length - _fanoutHead);
        if (waiting > 0) emit BacklogLeft(waiting);
    }

    /// @dev Sends the next batch of exits for the vault. The guard's answer brings the vault back
    ///      here for the batch after that.
    function _drain(address vault) private {
        VaultState storage s = _vaults[vault];
        uint256 scanned;

        while (s.head < s.trips.length && scanned < MAX_SCAN && gasleft() > REQUEST_RESERVE) {
            Trip storage t = s.trips[s.head];
            uint256[] memory batch = new uint256[](MAX_BATCH);
            uint256 n;
            uint256 cursor = t.cursor;
            uint256 end = t.end;
            bool queued = (t.reason & ExitReasons.QUEUED_MASK) != 0;

            while (cursor < end && n < MAX_BATCH && scanned < MAX_SCAN && gasleft() > REQUEST_RESERVE) {
                uint256 id = s.slots[cursor];
                ++cursor;
                ++scanned;
                if (id == 0) continue;

                Watch storage w = _watches[id];
                if (w.status != ACTIVE || (w.policy & t.reason) == 0) continue;
                // A queued call only concerns positions that named the timelock it was queued in.
                if (queued && _sourceOf(w.govChainId, w.timelock) != t.source) continue;

                w.status = PENDING;
                w.requestedAt = uint40(block.timestamp);
                w.trip = uint24(s.head);
                batch[n++] = id;
            }
            t.cursor = uint32(cursor);

            if (n > 0) {
                assembly ("memory-safe") {
                    mstore(batch, n)
                }
                _requestExit(vault, s.head, t, batch);
                return;
            }
            if (cursor >= end) ++s.head;
        }
        // Ran out of scanning budget (slots or gas) with work left: come back in the next reactive transaction.
        if (s.head < s.trips.length) _enqueue(vault);
    }

    function _requestExit(address vault, uint256 tripIndex, Trip storage t, uint256[] memory ids) private {
        // The first argument is a placeholder: Reactive Network overwrites it with this contract's address.
        bytes memory payload = abi.encodeWithSignature(
            "exit(address,uint256[],uint8,bytes32,bytes32)", address(0), ids, t.reason, t.ref, t.originTx
        );
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: guardChainId,
                recipient: guard,
                gasLimit: CALLBACK_BASE_GAS + CALLBACK_GAS_PER_POSITION * uint64(ids.length),
                payload: payload
            })
        );
        emit ExitRequested(vault, tripIndex, t.reason, ids);
    }

    // ------------------------------------------------------------ anyone

    /// @notice Ask again for an exit whose callback never arrived. Anyone can call this.
    function retry(uint256 id) external {
        Watch storage w = _watches[id];
        if (w.status != PENDING || block.timestamp < uint256(w.requestedAt) + RETRY_AFTER) revert NothingToRetry();
        w.requestedAt = uint40(block.timestamp);

        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        _requestExit(w.vault, w.trip, _vaults[w.vault].trips[w.trip], ids);
    }

    /// @notice Work through the backlog without waiting for the next event. Anyone can call this.
    function poke() external {
        _work();
    }

    /// @notice Settle any debt this contract owes Reactive Network from its own balance.
    function coverDebt() external {
        _coverDebt();
    }

    /// @notice Recover unspent funds (testnet housekeeping).
    function sweep(address payable to, uint256 amount) external {
        if (msg.sender != owner) revert NotOwner();
        (bool ok,) = to.call{value: amount}("");
        require(ok);
    }

    // ------------------------------------------------------------ views

    function watchOf(uint256 id) external view returns (Watch memory) {
        return _watches[id];
    }

    /// @return live Open watches on the vault.
    /// @return slots Positions ever armed on the vault while it was watched.
    /// @return trips Admin events recorded for the vault.
    /// @return head First trip that is not fully processed.
    function vaultState(address vault)
        external
        view
        returns (uint256 live, uint256 slots, uint256 trips, uint256 head)
    {
        VaultState storage s = _vaults[vault];
        return (s.live, s.slots.length, s.trips.length, s.head);
    }

    function tripOf(address vault, uint256 index) external view returns (Trip memory) {
        return _vaults[vault].trips[index];
    }

    /// @notice Open watches that named this timelock.
    function timelockWatchers(bytes32 key) external view returns (uint256) {
        return _timelocks[key].watchers;
    }

    /// @notice Vaults currently watched through a timelock.
    function timelockVaults(uint256 chainId, address timelock) external view returns (address[] memory) {
        return _timelocks[_timelockKey(uint64(chainId), timelock)].vaults;
    }

    /// @notice Vaults waiting for a reactive transaction with enough gas to start their exits.
    function backlog() external view returns (address[] memory) {
        return _backlog;
    }

    /// @notice Timelock changes not yet spread over every vault watched through that timelock.
    function pendingTimelockChanges() external view returns (uint256) {
        return _fanouts.length - _fanoutHead;
    }

    // ------------------------------------------------------------ internals

    function _timelockKey(uint64 chainId, address timelock) private pure returns (bytes32) {
        return keccak256(abi.encode(chainId, timelock));
    }

    /// @dev Short tag for a timelock, stored with each trip in place of its chain and address.
    function _sourceOf(uint64 chainId, address timelock) private pure returns (uint120) {
        return uint120(uint256(_timelockKey(chainId, timelock)));
    }

    function _forget(address[] storage list, address item) private {
        uint256 n = list.length;
        for (uint256 i = 0; i < n; ++i) {
            if (list[i] == item) {
                list[i] = list[n - 1];
                list.pop();
                return;
            }
        }
    }

    function _subscribe(uint256 chainId, address target, uint256 topic0) private {
        try SYSTEM.subscribe(chainId, target, topic0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE) {}
        catch {
            emit SubscriptionFailed(chainId, target, topic0);
        }
    }

    function _unsubscribe(uint256 chainId, address target, uint256 topic0) private {
        try SYSTEM.unsubscribe(chainId, target, topic0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE) {} catch {}
    }
}

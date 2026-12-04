// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";
import { ExitReasons } from "./ExitReasons.sol";

/// @title Exit Clause reactive contract: watches a vault's admin events and orders exits.
/// @notice Lives on Reactive Network. It mirrors every armed position from the guard's events,
///         subscribes to each watched vault and timelock only while someone is watching it, decodes
///         what the admins are doing, applies each depositor's policy, and requests the exit callback.
/// @dev Event flow:
///      guard `Armed`                -> open a watch, subscribe to the vault and its timelock
///      timelock `CallScheduled`     -> classify the queued call, trip the vault it targets
///                                      (the timelock may live on a different chain from the vault)
///      vault `Upgraded`             -> trip the vault
///      vault `OwnershipTransferred` -> trip the vault
///      guard `Exited` / `Disarmed`  -> close the watch, unsubscribe when the last watcher leaves
///      guard `ExitFailed` / `ExitSkipped` -> re-open the watch so a later event can try again
contract ExitClauseReactive is AbstractReactive {
    // ------------------------------------------------------------ watched events

    /// @dev ERC-1967 `Upgraded(address indexed implementation)`.
    uint256 private constant UPGRADED_TOPIC = 0xbc7cd75a20ee27fd9adebab32041f755214dbc6bffa90cc0225b39da2e5c2d3b;
    /// @dev `OwnershipTransferred(address indexed previousOwner, address indexed newOwner)`.
    uint256 private constant OWNERSHIP_TOPIC = 0x8be0079c531659141344cd1fd0a4f28419497f9722a3daafe3b4186f6b6457e0;
    /// @dev TimelockController `CallScheduled(bytes32 indexed id, uint256 indexed index, address target,
    ///      uint256 value, bytes data, bytes32 predecessor, uint256 delay)`.
    uint256 private constant CALL_SCHEDULED_TOPIC = 0x4cf4410cc57040e44862ef0f45f3dd5a5e02db8eb8add648d4b0e236f1d07dca;

    // Guard events (see ExitClauseGuard).
    uint256 private constant ARMED_TOPIC = uint256(keccak256("Armed(uint256,address,address,uint256,address,uint8,uint256)"));
    uint256 private constant EXITED_TOPIC = uint256(keccak256("Exited(uint256,address,uint256,uint8,bytes32,bytes32)"));
    uint256 private constant DISARMED_TOPIC = uint256(keccak256("Disarmed(uint256,address,uint256)"));
    uint256 private constant EXIT_FAILED_TOPIC = uint256(keccak256("ExitFailed(uint256,uint8,bytes32)"));
    uint256 private constant EXIT_SKIPPED_TOPIC = uint256(keccak256("ExitSkipped(uint256,uint8,uint8)"));

    // Selectors of the admin calls a timelock can queue.
    bytes4 private constant SEL_UPGRADE_TO = 0x3659cfe6; // upgradeTo(address)
    bytes4 private constant SEL_UPGRADE_TO_AND_CALL = 0x4f1ef286; // upgradeToAndCall(address,bytes)
    bytes4 private constant SEL_TRANSFER_OWNERSHIP = 0xf2fde38b; // transferOwnership(address)
    bytes4 private constant SEL_RENOUNCE_OWNERSHIP = 0x715018a6; // renounceOwnership()
    bytes4 private constant SEL_GRANT_ROLE = 0x2f2ff15d; // grantRole(bytes32,address)
    bytes4 private constant SEL_CHANGE_ADMIN = 0x8f283970; // changeAdmin(address)
    bytes4 private constant SEL_ADMIN_UPGRADE_AND_CALL = 0x9623609d; // ProxyAdmin.upgradeAndCall(proxy,impl,data)
    bytes4 private constant SEL_ADMIN_UPGRADE = 0x99a88ec4; // ProxyAdmin.upgrade(proxy,impl)
    bytes4 private constant SEL_ADMIN_CHANGE_ADMIN = 0x7eff275e; // ProxyAdmin.changeProxyAdmin(proxy,admin)
    /// @dev OP Stack `OptimismPortal.depositTransaction(to,value,gasLimit,isCreation,data)`: how a
    ///      timelock on Ethereum administers a contract on Base, Unichain or any other OP Stack chain.
    bytes4 private constant SEL_PORTAL_DEPOSIT = 0xe9e05c42;

    // ------------------------------------------------------------ limits

    /// @notice Positions closed by one callback.
    uint256 public constant MAX_BATCH = 5;
    /// @notice Watch slots examined by one reactive transaction.
    uint256 public constant MAX_SCAN = 60;
    /// @notice Seconds after which an undelivered exit request may be sent again.
    uint256 public constant RETRY_AFTER = 120;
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
        uint64 govChainId;
        address timelock;
        bytes32 ref; // operation id, new implementation or new owner
        bytes32 originTx;
    }

    struct VaultState {
        uint256[] slots; // position ids, zero once closed
        Trip[] trips;
        uint32 live; // open watches
        uint32 base; // first slot that can still hold an open watch
        uint32 head; // first trip that is not fully processed
    }

    address public immutable owner;
    uint256 public immutable guardChainId;
    address public guard;

    mapping(uint256 id => Watch) private _watches;
    mapping(address vault => VaultState) private _vaults;
    mapping(bytes32 timelockKey => uint256 watchers) public timelockWatchers;
    mapping(bytes32 logKey => bool) private _seen;

    // ------------------------------------------------------------ events

    event GuardSet(uint256 indexed chainId, address indexed guard);
    event WatchOpened(uint256 indexed id, address indexed vault, address timelock, uint8 policy);
    event WatchClosed(uint256 indexed id, address indexed vault);
    event WatchReopened(uint256 indexed id, address indexed vault);
    event VaultSubscribed(uint256 indexed chainId, address indexed vault);
    event VaultUnsubscribed(uint256 indexed chainId, address indexed vault);
    event TimelockSubscribed(uint256 indexed chainId, address indexed timelock);
    event TimelockUnsubscribed(uint256 indexed chainId, address indexed timelock);
    /// @notice An admin event matched a watched vault.
    event Tripped(address indexed vault, uint8 reason, bytes32 ref, bytes32 originTx, uint256 trip);
    /// @notice An exit callback was requested for these positions.
    event ExitRequested(address indexed vault, uint256 trip, uint8 reason, uint256[] ids);

    error NotOwner();
    error GuardAlreadySet();
    error NothingToRetry();

    /// @param guardChainId_ Chain the guard and the vaults live on.
    constructor(uint256 guardChainId_) payable {
        owner = msg.sender;
        guardChainId = guardChainId_;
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
        if (log_.chainId == guardChainId && log_.contractAddress == guard) {
            _onGuardEvent(log_);
        } else if (log_.topic0 == CALL_SCHEDULED_TOPIC) {
            _onCallScheduled(log_);
        } else if (log_.chainId == guardChainId && _vaults[log_.contractAddress].live > 0) {
            if (log_.topic0 == UPGRADED_TOPIC && log_.opCode == 2) {
                _trip(log_, log_.contractAddress, ExitReasons.UPGRADED, bytes32(log_.topic1), 0, address(0));
            } else if (log_.topic0 == OWNERSHIP_TOPIC && log_.opCode == 3) {
                _trip(log_, log_.contractAddress, ExitReasons.OWNER_CHANGED, bytes32(log_.topic2), 0, address(0));
            }
        }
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

        if (topic == EXITED_TOPIC || topic == DISARMED_TOPIC) {
            _close(id);
        } else if (topic == EXIT_FAILED_TOPIC) {
            _reopen(id);
        } else if (topic == EXIT_SKIPPED_TOPIC && log_.data.length == 64) {
            (, uint8 why) = abi.decode(log_.data, (uint8, uint8));
            if (why == ExitReasons.SKIP_NOT_ACTIVE) _close(id);
            else _reopen(id);
        }
        // Each answer from the guard moves the vault's queue forward by one batch.
        _drain(vault);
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
            if (timelockWatchers[_timelockKey(govChainId, timelock)]++ == 0) {
                _subscribe(govChainId, timelock, CALL_SCHEDULED_TOPIC);
                emit TimelockSubscribed(govChainId, timelock);
            }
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
            if (--timelockWatchers[_timelockKey(govChainId, timelock)] == 0) {
                _unsubscribe(govChainId, timelock, CALL_SCHEDULED_TOPIC);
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

    // ------------------------------------------------------------ admin events

    function _onCallScheduled(LogRecord calldata log_) private {
        if (log_.opCode != 3 || log_.data.length < 224) return;
        if (timelockWatchers[_timelockKey(uint64(log_.chainId), log_.contractAddress)] == 0) return;

        (address target,, bytes memory callData,,) = abi.decode(log_.data, (address, uint256, bytes, bytes32, uint256));
        (address vault, uint8 reason) = _classify(target, callData);
        if (reason == 0) return;

        _trip(log_, vault, reason, bytes32(log_.topic1), uint64(log_.chainId), log_.contractAddress);
    }

    /// @dev Works out which watched vault a queued call affects and what kind of change it is.
    ///      Three shapes are understood:
    ///      1. a call made on the vault itself (UUPS, Ownable, AccessControl);
    ///      2. an upgrade routed through a ProxyAdmin (transparent proxies), where the vault is the
    ///         first argument;
    ///      3. a call sent from Ethereum to an OP Stack chain through the OptimismPortal, where the
    ///         vault is the first argument and the real call is nested inside.
    function _classify(address target, bytes memory callData) private view returns (address vault, uint8 reason) {
        bytes4 selector = _selector(callData);

        if (_vaults[target].live > 0) return (target, _kindOf(selector));
        if (callData.length < 36) return (address(0), 0);

        address firstArg;
        assembly ("memory-safe") {
            firstArg := and(mload(add(callData, 36)), 0xffffffffffffffffffffffffffffffffffffffff)
        }
        if (_vaults[firstArg].live == 0) return (address(0), 0);

        if (selector == SEL_ADMIN_UPGRADE_AND_CALL || selector == SEL_ADMIN_UPGRADE) {
            return (firstArg, ExitReasons.UPGRADE_QUEUED);
        }
        if (selector == SEL_ADMIN_CHANGE_ADMIN) {
            return (firstArg, ExitReasons.OWNER_CHANGE_QUEUED);
        }
        if (selector == SEL_PORTAL_DEPOSIT) {
            return (firstArg, _kindOf(_selector(_portalInnerCall(callData))));
        }
        return (address(0), 0);
    }

    /// @dev Kind of change a call made directly on a vault represents.
    function _kindOf(bytes4 selector) private pure returns (uint8) {
        if (selector == SEL_UPGRADE_TO || selector == SEL_UPGRADE_TO_AND_CALL) {
            return ExitReasons.UPGRADE_QUEUED;
        }
        if (
            selector == SEL_TRANSFER_OWNERSHIP || selector == SEL_RENOUNCE_OWNERSHIP || selector == SEL_GRANT_ROLE
                || selector == SEL_CHANGE_ADMIN
        ) {
            return ExitReasons.OWNER_CHANGE_QUEUED;
        }
        return ExitReasons.OTHER_CALL_QUEUED;
    }

    function _selector(bytes memory callData) private pure returns (bytes4 selector) {
        if (callData.length >= 4) {
            assembly ("memory-safe") {
                selector := mload(add(callData, 32))
            }
        }
    }

    /// @dev Extracts `data` from `depositTransaction(to,value,gasLimit,isCreation,data)` without
    ///      reverting on malformed input: an empty result is classified as an ordinary call.
    function _portalInnerCall(bytes memory callData) private pure returns (bytes memory inner) {
        // Layout after the selector: 5 head words, then `data` at the offset stored in the fifth.
        if (callData.length < 4 + 6 * 32) return inner;
        uint256 offset;
        assembly ("memory-safe") {
            offset := mload(add(callData, 164)) // 32 (length) + 4 (selector) + 4 * 32
        }
        if (offset > callData.length || callData.length - offset < 4 + 32) return inner;
        uint256 length;
        assembly ("memory-safe") {
            length := mload(add(add(callData, 36), offset))
        }
        if (length > callData.length - offset - 36) return inner;

        inner = new bytes(length);
        assembly ("memory-safe") {
            mcopy(add(inner, 32), add(add(callData, 68), offset), length)
        }
    }

    function _trip(
        LogRecord calldata log_,
        address vault,
        uint8 reason,
        bytes32 ref,
        uint64 govChainId,
        address timelock
    ) private {
        // The network may deliver a log more than once.
        bytes32 key = keccak256(abi.encode(log_.chainId, log_.txHash, log_.logIndex));
        if (_seen[key]) return;
        _seen[key] = true;

        VaultState storage s = _vaults[vault];
        if (s.live == 0) return;

        s.trips.push(
            Trip({
                reason: reason,
                cursor: s.base,
                end: uint32(s.slots.length),
                govChainId: govChainId,
                timelock: timelock,
                ref: ref,
                originTx: bytes32(log_.txHash)
            })
        );
        emit Tripped(vault, reason, ref, bytes32(log_.txHash), s.trips.length - 1);
        _drain(vault);
    }

    // ------------------------------------------------------------ exits

    /// @dev Walks the vault's trip queue and requests at most one exit callback.
    ///      Bounded by MAX_SCAN slots, so any number of positions is handled over several reactions.
    function _drain(address vault) private {
        VaultState storage s = _vaults[vault];
        uint256 scanned;

        while (s.head < s.trips.length && scanned < MAX_SCAN) {
            Trip storage t = s.trips[s.head];
            uint256[] memory batch = new uint256[](MAX_BATCH);
            uint256 n;
            uint256 cursor = t.cursor;
            uint256 end = t.end;
            bool queued = (t.reason & ExitReasons.QUEUED_MASK) != 0;

            while (cursor < end && n < MAX_BATCH && scanned < MAX_SCAN) {
                uint256 id = s.slots[cursor];
                ++cursor;
                ++scanned;
                if (id == 0) continue;

                Watch storage w = _watches[id];
                if (w.status != ACTIVE || (w.policy & t.reason) == 0) continue;
                if (queued && (w.timelock != t.timelock || w.govChainId != t.govChainId)) continue;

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

    /// @notice Send an exit request again if the guard has not answered within RETRY_AFTER seconds.
    /// @dev Open to anyone. It can only repeat a request this contract already decided to make, and the
    ///      guard ignores it if the position is closed or the reason no longer holds.
    function retry(uint256 id) external {
        Watch storage w = _watches[id];
        if (w.status != PENDING || block.timestamp < uint256(w.requestedAt) + RETRY_AFTER) revert NothingToRetry();
        w.requestedAt = uint40(block.timestamp);

        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        _requestExit(w.vault, w.trip, _vaults[w.vault].trips[w.trip], ids);
    }

    // ------------------------------------------------------------ funding

    /// @notice Settle any debt this contract owes the system contract from its own balance.
    function coverDebt() external {
        _coverDebt();
    }

    /// @notice Recover unspent funds (testnet housekeeping).
    function sweep(address payable to, uint256 amount) external {
        if (msg.sender != owner) revert NotOwner();
        (bool ok,) = to.call{ value: amount }("");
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
    function vaultState(address vault) external view returns (uint256 live, uint256 slots, uint256 trips, uint256 head) {
        VaultState storage s = _vaults[vault];
        return (s.live, s.slots.length, s.trips.length, s.head);
    }

    function tripOf(address vault, uint256 index) external view returns (Trip memory) {
        return _vaults[vault].trips[index];
    }

    // ------------------------------------------------------------ internals

    function _timelockKey(uint64 chainId, address timelock) private pure returns (bytes32) {
        return keccak256(abi.encode(chainId, timelock));
    }

    function _subscribe(uint256 chainId, address contract_, uint256 topic0) private {
        SYSTEM.subscribe(chainId, contract_, topic0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function _unsubscribe(uint256 chainId, address contract_, uint256 topic0) private {
        SYSTEM.unsubscribe(chainId, contract_, topic0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }
}

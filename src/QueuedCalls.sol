// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ExitReasons} from "./ExitReasons.sol";

/// @title Reads the calls a timelock has queued.
/// @notice Pure decoding helpers for ExitClauseReactive: what kind of change a call is, and where
///         the call that matters is hidden when it is wrapped for a ProxyAdmin or a bridge.
/// @dev Nothing here reverts on malformed input. An undecodable call is simply "some other call".
library QueuedCalls {
    /// @dev Nested wrappers followed before giving up (a bridge inside a bridge is already unusual).
    uint256 internal constant MAX_DEPTH = 4;
    /// @dev Calldata bytes examined when looking for a vault's address in an unknown wrapper.
    uint256 internal constant MAX_SCAN_BYTES = 4096;

    // How a vault was found in a queued call. Reported in the reactive contract's `Tripped` event.
    uint8 internal constant ROUTE_DIRECT = 1; // the call is made on the vault itself
    uint8 internal constant ROUTE_PROXY_ADMIN = 2; // through the vault's ProxyAdmin
    uint8 internal constant ROUTE_BRIDGE = 3; // through a bridge to the vault's chain
    uint8 internal constant ROUTE_MENTION = 4; // unknown wrapper; the vault's address appears in it
    uint8 internal constant ROUTE_TIMELOCK = 5; // the timelock's own rules are changing

    // Calls made on the vault itself.
    bytes4 private constant UPGRADE_TO = 0x3659cfe6; // upgradeTo(address)
    bytes4 private constant UPGRADE_TO_AND_CALL = 0x4f1ef286; // upgradeToAndCall(address,bytes)
    bytes4 private constant TRANSFER_OWNERSHIP = 0xf2fde38b; // transferOwnership(address)
    bytes4 private constant RENOUNCE_OWNERSHIP = 0x715018a6; // renounceOwnership()
    bytes4 private constant GRANT_ROLE = 0x2f2ff15d; // grantRole(bytes32,address)
    bytes4 private constant CHANGE_ADMIN = 0x8f283970; // changeAdmin(address)

    // Calls made on a ProxyAdmin, with the proxy as the first argument (transparent proxies).
    bytes4 private constant ADMIN_UPGRADE = 0x99a88ec4; // upgrade(proxy,implementation)
    bytes4 private constant ADMIN_UPGRADE_AND_CALL = 0x9623609d; // upgradeAndCall(proxy,implementation,data)
    bytes4 private constant ADMIN_CHANGE_ADMIN = 0x7eff275e; // changeProxyAdmin(proxy,admin)

    // Calls that carry another call to a different chain. In each, the first argument is the
    // contract called over there and one `bytes` argument is that call.
    bytes4 private constant OP_PORTAL = 0xe9e05c42; // OptimismPortal.depositTransaction(to,value,gasLimit,isCreation,data)
    bytes4 private constant OP_MESSENGER = 0x3dbb202b; // L1CrossDomainMessenger.sendMessage(target,message,minGasLimit)
    bytes4 private constant ARB_RETRYABLE = 0x679b6ded; // Inbox.createRetryableTicket(to,...,data)
    bytes4 private constant ARB_RETRYABLE_UNSAFE = 0x6e6e8a6a; // Inbox.unsafeCreateRetryableTicket(to,...,data)
    bytes4 private constant POLYGON_FX = 0xb4720477; // FxRoot.sendMessageToChild(receiver,data)

    /// @notice First four bytes of a call, or zero when it is shorter.
    function selector(bytes memory callData) internal pure returns (bytes4 sel) {
        if (callData.length >= 4) {
            assembly ("memory-safe") {
                sel := mload(add(callData, 32))
            }
        }
    }

    /// @notice First argument of a call read as an address, or zero when there is none.
    function firstArg(bytes memory callData) internal pure returns (address arg) {
        if (callData.length >= 36) {
            assembly ("memory-safe") {
                arg := and(mload(add(callData, 36)), 0xffffffffffffffffffffffffffffffffffffffff)
            }
        }
    }

    /// @notice Kind of change a call made directly on a vault represents.
    function kindOf(bytes4 sel) internal pure returns (uint8) {
        if (sel == UPGRADE_TO || sel == UPGRADE_TO_AND_CALL) return ExitReasons.UPGRADE_QUEUED;
        if (sel == TRANSFER_OWNERSHIP || sel == RENOUNCE_OWNERSHIP || sel == GRANT_ROLE || sel == CHANGE_ADMIN) {
            return ExitReasons.OWNER_CHANGE_QUEUED;
        }
        return ExitReasons.OTHER_CALL_QUEUED;
    }

    /// @notice Kind of change a ProxyAdmin call makes to the proxy in its first argument, or zero.
    function proxyAdminKind(bytes4 sel) internal pure returns (uint8) {
        if (sel == ADMIN_UPGRADE || sel == ADMIN_UPGRADE_AND_CALL) return ExitReasons.UPGRADE_QUEUED;
        if (sel == ADMIN_CHANGE_ADMIN) return ExitReasons.OWNER_CHANGE_QUEUED;
        return 0;
    }

    /// @notice For a bridge call, the position of the `bytes` argument that holds the call made on
    ///         the other chain. Zero when `sel` is not a bridge call this library knows.
    function bridgePayloadSlot(bytes4 sel) internal pure returns (uint256) {
        if (sel == OP_PORTAL) return 4;
        if (sel == OP_MESSENGER || sel == POLYGON_FX) return 1;
        if (sel == ARB_RETRYABLE || sel == ARB_RETRYABLE_UNSAFE) return 7;
        return 0;
    }

    /// @notice The dynamic `bytes` argument in head position `slot` of an ABI-encoded call.
    /// @dev Returns empty bytes when offsets or lengths point outside the call.
    function bytesArg(bytes memory callData, uint256 slot) internal pure returns (bytes memory arg) {
        uint256 size = callData.length;
        if (size < 4 + 32 * (slot + 1)) return arg;
        uint256 offset;
        assembly ("memory-safe") {
            offset := mload(add(add(callData, 36), mul(slot, 32))) // 32 (length) + 4 (selector) + slot
        }
        if (offset > size || size - offset < 36) return arg;
        uint256 length;
        assembly ("memory-safe") {
            length := mload(add(add(callData, 36), offset))
        }
        if (length > size - offset - 36) return arg;

        arg = new bytes(length);
        assembly ("memory-safe") {
            mcopy(add(arg, 32), add(add(callData, 68), offset), length)
        }
    }

    /// @notice The most serious kind of change found anywhere inside a wrapped call.
    /// @dev Used only when a vault was found by its address inside a wrapper this library cannot
    ///      decode. Looks for the upgrade and ownership selectors at every position a nested call
    ///      can start. Deliberately cautious: an upgrade of anything in the same call counts.
    function strongestKind(bytes memory callData) internal pure returns (uint8 kind) {
        uint256 end = callData.length < MAX_SCAN_BYTES ? callData.length : MAX_SCAN_BYTES;
        bool upgrade;
        bool ownerChange;
        assembly ("memory-safe") {
            let ptr := add(callData, 32)
            for { let i := 0 } iszero(gt(add(i, 4), end)) { i := add(i, 4) } {
                let sel := shr(224, mload(add(ptr, i)))
                if or(or(eq(sel, 0x3659cfe6), eq(sel, 0x4f1ef286)), or(eq(sel, 0x99a88ec4), eq(sel, 0x9623609d))) {
                    upgrade := 1
                    break
                }
                if or(
                    or(eq(sel, 0xf2fde38b), eq(sel, 0x715018a6)),
                    or(or(eq(sel, 0x2f2ff15d), eq(sel, 0x8f283970)), eq(sel, 0x7eff275e))
                ) { ownerChange := 1 }
            }
        }
        if (upgrade) return ExitReasons.UPGRADE_QUEUED;
        if (ownerChange) return ExitReasons.OWNER_CHANGE_QUEUED;
        return ExitReasons.OTHER_CALL_QUEUED;
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title Reasons an Exit Clause position can be closed, and the policy bits a depositor opts into.
/// @dev A policy is a bitmask of these values. A callback carries exactly one of them.
library ExitReasons {
    /// @dev The owner closed the position by hand. Never sent by the reactive contract.
    uint8 internal constant MANUAL = 0;
    /// @dev A timelock scheduled an upgrade of the vault.
    uint8 internal constant UPGRADE_QUEUED = 1;
    /// @dev A timelock scheduled a change of the vault's owner or admin.
    uint8 internal constant OWNER_CHANGE_QUEUED = 2;
    /// @dev A timelock scheduled any other call on the vault.
    uint8 internal constant OTHER_CALL_QUEUED = 4;
    /// @dev The vault's implementation changed (ERC-1967 `Upgraded`).
    uint8 internal constant UPGRADED = 8;
    /// @dev The vault's owner changed (`OwnershipTransferred`).
    uint8 internal constant OWNER_CHANGED = 16;

    /// @dev A timelock scheduled a change to its own rules: a shorter delay, a new proposer.
    uint8 internal constant TIMELOCK_CHANGE_QUEUED = 32;

    /// @dev Reasons that refer to a pending timelock operation.
    uint8 internal constant QUEUED_MASK =
        UPGRADE_QUEUED | OWNER_CHANGE_QUEUED | OTHER_CALL_QUEUED | TIMELOCK_CHANGE_QUEUED;
    /// @dev Every valid policy bit.
    uint8 internal constant ALL = QUEUED_MASK | UPGRADED | OWNER_CHANGED;

    /// @dev Why the guard declined to act on a callback.
    uint8 internal constant SKIP_NOT_ACTIVE = 1; // position already closed
    uint8 internal constant SKIP_NOT_IN_POLICY = 2; // the owner never opted into this reason
    uint8 internal constant SKIP_STALE = 3; // the timelock operation is no longer pending
}

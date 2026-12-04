// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";

/// @title Open "admin console" for the demo vault, so anyone can play the vault's admin.
/// @notice It is the only proposer on an unmodified OpenZeppelin TimelockController that owns the
///         demo vault. Anyone can queue one of a few fixed, harmless actions and watch armed
///         positions leave. It cannot queue anything else, so the demo cannot be broken or drained.
contract DemoGovernance {
    TimelockController public immutable timelock;
    address public immutable deployer;

    address public vault;
    address[2] public implementations;
    uint256 public nonce;

    /// @notice The most recently queued operation, kept so `executeLast()` can run it.
    address public lastTarget;
    bytes public lastData;
    bytes32 public lastSalt;
    bytes32 public lastId;

    event Queued(bytes32 indexed id, string action);
    event Cancelled(bytes32 indexed id);

    constructor(uint256 minDelay) {
        deployer = msg.sender;
        address[] memory proposers = new address[](1);
        proposers[0] = address(this);
        address[] memory executors = new address[](1);
        executors[0] = address(0); // anyone may execute once the delay has passed
        timelock = new TimelockController(minDelay, proposers, executors, address(0));
    }

    /// @notice One-time wiring by the deployer.
    function configure(address vault_, address implA, address implB) external {
        require(msg.sender == deployer && vault == address(0), "configured");
        vault = vault_;
        implementations = [implA, implB];
    }

    /// @notice Queue an upgrade of the vault to its other implementation.
    function queueUpgrade() external returns (bytes32) {
        return _queue(_upgradeCall(), "upgrade");
    }

    /// @notice Queue an ownership transfer (to the timelock itself, so the demo keeps working).
    function queueOwnershipTransfer() external returns (bytes32) {
        return _queue(abi.encodeWithSignature("transferOwnership(address)", address(timelock)), "transferOwnership");
    }

    /// @notice Queue an ordinary parameter change.
    function queueParameterChange(uint256 newCap) external returns (bytes32) {
        return _queue(abi.encodeWithSignature("setDepositCap(uint256)", newCap), "setDepositCap");
    }

    /// @notice Queue an upgrade and cancel it in the same transaction. The `CallScheduled` event is
    ///         still emitted, which shows the guard refusing to act on an operation that is gone.
    function queueUpgradeThenCancel() external returns (bytes32 id) {
        id = _queue(_upgradeCall(), "upgrade (cancelled)");
        timelock.cancel(id);
        emit Cancelled(id);
    }

    /// @notice Execute the most recently queued operation once the timelock delay has passed.
    function executeLast() external {
        timelock.execute(lastTarget, 0, lastData, bytes32(0), lastSalt);
    }

    function _upgradeCall() private view returns (bytes memory) {
        return abi.encodeWithSignature("upgradeToAndCall(address,bytes)", implementations[(nonce + 1) % 2], "");
    }

    function _queue(bytes memory data, string memory action) private returns (bytes32 id) {
        bytes32 salt = bytes32(++nonce);
        id = timelock.hashOperation(vault, 0, data, bytes32(0), salt);
        timelock.schedule(vault, 0, data, bytes32(0), salt, timelock.getMinDelay());
        (lastTarget, lastData, lastSalt, lastId) = (vault, data, salt, id);
        emit Queued(id, action);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

interface IOptimismPortal {
    function depositTransaction(address to, uint256 value, uint64 gasLimit, bool isCreation, bytes memory data)
        external
        payable;
}

/// @title Open "admin console" for a demo vault, so anyone can play the vault's admin.
/// @notice It is the only proposer on an unmodified OpenZeppelin TimelockController that owns the
///         demo vault. Anyone can queue one of a few fixed, harmless actions and watch armed
///         positions leave. It cannot queue anything else, so the demo cannot be broken or drained.
/// @dev Two modes. With `portal` zero, the timelock and the vault are on the same chain and the
///      timelock calls the vault directly. With `portal` set to an OP Stack OptimismPortal, the
///      timelock lives on Ethereum and administers a vault on the L2 by sending it a deposit
///      transaction, which is how production L2 deployments are governed from Ethereum. On the L2
///      the vault sees the timelock's aliased address as the caller.
contract DemoGovernance {
    uint160 private constant ALIAS_OFFSET = uint160(0x1111000000000000000000000000000000001111);
    uint64 private constant L2_GAS_LIMIT = 300_000;

    TimelockController public immutable timelock;
    address public immutable deployer;
    /// @notice OptimismPortal of the vault's chain, or zero when the vault is on this chain.
    address public immutable portal;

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

    constructor(uint256 minDelay, address portal_) {
        deployer = msg.sender;
        portal = portal_;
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

    /// @notice Queue an ownership transfer (to the current owner, so the demo keeps working).
    function queueOwnershipTransfer() external returns (bytes32) {
        return _queue(abi.encodeWithSignature("transferOwnership(address)", vaultOwner()), "transferOwnership");
    }

    /// @notice Queue an ordinary parameter change.
    function queueParameterChange(uint256 newCap) external returns (bytes32) {
        return _queue(abi.encodeWithSignature("setDepositCap(uint256)", newCap), "setDepositCap");
    }

    /// @notice Queue a change to the timelock's own delay: the notice period itself, cut to zero.
    ///         The call is made on the timelock, not on the vault.
    function queueDelayChange() external returns (bytes32 id) {
        bytes memory data = abi.encodeCall(TimelockController.updateDelay, (0));
        bytes32 salt = bytes32(++nonce);
        id = timelock.hashOperation(address(timelock), 0, data, bytes32(0), salt);
        timelock.schedule(address(timelock), 0, data, bytes32(0), salt, timelock.getMinDelay());
        (lastTarget, lastData, lastSalt, lastId) = (address(timelock), data, salt, id);
        emit Queued(id, "updateDelay");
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
        // The demo never carries out the delay change, so the timelock keeps its notice period.
        require(lastTarget != address(timelock), "demo: delay change is not executed");
        timelock.execute(lastTarget, 0, lastData, bytes32(0), lastSalt);
    }

    /// @notice The address the vault must be owned by: the timelock, or its L2 alias in portal mode.
    function vaultOwner() public view returns (address) {
        if (portal == address(0)) return address(timelock);
        unchecked {
            return address(uint160(address(timelock)) + ALIAS_OFFSET);
        }
    }

    /// @notice Seconds until the last queued operation can be executed (zero when ready).
    function secondsUntilReady() external view returns (uint256) {
        uint256 ready = timelock.getTimestamp(lastId);
        if (ready <= 1) return 0; // unset or already executed
        return ready > block.timestamp ? ready - block.timestamp : 0;
    }

    function _upgradeCall() private view returns (bytes memory) {
        return abi.encodeWithSignature("upgradeToAndCall(address,bytes)", implementations[(nonce + 1) % 2], "");
    }

    function _queue(bytes memory data, string memory action) private returns (bytes32 id) {
        address target = vault;
        if (portal != address(0)) {
            // Wrap the call for delivery to the L2: the timelock calls the portal, not the vault.
            data = abi.encodeCall(IOptimismPortal.depositTransaction, (vault, 0, L2_GAS_LIMIT, false, data));
            target = portal;
        }
        bytes32 salt = bytes32(++nonce);
        id = timelock.hashOperation(target, 0, data, bytes32(0), salt);
        timelock.schedule(target, 0, data, bytes32(0), salt, timelock.getMinDelay());
        (lastTarget, lastData, lastSalt, lastId) = (target, data, salt, id);
        emit Queued(id, action);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {ExitReasons} from "./ExitReasons.sol";

interface ICallbackProxy {
    function depositTo(address contract_) external payable;
}

/// @dev The one function of ERC-7540 (asynchronous vaults) the guard uses.
interface IERC7540Redeem {
    function requestRedeem(uint256 shares, address controller, address owner) external returns (uint256 requestId);
}

/// @title Exit Clause guard: holds vault shares and redeems them when the vault's rules change.
/// @notice Lives on the chain where the vault is. A depositor arms a position once, choosing which
///         admin events should pull them out. The reactive contract on Reactive Network watches for
///         those events and calls `exit()` here through the callback proxy.
/// @dev Safety properties, all enforced in this contract:
///      1. Shares and redeemed assets only ever go to the position's owner.
///      2. The owner can withdraw or disarm at any time, with no dependency on Reactive Network.
///      3. A callback must come through the callback proxy AND from the authorised reactive contract.
///      4. A callback can only close a position for a reason its owner opted into.
///      5. For "queued" reasons the guard asks the timelock itself whether the operation is still pending.
///      There is no admin and nothing is upgradeable.
contract ExitClauseGuard is AbstractCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum Status {
        None,
        Active,
        Exited,
        Disarmed
    }

    struct Position {
        address owner;
        uint64 govChainId; // chain the timelock lives on
        uint8 policy; // bitmask of ExitReasons
        Status status;
        address vault; // ERC-4626 vault
        address timelock; // zero if the vault has none
        uint256 shares;
    }

    /// @notice A position was opened. The reactive contract starts watching the vault on this event.
    event Armed(
        uint256 indexed id,
        address indexed owner,
        address indexed vault,
        uint256 govChainId,
        address timelock,
        uint8 policy,
        uint256 shares
    );
    /// @notice A position was redeemed to its owner. `reason` 0 means the owner did it by hand.
    /// @param ref The timelock operation id, new implementation or new owner that caused the exit.
    /// @param originTx Hash of the transaction that emitted the triggering event.
    event Exited(
        uint256 indexed id, address indexed owner, uint256 assets, uint8 reason, bytes32 ref, bytes32 originTx
    );
    /// @notice The vault pays out through a withdrawal queue (ERC-7540). The redemption request was
    ///         filed with the owner as its controller; the owner collects from the vault.
    event ExitQueued(
        uint256 indexed id,
        address indexed owner,
        uint256 shares,
        uint8 reason,
        bytes32 ref,
        bytes32 originTx,
        uint256 requestId
    );
    /// @notice The owner took the vault shares back without redeeming.
    event Disarmed(uint256 indexed id, address indexed owner, uint256 shares);
    /// @notice The vault refused the redemption. The position stays open; the owner can still disarm.
    event ExitFailed(uint256 indexed id, uint8 reason, bytes32 ref);
    /// @notice The guard declined a callback. `why` is an `ExitReasons.SKIP_*` code.
    event ExitSkipped(uint256 indexed id, uint8 reason, uint8 why);

    error ZeroAmount();
    error InvalidPolicy();
    error FeeTooLow(uint256 sent, uint256 required);
    error NotOwner();
    error NotActive();

    /// @notice Minimum native-token payment per position. It is deposited to the callback proxy as
    ///         this contract's reserve, so every position prepays for its own exit callback.
    uint256 public immutable ARM_FEE;

    uint256 public positionCount;
    mapping(uint256 id => Position) public positions;
    mapping(address owner => uint256[] ids) private _positionsOf;

    /// @param callbackProxy_ Reactive Network's callback proxy on this chain.
    /// @param reactive_ The ExitClauseReactive contract on Reactive Network.
    /// @param armFee_ Minimum native-token payment per position.
    constructor(IPayable callbackProxy_, address reactive_, uint256 armFee_)
        payable
        AbstractCallback(callbackProxy_, reactive_)
    {
        ARM_FEE = armFee_;
        if (msg.value > 0) _fundReserve(msg.value);
    }

    // ---------------------------------------------------------------- depositor

    /// @notice Deposit `assets` into `vault` through the guard and arm the position.
    /// @param vault ERC-4626 vault to deposit into.
    /// @param assets Amount of the vault's asset to deposit (approve the guard first).
    /// @param govChainId Chain the vault's timelock lives on (ignored when `timelock` is zero).
    /// @param timelock The timelock that administers the vault (OpenZeppelin or Compound-style), or zero.
    /// @param policy Bitmask of `ExitReasons` that should close the position.
    function arm(IERC4626 vault, uint256 assets, uint256 govChainId, address timelock, uint8 policy)
        external
        payable
        nonReentrant
        returns (uint256 id)
    {
        if (assets == 0) revert ZeroAmount();
        IERC20 asset = IERC20(vault.asset());
        asset.safeTransferFrom(msg.sender, address(this), assets);
        asset.forceApprove(address(vault), assets);
        uint256 shares = vault.deposit(assets, address(this));
        id = _open(address(vault), shares, govChainId, timelock, policy);
    }

    /// @notice Arm a position with vault shares you already hold (approve the guard first).
    function armShares(IERC4626 vault, uint256 shares, uint256 govChainId, address timelock, uint8 policy)
        external
        payable
        nonReentrant
        returns (uint256 id)
    {
        if (shares == 0) revert ZeroAmount();
        IERC20(address(vault)).safeTransferFrom(msg.sender, address(this), shares);
        id = _open(address(vault), shares, govChainId, timelock, policy);
    }

    /// @notice Redeem the position to its owner now. Works whether or not Reactive Network is running.
    function withdraw(uint256 id) external nonReentrant returns (uint256 assets) {
        Position storage p = _ownedActive(id);
        p.status = Status.Exited;
        assets = IERC4626(p.vault).redeem(p.shares, p.owner, address(this));
        emit Exited(id, p.owner, assets, ExitReasons.MANUAL, bytes32(0), bytes32(0));
    }

    /// @notice Take the vault shares back and stop the automation.
    function disarm(uint256 id) external nonReentrant {
        Position storage p = _ownedActive(id);
        p.status = Status.Disarmed;
        IERC20(p.vault).safeTransfer(p.owner, p.shares);
        emit Disarmed(id, p.owner, p.shares);
    }

    // ---------------------------------------------------------------- callback

    /// @notice Callback from the reactive contract: close the listed positions for one reason.
    /// @param reactive_ Injected by Reactive Network: the reactive contract that requested the callback.
    /// @param ids Positions to close.
    /// @param reason Exactly one `ExitReasons` bit.
    /// @param ref Timelock operation id (queued reasons), new implementation or new owner.
    /// @param originTx Hash of the transaction that emitted the triggering event.
    function exit(address reactive_, uint256[] calldata ids, uint8 reason, bytes32 ref, bytes32 originTx)
        external
        nonReentrant
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        for (uint256 i = 0; i < ids.length; ++i) {
            _exitOne(ids[i], reason, ref, originTx);
        }
    }

    function _exitOne(uint256 id, uint8 reason, bytes32 ref, bytes32 originTx) private {
        Position storage p = positions[id];
        if (p.status != Status.Active) {
            emit ExitSkipped(id, reason, ExitReasons.SKIP_NOT_ACTIVE);
            return;
        }
        if (reason == 0 || (p.policy & reason) != reason) {
            emit ExitSkipped(id, reason, ExitReasons.SKIP_NOT_IN_POLICY);
            return;
        }
        if ((reason & ExitReasons.QUEUED_MASK) != 0 && p.govChainId == block.chainid) {
            if (!_isPending(p.timelock, ref)) {
                emit ExitSkipped(id, reason, ExitReasons.SKIP_STALE);
                return;
            }
        }
        // Never revert here: a reverted callback is still billed and would block the rest of the batch.
        try IERC4626(p.vault).redeem(p.shares, p.owner, address(this)) returns (uint256 assets) {
            p.status = Status.Exited;
            emit Exited(id, p.owner, assets, reason, ref, originTx);
        } catch {
            if (!_joinWithdrawalQueue(id, p, reason, ref, originTx)) emit ExitFailed(id, reason, ref);
        }
    }

    /// @dev Vaults with a withdrawal queue (ERC-7540) cannot pay out in one transaction. For those,
    ///      file the redemption request at once, in the owner's name: the owner becomes the
    ///      controller of the request and collects from the vault when it is ready.
    function _joinWithdrawalQueue(uint256 id, Position storage p, uint8 reason, bytes32 ref, bytes32 originTx)
        private
        returns (bool)
    {
        uint256 held = IERC20(p.vault).balanceOf(address(this));
        try IERC7540Redeem(p.vault).requestRedeem(p.shares, p.owner, address(this)) returns (uint256 requestId) {
            // Only believe it if the shares really left this contract.
            if (IERC20(p.vault).balanceOf(address(this)) + p.shares != held) return false;
            p.status = Status.Exited;
            emit ExitQueued(id, p.owner, p.shares, reason, ref, originTx, requestId);
            return true;
        } catch {
            return false;
        }
    }

    /// @dev Asks the timelock whether `operationId` is scheduled and not yet executed or cancelled.
    ///      Understands OpenZeppelin's TimelockController and Compound-style timelocks.
    function _isPending(address timelock, bytes32 operationId) private view returns (bool) {
        if (timelock.code.length == 0) return false;
        (bool ok, bytes memory ret) =
            timelock.staticcall(abi.encodeWithSignature("isOperationPending(bytes32)", operationId));
        if (ok && ret.length == 32) return abi.decode(ret, (uint256)) != 0;
        // Compound-style timelocks keep the queue in a public mapping.
        (ok, ret) = timelock.staticcall(abi.encodeWithSignature("queuedTransactions(bytes32)", operationId));
        return ok && ret.length == 32 && abi.decode(ret, (uint256)) != 0;
    }

    // ---------------------------------------------------------------- funding

    /// @notice Settle any debt this contract owes the callback proxy from its own balance.
    function coverDebt() external {
        _coverDebt();
    }

    /// @notice Add to this contract's callback reserve. Anyone can top it up.
    function fundReserve() external payable {
        _fundReserve(msg.value);
    }

    // ---------------------------------------------------------------- views

    function positionsOf(address owner) external view returns (uint256[] memory) {
        return _positionsOf[owner];
    }

    /// @notice Current value of a position in the vault's asset, or zero once it is closed.
    function valueOf(uint256 id) external view returns (uint256) {
        Position storage p = positions[id];
        if (p.status != Status.Active) return 0;
        return IERC4626(p.vault).previewRedeem(p.shares);
    }

    // ---------------------------------------------------------------- internals

    function _open(address vault, uint256 shares, uint256 govChainId, address timelock, uint8 policy)
        private
        returns (uint256 id)
    {
        if (policy == 0 || (policy & ~ExitReasons.ALL) != 0) revert InvalidPolicy();
        if (timelock == address(0) && (policy & ExitReasons.QUEUED_MASK) != 0) revert InvalidPolicy();
        if (msg.value < ARM_FEE) revert FeeTooLow(msg.value, ARM_FEE);
        if (msg.value > 0) _fundReserve(msg.value);

        id = ++positionCount;
        positions[id] = Position({
            owner: msg.sender,
            govChainId: uint64(govChainId),
            policy: policy,
            status: Status.Active,
            vault: vault,
            timelock: timelock,
            shares: shares
        });
        _positionsOf[msg.sender].push(id);
        emit Armed(id, msg.sender, vault, uint64(govChainId), timelock, policy, shares);
    }

    function _ownedActive(uint256 id) private view returns (Position storage p) {
        p = positions[id];
        if (p.owner != msg.sender) revert NotOwner();
        if (p.status != Status.Active) revert NotActive();
    }

    function _fundReserve(uint256 amount) private {
        ICallbackProxy(address(_SERVICE_PROVIDER)).depositTo{value: amount}(address(this));
    }
}

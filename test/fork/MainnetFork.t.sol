// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

import {Base} from "../Base.t.sol";
import {ExitClauseGuard} from "../../src/ExitClauseGuard.sol";
import {ExitReasons as R} from "../../src/ExitReasons.sol";

/// @notice What would Exit Clause have done on Ethereum mainnet on the day a real vault's admin
///         change was queued?
/// @dev Each test forks Ethereum one block before a real governance transaction, arms a position
///      in the real vault with the vault's real asset, then has the real sender send the real
///      calldata again. The vault, its timelock, its governor and the token are the deployed
///      mainnet bytecode and state. What is simulated: Reactive Network's delivery (the test
///      relay, as in every other test), and the guard living on Ethereum next to the vault.
///
///      Needs an archive RPC:
///        MAINNET_RPC=https://eth.drpc.org forge test --match-path 'test/fork/*' -vv
///      Without MAINNET_RPC these tests pass without doing anything. A recorded run is in
///      research/mainnet-fork-run.txt.
contract MainnetForkTest is Base {
    string internal cases;
    bool internal enabled;

    function setUp() public override {
        enabled = bytes(vm.envOr("MAINNET_RPC", string(""))).length != 0;
        cases = vm.readFile("test/fixtures/mainnet-fork-cases.json");
    }

    /// @dev Transaction 0x59888879…a1ddf7, block 26,438,266. A DAO vote passed and its Governor
    ///      queued `transferOwnership` on the "Vote Lock vlSQUILL-OPEN" ERC-4626 vault in the
    ///      vault's timelock, with three days' notice.
    function test_fork_ownerChangeQueuedByADao_realVaultRedeems() public {
        if (!enabled) return;
        (IERC4626 vault_, TimelockController tl, bytes32 operationId) = _forkBefore("squill");
        IERC20 asset = IERC20(vault_.asset());
        assertEq(vault_.name(), "Vote Lock vlSQUILL-OPEN");
        assertEq(_ownerOf(address(vault_)), address(tl), "the timelock owns the vault");
        emit log_named_decimal_uint("vault assets at that block (SQUILL)", vault_.totalAssets(), 18);

        uint256 deposit = 50_000e18;
        uint256 id = _armReal(vault_, asset, deposit, tl, R.OWNER_CHANGE_QUEUED);
        assertEq(asset.balanceOf(alice), 0);

        _resend("squill");
        assertTrue(tl.isOperationPending(operationId), "the real timelock now holds the real operation");
        (, uint256 callbacks) = _pump();
        _pump(); // once more, so the relay has seen the logs of the callback itself
        assertEq(callbacks, 1);

        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(vault_.balanceOf(address(guard)), 0, "shares redeemed");
        assertFalse(tl.isOperationReady(operationId), "three days before the change can execute");
        assertEq(_ownerOf(address(vault_)), address(tl), "the owner has not changed yet");

        // This vault pays redemptions through an unstaking escrow. The redemption made by the guard
        // opened a lock there in the depositor's name: her tokens are out of the vault at once, and
        // hers to collect when the vault's unstaking period ends.
        (address escrow, uint256 lockId, address user, uint256 amount, uint256 unlockTime) = _lockCreated();
        assertEq(user, alice, "the lock belongs to the depositor, not to the guard");
        assertApproxEqRel(amount, deposit, 0.0001e18);
        emit log_named_decimal_uint("deposited (SQUILL)", deposit, 18);
        emit log_named_decimal_uint("moved out of the vault into the depositor's unstaking lock (SQUILL)", amount, 18);
        emit log_named_uint("days until the lock opens", (unlockTime - block.timestamp) / 1 days);

        vm.warp(unlockTime);
        (bool ok,) = escrow.call(abi.encodeWithSignature("claimLock(uint256)", lockId));
        assertTrue(ok, "claimed");
        emit log_named_decimal_uint("collected by the depositor (SQUILL)", asset.balanceOf(alice), 18);
        assertEq(asset.balanceOf(alice), amount);
    }

    /// @dev `LockCreated(uint256 lockId, address user, uint256 amount, uint256 unlockTime)` from the vault's escrow.
    function _lockCreated()
        private
        view
        returns (address escrow, uint256 lockId, address user, uint256 amount, uint256 unlockTime)
    {
        Vm.Log storage l = lastLog[keccak256("LockCreated(uint256,address,uint256,uint256)")];
        escrow = l.emitter;
        require(escrow != address(0), "no lock created");
        if (l.topics.length == 1) {
            (lockId, user, amount, unlockTime) = abi.decode(l.data, (uint256, address, uint256, uint256));
        } else {
            lockId = uint256(l.topics[1]);
            user = address(uint160(uint256(l.topics[2])));
            (amount, unlockTime) = abi.decode(l.data, (uint256, uint256));
        }
    }

    /// @dev Transaction 0x786b0f75…6b40d8, block 26,399,428. The timelock that owns the
    ///      "Bitwise Premium+" vault scheduled `upgradeToAndCall` on it with 24 hours' notice.
    ///      This vault does not pay out in one transaction (`redeem` reverts with
    ///      `UseRedeemShares()`), so there is no instant exit to make. The test pins down what
    ///      happens instead: the event is recognised, the vault refuses, the position is intact
    ///      and its owner can take the shares to use the vault's own withdrawal process.
    function test_fork_upgradeQueued_vaultWithoutInstantRedemption_positionIntact() public {
        if (!enabled) return;
        (IERC4626 vault_, TimelockController tl, bytes32 operationId) = _forkBefore("bitwise");
        IERC20 usdc = IERC20(vault_.asset());
        assertEq(vault_.name(), "Bitwise Premium+");
        assertEq(tl.getMinDelay(), 1 days);
        emit log_named_decimal_uint("vault assets at that block (USDC)", vault_.totalAssets(), 6);

        uint256 id = _armReal(vault_, usdc, 25_000e6, tl, R.UPGRADE_QUEUED);
        uint256 shares = vault_.balanceOf(address(guard));

        _resend("bitwise");
        assertTrue(tl.isOperationPending(operationId));
        (, uint256 callbacks) = _pump();
        assertEq(callbacks, 1, "the upgrade was recognised and an exit was ordered");

        assertEq(guardEvents[ExitClauseGuard.ExitFailed.selector], 1, "the vault refused to redeem");
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active));
        assertEq(vault_.balanceOf(address(guard)), shares, "nothing lost");
        assertEq(reactive.watchOf(id).status, 1, "still watching");

        vm.prank(alice);
        guard.disarm(id);
        assertEq(vault_.balanceOf(alice), shares, "the owner holds the shares again");
        emit log_named_decimal_uint("shares handed back to the owner", shares, 6);
    }

    /// @dev The same log delivered two days later, after the upgrade executed, moves nothing: the
    ///      guard asks the real timelock whether the operation is still pending.
    function test_fork_staleLog_isRefusedByTheRealTimelock() public {
        if (!enabled) return;
        address tl = vm.parseJsonAddress(cases, ".bitwise.timelock");
        IERC4626 vault_ = IERC4626(vm.parseJsonAddress(cases, ".bitwise.target"));
        vm.createSelectFork(vm.envString("MAINNET_RPC"), vm.parseJsonUint(cases, ".bitwise.block") + 14_400);
        super.setUp();
        bytes32 operationId = vm.parseJsonBytes32(cases, ".bitwise.operationId");
        assertTrue(TimelockController(payable(tl)).isOperationDone(operationId), "the upgrade has executed");

        uint256 id =
            _armReal(vault_, IERC20(vault_.asset()), 1_000e6, TimelockController(payable(tl)), R.UPGRADE_QUEUED);

        Vm.Log memory l;
        l.emitter = tl;
        l.topics = vm.parseJsonBytes32Array(cases, ".bitwise.topics");
        l.data = vm.parseJsonBytes(cases, ".bitwise.data");
        assertTrue(_feed(l, block.chainid, uint256(vm.parseJsonBytes32(cases, ".bitwise.txHash"))));
        _pump();

        assertEq(guardEvents[ExitClauseGuard.ExitSkipped.selector], 1, "guard refused: nothing is pending");
        assertEq(guardEvents[ExitClauseGuard.ExitFailed.selector], 0, "the vault was never asked");
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active));
    }

    // ------------------------------------------------------------ helpers

    function _forkBefore(string memory name)
        private
        returns (IERC4626 vault_, TimelockController tl, bytes32 operationId)
    {
        vm.createSelectFork(
            vm.envString("MAINNET_RPC"), vm.parseJsonUint(cases, string.concat(".", name, ".block")) - 1
        );
        super.setUp();
        vault_ = IERC4626(vm.parseJsonAddress(cases, string.concat(".", name, ".target")));
        tl = TimelockController(payable(vm.parseJsonAddress(cases, string.concat(".", name, ".timelock"))));
        operationId = vm.parseJsonBytes32(cases, string.concat(".", name, ".operationId"));
        assertFalse(tl.isOperation(operationId), "not queued yet");
    }

    function _armReal(IERC4626 vault_, IERC20 asset, uint256 amount, TimelockController tl, uint8 policy)
        private
        returns (uint256 id)
    {
        deal(address(asset), alice, amount);
        vm.startPrank(alice);
        asset.approve(address(guard), amount);
        id = guard.arm{value: FEE}(vault_, amount, block.chainid, address(tl), policy);
        vm.stopPrank();
        _pump();
        assertGt(vault_.balanceOf(address(guard)), 0, "the guard holds the vault's shares for her");
    }

    /// @dev The real sender sends the real calldata to the real contract, in the real block.
    function _resend(string memory name) private {
        vm.roll(vm.parseJsonUint(cases, string.concat(".", name, ".block")));
        vm.warp(block.timestamp + 12);
        vm.prank(vm.parseJsonAddress(cases, string.concat(".", name, ".sender")));
        (bool ok,) = vm.parseJsonAddress(cases, string.concat(".", name, ".to"))
            .call(vm.parseJsonBytes(cases, string.concat(".", name, ".input")));
        assertTrue(ok, "mainnet accepted the transaction again");
    }

    function _ownerOf(address target) private view returns (address) {
        (, bytes memory ret) = target.staticcall(abi.encodeWithSignature("owner()"));
        return abi.decode(ret, (address));
    }
}

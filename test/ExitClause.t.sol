// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Vm} from "forge-std/Test.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";

import {Base} from "./Base.t.sol";
import {ExitClauseGuard} from "../src/ExitClauseGuard.sol";
import {ExitClauseReactive} from "../src/ExitClauseReactive.sol";
import {ExitReasons as R} from "../src/ExitReasons.sol";
import {MockUSD} from "../src/demo/MockUSD.sol";
import {DemoGovernance} from "../src/demo/DemoGovernance.sol";
import {StuckVault} from "./mocks/StuckVault.sol";
import {QueueVault, LyingVault} from "./mocks/QueueVault.sol";

contract MockPortal {
    address public lastTo;
    bytes public lastData;

    function depositTransaction(address to, uint256, uint64, bool, bytes memory data) external payable {
        lastTo = to;
        lastData = data;
    }
}

contract ExitClauseTest is Base {
    uint8 internal constant ANY = R.ALL;

    // ------------------------------------------------------------ arming

    function test_arm_opensWatchAndSubscribes() public {
        assertEq(system.activeSubscriptions(), 2, "the guard and its own continuation event");
        uint256 id = _arm(alice, 500e6, ANY);
        _pump();

        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active));
        assertEq(guard.valueOf(id), 500e6);
        assertEq(_live(address(vault)), 1);
        // own continuation + guard + vault Upgraded + vault OwnershipTransferred + timelock CallScheduled + QueueTransaction
        assertEq(system.activeSubscriptions(), 6);
        assertEq(proxy.reserves(address(guard)), FEE, "fee prepaid to the callback reserve");

        ExitClauseReactive.Watch memory w = reactive.watchOf(id);
        assertEq(w.vault, address(vault));
        assertEq(w.timelock, address(timelock));
        assertEq(w.policy, ANY);
    }

    function test_arm_secondWatcherDoesNotResubscribe() public {
        _arm(alice, 100e6, ANY);
        _arm(bob, 100e6, ANY);
        _pump();
        assertEq(_live(address(vault)), 2);
        assertEq(system.activeSubscriptions(), 6);
    }

    function test_arm_rejectsBadInput() public {
        usd.mint(alice, 10e6);
        vm.startPrank(alice);
        usd.approve(address(guard), 10e6);
        IERC4626 v = IERC4626(address(vault));

        vm.expectRevert(ExitClauseGuard.InvalidPolicy.selector);
        guard.arm{value: FEE}(v, 10e6, block.chainid, address(timelock), 0);
        vm.expectRevert(ExitClauseGuard.InvalidPolicy.selector);
        guard.arm{value: FEE}(v, 10e6, block.chainid, address(timelock), 64);
        vm.expectRevert(ExitClauseGuard.InvalidPolicy.selector);
        guard.arm{value: FEE}(v, 10e6, block.chainid, address(0), R.UPGRADE_QUEUED);
        vm.expectRevert(abi.encodeWithSelector(ExitClauseGuard.FeeTooLow.selector, 0, FEE));
        guard.arm(v, 10e6, block.chainid, address(timelock), ANY);
        vm.expectRevert(ExitClauseGuard.ZeroAmount.selector);
        guard.arm{value: FEE}(v, 0, block.chainid, address(timelock), ANY);
        vm.stopPrank();
    }

    function test_armShares_existingDepositor() public {
        usd.mint(alice, 300e6);
        vm.startPrank(alice);
        usd.approve(address(vault), 300e6);
        uint256 shares = vault.deposit(300e6, alice);
        vault.approve(address(guard), shares);
        uint256 id =
            guard.armShares{value: FEE}(IERC4626(address(vault)), shares, block.chainid, address(timelock), ANY);
        vm.stopPrank();
        _pump();

        gov.queueUpgrade();
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(usd.balanceOf(alice), 300e6);
    }

    // ------------------------------------------------------------ the main loop

    function test_queuedUpgrade_exitsBeforeItExecutes() public {
        uint256 id = _arm(alice, 500e6, R.UPGRADE_QUEUED);
        _pump();

        bytes32 opId = gov.queueUpgrade();
        (uint256 reactions, uint256 callbacks) = _pump();

        // The guard's Exited event names the reason and the timelock operation that caused it.
        assertEq(guardEvents[ExitClauseGuard.Exited.selector], 1);
        (uint256 assets, uint8 reason, bytes32 ref,) =
            abi.decode(lastGuardEventData[ExitClauseGuard.Exited.selector], (uint256, uint8, bytes32, bytes32));
        assertEq(assets, 500e6);
        assertEq(reason, R.UPGRADE_QUEUED);
        assertEq(ref, opId);

        assertEq(callbacks, 1);
        assertEq(reactions, 2, "CallScheduled, then the guard's Exited");
        assertEq(usd.balanceOf(alice), 500e6, "funds are back with the owner");
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
        assertTrue(timelock.isOperationPending(opId), "the upgrade has not executed yet");

        // The loop closes: the last watcher left, so the reactive contract stops watching the vault.
        assertEq(_live(address(vault)), 0);
        assertEq(system.activeSubscriptions(), 2);
        assertEq(reactive.watchOf(id).status, 0);
    }

    function test_policy_decidesWhoLeavesAndWhen() public {
        uint256 early = _arm(alice, 100e6, R.UPGRADE_QUEUED); // leave when an upgrade is queued
        uint256 late = _arm(bob, 100e6, R.UPGRADE_QUEUED | R.UPGRADED); // also leaves at queue time
        address carol = makeAddr("carol");
        vm.deal(carol, 1 ether);
        uint256 onlyDone = _arm(carol, 100e6, R.UPGRADED); // leave only once the code really changes
        address dave = makeAddr("dave");
        vm.deal(dave, 1 ether);
        uint256 ownerOnly = _arm(dave, 100e6, R.OWNER_CHANGED); // does not care about upgrades
        _pump();

        gov.queueUpgrade();
        _pump();
        assertEq(uint8(_status(early)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(uint8(_status(late)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(uint8(_status(onlyDone)), uint8(ExitClauseGuard.Status.Active));
        assertEq(uint8(_status(ownerOnly)), uint8(ExitClauseGuard.Status.Active));

        vm.warp(block.timestamp + DELAY);
        gov.executeLast();
        assertEq(vault.version(), "B");
        _pump();
        assertEq(uint8(_status(onlyDone)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(uint8(_status(ownerOnly)), uint8(ExitClauseGuard.Status.Active));
        assertEq(usd.balanceOf(carol), 100e6);
        assertEq(_live(address(vault)), 1);
    }

    function test_classifiesQueuedCalls() public {
        uint256 a = _arm(alice, 100e6, R.OWNER_CHANGE_QUEUED);
        uint256 b = _arm(bob, 100e6, R.OTHER_CALL_QUEUED);
        _pump();

        gov.queueUpgrade(); // neither opted into upgrades
        _pump();
        assertEq(uint8(_status(a)), uint8(ExitClauseGuard.Status.Active));
        assertEq(uint8(_status(b)), uint8(ExitClauseGuard.Status.Active));

        gov.queueParameterChange(1e12);
        _pump();
        assertEq(uint8(_status(a)), uint8(ExitClauseGuard.Status.Active));
        assertEq(uint8(_status(b)), uint8(ExitClauseGuard.Status.Exited));

        gov.queueOwnershipTransfer();
        _pump();
        assertEq(uint8(_status(a)), uint8(ExitClauseGuard.Status.Exited));
    }

    function test_ownerChanged_exits() public {
        uint256 id = _arm(alice, 100e6, R.OWNER_CHANGED);
        _pump();
        gov.queueOwnershipTransfer();
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active), "queued only, not opted in");

        vm.warp(block.timestamp + DELAY);
        gov.executeLast();
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
    }

    function test_proxyAdminUpgrade_isRecognised() public {
        uint256 id = _arm(alice, 100e6, R.UPGRADE_QUEUED);
        _pump();

        // A transparent proxy is upgraded through its ProxyAdmin: the vault is an argument, not the target.
        address proxyAdmin = makeAddr("proxyAdmin");
        bytes memory data =
            abi.encodeWithSignature("upgradeAndCall(address,address,bytes)", address(vault), address(0xC0DE), "");
        vm.prank(address(gov));
        timelock.schedule(proxyAdmin, 0, data, bytes32(0), bytes32(uint256(77)), DELAY);
        _pump();

        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
    }

    function test_unrelatedTimelockCall_isIgnored() public {
        uint256 id = _arm(alice, 100e6, ANY);
        _pump();
        vm.prank(address(gov));
        timelock.schedule(makeAddr("other"), 0, hex"12345678", bytes32(0), bytes32(uint256(1)), DELAY);
        (, uint256 callbacks) = _pump();
        assertEq(callbacks, 0);
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active));
    }

    // ------------------------------------------------------------ the guard checks for itself

    function test_cancelledOperation_guardRefuses_thenRealOneExits() public {
        uint256 id = _arm(alice, 100e6, R.UPGRADE_QUEUED);
        _pump();

        gov.queueUpgradeThenCancel();
        _pump();
        assertEq(guardEvents[ExitClauseGuard.ExitSkipped.selector], 1);
        (uint8 reason, uint8 why) = abi.decode(lastGuardEventData[ExitClauseGuard.ExitSkipped.selector], (uint8, uint8));
        assertEq(reason, R.UPGRADE_QUEUED);
        assertEq(why, R.SKIP_STALE);
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active), "funds stay in the vault");
        assertEq(reactive.watchOf(id).status, 1, "watch re-opened");

        gov.queueUpgrade();
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
    }

    function test_exit_onlyThroughProxy() public {
        uint256 id = _arm(alice, 100e6, ANY);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), address(proxy)));
        guard.exit(address(reactive), ids, R.UPGRADED, 0, 0);
    }

    function test_exit_onlyFromOurReactiveContract() public {
        uint256 id = _arm(alice, 100e6, ANY);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        bytes memory payload = abi.encodeCall(guard.exit, (address(0), ids, R.UPGRADED, bytes32(0), bytes32(0)));
        address impostor = makeAddr("impostor");
        assertFalse(proxy.deliver(impostor, address(guard), 1_000_000, payload));
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active));
    }

    function test_exit_cannotUseAReasonTheOwnerDidNotChoose() public {
        uint256 id = _arm(alice, 100e6, R.UPGRADE_QUEUED);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        bytes memory payload = abi.encodeCall(guard.exit, (address(0), ids, R.UPGRADED, bytes32(0), bytes32(0)));
        vm.expectEmit(true, false, false, true, address(guard));
        emit ExitClauseGuard.ExitSkipped(id, R.UPGRADED, R.SKIP_NOT_IN_POLICY);
        assertTrue(proxy.deliver(address(reactive), address(guard), 1_000_000, payload));
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active));
    }

    function test_react_onlySystem() public {
        IReactive.LogRecord memory rec;
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM_ADDR));
        reactive.react(rec);
    }

    function test_setGuard_onceAndOwnerOnly() public {
        vm.expectRevert(ExitClauseReactive.GuardAlreadySet.selector);
        reactive.setGuard(address(1));
        vm.prank(alice);
        vm.expectRevert(ExitClauseReactive.NotOwner.selector);
        reactive.setGuard(address(1));
    }

    // ------------------------------------------------------------ the owner is always in control

    function test_withdraw_byHand_closesTheWatch() public {
        uint256 id = _arm(alice, 250e6, ANY);
        _pump();
        vm.prank(alice);
        guard.withdraw(id);
        _pump();
        assertEq(usd.balanceOf(alice), 250e6);
        assertEq(_live(address(vault)), 0);
        assertEq(system.activeSubscriptions(), 2);
    }

    function test_disarm_returnsShares() public {
        uint256 id = _arm(alice, 250e6, ANY);
        _pump();
        vm.prank(alice);
        guard.disarm(id);
        _pump();
        assertEq(vault.balanceOf(alice), vault.previewDeposit(250e6));
        assertEq(_live(address(vault)), 0);

        gov.queueUpgrade();
        (, uint256 callbacks) = _pump();
        assertEq(callbacks, 0, "nothing left to protect");
    }

    function test_onlyOwnerCanWithdrawOrDisarm() public {
        uint256 id = _arm(alice, 100e6, ANY);
        vm.startPrank(bob);
        vm.expectRevert(ExitClauseGuard.NotOwner.selector);
        guard.withdraw(id);
        vm.expectRevert(ExitClauseGuard.NotOwner.selector);
        guard.disarm(id);
        vm.stopPrank();
    }

    function test_closedPosition_cannotBeClosedTwice() public {
        uint256 id = _arm(alice, 100e6, ANY);
        vm.startPrank(alice);
        guard.withdraw(id);
        vm.expectRevert(ExitClauseGuard.NotActive.selector);
        guard.withdraw(id);
        vm.expectRevert(ExitClauseGuard.NotActive.selector);
        guard.disarm(id);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ scale and ordering

    function test_manyPositions_exitInBatches() public {
        uint256 n = 23;
        address[] memory users = new address[](n);
        for (uint256 i = 0; i < n; ++i) {
            users[i] = makeAddr(string(abi.encodePacked("user", vm.toString(i))));
            vm.deal(users[i], 1 ether);
            _arm(users[i], 10e6, i % 4 == 3 ? R.OWNER_CHANGED : R.UPGRADE_QUEUED);
        }
        _pump();
        assertEq(_live(address(vault)), n);

        gov.queueUpgrade();
        (, uint256 callbacks) = _pump();

        uint256 stayed;
        for (uint256 i = 0; i < n; ++i) {
            if (i % 4 == 3) {
                ++stayed;
                assertEq(usd.balanceOf(users[i]), 0);
            } else {
                assertEq(usd.balanceOf(users[i]), 10e6);
            }
        }
        assertEq(_live(address(vault)), stayed);
        assertEq(callbacks, 4, "18 exits in batches of 5");
    }

    function test_armedAfterTheEvent_isNotAffected() public {
        uint256 before = _arm(alice, 100e6, R.UPGRADE_QUEUED);
        _pump();
        gov.queueUpgrade();
        uint256 afterwards = _arm(bob, 100e6, R.UPGRADE_QUEUED); // armed before the network reacts
        _pump();
        assertEq(uint8(_status(before)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(uint8(_status(afterwards)), uint8(ExitClauseGuard.Status.Active));
    }

    function test_duplicateLog_isIgnored() public {
        _arm(alice, 100e6, R.UPGRADE_QUEUED);
        _arm(bob, 100e6, R.UPGRADED);
        _pump();

        gov.queueUpgrade();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 delivered;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (_feed(logs[i], block.chainid, 42)) ++delivered;
            _feed(logs[i], block.chainid, 42); // same transaction hash and log index again
        }
        assertEq(delivered, 1);
        assertEq(system.pendingRequests(), 1, "one callback, not two");
        (,, uint256 trips,) = reactive.vaultState(address(vault));
        assertEq(trips, 1);
    }

    function test_rewatchAfterEveryoneLeft() public {
        uint256 first = _arm(alice, 100e6, R.UPGRADE_QUEUED);
        _pump();
        gov.queueUpgrade();
        _pump();
        assertEq(uint8(_status(first)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(system.activeSubscriptions(), 2);

        uint256 second = _arm(bob, 100e6, R.UPGRADE_QUEUED);
        _pump();
        assertEq(system.activeSubscriptions(), 6, "subscribed again");
        assertEq(uint8(_status(second)), uint8(ExitClauseGuard.Status.Active), "old event does not apply");

        gov.queueUpgrade();
        _pump();
        assertEq(uint8(_status(second)), uint8(ExitClauseGuard.Status.Exited));
    }

    // ------------------------------------------------------------ failure paths

    function test_vaultRefusesRedemption_positionSurvives() public {
        StuckVault stuck = new StuckVault(usd);
        uint256 id = _armOn(alice, IERC4626(address(stuck)), 100e6, 0, address(0), R.UPGRADED);
        _pump();

        stuck.setFrozen(true);
        stuck.fakeUpgrade();
        _pump();
        assertEq(guardEvents[ExitClauseGuard.ExitFailed.selector], 1);
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active));
        assertEq(reactive.watchOf(id).status, 1, "watch re-opened for the next event");

        // The owner can still take the shares, and a later event tries again.
        stuck.setFrozen(false);
        stuck.fakeUpgrade();
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(usd.balanceOf(alice), 100e6);
    }

    /// @dev A vault with a withdrawal queue cannot pay out in one transaction. The guard files the
    ///      redemption request the moment the event fires, with the owner as its controller.
    function test_withdrawalQueueVault_requestFiledInOwnersName() public {
        QueueVault q = new QueueVault(usd);
        uint256 id = _armOn(alice, IERC4626(address(q)), 100e6, 0, address(0), R.UPGRADED);
        _pump();

        q.fakeUpgrade();
        _pump();
        assertEq(guardEvents[ExitClauseGuard.ExitQueued.selector], 1);
        assertEq(guardEvents[ExitClauseGuard.ExitFailed.selector], 0);
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(q.balanceOf(address(guard)), 0, "the shares left the guard");
        assertEq(q.pendingShares(alice), 100e6, "alice controls the request, not the guard");
        assertEq(_live(address(q)), 0, "watch closed");

        vm.prank(alice);
        q.claim(alice);
        assertEq(usd.balanceOf(alice), 100e6);
    }

    /// @dev A vault that claims to have queued the redemption but kept the shares where they were
    ///      does not get the position marked as closed.
    function test_withdrawalQueueVault_thatDoesNothing_isNotBelieved() public {
        LyingVault liar = new LyingVault(usd);
        uint256 id = _armOn(alice, IERC4626(address(liar)), 100e6, 0, address(0), R.UPGRADED);
        _pump();

        liar.fakeUpgrade();
        _pump();
        assertEq(guardEvents[ExitClauseGuard.ExitQueued.selector], 0);
        assertEq(guardEvents[ExitClauseGuard.ExitFailed.selector], 1);
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active));

        vm.prank(alice);
        guard.disarm(id); // the shares are still hers to take
        assertEq(liar.balanceOf(alice), 100e6);
    }

    function test_lostCallback_canBeRetried() public {
        uint256 id = _arm(alice, 100e6, R.UPGRADE_QUEUED);
        _pump();

        dropCallbacks = true;
        gov.queueUpgrade();
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active));
        assertEq(reactive.watchOf(id).status, 2, "exit requested, no answer");

        vm.expectRevert(ExitClauseReactive.NothingToRetry.selector);
        reactive.retry(id);

        dropCallbacks = false;
        vm.warp(block.timestamp + 30); // still inside the timelock delay
        vm.expectRevert(ExitClauseReactive.NothingToRetry.selector);
        reactive.retry(id);
        vm.warp(block.timestamp + 91);
        // The operation is ready but not executed, so it is still pending and the exit still applies.
        vm.prank(bob); // anyone may retry
        reactive.retry(id);
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
    }

    // ------------------------------------------------------------ governance on another chain

    function test_timelockOnAnotherChain() public {
        uint256 l1 = 11155111;
        address l1Timelock = makeAddr("l1Timelock");
        uint256 id = _armOn(alice, IERC4626(address(vault)), 100e6, l1, l1Timelock, R.UPGRADE_QUEUED);
        _pump();
        assertTrue(
            system.matches(
                address(reactive),
                l1,
                l1Timelock,
                uint256(keccak256("CallScheduled(bytes32,uint256,address,uint256,bytes,bytes32,uint256)"))
            )
        );

        // The same event from the vault's own chain is a different timelock: ignored.
        Vm.Log memory l = _callScheduled(l1Timelock, address(vault));
        assertFalse(_feed(l, block.chainid, 7));

        assertTrue(_feed(l, l1, 8));
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(usd.balanceOf(alice), 100e6);
    }

    /// @dev The production shape: a timelock on Ethereum administers a vault on an OP Stack chain by
    ///      sending it a deposit transaction through the OptimismPortal. Uses the real contracts'
    ///      events; only the chain id of the governance side is simulated.
    function test_l1Governance_throughOptimismPortal() public {
        uint256 l1 = 11155111;
        MockPortal portal = new MockPortal();
        DemoGovernance l1Gov = new DemoGovernance(DELAY, address(portal));
        address l1Timelock = address(l1Gov.timelock());
        l1Gov.configure(address(vault), address(1), address(2));

        uint256 upgrades = _armOn(alice, IERC4626(address(vault)), 100e6, l1, l1Timelock, R.UPGRADE_QUEUED);
        uint256 owners = _armOn(bob, IERC4626(address(vault)), 100e6, l1, l1Timelock, R.OWNER_CHANGE_QUEUED);
        _pump();

        // 1. An ordinary parameter change is queued on Ethereum: nobody opted into that.
        vm.getRecordedLogs();
        l1Gov.queueParameterChange(5);
        _feedAll(l1);
        _pump();
        assertEq(uint8(_status(upgrades)), uint8(ExitClauseGuard.Status.Active));
        assertEq(uint8(_status(owners)), uint8(ExitClauseGuard.Status.Active));

        // 2. An upgrade is queued on Ethereum, wrapped in a portal deposit: the nested call is read.
        l1Gov.queueUpgrade();
        _feedAll(l1);
        _pump();
        assertEq(uint8(_status(upgrades)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(uint8(_status(owners)), uint8(ExitClauseGuard.Status.Active));
        assertEq(usd.balanceOf(alice), 100e6);

        // 3. An ownership transfer is queued the same way.
        l1Gov.queueOwnershipTransfer();
        _feedAll(l1);
        _pump();
        assertEq(uint8(_status(owners)), uint8(ExitClauseGuard.Status.Exited));

        // The operation really does reach the portal when executed.
        vm.warp(block.timestamp + DELAY);
        l1Gov.executeLast();
        assertEq(portal.lastTo(), address(vault));
        assertEq(bytes4(portal.lastData()), bytes4(keccak256("transferOwnership(address)")));
    }

    function test_malformedPortalCall_doesNotRevert() public {
        uint256 id = _arm(alice, 100e6, R.OTHER_CALL_QUEUED);
        _pump();
        // depositTransaction selector, the vault as first argument, then garbage.
        bytes memory data = abi.encodePacked(bytes4(0xe9e05c42), abi.encode(address(vault)), hex"ffff");
        vm.prank(address(gov));
        timelock.schedule(makeAddr("portal"), 0, data, bytes32(0), bytes32(uint256(9)), DELAY);
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited), "treated as an ordinary call on the vault");
    }

    /// @dev Feeds every recorded log to the reactive contract as if it came from `chainId`.
    function _feedAll(uint256 chainId) private {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            _feed(logs[i], chainId, ++fakeTx);
        }
    }

    function _callScheduled(address emitter, address target) private pure returns (Vm.Log memory l) {
        l.emitter = emitter;
        l.topics = new bytes32[](3);
        l.topics[0] = keccak256("CallScheduled(bytes32,uint256,address,uint256,bytes,bytes32,uint256)");
        l.topics[1] = bytes32(uint256(0xabc));
        l.topics[2] = bytes32(0);
        l.data = abi.encode(
            target,
            uint256(0),
            abi.encodeWithSignature("upgradeToAndCall(address,bytes)", address(1), ""),
            bytes32(0),
            uint256(60)
        );
    }

    // ------------------------------------------------------------ fuzz

    function testFuzz_fundsOnlyEverReachTheOwner(uint96 amount, uint8 policy) public {
        amount = uint96(bound(amount, 1, 10_000e6));
        policy = uint8(bound(policy, 1, R.ALL));
        uint256 id = _arm(alice, amount, policy);
        _pump();

        gov.queueUpgrade();
        _pump();
        vm.warp(block.timestamp + DELAY);
        gov.executeLast();
        _pump();

        bool shouldExit = (policy & (R.UPGRADE_QUEUED | R.UPGRADED)) != 0;
        assertEq(uint8(_status(id)), uint8(shouldExit ? ExitClauseGuard.Status.Exited : ExitClauseGuard.Status.Active));
        assertEq(usd.balanceOf(alice), shouldExit ? amount : 0);
        assertEq(usd.balanceOf(address(guard)), 0);
        assertEq(usd.balanceOf(address(reactive)), 0);
    }

    /// The deployer can take back the contract's unspent lREACT, and nobody else can.
    function test_sweep_onlyTheDeployer_onlyItsOwnBalance() public {
        vm.deal(address(reactive), 1 ether);
        address payable sink = payable(makeAddr("sink"));

        vm.prank(alice);
        vm.expectRevert(ExitClauseReactive.NotOwner.selector);
        reactive.sweep(sink, 1 ether);

        reactive.sweep(sink, 0.4 ether);
        assertEq(sink.balance, 0.4 ether);
        assertEq(address(reactive).balance, 0.6 ether);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Vm} from "forge-std/Test.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";

import {Base} from "./Base.t.sol";
import {ExitClauseGuard} from "../src/ExitClauseGuard.sol";
import {ExitClauseReactive} from "../src/ExitClauseReactive.sol";
import {ExitReasons as R} from "../src/ExitReasons.sol";
import {QueuedCalls} from "../src/QueuedCalls.sol";
import {StuckVault} from "./mocks/StuckVault.sol";
import {MockCompoundTimelock} from "./mocks/MockCompoundTimelock.sol";

/// @dev Exposes the library so its functions can be called with arbitrary input.
contract QueuedCallsHarness {
    function bytesArg(bytes memory callData, uint256 slot) external pure returns (bytes memory) {
        return QueuedCalls.bytesArg(callData, slot);
    }

    function strongestKind(bytes memory callData) external pure returns (uint8) {
        return QueuedCalls.strongestKind(callData);
    }
}

/// @notice The ways a queued call reaches a vault: every bridge route, a change to the timelock's
///         own rules, wrappers nobody taught the contract, and Compound-style timelocks.
contract RoutesTest is Base {
    uint256 internal constant L1 = 1;
    address internal l1Timelock = makeAddr("l1Timelock");
    address internal l2Vault; // the demo vault, administered from "Ethereum" in these tests
    address internal newImpl = address(0xC0DE);

    bytes32 internal constant TRIPPED = keccak256("Tripped(address,uint8,bytes32,bytes32,uint256,uint8)");

    function setUp() public override {
        super.setUp();
        l2Vault = address(vault);
    }

    // ------------------------------------------------------------ bridges

    function test_arbitrumRetryableTicket() public {
        bytes memory inner = abi.encodeWithSignature("upgradeToAndCall(address,bytes)", newImpl, "");
        bytes memory data = abi.encodeWithSignature(
            "createRetryableTicket(address,uint256,uint256,address,address,uint256,uint256,bytes)",
            l2Vault,
            0,
            1e15,
            alice,
            alice,
            300_000,
            1e9,
            inner
        );
        _expectExitThroughBridge(makeAddr("arbitrumInbox"), data, R.UPGRADE_QUEUED);
    }

    function test_arbitrumUnsafeRetryableTicket() public {
        bytes memory inner = abi.encodeWithSignature("transferOwnership(address)", bob);
        bytes memory data = abi.encodeWithSignature(
            "unsafeCreateRetryableTicket(address,uint256,uint256,address,address,uint256,uint256,bytes)",
            l2Vault,
            0,
            1e15,
            alice,
            alice,
            300_000,
            1e9,
            inner
        );
        _expectExitThroughBridge(makeAddr("arbitrumInbox"), data, R.OWNER_CHANGE_QUEUED);
    }

    function test_opStackMessenger() public {
        bytes memory inner = abi.encodeWithSignature("upgradeTo(address)", newImpl);
        bytes memory data = abi.encodeWithSignature("sendMessage(address,bytes,uint32)", l2Vault, inner, 200_000);
        _expectExitThroughBridge(makeAddr("l1CrossDomainMessenger"), data, R.UPGRADE_QUEUED);
    }

    function test_opStackPortal() public {
        bytes memory inner = abi.encodeWithSignature("setFee(uint256)", 5);
        bytes memory data = abi.encodeWithSignature(
            "depositTransaction(address,uint256,uint64,bool,bytes)", l2Vault, 0, 200_000, false, inner
        );
        _expectExitThroughBridge(makeAddr("optimismPortal"), data, R.OTHER_CALL_QUEUED);
    }

    function test_polygonFxRoot() public {
        bytes memory inner = abi.encodeWithSignature("grantRole(bytes32,address)", bytes32(0), bob);
        bytes memory data = abi.encodeWithSignature("sendMessageToChild(address,bytes)", l2Vault, inner);
        _expectExitThroughBridge(makeAddr("fxRoot"), data, R.OWNER_CHANGE_QUEUED);
    }

    /// @dev The bridge carries a call to the vault's ProxyAdmin on the other chain.
    function test_bridgeThenProxyAdmin() public {
        bytes memory inner = abi.encodeWithSignature("upgradeAndCall(address,address,bytes)", l2Vault, newImpl, "");
        bytes memory data =
            abi.encodeWithSignature("sendMessage(address,bytes,uint32)", makeAddr("l2ProxyAdmin"), inner, 200_000);
        uint256 id = _armOn(alice, IERC4626(l2Vault), 100e6, L1, l1Timelock, R.UPGRADE_QUEUED);
        _pump();
        _queue(l1Timelock, L1, makeAddr("l1CrossDomainMessenger"), data);
        (address v, uint8 reason,) = _lastTrip();
        assertEq(v, l2Vault);
        assertEq(reason, R.UPGRADE_QUEUED);
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
    }

    /// @dev A bridge call for some other contract on the other chain is none of our business.
    function test_bridgeToAnotherContract_isIgnored() public {
        uint256 id = _armOn(alice, IERC4626(l2Vault), 100e6, L1, l1Timelock, R.ALL);
        _pump();
        bytes memory inner = abi.encodeWithSignature("upgradeTo(address)", newImpl);
        bytes memory data = abi.encodeWithSignature("sendMessage(address,bytes,uint32)", makeAddr("other"), inner, 1);
        _queue(l1Timelock, L1, makeAddr("l1CrossDomainMessenger"), data);
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active));
        (,, uint256 trips,) = reactive.vaultState(l2Vault);
        assertEq(trips, 0);
    }

    // ------------------------------------------------------------ unknown wrappers

    /// @dev Many DAOs route calls through an executor contract. The decoder does not know its ABI,
    ///      but the vault's address and the upgrade selector are both in the call.
    function test_unknownWrapper_vaultMentioned() public {
        uint256 id = _armOn(alice, IERC4626(l2Vault), 100e6, L1, l1Timelock, R.UPGRADE_QUEUED);
        _pump();
        bytes memory inner = abi.encodeWithSignature("upgradeToAndCall(address,bytes)", newImpl, "");
        bytes memory data = abi.encodeWithSignature("execute(address,bytes)", l2Vault, inner);
        _queue(l1Timelock, L1, makeAddr("upgradeExecutor"), data);
        (address v, uint8 reason, uint8 route) = _lastTrip();
        assertEq(v, l2Vault);
        assertEq(reason, R.UPGRADE_QUEUED);
        assertEq(route, QueuedCalls.ROUTE_MENTION);
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
    }

    /// @dev Two levels of unknown wrapping, then a bridge nobody listed.
    function test_unknownWrapper_nested() public {
        uint256 id = _armOn(alice, IERC4626(l2Vault), 100e6, L1, l1Timelock, R.OTHER_CALL_QUEUED);
        _pump();
        bytes memory inner = abi.encodeWithSignature("setFee(uint256)", 5);
        bytes memory mid = abi.encodeWithSignature("relay(uint256,address,bytes)", 42161, l2Vault, inner);
        bytes memory data = abi.encodeWithSignature("execute(address,uint256,bytes)", makeAddr("relayer"), 0, mid);
        _queue(l1Timelock, L1, makeAddr("executor"), data);
        (address v, uint8 reason, uint8 route) = _lastTrip();
        assertEq(v, l2Vault);
        assertEq(reason, R.OTHER_CALL_QUEUED);
        assertEq(route, QueuedCalls.ROUTE_MENTION);
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
    }

    /// @dev An address that merely contains the vault's bytes at an odd position is not a mention.
    function test_unknownWrapper_noFalseMatchOnUnalignedBytes() public {
        uint256 id = _armOn(alice, IERC4626(l2Vault), 100e6, L1, l1Timelock, R.ALL);
        _pump();
        bytes memory data = abi.encodePacked(bytes4(0x12345678), bytes1(0x01), abi.encode(l2Vault), bytes32(0));
        _queue(l1Timelock, L1, makeAddr("executor"), data);
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active));
    }

    // ------------------------------------------------------------ the timelock's own rules

    /// @dev The notice period itself is the thing being changed. Everyone watching through this
    ///      timelock is concerned, whichever vault they are in.
    function test_timelockShortensItsOwnDelay() public {
        StuckVault second = new StuckVault(usd);
        uint256 a = _armOn(alice, IERC4626(l2Vault), 100e6, L1, l1Timelock, R.TIMELOCK_CHANGE_QUEUED);
        uint256 b = _armOn(bob, IERC4626(address(second)), 100e6, L1, l1Timelock, R.TIMELOCK_CHANGE_QUEUED);
        uint256 notOptedIn = _armOn(bob, IERC4626(l2Vault), 100e6, L1, l1Timelock, R.UPGRADE_QUEUED);
        _pump();
        assertEq(reactive.timelockVaults(L1, l1Timelock).length, 2);

        _queue(l1Timelock, L1, l1Timelock, abi.encodeWithSignature("updateDelay(uint256)", 0));
        _pump();
        assertEq(uint8(_status(a)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(uint8(_status(b)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(uint8(_status(notOptedIn)), uint8(ExitClauseGuard.Status.Active));
        assertEq(reactive.timelockVaults(L1, l1Timelock).length, 1, "second vault forgotten with its last watcher");
    }

    /// @dev On the vault's own chain the guard checks the operation is still pending, as for any queued call.
    function test_timelockChange_sameChain_guardChecksPending() public {
        uint256 id = _arm(alice, 100e6, R.TIMELOCK_CHANGE_QUEUED);
        _pump();
        bytes memory data = abi.encodeWithSignature("updateDelay(uint256)", 1);
        vm.prank(address(gov));
        timelock.schedule(address(timelock), 0, data, bytes32(0), bytes32(uint256(5)), DELAY);
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
    }

    /// @dev One mainnet timelock in the scan owns 28 vaults. Nothing limits how many a timelock
    ///      change reaches: the contract works through them over as many transactions as it needs.
    function test_manyVaultsBehindOneTimelock_allOfThemExit() public {
        uint256 n = 28;
        uint256[] memory ids = new uint256[](n);
        for (uint256 i = 0; i < n; ++i) {
            ids[i] =
                _armOn(alice, IERC4626(address(new StuckVault(usd))), 10e6, L1, l1Timelock, R.TIMELOCK_CHANGE_QUEUED);
        }
        _pump();
        networkGas = true; // every reactive transaction gets 900,000 gas, as on the network
        _queue(l1Timelock, L1, l1Timelock, abi.encodeWithSignature("updateDelay(uint256)", 0));
        (uint256 reactions,) = _pump();
        emit log_named_uint("reactive transactions for 28 vaults", reactions + 1);
        for (uint256 i = 0; i < n; ++i) {
            assertEq(uint8(_status(ids[i])), uint8(ExitClauseGuard.Status.Exited));
        }
        assertEq(reactive.backlog().length, 0);
        assertEq(reactive.pendingTimelockChanges(), 0);
        assertEq(reactive.timelockVaults(L1, l1Timelock).length, 0);
    }

    /// @dev A reactive transaction that runs short of gas leaves vaults in the backlog and says so
    ///      with an event it is itself subscribed to, so the network hands it another transaction.
    function test_backlog_contractAsksForAnotherTurn() public {
        StuckVault second = new StuckVault(usd);
        uint256 a = _armOn(alice, IERC4626(l2Vault), 100e6, L1, l1Timelock, R.TIMELOCK_CHANGE_QUEUED);
        uint256 b = _armOn(bob, IERC4626(address(second)), 100e6, L1, l1Timelock, R.TIMELOCK_CHANGE_QUEUED);
        _pump();

        Vm.Log memory l = _callScheduled(l1Timelock, l1Timelock, abi.encodeWithSignature("updateDelay(uint256)", 0));
        vm.prank(SYSTEM_ADDR);
        // Enough gas to record both trips, not enough to start any exit.
        reactive.react{gas: 560_000}(_record(l, L1, ++fakeTx));
        assertEq(reactive.backlog().length, 2, "both vaults waiting");
        assertEq(system.pendingRequests(), 0);

        // No one calls anything: the relay delivers the contract's own event back to it.
        (uint256 reactions,) = _pump();
        assertGt(reactions, 0);
        assertEq(reactive.backlog().length, 0);
        assertEq(uint8(_status(a)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(uint8(_status(b)), uint8(ExitClauseGuard.Status.Exited));
    }

    function test_poke_anyoneCanDrainTheBacklog() public {
        StuckVault second = new StuckVault(usd);
        _armOn(alice, IERC4626(l2Vault), 100e6, L1, l1Timelock, R.TIMELOCK_CHANGE_QUEUED);
        _armOn(bob, IERC4626(address(second)), 100e6, L1, l1Timelock, R.TIMELOCK_CHANGE_QUEUED);
        _pump();
        Vm.Log memory l = _callScheduled(l1Timelock, l1Timelock, abi.encodeWithSignature("updateDelay(uint256)", 0));
        vm.prank(SYSTEM_ADDR);
        reactive.react{gas: 560_000}(_record(l, L1, ++fakeTx));

        vm.prank(bob);
        reactive.poke();
        assertEq(reactive.backlog().length, 0);
        assertEq(system.pendingRequests(), 2);
    }

    // ------------------------------------------------------------ the 900,000 gas ceiling

    /// @dev Reactive Network gives a reactive transaction 900,000 gas. These are the heaviest
    ///      reactions the contract can be made to do, run with cold storage inside that allowance.
    ///      The figures are upper bounds: the test system contract keeps each callback request in
    ///      storage (about 286,000 gas for five positions), far more than the real one charges. On
    ///      Lasna a five-position batch cost 296,074 gas in total (transaction 0x20b61a16…086e7d).
    uint256 internal constant REACTIVE_GAS = 900_000;

    function test_gas_timelockChangeAcrossFullVaults() public {
        uint256 n = 3;
        for (uint256 i = 0; i < n; ++i) {
            IERC4626 v = IERC4626(address(new StuckVault(usd)));
            for (uint256 j = 0; j < reactive.MAX_BATCH(); ++j) {
                _armOn(alice, v, 10e6, L1, l1Timelock, R.TIMELOCK_CHANGE_QUEUED);
            }
        }
        _pump();
        Vm.Log memory l = _callScheduled(l1Timelock, l1Timelock, abi.encodeWithSignature("updateDelay(uint256)", 0));
        uint256 used = _reactCold(l, L1);
        emit log_named_uint("timelock change, 3 vaults x 5 positions", used);
        networkGas = true;
        _pump();
        assertEq(guardEvents[ExitClauseGuard.Exited.selector], n * reactive.MAX_BATCH());
    }

    function test_gas_largestUnknownWrapper() public {
        _armOn(alice, IERC4626(l2Vault), 10e6, L1, l1Timelock, R.ALL);
        _pump();
        // 4 kB of address-like words, none of them watched: every lookup is spent and nothing is found.
        bytes memory data = abi.encodePacked(bytes4(0xdeadbeef));
        for (uint256 i = 0; i < 160; ++i) {
            data = abi.encodePacked(data, uint256(uint160(uint256(keccak256(abi.encode(i))))));
        }
        uint256 used = _reactCold(_callScheduled(l1Timelock, makeAddr("executor"), data), L1);
        emit log_named_uint("unknown wrapper, 5 kB, nothing found", used);
    }

    function test_gas_unknownWrapper_threeVaultsFoundLast() public {
        address[3] memory vs;
        for (uint256 i = 0; i < 3; ++i) {
            vs[i] = address(new StuckVault(usd));
            _armOn(alice, IERC4626(vs[i]), 10e6, L1, l1Timelock, R.ALL);
        }
        _pump();
        // Twenty-nine decoys use up most of the lookups before the three watched vaults appear.
        bytes memory data = abi.encodePacked(bytes4(0xdeadbeef));
        for (uint256 i = 0; i < 29; ++i) {
            data = abi.encodePacked(data, uint256(uint160(uint256(keccak256(abi.encode(i))))));
        }
        data = abi.encodePacked(data, abi.encode(vs[0], vs[1], vs[2]));
        uint256 used = _reactCold(_callScheduled(l1Timelock, makeAddr("executor"), data), L1);
        emit log_named_uint("unknown wrapper, three vaults found after 29 decoys", used);
        networkGas = true;
        _pump();
        assertEq(guardEvents[ExitClauseGuard.Exited.selector], 3);
    }

    function test_gas_fullScanWithFullBatch() public {
        // Forty slots to examine: thirty-five that do not match, then five that do.
        for (uint256 i = 0; i < 35; ++i) {
            _armOn(bob, IERC4626(l2Vault), 1e6, L1, l1Timelock, R.OWNER_CHANGE_QUEUED);
        }
        for (uint256 i = 0; i < 5; ++i) {
            _armOn(alice, IERC4626(l2Vault), 1e6, L1, l1Timelock, R.UPGRADE_QUEUED);
        }
        _pump();
        bytes memory inner = abi.encodeWithSignature("upgradeTo(address)", newImpl);
        bytes memory data = abi.encodeWithSignature(
            "createRetryableTicket(address,uint256,uint256,address,address,uint256,uint256,bytes)",
            l2Vault,
            0,
            0,
            alice,
            alice,
            0,
            0,
            inner
        );
        uint256 used = _reactCold(_callScheduled(l1Timelock, makeAddr("inbox"), data), L1);
        emit log_named_uint("bridged upgrade, 40 slots scanned, 5 exits", used);
        assertEq(system.pendingRequests(), 1);
        _pump();
        assertEq(guardEvents[ExitClauseGuard.Exited.selector], 5);
    }

    /// @dev One reaction with every storage slot cold, inside the network's gas allowance.
    function _reactCold(Vm.Log memory l, uint256 chainId) private returns (uint256 used) {
        vm.getRecordedLogs();
        IReactive.LogRecord memory rec = _record(l, chainId, ++fakeTx);
        vm.cool(address(reactive));
        vm.cool(SYSTEM_ADDR);
        vm.prank(SYSTEM_ADDR);
        uint256 before = gasleft();
        reactive.react{gas: REACTIVE_GAS}(rec);
        used = before - gasleft();
        assertLt(used, REACTIVE_GAS, "fits in one reactive transaction");
    }

    // ------------------------------------------------------------ Compound-style timelocks

    function test_compoundTimelock_signatureString() public {
        MockCompoundTimelock ct = new MockCompoundTimelock();
        uint256 id = _armOn(alice, IERC4626(l2Vault), 100e6, block.chainid, address(ct), R.UPGRADE_QUEUED);
        _pump();

        // Compound-style proposals usually pass the function as text and only the arguments as data.
        ct.queueTransaction(l2Vault, 0, "upgradeTo(address)", abi.encode(newImpl), block.timestamp + 2 days);
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(usd.balanceOf(alice), 100e6);
    }

    function test_compoundTimelock_rawCalldata_andProxyAdmin() public {
        MockCompoundTimelock ct = new MockCompoundTimelock();
        uint256 id = _armOn(alice, IERC4626(l2Vault), 100e6, block.chainid, address(ct), R.UPGRADE_QUEUED);
        _pump();
        bytes memory data = abi.encodeWithSignature("upgrade(address,address)", l2Vault, newImpl);
        ct.queueTransaction(makeAddr("proxyAdmin"), 0, "", data, block.timestamp + 2 days);
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
    }

    function test_compoundTimelock_cancelled_guardRefuses() public {
        MockCompoundTimelock ct = new MockCompoundTimelock();
        uint256 id = _armOn(alice, IERC4626(l2Vault), 100e6, block.chainid, address(ct), R.UPGRADE_QUEUED);
        _pump();

        uint256 eta = block.timestamp + 2 days;
        ct.queueTransaction(l2Vault, 0, "upgradeTo(address)", abi.encode(newImpl), eta);
        ct.cancelTransaction(l2Vault, 0, "upgradeTo(address)", abi.encode(newImpl), eta); // before the callback lands
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active), "nothing is pending, nothing moves");
        assertEq(guardEvents[ExitClauseGuard.ExitSkipped.selector], 1);
        assertEq(reactive.watchOf(id).status, 1, "still watching");
    }

    function test_compoundTimelock_onAnotherChain_throughBridge() public {
        address ct = makeAddr("compoundTimelockOnL1");
        uint256 id = _armOn(alice, IERC4626(l2Vault), 100e6, L1, ct, R.OWNER_CHANGE_QUEUED);
        _pump();
        bytes memory inner = abi.encodeWithSignature("transferOwnership(address)", bob);
        bytes memory args = abi.encode(l2Vault, inner, uint32(200_000));
        _feedLog(_queueTransaction(ct, makeAddr("messenger"), "sendMessage(address,bytes,uint32)", args), L1);
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
    }

    // ------------------------------------------------------------ hostile input

    function test_malformedEvents_neverRevert() public {
        uint256 id = _armOn(alice, IERC4626(l2Vault), 100e6, L1, l1Timelock, R.ALL);
        _pump();
        bytes32 scheduled = keccak256("CallScheduled(bytes32,uint256,address,uint256,bytes,bytes32,uint256)");
        bytes32 queued = keccak256("QueueTransaction(bytes32,address,uint256,string,bytes,uint256)");

        bytes[5] memory junk = [
            bytes(""),
            hex"ff",
            abi.encode(l2Vault),
            abi.encode(l2Vault, 0, uint256(0xa0), bytes32(0), 60, type(uint256).max), // length points nowhere
            abi.encode(uint256(0x40), type(uint256).max - 3)
        ];
        for (uint256 i = 0; i < junk.length; ++i) {
            _feedLog(_log(l1Timelock, scheduled, bytes32(uint256(i)), bytes32(0), junk[i]), L1);
            _feedLog(_log(l1Timelock, queued, bytes32(uint256(i)), bytes32(uint256(uint160(l2Vault))), junk[i]), L1);
        }
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Active));
    }

    function testFuzz_anyQueuedCall_neverReverts(address target, bytes calldata data, bool compound) public {
        _armOn(alice, IERC4626(l2Vault), 100e6, L1, l1Timelock, R.ALL);
        _pump();
        if (compound) _feedLog(_queueTransaction(l1Timelock, target, "", data), L1);
        else _feedLog(_callScheduled(l1Timelock, target, data), L1);
        _pump();
    }

    function testFuzz_bridgedCallIsFoundWhateverSurroundsIt(bytes calldata inner, uint256 a, uint256 b, uint32 gasLimit)
        public
    {
        uint256 id = _armOn(alice, IERC4626(l2Vault), 100e6, L1, l1Timelock, R.ALL);
        _pump();
        bytes memory data = abi.encodeWithSignature(
            "createRetryableTicket(address,uint256,uint256,address,address,uint256,uint256,bytes)",
            l2Vault,
            a,
            b,
            alice,
            bob,
            gasLimit,
            a ^ b,
            inner
        );
        _queue(l1Timelock, L1, makeAddr("inbox"), data);
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
    }

    function testFuzz_bytesArg_matchesAbiDecode(bytes calldata payload, address to, uint256 x) public {
        QueuedCallsHarness h = new QueuedCallsHarness();
        bytes memory call1 = abi.encodeWithSignature("sendMessage(address,bytes,uint32)", to, payload, uint32(x));
        assertEq(h.bytesArg(call1, 1), payload);
        bytes memory call4 = abi.encodeWithSignature(
            "depositTransaction(address,uint256,uint64,bool,bytes)", to, x, uint64(x), true, payload
        );
        assertEq(h.bytesArg(call4, 4), payload);
    }

    function testFuzz_bytesArg_neverReverts(bytes calldata anything, uint8 slot) public {
        QueuedCallsHarness h = new QueuedCallsHarness();
        h.bytesArg(anything, slot);
        h.strongestKind(anything);
    }

    // ------------------------------------------------------------ helpers

    function _expectExitThroughBridge(address bridge, bytes memory data, uint8 reason) private {
        uint256 id = _armOn(alice, IERC4626(l2Vault), 100e6, L1, l1Timelock, reason);
        uint256 other = _armOn(bob, IERC4626(l2Vault), 100e6, L1, l1Timelock, R.ALL & ~reason & R.QUEUED_MASK);
        _pump();
        _queue(l1Timelock, L1, bridge, data);
        (address v, uint8 got, uint8 route) = _lastTrip();
        assertEq(v, l2Vault, "vault");
        assertEq(got, reason, "reason");
        assertEq(route, QueuedCalls.ROUTE_BRIDGE, "route");
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited));
        assertEq(uint8(_status(other)), uint8(ExitClauseGuard.Status.Active), "other policies untouched");
        assertEq(usd.balanceOf(alice), 100e6);
    }

    /// @dev A timelock on `chainId` schedules `data` on `target`.
    function _queue(address tl, uint256 chainId, address target, bytes memory data) private {
        vm.getRecordedLogs(); // deliver anything outstanding first
        _feedLog(_callScheduled(tl, target, data), chainId);
    }

    function _feedLog(Vm.Log memory l, uint256 chainId) private {
        vm.prank(SYSTEM_ADDR);
        if (networkGas) reactive.react{gas: REACTIVE_GAS}(_record(l, chainId, ++fakeTx));
        else reactive.react(_record(l, chainId, ++fakeTx));
    }

    function _lastTrip() private returns (address v, uint8 reason, uint8 route) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == address(reactive) && logs[i].topics[0] == TRIPPED) {
                v = address(uint160(uint256(logs[i].topics[1])));
                (reason,,,, route) = abi.decode(logs[i].data, (uint8, bytes32, bytes32, uint256, uint8));
            }
            // Hand the guard's events back to the relay.
        }
        _replay(logs);
    }

    function _callScheduled(address tl, address target, bytes memory data) private view returns (Vm.Log memory) {
        return _log(
            tl,
            keccak256("CallScheduled(bytes32,uint256,address,uint256,bytes,bytes32,uint256)"),
            keccak256(abi.encode(target, data, fakeTx)),
            bytes32(0),
            abi.encode(target, uint256(0), data, bytes32(0), uint256(DELAY))
        );
    }

    function _queueTransaction(address tl, address target, string memory signature, bytes memory data)
        private
        view
        returns (Vm.Log memory)
    {
        return _log(
            tl,
            keccak256("QueueTransaction(bytes32,address,uint256,string,bytes,uint256)"),
            keccak256(abi.encode(target, signature, data, fakeTx)),
            bytes32(uint256(uint160(target))),
            abi.encode(uint256(0), signature, data, block.timestamp + 2 days)
        );
    }

    function _log(address emitter, bytes32 t0, bytes32 t1, bytes32 t2, bytes memory data)
        private
        pure
        returns (Vm.Log memory l)
    {
        l.emitter = emitter;
        l.topics = new bytes32[](3);
        l.topics[0] = t0;
        l.topics[1] = t1;
        l.topics[2] = t2;
        l.data = data;
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Vm} from "forge-std/Test.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";

import {Base} from "./Base.t.sol";
import {ExitClauseGuard} from "../src/ExitClauseGuard.sol";
import {ExitReasons as R} from "../src/ExitReasons.sol";
import {QueuedCalls} from "../src/QueuedCalls.sol";
import {StuckVault} from "./mocks/StuckVault.sol";

/// @notice Replays real `CallScheduled` logs from Ethereum mainnet through the reactive contract.
/// @dev The logs in test/fixtures/mainnet-queued-calls.json are copied unmodified from transaction
///      receipts by tools/replay-fixtures.mjs, which also states, from an independent JavaScript
///      reading of the rules, which contract each queued call concerns and why. Here a depositor
///      watches that contract through that timelock, the log is delivered exactly as Reactive
///      Network would deliver it, and the contract must reach the same conclusion and get the
///      depositor out. What is simulated: the vault behind the real address, and the destination chain.
contract ReplayTest is Base {
    uint256 internal constant MAINNET = 1;
    uint256 internal constant GUARD_CHAIN = 8453; // the vault side is a different chain from the timelock
    bytes32 internal constant TRIPPED = keccak256("Tripped(address,uint8,bytes32,bytes32,uint256,uint8)");

    string internal json;
    bytes internal vaultCode;

    function setUp() public override {
        vm.chainId(GUARD_CHAIN);
        super.setUp();
        json = vm.readFile("test/fixtures/mainnet-queued-calls.json");
        vaultCode = address(new StuckVault(usd)).code;
    }

    function test_replay_everyMainnetFixture() public {
        uint256 n = abi.decode(vm.parseJson(json, ".count"), (uint256));
        assertGt(n, 10, "fixtures present");
        for (uint256 i = 0; i < n; ++i) {
            _replayCase(i);
        }
    }

    function _replayCase(uint256 i) private {
        string memory at = string.concat(".cases[", vm.toString(i), "]");
        address tl = vm.parseJsonAddress(json, string.concat(at, ".timelock"));
        address expectVault = vm.parseJsonAddress(json, string.concat(at, ".expectVault"));
        uint8 expectReason = uint8(vm.parseJsonUint(json, string.concat(at, ".expectReason")));
        uint8 expectRoute = uint8(vm.parseJsonUint(json, string.concat(at, ".expectRoute")));
        string memory label = vm.parseJsonString(json, string.concat(at, ".label"));

        // A change to the timelock itself names no vault: any vault watched through it is concerned.
        address watched = expectVault == address(0) ? address(uint160(0xBEEF0000 + i)) : expectVault;
        vm.etch(watched, vaultCode);

        // One depositor who asked for exactly this kind of event, one who asked for everything else.
        uint256 id = _armOn(alice, IERC4626(watched), 100e6, MAINNET, tl, expectReason);
        uint256 others = _armOn(bob, IERC4626(watched), 100e6, MAINNET, tl, R.QUEUED_MASK & ~expectReason);
        _pump();

        IReactive.LogRecord memory rec = _fixtureLog(at, tl);
        assertTrue(system.matches(address(reactive), MAINNET, tl, rec.topic0), "subscribed to this timelock");
        vm.getRecordedLogs();
        vm.cool(address(reactive));
        vm.prank(SYSTEM_ADDR);
        uint256 before = gasleft();
        reactive.react{gas: 900_000}(rec);
        uint256 used = before - gasleft();

        (address v, uint8 reason, uint8 route) = _lastTrip();
        assertEq(v, watched, string.concat(label, ": vault"));
        assertEq(reason, expectReason, string.concat(label, ": reason"));
        assertEq(route, expectRoute, string.concat(label, ": route"));

        uint256 balance = usd.balanceOf(alice);
        _pump();
        assertEq(uint8(_status(id)), uint8(ExitClauseGuard.Status.Exited), string.concat(label, ": exited"));
        assertEq(uint8(_status(others)), uint8(ExitClauseGuard.Status.Active), string.concat(label, ": others stay"));
        assertEq(usd.balanceOf(alice) - balance, 100e6, string.concat(label, ": funds returned"));
        emit log_named_uint(string.concat(label, " (gas)"), used);

        // Leave nothing behind for the next case.
        vm.prank(bob);
        guard.withdraw(others);
        _pump();
    }

    function _fixtureLog(string memory at, address tl) private view returns (IReactive.LogRecord memory) {
        bytes32[] memory topics = vm.parseJsonBytes32Array(json, string.concat(at, ".topics"));
        return IReactive.LogRecord({
            chainId: MAINNET,
            contractAddress: tl,
            topic0: uint256(topics[0]),
            topic1: uint256(topics[1]),
            topic2: uint256(topics[2]),
            topic3: 0,
            data: vm.parseJsonBytes(json, string.concat(at, ".data")),
            blockNumber: vm.parseJsonUint(json, string.concat(at, ".block")),
            opCode: topics.length,
            blockHash: 0,
            txHash: uint256(vm.parseJsonBytes32(json, string.concat(at, ".txHash"))),
            logIndex: vm.parseJsonUint(json, string.concat(at, ".logIndex"))
        });
    }

    function _lastTrip() private returns (address v, uint8 reason, uint8 route) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == address(reactive) && logs[i].topics[0] == TRIPPED) {
                v = address(uint160(uint256(logs[i].topics[1])));
                (reason,,,, route) = abi.decode(logs[i].data, (uint8, bytes32, bytes32, uint256, uint8));
            }
        }
        _replay(logs);
    }
}

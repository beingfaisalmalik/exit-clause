// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";

import {ExitClauseGuard} from "../src/ExitClauseGuard.sol";
import {ExitClauseReactive} from "../src/ExitClauseReactive.sol";
import {ExitReasons} from "../src/ExitReasons.sol";
import {MockUSD} from "../src/demo/MockUSD.sol";
import {DemoVault, DemoVaultB} from "../src/demo/DemoVault.sol";
import {DemoGovernance} from "../src/demo/DemoGovernance.sol";
import {MockSystem} from "./mocks/MockSystem.sol";
import {MockCallbackProxy} from "./mocks/MockCallbackProxy.sol";

/// @dev Deploys the whole system in one EVM and plays the part of Reactive Network:
///      `_pump()` feeds every emitted log that matches a subscription to `react()`, then delivers
///      the requested callbacks through the mock proxy, until nothing is left to do.
abstract contract Base is Test {
    address payable internal constant SYSTEM_ADDR = payable(0x8888888888888888888888888888888888888888);
    uint256 internal constant FEE = 0.0002 ether;
    uint256 internal constant DELAY = 60;

    MockSystem internal system = MockSystem(SYSTEM_ADDR);
    MockCallbackProxy internal proxy;
    ExitClauseReactive internal reactive;
    ExitClauseGuard internal guard;

    MockUSD internal usd;
    DemoVault internal vault;
    DemoGovernance internal gov;
    TimelockController internal timelock;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    uint256 internal fakeTx = 1000;
    bool internal dropCallbacks; // simulate lost callbacks
    bool internal networkGas; // give each reaction exactly the 900,000 gas Reactive Network gives it

    /// @dev Guard events seen by the relay, by event signature hash.
    mapping(bytes32 topic0 => uint256) internal guardEvents;
    mapping(bytes32 topic0 => bytes) internal lastGuardEventData;
    /// @dev The last log of each kind that passed through the relay, from any contract.
    mapping(bytes32 topic0 => Vm.Log) internal lastLog;

    function setUp() public virtual {
        vm.etch(SYSTEM_ADDR, address(new MockSystem()).code);
        proxy = new MockCallbackProxy();

        reactive = new ExitClauseReactive(block.chainid);
        guard = new ExitClauseGuard(IPayable(payable(address(proxy))), address(reactive), FEE);
        reactive.setGuard(address(guard));

        usd = new MockUSD();
        gov = new DemoGovernance(DELAY, address(0));
        timelock = gov.timelock();
        address implA = address(new DemoVault());
        address implB = address(new DemoVaultB());
        vault =
            DemoVault(address(new ERC1967Proxy(implA, abi.encodeCall(DemoVault.initialize, (usd, address(timelock))))));
        gov.configure(address(vault), implA, implB);

        vm.deal(alice, 1 ether);
        vm.deal(bob, 1 ether);
        vm.recordLogs();
    }

    // ------------------------------------------------------------ actions

    function _arm(address who, uint256 assets, uint8 policy) internal returns (uint256 id) {
        return _armOn(who, IERC4626(address(vault)), assets, block.chainid, address(timelock), policy);
    }

    function _armOn(address who, IERC4626 v, uint256 assets, uint256 govChain, address tl, uint8 policy)
        internal
        returns (uint256 id)
    {
        MockUSD(v.asset()).mint(who, assets);
        vm.startPrank(who);
        MockUSD(v.asset()).approve(address(guard), assets);
        id = guard.arm{value: FEE}(v, assets, govChain, tl, policy);
        vm.stopPrank();
    }

    function _status(uint256 id) internal view returns (ExitClauseGuard.Status s) {
        (,,, s,,,) = guard.positions(id);
    }

    function _live(address v) internal view returns (uint256 live) {
        (live,,,) = reactive.vaultState(v);
    }

    // ------------------------------------------------------------ the network

    function _pump() internal returns (uint256 reactions, uint256 callbacks) {
        for (uint256 round = 0; round < 200; ++round) {
            Vm.Log[] memory logs = _takeLogs();
            uint256 work;
            for (uint256 i = 0; i < logs.length; ++i) {
                if (logs[i].topics.length > 0) lastLog[logs[i].topics[0]] = logs[i];
                if (logs[i].emitter == address(guard)) {
                    ++guardEvents[logs[i].topics[0]];
                    lastGuardEventData[logs[i].topics[0]] = logs[i].data;
                }
                if (_feed(logs[i], block.chainid, ++fakeTx)) {
                    ++reactions;
                    ++work;
                }
            }
            while (system.pendingRequests() > 0) {
                MockSystem.Request memory r = system.popRequest();
                ++work;
                if (dropCallbacks) continue;
                proxy.deliver(r.sender, r.recipient, r.gasLimit, r.payload);
                ++callbacks;
            }
            if (work == 0) return (reactions, callbacks);
        }
        revert("relay did not settle");
    }

    function _feed(Vm.Log memory l, uint256 chainId, uint256 txHash) internal returns (bool delivered) {
        if (l.topics.length == 0) return false;
        if (!system.matches(address(reactive), chainId, l.emitter, uint256(l.topics[0]))) return false;
        vm.prank(SYSTEM_ADDR);
        if (networkGas) reactive.react{gas: 900_000}(_record(l, chainId, txHash));
        else reactive.react(_record(l, chainId, txHash));
        return true;
    }

    /// @dev The log as Reactive Network presents it to `react()`.
    function _record(Vm.Log memory l, uint256 chainId, uint256 txHash)
        internal
        view
        returns (IReactive.LogRecord memory)
    {
        return IReactive.LogRecord({
            chainId: chainId,
            contractAddress: l.emitter,
            topic0: uint256(l.topics[0]),
            topic1: l.topics.length > 1 ? uint256(l.topics[1]) : 0,
            topic2: l.topics.length > 2 ? uint256(l.topics[2]) : 0,
            topic3: l.topics.length > 3 ? uint256(l.topics[3]) : 0,
            data: l.data,
            blockNumber: block.number,
            opCode: l.topics.length,
            blockHash: 0,
            txHash: txHash,
            logIndex: 0
        });
    }

    /// @dev Logs a test took out of the recorder to inspect, handed back to the relay.
    Vm.Log[] private _held;

    function _replay(Vm.Log[] memory logs) internal {
        for (uint256 i = 0; i < logs.length; ++i) {
            _held.push(logs[i]);
        }
    }

    function _takeLogs() internal returns (Vm.Log[] memory logs) {
        Vm.Log[] memory fresh = vm.getRecordedLogs();
        logs = new Vm.Log[](_held.length + fresh.length);
        for (uint256 i = 0; i < _held.length; ++i) {
            logs[i] = _held[i];
        }
        for (uint256 i = 0; i < fresh.length; ++i) {
            logs[_held.length + i] = fresh[i];
        }
        delete _held;
    }
}

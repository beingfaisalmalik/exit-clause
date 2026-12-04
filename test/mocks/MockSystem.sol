// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";

/// @dev Test double for Reactive Network's system contract. Etched at 0x8888…8888 in tests.
///      It records subscriptions and callback requests so the test relay can act as the network.
contract MockSystem {
    uint256 internal constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;

    struct Sub {
        address subscriber;
        uint256 chainId;
        address contractAddr;
        uint256 topic0;
        bool active;
    }

    struct Request {
        address sender;
        uint256 chainId;
        address recipient;
        uint64 gasLimit;
        bytes payload;
    }

    Sub[] public subs;
    Request[] public requests;
    uint256 public nextRequest;

    receive() external payable { }

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function subscribe(uint256 chainId, address contractAddr, uint256 topic0, uint256, uint256, uint256) external {
        subs.push(Sub(msg.sender, chainId, contractAddr, topic0, true));
    }

    function unsubscribe(uint256 chainId, address contractAddr, uint256 topic0, uint256, uint256, uint256) external {
        for (uint256 i = 0; i < subs.length; ++i) {
            Sub storage s = subs[i];
            if (
                s.active && s.subscriber == msg.sender && s.chainId == chainId && s.contractAddr == contractAddr
                    && s.topic0 == topic0
            ) {
                s.active = false;
                return;
            }
        }
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory c) external {
        requests.push(Request(msg.sender, c.chainId, c.recipient, c.gasLimit, c.payload));
    }

    // ---- helpers for the test relay

    function matches(address subscriber, uint256 chainId, address contractAddr, uint256 topic0)
        external
        view
        returns (bool)
    {
        for (uint256 i = 0; i < subs.length; ++i) {
            Sub storage s = subs[i];
            if (!s.active || s.subscriber != subscriber) continue;
            if (s.chainId != chainId || s.contractAddr != contractAddr) continue;
            if (s.topic0 == IGNORE || s.topic0 == topic0) return true;
        }
        return false;
    }

    function activeSubscriptions() external view returns (uint256 n) {
        for (uint256 i = 0; i < subs.length; ++i) {
            if (subs[i].active) ++n;
        }
    }

    function pendingRequests() external view returns (uint256) {
        return requests.length - nextRequest;
    }

    function popRequest() external returns (Request memory r) {
        r = requests[nextRequest++];
    }
}

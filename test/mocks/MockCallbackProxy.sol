// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @dev Test double for a destination chain's callback proxy.
contract MockCallbackProxy {
    mapping(address => uint256) public reserves;

    event CallbackResult(address indexed recipient, bool success);

    receive() external payable { }

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function depositTo(address contract_) external payable {
        reserves[contract_] += msg.value;
    }

    /// @dev Mirrors the real proxy: the first argument is overwritten with the requesting reactive contract.
    function deliver(address sender, address recipient, uint64 gasLimit, bytes memory payload)
        external
        returns (bool success)
    {
        assembly ("memory-safe") {
            mstore(add(payload, 36), sender)
        }
        (success,) = recipient.call{ gas: gasLimit }(payload);
        emit CallbackResult(recipient, success);
    }
}

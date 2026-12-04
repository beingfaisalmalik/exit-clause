// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";

/// @notice A question put to Reactive Network, not part of Exit Clause: may a reactive contract
///         request a callback from an ordinary transaction, outside `react()`?
/// @dev `ExitClauseReactive.retry()` and `poke()` depend on the answer being yes. The documentation
///      only shows callbacks requested from `react()`, so this was deployed to Lasna and asked.
///      The answer is recorded in README.md under "What was checked on the live network".
contract CallbackProbe is AbstractReactive {
    constructor() payable {}

    function ask(uint256 chainId, address recipient, uint64 gasLimit, bytes calldata payload) external {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: chainId, recipient: recipient, gasLimit: gasLimit, payload: payload
            })
        );
    }

    /// @inheritdoc IReactive
    function react(LogRecord calldata) external onlySystem {}
}

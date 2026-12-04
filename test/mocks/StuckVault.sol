// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { ERC4626 } from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";

/// @dev A vault whose withdrawals can be frozen, and which can emit an `Upgraded` event on demand.
contract StuckVault is ERC4626 {
    event Upgraded(address indexed implementation);

    bool public frozen;

    constructor(IERC20 asset_) ERC20("Stuck", "STK") ERC4626(asset_) { }

    function setFrozen(bool f) external {
        frozen = f;
    }

    function fakeUpgrade() external {
        emit Upgraded(address(0xBEEF));
    }

    function _withdraw(address caller, address receiver, address owner_, uint256 assets, uint256 shares)
        internal
        override
    {
        require(!frozen, "frozen");
        super._withdraw(caller, receiver, owner_, assets, shares);
    }
}

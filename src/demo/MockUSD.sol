// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title Test dollar with an open faucet. Testnet only, no value.
contract MockUSD is ERC20 {
    uint256 public constant MAX_MINT = 10_000e6;

    constructor() ERC20("Mock USD", "mUSD") { }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    /// @notice Anyone can mint up to 10,000 mUSD per call.
    function mint(address to, uint256 amount) external {
        require(amount <= MAX_MINT, "max 10,000 per mint");
        _mint(to, amount);
    }
}

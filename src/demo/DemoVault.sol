// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { ERC4626Upgradeable } from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";

/// @title A plain upgradeable ERC-4626 vault, standing in for any production vault.
/// @dev Built only from unmodified OpenZeppelin parts (ERC-1967 proxy, UUPS, Ownable), so the admin
///      events it emits are byte-for-byte the ones real protocols emit.
contract DemoVault is Initializable, ERC4626Upgradeable, OwnableUpgradeable, UUPSUpgradeable {
    uint256 public depositCap;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(IERC20 asset_, address owner_) external initializer {
        __ERC20_init("Demo Savings Vault", "dsvUSD");
        __ERC4626_init(asset_);
        __Ownable_init(owner_);
    }

    function setDepositCap(uint256 cap) external onlyOwner {
        depositCap = cap;
    }

    function version() external pure virtual returns (string memory) {
        return "A";
    }

    function _authorizeUpgrade(address) internal override onlyOwner { }
}

/// @title A second implementation, so the demo has something to upgrade to.
contract DemoVaultB is DemoVault {
    function version() external pure override returns (string memory) {
        return "B";
    }
}

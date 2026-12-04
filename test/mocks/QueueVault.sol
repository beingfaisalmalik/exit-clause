// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";

/// @dev A vault with a withdrawal queue in the manner of ERC-7540: `redeem` straight from shares is
///      refused; a holder files `requestRedeem`, and the request's controller collects later.
contract QueueVault is ERC4626 {
    event Upgraded(address indexed implementation);

    mapping(address controller => uint256) public pendingShares;
    uint256 public requests;

    constructor(IERC20 asset_) ERC20("Queue", "QUE") ERC4626(asset_) {}

    function fakeUpgrade() external {
        emit Upgraded(address(0xBEEF));
    }

    function maxRedeem(address) public pure override returns (uint256) {
        return 0;
    }

    function redeem(uint256, address, address) public pure override returns (uint256) {
        revert("use requestRedeem");
    }

    function requestRedeem(uint256 shares, address controller, address owner_) external returns (uint256 requestId) {
        require(owner_ == msg.sender, "not the owner of the shares");
        _transfer(owner_, address(this), shares);
        pendingShares[controller] += shares;
        return ++requests;
    }

    /// @dev Stands in for the claim step once the vault's operator has fulfilled the request.
    function claim(address receiver) external returns (uint256 assets) {
        uint256 shares = pendingShares[msg.sender];
        pendingShares[msg.sender] = 0;
        assets = previewRedeem(shares);
        _burn(address(this), shares);
        IERC20(asset()).transfer(receiver, assets);
    }
}

/// @dev Says yes to `requestRedeem` and does nothing.
contract LyingVault is ERC4626 {
    event Upgraded(address indexed implementation);

    constructor(IERC20 asset_) ERC20("Liar", "LIE") ERC4626(asset_) {}

    function fakeUpgrade() external {
        emit Upgraded(address(0xBEEF));
    }

    function redeem(uint256, address, address) public pure override returns (uint256) {
        revert("no");
    }

    function requestRedeem(uint256, address, address) external pure returns (uint256) {
        return 1;
    }
}

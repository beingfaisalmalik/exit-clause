// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

/// @notice How many of the real vaults in the mainnet scan can a newcomer leave in one transaction?
/// @dev For every ERC-4626 vault that had an upgrade or owner change queued in the scanned month
///      and holds more than 1,000 units of its asset, a fresh address is given 1,000 units,
///      deposits, and redeems at once, on a fork of Ethereum at the latest block. Exit Clause's
///      instant exit needs exactly that `redeem` to work. A vault that refuses is tried once more
///      two days later, to tell a cooling-off period after deposit from a vault that never pays
///      through `redeem`. Recorded runs are in research/redemption-probe.txt; they are the basis
///      of the first limit in the README.
///
///      What it cannot tell: a vault that only serves allow-listed depositors refuses this
///      stranger's deposit, and may or may not redeem at once for its real depositors.
///
///        MAINNET_RPC=https://eth.drpc.org forge test --match-contract RedemptionProbe -vv
///      (slow on a free RPC: each vault costs hundreds of state reads)
contract RedemptionProbeTest is Test {
    error SetupFailed();
    error DepositFailed();
    error RedeemFailed(bytes4 why);

    function test_fork_whoPaysOutInOneTransaction() public {
        string memory rpc = vm.envOr("MAINNET_RPC", string(""));
        if (bytes(rpc).length == 0) return;
        // Pinned so that the recorded run can be repeated; set PROBE_BLOCK to try another day.
        vm.createSelectFork(rpc, vm.envOr("PROBE_BLOCK", uint256(26_555_641)));
        emit log_named_uint("Ethereum block", block.number);

        string memory file = vm.envOr("VAULTS_FILE", string("test/fixtures/mainnet-vaults.json"));
        address[] memory vaults = vm.parseJsonAddressArray(vm.readFile(file), ".vaults");
        uint256 atOnce;
        uint256 afterWaiting;
        for (uint256 i = 0; i < vaults.length; ++i) {
            string memory name = _name(vaults[i]);
            (bool paid, string memory verdict) = _attempt(vaults[i], 0);
            if (paid) {
                ++atOnce;
            } else if (keccak256(bytes(verdict)) == keccak256("redeem refused")) {
                bool later;
                (later,) = _attempt(vaults[i], 2 days);
                if (later) {
                    ++afterWaiting;
                    verdict = "redeem refused at once, paid two days later";
                } else {
                    verdict = "redeem refused, also two days later";
                }
            }
            emit log_named_string(verdict, name);
        }
        emit log_named_uint("vaults probed", vaults.length);
        emit log_named_uint("paid out in the same transaction", atOnce);
        emit log_named_uint("paid out through redeem two days after depositing", afterWaiting);
    }

    function _attempt(address vault, uint256 wait) private returns (bool paid, string memory verdict) {
        try this.depositThenRedeem(vault, wait) returns (uint256 received, uint256 amount) {
            if (received * 1000 >= amount * 999) return (true, "paid out");
            return (false, "redeemed, but less than 99.9% arrived");
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            if (sel == SetupFailed.selector) return (false, "probe could not obtain the asset");
            if (sel == DepositFailed.selector) return (false, "deposit refused");
            return (false, "redeem refused");
        }
    }

    /// @dev Reverts in every case that is not a completed redemption, so each attempt leaves no trace.
    function depositThenRedeem(address v, uint256 wait) external returns (uint256 received, uint256 amount) {
        IERC4626 vault = IERC4626(v);
        IERC20 asset;
        try this.fund(v) returns (IERC20 a, uint256 n) {
            (asset, amount) = (a, n);
        } catch {
            revert SetupFailed();
        }
        asset.approve(v, amount);
        uint256 shares;
        try vault.deposit(amount, address(this)) returns (uint256 s) {
            shares = s;
        } catch {
            revert DepositFailed();
        }
        if (wait > 0) {
            vm.warp(block.timestamp + wait);
            vm.roll(block.number + wait / 12);
        }
        uint256 before = asset.balanceOf(address(this));
        try vault.redeem(shares, address(this), address(this)) {}
        catch (bytes memory why) {
            revert RedeemFailed(bytes4(why));
        }
        received = asset.balanceOf(address(this)) - before;
    }

    function fund(address v) external returns (IERC20 asset, uint256 amount) {
        asset = IERC20(IERC4626(v).asset());
        amount = 1000 * 10 ** uint256(IERC20Metadata(address(asset)).decimals());
        deal(address(asset), address(this), amount);
        require(asset.balanceOf(address(this)) >= amount);
    }

    function _name(address v) private view returns (string memory) {
        try IERC20Metadata(v).name() returns (string memory n) {
            return string.concat(n, " (", vm.toString(v), ")");
        } catch {
            return vm.toString(v);
        }
    }
}

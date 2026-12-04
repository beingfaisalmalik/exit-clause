# What timelocks actually queue

Notes behind the numbers in the main README. Everything here can be regenerated.

## The scan

```bash
node tools/scan-timelocks.mjs 30        # 30 days, Ethereum mainnet, public RPC, no key
```

It reads every log with the topic of OpenZeppelin's
`CallScheduled(bytes32,uint256,address,uint256,bytes,bytes32,uint256)` over the last 30 days
(blocks 26,339,387 to 26,555,387, read on 4 December 2026), decodes the queued call, and asks each
contract an upgrade or owner change is aimed at whether it is an ERC-4626 vault (`asset()`,
`totalAssets()`). Result: [`mainnet-timelocks.json`](mainnet-timelocks.json) (`summary`, then every event).

| | |
|---|---|
| Events | 3,884 from 248 timelocks, in 836 transactions |
| Upgrades (`upgradeTo`, `upgradeToAndCall`, ProxyAdmin `upgrade`, `upgradeAndCall`) | 177: 124 direct, 53 through a ProxyAdmin |
| Owner, admin or role changes (`transferOwnership`, `renounceOwnership`, `grantRole`, `changeAdmin`, `changeProxyAdmin`) | 219, of which 205 are `grantRole` |
| Calls on the timelock itself | 113: `grantRole` 44, `updateDelay` 30, `revokeRole` 22, others 17 |
| Calls into a bridge | 36: Arbitrum inbox 23, Polygon FxRoot 7, OP Stack messenger 5, OP Stack portal 1 |
| Notice given for upgrades and owner changes (396 events, 98 timelocks, 235 contracts) | median 24 hours, longest 7 days; 34 with no delay at all, 58 under an hour, 144 under a day |
| Of those, aimed at ERC-4626 vaults | 45 events (34 upgrades, 11 owner or role changes) on 38 vaults from 8 timelocks |
| Notice given to those vaults' depositors | 12 h: 5 events, 24 h: 31, 48 h: 8, 72 h: 1 |
| USDC held by the 29 USDC vaults among them, read on 4 December | 61,857,853 USDC |

The largest, by share symbol: PPLUS, Bitwise Premium+ (30.9M USDC, upgrade, 24 h notice), eY10K
(17.9M USDC, upgrade, 24 h), sUSDfr (8.0M USDfr, upgrade, 48 h), TheoBoost (5.9M thUSD, upgrade,
48 h), yzPRVT (2.7M USDC, role grants, 12 h). One timelock,
`0x12917E06b55995e7a5D73681cE491774C73b7C6a`, queued upgrades for 29 of these vaults between blocks 26,399,363 and 26,399,552.

Other queue events over the last 70,000 blocks (about ten days), counted the same way:
`CallScheduled` 827 from 111 contracts, Compound-style `QueueTransaction` 121 from 8, Governor
`ProposalQueued` 25 from 14 (a Governor queues in a timelock, so its calls show up under one of the
first two), AccessManager `OperationScheduled` 19 from 9.

## What the numbers do not say

- **One event type, one chain, one month.** Timelocks with other event shapes, and other chains, are not in the 3,884.
- **`grantRole` is counted as an owner change.** That is generous: most role grants are routine. The contract treats it the same way, as a change of who controls the vault, and a depositor chooses whether to exit on it.
- **Vault sizes are today's, not the day's.** `totalAssets()` was read on 4 December, after the events. Bitwise Premium+ held 5.4M USDC in the block before its upgrade was queued and 30.9M when read.
- **An upgrade is not an attack.** Nothing here suggests any of these changes harmed anyone. The point is only that they were announced on chain, with a deadline, to depositors who mostly were not looking.
- **Dollar figures are for USDC only.** Vaults in other assets are listed in the JSON with their own units and not converted.

## From scan to tests

```bash
node tools/replay-fixtures.mjs 2 https://eth.drpc.org
```

picks events out of the scan (the upgrades of the three largest vaults, then two per route),
downloads each transaction receipt, and writes the untouched logs to
[`../test/fixtures/mainnet-queued-calls.json`](../test/fixtures/mainnet-queued-calls.json) with what an
independent JavaScript reading of the rules expects. `test/Replay.t.sol` feeds them to the contract.
It also writes the two transactions that `test/fork/MainnetFork.t.sol` replays in full
([`mainnet-fork-run.txt`](mainnet-fork-run.txt) is a recorded run).

## Can you actually leave?

`test/fork/RedemptionProbe.t.sol` tries the one thing an instant exit needs, deposit then `redeem`
in one transaction from a fresh address, on each scanned vault holding more than 1,000 units of its
asset, at block 26,555,641. A vault that refuses is tried again two days after the deposit.
Recorded run: [`redemption-probe.txt`](redemption-probe.txt).

| Result | Vaults |
|---|---|
| Paid out in the same transaction | 2: vlSQUILL-OPEN, vlRSR-ixEdel |
| Took the deposit, refused `redeem`, also two days later | 9, among them Bitwise Premium+ |
| Refused the deposit | 8 |

What this does not show: the eight that refuse a stranger's deposit may redeem at once for the
depositors they do accept, and the nine that refuse `redeem` may pay through a function of their own
(Bitwise Premium+ answers `UseRedeemShares()`). Exit Clause calls `redeem`, then ERC-7540
`requestRedeem`, and nothing else.

One detail from the fork replay: when the owner change of vlSQUILL-OPEN was queued (block
26,438,266) the vault's `unstakingDelay()` was 7 days, and a redemption went into a lock. At block
26,555,641 it reads zero and the probe was paid at once.

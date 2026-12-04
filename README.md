# Exit Clause

**Your deposit comes with an exit clause.** If the vault you are in gets upgraded, changes owner, or has a governance action queued against it, a reactive contract pulls your funds out automatically. No bot, no server, nothing to keep running.

Reactive Omni Buildathon entry, track **Set It and Forget It**.

> Status: contracts and tests complete; live deployment and evidence are added below once the testnet run is done.

## How it works

1. You deposit into an ERC-4626 vault through `ExitClauseGuard` and choose which admin events should close your position.
2. `ExitClauseReactive` on Reactive Network sees the guard's `Armed` event, mirrors your position, and subscribes to the vault and its timelock. It subscribes only while someone is watching and unsubscribes when the last watcher leaves.
3. When the timelock emits `CallScheduled`, or the vault emits `Upgraded` or `OwnershipTransferred`, the reactive contract decodes the event, works out which vault it affects and what kind of change it is, applies each depositor's policy, and requests a callback.
4. The guard authenticates the callback, checks with the timelock that the operation is still pending, and redeems your shares to your wallet.

## Build and test

```bash
npm install     # OpenZeppelin contracts
forge test      # 28 tests, including full event -> react -> callback loops
```

## Deploy

```bash
DEPLOYER_KEY=0x... ./script/deploy.sh
```

Defaults target Reactive Lasna and Base Sepolia. Addresses are written to `deployments/testnet.json`.

## Licence

MIT. `lib/reactive-lib` and `lib/forge-std` are vendored copies of their upstream repositories under their own licences.
